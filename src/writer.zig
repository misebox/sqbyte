const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const eval = @import("eval.zig");
const foreign_key = @import("foreign_key.zig");
const os = @import("os.zig");
const program = @import("program.zig");
const record = @import("record.zig");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Context = @import("context.zig").Context;
const Source = @import("source.zig").Source;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Expr = ast.Expr;
const Value = value_module.Value;
const rowid_column = schema.rowid_column;

pub const Row = struct { rowid: i64, values: []Value };

const IndexWriter = struct {
    index: *const schema.Index,
    cursor: btree.Cursor,
    /// 式インデックスの式。単純な列なら null
    exprs: []?*Expr,
    where: ?*Expr,

    /// 部分インデックスの対象外なら null。末尾は rowid
    pub fn keyOf(self: *const IndexWriter, writer: *TableWriter, row: Row) Error!?[]Value {
        const ctx = writer.ctx;
        writer.checked.scan.row.show(row.rowid, row.values);
        ctx.is_deterministic = true;
        defer ctx.is_deterministic = false;
        if (self.where) |where| if (!try eval.isTrue(ctx, where)) return null;
        const key = try ctx.arena().alloc(Value, self.exprs.len + 1);
        for (self.exprs, self.index.columns, key[0..self.exprs.len]) |expr, column, *value| {
            value.* = if (expr) |computed|
                try eval.eval(ctx, computed)
            else if (column.column.? == rowid_column)
                .{ .int = row.rowid }
            else
                storedForm(row.values[column.column.?], self.index.table.columns[column.column.?].affinity);
        }
        key[self.exprs.len] = .{ .int = row.rowid };
        return key;
    }

    fn findConflict(self: *IndexWriter, key: []const Value) Error!?i64 {
        const prefix = key[0 .. key.len - 1];
        for (prefix) |value| if (value == .null) return null;
        if (!try self.cursor.seekKeyForward(prefix, .before_equal) or !try self.cursor.matchesKey(prefix)) return null;
        var values: std.ArrayList(Value) = .empty;
        const pager = self.cursor.pager;
        defer values.deinit(pager.gpa);
        const payload = try self.cursor.payload();
        const bytes = try pager.gpa.alloc(u8, payload.total);
        defer pager.gpa.free(bytes);
        try btree.readPayload(pager, payload, bytes);
        try record.decodeAll(pager.gpa, bytes, &values);
        const rowid = values.getLast();
        return if (rowid == .int) rowid.int else error.Corrupt;
    }

    pub fn insert(self: *IndexWriter, writer: *TableWriter, key: []const Value) Error!void {
        try record.encode(writer.ctx.gpa, &writer.buffer, key);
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
    conflict: struct { rowid: i64, upsert: *const ast.Upsert },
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
    buffer: std.ArrayList(u8) = .empty,
    sequence: ?Sequence = null,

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
            .table = table,
            .cursor = .init(&ctx.db.pager, table.root, .table, &.{}),
            .indexes = try arena.alloc(IndexWriter, table.indexes.len),
            .checks = try arena.alloc(Check, table.checks.len),
            .defaults = try arena.alloc(?*Expr, table.columns.len),
            .checked = checked,
            .triggers = try .init(binder, table, triggers),
            .foreign_keys = .{ .ctx = ctx, .arena = arena, .table = table },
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
        self.buffer.clearAndFree(self.ctx.gpa);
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
            const row: Row = .{ .rowid = try self.cursor.rowidOfCurrent(), .values = try self.decodeCurrent(try self.cursor.rowidOfCurrent()) };
            if (self.table.is_strict) try self.checkStrictType(column, row.values[position]);
            _ = try self.checkRow(row, .abort);
        }
    }

    pub fn defaultValue(self: *TableWriter, position: usize) Error!Value {
        const expr = self.defaults[position] orelse return .null;
        return eval.eval(self.ctx, expr);
    }

    // ---- 読み取り ----

    /// 返す値は、行を書き換えても有効なまま残る
    pub fn load(self: *TableWriter, rowid: i64) Error!?Row {
        if (!try self.cursor.seekRowid(rowid)) return null;
        return .{ .rowid = rowid, .values = try self.decodeCurrent(rowid) };
    }

    pub fn decodeCurrent(self: *TableWriter, rowid: i64) Error![]Value {
        const arena = self.ctx.arena();
        const payload = try self.cursor.payload();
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
        try self.computeGenerated(.{ .rowid = rowid, .values = values }, .unstored);
        return values;
    }

    fn computeGenerated(self: *TableWriter, row: Row, wanted: enum { all, unstored }) Error!void {
        self.ctx.is_deterministic = true;
        defer self.ctx.is_deterministic = false;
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
        const largest = if (try self.cursor.last()) try self.cursor.rowidOfCurrent() else 0;
        if (self.table.is_autoincrement) {
            const sequence = try self.loadSequence();
            const previous = @max(largest, sequence.value);
            if (previous == std.math.maxInt(i64)) return self.ctx.fail("database or disk is full", .{});
            return previous + 1;
        }
        if (largest < std.math.maxInt(i64)) return largest + 1;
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
        try record.encode(self.ctx.gpa, &self.buffer, &values);
        const rowid = sequence.rowid orelse (if (try cursor.last()) try cursor.rowidOfCurrent() else 0) + 1;
        if (try cursor.seekRowid(rowid)) try cursor.replaceRow(rowid, self.buffer.items) else try cursor.insertRow(rowid, self.buffer.items);
    }

    // ---- 制約 ----

    fn applyColumnTypes(self: *TableWriter, values: []Value) Error!void {
        for (self.table.columns, values) |column, *value| {
            if (column.generated != null) continue;
            value.* = try value_module.applyAffinity(value.*, column.affinity, self.ctx.arena());
            if (self.table.is_strict) try self.checkStrictType(column, value.*);
        }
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
        for ([_]bool{ false, true }) |checks_generated| {
            var is_replaced = false;
            for (self.table.columns, row.values, 0..) |column, *value, i| {
                if ((column.generated != null) != checks_generated) continue;
                if (!column.is_not_null or value.* != .null or i == self.table.rowid_alias) continue;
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
        for (self.checks) |check| {
            const is_satisfied = value_module.toBool(try eval.eval(self.ctx, check.expr)) orelse true;
            if (is_satisfied) continue;
            if (conflict == .ignore) return false;
            return self.violate(if (conflict == .replace) .abort else conflict orelse .abort, "CHECK constraint failed: {s}", .{check.name});
        }
        return true;
    }

    const Clash = struct { rowid: i64, index: ?*const schema.Index };

    /// 一意制約を調べる。重複した行は、動作が REPLACE なら削除する
    fn resolveClashes(self: *TableWriter, row: Row, replaced_rowid: ?i64, keys: []const ?[]Value, conflict: ?ast.ConflictAction, upserts: []const ast.Upsert) Error!Outcome {
        if (try self.findUpsert(row, keys, upserts)) |outcome| return outcome;
        for ([_]bool{ false, true }) |is_replacing| {
            if (replaced_rowid != row.rowid and try self.cursor.seekRowid(row.rowid)) {
                const action = conflict orelse self.table.rowid_conflict orelse .abort;
                if ((action == .replace) == is_replacing) {
                    const outcome = try self.resolveClash(.{ .rowid = row.rowid, .index = null }, action, upserts);
                    if (outcome != .written) return outcome;
                }
            }
            // SQLite と同じく、新しいインデックスから調べる
            var position = self.indexes.len;
            while (position > 0) {
                position -= 1;
                const index = &self.indexes[position];
                const key = keys[position];
                if (!index.index.is_unique or key == null) continue;
                const action = conflict orelse index.index.conflict orelse .abort;
                if ((action == .replace) != is_replacing) continue;
                const rowid = try index.findConflict(key.?) orelse continue;
                if (rowid == replaced_rowid) continue;
                const outcome = try self.resolveClash(.{ .rowid = rowid, .index = index.index }, action, upserts);
                if (outcome != .written) return outcome;
            }
        }
        return .written;
    }

    /// 対象を指定した ON CONFLICT は、書かれた順に、ほかの一意制約より先に調べる
    fn findUpsert(self: *TableWriter, row: Row, keys: []const ?[]Value, upserts: []const ast.Upsert) Error!?Outcome {
        for (upserts) |*upsert| {
            if (upsert.target.len == 0) break;
            if (self.targets(upsert, null) and try self.cursor.seekRowid(row.rowid)) return .{ .conflict = .{ .rowid = row.rowid, .upsert = upsert } };
            for (self.indexes, keys) |*index, key| {
                if (!index.index.is_unique or key == null or !self.targets(upsert, index.index)) continue;
                const rowid = try index.findConflict(key.?) orelse continue;
                return .{ .conflict = .{ .rowid = rowid, .upsert = upsert } };
            }
        }
        return null;
    }

    fn resolveClash(self: *TableWriter, clash: Clash, action: ast.ConflictAction, upserts: []const ast.Upsert) Error!Outcome {
        for (upserts) |*upsert| {
            if (upsert.target.len == 0) return .{ .conflict = .{ .rowid = clash.rowid, .upsert = upsert } };
        }
        switch (action) {
            .ignore => return .ignored,
            .replace => {
                _ = try self.deleteRow(clash.rowid, false);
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
        if (upsert.target.len == 0) return true;
        const known = index orelse {
            const expr = upsert.target[0].expr;
            return upsert.target.len == 1 and expr.* == .name and self.table.findColumn(expr.name.column) == rowid_column;
        };
        if (known.columns.len != upsert.target.len) return false;
        for (upsert.target) |term| {
            const expr = if (term.expr.* == .collate) term.expr.collate.operand else term.expr;
            if (expr.* != .name) return false;
            const wanted = self.table.findColumn(expr.name.column) orelse return false;
            const is_found = for (known.columns) |column| {
                if (column.column == wanted and (expr == term.expr or column.collation == term.expr.collate.collation)) break true;
            } else false;
            if (!is_found) return false;
        }
        return true;
    }

    /// ON CONFLICT の対象が、実在する一意制約を指しているか
    pub fn checkUpsertTarget(self: *const TableWriter, upsert: *const ast.Upsert) Error!void {
        if (self.targets(upsert, null)) return;
        for (self.table.indexes) |index| if (index.is_unique and self.targets(upsert, index)) return;
        return self.ctx.fail("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint", .{});
    }

    // ---- 書き込み ----

    fn indexKeys(self: *TableWriter, row: Row) Error![]?[]Value {
        const keys = try self.ctx.arena().alloc(?[]Value, self.indexes.len);
        for (self.indexes, keys) |*index, *key| key.* = try index.keyOf(self, row);
        return keys;
    }

    fn encodeRow(self: *TableWriter, row: Row) Error!void {
        const stored = try self.ctx.arena().alloc(Value, self.table.stored_columns.len);
        for (self.table.stored_columns, stored) |i, *target| {
            target.* = if (i == self.table.rowid_alias) .null else storedForm(row.values[i], self.table.columns[i].affinity);
        }
        try record.encode(self.ctx.gpa, &self.buffer, stored);
    }

    /// values の rowid の別名列が NULL なら、新しい番号を割り当てて書き戻す
    pub fn insertRow(self: *TableWriter, values: []Value, explicit_rowid: ?Value, conflict: ?ast.ConflictAction, upserts: []const ast.Upsert) Error!struct { Outcome, Row } {
        const requested = if (self.table.rowid_alias) |alias| values[alias] else explicit_rowid orelse .null;
        var row: Row = .{ .rowid = -1, .values = values };
        const numeric = try value_module.applyAffinity(requested, .integer, self.ctx.arena());
        if (numeric != .null and numeric != .int) return self.ctx.db.fail(error.Constraint, "datatype mismatch", .{});
        if (numeric == .int) row.rowid = numeric.int;
        try self.applyColumnTypes(values);
        if (self.triggers.has(.before, .insert)) {
            try self.computeGenerated(row, .all);
            if (!try self.triggers.fire(.before, null, row)) return .{ .ignored, row };
        }
        if (numeric == .null) row.rowid = try self.nextRowid();
        if (self.table.rowid_alias) |alias| values[alias] = .{ .int = row.rowid };
        try self.computeGenerated(row, .all);
        if (!try self.checkRow(row, conflict)) return .{ .ignored, row };
        const keys = try self.indexKeys(row);
        const outcome = try self.resolveClashes(row, null, keys, conflict, upserts);
        if (outcome != .written) return .{ outcome, row };

        for (self.indexes, keys) |*index, key| if (key) |known| try index.insert(self, known);
        try self.encodeRow(row);
        if (try self.cursor.seekRowid(row.rowid)) return error.Corrupt;
        try self.cursor.insertRow(row.rowid, self.buffer.items);
        if (self.table.is_autoincrement) {
            const sequence = try self.loadSequence();
            if (row.rowid > sequence.value) {
                sequence.value = row.rowid;
                sequence.is_changed = true;
            }
        }
        try self.foreign_keys.afterChange(null, row);
        self.ctx.db.countChange();
        self.ctx.db.last_insert_rowid = row.rowid;
        _ = try self.triggers.fire(.after, null, row);
        return .{ .written, row };
    }

    pub fn updateRow(self: *TableWriter, old: Row, values: []Value, explicit_rowid: ?Value, conflict: ?ast.ConflictAction) Error!struct { Outcome, Row } {
        var row: Row = .{ .rowid = old.rowid, .values = values };
        const requested: ?Value = explicit_rowid orelse if (self.table.rowid_alias) |alias| values[alias] else null;
        if (requested) |value| {
            const numeric = try value_module.applyAffinity(value, .integer, self.ctx.arena());
            if (numeric != .int) return self.ctx.db.fail(error.Constraint, "datatype mismatch", .{});
            row.rowid = numeric.int;
            if (self.table.rowid_alias) |alias| values[alias] = numeric;
        }
        try self.applyColumnTypes(values);
        try self.computeGenerated(row, .all);
        if (self.triggers.has(.before, .update)) {
            if (!try self.triggers.fire(.before, old, row)) return .{ .ignored, row };
            // トリガーが対象の行を消したら、更新しない
            if (!try self.cursor.seekRowid(old.rowid)) return .{ .ignored, row };
        }
        if (!try self.checkRow(row, conflict)) return .{ .ignored, row };
        const old_keys = try self.indexKeys(old);
        const keys = try self.indexKeys(row);
        const outcome = try self.resolveClashes(row, old.rowid, keys, conflict, &.{});
        if (outcome != .written) return .{ outcome, row };

        for (self.indexes, old_keys, keys) |*index, old_key, key| {
            if (old_key != null and key != null and isSameKey(old_key.?, key.?)) continue;
            if (old_key) |known| try index.remove(known);
            if (key) |known| try index.insert(self, known);
        }
        try self.encodeRow(row);
        if (!try self.cursor.seekRowid(old.rowid)) return error.Corrupt;
        if (row.rowid == old.rowid) {
            try self.cursor.replaceRow(row.rowid, self.buffer.items);
        } else {
            try self.cursor.deleteCurrent();
            if (try self.cursor.seekRowid(row.rowid)) return error.Corrupt;
            try self.cursor.insertRow(row.rowid, self.buffer.items);
        }
        try self.foreign_keys.afterChange(old, row);
        self.ctx.db.countChange();
        _ = try self.triggers.fire(.after, old, row);
        return .{ .written, row };
    }

    /// 照合順序では等しくても、バイト列が違えばインデックスを書き直す
    fn isSameKey(a: []const Value, b: []const Value) bool {
        for (a, b) |x, y| {
            if (std.meta.activeTag(x) != std.meta.activeTag(y) or value_module.compare(x, y, .binary) != .eq) return false;
        }
        return true;
    }

    /// 削除した行を返す。行がないか、トリガーが中止したら null
    pub fn deleteRow(self: *TableWriter, rowid: i64, fires_triggers: bool) Error!?Row {
        const row = try self.load(rowid) orelse return null;
        if (fires_triggers and self.triggers.has(.before, .delete)) {
            if (!try self.triggers.fire(.before, row, null)) return null;
            if (!try self.cursor.seekRowid(rowid)) return null;
        }
        const keys = try self.indexKeys(row);
        for (self.indexes, keys) |*index, key| if (key) |known| try index.remove(known);
        if (!try self.cursor.seekRowid(rowid)) return error.Corrupt;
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
        var arena_state: std.heap.ArenaAllocator = .init(self.ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var keys: std.ArrayList([]const Value) = .empty;
        const mark = self.ctx.temp.mark();
        var is_present = try self.cursor.first();
        while (is_present) : (is_present = try self.cursor.next()) {
            defer self.ctx.temp.release(mark);
            const rowid = try self.cursor.rowidOfCurrent();
            const key = try writer.keyOf(self, .{ .rowid = rowid, .values = try self.decodeCurrent(rowid) }) orelse continue;
            try keys.append(arena, try @import("rowmap.zig").dupeRow(arena, key));
        }
        self.cursor.reset();
        std.mem.sortUnstable([]const Value, keys.items, wanted.key_parts, lessThanKey);
        for (keys.items, 0..) |key, i| {
            if (wanted.is_unique and i > 0 and isDuplicate(keys.items[i - 1], key, wanted.key_parts)) {
                _ = try self.resolveClash(.{ .rowid = 0, .index = wanted }, .abort, &.{});
            }
            try record.encode(self.ctx.gpa, &self.buffer, key);
            try writer.cursor.appendKey(self.buffer.items);
        }
    }

    fn compareKeys(a: []const Value, b: []const Value, parts: []const record.KeyPart) std.math.Order {
        for (a, b, parts[0..a.len]) |x, y, part| {
            const order = value_module.compare(x, y, part.collation);
            if (order != .eq) return if (part.descending) order.invert() else order;
        }
        return .eq;
    }

    fn lessThanKey(parts: []record.KeyPart, a: []const Value, b: []const Value) bool {
        return compareKeys(a, b, parts) == .lt;
    }

    fn isDuplicate(a: []const Value, b: []const Value, parts: []const record.KeyPart) bool {
        const len = a.len - 1;
        for (a[0..len]) |value| if (value == .null) return false;
        return compareKeys(a[0..len], b[0..len], parts) == .eq;
    }
};
