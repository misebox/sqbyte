const std = @import("std");
const build_options = @import("build_options");
const ast = @import("ast.zig");
const json = @import("json.zig");
const os = @import("os.zig");
const eval = @import("eval.zig");
const value_module = @import("value.zig");
const Context = @import("context.zig").Context;
const rowmap = @import("rowmap.zig");
const select_module = @import("select.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

pub const Kind = enum {
    count,
    sum,
    total,
    avg,
    min,
    max,
    group_concat,
    json_group_array,
    json_group_object,

    pub inline fn returnsJson(self: Kind) bool {
        return build_options.json and (self == .json_group_array or self == .json_group_object);
    }
};

const Names = std.StaticStringMapWithEql(Kind, std.static_string_map.eqlAsciiIgnoreCase);
const base_names = .{
    .{ "count", .count },               .{ "sum", .sum },               .{ "total", .total }, .{ "avg", .avg }, .{ "min", .min }, .{ "max", .max },
    .{ "group_concat", .group_concat }, .{ "string_agg", .group_concat },
};
const json_names = .{ .{ "json_group_array", .json_group_array }, .{ "json_group_object", .json_group_object } };
const names: Names = .initComptime(if (build_options.json) base_names ++ json_names else base_names);

/// min(a, b) のように引数が複数ならスカラー関数
pub fn kindOf(call: *const ast.Call) ?Kind {
    const kind = names.get(call.name) orelse return null;
    const is_scalar = (kind == .min or kind == .max) and call.args.len != 1;
    return if (is_scalar) null else kind;
}

pub fn acceptsArguments(kind: Kind, call: *const ast.Call) bool {
    return switch (kind) {
        .count => call.args.len <= 1,
        .group_concat => call.args.len == 1 or call.args.len == 2,
        .json_group_object => call.args.len == 2,
        else => call.args.len == 1,
    };
}

pub const State = struct {
    count: i64 = 0,
    data: Data,
    is_real: bool = false,
    has_overflow: bool = false,
    /// DISTINCT か ORDER BY のときだけ作る。グループごとの大きさを抑えるため、別に確保する
    extra: ?*Extra = null,

    /// 使う項目は集約の種類で決まる。グループごとの大きさを抑えるため、同じ場所に置く
    const Data = union {
        sum: Sum,
        /// min / max の値
        best: Value,
        /// group_concat と JSON の集約の、途中の文字列
        text: std.ArrayList(u8),
    };

    const Sum = struct {
        int: i64 = 0,
        real: f64 = 0,
        /// Kahan-Babuska-Neumaier 法の補正項
        correction: f64 = 0,
    };

    pub fn init(kind: Kind) State {
        return .{ .data = switch (kind) {
            .count, .sum, .total, .avg => .{ .sum = .{} },
            .min, .max => .{ .best = .null },
            .group_concat, .json_group_array, .json_group_object => .{ .text = .empty },
        } };
    }

    const Extra = struct {
        seen: rowmap.RowMap = .init(&.{}),
        /// ORDER BY のある集約の引数。グループの行を全て読んでから、並べ替えて集約する
        ordered: std.ArrayList(select_module.SortRow) = .empty,
    };

    fn extraState(self: *State, arena: Allocator) Error!*Extra {
        if (self.extra) |extra| return extra;
        const created = try arena.create(Extra);
        created.* = .{};
        self.extra = created;
        return created;
    }

    /// min / max の値が更新されたら true
    pub inline fn step(self: *State, ctx: *Context, arena: Allocator, kind: Kind, call: *const ast.Call) Error!bool {
        if (call.args.len == 0 and call.filter == null) {
            self.count += 1;
            return false;
        }
        return self.stepWithArguments(ctx, arena, kind, call);
    }

    fn stepWithArguments(self: *State, ctx: *Context, arena: Allocator, kind: Kind, call: *const ast.Call) Error!bool {
        if (call.filter) |filter| if (!try eval.isTrue(ctx, filter)) return false;
        var buffer: [2]Value = undefined;
        const args = buffer[0..call.args.len];
        for (call.args, args) |expr, *arg| try eval.evalInto(ctx, expr, arg);
        if (call.is_distinct) {
            if (args[0] == .null and kind != .json_group_array) return false;
            const extra = try self.extraState(arena);
            extra.seen.context.collations = @as(*const [1]value_module.Collation, &call.collation);
            var plain: [1]Value = undefined;
            if (call.distinct_by) |expr| try eval.evalInto(ctx, expr, &plain[0]);
            const compared: []const Value = if (call.distinct_by != null) &plain else args;
            const entry = try extra.seen.getOrPut(arena, compared);
            if (entry.found_existing) {
                // SQLite と同じく、引数そのもので並べるときは、等しい値のうち最後のものを残す
                if (call.orders_by_argument) {
                    const row = &extra.ordered.items[entry.value_ptr.*];
                    row.* = try orderedRow(ctx, arena, call, args, row.sequence);
                }
                return false;
            }
            entry.key_ptr.* = try rowmap.dupeRow(arena, compared);
            entry.value_ptr.* = @intCast(extra.ordered.items.len);
        }
        if (call.order_by.len > 0) {
            const ordered = &(try self.extraState(arena)).ordered;
            try ordered.append(arena, try orderedRow(ctx, arena, call, args, ordered.items.len));
            return false;
        }
        return @call(.always_inline, accumulate, .{ self, ctx, arena, kind, args, call.collation });
    }

    noinline fn orderedRow(ctx: *Context, arena: Allocator, call: *const ast.Call, args: []const Value, sequence: usize) Error!select_module.SortRow {
        const keys = try arena.alloc(Value, call.order_by.len);
        for (call.order_by, keys) |term, *key| key.* = try (try eval.eval(ctx, term.expr)).dupe(arena);
        return .{ .keys = keys, .values = try rowmap.dupeRow(arena, args), .sequence = sequence };
    }

    /// ORDER BY のために溜めた引数を、keys の順に集約する。結果は ctx.arena() に置く
    pub fn accumulateOrdered(self: *State, ctx: *Context, kind: Kind, keys: []const select_module.SortKey, collation: value_module.Collation) Error!void {
        const extra = self.extra orelse return;
        select_module.sortByKeys(extra.ordered.items, keys);
        for (extra.ordered.items) |row| _ = try self.accumulate(ctx, ctx.arena(), kind, row.values, collation);
        extra.ordered = .empty;
    }

    pub fn accumulate(self: *State, ctx: *Context, arena: Allocator, kind: Kind, args: []const Value, collation: value_module.Collation) Error!bool {
        if (args.len == 0) {
            self.count += 1;
            return false;
        }
        const value = &args[0];
        if (value.* == .null and kind != .json_group_array) return false;
        switch (kind) {
            .count => {},
            .sum, .total, .avg => switch (value.*) {
                .int => |int| self.addInt(int),
                .real => |real| self.addReal(real),
                // 数値に見えない文字列や BLOB があれば、合計は実数になる
                else => self.add(switch (value_module.applyNumericToText(value.*)) {
                    .int => |int| .{ .int = int },
                    else => |number| .{ .real = value_module.toReal(number) },
                }),
            },
            .min, .max => {
                const wanted: std.math.Order = if (kind == .min) .lt else .gt;
                if (self.count > 0 and value_module.compare(value.*, self.data.best, collation) != wanted) return false;
                self.data.best = try value.dupe(arena);
                self.count += 1;
                return true;
            },
            .group_concat, .json_group_array, .json_group_object => try self.appendText(ctx, arena, kind, args),
        }
        self.count += 1;
        return false;
    }

    noinline fn appendText(self: *State, ctx: *Context, arena: Allocator, kind: Kind, args: []const Value) Error!void {
        const value = args[0];
        const joined = &self.data.text;
        if (kind == .json_group_array) return if (build_options.json) json.appendArrayItem(arena, joined, value);
        const text = try value_module.toText(value, ctx.arena());
        if (kind == .json_group_object) return if (build_options.json) json.appendMember(arena, joined, text, args[1]);
        const separator = if (self.count == 0) "" else if (args.len == 2) try value_module.toText(args[1], ctx.arena()) else ",";
        const length = joined.items.len + separator.len + text.len;
        if (length > joined.capacity) {
            // ウィンドウ関数の途中の結果が参照しているので、古い領域は解放しない
            var grown: std.ArrayList(u8) = try .initCapacity(arena, length * 2);
            grown.appendSliceAssumeCapacity(joined.items);
            joined.* = grown;
        }
        joined.appendSliceAssumeCapacity(separator);
        joined.appendSliceAssumeCapacity(text);
    }

    pub fn canRemove(kind: Kind) bool {
        return switch (kind) {
            .count, .sum, .total, .avg => true,
            else => false,
        };
    }

    /// accumulate した値を取り除く。引数のない count(*) なら null を渡す
    pub fn remove(self: *State, value: ?Value) void {
        const known: Value = value orelse .{ .int = 0 };
        if (known == .null) return;
        self.count -= 1;
        const number = value_module.applyNumericToText(known);
        if (number != .int) return self.add(.{ .real = -value_module.toReal(number) });
        if (number.int != std.math.minInt(i64)) return self.add(.{ .int = -number.int });
        self.add(.{ .int = std.math.maxInt(i64) });
        self.add(.{ .int = 1 });
    }

    fn add(self: *State, number: Value) void {
        if (number == .int) self.addInt(number.int) else self.addReal(value_module.toReal(number));
    }

    fn addInt(self: *State, int: i64) void {
        if (!self.is_real) {
            const result = @addWithOverflow(self.data.sum.int, int);
            if (result[1] == 0) {
                self.data.sum.int = result[0];
                return;
            }
            self.has_overflow = true;
        }
        self.addTerm(@floatFromInt(int));
    }

    fn addReal(self: *State, real: f64) void {
        self.has_overflow = false;
        self.addTerm(real);
    }

    fn addTerm(self: *State, term: f64) void {
        const sum = &self.data.sum;
        if (!self.is_real) {
            self.is_real = true;
            sum.real = @floatFromInt(sum.int);
        }
        const added = sum.real + term;
        if (std.math.isFinite(added)) {
            sum.correction += if (@abs(sum.real) > @abs(term)) (sum.real - added) + term else (term - added) + sum.real;
        }
        sum.real = added;
    }

    fn realSum(self: *const State) f64 {
        const sum = self.data.sum;
        if (!self.is_real) return @floatFromInt(sum.int);
        return if (std.math.isFinite(sum.real)) sum.real + sum.correction else sum.real;
    }

    pub fn finish(self: *const State, ctx: *Context, kind: Kind) Error!Value {
        return switch (kind) {
            .count => .{ .int = self.count },
            .json_group_array, .json_group_object => {
                if (!build_options.json) unreachable;
                return .{ .text = try if (kind == .json_group_array) json.finishArray(ctx.arena(), self.data.text.items) else json.finishObject(ctx.arena(), self.data.text.items) };
            },
            .total => .fromReal(self.realSum()),
            .sum => {
                if (self.count == 0) return .null;
                if (self.has_overflow) return ctx.fail("integer overflow", .{});
                return if (self.is_real) .fromReal(self.realSum()) else .{ .int = self.data.sum.int };
            },
            .avg => if (self.count == 0) .null else .fromReal(self.realSum() / @as(f64, @floatFromInt(self.count))),
            .min, .max => self.data.best,
            .group_concat => if (self.count == 0) .null else .{ .text = self.data.text.items },
        };
    }
};
