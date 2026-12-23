const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const eval = @import("eval.zig");
const foreign_key = @import("foreign_key.zig");
const os = @import("os.zig");
const program = @import("program.zig");
const record = @import("record.zig");
const rowmap = @import("rowmap.zig");
const schema = @import("schema.zig");
const select = @import("select.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Context = @import("context.zig").Context;
const Source = @import("source.zig").Source;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Expr = ast.Expr;
const Value = value_module.Value;
const rowid_column = schema.rowid_column;

/// WITHOUT ROWID の表では、rowid は意味を持たない
pub const Row = struct { rowid: i64, values: []Value };

/// 行を特定する値。WITHOUT ROWID の表では主キー
pub const Identity = union(enum) { rowid: i64, key: []const Value };

const IndexWriter = struct {
    index: *const schema.Index,
    cursor: btree.Cursor,
    /// 式インデックスの式。単純な列なら null
    exprs: []?*Expr,
    where: ?*Expr,

    /// 部分インデックスの対象外か、表の本体なら null
    pub fn keyOf(self: *const IndexWriter, writer: *TableWriter, row: Row) Error!?[]Value {
        if (self.index.isClustered()) return null;
        const ctx = writer.ctx;
        writer.checked.scan.row.show(row.rowid, row.values);
        ctx.deterministic_in = "an index";
        defer ctx.deterministic_in = null;
        if (self.where) |where| if (!try eval.isTrue(ctx, where)) return null;
        const key = try ctx.arena().alloc(Value, self.index.fields.len);
        for (self.index.fields, key, 0..) |field, *value, i| {
            value.* = if (field) |column| writer.storedValue(row, column) else try eval.eval(ctx, self.exprs[i].?);
        }
        return key;
    }

    /// キーを計算しなくても、更新で変わらないとわかるか
    fn isUnaffected(self: *const IndexWriter, old: Row, new: Row) bool {
        if (self.where != null) return false;
        for (self.index.fields) |field| {
            const column = field orelse return false;
            const is_same = if (column == rowid_column) old.rowid == new.rowid else isSameStorage(old.values[column], new.values[column]);
            if (!is_same) return false;
        }
        return true;
    }

    /// 文字列と BLOB は、同じ領域を指すときだけ同じとみなす
    fn isSameStorage(a: Value, b: Value) bool {
        return switch (a) {
            .null => b == .null,
            .int => |int| b == .int and int == b.int,
            .real => |real| b == .real and real == b.real,
            .text => |text| b == .text and text.ptr == b.text.ptr and text.len == b.text.len,
            .blob => |blob| b == .blob and blob.ptr == b.blob.ptr and blob.len == b.blob.len,
        };
    }

    fn findConflict(self: *IndexWriter, writer: *TableWriter, key: []const Value) Error!?Identity {
        const prefix = key[0..self.index.columns.len];
        for (prefix) |value| if (value == .null) return null;
        if (!try self.cursor.seekKeyForward(prefix, .before_equal) or !try self.cursor.matchesKey(prefix)) return null;
        const arena = writer.ctx.arena();
        var values: std.ArrayList(Value) = .empty;
        const payload = try self.cursor.payload();
        const bytes = try arena.alloc(u8, payload.total);
        try btree.readPayload(self.cursor.pager, payload, bytes);
        try record.decodeAll(arena, bytes, &values);
        if (values.items.len != self.index.fields.len) return error.Corrupt;
        const identity = try arena.alloc(Value, self.index.identity.len);
        for (self.index.identity, identity) |position, *value| value.* = values.items[position];
        if (writer.table.clustered == null and identity[0] != .int) return error.Corrupt;
        return writer.toIdentity(identity);
    }

    pub fn insert(self: *IndexWriter, writer: *TableWriter, key: []const Value) Error!void {
        try record.encode(writer.ctx.gpa, writer.buffer, key);
        try self.cursor.insertKey(key, writer.buffer.items);
    }

    pub fn contains(self: *IndexWriter, key: []const Value) Error!bool {
        return try self.cursor.seekKeyForward(key, .before_equal) and try self.cursor.matchesKey(key);
    }

    fn remove(self: *IndexWriter, key: []const Value) Error!void {
        if (!try self.contains(key)) return error.Corrupt;
        try self.cursor.deleteCurrent();
    }
};

/// REAL 列の値が整数で正確に表せるなら、ファイル上では短い整数として保存する
fn storedForm(value: Value, affinity: value_module.Affinity) Value {
    if (value != .real or affinity != .real) return value;
    const limit = 1 << 47;
    const int = value_module.exactInt(value.real) orelse return value;
    const is_negative_zero = int == 0 and std.math.signbit(value.real);
    return if (int > -limit and int < limit and !is_negative_zero) .{ .int = int } else value;
}

pub const Outcome = union(enum) {
    written,
    ignored,
    /// UPSERT の対象になる既存の行
    conflict: struct { identity: Identity, upsert: *const ast.Upsert },
};

/// テーブルと、そのインデックス・制約・トリガーをまとめて更新する
pub const TableWriter = struct {
    ctx: *Context,
    arena: Allocator,
    table: *const schema.Table,
    cursor: btree.Cursor,
    indexes: []IndexWriter,
    checks: []Check,
    defaults: []?*Expr,
    /// 生成列を、依存する列が先になるように並べたもの
    generated: std.ArrayList(Generated) = .empty,
    /// CHECK や式インデックスが参照する、書き込み中の行
    checked: *Source,
    triggers: program.TriggerSet,
    foreign_keys: foreign_key.Enforcer,
    buffer: *std.ArrayList(u8),
    /// NOT NULL の列。先に通常の列、次に生成列
    not_null: [2][]const usize = .{ &.{}, &.{} },
    /// 全ての列を、並びも値も変えずに保存できるか
    stores_values_as_given: bool = false,
    /// currentRow が最後に読んだ行の値とレコード。値と同じ間だけ有効
    read_values: ?[*]const Value = null,
    read_bytes: []const u8 = &.{},
    sequence: ?Sequence = null,
    /// 末尾の次として割り当てた rowid。同じ rowid の行はないとわかっている
    fresh_rowid: ?i64 = null,
    /// 直前に末尾へ追記した rowid と、そのときの Pager.cell_writes と Pager.tree_version
    appended_rowid: ?i64 = null,
    appended_at: u64 = 0,
    appended_tree: u64 = 0,
    /// REPLACE で消した行の DELETE トリガーを実行したか。トリガーが表を変えうるので、制約を調べ直す
    fired_replace_triggers: bool = false,
    /// REPLACE のトリガーを実行した後で、更新する行を読み直すべきか
    reloads_replaced: bool = false,
    /// 重複を調べているのが UPDATE の行か
    is_updating: bool = false,

    /// UPDATE が代入する列。代入の並びだけで決まるので、文ごとに 1 回作る
    pub const AssignedColumns = struct {
        /// 列ごとに、代入するか
        is_assigned: []const bool = &.{},
        /// 代入する列の位置。重複はない
        positions: []const usize = &.{},
        /// 変わらない列を、古いレコードのバイト列から写すか
        copies_unchanged: bool = false,
    };

    const Check = struct { name: []const u8, expr: *Expr };
    const Generated = struct { position: usize, expr: *Expr };
    const Sequence = struct { rowid: ?i64, value: i64, is_changed: bool = false };

    pub fn init(binder: *Binder, table: *const schema.Table, triggers: []const *schema.Trigger) Error!*TableWriter {
        const arena = binder.arena;
        const ctx = binder.ctx;
        const self = try arena.create(TableWriter);
        const checked = try binder.rowSource(table, table.name);
        self.* = .{
            .ctx = ctx,
            .arena = arena,
            .buffer = &ctx.db.record_buffer,
            .table = table,
            .cursor = table.openCursor(&ctx.db.pager),
            .indexes = try arena.alloc(IndexWriter, table.indexes.len),
            .checks = try arena.alloc(Check, table.checks.len),
            .defaults = try arena.alloc(?*Expr, table.columns.len),
            .checked = checked,
            .triggers = try .init(binder, table, triggers),
            .foreign_keys = .init(ctx, arena, table),
        };
        for (table.indexes, self.indexes) |index, *writer| {
            writer.* = .{
                .index = index,
                .cursor = .init(&ctx.db.pager, index.root, .index, index.key_parts),
                .exprs = try arena.alloc(?*Expr, index.columns.len),
                .where = if (index.where_text) |text| try binder.bindDefinition(checked, text, .deterministic) else null,
            };
            for (index.columns, writer.exprs) |column, *expr| {
                expr.* = if (column.column == null) try binder.bindDefinition(checked, column.text, .deterministic) else null;
            }
        }
        for (table.checks, self.checks) |check, *target| {
            target.* = .{ .name = check.name, .expr = try binder.bindDefinition(checked, check.text, .no_subqueries) };
        }
        for (table.columns, self.defaults) |column, *default| {
            default.* = if (column.default_text) |text| try binder.bindDefinition(checked, text, .none) else null;
        }
        self.stores_values_as_given = for (table.columns, 0..) |column, i| {
            const storage = column.storage orelse break false;
            if (storage != i or column.affinity == .real) break false;
        } else true;
        for (&self.not_null, [_]bool{ false, true }) |*positions, is_generated| {
            var found: std.ArrayList(usize) = .empty;
            for (table.columns, 0..) |column, i| {
                const is_checked = column.is_not_null and i != table.rowid_alias and (column.generated != null) == is_generated;
                if (is_checked) try found.append(arena, i);
            }
            positions.* = found.items;
        }
        const visits = try arena.alloc(Visit, table.columns.len);
        @memset(visits, .waiting);
        for (0..visits.len) |position| try self.addGenerated(binder, visits, position);
        return self;
    }

    const Visit = enum { waiting, active, done };

    fn addGenerated(self: *TableWriter, binder: *Binder, visits: []Visit, position: usize) Error!void {
        const generated = self.table.columns[position].generated orelse return;
        if (visits[position] == .done) return;
        visits[position] = .active;
        for (self.checked.columns) |*column| column.is_used = false;
        const expr = try binder.bindDefinition(self.checked, generated.text, .deterministic);
        var needed: std.ArrayList(usize) = .empty;
        for (self.checked.columns, 0..) |column, i| if (column.is_used) try needed.append(self.arena, i);
        for (needed.items) |other| {
            if (visits[other] == .active) return self.ctx.fail("generated column loop on \"{s}\"", .{self.table.columns[position].name});
            try self.addGenerated(binder, visits, other);
        }
        visits[position] = .done;
        try self.generated.append(self.arena, .{ .position = position, .expr = expr });
    }

    pub fn reset(self: *TableWriter) void {
        self.cursor.reset();
        for (self.indexes) |*index| index.cursor.reset();
        self.sequence = null;
    }

    /// 既存の行が、後から追加した最後の列の制約を満たすか
    pub fn checkAddedColumn(self: *TableWriter) Error!void {
        const position = self.table.columns.len - 1;
        const column = self.table.columns[position];
        const mark = self.ctx.temp.mark();
        var is_present = try self.cursor.first();
        while (is_present) : (is_present = try self.cursor.next()) {
            defer self.ctx.temp.release(mark);
            const row = try self.currentRow();
            if (self.table.is_strict) try self.checkStrictType(column, row.values[position]);
            _ = try self.checkRow(row, .abort);
        }
    }

    pub fn defaultValue(self: *TableWriter, position: usize) Error!Value {
        const expr = self.defaults[position] orelse return .null;
        return eval.eval(self.ctx, expr);
    }

    // ---- 読み取り ----

    pub fn toIdentity(self: *const TableWriter, values: []const Value) Identity {
        return if (self.table.clustered == null) .{ .rowid = values[0].int } else .{ .key = values };
    }

    fn identityOf(self: *TableWriter, row: Row) Error!Identity {
        if (self.table.clustered == null) return .{ .rowid = row.rowid };
        const key = try self.ctx.arena().alloc(Value, self.table.identity.len);
        for (self.table.identity, key) |item, *value| value.* = self.storedValue(row, item.column.?);
        return .{ .key = key };
    }

    fn isSameRow(self: *const TableWriter, a: Identity, b: Identity) bool {
        const index = self.table.clustered orelse return a.rowid == b.rowid;
        return compareKeys(a.key, b.key, index.key_parts) == .eq;
    }

    fn seek(self: *TableWriter, identity: Identity) Error!bool {
        return switch (identity) {
            .rowid => |rowid| self.cursor.seekRowid(rowid),
            .key => |key| try self.cursor.seekKeyForward(key, .before_equal) and try self.cursor.matchesKey(key),
        };
    }

    fn storedValue(self: *const TableWriter, row: Row, column: u16) Value {
        return if (column == rowid_column) .{ .int = row.rowid } else storedForm(row.values[column], self.table.columns[column].affinity);
    }

    /// 返す値は、行を書き換えても有効なまま残る
    pub fn load(self: *TableWriter, identity: Identity) Error!?Row {
        return if (try self.seek(identity)) try self.currentRow() else null;
    }

    pub fn currentRow(self: *TableWriter) Error!Row {
        const arena = self.ctx.arena();
        var cell: btree.Cell = undefined;
        try self.cursor.readCell(&cell);
        const rowid = if (self.table.clustered == null) cell.rowid else 0;
        const payload = cell.payload;
        const bytes = try arena.alloc(u8, payload.total);
        try btree.readPayload(&self.ctx.db.pager, payload, bytes);
        var fields = record.FieldIterator.init(bytes) orelse return error.Corrupt;
        const values = try arena.alloc(Value, self.table.columns.len);
        for (self.table.stored_columns) |i| {
            const column = &self.table.columns[i];
            const value = &values[i];
            value.* = try fields.next() orelse column.missing_value;
            if (i == self.table.rowid_alias) value.* = .{ .int = rowid };
            if (column.affinity == .real and value.* == .int) {
                const real: f64 = @floatFromInt(value.int);
                value.* = .{ .real = real };
            }
        }
        const row: Row = .{ .rowid = rowid, .values = values };
        try self.computeGenerated(row, .unstored);
        self.read_values = values.ptr;
        self.read_bytes = bytes;
        return row;
    }

    /// 最適化: UPDATE で、変わらない列は値から符号化し直さず、古いレコードのバイト列を続く範囲ごとに写す。
    /// 最後に代入する列より後ろの列はヘッダーも読まずに写せるが、それより前の列はヘッダーを 2 回読む。
    /// 20 万行の全件 UPDATE の命令数を写さない場合と比べると、後ろの列が 4 列で -3〜-4%、3 列以下で +1〜+4% (変わらない列が 6 列以下のとき)。
    /// 後ろの列がなくても、変わらない列が 7 列で -1.6%、19 列で約 -13%、6 列で +1%。そこでこの 2 つのどちらかを満たすときだけ写す。
    /// 生成列のある表と、rowid の別名に代入するときは除く (生成列の保存の並びと、別名を NULL で保存することを扱わない)
    pub fn assignedColumns(self: *const TableWriter, is_assigned: []const bool) Error!AssignedColumns {
        const tail_minimum = 4;
        const unchanged_minimum = 7;
        var positions: std.ArrayList(usize) = .empty;
        for (is_assigned, 0..) |is_set, i| if (is_set) try positions.append(self.arena, i);
        const last = std.mem.lastIndexOfScalar(bool, is_assigned, true) orelse return .{ .is_assigned = is_assigned };
        const tail = is_assigned.len - 1 - last;
        const unchanged = is_assigned.len - positions.items.len;
        const is_alias_assigned = if (self.table.rowid_alias) |alias| is_assigned[alias] else false;
        return .{
            .is_assigned = is_assigned,
            .positions = positions.items,
            .copies_unchanged = (tail >= tail_minimum or unchanged >= unchanged_minimum) and self.generated.items.len == 0 and !is_alias_assigned,
        };
    }

    /// row のうち代入した列だけを符号化し、残りの列は old のレコードのバイト列を写す。
    /// old が最後に読んだ行でないとき、レコードの列が足りないときは false
    fn encodeChanged(self: *TableWriter, old: Row, row: Row, is_assigned: []const bool) Error!bool {
        if (old.values.ptr != self.read_values) return false;
        if (self.stores_values_as_given) return record.encodeReplacing(self.ctx.gpa, self.buffer, self.read_bytes, row.values, is_assigned);
        const stored = try self.ctx.arena().dupe(Value, row.values);
        for (self.table.columns, stored, is_assigned) |*column, *value, is_set| {
            if (is_set) value.* = storedForm(value.*, column.affinity);
        }
        return record.encodeReplacing(self.ctx.gpa, self.buffer, self.read_bytes, stored, is_assigned);
    }

    fn computeGenerated(self: *TableWriter, row: Row, wanted: enum { all, unstored }) Error!void {
        if (self.generated.items.len == 0) return;
        self.ctx.deterministic_in = "a generated column";
        defer self.ctx.deterministic_in = null;
        for (self.generated.items) |item| {
            const column = &self.table.columns[item.position];
            if (wanted == .unstored and !column.isVirtual()) continue;
            self.checked.scan.row.show(row.rowid, row.values);
            const value = &row.values[item.position];
            value.* = try value_module.applyAffinity(try eval.eval(self.ctx, item.expr), column.affinity, self.ctx.arena());
            if (wanted == .all and self.table.is_strict) try self.checkStrictType(column.*, value.*);
        }
    }

    // ---- 行番号 ----

    fn nextRowid(self: *TableWriter) Error!i64 {
        // 最適化: 直前に追記した後、どの B 木にも書き込みがなく、巻き戻しもなければ、最大の rowid は追記した値のまま。
        // 末尾のセルを読み直さずに次の値を決める。インデックスのない表への連続した追記で 3〜6% 速い
        const pager = &self.ctx.db.pager;
        if (self.appended_rowid) |appended| if (self.appended_at == pager.cell_writes and self.appended_tree == pager.tree_version and
            !self.table.is_autoincrement and appended < std.math.maxInt(i64))
        {
            self.fresh_rowid = appended + 1;
            return appended + 1;
        };
        const largest =if (try self.cursor.last()) try self.cursor.rowidOfCurrent() else 0;
        if (self.table.is_autoincrement) {
            const sequence = try self.loadSequence();
            const previous = @max(largest, sequence.value);
            if (previous == std.math.maxInt(i64)) return self.ctx.fail("database or disk is full", .{});
            self.fresh_rowid = previous + 1;
            return previous + 1;
        }
        if (largest < std.math.maxInt(i64)) {
            self.fresh_rowid = largest + 1;
            return largest + 1;
        }
        const attempts = 100;
        for (0..attempts) |_| {
            const candidate = self.ctx.db.prng.random().intRangeAtMost(i64, 1, std.math.maxInt(i64) / 2);
            if (!try self.cursor.seekRowid(candidate)) return candidate;
        }
        return self.ctx.fail("database or disk is full", .{});
    }

    fn loadSequence(self: *TableWriter) Error!*Sequence {
        if (self.sequence == null) {
            self.sequence = .{ .rowid = null, .value = 0 };
            const table = self.ctx.db.schema.findTable("sqlite_sequence") orelse return error.Corrupt;
            var cursor = btree.Cursor.init(&self.ctx.db.pager, table.root, .table, &.{});
            defer cursor.reset();
            var is_present = try cursor.first();
            while (is_present) : (is_present = try cursor.next()) {
                var fields = record.FieldIterator.init((try cursor.payload()).local) orelse return error.Corrupt;
                const name = try fields.next() orelse continue;
                const value = try fields.next() orelse continue;
                if (name != .text or !std.mem.eql(u8, name.text, self.table.name)) continue;
                self.sequence = .{ .rowid = try cursor.rowidOfCurrent(), .value = value_module.toInt(value) };
                break;
            }
        }
        return &self.sequence.?;
    }

    /// AUTOINCREMENT の最大値を保存する
    pub fn flushSequence(self: *TableWriter) Error!void {
        const sequence = self.sequence orelse return;
        defer self.sequence = null;
        if (!sequence.is_changed) return;
        const table = self.ctx.db.schema.findTable("sqlite_sequence") orelse return error.Corrupt;
        var cursor = btree.Cursor.init(&self.ctx.db.pager, table.root, .table, &.{});
        defer cursor.reset();
        const values = [_]Value{ .{ .text = self.table.name }, .{ .int = sequence.value } };
        try record.encode(self.ctx.gpa, self.buffer, &values);
        const rowid = sequence.rowid orelse (if (try cursor.last()) try cursor.rowidOfCurrent() else 0) + 1;
        if (try cursor.seekRowid(rowid)) try cursor.replaceRow(rowid, self.buffer.items) else try cursor.insertRow(rowid, self.buffer.items);
    }

    // ---- 制約 ----

    fn applyColumnTypes(self: *TableWriter, values: []Value) Error!void {
        for (self.table.columns, values) |*column, *value| {
            if (column.generated == null) try self.applyColumnType(column, value);
        }
    }

    /// UPDATE では代入した列だけを調べる。残りの列は保存されていた値で、既に列の型に合っている。代入する列は生成列でない
    fn applyAssignedColumnTypes(self: *TableWriter, values: []Value, positions: []const usize) Error!void {
        for (positions) |i| try self.applyColumnType(&self.table.columns[i], &values[i]);
    }

    inline fn applyColumnType(self: *TableWriter, column: *const schema.Column, value: *Value) Error!void {
        if (!value_module.hasAffinity(value, column.affinity)) value.* = try value_module.applyAffinity(value.*, column.affinity, self.ctx.arena());
        if (self.table.is_strict) try self.checkStrictType(column.*, value.*);
    }

    fn checkStrictType(self: *TableWriter, column: schema.Column, value: Value) Error!void {
        const is_any = std.ascii.eqlIgnoreCase(column.type_name, "ANY");
        const is_allowed = value == .null or is_any or switch (column.affinity) {
            .integer => value == .int,
            .real => value == .real,
            .text => value == .text,
            .blob => value == .blob,
            .numeric => true,
        };
        if (is_allowed) return;
        const type_name = switch (value) {
            .null => "NULL",
            .int => "INT",
            .real => "REAL",
            .text => "TEXT",
            .blob => "BLOB",
        };
        return self.ctx.constraint("cannot store {s} value in {s} column {s}.{s}", .{ type_name, column.type_name, self.table.name, column.name });
    }

    fn violate(self: *TableWriter, action: ast.ConflictAction, comptime format: []const u8, args: anytype) Error {
        self.ctx.raised = action;
        return self.ctx.constraint(format, args);
    }

    /// 行そのものの制約を調べる。IGNORE で飛ばすべきなら false
    fn checkRow(self: *TableWriter, row: Row, conflict: ?ast.ConflictAction) Error!bool {
        for (self.not_null) |positions| {
            var is_replaced = false;
            for (positions) |i| {
                const value = &row.values[i];
                if (value.* != .null) continue;
                const column = &self.table.columns[i];
                const action = conflict orelse column.not_null_conflict orelse .abort;
                if (action == .ignore) return false;
                if (action == .replace) {
                    value.* = try value_module.applyAffinity(try self.defaultValue(i), column.affinity, self.ctx.arena());
                    is_replaced = true;
                    if (value.* != .null) continue;
                }
                return self.violate(if (action == .replace) .abort else action, "NOT NULL constraint failed: {s}.{s}", .{ self.table.name, column.name });
            }
            if (is_replaced) try self.computeGenerated(row, .all);
        }
        self.checked.scan.row.values = row.values;
        self.checked.scan.row.rowid = row.rowid;
        self.ctx.deterministic_in = "a CHECK constraint";
        defer self.ctx.deterministic_in = null;
        for (self.checks) |check| {
            const is_satisfied = value_module.toBool(try eval.eval(self.ctx, check.expr)) orelse true;
            if (is_satisfied) continue;
            if (conflict == .ignore) return false;
            return self.violate(if (conflict == .replace) .abort else conflict orelse .abort, "CHECK constraint failed: {s}", .{check.name});
        }
        return true;
    }

    /// index が null なら、rowid の重複
    const Clash = struct { identity: Identity, index: ?*const schema.Index };

    /// position 番目のインデックスで、row と重複する行
    fn findClash(self: *TableWriter, position: usize, identity: Identity, keys: []const ?[]Value) Error!?Identity {
        const index = &self.indexes[position];
        if (index.index.isClustered()) return if (try self.seek(identity)) identity else null;
        return if (index.index.is_unique and keys[position] != null) index.findConflict(self, keys[position].?) else null;
    }

    /// 一意制約を調べる。重複した行は、動作が REPLACE なら削除する
    fn resolveClashes(self: *TableWriter, row: Row, replaced: ?Identity, keys: []const ?[]Value, conflict: ?ast.ConflictAction, upserts: []const ast.Upsert) Error!Outcome {
        const own = try self.identityOf(row);
        // 行を特定する値もインデックスのキーも変わらない更新は、ほかの行と重複しない
        const keeps_identity = if (replaced) |identity| self.isSameRow(identity, own) else false;
        const changes_keys = for (keys) |key| {
            if (key != null) break true;
        } else false;
        if (keeps_identity and !changes_keys) return .written;
        self.is_updating = replaced != null;
        if (try self.findUpsert(own, keys, upserts)) |outcome| return outcome;
        // 1 巡目は行を消さないので、rowid の重複は 2 巡目も同じ。先に 1 度だけ調べる
        const clashes_on_rowid = own == .rowid and own.rowid != self.fresh_rowid and
            (replaced == null or !self.isSameRow(replaced.?, own)) and try self.seek(own);
        for ([_]bool{ false, true }) |is_replacing| {
            if (clashes_on_rowid) {
                const action = conflict orelse self.table.rowid_conflict orelse .abort;
                if ((action == .replace) == is_replacing) {
                    const outcome = try self.resolveClash(.{ .identity = own, .index = null }, action, upserts);
                    if (outcome != .written) return outcome;
                }
            }
            // SQLite と同じく、新しいインデックスから調べる
            var position = self.indexes.len;
            while (position > 0) {
                position -= 1;
                const index = self.indexes[position].index;
                const action = conflict orelse index.conflict orelse .abort;
                if ((action == .replace) != is_replacing) continue;
                const found = try self.findClash(position, own, keys) orelse continue;
                if (replaced) |identity| if (self.isSameRow(identity, found)) continue;
                const outcome = try self.resolveClash(.{ .identity = found, .index = index }, action, upserts);
                if (outcome != .written) return outcome;
            }
        }
        if (!self.fired_replace_triggers) return .written;
        self.fired_replace_triggers = false;
        // トリガーが、更新する行を消したか、重複する行を足したかもしれない。残っていれば ABORT として扱う
        if (replaced) |identity| if (!try self.seek(identity)) return self.ctx.constraint("constraint failed", .{});
        self.reloads_replaced = replaced != null;
        if (own == .rowid and (replaced == null or !self.isSameRow(replaced.?, own)) and try self.seek(own))
            return self.resolveClash(.{ .identity = own, .index = null }, .abort, &.{});
        for (self.indexes, 0..) |*index, position| {
            const found = try self.findClash(position, own, keys) orelse continue;
            if (replaced) |identity| if (self.isSameRow(identity, found)) continue;
            return self.resolveClash(.{ .identity = found, .index = index.index }, .abort, &.{});
        }
        return .written;
    }

    /// 対象を指定した ON CONFLICT は、書かれた順に、ほかの一意制約より先に調べる
    fn findUpsert(self: *TableWriter, own: Identity, keys: []const ?[]Value, upserts: []const ast.Upsert) Error!?Outcome {
        for (upserts) |*upsert| {
            if (upsert.target.len == 0) break;
            if (self.targets(upsert, null) and try self.seek(own)) return .{ .conflict = .{ .identity = own, .upsert = upsert } };
            for (self.indexes, 0..) |*index, position| {
                if (!self.targets(upsert, index.index)) continue;
                const found = try self.findClash(position, own, keys) orelse continue;
                return .{ .conflict = .{ .identity = found, .upsert = upsert } };
            }
        }
        return null;
    }

    fn resolveClash(self: *TableWriter, clash: Clash, action: ast.ConflictAction, upserts: []const ast.Upsert) Error!Outcome {
        for (upserts) |*upsert| {
            if (upsert.target.len == 0) return .{ .conflict = .{ .identity = clash.identity, .upsert = upsert } };
        }
        switch (action) {
            .ignore => return .ignored,
            .replace => {
                // SQLite と同じく、置き換えで消える行の DELETE トリガーは recursive_triggers のときだけ実行する。変更の件数には数えない
                const fires_triggers = self.ctx.db.recursive_triggers and self.triggers.items.len > 0;
                const changes = .{ self.ctx.db.changes, self.ctx.db.total_changes };
                if (fires_triggers) self.fired_replace_triggers = true;
                // SQLite と同じく、UPDATE の途中でインデックスの重複を置き換える間は、トリガーがこの表に書き込めない
                const pinned = self.ctx.db.pinned_writer;
                defer self.ctx.db.pinned_writer = pinned;
                if (fires_triggers and self.is_updating and clash.index != null) self.ctx.db.pinned_writer = self;
                _ = try self.deleteRow(clash.identity, fires_triggers, false);
                self.ctx.db.changes, self.ctx.db.total_changes = changes;
                return .written;
            },
            else => {},
        }
        const index = clash.index orelse {
            const name = if (self.table.rowid_alias) |alias| self.table.columns[alias].name else "rowid";
            return self.violate(action, "UNIQUE constraint failed: {s}.{s}", .{ self.table.name, name });
        };
        var names: std.ArrayList(u8) = .empty;
        for (index.columns, 0..) |column, i| {
            const position = column.column orelse return self.violate(action, "UNIQUE constraint failed: index '{s}'", .{index.name});
            const name = if (position == rowid_column) "rowid" else self.table.columns[position].name;
            try names.print(self.ctx.arena(), "{s}{s}.{s}", .{ if (i > 0) ", " else "", self.table.name, name });
        }
        return self.violate(action, "UNIQUE constraint failed: {s}", .{names.items});
    }

    fn targets(self: *const TableWriter, upsert: *const ast.Upsert, index: ?*const schema.Index) bool {
        _ = self;
        if (upsert.target.len == 0) return true;
        return if (index) |known| upsert.target_index == known else upsert.targets_rowid;
    }

    /// ON CONFLICT の対象が指す一意制約を決める。名前解決の前に呼ぶ。指す制約がなければ false
    pub fn resolveUpsertTarget(self: *const TableWriter, binder: *Binder, upsert: *ast.Upsert) Error!bool {
        if (upsert.target.len == 0) return true;
        const first = upsert.target[0].expr;
        upsert.targets_rowid = upsert.target.len == 1 and first.* == .name and self.table.findColumn(first.name.column) == rowid_column;
        if (upsert.targets_rowid) return true;
        for (self.table.indexes) |index| {
            if (!index.is_unique or !try self.isTargetOf(binder, upsert, index)) continue;
            upsert.target_index = index;
            return true;
        }
        return false;
    }

    /// 部分インデックスは、同じ条件を書いたときだけ対象になる。
    /// 列は順不同で、インデックスの列と対象の項が互いに全て対応していなければならない
    fn isTargetOf(self: *const TableWriter, binder: *Binder, upsert: *const ast.Upsert, index: *const schema.Index) Error!bool {
        if (index.columns.len != upsert.target.len) return false;
        if (index.where_text) |text| {
            const where = upsert.target_where orelse return false;
            if (!ast.isSameExpr(where, try binder.parseExpression(text))) return false;
        }
        var matched_terms: u64 = 0;
        for (index.columns) |column| {
            const parsed = if (column.column == null) try binder.parseExpression(column.text) else null;
            var is_matched = false;
            for (upsert.target, 0..) |term, i| {
                // 対象に COLLATE を書いたら、インデックスの列の照合順序と同じでなければならない
                const expr = if (term.expr.* == .collate) term.expr.collate.operand else term.expr;
                if (expr != term.expr and column.collation != term.expr.collate.collation) continue;
                const is_same = if (parsed) |indexed|
                    ast.isSameExpr(expr, if (indexed.* == .collate) indexed.collate.operand else indexed)
                else
                    expr.* == .name and self.table.findColumn(expr.name.column) == column.column;
                if (!is_same) continue;
                is_matched = true;
                if (i < 64) matched_terms |= @as(u64, 1) << @intCast(i);
            }
            if (!is_matched) return false;
        }
        const count = @min(upsert.target.len, 64);
        return @popCount(matched_terms) == count;
    }


    // ---- 書き込み ----

    fn indexKeys(self: *TableWriter, row: Row) Error![]?[]Value {
        const keys = try self.ctx.arena().alloc(?[]Value, self.indexes.len);
        for (self.indexes, keys) |*index, *key| key.* = try index.keyOf(self, row);
        return keys;
    }

    fn encodeRow(self: *TableWriter, row: Row) Error!void {
        if (self.stores_values_as_given) {
            const alias = self.table.rowid_alias orelse return record.encode(self.ctx.gpa, self.buffer, row.values);
            const rowid = row.values[alias];
            row.values[alias] = .null;
            defer row.values[alias] = rowid;
            return record.encode(self.ctx.gpa, self.buffer, row.values);
        }
        const stored = try self.ctx.arena().alloc(Value, self.table.stored_columns.len);
        const columns = self.table.columns;
        for (self.table.stored_columns, stored) |i, *target| {
            const value = &row.values[i];
            target.* = if (value.* == .real and columns[i].affinity == .real) storedForm(value.*, .real) else value.*;
        }
        if (self.table.rowid_alias) |alias| stored[columns[alias].storage.?] = .null;
        try record.encode(self.ctx.gpa, self.buffer, stored);
    }

    /// 同じ行がないことを確かめてから呼ぶ
    fn store(self: *TableWriter, row: Row) Error!void {
        const identity = try self.identityOf(row);
        try self.encodeRow(row);
        switch (identity) {
            .rowid => |rowid| {
                if (rowid == self.fresh_rowid) return self.appendBuffer(rowid);
                if (try self.cursor.seekRowid(rowid)) return error.Corrupt;
                try self.cursor.insertRow(rowid, self.buffer.items);
            },
            .key => |key| try self.cursor.insertKey(key, self.buffer.items),
        }
    }

    inline fn appendBuffer(self: *TableWriter, rowid: i64) Error!void {
        try self.cursor.appendRow(rowid, self.buffer.items);
        self.appended_rowid = rowid;
        self.appended_at = self.ctx.db.pager.cell_writes;
        self.appended_tree = self.ctx.db.pager.tree_version;
    }

    /// 符号化済みのレコードを、検査なしで書く。制約・インデックス・トリガーのない表にだけ使う。
    /// rowid を渡すなら、既にあるどの行よりも大きい値にする
    pub fn insertEncoded(self: *TableWriter, rowid: ?i64, bytes: []const u8) Error!void {
        try self.failIfPinned();
        self.buffer.clearRetainingCapacity();
        try self.buffer.appendSlice(self.ctx.gpa, bytes);
        self.fresh_rowid = null;
        defer self.fresh_rowid = null;
        const chosen = rowid orelse try self.nextRowid();
        if (rowid != null or self.fresh_rowid == chosen) {
            try self.appendBuffer(chosen);
        } else {
            if (try self.cursor.seekRowid(chosen)) return error.Corrupt;
            try self.cursor.insertRow(chosen, self.buffer.items);
        }
        self.ctx.db.countChange();
        self.ctx.db.last_insert_rowid = chosen;
    }

    /// insertEncoded と同じ表に使う。同じ rowid の行があれば、一意制約の違反にする
    pub fn insertEncodedUnique(self: *TableWriter, rowid: i64, bytes: []const u8, action: ast.ConflictAction) Error!void {
        try self.failIfPinned();
        if (try self.cursor.seekRowid(rowid)) {
            const name = if (self.table.rowid_alias) |alias| self.table.columns[alias].name else "rowid";
            return self.violate(action, "UNIQUE constraint failed: {s}.{s}", .{ self.table.name, name });
        }
        try self.cursor.insertRow(rowid, bytes);
        self.ctx.db.countChange();
        self.ctx.db.last_insert_rowid = rowid;
    }

    fn failIfPinned(self: *TableWriter) Error!void {
        const pinned = self.ctx.db.pinned_writer orelse return;
        if (pinned != self and pinned.table == self.table) return self.ctx.constraint("constraint failed", .{});
    }

    pub fn insertRow(self: *TableWriter, values: []Value, explicit_rowid: ?Value, conflict: ?ast.ConflictAction, upserts: []const ast.Upsert) Error!struct { Outcome, Row } {
        try self.failIfPinned();
        const requested = if (self.table.rowid_alias) |alias| values[alias] else explicit_rowid orelse .null;
        var row: Row = .{ .rowid = -1, .values = values };
        self.fresh_rowid = null;
        defer self.fresh_rowid = null;
        const numeric = try value_module.applyAffinity(requested, .integer, self.ctx.arena());
        if (numeric != .null and numeric != .int) return self.ctx.db.fail(error.Constraint, "datatype mismatch", .{});
        if (numeric == .int) row.rowid = numeric.int;
        try self.applyColumnTypes(values);
        if (self.triggers.has(.before, .insert)) {
            try self.computeGenerated(row, .all);
            if (!try self.triggers.fire(.before, null, row)) return .{ .ignored, row };
        }
        const has_rowid = self.table.clustered == null;
        if (numeric == .null and has_rowid) row.rowid = try self.nextRowid();
        if (self.table.rowid_alias) |alias| values[alias] = .{ .int = row.rowid };
        try self.computeGenerated(row, .all);
        if (!try self.checkRow(row, conflict)) return .{ .ignored, row };
        const keys = try self.indexKeys(row);
        const outcome = try self.resolveClashes(row, null, keys, conflict, upserts);
        if (outcome != .written) return .{ outcome, row };

        for (self.indexes, keys) |*index, key| if (key) |known| try index.insert(self, known);
        try self.store(row);
        if (self.table.is_autoincrement) {
            const sequence = try self.loadSequence();
            if (row.rowid > sequence.value) {
                sequence.value = row.rowid;
                sequence.is_changed = true;
            }
        }
        try self.foreign_keys.afterChange(null, row);
        self.ctx.db.countChange();
        if (has_rowid) self.ctx.db.last_insert_rowid = row.rowid;
        _ = try self.triggers.fire(.after, null, row);
        return .{ .written, row };
    }

    /// assigned は assignedColumns で作る
    pub fn updateRow(self: *TableWriter, read: Row, values: []Value, assigned: AssignedColumns, explicit_rowid: ?Value, conflict: ?ast.ConflictAction) Error!struct { Outcome, Row } {
        try self.failIfPinned();
        const is_assigned = assigned.is_assigned;
        var old = read;
        var row: Row = .{ .rowid = old.rowid, .values = values };
        const requested: ?Value = explicit_rowid orelse if (self.table.rowid_alias) |alias| values[alias] else null;
        if (requested) |value| {
            const numeric = try value_module.applyAffinity(value, .integer, self.ctx.arena());
            if (numeric != .int) return self.ctx.db.fail(error.Constraint, "datatype mismatch", .{});
            row.rowid = numeric.int;
            if (self.table.rowid_alias) |alias| values[alias] = numeric;
        }
        const replaced = try self.identityOf(old);
        try self.applyAssignedColumnTypes(values, assigned.positions);
        try self.computeGenerated(row, .all);
        if (self.triggers.has(.before, .update)) {
            if (!try self.triggers.fire(.before, old, row)) return .{ .ignored, row };
            // トリガーが対象の行を消したら、更新しない
            if (!try self.seek(replaced)) return .{ .ignored, row };
            // トリガーが対象の行を変えていたら、代入しない列とインデックスの古いキーは、今の行の値を使う
            old = try self.currentRow();
            for (values, old.values, is_assigned) |*value, stored, is_set| {
                if (!is_set) value.* = stored;
            }
            try self.computeGenerated(row, .all);
        }
        if (!try self.checkRow(row, conflict)) return .{ .ignored, row };
        const old_keys = try self.ctx.arena().alloc(?[]Value, self.indexes.len);
        const keys = try self.ctx.arena().alloc(?[]Value, self.indexes.len);
        for (self.indexes, old_keys, keys) |*index, *old_key, *key| {
            const is_unaffected = index.isUnaffected(old, row);
            old_key.* = if (is_unaffected) null else try index.keyOf(self, old);
            key.* = if (is_unaffected) null else try index.keyOf(self, row);
        }
        const outcome = try self.resolveClashes(row, replaced, keys, conflict, &.{});
        if (outcome != .written) return .{ outcome, row };
        if (self.reloads_replaced) {
            // REPLACE のトリガーが更新する行を変えたかもしれない。インデックスの古いキーは今の行のもの
            self.reloads_replaced = false;
            old = try self.load(replaced) orelse return error.Corrupt;
            for (self.indexes, old_keys, keys) |*index, *old_key, *key| {
                old_key.* = try index.keyOf(self, old);
                key.* = try index.keyOf(self, row);
            }
        }

        for (self.indexes, old_keys, keys) |*index, old_key, key| {
            if (old_key != null and key != null and isSameKey(old_key.?, key.?)) continue;
            if (old_key) |known| try index.remove(known);
            if (key) |known| try index.insert(self, known);
        }
        if (!try self.seek(replaced)) return error.Corrupt;
        if (replaced == .rowid and row.rowid == old.rowid) {
            const is_copied = assigned.copies_unchanged and try self.encodeChanged(old, row, is_assigned);
            if (!is_copied) try self.encodeRow(row);
            try self.cursor.replaceRow(row.rowid, self.buffer.items);
        } else {
            try self.cursor.deleteCurrent();
            try self.store(row);
        }
        try self.foreign_keys.afterChange(old, row);
        self.ctx.db.countChange();
        _ = try self.triggers.fire(.after, read, row);
        return .{ .written, row };
    }

    /// 照合順序では等しくても、バイト列が違えばインデックスを書き直す
    fn isSameKey(a: []const Value, b: []const Value) bool {
        for (a, b) |x, y| {
            if (std.meta.activeTag(x) != std.meta.activeTag(y) or value_module.compare(x, y, .binary) != .eq) return false;
        }
        return true;
    }

    /// 削除した行を返す。行がないか、トリガーが中止したら null。
    /// wants_row が false で、行の値を使う処理もない表では、値を読まずに削除して空の行を返す
    pub fn deleteRow(self: *TableWriter, identity: Identity, fires_triggers: bool, wants_row: bool) Error!?Row {
        try self.failIfPinned();
        const uses_values = wants_row or self.indexes.len > 0 or self.triggers.items.len > 0 or self.foreign_keys.is_active;
        if (!uses_values) {
            if (!try self.seek(identity)) return null;
            try self.cursor.deleteCurrent();
            if (fires_triggers) self.ctx.db.countChange();
            return .{ .rowid = 0, .values = &.{} };
        }
        const row = try self.load(identity) orelse return null;
        var stored = row;
        if (fires_triggers and self.triggers.has(.before, .delete)) {
            if (!try self.triggers.fire(.before, row, null)) return null;
            // トリガーが対象の行を変えていたら、インデックスのキーは今の行のもの
            stored = try self.load(identity) orelse return null;
        }
        const keys = try self.indexKeys(stored);
        for (self.indexes, keys) |*index, key| if (key) |known| try index.remove(known);
        if (!try self.seek(identity)) return error.Corrupt;
        try self.cursor.deleteCurrent();
        try self.foreign_keys.afterChange(row, null);
        if (!fires_triggers) return row;
        self.ctx.db.countChange();
        _ = try self.triggers.fire(.after, row, null);
        return row;
    }

    /// 既存の行から、後から作ったインデックスの中身を作る
    pub fn fillIndex(self: *TableWriter, wanted: *const schema.Index) Error!void {
        const writer = for (self.indexes) |*index| {
            if (index.index == wanted) break index;
        } else return error.Corrupt;
        const gpa = self.ctx.gpa;
        const pager = &self.ctx.db.pager;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const sort_keys = try arena.alloc(select.SortKey, wanted.key_parts.len);
        for (sort_keys, wanted.key_parts, 0..) |*sort_key, part, column| {
            // 降順の列では NULL が最後に並ぶ
            sort_key.* = .{ .column = column, .expr = null, .collation = part.collation, .is_descending = part.descending, .nulls_first = !part.descending };
        }
        // キーがメモリーに収まらなければ、並べ替えは一時ファイルを使う
        var keys: select.SortBuffer = undefined;
        keys.start(gpa, sort_keys, pager, @as(usize, pager.cache_limit) * pager.page_size);
        defer keys.close();
        const mark = self.ctx.temp.mark();
        var is_present = try self.cursor.first();
        while (is_present) : (is_present = try self.cursor.next()) {
            defer self.ctx.temp.release(mark);
            const key = try writer.keyOf(self, try self.currentRow()) orelse continue;
            try keys.add(key);
        }
        self.cursor.reset();
        try keys.finish();
        var previous_state: std.heap.ArenaAllocator = .init(gpa);
        defer previous_state.deinit();
        var previous: ?[]const Value = null;
        while (try keys.next()) |key| {
            if (previous) |earlier| if (isDuplicate(earlier, key, wanted)) {
                _ = try self.resolveClash(.{ .identity = .{ .rowid = 0 }, .index = wanted }, .abort, &.{});
            };
            try record.encode(gpa, self.buffer, key);
            try writer.cursor.appendKey(self.buffer.items);
            if (!wanted.is_unique) continue;
            // 一時ファイルから読んだキーは次の next で消えるので、比べる相手を写しておく
            _ = previous_state.reset(.retain_capacity);
            previous = try rowmap.dupeRow(previous_state.allocator(), key);
        }
    }

    fn compareKeys(a: []const Value, b: []const Value, parts: []const record.KeyPart) std.math.Order {
        for (a, b, parts[0..a.len]) |x, y, part| {
            const order = value_module.compare(x, y, part.collation);
            if (order != .eq) return if (part.descending) order.invert() else order;
        }
        return .eq;
    }

    fn isDuplicate(a: []const Value, b: []const Value, index: *const schema.Index) bool {
        const len = index.columns.len;
        for (a[0..len]) |value| if (value == .null) return false;
        return compareKeys(a[0..len], b[0..len], index.key_parts) == .eq;
    }
};
