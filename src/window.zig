const std = @import("std");
const aggregate = @import("aggregate.zig");
const ast = @import("ast.zig");
const eval = @import("eval.zig");
const os = @import("os.zig");
const rowmap = @import("rowmap.zig");
const select_module = @import("select.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const Error = os.Error;
const Expr = ast.Expr;
const SortBuffer = select_module.SortBuffer;
const SortKey = select_module.SortKey;
const Value = value_module.Value;

pub const Kind = union(enum) {
    aggregate: aggregate.Kind,
    ranking: Ranking,
    lag,
    lead,
    first_value,
    last_value,
    nth_value,

    const Ranking = enum { row_number, rank, dense_rank, percent_rank, cume_dist, ntile };

    pub fn isAggregate(self: Kind) bool {
        return self == .aggregate;
    }
};

const Definition = struct { kind: Kind, min_args: usize, max_args: usize };

const definitions: std.StaticStringMapWithEql(Definition, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "row_number", Definition{ .kind = .{ .ranking = .row_number }, .min_args = 0, .max_args = 0 } },
    .{ "rank", Definition{ .kind = .{ .ranking = .rank }, .min_args = 0, .max_args = 0 } },
    .{ "dense_rank", Definition{ .kind = .{ .ranking = .dense_rank }, .min_args = 0, .max_args = 0 } },
    .{ "percent_rank", Definition{ .kind = .{ .ranking = .percent_rank }, .min_args = 0, .max_args = 0 } },
    .{ "cume_dist", Definition{ .kind = .{ .ranking = .cume_dist }, .min_args = 0, .max_args = 0 } },
    .{ "ntile", Definition{ .kind = .{ .ranking = .ntile }, .min_args = 1, .max_args = 1 } },
    .{ "lag", Definition{ .kind = .lag, .min_args = 1, .max_args = 3 } },
    .{ "lead", Definition{ .kind = .lead, .min_args = 1, .max_args = 3 } },
    .{ "first_value", Definition{ .kind = .first_value, .min_args = 1, .max_args = 1 } },
    .{ "last_value", Definition{ .kind = .last_value, .min_args = 1, .max_args = 1 } },
    .{ "nth_value", Definition{ .kind = .nth_value, .min_args = 2, .max_args = 2 } },
});

pub fn isName(name: []const u8) bool {
    return definitions.has(name);
}

/// ウィンドウ関数でなければ null
pub fn kindOf(ctx: *Context, call: *const ast.Call) Error!?Kind {
    if (aggregate.kindOf(call)) |kind| {
        if (aggregate.acceptsArguments(kind, call) and (!call.is_star or kind == .count)) return .{ .aggregate = kind };
    } else {
        const definition = definitions.get(call.name) orelse return null;
        if (!call.is_star and call.args.len >= definition.min_args and call.args.len <= definition.max_args) return definition.kind;
    }
    return ctx.fail("wrong number of arguments to function {s}()", .{call.name});
}

/// ウィンドウ関数を計算する前の行から取り出す値、または計算した結果
pub const Column = struct {
    /// 結果なら null
    source: ?*Expr,
    value: Value = .null,
};

const Row = struct { values: []Value };

/// 1 つの SELECT のウィンドウ関数全体。全ての行を集めてから計算する。
/// 行は、ウィンドウごとに並べ替えて、区切りごとにメモリーへ読んで計算する。
/// 並べ替えは、メモリーに収まらなければ一時ファイルを使う。1 つの区切りの行は全てメモリーに置く
pub const Stage = struct {
    named: []const ast.Window,
    columns: std.ArrayList(*Column) = .empty,
    windows: std.ArrayList(*Window) = .empty,
    /// あるウィンドウが読む行と、計算した行を次のウィンドウの順に並べるもの。ウィンドウごとに入れ替わる
    buffers: [2]SortBuffer = .{ .{}, .{} },
    /// 全てのウィンドウを計算し終えた行が入っている方
    output: u1 = 0,

    pub fn run(self: *Stage, core: *select_module.Core, ctx: *Context, arena: Allocator) Error!void {
        self.close();
        self.output = 0;
        const pager = &ctx.db.pager;
        // 2 つの並べ替えで、cache_size の量の 1/4 ずつを使う
        const budget = @as(usize, pager.cache_limit) * pager.page_size / 4;
        const windows = self.windows.items;
        // 行の順序を SQLite に合わせるため、最初に現れたウィンドウを最後に処理する
        var remaining = windows.len;
        var input = &self.buffers[0];
        input.start(ctx.gpa, windows[remaining - 1].keys, pager, budget);
        const values = try arena.alloc(Value, self.columns.items.len);
        while (try core.nextInput(ctx)) {
            const mark = ctx.temp.mark();
            defer ctx.temp.release(mark);
            for (self.columns.items, values) |column, *value| {
                value.* = if (column.source) |source| try eval.eval(ctx, source) else .null;
            }
            try input.add(values);
        }
        try input.finish();
        while (remaining > 0) {
            remaining -= 1;
            self.output = ~self.output;
            const computed = &self.buffers[self.output];
            // 最後のウィンドウの後は、並べ替えずに順に置く
            computed.start(ctx.gpa, if (remaining > 0) windows[remaining - 1].keys else &.{}, pager, budget);
            input.handStorageTo(computed);
            try windows[remaining].run(ctx, input, computed);
            try computed.finish();
            // 残った行は一時ファイルから読むので、溜めるのに使った領域は次の並べ替えに渡すか返す
            if (remaining == 0) computed.releaseStorage();
            input.close();
            input = computed;
        }
    }

    pub fn next(self: *Stage) Error!bool {
        const values = try self.buffers[self.output].next() orelse return false;
        for (self.columns.items, values) |column, value| column.value = value;
        return true;
    }

    /// 何度呼んでもよい
    pub fn close(self: *Stage) void {
        for (&self.buffers) |*buffer| buffer.close();
    }
};

/// 区切り方と並べ方が同じ関数の集まり
pub const Window = struct {
    /// PARTITION BY に ORDER BY を続けたもの
    keys: []const SortKey,
    partition_count: usize,
    functions: std.ArrayList(*Function) = .empty,

    /// input は keys の順に並んでいる
    fn run(self: *const Window, ctx: *Context, input: *SortBuffer, output: *SortBuffer) Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const partition_keys = self.keys[0..self.partition_count];
        const order = self.keys[self.partition_count..];
        var pending = try input.next();
        while (pending != null) {
            _ = arena_state.reset(.retain_capacity);
            var rows: std.ArrayList(Row) = .empty;
            var groups: std.ArrayList(usize) = .empty;
            var starts: std.ArrayList(usize) = .empty;
            while (pending) |found| : (pending = try input.next()) {
                const position = rows.items.len;
                if (position > 0 and !isSame(partition_keys, rows.items[0].values, found)) break;
                if (position == 0 or !isSame(order, rows.items[position - 1].values, found)) try starts.append(arena, position);
                try groups.append(arena, starts.items.len - 1);
                try rows.append(arena, .{ .values = try rowmap.dupeRow(arena, found) });
            }
            const partition: Partition = .{ .rows = rows.items, .groups = groups.items, .starts = starts.items, .order = order };
            for (self.functions.items) |function| try function.run(ctx, arena, partition);
            for (rows.items) |row| try output.add(row.values);
        }
    }

    fn isSame(keys: []const SortKey, a: []const Value, b: []const Value) bool {
        return select_module.compareColumns(keys, a, b) == .eq;
    }
};

const Partition = struct {
    rows: []Row,
    /// 行ごとの、ORDER BY の値が等しい行のグループの番号
    groups: []const usize,
    /// グループごとの、先頭の行の位置
    starts: []const usize,
    order: []const SortKey,

    fn groupEnd(self: Partition, group: usize) usize {
        return if (group + 1 < self.starts.len) self.starts[group + 1] else self.rows.len;
    }
};

pub const Function = struct {
    kind: Kind,
    /// Stage.columns での位置
    args: []const usize,
    filter: ?usize,
    result: usize,
    collation: value_module.Collation,
    frame: ast.Frame,

    fn run(self: *const Function, ctx: *Context, arena: Allocator, partition: Partition) Error!void {
        switch (self.kind) {
            .ranking => |kind| try self.rank(ctx, partition, kind),
            .lag, .lead => for (partition.rows, 0..) |row, i| {
                row.values[self.result] = self.neighbor(partition, i);
            },
            .aggregate => |kind| {
                var frames: Frames = try .init(ctx, self.frame, partition);
                if ((kind == .min or kind == .max) and self.frame.exclusion == .none) return self.extremes(arena, &frames, kind);
                try self.accumulate(ctx, arena, &frames, kind);
            },
            else => {
                var frames: Frames = try .init(ctx, self.frame, partition);
                for (partition.rows, 0..) |row, i| {
                    _ = frames.moveTo(i);
                    const found = if (self.kind == .last_value) frames.last(i) else frames.nth(i, if (self.kind == .first_value) 1 else try self.wantedPosition(ctx, row));
                    row.values[self.result] = if (found) |position| partition.rows[position].values[self.args[0]] else .null;
                }
            },
        }
    }

    fn rank(self: *const Function, ctx: *Context, partition: Partition, kind: Kind.Ranking) Error!void {
        const count = partition.rows.len;
        const tiles: usize = if (kind != .ntile) 0 else tiles: {
            const wanted = value_module.toInt(partition.rows[0].values[self.args[0]]);
            if (wanted <= 0) return ctx.fail("argument of ntile must be a positive integer", .{});
            break :tiles @intCast(wanted);
        };
        for (partition.rows, partition.groups, 0..) |row, group, i| {
            row.values[self.result] = switch (kind) {
                .row_number => .{ .int = @intCast(i + 1) },
                .rank => .{ .int = @intCast(partition.starts[group] + 1) },
                .dense_rank => .{ .int = @intCast(group + 1) },
                .percent_rank => .{ .real = if (count == 1) 0 else ratio(partition.starts[group], count - 1) },
                .cume_dist => .{ .real = ratio(partition.groupEnd(group), count) },
                .ntile => .{ .int = @intCast(tileOf(i, count, tiles)) },
            };
        }
    }

    fn ratio(part: usize, whole: usize) f64 {
        return @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole));
    }

    /// 割り切れないときは、先頭側の組ほど 1 行多くなる
    fn tileOf(position: usize, count: usize, tiles: usize) usize {
        const size = count / tiles;
        const large_tiles = count % tiles;
        const rows_in_large = large_tiles * (size + 1);
        if (position < rows_in_large) return 1 + position / (size + 1);
        return 1 + large_tiles + (position - rows_in_large) / size;
    }

    /// LAG / LEAD の値
    fn neighbor(self: *const Function, partition: Partition, position: usize) Value {
        const values = partition.rows[position].values;
        const otherwise: Value = if (self.args.len == 3) values[self.args[2]] else .null;
        const offset: i64 = if (self.args.len == 1) 1 else switch (value_module.toNumber(values[self.args[1]])) {
            .int => |int| int,
            .real => |real| value_module.exactInt(real) orelse return otherwise,
            else => return otherwise,
        };
        const current: i64 = @intCast(position);
        const target = if (self.kind == .lead) current +| offset else current -| offset;
        if (target < 0 or target >= partition.rows.len) return otherwise;
        return partition.rows[@intCast(target)].values[self.args[0]];
    }

    fn wantedPosition(self: *const Function, ctx: *Context, row: Row) Error!usize {
        const wanted = toExactInt(row.values[self.args[1]]) orelse 0;
        if (wanted <= 0) return ctx.fail("second argument to nth_value must be a positive integer", .{});
        return @intCast(wanted);
    }

    fn passesFilter(self: *const Function, row: Row) bool {
        const filter = self.filter orelse return true;
        return value_module.toBool(row.values[filter]) orelse false;
    }

    fn accumulate(self: *const Function, ctx: *Context, arena: Allocator, frames: *Frames, kind: aggregate.Kind) Error!void {
        const rows = frames.partition.rows;
        const mark = ctx.temp.mark();
        var state: aggregate.State = .init(kind);
        // 集計済みの範囲
        var low: usize = 0;
        var high: usize = 0;
        for (rows, 0..) |row, i| {
            defer ctx.temp.release(mark);
            const is_moved = frames.moveTo(i);
            if (self.frame.exclusion != .none) {
                state = .init(kind);
                for (frames.start..@max(frames.start, frames.end)) |position| {
                    if (!frames.isExcluded(position, i)) try self.step(ctx, arena, &state, kind, rows[position]);
                }
            } else {
                if (i > 0 and !is_moved) {
                    row.values[self.result] = rows[i - 1].values[self.result];
                    continue;
                }
                if (frames.start > low and !aggregate.State.canRemove(kind)) {
                    state = .init(kind);
                    low = frames.start;
                    high = low;
                }
                while (high < @max(frames.start, frames.end)) : (high += 1) try self.step(ctx, arena, &state, kind, rows[high]);
                while (low < frames.start) : (low += 1) {
                    if (self.passesFilter(rows[low])) state.remove(if (self.args.len > 0) rows[low].values[self.args[0]] else null);
                }
            }
            const result = try state.finish(ctx, kind);
            row.values[self.result] = if (kind.returnsJson()) try result.dupe(arena) else result;
        }
    }

    fn step(self: *const Function, ctx: *Context, arena: Allocator, state: *aggregate.State, kind: aggregate.Kind, row: Row) Error!void {
        if (!self.passesFilter(row)) return;
        var args: [2]Value = undefined;
        for (self.args, args[0..self.args.len]) |column, *arg| arg.* = row.values[column];
        _ = try state.accumulate(ctx, arena, kind, args[0..self.args.len], self.collation);
    }

    /// MIN / MAX。後の行に負けない値だけを、範囲に入った順に覚えておく
    fn extremes(self: *const Function, arena: Allocator, frames: *Frames, kind: aggregate.Kind) Error!void {
        const rows = frames.partition.rows;
        const losing: std.math.Order = if (kind == .min) .gt else .lt;
        var candidates: std.ArrayList(usize) = .empty;
        var head: usize = 0;
        var high: usize = 0;
        for (rows, 0..) |row, i| {
            _ = frames.moveTo(i);
            while (high < frames.end) : (high += 1) {
                const value = rows[high].values[self.args[0]];
                if (value == .null or !self.passesFilter(rows[high])) continue;
                while (candidates.items.len > head) {
                    const last = rows[candidates.items[candidates.items.len - 1]].values[self.args[0]];
                    const compared = value_module.compare(last, value, self.collation);
                    // 等しい値は、範囲の始まりが動くなら後の行、動かないなら前の行を選ぶ
                    if (compared != losing and (compared != .eq or frames.start_bound == null)) break;
                    candidates.items.len -= 1;
                }
                try candidates.append(arena, high);
            }
            while (head < candidates.items.len and candidates.items[head] < frames.start) head += 1;
            row.values[self.result] = if (head < candidates.items.len) rows[candidates.items[head]].values[self.args[0]] else .null;
        }
    }
};

fn toExactInt(value: Value) ?i64 {
    return switch (value_module.applyNumericToText(value)) {
        .int => |int| int,
        .real => |real| value_module.exactInt(real),
        else => null,
    };
}

/// 行ごとの集計範囲。行が進むと両端も後ろへだけ動く
const Frames = struct {
    partition: Partition,
    unit: enum { rows, groups, values },
    start_bound: ?Distance,
    end_bound: ?Distance,
    exclusion: @FieldType(ast.Frame, "exclusion"),
    start: usize = 0,
    end: usize = 0,

    const Distance = struct { amount: Value, is_backward: bool };

    fn init(ctx: *Context, frame: ast.Frame, partition: Partition) Error!Frames {
        const has_distance = frame.start == .preceding or frame.start == .following or frame.end == .preceding or frame.end == .following;
        return .{
            .partition = partition,
            // 距離のない RANGE は、ORDER BY の値が等しい行をまとめて扱うことと同じ
            .unit = if (frame.unit == .rows) .rows else if (frame.unit == .range and has_distance) .values else .groups,
            .start_bound = try distanceOf(ctx, frame.start, frame.unit, "starting"),
            .end_bound = try distanceOf(ctx, frame.end, frame.unit, "ending"),
            .exclusion = frame.exclusion,
        };
    }

    /// 端がなければ null
    fn distanceOf(ctx: *Context, bound: ast.Frame.Bound, unit: @FieldType(ast.Frame, "unit"), comptime side: []const u8) Error!?Distance {
        const expr = switch (bound) {
            .unbounded => return null,
            .current_row => return .{ .amount = .{ .int = 0 }, .is_backward = false },
            .preceding, .following => |expr| expr,
        };
        const value = value_module.applyNumericToText(try eval.eval(ctx, expr));
        const amount: ?Value = if (unit == .range) value else if (toExactInt(value)) |int| .{ .int = int } else null;
        const is_valid = if (amount) |known| (known == .int or known == .real) and value_module.toReal(known) >= 0 else false;
        if (!is_valid) return ctx.fail("frame {s} offset must be a non-negative {s}", .{ side, if (unit == .range) "number" else "integer" });
        return .{ .amount = amount.?, .is_backward = bound == .preceding };
    }

    /// 範囲が前の行と異なれば true
    fn moveTo(self: *Frames, current: usize) bool {
        const start = self.start;
        const end = self.end;
        const count = self.partition.rows.len;
        if (self.start_bound) |bound| {
            while (self.start < count and self.compare(self.start, current, bound) == .lt) self.start += 1;
        }
        if (self.end_bound) |bound| {
            while (self.end < count and self.compare(self.end, current, bound) != .gt) self.end += 1;
        } else self.end = count;
        return self.start != start or self.end != end;
    }

    /// 現在の行から distance だけ離れた位置と比べる
    fn compare(self: *const Frames, position: usize, current: usize, distance: Distance) std.math.Order {
        if (self.unit == .values) {
            const key = self.partition.order[0];
            const value = self.partition.rows[current].values[key.column.?];
            const is_numeric = value == .int or value == .real;
            const op: ast.BinaryOp = if (distance.is_backward == key.is_descending) .add else .subtract;
            var target = if (is_numeric) eval.arithmetic(op, value, distance.amount) else value;
            // 大きな整数は実数への丸めで逆向きに動くことがある
            if (value_module.compare(target, value, .binary) == @as(std.math.Order, if (op == .add) .lt else .gt)) target = value;
            return select_module.compareKeys(&.{key}, self.partition.rows[position].values[key.column.?..][0..1], &.{target});
        }
        const groups = self.partition.groups;
        const from: i64 = @intCast(if (self.unit == .rows) current else groups[current]);
        const to: i64 = @intCast(if (self.unit == .rows) position else groups[position]);
        return std.math.order(to, if (distance.is_backward) from - distance.amount.int else from +| distance.amount.int);
    }

    fn isExcluded(self: *const Frames, position: usize, current: usize) bool {
        const is_peer = self.partition.groups[position] == self.partition.groups[current];
        return switch (self.exclusion) {
            .none => false,
            .current_row => position == current,
            .group => is_peer,
            .ties => is_peer and position != current,
        };
    }

    /// 範囲の中で wanted 番目の行。1 から数える
    fn nth(self: *const Frames, current: usize, wanted: usize) ?usize {
        if (self.start >= self.end) return null;
        if (self.exclusion == .none) return if (wanted <= self.end - self.start) self.start + wanted - 1 else null;
        var remaining = wanted;
        for (self.start..self.end) |position| {
            if (self.isExcluded(position, current)) continue;
            remaining -= 1;
            if (remaining == 0) return position;
        }
        return null;
    }

    fn last(self: *const Frames, current: usize) ?usize {
        var position = self.end;
        while (position > self.start) {
            position -= 1;
            if (!self.isExcluded(position, current)) return position;
        }
        return null;
    }
};
