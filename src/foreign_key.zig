const std = @import("std");
const ast = @import("ast.zig");
const os = @import("os.zig");
const program = @import("program.zig");
const rowmap = @import("rowmap.zig");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const Context = @import("context.zig").Context;
const Row = @import("writer.zig").Row;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

/// 参照が切れているかもしれないキー。即時制約なら文の終わり、遅延制約ならコミット時に確かめる
pub const PendingCheck = struct {
    child: []const u8,
    key_position: usize,
    values: []const Value,
};

const max_key_columns = 32;

const Names = struct {
    columns: [max_key_columns][]const u8 = undefined,
    len: usize,

    fn slice(self: *const Names) []const []const u8 {
        return self.columns[0..self.len];
    }
};

/// REFERENCES で列を省略したら、親の主キーを指す
fn parentColumns(ctx: *Context, child: *const schema.Table, key: *const ast.ForeignKey, parent: *const schema.Table) Error!Names {
    const mismatch = "foreign key mismatch - \"{s}\" referencing \"{s}\"";
    const count = key.columns.len;
    var names: Names = .{ .len = count };
    if (count > max_key_columns) return ctx.fail(mismatch, .{ child.name, parent.name });
    if (key.parent_columns.len == count) {
        @memcpy(names.columns[0..count], key.parent_columns);
        if (isUnique(parent, names.slice())) return names;
    } else if (key.parent_columns.len == 0 and parent.primary_key.len == count) {
        for (parent.primary_key, names.columns[0..count]) |column, *name| name.* = column.name;
        return names;
    }
    return ctx.fail(mismatch, .{ child.name, parent.name });
}

/// 列の組が、主キーか一意インデックスと一致するか
fn isUnique(table: *const schema.Table, names: []const []const u8) bool {
    if (names.len == 1) if (table.findColumn(names[0])) |column| {
        if (column == schema.rowid_column) return true;
    };
    for (table.indexes) |index| {
        if (!index.is_unique or index.where_text != null or index.columns.len != names.len) continue;
        const covers = for (names) |name| {
            const wanted = table.findColumn(name) orelse break false;
            for (index.columns) |column| {
                if (column.column == wanted) break;
            } else break false;
        } else true;
        if (covers) return true;
    }
    return false;
}

fn valuesOf(ctx: *Context, table: *const schema.Table, names: []const []const u8, row: Row) Error![]Value {
    const values = try ctx.arena().alloc(Value, names.len);
    for (names, values) |name, *value| {
        const column = table.findColumn(name) orelse return ctx.fail("unknown column \"{s}\" in foreign key definition", .{name});
        value.* = if (column == schema.rowid_column) .{ .int = row.rowid } else row.values[column];
    }
    return values;
}

fn hasNull(values: []const Value) bool {
    for (values) |value| if (value == .null) return true;
    return false;
}

fn areEqual(a: []const Value, b: []const Value) bool {
    for (a, b) |x, y| if (value_module.compare(x, y, .binary) != .eq) return false;
    return true;
}

fn appendQuoted(arena: Allocator, sql: *std.ArrayList(u8), name: []const u8) Error!void {
    try sql.append(arena, '"');
    for (name) |byte| try sql.appendNTimes(arena, byte, if (byte == '"') 2 else 1);
    try sql.append(arena, '"');
}

fn appendCondition(arena: Allocator, sql: *std.ArrayList(u8), names: []const []const u8) Error!void {
    for (names, 1..) |name, i| {
        try sql.appendSlice(arena, if (i == 1) " WHERE " else " AND ");
        try appendQuoted(arena, sql, name);
        try sql.print(arena, "=?{d}", .{i});
    }
}

fn exists(ctx: *Context, table: []const u8, names: []const []const u8, values: []const Value) Error!bool {
    const arena = ctx.arena();
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(arena, "SELECT 1 FROM ");
    try appendQuoted(arena, &sql, table);
    try appendCondition(arena, &sql, names);
    return program.hasRow(ctx, sql.items, values);
}

/// 子の行が指す親の行がなければ true
pub fn isOrphan(ctx: *Context, child: *const schema.Table, key: *const ast.ForeignKey, row: Row) Error!bool {
    const values = try valuesOf(ctx, child, key.columns, row);
    if (hasNull(values)) return false;
    const parent = ctx.db.schema.findTable(key.parent) orelse return true;
    const names = try parentColumns(ctx, child, key, parent);
    return !try exists(ctx, parent.name, names.slice(), values);
}

/// 子の行があるのに親の行がなければ false
pub fn holds(ctx: *Context, check: PendingCheck) Error!bool {
    const child = ctx.db.schema.findTable(check.child) orelse return true;
    if (check.key_position >= child.foreign_keys.len) return true;
    const key = &child.foreign_keys[check.key_position];
    if (ctx.db.schema.findTable(key.parent)) |parent| {
        const names = try parentColumns(ctx, child, key, parent);
        if (try exists(ctx, parent.name, names.slice(), check.values)) return true;
    }
    return !try exists(ctx, child.name, key.columns, check.values);
}

/// 外部キーの親として参照されているか
pub fn isReferenced(known: *const schema.Schema, table: *const schema.Table) bool {
    for (known.tables.items) |child| {
        for (child.foreign_keys) |key| if (std.ascii.eqlIgnoreCase(key.parent, table.name)) return true;
    }
    return false;
}

/// 1 つのテーブルへの変更に伴う、外部キーの検査と連動
pub const Enforcer = struct {
    ctx: *Context,
    arena: Allocator,
    table: *const schema.Table,
    /// 検査が有効で、この表が外部キーの親か子か
    is_active: bool,

    pub fn init(ctx: *Context, arena: Allocator, table: *const schema.Table) Enforcer {
        const is_related = table.foreign_keys.len > 0 or isReferenced(ctx.db.schema, table);
        return .{ .ctx = ctx, .arena = arena, .table = table, .is_active = ctx.db.enforces_foreign_keys and is_related };
    }

    pub fn afterChange(self: *Enforcer, old: ?Row, new: ?Row) Error!void {
        if (!self.is_active) return;
        if (new) |row| try self.checkParents(old, row);
        if (old) |row| try self.updateChildren(row, new);
    }

    fn checkParents(self: *Enforcer, old: ?Row, new: Row) Error!void {
        for (self.table.foreign_keys, 0..) |*key, position| {
            const values = try valuesOf(self.ctx, self.table, key.columns, new);
            if (hasNull(values)) continue;
            if (old) |row| if (areEqual(values, try valuesOf(self.ctx, self.table, key.columns, row))) continue;
            const parent = self.ctx.db.schema.findTable(key.parent) orelse return self.ctx.fail("no such table: main.{s}", .{key.parent});
            const names = try parentColumns(self.ctx, self.table, key, parent);
            if (try exists(self.ctx, parent.name, names.slice(), values)) continue;
            try self.ctx.db.postponeCheck(key.is_deferred, .{ .child = self.table.name, .key_position = position, .values = values });
        }
    }

    fn updateChildren(self: *Enforcer, old: Row, new: ?Row) Error!void {
        for (self.ctx.db.schema.tables.items) |child| {
            for (child.foreign_keys, 0..) |*key, position| {
                if (!std.ascii.eqlIgnoreCase(key.parent, self.table.name)) continue;
                const names = try parentColumns(self.ctx, child, key, self.table);
                const old_values = try valuesOf(self.ctx, self.table, names.slice(), old);
                if (hasNull(old_values)) continue;
                const new_values = if (new) |row| try valuesOf(self.ctx, self.table, names.slice(), row) else null;
                if (new_values) |values| if (areEqual(old_values, values)) continue;
                if (!try exists(self.ctx, child.name, key.columns, old_values)) continue;
                const action = if (new == null) key.on_delete else key.on_update;
                switch (action) {
                    .no_action => try self.ctx.db.postponeCheck(key.is_deferred, .{ .child = child.name, .key_position = position, .values = old_values }),
                    .restrict => {
                        if (!self.ctx.db.defers_foreign_keys) return self.ctx.constraint("FOREIGN KEY constraint failed", .{});
                        try self.ctx.db.postponeCheck(true, .{ .child = child.name, .key_position = position, .values = old_values });
                    },
                    .cascade, .set_null, .set_default => try self.runAction(child, key, action, old_values, new_values),
                }
            }
        }
    }

    fn runAction(self: *Enforcer, child: *const schema.Table, key: *const ast.ForeignKey, action: ast.ForeignKeyAction, old: []const Value, new: ?[]const Value) Error!void {
        const arena = self.ctx.arena();
        var sql: std.ArrayList(u8) = .empty;
        const deletes = action == .cascade and new == null;
        try sql.appendSlice(arena, if (deletes) "DELETE FROM " else "UPDATE ");
        try appendQuoted(arena, &sql, child.name);
        if (!deletes) for (key.columns, 0..) |name, i| {
            try sql.appendSlice(arena, if (i == 0) " SET " else ", ");
            try appendQuoted(arena, &sql, name);
            switch (action) {
                .cascade => try sql.print(arena, "=?{d}", .{old.len + i + 1}),
                .set_default => {
                    const position = child.columnPosition(name) orelse return error.Corrupt;
                    try sql.print(arena, "=({s})", .{child.columns[position].default_text orelse "NULL"});
                },
                else => try sql.appendSlice(arena, "=NULL"),
            }
        };
        try appendCondition(arena, &sql, key.columns);
        try program.runNested(self.ctx, sql.items, try std.mem.concat(arena, Value, &.{ old, new orelse &.{} }));
    }
};
