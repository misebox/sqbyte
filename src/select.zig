const std = @import("std");
const aggregate = @import("aggregate.zig");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const context = @import("context.zig");
const eval = @import("eval.zig");
const os = @import("os.zig");
const rowmap = @import("rowmap.zig");
const schema = @import("schema.zig");
const sorter_module = @import("sorter.zig");
const source_module = @import("source.zig");
const value_module = @import("value.zig");
const window = @import("window.zig");
const Collation = value_module.Collation;
const Context = context.Context;
const Error = os.Error;
const Expr = ast.Expr;
const Pager = @import("pager.zig").Pager;
const RowMap = rowmap.RowMap;
const Value = value_module.Value;

pub const Source = source_module.Source;
pub const ColumnInfo = source_module.ColumnInfo;

// ---- 集約 ----

pub const AggregateCall = struct {
    kind: aggregate.Kind,
    call: ast.Call,
    /// call.order_by の比較方法
    order_keys: []const SortKey = &.{},
    result: Value = .null,
};

/// 集約関数の外で使われる列。グループを代表する行の値を覚えておく
pub const BareColumn = struct {
    source: *Source,
    index: u16,
    value: Value = .null,
};

pub const Aggregation = struct {
    keys: []*Expr = &.{},
    key_collations: []Collation = &.{},
    /// 今のグループのキー
    key_values: []Value = &.{},
    calls: std.ArrayList(*AggregateCall) = .empty,
    bare: std.ArrayList(*BareColumn) = .empty,
    /// min / max が 1 つだけなら、その値を持つ行が代表になる
    representative: ?usize = null,
    /// 条件のない count(*) だけなら、行を読まずに数える
    counts_whole_table: bool = false,
    groups: std.ArrayList(*Group) = .empty,
    position: usize = 0,
    is_reading: bool = false,
    mark: context.Temp.Mark = .{},
    spill: ?*Spill = null,

    const Group = struct {
        keys: []const Value,
        states: []aggregate.State,
        bare: []Value,
    };

    /// グループがメモリーの上限を超えた後に現れたキーの行を、一時ファイルに置く。
    /// 入力を読み終えてから、キーの順に読んで 1 グループずつ集約する。
    /// 行は式を評価し直せる形で持つ: キーの後に、表ごとに NULL 行の印、rowid、使う列が並ぶ
    const Spill = struct {
        gpa: std.mem.Allocator,
        shown: []Shown,
        record: []Value,
        rows: std.ArrayList(SortRow) = .empty,
        storage: context.Temp,
        runs: ?*sorter_module.Runs = null,
        sorter: Sorter = undefined,
        row_position: usize = 0,
        /// 次に集約する行
        pending: ?[]const Value = null,
        /// 集約中の 1 グループの状態を置く
        group_storage: context.Temp,

        const Shown = struct {
            source: *Source,
            /// 表の列と同じ数。使う列にだけ値が入る
            values: []Value,
            saved_scan: @FieldType(Source, "scan") = undefined,
            saved_null: bool = false,
        };

        fn destroy(spill: *Spill) void {
            if (spill.runs) |runs| runs.destroy();
            spill.rows.deinit(spill.gpa);
            spill.storage.deinit();
            spill.group_storage.deinit();
            spill.gpa.destroy(spill);
        }

        fn add(spill: *Spill, key: []const Value) Error!void {
            @memcpy(spill.record[0..key.len], key);
            var position = key.len;
            for (spill.shown) |shown| {
                const source = shown.source;
                spill.record[position] = .fromBool(source.is_null_row);
                spill.record[position + 1] = .null;
                if (source.has_rowid) try source.column(schema.rowid_column, &spill.record[position + 1]);
                position += 2;
                for (source.columns, 0..) |column, i| {
                    if (!column.is_used) continue;
                    try source.column(@intCast(i), &spill.record[position]);
                    position += 1;
                }
            }
            try spill.sorter.add(spill.record[0..key.len], spill.record);
        }

        fn nextRow(spill: *Spill) Error!?[]const Value {
            if (spill.runs) |runs| return runs.next();
            if (spill.row_position == spill.rows.items.len) return null;
            defer spill.row_position += 1;
            return spill.rows.items[spill.row_position].values;
        }

        /// 表が row を返すようにする。先に replaceScans を呼んでおく
        fn show(spill: *Spill, row: []const Value, key_count: usize) void {
            var position = key_count;
            for (spill.shown) |shown| {
                const source = shown.source;
                source.is_null_row = row[position].int != 0;
                source.scan.row.rowid = if (row[position + 1] == .int) row[position + 1].int else 0;
                position += 2;
                for (source.columns, 0..) |column, i| {
                    if (!column.is_used) continue;
                    shown.values[i] = row[position];
                    position += 1;
                }
            }
        }

        fn replaceScans(spill: *Spill) void {
            for (spill.shown) |*shown| {
                const source = shown.source;
                shown.saved_scan = source.scan;
                shown.saved_null = source.is_null_row;
                const table = if (source.scan == .table) source.scan.table.table else null;
                source.scan = .{ .row = .{ .values = shown.values, .rowid_alias = if (table) |known| known.rowid_alias else null, .table = table } };
            }
        }

        fn restoreScans(spill: *Spill) void {
            for (spill.shown) |*shown| {
                shown.source.scan = shown.saved_scan;
                shown.source.is_null_row = shown.saved_null;
            }
        }
    };

    pub fn closeSpill(self: *Aggregation) void {
        if (self.spill) |spill| spill.destroy();
        self.spill = null;
    }

    /// 一時ファイルを作れない DB では null
    fn startSpill(self: *Aggregation, core: *Core, ctx: *Context, arena: std.mem.Allocator, budget: usize) Error!void {
        var shown: std.ArrayList(Spill.Shown) = .empty;
        var width = self.keys.len;
        for (core.loops) |source| {
            if (source.scan == .row) continue;
            try shown.append(arena, .{ .source = source, .values = try arena.alloc(Value, source.columns.len) });
            width += 2;
            for (source.columns) |column| width += @intFromBool(column.is_used);
        }
        const sort_keys = try arena.alloc(SortKey, self.keys.len);
        for (sort_keys, self.key_collations, 0..) |*sort_key, collation, i| {
            sort_key.* = .{ .column = i, .expr = null, .collation = collation, .is_descending = false, .nulls_first = true };
        }
        const record = try arena.alloc(Value, width);
        const spill = try ctx.gpa.create(Spill);
        spill.* = .{ .gpa = ctx.gpa, .shown = shown.items, .record = record, .storage = .{ .gpa = ctx.gpa }, .group_storage = .{ .gpa = ctx.gpa } };
        spill.sorter = .{
            .keys = sort_keys,
            .limit = null,
            .gpa = ctx.gpa,
            .rows = &spill.rows,
            .storage = &spill.storage,
            .runs = &spill.runs,
            .temporary_base = ctx.db.pager.path,
            .budget = budget,
        };
        self.spill = spill;
    }

    fn newGroup(self: *Aggregation, arena: std.mem.Allocator, keys: []const Value) Error!*Group {
        const group = try arena.create(Group);
        group.* = .{
            .keys = keys,
            .states = try arena.alloc(aggregate.State, self.calls.items.len),
            .bare = try arena.alloc(Value, self.bare.items.len),
        };
        for (self.calls.items, group.states) |call, *state| state.* = .init(call.kind);
        @memset(group.bare, .null);
        return group;
    }

    fn addGroup(self: *Aggregation, arena: std.mem.Allocator, keys: []const Value) Error!*Group {
        const group = try self.newGroup(arena, keys);
        try self.groups.append(arena, group);
        return group;
    }

    fn run(self: *Aggregation, core: *Core, ctx: *Context, arena: std.mem.Allocator) Error!void {
        self.closeSpill();
        self.groups = .empty;
        self.position = 0;
        self.is_reading = false;
        if (self.keys.len == 0) {
            const group = try self.addGroup(arena, &.{});
            if (self.counts_whole_table) {
                const table = core.sources[0].scan.table.table;
                const count = try btree.countEntries(&ctx.db.pager, table.root, 0);
                for (group.states) |*state| state.count = @intCast(count);
                return;
            }
            if (self.countsRowsOnly()) {
                var count: i64 = 0;
                while (try core.nextCombination(ctx)) count += 1;
                for (group.states) |*state| state.count = count;
                return;
            }
            var is_first = true;
            while (try core.nextCombination(ctx)) : (is_first = false) {
                try self.stepGroup(ctx, arena, group, is_first);
                if (core.stops_after_match and group.states[0].data.best != .null) break;
            }
            return;
        }
        // 表は大きくなるたびに作り直すので、古い領域をすぐ返せる gpa に置く
        var map: RowMap = .init(self.key_collations);
        defer map.entries.deinit(ctx.gpa);
        const key = try arena.alloc(Value, self.keys.len);
        // グループと、書き出す行の並べ替えとで、cache_size の量の 1/4 ずつを使う
        const pager = &ctx.db.pager;
        const budget = @as(usize, pager.cache_limit) * pager.page_size / 4;
        const group_size = @sizeOf(Group) + 2 * @sizeOf(*Group) + @sizeOf(u32) + (self.keys.len + self.bare.items.len) * @sizeOf(Value) + self.calls.items.len * @sizeOf(aggregate.State);
        const max_groups: usize = if (pager.file == null) std.math.maxInt(usize) else @max(budget / group_size, 1);
        while (try core.nextCombination(ctx)) {
            for (self.keys, key) |expr, *value| value.* = try eval.eval(ctx, expr);
            if (self.groups.items.len >= max_groups) {
                // メモリーにあるグループの行は、そのまま集約する。新しいキーの行だけを書き出す
                if (map.get(key)) |position| {
                    try self.stepGroup(ctx, arena, self.groups.items[position], false);
                    continue;
                }
                if (self.spill == null) try self.startSpill(core, ctx, arena, budget);
                try self.spill.?.add(key);
                continue;
            }
            const slot = try map.getOrPut(ctx.gpa, key);
            if (!slot.found_existing) {
                slot.key_ptr.* = try rowmap.dupeRow(arena, key);
                slot.value_ptr.* = @intCast(self.groups.items.len);
                _ = try self.addGroup(arena, slot.key_ptr.*);
            }
            try self.stepGroup(ctx, arena, self.groups.items[slot.value_ptr.*], !slot.found_existing);
        }
        std.mem.sortUnstable(*Group, self.groups.items, self, lessThanByKeys);
        if (self.spill) |spill| {
            try spill.sorter.finish();
            spill.pending = try spill.nextRow();
        }
    }

    fn compareGroupKeys(self: *const Aggregation, a: []const Value, b: []const Value) std.math.Order {
        for (a, b, self.key_collations) |x, y, collation| {
            const order = value_module.compare(x, y, collation);
            if (order != .eq) return order;
        }
        return .eq;
    }

    /// メモリーのグループと書き出した行のグループを、キーの順に 1 つずつ返す。両者のキーは重ならない
    fn nextGroup(self: *Aggregation, ctx: *Context) Error!?*Group {
        const in_memory = if (self.position < self.groups.items.len) self.groups.items[self.position] else null;
        if (self.spill) |spill| if (spill.pending) |row| {
            const is_before = if (in_memory) |group| self.compareGroupKeys(row[0..self.keys.len], group.keys) == .lt else true;
            if (is_before) return try self.aggregateSpilled(ctx, spill);
        };
        if (in_memory != null) self.position += 1;
        return in_memory;
    }

    fn aggregateSpilled(self: *Aggregation, ctx: *Context, spill: *Spill) Error!*Group {
        spill.group_storage.release(.{});
        const arena = spill.group_storage.allocator();
        const group = try self.newGroup(arena, try rowmap.dupeRow(arena, spill.pending.?[0..self.keys.len]));
        spill.replaceScans();
        defer spill.restoreScans();
        var is_first = true;
        while (spill.pending) |row| : (is_first = false) {
            if (!is_first and self.compareGroupKeys(row[0..self.keys.len], group.keys) != .eq) break;
            spill.show(row, self.keys.len);
            try self.stepGroup(ctx, arena, group, is_first);
            spill.pending = try spill.nextRow();
        }
        return group;
    }

    /// 引数も FILTER もない count(*) だけで、行の値を何も読まないか
    fn countsRowsOnly(self: *const Aggregation) bool {
        for (self.calls.items) |call| {
            if (call.call.args.len != 0 or call.call.filter != null) return false;
        }
        return self.bare.items.len == 0;
    }

    fn lessThanByKeys(self: *Aggregation, a: *Group, b: *Group) bool {
        for (a.keys, b.keys, self.key_collations) |x, y, collation| {
            const order = value_module.compare(x, y, collation);
            if (order != .eq) return order == .lt;
        }
        return false;
    }

    fn stepGroup(self: *Aggregation, ctx: *Context, arena: std.mem.Allocator, group: *Group, is_first: bool) Error!void {
        var is_representative = is_first;
        for (self.calls.items, group.states, 0..) |call, *state, i| {
            const is_updated = try state.step(ctx, arena, call.kind, &call.call);
            if (is_updated and i == self.representative) is_representative = true;
        }
        if (!is_representative) return;
        for (self.bare.items, group.bare) |bare, *kept| {
            var value: Value = undefined;
            try bare.source.column(bare.index, &value);
            kept.* = try value.dupe(arena);
        }
    }

    fn next(self: *Aggregation, ctx: *Context) Error!bool {
        if (self.is_reading) ctx.temp.release(self.mark) else self.mark = ctx.temp.mark();
        self.is_reading = true;
        const group = try self.nextGroup(ctx) orelse return false;
        for (self.calls.items, group.states) |call, *state| {
            if (call.order_keys.len > 0) try state.accumulateOrdered(ctx, call.kind, call.order_keys, call.call.collation);
            call.result = try state.finish(ctx, call.kind);
        }
        for (self.bare.items, group.bare) |bare, value| bare.value = value;
        @memcpy(self.key_values, group.keys);
        return true;
    }
};

// ---- 1 つの SELECT ----

pub const Core = struct {
    op: ast.CompoundOp = .none,
    /// FROM 句での順序
    sources: []*Source = &.{},
    /// 実行時の入れ子の順序。先頭が最も外側
    loops: []*Source = &.{},
    /// どの表にも依存しない WHERE 条件
    constant_terms: []const *Expr = &.{},
    columns: []*Expr = &.{},
    values: []const []*Expr = &.{},
    is_distinct: bool = false,
    aggregation: ?*Aggregation = null,
    having: ?*Expr = null,
    windows: ?*window.Stage = null,
    stops_after_match: bool = false,

    is_started: bool = false,
    /// 今の段階で最も外側のループ。RIGHT JOIN で相手のなかった行を返す段階では、その表の位置になる
    outermost: usize = 0,
    value_position: usize = 0,
    mark: context.Temp.Mark = .{},

    fn open(self: *Core, ctx: *Context, arena: std.mem.Allocator) Error!void {
        self.is_started = false;
        self.value_position = 0;
        self.mark = ctx.temp.mark();
        if (self.aggregation) |aggregation| {
            try aggregation.run(self, ctx, arena);
            self.reset();
            ctx.temp.release(self.mark);
        }
        if (self.windows) |stage| {
            try stage.run(self, ctx, arena);
            self.reset();
            ctx.temp.release(self.mark);
        }
    }

    fn reset(self: *Core) void {
        for (self.loops) |source| source.reset();
    }

    /// 入れ子ループを進め、条件を満たす次の組み合わせに位置付ける
    fn nextCombination(self: *Core, ctx: *Context) Error!bool {
        const loops = self.loops;
        var level: usize = 0;
        if (self.is_started) {
            if (loops.len == 0) return false;
            level = loops.len - 1;
        } else {
            self.is_started = true;
            for (self.constant_terms) |term| if (!try eval.isTrue(ctx, term)) return false;
            if (loops.len == 0) return true;
            self.outermost = 0;
            for (loops) |source| source.matched.clearRetainingCapacity();
            try loops[0].open();
        }
        while (true) {
            if (try loops[level].advance()) {
                if (level + 1 == loops.len) return true;
                level += 1;
                try loops[level].open();
            } else if (level > self.outermost) {
                level -= 1;
            } else {
                level = try self.openUnmatched() orelse return false;
            }
        }
    }

    /// 次の RIGHT JOIN について、相手のなかった行を返し始める
    fn openUnmatched(self: *Core) Error!?usize {
        for (self.loops[self.outermost + 1 ..], self.outermost + 1..) |source, level| {
            if (!source.keeps_unmatched) continue;
            for (self.loops[0..level]) |left| left.is_null_row = true;
            try source.openUnmatched();
            self.outermost = level;
            return level;
        }
        return null;
    }

    /// 次の行へ進む。列の値はまだ計算しない
    fn advance(self: *Core, ctx: *Context) Error!bool {
        if (self.values.len > 0) {
            ctx.temp.release(self.mark);
            self.value_position += 1;
            return self.value_position <= self.values.len;
        }
        const stage = self.windows orelse return self.nextInput(ctx);
        ctx.temp.release(self.mark);
        return stage.next();
    }

    /// ウィンドウ関数を計算する前の、次の行へ進む
    pub fn nextInput(self: *Core, ctx: *Context) Error!bool {
        while (true) {
            const is_present = if (self.aggregation) |aggregation| try aggregation.next(ctx) else try self.nextCombination(ctx);
            if (!is_present) return false;
            const having = self.having orelse return true;
            if (try eval.isTrue(ctx, having)) return true;
        }
    }

    fn evalColumns(self: *const Core, ctx: *Context, row: []Value) Error!void {
        const exprs = if (self.values.len > 0) self.values[self.value_position - 1] else self.columns;
        for (exprs, row) |expr, *value| value.* = try eval.eval(ctx, expr);
    }
};

// ---- 並べ替え ----

pub const SortKey = struct {
    /// 結果の列をそのまま使うなら、その位置
    column: ?usize,
    expr: ?*Expr,
    collation: Collation,
    is_descending: bool,
    nulls_first: bool,
};

pub const SortRow = struct { keys: []const Value, values: []const Value, sequence: usize };

/// キーが等しい行は sequence の順に並べる
pub fn sortByKeys(rows: []SortRow, keys: []const SortKey) void {
    std.mem.sortUnstable(SortRow, rows, keys, lessThanSorted);
}

pub fn compareKeys(sort_keys: []const SortKey, a: []const Value, b: []const Value) std.math.Order {
    for (sort_keys, a, b) |key, x, y| {
        if (x == .null or y == .null) {
            if (x == .null and y == .null) continue;
            return if ((x == .null) == key.nulls_first) .lt else .gt;
        }
        const order = value_module.compare(x, y, key.collation);
        if (order != .eq) return if (key.is_descending) order.invert() else order;
    }
    return .eq;
}

fn lessThanSorted(sort_keys: []const SortKey, a: SortRow, b: SortRow) bool {
    return switch (compareKeys(sort_keys, a.keys, b.keys)) {
        .lt => true,
        .gt => false,
        .eq => a.sequence < b.sequence,
    };
}

/// limit があれば、上位の行だけを残しながら溜める。
/// 溜めた行が budget を超えたら、並べ替えて一時ファイルに書き、メモリーを空ける
const Sorter = struct {
    keys: []const SortKey,
    limit: ?usize,
    gpa: std.mem.Allocator,
    rows: *std.ArrayList(SortRow),
    /// 行の値を置く領域。この並べ替えだけが使う
    storage: *context.Temp,
    runs: *?*sorter_module.Runs,
    /// 一時ファイルの名前の元。null ならメモリーだけで並べ替える
    temporary_base: ?[]const u8,
    budget: usize,
    sequence: usize = 0,
    /// これ以上の行は結果に入らない
    cutoff: ?[]const Value = null,

    const min_buffered_rows = 64;
    const rows_per_budget_check = 64;

    fn add(self: *Sorter, keys: []const Value, row: []const Value) Error!void {
        if (self.limit == 0) return;
        if (self.cutoff) |cutoff| if (compareKeys(self.keys, keys, cutoff) != .lt) return;
        if (self.sequence % rows_per_budget_check == 0 and self.temporary_base != null) {
            if (self.storage.usedBytes() + self.rows.items.len * @sizeOf(SortRow) > self.budget) try self.writeRun();
        }
        const arena = self.storage.allocator();
        const values = try rowmap.dupeRow(arena, row);
        const kept_keys = try arena.alloc(Value, self.keys.len);
        // 結果の列をそのまま使うキーは、複製した行の値を指す。keys のその位置は使わない
        for (self.keys, kept_keys, 0..) |sort_key, *kept, i| {
            kept.* = if (sort_key.column) |column| values[column] else try keys[i].dupe(arena);
        }
        try self.rows.append(self.gpa, .{ .keys = kept_keys, .values = values, .sequence = self.sequence });
        self.sequence += 1;
        const limit = self.limit orelse return;
        if (self.rows.items.len < @max(limit *| 2, min_buffered_rows)) return;
        self.sort();
        self.rows.shrinkRetainingCapacity(@min(limit, self.rows.items.len));
        if (self.rows.items.len == limit) self.cutoff = self.rows.items[limit - 1].keys;
    }

    fn sort(self: *Sorter) void {
        sortByKeys(self.rows.items, self.keys);
    }

    fn writeRun(self: *Sorter) Error!void {
        if (self.rows.items.len == 0) return;
        const runs = self.runs.* orelse created: {
            const created = sorter_module.Runs.create(self.gpa, self.temporary_base.?, self.keys, self.rows.items[0].values.len) catch |err| {
                if (err == error.OutOfMemory) return err;
                // 一時ファイルを作れないときは、メモリーだけで続ける
                self.temporary_base = null;
                return;
            };
            self.runs.* = created;
            break :created created;
        };
        self.sort();
        try runs.writeRun(self.rows.items);
        self.rows.clearRetainingCapacity();
        self.storage.release(.{});
        self.cutoff = null;
    }

    /// 全ての行を加えた後に呼ぶ。一時ファイルを使ったときは、rows は空になり、行は runs から読む
    fn finish(self: *Sorter) Error!void {
        const runs = self.runs.* orelse return self.sort();
        try self.writeRun();
        try runs.startMerge();
    }
};

/// DISTINCT の行がメモリーの上限を超えた後の、まだ返していない行。
/// 上限までの行はハッシュ表に残し、表にない行だけをここに置く。
/// 行は、結果の列、結果の列にない ORDER BY のキー、現れた順の番号を並べたもの。
/// 全ての列で並べ替えて等しい行を 1 つにし、番号で並べ替えて現れた順に戻す
const DistinctSpill = struct {
    gpa: std.mem.Allocator,
    stages: [2]SortBuffer,
    record: []Value,
    sequence: i64 = 0,
    is_reading: bool = false,
    /// 現れた順に戻した行を stages[1] から読むか。false なら stages[0] から等しい行を除きながら読む
    is_ordered: bool = false,
    /// 直前に読んだ行
    current: []const Value = &.{},
    previous_storage: context.Temp,

    fn destroy(spill: *DistinctSpill) void {
        for (&spill.stages) |*stage| stage.close();
        spill.previous_storage.deinit();
        spill.gpa.destroy(spill);
    }
};

/// UNION の全ての SELECT が結果の列の順に行を返すときの併合。行を溜めず、並べ替えもしない。
/// 行ごとの一時領域は、SELECT が次の行へ進むときに解放する。1 つの領域を共有すると、
/// ある SELECT が進むときに他の SELECT の現在の行まで解放するので、SELECT ごとに領域を分ける
const OrderedUnion = struct {
    keys: []const SortKey,
    /// SELECT ごとの一時領域。その SELECT を進める間だけ、Context の一時領域と入れ替える
    temps: []context.Temp = &.{},
    /// SELECT ごとの現在の行。読み終えたら null
    rows: []?[]Value = &.{},
    values: []Value = &.{},
    /// 直前に返した行の値
    output: context.Temp,

    /// position 番目の SELECT の一時領域と、Context の一時領域を入れ替える。もう一度呼ぶと戻る
    fn enter(merge: *OrderedUnion, ctx: *Context, position: usize) void {
        std.mem.swap(context.Temp, &ctx.temp, &merge.temps[position]);
    }

    fn destroy(merge: *OrderedUnion, gpa: std.mem.Allocator) void {
        for (merge.temps) |*temp| temp.deinit();
        gpa.free(merge.temps);
        gpa.free(merge.rows);
        gpa.free(merge.values);
        merge.output.deinit();
        gpa.destroy(merge);
    }
};

/// 行を並べ替えて順に読む。メモリーに収まらない分は、一時ファイルに置く。
/// 中の sorter が自分のフィールドを指すので、start の後は動かさない
pub const SortBuffer = struct {
    rows: std.ArrayList(SortRow) = .empty,
    storage: context.Temp = .{ .gpa = undefined },
    runs: ?*sorter_module.Runs = null,
    sorter: Sorter = undefined,
    position: usize = 0,
    is_started: bool = false,

    /// キーは全て行の列。budget は、メモリーに置く行のバイト数の上限。メモリー上の DB では上限がない。
    /// キーが等しい行は、加えた順に返る
    pub fn start(buffer: *SortBuffer, gpa: std.mem.Allocator, keys: []const SortKey, pager: *const Pager, budget: usize) void {
        buffer.* = .{ .storage = .{ .gpa = gpa }, .is_started = true };
        buffer.sorter = .{
            .keys = keys,
            .limit = null,
            .gpa = gpa,
            .rows = &buffer.rows,
            .storage = &buffer.storage,
            .runs = &buffer.runs,
            .temporary_base = if (pager.file != null) pager.path else null,
            .budget = budget,
        };
    }

    pub fn add(buffer: *SortBuffer, row: []const Value) Error!void {
        return buffer.sorter.add(&.{}, row);
    }

    /// 全ての行を加えた後に呼ぶ
    pub fn finish(buffer: *SortBuffer) Error!void {
        return buffer.sorter.finish();
    }

    /// finish の後に呼ぶ。行が全て一時ファイルにあれば、溜めるのに使った領域を、まだ行のない receiver へ渡す。
    /// 解放して確保し直すと、解放した分がすぐには再利用されず、使用量が重なる
    pub fn handStorageTo(buffer: *SortBuffer, receiver: *SortBuffer) void {
        if (buffer.runs == null) return;
        std.debug.assert(receiver.rows.items.len == 0);
        std.mem.swap(std.ArrayList(SortRow), &buffer.rows, &receiver.rows);
        std.mem.swap(context.Temp, &buffer.storage, &receiver.storage);
    }

    /// finish の後に呼ぶ。行が全て一時ファイルにあれば、溜めるのに使った領域を返す
    pub fn releaseStorage(buffer: *SortBuffer) void {
        if (buffer.runs == null) return;
        buffer.rows.clearAndFree(buffer.sorter.gpa);
        buffer.storage.reset(0);
    }

    /// 返した値は、次の next まで有効
    pub fn next(buffer: *SortBuffer) Error!?[]const Value {
        if (buffer.runs) |runs| return runs.next();
        if (buffer.position == buffer.rows.items.len) return null;
        defer buffer.position += 1;
        return buffer.rows.items[buffer.position].values;
    }

    /// 何度呼んでもよい
    pub fn close(buffer: *SortBuffer) void {
        if (!buffer.is_started) return;
        if (buffer.runs) |runs| runs.destroy();
        buffer.rows.deinit(buffer.sorter.gpa);
        buffer.storage.deinit();
        buffer.* = .{};
    }
};

/// ハッシュ表の行と、書き出す行の並べ替えとで、cache_size の量の 1/4 ずつを使う
fn distinctBudget(pager: *const Pager) usize {
    return @as(usize, pager.cache_limit) * pager.page_size / 4;
}

// ---- 再帰 CTE ----

pub const Recursion = struct {
    initial: *Query,
    step: *Query,
    is_distinct: bool,
    /// 再帰側の FROM 句から見える行。常に 1 行
    current: []const []const Value = &.{},
    current_row: [1][]const Value = undefined,
    /// まだ返していない行。head より前は返した行
    queue: std.ArrayList([]const Value) = .empty,
    head: usize = 0,
    /// 待ち行列の行の置き場所。返した行が半分を超えたら、残りをもう一方へ写して空ける
    storage: [2]context.Temp = .{ .{ .gpa = undefined }, .{ .gpa = undefined } },
    active: u1 = 0,
    seen: RowMap = .init(&.{}),

    const min_rows_to_compact = 64;

    fn deinit(self: *Recursion, gpa: std.mem.Allocator) void {
        self.queue.deinit(gpa);
        for (&self.storage) |*storage| if (storage.chunks.items.len > 0) storage.deinit();
    }

    fn open(self: *Recursion, query: *Query) Error!void {
        for (&self.storage) |*storage| {
            storage.gpa = query.ctx.gpa;
            storage.release(.{});
        }
        self.queue.clearRetainingCapacity();
        self.head = 0;
        self.seen = .init(query.collations);
        try self.enqueue(query, self.initial);
    }

    fn enqueue(self: *Recursion, query: *Query, rows: *Query) Error!void {
        const mark = query.ctx.temp.mark();
        defer query.ctx.temp.release(mark);
        try rows.open();
        defer rows.reset();
        while (try rows.next()) {
            if (self.is_distinct and !try self.seen.insert(query.storage.allocator(), rows.row)) continue;
            try self.queue.append(query.ctx.gpa, try rowmap.dupeRow(self.storage[self.active].allocator(), rows.row));
        }
    }

    /// 返した行は、次の next まで有効
    fn next(self: *Recursion, query: *Query) Error!?[]const Value {
        if (self.head == self.queue.items.len) return null;
        if (self.head >= min_rows_to_compact and self.head * 2 >= self.queue.items.len) try self.compact();
        if (query.sort_keys.len > 0) self.moveSmallestToHead(query.sort_keys);
        const row = self.queue.items[self.head];
        self.head += 1;
        self.current_row[0] = row;
        self.current = &self.current_row;
        try self.enqueue(query, self.step);
        return row;
    }

    fn compact(self: *Recursion) Error!void {
        const target = &self.storage[~self.active];
        const pending = self.queue.items[self.head..];
        // 返した行のほうが多いので、写す先は残りの行と重ならない
        for (pending, self.queue.items[0..pending.len]) |row, *moved| moved.* = try rowmap.dupeRow(target.allocator(), row);
        self.queue.items.len = pending.len;
        self.head = 0;
        self.storage[self.active].release(.{});
        self.active = ~self.active;
    }

    fn moveSmallestToHead(self: *Recursion, sort_keys: []const SortKey) void {
        const pending = self.queue.items[self.head..];
        var smallest: usize = 0;
        for (pending, 0..) |row, i| {
            if (compareColumns(sort_keys, row, pending[smallest]) == .lt) smallest = i;
        }
        const row = pending[smallest];
        std.mem.copyBackwards([]const Value, pending[1 .. smallest + 1], pending[0..smallest]);
        pending[0] = row;
    }
};

pub fn compareColumns(sort_keys: []const SortKey, a: []const Value, b: []const Value) std.math.Order {
    for (sort_keys) |key| {
        const column = key.column.?;
        const order = compareKeys(&.{key}, a[column..][0..1], b[column..][0..1]);
        if (order != .eq) return order;
    }
    return .eq;
}

// ---- 副問い合わせの結果の再利用 ----

/// 外側の行に依存しない副問い合わせは、文の実行ごとに 1 度だけ評価する
pub const SubqueryCache = struct {
    run: u64 = 0,
    content: union(enum) { none, exists: bool, row: []const Value, set: Set, list: []const Value } = .none,

    const Set = struct { map: RowMap, has_null: bool };
};

// ---- 問い合わせ全体 ----

pub const Query = struct {
    ctx: *Context,
    cores: []Core = &.{},
    columns: []ColumnInfo = &.{},
    collations: []Collation = &.{},
    sort_keys: []const SortKey = &.{},
    limit: ?*Expr = null,
    offset: ?*Expr = null,
    recursion: ?*Recursion = null,
    is_correlated: bool = false,
    /// 索引の順序だけで ORDER BY を満たせる
    is_presorted: bool = false,
    /// 見つけた行を後で書き換えるか。表の順に返すと、書き換えでページを順に読める
    finds_target_rows: bool = false,

    /// 直前の next で得た行
    row: []Value = &.{},
    storage: context.Temp,
    cache_storage: context.Temp,
    core_position: usize = 0,
    distinct: RowMap = .init(&.{}),
    /// distinct に置く行の数の上限。一時ファイルを作れない DB では上限がない
    max_distinct_rows: usize = std.math.maxInt(usize),
    /// 返すときに、整数を実数にする列。readAsSource が決める
    real_columns: []const u16 = &.{},
    distinct_spill: ?*DistinctSpill = null,
    remaining: ?u64 = null,
    to_skip: u64 = 0,
    /// 並べ替えや集合演算のために溜めた行
    buffered: ?[]const SortRow = null,
    /// buffered の置き場所。伸びるたびに古い領域を返せるよう、アリーナではなく gpa に置く
    sort_rows: std.ArrayList(SortRow) = .empty,
    /// 並べ替える行の値の置き場所
    sort_storage: context.Temp,
    /// 並べ替えがメモリーに収まらなかったときの、一時ファイルの行
    runs: ?*sorter_module.Runs = null,
    /// runs の行が UNION の行か。等しい行が隣り合うので、読むときに 1 つにする
    merges_union: bool = false,
    /// UNION の全ての SELECT が、結果の列の順に行を返すか。プランナーが決める
    reads_union_in_order: bool = false,
    ordered_union: ?*OrderedUnion = null,
    buffer_position: usize = 0,
    materialized: ?[]const []const Value = null,
    materialized_run: u64 = 0,

    pub fn deinit(self: *Query) void {
        for (self.cores) |core| {
            for (core.sources) |source| source.deinit();
        }
        self.storage.deinit();
        self.cache_storage.deinit();
        if (self.recursion) |recursion| recursion.deinit(self.ctx.gpa);
        self.closeRuns();
        self.sort_storage.deinit();
        self.sort_rows.deinit(self.ctx.gpa);
        self.distinct.entries.deinit(self.ctx.gpa);
    }

    /// カーソルを閉じ、ページのピンを外す
    pub fn reset(self: *Query) void {
        for (self.cores) |*core| core.reset();
        self.closeRuns();
    }

    fn closeRuns(self: *Query) void {
        if (self.runs) |runs| runs.destroy();
        self.runs = null;
        self.merges_union = false;
        if (self.ordered_union) |merge| merge.destroy(self.ctx.gpa);
        self.ordered_union = null;
        self.closeDistinctSpill();
        for (self.cores) |*core| if (core.windows) |stage| stage.close();
        for (self.cores) |*core| if (core.aggregation) |aggregation| aggregation.closeSpill();
    }

    /// 副問い合わせの 1 回の評価を終える。相関副問い合わせは外側の行ごとに開き直すので、根のページを持ち続ける。
    /// 持ち続けたページは、文の終わりに Statement が reset で手放す
    fn finish(self: *Query) void {
        if (!self.is_correlated) return self.reset();
        for (self.cores) |*core| {
            for (core.loops) |source| source.park();
        }
    }

    pub fn open(self: *Query) Error!void {
        self.storage.release(.{});
        self.sort_storage.release(.{});
        self.closeRuns();
        self.sort_rows.clearRetainingCapacity();
        self.buffered = null;
        self.buffer_position = 0;
        self.core_position = 0;
        self.remaining = null;
        self.to_skip = 0;
        if (self.limit) |limit| {
            const count = try self.evalLimit(limit);
            if (count >= 0) self.remaining = @intCast(count);
        }
        if (self.offset) |offset| self.to_skip = @intCast(@max(0, try self.evalLimit(offset)));
        if (self.recursion) |recursion| return recursion.open(self);
        if (self.remaining == 0) return;

        const is_union_all = for (self.cores[1..]) |core| {
            if (core.op != .union_all) break false;
        } else true;
        if (!is_union_all) {
            const keys = try self.unionKeys(self.storage.allocator()) orelse return self.combine();
            return if (self.reads_union_in_order) self.openOrderedUnion(keys) else self.sortUnion(keys);
        }
        if (self.sort_keys.len > 0 and !self.is_presorted) return self.sortRows();
        try self.openCore(&self.cores[0]);
    }

    /// 表を走査している間は true。行ごとの一時領域は、次の行へ進むときに Source が解放する。
    /// 呼び出し側が open の直後の位置まで解放すると、内側の表を開いたときの値まで失う
    pub fn releasesRowsLate(self: *const Query) bool {
        return self.buffered == null and self.runs == null and self.ordered_union == null and self.cores.len > 0 and self.cores[self.core_position].loops.len > 0;
    }

    fn evalLimit(self: *Query, expr: *const Expr) Error!i64 {
        const value = try value_module.applyAffinity(try eval.eval(self.ctx, expr), .integer, self.ctx.arena());
        return if (value == .int) value.int else self.ctx.db.fail(error.Sql, "datatype mismatch", .{});
    }

    pub fn next(self: *Query) Error!bool {
        while (true) {
            if (self.remaining == 0) return false;
            if (!try self.produce()) return false;
            if (self.to_skip > 0) {
                self.to_skip -= 1;
                continue;
            }
            if (self.remaining) |*remaining| remaining.* -= 1;
            for (self.real_columns) |column| switch (self.row[column]) {
                .int => |int| self.row[column] = .{ .real = @floatFromInt(int) },
                else => {},
            };
            return true;
        }
    }

    /// FROM 句の副問い合わせ、ビュー、CTE として読むことを伝える。
    /// SQLite は、UNION などでつないだ SELECT の式のうち、左から最初に親和性を持つ式が REAL の列で、
    /// ほかの SELECT の式が文字列にならないとき、その列の整数を実数として返す
    pub fn readAsSource(self: *Query, arena: std.mem.Allocator) Error!void {
        var arms: std.ArrayList([]const *Expr) = .empty;
        if (self.recursion) |recursion| {
            try recursion.initial.appendArms(arena, &arms);
            try recursion.step.appendArms(arena, &arms);
        } else try self.appendArms(arena, &arms);
        if (arms.items.len < 2) return;
        for (arms.items) |arm| if (arm.len < self.columns.len) return;
        var found: std.ArrayList(u16) = .empty;
        columns: for (0..self.columns.len) |column| {
            var affinity: ?value_module.Affinity = null;
            for (arms.items) |arm| {
                if (affinity == null) {
                    affinity = eval.affinityOf(arm[column]);
                    if (affinity != null) continue;
                }
                if (mayBeText(arm[column])) continue :columns;
            }
            if (affinity == .real and arms.items[0][column].* != .cast) try found.append(arena, @intCast(column));
        }
        self.real_columns = found.items;
    }

    fn appendArms(self: *const Query, arena: std.mem.Allocator, arms: *std.ArrayList([]const *Expr)) Error!void {
        for (self.cores) |core| {
            if (core.values.len > 0) try arms.appendSlice(arena, core.values) else try arms.append(arena, core.columns);
        }
    }

    fn isNumeric(affinity: ?value_module.Affinity) bool {
        return if (affinity) |known| known.isNumeric() else false;
    }

    /// 式の値が文字列になることがあるか。関数や副問い合わせの結果は、文字列になることがあるとみなす
    fn mayBeText(expr: *const Expr) bool {
        return switch (expr.*) {
            .literal => |value| value == .text,
            .column => |column| !isNumeric(column.source.columnAffinity(column.index)),
            .group_value => |group| group.is_computed or !isNumeric(group.affinity),
            .unary => |unary| unary.op == .plus and mayBeText(unary.operand),
            .binary => |binary| binary.op == .concat,
            .in_list, .in_select, .exists => false,
            .case => |case| {
                for (case.branches) |branch| if (mayBeText(branch.then)) return true;
                return if (case.otherwise) |otherwise| mayBeText(otherwise) else false;
            },
            .cast => |cast| !cast.affinity.isNumeric(),
            .collate => |collate| mayBeText(collate.operand),
            else => true,
        };
    }

    fn produce(self: *Query) Error!bool {
        if (self.buffered) |rows| {
            if (self.buffer_position == rows.len) return false;
            @memcpy(self.row, rows[self.buffer_position].values);
            self.buffer_position += 1;
            return true;
        }
        if (self.ordered_union) |merge| return self.nextOfOrderedUnion(merge);
        if (self.runs) |runs| {
            if (self.merges_union) return self.nextOfUnion(runs);
            @memcpy(self.row, try runs.next() orelse return false);
            return true;
        }
        if (self.recursion) |recursion| {
            const row = try recursion.next(self) orelse return false;
            @memcpy(self.row, row);
            return true;
        }
        while (true) {
            const core = &self.cores[self.core_position];
            if (try self.nextOfCore(core)) return true;
            core.reset();
            if (self.core_position + 1 == self.cores.len) return false;
            self.core_position += 1;
            try self.openCore(&self.cores[self.core_position]);
        }
    }

    fn openCore(self: *Query, core: *Core) Error!void {
        self.distinct.entries.clearRetainingCapacity();
        self.distinct.context = .{ .collations = self.collations };
        self.closeDistinctSpill();
        if (core.is_distinct) {
            const pager = &self.ctx.db.pager;
            const row_size = 2 * (@sizeOf([]const Value) + @sizeOf(u32)) + self.row.len * @sizeOf(Value);
            self.max_distinct_rows = if (pager.file == null) std.math.maxInt(usize) else @max(distinctBudget(pager) / row_size, 1);
        }
        try core.open(self.ctx, self.storage.allocator());
    }

    fn closeDistinctSpill(self: *Query) void {
        if (self.distinct_spill) |spill| spill.destroy();
        self.distinct_spill = null;
    }

    fn nextOfCore(self: *Query, core: *Core) Error!bool {
        if (self.distinct_spill) |spill| if (spill.is_reading) return self.nextOfDistinctSpill(spill);
        while (try core.advance(self.ctx)) {
            try core.evalColumns(self.ctx, self.row);
            if (!core.is_distinct) return true;
            if (self.distinct_spill) |spill| {
                if (self.distinct.get(self.row) == null) try self.addToDistinctSpill(spill);
                continue;
            }
            // 表は大きくなるたびに作り直すので、古い領域をすぐ返せる gpa に置く
            const entry = try self.distinct.getOrPut(self.ctx.gpa, self.row);
            if (entry.found_existing) continue;
            entry.key_ptr.* = try rowmap.dupeRow(self.storage.allocator(), self.row);
            if (self.distinct.entries.count() >= self.max_distinct_rows) try self.startDistinctSpill();
            return true;
        }
        const spill = self.distinct_spill orelse return false;
        try self.dedupeDistinctSpill(spill);
        return self.nextOfDistinctSpill(spill);
    }

    /// 並べ替えのキーを式から求めるか。インデックスの順で ORDER BY を満たすときは求めない
    fn evaluatesSortKeys(self: *const Query) bool {
        return self.sort_keys.len > 0 and !self.is_presorted;
    }

    fn startDistinctSpill(self: *Query) Error!void {
        const gpa = self.ctx.gpa;
        const arena = self.storage.allocator();
        const pager = &self.ctx.db.pager;
        const width = self.row.len;
        var record_width = width + 1;
        if (self.evaluatesSortKeys()) for (self.sort_keys) |key| {
            if (key.column == null) record_width += 1;
        };
        const keys = try arena.alloc(SortKey, width + 1);
        for (keys[0..width], self.collations, 0..) |*key, collation, column| {
            key.* = .{ .column = column, .expr = null, .collation = collation, .is_descending = false, .nulls_first = true };
        }
        keys[width] = .{ .column = record_width - 1, .expr = null, .collation = .binary, .is_descending = false, .nulls_first = true };
        const spill = try gpa.create(DistinctSpill);
        spill.* = .{
            .gpa = gpa,
            .stages = .{ .{}, .{} },
            .record = try arena.alloc(Value, record_width),
            .previous_storage = .{ .gpa = gpa },
        };
        spill.stages[0].start(gpa, keys[0..width], pager, distinctBudget(pager));
        spill.stages[1].start(gpa, keys[width..], pager, distinctBudget(pager));
        self.distinct_spill = spill;
    }

    fn addToDistinctSpill(self: *Query, spill: *DistinctSpill) Error!void {
        const width = self.row.len;
        const record = spill.record;
        @memcpy(record[0..width], self.row);
        var position = width;
        if (self.evaluatesSortKeys()) for (self.sort_keys) |key| {
            if (key.column != null) continue;
            record[position] = try eval.eval(self.ctx, key.expr.?);
            position += 1;
        };
        record[position] = .{ .int = spill.sequence };
        spill.sequence += 1;
        try spill.stages[0].add(record);
    }

    fn dedupeDistinctSpill(self: *Query, spill: *DistinctSpill) Error!void {
        const sorted = &spill.stages[0];
        const ordered = &spill.stages[1];
        try sorted.finish();
        sorted.releaseStorage();
        spill.is_reading = true;
        // 全ての行を調べ終えたので、ハッシュ表はもう使わない
        self.distinct.entries.clearAndFree(self.ctx.gpa);
        // この後で ORDER BY の並べ替えをするなら、現れた順に戻さなくてよい
        if (self.evaluatesSortKeys()) return;
        while (try self.nextUnique(spill)) |record| try ordered.add(record);
        sorted.close();
        try ordered.finish();
        spill.is_ordered = true;
    }

    /// 全ての列で並べ替えた行から、等しい行を除いて返す。等しい行は現れた順に並んでいるので、最初の行を残す
    fn nextUnique(self: *Query, spill: *DistinctSpill) Error!?[]const Value {
        while (try spill.stages[0].next()) |found| {
            if (spill.current.len > 0 and self.isSameRow(spill.current, found)) continue;
            spill.previous_storage.release(.{});
            spill.current = try rowmap.dupeRow(spill.previous_storage.allocator(), found);
            return spill.current;
        }
        return null;
    }

    fn nextOfDistinctSpill(self: *Query, spill: *DistinctSpill) Error!bool {
        spill.current = (if (spill.is_ordered) try spill.stages[1].next() else try self.nextUnique(spill)) orelse return false;
        @memcpy(self.row, spill.current[0..self.row.len]);
        return true;
    }

    /// 直前の行の、並べ替えのキー
    fn evalSortKeys(self: *Query, keys: []Value) Error!void {
        // 書き出した行は元の表の行と対応していないので、書き出すときに求めた値を使う
        const spilled: ?[]const Value = if (self.distinct_spill) |spill| (if (spill.is_reading) spill.current else null) else null;
        var position = self.row.len;
        for (self.sort_keys, keys) |sort_key, *key| {
            if (sort_key.column) |column| {
                key.* = self.row[column];
            } else if (spilled) |record| {
                key.* = record[position];
                position += 1;
            } else key.* = try eval.eval(self.ctx, sort_key.expr.?);
        }
    }

    fn sortRows(self: *Query) Error!void {
        const arena = self.storage.allocator();
        const limit: ?usize = if (self.remaining) |remaining| std.math.cast(usize, remaining +| self.to_skip) else null;
        const pager = &self.ctx.db.pager;
        var sorter: Sorter = .{
            .keys = self.sort_keys,
            .limit = limit,
            .gpa = self.ctx.gpa,
            .rows = &self.sort_rows,
            .storage = &self.sort_storage,
            .runs = &self.runs,
            .temporary_base = if (pager.file != null) pager.path else null,
            .budget = @as(usize, pager.cache_limit) * pager.page_size,
        };
        const keys = try arena.alloc(Value, self.sort_keys.len);
        const mark = self.ctx.temp.mark();
        for (self.cores) |*core| {
            try self.openCore(core);
            while (try self.nextOfCore(core)) {
                try self.evalSortKeys(keys);
                try sorter.add(keys, self.row);
            }
            core.reset();
            self.ctx.temp.release(mark);
        }
        try sorter.finish();
        if (self.runs == null) self.buffered = sorter.rows.items;
    }

    /// UNION だけをつないだ問い合わせを並べ替えるキー。全ての列で並べ替えると、等しい行が隣り合う。
    /// ORDER BY のキーを先頭に置くので、結果は ORDER BY の順にもなる。
    /// ORDER BY の照合順序が列と違うと、等しい行が隣り合わない。そのときは null
    pub fn unionKeys(self: *const Query, arena: std.mem.Allocator) Error!?[]const SortKey {
        for (self.cores[1..]) |core| if (core.op != .@"union") return null;
        var keys: std.ArrayList(SortKey) = .empty;
        try keys.ensureTotalCapacity(arena, self.sort_keys.len + self.columns.len);
        for (self.sort_keys) |key| {
            if (key.collation != self.collations[key.column.?]) return null;
            keys.appendAssumeCapacity(key);
        }
        columns: for (self.collations, 0..) |collation, column| {
            for (self.sort_keys) |key| if (key.column.? == column) continue :columns;
            keys.appendAssumeCapacity(.{ .column = column, .expr = null, .collation = collation, .is_descending = false, .nulls_first = true });
        }
        return keys.items;
    }

    /// 行の最後に、何番目の SELECT の行かを足して並べ替える
    fn sortUnion(self: *Query, keys: []const SortKey) Error!void {
        const arena = self.storage.allocator();
        const pager = &self.ctx.db.pager;
        var sorter: Sorter = .{
            .keys = keys,
            .limit = null,
            .gpa = self.ctx.gpa,
            .rows = &self.sort_rows,
            .storage = &self.sort_storage,
            .runs = &self.runs,
            .temporary_base = if (pager.file != null) pager.path else null,
            .budget = @as(usize, pager.cache_limit) * pager.page_size,
        };
        const width = self.row.len;
        const row = try arena.alloc(Value, width + 1);
        const key_values = try arena.alloc(Value, keys.len);
        const mark = self.ctx.temp.mark();
        for (self.cores, 0..) |*core, position| {
            try self.openCore(core);
            row[width] = .{ .int = @intCast(position) };
            while (try self.nextOfCore(core)) {
                @memcpy(row[0..width], self.row);
                for (keys, key_values) |key, *value| value.* = self.row[key.column.?];
                try sorter.add(key_values, row);
            }
            core.reset();
            self.ctx.temp.release(mark);
        }
        try sorter.finish();
        self.merges_union = true;
        if (self.runs != null) return;
        const rows = self.sort_rows.items;
        var kept: usize = 0;
        for (rows) |found| {
            if (kept == 0 or !self.isSameRow(rows[kept - 1].values, found.values)) {
                kept += 1;
            } else if (rows[kept - 1].values[width].int >= found.values[width].int) continue;
            rows[kept - 1] = found;
        }
        for (rows[0..kept]) |*found| found.values = found.values[0..width];
        self.buffered = rows[0..kept];
    }

    fn isSameRow(self: *const Query, a: []const Value, b: []const Value) bool {
        const width = self.row.len;
        return self.distinct.context.eql(a[0..width], b[0..width]);
    }

    /// 等しい行は、SELECT の順、その中では現れた順に並んでいる。
    /// 1 と 1.0 のように表記の異なる等しい行は、最も右の SELECT の最初の行を返す
    fn nextOfUnion(self: *Query, runs: *sorter_module.Runs) Error!bool {
        // 並べ替えが一時ファイルを使った後は、sort_storage は空いている
        self.sort_storage.release(.{});
        const arena = self.sort_storage.allocator();
        const width = self.row.len;
        var chosen = try rowmap.dupeRow(arena, try runs.next() orelse return false);
        while (try runs.next()) |found| {
            if (!self.isSameRow(chosen, found)) {
                runs.unread();
                break;
            }
            if (found[width].int > chosen[width].int) chosen = try rowmap.dupeRow(arena, found);
        }
        @memcpy(self.row, chosen[0..width]);
        return true;
    }

    fn openOrderedUnion(self: *Query, keys: []const SortKey) Error!void {
        const gpa = self.ctx.gpa;
        const count = self.cores.len;
        const width = self.row.len;
        self.distinct.context = .{ .collations = self.collations };
        const merge = try gpa.create(OrderedUnion);
        merge.* = .{ .keys = keys, .output = .{ .gpa = gpa } };
        self.ordered_union = merge;
        merge.temps = try gpa.alloc(context.Temp, count);
        for (merge.temps) |*temp| temp.* = .{ .gpa = gpa };
        merge.rows = try gpa.alloc(?[]Value, count);
        @memset(merge.rows, null);
        merge.values = try gpa.alloc(Value, count * width);
        for (self.cores, 0..) |*core, position| {
            {
                merge.enter(self.ctx, position);
                defer merge.enter(self.ctx, position);
                try self.openCore(core);
            }
            try self.advanceInOrderedUnion(merge, position);
        }
    }

    /// 行を進める処理は nextOfCore を通す。Core の関数を直接呼ぶと、呼び出し元が増えてインライン展開されなくなり、
    /// 複合でない SELECT まで遅くなる (相関副問い合わせで約 1.4 倍)
    fn advanceInOrderedUnion(self: *Query, merge: *OrderedUnion, position: usize) Error!void {
        const width = self.row.len;
        merge.enter(self.ctx, position);
        defer merge.enter(self.ctx, position);
        merge.rows[position] = null;
        if (!try self.nextOfCore(&self.cores[position])) return;
        const row = merge.values[position * width ..][0..width];
        @memcpy(row, self.row);
        merge.rows[position] = row;
    }

    fn nextOfOrderedUnion(self: *Query, merge: *OrderedUnion) Error!bool {
        var chosen: ?[]const Value = null;
        // 等しい行は、最も右の SELECT の行を返す
        for (merge.rows) |row| {
            const found = row orelse continue;
            if (chosen == null or compareColumns(merge.keys, found, chosen.?) != .gt) chosen = found;
        }
        merge.output.release(.{});
        const returned = try rowmap.dupeRow(merge.output.allocator(), chosen orelse return false);
        for (0..merge.rows.len) |position| {
            while (merge.rows[position]) |row| {
                if (!self.isSameRow(returned, row)) break;
                try self.advanceInOrderedUnion(merge, position);
            }
        }
        @memcpy(self.row, returned);
        return true;
    }

    /// UNION / INTERSECT / EXCEPT を左から順に適用する
    fn combine(self: *Query) Error!void {
        const arena = self.storage.allocator();
        const gpa = self.ctx.gpa;
        const rows = &self.sort_rows;
        const column_keys = try arena.alloc(SortKey, self.columns.len);
        for (column_keys, self.collations, 0..) |*key, collation, i| {
            key.* = .{ .column = i, .expr = null, .collation = collation, .is_descending = false, .nulls_first = true };
        }
        const mark = self.ctx.temp.mark();
        for (self.cores) |*core| {
            const arriving_start = rows.items.len;
            var arriving: RowMap = .init(self.collations);
            try self.openCore(core);
            while (try self.nextOfCore(core)) {
                if (core.op == .intersect or core.op == .except) {
                    _ = try arriving.insert(arena, self.row);
                } else {
                    const copy = try rowmap.dupeRow(arena, self.row);
                    try rows.append(gpa, .{ .keys = copy, .values = copy, .sequence = rows.items.len });
                }
            }
            core.reset();
            self.ctx.temp.release(mark);
            switch (core.op) {
                .none, .union_all => {},
                .@"union" => dedupe(rows, column_keys, arriving_start),
                .intersect, .except => {
                    dedupe(rows, column_keys, arriving_start);
                    var kept: usize = 0;
                    for (rows.items[0..@min(arriving_start, rows.items.len)]) |row| {
                        if ((arriving.get(row.values) != null) != (core.op == .intersect)) continue;
                        rows.items[kept] = row;
                        kept += 1;
                    }
                    rows.shrinkRetainingCapacity(kept);
                },
            }
        }
        if (self.sort_keys.len > 0) {
            for (rows.items, 0..) |*row, i| {
                const keys = try arena.alloc(Value, self.sort_keys.len);
                for (self.sort_keys, keys) |sort_key, *key| key.* = row.values[sort_key.column.?];
                row.keys = keys;
                row.sequence = i;
            }
            sortByKeys(rows.items, self.sort_keys);
        } else if (self.cores[self.cores.len - 1].op == .union_all) {
            // SQLite は UNION ALL だけでない複合 SELECT の結果を、全ての列の順に返す。
            // 最後が UNION ALL でなければ、dedupe が並べ替えている
            sortByKeys(rows.items, column_keys);
        }
        self.buffered = rows.items;
    }

    /// 1 と 1.0 のように表記の異なる等しい行は、右側の SELECT の行を残す。同じ側なら先の行を残す
    fn dedupe(rows: *std.ArrayList(SortRow), column_keys: []const SortKey, arriving_start: usize) void {
        sortByKeys(rows.items, column_keys);
        var kept: usize = 0;
        for (rows.items) |row| {
            if (kept == 0 or compareKeys(column_keys, rows.items[kept - 1].keys, row.keys) != .eq) {
                kept += 1;
            } else if (rows.items[kept - 1].sequence >= arriving_start or row.sequence < arriving_start) continue;
            rows.items[kept - 1] = row;
        }
        rows.shrinkRetainingCapacity(kept);
        for (rows.items) |*row| row.sequence = 0;
    }

    /// 残りの行を全てメモリに読み出す。以後の next はファイルに触れない
    pub fn drain(self: *Query) Error!void {
        const arena = self.storage.allocator();
        const current = try rowmap.dupeRow(arena, self.row);
        var rows: std.ArrayList(SortRow) = .empty;
        while (try self.next()) {
            try rows.append(arena, .{ .keys = &.{}, .values = try rowmap.dupeRow(arena, self.row), .sequence = 0 });
        }
        self.reset();
        @memcpy(self.row, current);
        self.remaining = null;
        self.to_skip = 0;
        self.buffered = rows.items;
        self.buffer_position = 0;
    }

    /// FROM 句の副問い合わせとして、全ての行を返す
    pub fn materialize(self: *Query) Error![]const []const Value {
        if (self.materialized) |rows| if (!self.is_correlated and self.materialized_run == self.ctx.run) return rows;
        self.cache_storage.release(.{});
        const arena = self.cache_storage.allocator();
        var rows: std.ArrayList([]const Value) = .empty;
        const mark = self.ctx.temp.mark();
        defer self.ctx.temp.release(mark);
        try self.open();
        while (try self.next()) try rows.append(arena, try rowmap.dupeRow(arena, self.row));
        self.reset();
        self.materialized = rows.items;
        self.materialized_run = self.ctx.run;
        return rows.items;
    }

    // ---- 式の中の副問い合わせ ----

    fn prepareCache(self: *Query, subquery: *ast.Subquery) Error!bool {
        if (!self.is_correlated and subquery.cache.run == self.ctx.run) return true;
        self.cache_storage.release(.{});
        subquery.cache = .{};
        return false;
    }

    pub fn exists(self: *Query, subquery: *ast.Subquery) Error!bool {
        if (!try self.prepareCache(subquery)) {
            const mark = self.ctx.temp.mark();
            defer self.ctx.temp.release(mark);
            try self.open();
            defer self.finish();
            const is_found = try self.next();
            subquery.cache = .{ .run = self.ctx.run, .content = .{ .exists = is_found } };
        }
        return subquery.cache.content.exists;
    }

    /// 行がなければ、全ての列が NULL の行を返す
    pub fn firstRow(self: *Query, subquery: *ast.Subquery) Error![]const Value {
        if (!try self.prepareCache(subquery)) {
            const arena = self.cache_storage.allocator();
            const mark = self.ctx.temp.mark();
            defer self.ctx.temp.release(mark);
            try self.open();
            defer self.finish();
            if (!try self.next()) @memset(self.row, .null);
            subquery.cache = .{ .run = self.ctx.run, .content = .{ .row = try rowmap.dupeRow(arena, self.row) } };
        }
        return subquery.cache.content.row;
    }

    pub fn scalar(self: *Query, subquery: *ast.Subquery) Error!Value {
        const value = (try self.firstRow(subquery))[0];
        // 相関副問い合わせの領域は、次の評価で再利用される
        return if (self.is_correlated) value.dupe(self.ctx.arena()) else value;
    }

    pub fn contains(self: *Query, subquery: *ast.Subquery, operand: []const Value, comparisons: []const ast.Comparison) Error!?bool {
        if (!try self.prepareCache(subquery)) {
            const arena = self.cache_storage.allocator();
            const mark = self.ctx.temp.mark();
            defer self.ctx.temp.release(mark);
            const collations = try arena.alloc(Collation, self.columns.len);
            for (collations, comparisons) |*collation, comparison| collation.* = comparison.collation;
            var set: RowMap = .init(collations);
            var has_null = false;
            try self.open();
            defer self.finish();
            while (try self.next()) {
                for (self.row, comparisons) |*value, comparison| {
                    if (value.* == .null) has_null = true;
                    value.* = try eval.convert(self.ctx, value.*, comparison);
                }
                _ = try set.insert(arena, self.row);
            }
            subquery.cache = .{ .run = self.ctx.run, .content = .{ .set = .{ .map = set, .has_null = has_null } } };
        }
        const set = &subquery.cache.content.set;
        if (set.map.entries.count() == 0) return false;
        var has_null = set.has_null;
        const converted = try self.ctx.arena().alloc(Value, operand.len);
        for (operand, converted, comparisons) |value, *target, comparison| {
            if (value == .null) has_null = true;
            target.* = try eval.convert(self.ctx, value, comparison);
        }
        const is_found = set.map.get(converted) != null;
        if (!has_null) return is_found;
        if (is_found and !hasNull(converted)) return true;
        if (converted.len == 1) return null;
        // 行の比較では、NULL 以外の列が食い違う行は「等しくない」と決まる
        var rows = set.map.entries.keyIterator();
        while (rows.next()) |row| {
            const could_match = for (row.*, converted, comparisons) |x, y, comparison| {
                if (x != .null and y != .null and value_module.compare(x, y, comparison.collation) != .eq) break false;
            } else true;
            if (could_match) return null;
        }
        return false;
    }

    fn hasNull(row: []const Value) bool {
        for (row) |value| if (value == .null) return true;
        return false;
    }

    pub fn columnValues(self: *Query, subquery: *ast.Subquery) Error![]const Value {
        if (!try self.prepareCache(subquery)) {
            const arena = self.cache_storage.allocator();
            const mark = self.ctx.temp.mark();
            defer self.ctx.temp.release(mark);
            var values: std.ArrayList(Value) = .empty;
            try self.open();
            defer self.finish();
            while (try self.next()) try values.append(arena, try self.row[0].dupe(arena));
            subquery.cache = .{ .run = self.ctx.run, .content = .{ .list = values.items } };
        }
        return subquery.cache.content.list;
    }
};
