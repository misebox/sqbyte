const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const mutation = @import("mutation.zig");
const os = @import("os.zig");
const parser_module = @import("parser.zig");
const program = @import("program.zig");
const record = @import("record.zig");
const foreign_key = @import("foreign_key.zig");
const schema = @import("schema.zig");
const tokenizer = @import("tokenizer.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Context = @import("context.zig").Context;
const Database = @import("database.zig").Database;
const Pager = @import("pager.zig").Pager;
const TableWriter = @import("writer.zig").TableWriter;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

/// ANALYZE の対象があるかを確かめる。統計は集めない
pub fn checkAnalyzeTarget(ctx: *Context, target: ?[]const u8) Error!void {
    const name = target orelse return;
    const is_schema_name = ctx.schemaOf(name) == null and (parser_module.Parser.isMain(name) or parser_module.Parser.isTemp(name));
    if (!is_schema_name and !isTableOrIndex(ctx, name)) return ctx.noSuch("table", name, "");
}

fn isTableOrIndex(ctx: *Context, name: []const u8) bool {
    if (ctx.isOutsideMain(name)) return false;
    return ctx.db.schema.findTable(name) != null or ctx.db.schema.findIndex(name) != null;
}

/// スキーマを変える文を実行する
pub fn run(ctx: *Context, statement: *ast.Statement) Error!void {
    var editor: Editor = .{ .ctx = ctx, .db = ctx.db, .arena = ctx.program_arena };
    switch (statement.*) {
        .create_table => |*definition| try editor.createTable(definition),
        .create_index => |*definition| try editor.createIndex(definition),
        .create_view => |*definition| try editor.createView(definition),
        .create_trigger => |*definition| try editor.createTrigger(definition),
        .drop => |definition| try editor.drop(definition.kind, definition.name, definition.if_exists),
        .alter => |*definition| try editor.alter(definition),
        .reindex => |target| try editor.reindex(target),
        .vacuum => try editor.vacuum(),
        else => unreachable,
    }
}

/// sqlite_master の 1 行
const Entry = struct {
    rowid: i64,
    values: []Value,

    const kind = 0;
    const name = 1;
    const table = 2;
    const root = 3;
    const sql = 4;

    fn has(self: Entry, field: usize, text: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.values[field].text, text);
    }
};

const Editor = struct {
    ctx: *Context,
    db: *Database,
    arena: Allocator,
    parameters: parser_module.Parameters = .{},

    fn binder(self: *Editor) Binder {
        return .{ .ctx = self.ctx, .arena = self.arena, .schema = self.db.schema, .parameters = &self.parameters };
    }

    // ---- sqlite_master ----

    fn loadEntries(self: *Editor) Error![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        var cursor = btree.Cursor.init(&self.db.pager, schema.schema_root, .table, &.{});
        defer cursor.reset();
        var is_present = try cursor.first();
        while (is_present) : (is_present = try cursor.next()) {
            const payload = try cursor.payload();
            const bytes = try self.arena.alloc(u8, payload.total);
            try btree.readPayload(&self.db.pager, payload, bytes);
            var values: std.ArrayList(Value) = .empty;
            try record.decodeAll(self.arena, bytes, &values);
            if (values.items.len < 5) return error.Corrupt;
            try entries.append(self.arena, .{ .rowid = try cursor.rowidOfCurrent(), .values = values.items });
        }
        return entries.items;
    }

    fn storeEntry(self: *Editor, entry: Entry) Error!void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.ctx.gpa);
        try record.encode(self.ctx.gpa, &bytes, entry.values);
        var cursor = btree.Cursor.init(&self.db.pager, schema.schema_root, .table, &.{});
        defer cursor.reset();
        if (try cursor.seekRowid(entry.rowid)) try cursor.replaceRow(entry.rowid, bytes.items) else try cursor.insertRow(entry.rowid, bytes.items);
    }

    fn addEntry(self: *Editor, kind: []const u8, name: []const u8, table: []const u8, root: u32, sql: ?[]const u8) Error!void {
        var cursor = btree.Cursor.init(&self.db.pager, schema.schema_root, .table, &.{});
        const largest = if (try cursor.last()) try cursor.rowidOfCurrent() else 0;
        cursor.reset();
        var values = [_]Value{
            .{ .text = kind },
            .{ .text = name },
            .{ .text = table },
            .{ .int = root },
            if (sql) |text| .{ .text = text } else .null,
        };
        try self.storeEntry(.{ .rowid = largest + 1, .values = &values });
    }

    fn removeEntry(self: *Editor, entry: Entry) Error!void {
        var cursor = btree.Cursor.init(&self.db.pager, schema.schema_root, .table, &.{});
        defer cursor.reset();
        if (try cursor.seekRowid(entry.rowid)) try cursor.deleteCurrent();
    }

    fn reload(self: *Editor) Error!void {
        const pager = &self.db.pager;
        try pager.setHeaderField(.schema_cookie, try pager.headerField(.schema_cookie) +% 1);
        try self.db.reloadSchema();
    }

    // ---- CREATE ----

    /// 名前を使えるなら true。IF NOT EXISTS で何もしなくてよければ false
    /// 表かビューの定義 `CREATE TABLE 名前 ...` の、書かれたままの名前。SQLite はエラーにこの形で出す
    fn writtenName(text: []const u8) []const u8 {
        const keyword = tokenizer.nextToken(text, tokenizer.nextToken(text, 0).end);
        const name = tokenizer.nextToken(text, keyword.end);
        return text[name.start..name.end];
    }

    fn claimName(self: *Editor, name: []const u8, kind: ast.ObjectKind, if_not_exists: bool) Error!bool {
        return self.claimWrittenName(name, null, kind, if_not_exists);
    }

    fn claimWrittenName(self: *Editor, name: []const u8, written: ?[]const u8, kind: ast.ObjectKind, if_not_exists: bool) Error!bool {
        const known = self.db.schema;
        if (std.ascii.startsWithIgnoreCase(name, "sqlite_")) return self.ctx.fail("object name reserved for internal use: {s}", .{name});
        const holder: ?ast.ObjectKind = if (kind == .trigger)
            (if (known.findTrigger(name) != null) .trigger else null)
        else if (known.findTable(name) != null)
            .table
        else if (known.findView(name) != null)
            .view
        else if (known.findIndex(name) != null)
            .index
        else
            null;
        if (holder) |found| {
            const is_same_space = (found == .index) == (kind == .index);
            if (is_same_space and if_not_exists) return false;
            if (is_same_space) return self.ctx.fail("{s} {s} already exists", .{ @tagName(found), written orelse name });
            return self.ctx.fail("there is already {s} named {s}", .{ if (found == .index) "an index" else "a table", name });
        }
        return true;
    }

    fn createTable(self: *Editor, requested: *const ast.CreateTable) Error!void {
        if (!try self.claimWrittenName(requested.name, writtenName(requested.text), .table, requested.if_not_exists)) return;
        const select = requested.as_select orelse return self.addTable(requested);

        var compiler = self.binder();
        const described = try compiler.compileSelect(select);
        const text = try self.describeQuery(requested.name, described.columns);
        // sqlite_schema を読む SELECT は、作る表の行を含めないよう、表を作る前に全て読む
        const reads_schema = for (compiler.read_tables.items) |table| {
            if (table.root == schema.schema_root) break true;
        } else false;
        const rows: ?[]const []const Value = if (reads_schema) try described.materialize() else null;
        var definition_parser = parser_module.Parser.init(self.arena, text, &self.parameters);
        const statement = definition_parser.statement() catch |err| return self.ctx.parseFailure(&definition_parser, err);
        try self.addTable(&statement.create_table);

        const changes = self.db.changes;
        const last_insert_rowid = self.db.last_insert_rowid;
        defer {
            self.db.changes = changes;
            self.db.last_insert_rowid = last_insert_rowid;
        }
        const writer = try self.openWriter(self.db.schema.findTable(requested.name).?);
        defer writer.reset();
        const mark = self.ctx.temp.mark();
        if (rows) |known| {
            for (known) |row| {
                defer self.ctx.temp.release(mark);
                _ = try writer.insertRow(try self.ctx.arena().dupe(Value, row), null, null, &.{});
            }
            return;
        }
        // 行をメモリーに溜めず、読みながら挿入する。
        // スキーマを読み直すと described の指す表は無効になるので、新しいスキーマで作り直す
        var compiler_after = self.binder();
        const query = try compiler_after.compileSelect(try compiler_after.parseSelect(requested.as_select_text));
        try query.open();
        defer query.reset();
        const row_mark = self.ctx.temp.mark();
        while (try query.next()) {
            _ = try writer.insertRow(try self.ctx.arena().dupe(Value, query.row), null, null, &.{});
            if (query.releasesRowsLate()) continue;
            self.ctx.temp.release(row_mark);
        }
    }

    /// CREATE TABLE AS の列定義を組み立てる
    fn describeQuery(self: *Editor, name: []const u8, columns: []const @import("source.zig").ColumnInfo) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try text.print(self.arena, "CREATE TABLE {s}(", .{try quoteName(self.arena, name)});
        const names = try self.arena.alloc([]const u8, columns.len);
        for (columns, 0..) |column, i| {
            names[i] = column.name;
            var suffix: usize = 1;
            while (containsName(names[0..i], names[i])) : (suffix += 1) {
                names[i] = try std.fmt.allocPrint(self.arena, "{s}:{d}", .{ column.name, suffix });
            }
            const type_name = if (column.affinity) |affinity| switch (affinity) {
                .integer => " INT",
                .real => " REAL",
                .text => " TEXT",
                .numeric => " NUM",
                .blob => "",
            } else "";
            try text.print(self.arena, "{s}{s}{s}", .{ if (i > 0) "," else "", try quoteName(self.arena, names[i]), type_name });
        }
        try text.append(self.arena, ')');
        return text.items;
    }

    fn containsName(names: []const []const u8, name: []const u8) bool {
        for (names) |existing| if (std.ascii.eqlIgnoreCase(existing, name)) return true;
        return false;
    }

    fn addTable(self: *Editor, definition: *const ast.CreateTable) Error!void {
        if (definition.is_without_rowid) {
            if (definition.is_autoincrement) return self.ctx.fail("AUTOINCREMENT not allowed on WITHOUT ROWID tables", .{});
            for (definition.uniques) |unique| {
                if (unique.is_primary) break;
            } else return self.ctx.fail("PRIMARY KEY missing on table {s}", .{definition.name});
        }
        for (definition.uniques) |unique| {
            for (unique.columns) |key| {
                const found = for (definition.columns) |column| {
                    if (std.ascii.eqlIgnoreCase(column.name, key.name)) break column;
                } else return self.ctx.fail("table {s} has no column named {s}", .{ definition.name, key.name });
                if (unique.is_primary and found.generated != null) return self.ctx.fail("generated columns cannot be part of the PRIMARY KEY", .{});
            }
        }
        if (unknownForeignKeyColumn(definition)) |name| return self.ctx.fail("unknown column \"{s}\" in foreign key definition", .{name});
        if (definition.is_strict) for (definition.columns) |column| try self.checkStrictColumn(definition.name, column);
        const pager = &self.db.pager;
        const root = try btree.createTree(pager, if (definition.is_without_rowid) .index else .table);
        try self.addEntry("table", definition.name, definition.name, root, definition.text);
        if (definition.is_autoincrement and self.db.schema.findTable("sqlite_sequence") == null) {
            try self.addEntry("table", "sqlite_sequence", "sqlite_sequence", try btree.createTree(pager, .table), "CREATE TABLE sqlite_sequence(name,seq)");
        }
        try self.reload();
        const table = self.db.schema.findTable(definition.name) orelse return error.Corrupt;
        if (definition.is_autoincrement and table.rowid_alias == null) return self.ctx.fail("AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY", .{});
        if (table.indexes.len > 0) {
            for (table.indexes) |index| if (!index.isClustered()) try self.addEntry("index", index.name, table.name, try btree.createTree(pager, .index), null);
            try self.reload();
        }
        // CHECK の式が正しいかを確かめる
        _ = try self.openWriter(self.db.schema.findTable(definition.name).?);
    }

    /// 外部キーの子の列のうち、表にない最初の列
    fn unknownForeignKeyColumn(definition: *const ast.CreateTable) ?[]const u8 {
        for (definition.foreign_keys) |key| for (key.columns) |name| {
            for (definition.columns) |column| {
                if (std.ascii.eqlIgnoreCase(column.name, name)) break;
            } else return name;
        };
        return null;
    }

    fn checkStrictColumn(self: *Editor, table: []const u8, column: ast.ColumnDef) Error!void {
        if (column.type_name.len == 0) return self.ctx.fail("missing datatype for {s}.{s}", .{ table, column.name });
        for ([_][]const u8{ "INT", "INTEGER", "REAL", "TEXT", "BLOB", "ANY" }) |allowed| {
            if (std.ascii.eqlIgnoreCase(column.type_name, allowed)) return;
        }
        return self.ctx.fail("unknown datatype for {s}.{s}: \"{s}\"", .{ table, column.name, column.type_name });
    }

    fn openWriter(self: *Editor, table: *const schema.Table) Error!*TableWriter {
        for (table.columns) |column| {
            if (column.generated == null) break;
        } else return self.ctx.fail("must have at least one non-generated column", .{});
        var compiler = self.binder();
        return .init(&compiler, table, &.{});
    }

    fn createIndex(self: *Editor, definition: *const ast.CreateIndex) Error!void {
        if (!try self.claimName(definition.name, .index, definition.if_not_exists)) return;
        const table = self.db.schema.findTable(definition.table) orelse {
            if (self.db.schema.findView(definition.table) != null) return self.ctx.fail("views may not be indexed", .{});
            return self.ctx.fail("no such table: main.{s}", .{definition.table});
        };
        if (std.ascii.startsWithIgnoreCase(table.name, "sqlite_")) return self.ctx.fail("table {s} may not be indexed", .{table.name});
        const root = try btree.createTree(&self.db.pager, .index);
        try self.addEntry("index", definition.name, table.name, root, definition.text);
        try self.reload();
        const index = self.db.schema.findIndex(definition.name) orelse return error.Corrupt;
        const writer = try self.openWriter(index.table);
        defer writer.reset();
        try writer.fillIndex(index);
    }

    fn createView(self: *Editor, definition: *const ast.CreateView) Error!void {
        if (!try self.claimWrittenName(definition.name, writtenName(definition.text), .view, definition.if_not_exists)) return;
        try self.addEntry("view", definition.name, definition.name, 0, definition.text);
        try self.reload();
    }

    fn createTrigger(self: *Editor, definition: *const ast.CreateTrigger) Error!void {
        if (!try self.claimName(definition.name, .trigger, definition.if_not_exists)) return;
        const is_view = self.db.schema.findView(definition.table) != null;
        const table = if (is_view) definition.table else (self.db.schema.findTable(definition.table) orelse
            return self.ctx.fail("no such table: main.{s}", .{definition.table})).name;
        if (is_view and definition.timing != .instead_of)
            return self.ctx.fail("cannot create {s} trigger on view: {s}", .{ if (definition.timing == .before) "BEFORE" else "AFTER", table });
        if (!is_view and definition.timing == .instead_of) return self.ctx.fail("cannot create INSTEAD OF trigger on table: {s}", .{table});
        if (std.ascii.startsWithIgnoreCase(table, "sqlite_")) return self.ctx.fail("cannot create trigger on system table", .{});
        try self.addEntry("trigger", definition.name, table, 0, definition.text);
        try self.reload();
    }

    // ---- DROP ----

    fn drop(self: *Editor, kind: ast.ObjectKind, name: []const u8, if_exists: bool) Error!void {
        const known = self.db.schema;
        if (self.ctx.isOutsideMain(name)) return if (if_exists) {} else self.ctx.noSuch(@tagName(kind), name, "");
        const actual: ?[]const u8 = switch (kind) {
            .table => if (known.findTable(name)) |table| table.name else null,
            .view => if (known.findView(name)) |view| view.name else null,
            .index => if (known.findIndex(name)) |index| index.name else null,
            .trigger => if (known.findTrigger(name)) |trigger| trigger.name else null,
        };
        const target = actual orelse {
            if (kind == .table and known.findView(name) != null) return self.ctx.fail("use DROP VIEW to delete view {s}", .{name});
            if (kind == .view and known.findTable(name) != null) return self.ctx.fail("use DROP TABLE to delete table {s}", .{name});
            if (if_exists) return;
            return self.ctx.noSuch(@tagName(kind), name, "");
        };
        if (kind == .index and known.findIndex(target).?.is_implicit)
            return self.ctx.fail("index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped", .{});
        if (kind == .table) {
            if (std.ascii.startsWithIgnoreCase(target, "sqlite_")) return self.ctx.fail("table {s} may not be dropped", .{target});
            const table = known.findTable(target).?;
            if (self.db.enforces_foreign_keys and foreign_key.isReferenced(known, table)) {
                self.db.dropping_table = table;
                defer self.db.dropping_table = null;
                const sql = try std.fmt.allocPrint(self.arena, "DELETE FROM {s}", .{try quoteName(self.arena, target)});
                try program.runNested(self.ctx, sql, &.{});
            }
            if (table.is_autoincrement) {
                try program.runNested(self.ctx, "DELETE FROM sqlite_sequence WHERE name=?1", &.{.{ .text = target }});
            }
        }
        const removes_dependents = kind == .table or kind == .view;
        const entries = try self.loadEntries();
        for (entries) |entry| {
            const is_target = entry.has(Entry.kind, @tagName(kind)) and entry.has(Entry.name, target);
            const is_dependent = removes_dependents and entry.has(Entry.table, target);
            if (!is_target and !is_dependent) continue;
            const root = value_module.toInt(entry.values[Entry.root]);
            try self.removeEntry(entry);
            entry.values[Entry.root] = .{ .int = 0 };
            if (root <= 0) continue;
            const moved = try btree.dropTree(&self.db.pager, std.math.cast(u32, root) orelse return error.Corrupt) orelse continue;
            for (entries) |other| {
                if (value_module.toInt(other.values[Entry.root]) != moved) continue;
                other.values[Entry.root] = .{ .int = root };
                try self.storeEntry(other);
                break;
            }
        }
        try self.reload();
    }

    // ---- ALTER ----

    fn alter(self: *Editor, definition: *const ast.Alter) Error!void {
        const edits_constraints = switch (definition.action) {
            .drop_constraint, .drop_not_null, .set_not_null, .add_check => true,
            else => false,
        };
        if (self.ctx.isOutsideMain(definition.table)) return self.ctx.noSuch("table", definition.table, "");
        const table = self.db.schema.findTable(definition.table) orelse {
            const view = self.db.schema.findView(definition.table) orelse return self.ctx.noSuch("table", definition.table, "");
            return switch (definition.action) {
                .rename_table => self.ctx.fail("view {s} may not be altered", .{definition.table}),
                .rename_column => self.ctx.fail("cannot rename columns of view \"{s}\"", .{view.name}),
                .drop_column => self.ctx.fail("cannot drop column from view \"{s}\"", .{view.name}),
                .add_column => self.ctx.fail("Cannot add a column to a view", .{}),
                else => self.ctx.fail("cannot edit constraints of view \"{s}\"", .{view.name}),
            };
        };
        if (table.is_read_only or std.ascii.startsWithIgnoreCase(table.name, "sqlite_")) return self.ctx.fail("table {s} may not be altered", .{table.name});
        if (edits_constraints) return self.editConstraints(table, definition);
        const when = switch (definition.action) {
            .rename_table, .rename_column => " after rename",
            .add_column => " after add column",
            .drop_column => " after drop column",
            else => unreachable,
        };
        // 変更の前から壊れているビューやトリガーがあれば、何も変えない
        if (definition.action != .add_column) try self.verifyDependents("");
        const name = switch (definition.action) {
            .rename_table => |to| name: {
                try self.renameTable(table, to);
                break :name to;
            },
            .rename_column => |names| name: {
                try self.renameColumn(table, names.from, names.to);
                break :name table.name;
            },
            .add_column => |added| name: {
                try self.addColumn(table, added.definition, added.text, added.has_key);
                break :name table.name;
            },
            .drop_column => |column| name: {
                try self.dropColumn(table, column);
                break :name table.name;
            },
            else => unreachable,
        };
        _ = try self.openWriter(self.db.schema.findTable(name) orelse return error.Corrupt);
        try self.verifyDependents(when);
    }

    fn editConstraints(self: *Editor, table: *const schema.Table, definition: *const ast.Alter) Error!void {
        const sql = table.text;
        const edited = switch (definition.action) {
            .drop_constraint => |name| try dropConstraint(self.ctx, self.arena, sql, .{ .name = name }),
            .drop_not_null => |column| try dropConstraint(self.ctx, self.arena, sql, .{ .not_null_of = try self.columnIndex(table, column) }),
            .set_not_null => |set| edited: {
                const column = try self.columnIndex(table, set.column);
                try self.failIfAnyRow(try self.rowsWhere(table, "{s} IS NULL", .{try inQuotes(self.arena, table.columns[column].name)}));
                const without = try dropConstraint(self.ctx, self.arena, sql, .{ .not_null_of = column });
                break :edited try addConstraint(self.arena, without, set.text, column);
            },
            .add_check => |check| edited: {
                // 条件の後の改行は、条件が行コメントで終わっていても括弧を閉じるため
                const violations = try self.rowsWhere(table, "NOT ({s}\n)", .{check.condition});
                if (check.name) |name| if (try hasConstraint(self.arena, sql, name)) return self.ctx.fail("constraint {s} already exists", .{name});
                try self.failIfAnyRow(violations);
                break :edited try addConstraint(self.arena, sql, check.text, null);
            },
            else => unreachable,
        };
        try self.replaceTableText(table, edited);
    }

    fn columnIndex(self: *Editor, table: *const schema.Table, name: []const u8) Error!usize {
        return table.columnPosition(name) orelse self.ctx.fail("no such column: {s}", .{name});
    }

    fn rowsWhere(self: *Editor, table: *const schema.Table, comptime condition: []const u8, args: anytype) Error!*@import("select.zig").Query {
        const text = try std.fmt.allocPrint(self.arena, "SELECT 1 FROM {s} WHERE " ++ condition, .{try inQuotes(self.arena, table.name)} ++ args);
        var compiler = self.binder();
        return compiler.compileSelect(try compiler.parseSelect(text));
    }

    fn failIfAnyRow(self: *Editor, query: *@import("select.zig").Query) Error!void {
        try query.open();
        defer query.reset();
        if (try query.next()) return self.ctx.constraint("constraint failed", .{});
    }

    /// 変更した名前を参照しているビューやトリガーがあれば、変更を拒否する
    fn verifyDependents(self: *Editor, when: []const u8) Error!void {
        self.ctx.checks_names_only = true;
        defer self.ctx.checks_names_only = false;
        for (self.db.schema.views.items) |view| {
            var compiler = self.binder();
            _ = compiler.compileView(view) catch |err| return self.dependentFailure("view", view.name, when, err);
        }
        for (self.db.schema.triggers.items) |trigger| {
            var compiler = self.binder();
            self.verifyTrigger(&compiler, trigger) catch |err| return self.dependentFailure("trigger", trigger.name, when, err);
        }
    }

    fn verifyTrigger(self: *Editor, compiler: *Binder, trigger: *schema.Trigger) Error!void {
        const table: *const schema.Table = self.db.schema.findTable(trigger.table) orelse
            try mutation.Mutation.tableOfView(compiler, self.db.schema.findView(trigger.table) orelse return);
        var set: program.TriggerSet = try .init(compiler, table, &.{trigger});
        try set.compile(&set.items[0], trigger.event != .insert, trigger.event != .delete);
    }

    fn dependentFailure(self: *Editor, kind: []const u8, name: []const u8, when: []const u8, err: Error) Error {
        if (err != error.Sql) return err;
        return self.ctx.fail("error in {s} {s}{s}: {s}", .{ kind, name, when, try self.arena.dupe(u8, self.db.message.items) });
    }

    fn renameTable(self: *Editor, table: *const schema.Table, to: []const u8) Error!void {
        if (!std.ascii.eqlIgnoreCase(table.name, to)) _ = try self.claimName(to, .table, false);
        for (try self.loadEntries()) |entry| {
            const is_own = entry.has(Entry.table, table.name);
            const kind = entry.values[Entry.kind].text;
            const is_table = std.mem.eql(u8, kind, "table");
            if (entry.values[Entry.sql] == .text) {
                const scope: RenameScope = if (std.mem.eql(u8, kind, "trigger") or std.mem.eql(u8, kind, "view"))
                    .everything
                else if (is_own)
                    .own_definition
                else if (is_table)
                    .parents
                else
                    continue;
                const sql = entry.values[Entry.sql].text;
                const renamed = try self.renameTableIn(sql, scope, table.name, to);
                if (!is_own and renamed.ptr == sql.ptr) continue;
                entry.values[Entry.sql].text = renamed;
            } else if (is_own) {
                const prefix = try std.fmt.allocPrint(self.arena, "sqlite_autoindex_{s}_", .{table.name});
                const suffix = entry.values[Entry.name].text[prefix.len..];
                entry.values[Entry.name].text = try std.fmt.allocPrint(self.arena, "sqlite_autoindex_{s}_{s}", .{ to, suffix });
            } else continue;
            if (is_own) entry.values[Entry.table].text = to;
            if (is_own and is_table) entry.values[Entry.name].text = to;
            try self.storeEntry(entry);
        }
        if (table.is_autoincrement) {
            try program.runNested(self.ctx, "UPDATE sqlite_sequence SET name=?2 WHERE name=?1", &.{ .{ .text = table.name }, .{ .text = to } });
        }
        try self.reload();
    }

    const RenameScope = enum {
        /// トリガーとビュー: 本体の中の全ての参照
        everything,
        /// 名前を変える表とそのインデックス: 自分の名前と、式の中の `t.c`
        own_definition,
        /// ほかの表: REFERENCES の親だけ
        parents,
    };

    /// 定義の SQL の中で表 from を指す名前を、引用符で囲んだ to に書き換える。変わらなければ sql をそのまま返す。
    /// 名前を解決しないので、同じ名前の CTE があれば FROM の中を、同じ名前の別名があれば `t.c` の `t` を書き換えない。
    /// その結果 from への参照が残れば、後の検証がエラーにする
    fn renameTableIn(self: *Editor, sql: []const u8, scope: RenameScope, from: []const u8, to: []const u8) Error![]const u8 {
        var mentions: std.ArrayList(parser_module.TableMention) = .empty;
        var parser = parser_module.Parser.init(self.arena, sql, &self.parameters);
        parser.mentions = &mentions;
        _ = parser.statement() catch |err| return self.ctx.parseFailure(&parser, err);

        var is_alias = false;
        var is_common_table = false;
        for (mentions.items) |item| {
            if (!isNamed(sql[item.start..item.end], from)) continue;
            if (item.kind == .alias) is_alias = true;
            if (item.kind == .common_table) is_common_table = true;
        }
        const quoted = try inQuotes(self.arena, to);
        var output: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        for (mentions.items) |item| {
            const is_renamed = switch (item.kind) {
                .target => scope != .parents,
                .source => scope == .everything and !is_common_table,
                .parent => scope != .everything,
                .qualifier => scope != .parents and !is_alias,
                .alias, .common_table => false,
            };
            if (!is_renamed or !isNamed(sql[item.start..item.end], from)) continue;
            try output.appendSlice(self.arena, sql[copied..item.start]);
            try output.appendSlice(self.arena, quoted);
            copied = item.end;
        }
        if (copied == 0) return sql;
        try output.appendSlice(self.arena, sql[copied..]);
        return output.items;
    }

    fn renameColumn(self: *Editor, table: *const schema.Table, from: []const u8, to: []const u8) Error!void {
        const position = table.columnPosition(from) orelse return self.ctx.fail("no such column: \"{s}\"", .{from});
        if (!std.ascii.eqlIgnoreCase(from, to) and table.columnPosition(to) != null) return self.ctx.fail("error in table {s} after rename: duplicate column name: {s}", .{ table.name, to });
        const bodies = try self.renameColumnInBodies(table, position, from, to);
        for (try self.loadEntries()) |entry| {
            if (entry.values[Entry.sql] != .text) continue;
            const kind = entry.values[Entry.kind].text;
            const is_index = std.mem.eql(u8, kind, "index");
            const is_own = entry.has(Entry.table, table.name);
            const sql = &entry.values[Entry.sql].text;
            if (std.mem.eql(u8, kind, "table") or (is_index and is_own)) {
                sql.* = try renameColumnIn(self.arena, sql.*, is_own, table.name, from, to);
            } else for (bodies) |body| {
                if (entry.has(Entry.kind, body.kind) and entry.has(Entry.name, body.name)) sql.* = body.text;
            }
            try self.storeEntry(entry);
        }
        try self.reload();
    }

    const Body = struct { kind: []const u8, name: []const u8, text: []const u8 };

    /// ビューとトリガーの定義を、table の position 番目の列を指す名前を to に変えて返す。
    /// どの名前がその列を指すかは、変更前のスキーマで束縛して調べる
    fn renameColumnInBodies(self: *Editor, table: *const schema.Table, position: usize, from: []const u8, to: []const u8) Error![]const Body {
        var mentions: schema.ColumnMentions = .{ .table = table, .column = position };
        self.ctx.column_mentions = &mentions;
        self.ctx.checks_names_only = true;
        defer {
            self.ctx.column_mentions = null;
            self.ctx.checks_names_only = false;
        }
        var bodies: std.ArrayList(Body) = .empty;
        for (self.db.schema.views.items) |view| {
            mentions.names = .empty;
            mentions.join = null;
            var compiler = self.binder();
            // 名前の位置を view.text の中で得るため、解析し直した SELECT を束縛する
            var located = view.*;
            located.select_text = (try self.reparseBody(view.text)).create_view.select_text;
            _ = compiler.compileView(&located) catch |err| return self.dependentFailure("view", view.name, "", err);
            if (mentions.join) |join| return self.ctx.fail("cannot rename {s} because it {s} VIEW {s}", .{ from, if (join == .natural) "participates in a NATURAL JOIN in" else "appears in a USING clause of", view.name });
            try bodies.append(self.arena, .{ .kind = "view", .name = view.name, .text = try replaceNames(self.arena, view.text, mentions.names.items, to) });
        }
        for (self.db.schema.triggers.items) |trigger| {
            mentions.names = .empty;
            mentions.join = null;
            if (std.ascii.eqlIgnoreCase(trigger.table, table.name)) for ((try self.reparseBody(trigger.text)).create_trigger.update_columns) |name| {
                if (std.ascii.eqlIgnoreCase(name, from)) try mentions.names.append(self.arena, name);
            };
            var compiler = self.binder();
            self.verifyTrigger(&compiler, trigger) catch |err| return self.dependentFailure("trigger", trigger.name, "", err);
            if (mentions.join) |join| return self.ctx.fail("cannot rename {s} because it {s} within TRIGGER {s}", .{ from, if (join == .natural) "participates in a NATURAL JOIN" else "appears in a USING clause", trigger.name });
            try bodies.append(self.arena, .{ .kind = "trigger", .name = trigger.name, .text = try replaceNames(self.arena, trigger.text, mentions.names.items, to) });
        }
        return bodies.items;
    }

    fn reparseBody(self: *Editor, text: []const u8) Error!ast.Statement {
        var parser = parser_module.Parser.init(self.arena, text, &self.parameters);
        return parser.statement() catch |err| self.ctx.parseFailure(&parser, err);
    }

    /// 保存されている定義を解析し直し、列の位置を得る
    fn reparse(self: *Editor, table: *const schema.Table) Error!ast.CreateTable {
        var parser = parser_module.Parser.init(self.arena, table.text, &self.parameters);
        return (parser.statement() catch |err| return self.ctx.parseFailure(&parser, err)).create_table;
    }

    fn replaceTableText(self: *Editor, table: *const schema.Table, text: []const u8) Error!void {
        for (try self.loadEntries()) |entry| {
            if (!entry.has(Entry.kind, "table") or !entry.has(Entry.name, table.name)) continue;
            entry.values[Entry.sql] = .{ .text = text };
            try self.storeEntry(entry);
        }
        try self.reload();
    }

    fn addColumn(self: *Editor, table: *const schema.Table, column: ast.ColumnDef, text: []const u8, has_key: bool) Error!void {
        if (table.columnPosition(column.name) != null) return self.ctx.fail("duplicate column name: {s}", .{column.name});
        if (has_key) return self.ctx.fail("Cannot add a PRIMARY KEY or UNIQUE column", .{});
        const name = table.name;
        if (table.is_strict) self.checkStrictColumn(name, column) catch |err| {
            if (err != error.Sql) return err;
            return self.ctx.fail("error in table {s} after add column: {s}", .{ name, try self.arena.dupe(u8, self.db.message.items) });
        };
        const has_rows = try self.hasRows(table);
        if (column.generated) |generated| if (generated.is_stored and has_rows) return self.ctx.fail("cannot add a STORED column", .{});
        const default = if (column.default_text) |default_text| try schema.constantValue(self.arena, default_text, .blob) else Value.null;
        if (has_rows and default == null) return self.ctx.fail("Cannot add a column with non-constant default", .{});
        if (has_rows and column.is_not_null and column.generated == null and default.? == .null) return self.ctx.fail("Cannot add a NOT NULL column with default value NULL", .{});
        const key_count = table.foreign_keys.len;
        const check_count = table.checks.len;
        const end = (try self.reparse(table)).columns_end;
        try self.replaceTableText(table, try std.mem.concat(self.arena, u8, &.{ table.text[0..end], ", ", text, table.text[end..] }));
        const changed = self.db.schema.findTable(name) orelse return error.Corrupt;
        if (self.db.enforces_foreign_keys and has_rows and changed.foreign_keys.len > key_count and default.? != .null)
            return self.ctx.fail("Cannot add a REFERENCES column with non-NULL default value", .{});
        const is_checked = changed.checks.len > check_count or changed.is_strict or (column.generated != null and column.is_not_null);
        if (!is_checked) return;
        const writer = try self.openWriter(changed);
        defer writer.reset();
        writer.checkAddedColumn() catch |err| {
            if (err != error.Constraint) return err;
            // SQLite と同じく、列や制約の名前を付けない
            const message = self.db.message.items;
            const short = if (std.mem.startsWith(u8, message, "CHECK"))
                "CHECK constraint failed"
            else if (std.mem.startsWith(u8, message, "NOT NULL"))
                "NOT NULL constraint failed"
            else if (column.generated != null)
                "constraint failed"
            else
                "type mismatch on DEFAULT";
            return self.ctx.constraint("{s}", .{short});
        };
    }

    fn hasRows(self: *Editor, table: *const schema.Table) Error!bool {
        var cursor = table.openCursor(&self.db.pager);
        defer cursor.reset();
        return cursor.first();
    }

    fn dropColumn(self: *Editor, table: *const schema.Table, name: []const u8) Error!void {
        const position = table.columnPosition(name) orelse return self.ctx.fail("no such column: \"{s}\"", .{name});
        if (table.columns.len == 1) return self.ctx.fail("cannot drop column \"{s}\": no other columns exist", .{name});
        const definition = try self.reparse(table);
        for (definition.uniques) |unique| {
            for (unique.columns) |key| {
                if (!std.ascii.eqlIgnoreCase(key.name, name)) continue;
                if (unique.is_primary or unique.is_column_constraint)
                    return self.ctx.fail("cannot drop {s} column: \"{s}\"", .{ if (unique.is_primary) "PRIMARY KEY" else "UNIQUE", name });
                return self.ctx.fail("error in table {s} after drop column: no such column: {s}", .{ table.name, name });
            }
        }
        // 列の名前だけのインデックスと外部キーは、列が消えてもスキーマの読み込みが通ってしまうので、ここで調べる
        for (table.indexes) |index| {
            if (index.is_implicit) continue;
            var uses_column = if (index.where_text) |where| mentionsName(where, name) else false;
            for (index.columns) |column| {
                if (if (column.column) |used| used == position else mentionsName(column.text, name)) uses_column = true;
            }
            if (uses_column) return self.ctx.fail("error in index {s} after drop column: no such column: {s}", .{ index.name, name });
        }
        const columns = definition.columns;
        // 前後どちらかのカンマも一緒に消す
        const start = if (position + 1 < columns.len) columns[position].start else columns[position - 1].end;
        const end = if (position + 1 < columns.len) columns[position + 1].start else columns[position].end;
        const name_of_table = table.name;
        const storage = table.columns[position].storage;
        const text = try std.mem.concat(self.arena, u8, &.{ table.text[0..start], table.text[end..] });
        // 列に付いた REFERENCES は列と一緒に消える。残るのは表の制約として書いた外部キー
        var parser = parser_module.Parser.init(self.arena, text, &self.parameters);
        const remaining = (parser.statement() catch |err| return self.ctx.parseFailure(&parser, err)).create_table;
        if (unknownForeignKeyColumn(&remaining)) |column|
            return self.ctx.fail("error in table {s} after drop column: unknown column \"{s}\" in foreign key definition", .{ table.name, column });
        // 残った CHECK や生成列が消した列を使っていれば、定義の読み込みか束縛が失敗する
        const changed = self.replaceAndOpen(table, name_of_table, text) catch |err| {
            if (err != error.Sql) return err;
            return self.ctx.fail("error in table {s} after drop column: {s}", .{ name_of_table, try self.arena.dupe(u8, self.db.message.items) });
        };
        if (storage) |stored_position| try self.removeStoredColumn(changed, stored_position);
    }

    fn replaceAndOpen(self: *Editor, table: *const schema.Table, name: []const u8, text: []const u8) Error!*const schema.Table {
        try self.replaceTableText(table, text);
        const changed = self.db.schema.findTable(name) orelse return error.Corrupt;
        _ = try self.openWriter(changed);
        return changed;
    }

    fn removeStoredColumn(self: *Editor, table: *const schema.Table, position: usize) Error!void {
        const pager = &self.db.pager;
        var cursor = table.openCursor(pager);
        defer cursor.reset();
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.ctx.gpa);
        const mark = self.ctx.temp.mark();
        var is_present = try cursor.first();
        while (is_present) {
            defer self.ctx.temp.release(mark);
            const arena = self.ctx.arena();
            const rowid = if (table.clustered == null) try cursor.rowidOfCurrent() else 0;
            const payload = try cursor.payload();
            const stored = try arena.alloc(u8, payload.total);
            try btree.readPayload(pager, payload, stored);
            var values: std.ArrayList(Value) = .empty;
            try record.decodeAll(arena, stored, &values);
            const is_stored = position < values.items.len;
            if (is_stored) {
                _ = values.orderedRemove(position);
                try record.encode(self.ctx.gpa, &bytes, values.items);
            }
            if (table.clustered != null) {
                // 主キーの列は削除できないので、位置は変わらない
                const key = values.items[0..table.identity.len];
                if (is_stored) {
                    try cursor.deleteCurrent();
                    try cursor.insertKey(key, bytes.items);
                }
                is_present = try cursor.seekKeyForward(key, .after_equal);
                continue;
            }
            if (is_stored) try cursor.replaceRow(rowid, bytes.items);
            is_present = rowid < std.math.maxInt(i64) and try cursor.seekRowidForward(rowid + 1);
        }
    }

    // ---- REINDEX / VACUUM ----

    /// target は、あるかどうかだけを確かめる。作り直すのは常に全てのインデックス
    fn reindex(self: *Editor, target: ?[]const u8) Error!void {
        if (target) |name| {
            const is_collation = self.ctx.schemaOf(name) == null and value_module.Collation.parse(name) != null;
            if (!is_collation and !isTableOrIndex(self.ctx, name)) return self.ctx.fail("unable to identify the object to be reindexed", .{});
        }
        for (self.db.schema.tables.items) |table| {
            if (table.indexes.len == 0) continue;
            const writer = try self.openWriter(table);
            defer writer.reset();
            for (table.indexes) |index| {
                if (index.isClustered()) continue;
                try btree.clearTree(&self.db.pager, index.root);
                try writer.fillIndex(index);
            }
        }
    }

    /// 全ての木をメモリ上の新しい DB へ詰めて書き、元のページを置き換える
    fn vacuum(self: *Editor) Error!void {
        if (self.db.in_transaction) return self.ctx.fail("cannot VACUUM from within a transaction", .{});
        const pager = &self.db.pager;
        var packed_pager = try Pager.open(self.ctx.gpa, ":memory:", true);
        defer packed_pager.close();
        packed_pager.page_size = pager.page_size;
        packed_pager.requested_auto_vacuum = pager.requested_auto_vacuum orelse try pager.autoVacuum();
        try packed_pager.beginWrite();
        try packed_pager.reserveBytes(pager.page_size - pager.usable_size);
        try btree.initSchemaTree(&packed_pager);
        for ([_]@import("pager.zig").HeaderField{ .user_version, .application_id }) |field| {
            try packed_pager.setHeaderField(field, try pager.headerField(field));
        }
        try packed_pager.setHeaderField(.schema_cookie, try pager.headerField(.schema_cookie) +% 1);

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.ctx.gpa);
        var target = btree.Cursor.init(&packed_pager, schema.schema_root, .table, &.{});
        defer target.reset();
        for (try self.loadEntries(), 1..) |entry, rowid| {
            const root: u32 = std.math.cast(u32, value_module.toInt(entry.values[Entry.root])) orelse return error.Corrupt;
            if (root > 0) {
                const is_index = entry.has(Entry.kind, "index");
                const name = entry.values[Entry.name].text;
                // 並び順がわからない木は、正しい順序で詰め直せない
                const index: ?*const schema.Index = if (is_index)
                    self.db.schema.findIndex(name) orelse return self.ctx.fail("cannot VACUUM: unsupported index {s}", .{name})
                else
                    (self.db.schema.findTable(name) orelse return self.ctx.fail("cannot VACUUM: unsupported table {s}", .{name})).clustered;
                entry.values[Entry.root] = .{ .int = try self.copyTree(&packed_pager, root, index) };
            }
            try record.encode(self.ctx.gpa, &bytes, entry.values);
            if (try target.seekRowid(@intCast(rowid))) return error.Corrupt;
            try target.insertRow(@intCast(rowid), bytes.items);
        }
        target.reset();
        try pager.replaceContent(&packed_pager);
        try self.db.reloadSchema();
    }

    fn copyTree(self: *Editor, target_pager: *Pager, root: u32, index: ?*const schema.Index) Error!u32 {
        const kind: btree.TreeKind = if (index != null) .index else .table;
        const parts: []const record.KeyPart = if (index) |known| known.key_parts else &.{};
        const new_root = try btree.createTree(target_pager, kind);
        var source = btree.Cursor.init(&self.db.pager, root, kind, parts);
        defer source.reset();
        var target = btree.Cursor.init(target_pager, new_root, kind, parts);
        defer target.reset();
        const mark = self.ctx.temp.mark();
        var is_present = try source.first();
        while (is_present) : (is_present = try source.next()) {
            defer self.ctx.temp.release(mark);
            const arena = self.ctx.arena();
            const payload = try source.payload();
            const bytes = try arena.alloc(u8, payload.total);
            try btree.readPayload(&self.db.pager, payload, bytes);
            if (kind == .table) {
                const rowid = try source.rowidOfCurrent();
                if (try target.seekRowid(rowid)) return error.Corrupt;
                try target.insertRow(rowid, bytes);
            } else {
                var key: std.ArrayList(Value) = .empty;
                try record.decodeAll(arena, bytes, &key);
                try target.insertKey(key.items, bytes);
            }
        }
        return new_root;
    }
};

// ---- SQL の書き換え ----

/// 識別子としてそのまま書けない名前は引用符で囲む
pub fn quoteName(arena: Allocator, name: []const u8) Error![]const u8 {
    const token = tokenizer.nextToken(name, 0);
    if (token.tag == .identifier and token.start == 0 and token.end == name.len) return name;
    return inQuotes(arena, name);
}

fn inQuotes(arena: Allocator, name: []const u8) Error![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, arena, name, "\"", "\"\"");
    return std.fmt.allocPrint(arena, "\"{s}\"", .{escaped});
}

/// 式の中に、名前 name のトークンがあるか
fn mentionsName(text: []const u8, name: []const u8) bool {
    var token = tokenizer.nextToken(text, 0);
    while (token.tag != .end) : (token = tokenizer.nextToken(text, token.end)) {
        if (isNamed(text[token.start..token.end], name)) return true;
    }
    return false;
}

/// CREATE TABLE の定義の中の制約を、SQLite と同じ規則でたどる。
/// 書き換えた定義が SQLite と同じ文字列になるよう、構文解析はせずにトークンの並びだけを見る
const ConstraintScanner = struct {
    sql: []const u8,
    offset: usize,

    const Piece = struct { tag: tokenizer.Tag, start: usize, end: usize };

    /// 列定義の始まりの括弧の直後から始める
    fn init(sql: []const u8) Error!ConstraintScanner {
        var token = tokenizer.nextToken(sql, 0);
        while (token.tag != .left_paren) : (token = tokenizer.nextToken(sql, token.end)) {
            if (token.tag == .end or token.tag == .invalid) return error.Corrupt;
        }
        return .{ .sql = sql, .offset = token.end };
    }

    /// 次のトークン。括弧は、対応する閉じ括弧までを 1 つの left_paren として返す
    fn peek(self: *const ConstraintScanner) Piece {
        const first = tokenizer.nextToken(self.sql, self.offset);
        if (first.tag != .left_paren) return .{ .tag = first.tag, .start = first.start, .end = first.end };
        var depth: usize = 1;
        var end: usize = first.end;
        while (depth > 0) {
            const token = tokenizer.nextToken(self.sql, end);
            if (token.tag == .end or token.tag == .invalid) return .{ .tag = .invalid, .start = first.start, .end = end };
            end = token.end;
            if (token.tag == .left_paren) depth += 1;
            if (token.tag == .right_paren) depth -= 1;
        }
        return .{ .tag = .left_paren, .start = first.start, .end = end };
    }

    fn next(self: *ConstraintScanner) Piece {
        const piece = self.peek();
        self.offset = piece.end;
        return piece;
    }

    fn afterBlank(self: *const ConstraintScanner) usize {
        return tokenizer.nextToken(self.sql, self.offset).start;
    }

    /// 制約の 2 つ目のトークンから、その制約の終わりまで進む。first は制約の最初のトークン
    fn skipConstraint(self: *ConstraintScanner, first_tag: tokenizer.Tag) void {
        var first = first_tag;
        if (first == .FOREIGN) {
            self.skipConstraint(.end);
            first = self.next().tag;
        }
        if (first == .REFERENCES) {
            // 親の表の名前と、続く列の並び
            _ = self.next();
            if (self.peek().tag == .left_paren) _ = self.next();
        }
        var previous: tokenizer.Tag = .end;
        while (true) {
            const piece = self.peek();
            const ends = switch (piece.tag) {
                .CONSTRAINT, .PRIMARY, .UNIQUE, .CHECK, .COLLATE, .REFERENCES, .FOREIGN, .right_paren, .comma, .invalid, .end, .AS, .GENERATED => true,
                .DEFAULT => previous != .SET,
                .DEFERRABLE => first == .NOT,
                .NOT => first != .REFERENCES or tokenizer.nextToken(self.sql, piece.end).tag != .DEFERRABLE,
                else => false,
            };
            if (ends) return;
            self.offset = piece.end;
            previous = piece.tag;
        }
    }
};

fn isSameName(arena: Allocator, written: []const u8, name: []const u8) Error!bool {
    const is_quoted = written.len >= 2 and (written[0] == '"' or written[0] == '\'' or written[0] == '`' or written[0] == '[');
    if (!is_quoted) return std.ascii.eqlIgnoreCase(written, name);
    const inner = written[1 .. written.len - 1];
    if (written[0] == '[') return std.ascii.eqlIgnoreCase(inner, name);
    const quote = written[0..1];
    return std.ascii.eqlIgnoreCase(try std.mem.replaceOwned(u8, arena, inner, &.{ quote[0], quote[0] }, quote), name);
}

const DroppedConstraint = union(enum) { name: []const u8, not_null_of: usize };

/// 名前の付いた制約か、列の NOT NULL を定義から消す。NOT NULL がなければ、定義をそのまま返す
fn dropConstraint(ctx: *Context, arena: Allocator, sql: []const u8, target: DroppedConstraint) Error![]const u8 {
    var scanner: ConstraintScanner = try .init(sql);
    var start: usize = 0;
    var end: ?usize = null;
    var column: usize = 0;
    search: while (true) : (column += 1) {
        const is_wanted_column = target == .not_null_of and target.not_null_of == column;
        while (true) {
            start = scanner.offset;
            const piece = scanner.next();
            if (piece.tag == .CONSTRAINT and (target == .name or is_wanted_column)) {
                scanner.offset = scanner.afterBlank();
                const written = scanner.next();
                const is_named = target == .name and written.tag != .invalid and try isSameName(arena, sql[written.start..written.end], target.name);
                const first = scanner.peek();
                const kind: tokenizer.Tag = switch (first.tag) {
                    // 名前だけで本体のない制約
                    .CONSTRAINT, .DEFAULT, .COLLATE, .comma, .right_paren, .GENERATED, .AS => .CHECK,
                    else => kind: {
                        scanner.offset = first.end;
                        scanner.skipConstraint(first.tag);
                        break :kind first.tag;
                    },
                };
                if (!is_named and !(target == .not_null_of and kind == .NOT)) continue;
                switch (kind) {
                    .NOT, .CHECK, .REFERENCES, .FOREIGN => {},
                    else => return ctx.fail("constraint may not be dropped: {s}", .{target.name}),
                }
                end = scanner.offset;
                break :search;
            }
            if (piece.tag == .NOT and is_wanted_column and scanner.peek().tag == .NULL) {
                scanner.skipConstraint(.NOT);
                end = scanner.offset;
                break :search;
            }
            if (piece.tag == .right_paren or piece.tag == .invalid or piece.tag == .end) break :search;
            if (piece.tag == .comma) break;
        }
    }
    const found = end orelse return switch (target) {
        .name => |name| ctx.fail("no such constraint: {s}", .{name}),
        .not_null_of => sql,
    };
    const rest = tokenizer.nextToken(sql, found);
    const is_last = rest.tag == .right_paren or rest.tag == .comma;
    if (is_last and sql[start - 1] == ',') start -= 1;
    return std.mem.concat(arena, u8, &.{ sql[0..start], if (is_last) "" else " ", sql[rest.start..] });
}

/// 制約 text を、column 番目の列定義の最後に足す。column が null なら、表の定義の最後に表制約として足す
fn addConstraint(arena: Allocator, sql: []const u8, text: []const u8, column: ?usize) Error![]const u8 {
    var scanner: ConstraintScanner = try .init(sql);
    var index: usize = 0;
    while (true) : (index += 1) {
        _ = scanner.next();
        var piece = scanner.peek();
        while (piece.tag != .comma and piece.tag != .right_paren) : (piece = scanner.peek()) {
            if (piece.tag == .invalid or piece.tag == .end) return error.Corrupt;
            scanner.offset = piece.end;
        }
        if (if (column) |wanted| index == wanted else piece.tag == .right_paren) break;
    }
    const at = scanner.afterBlank();
    return std.mem.concat(arena, u8, &.{ sql[0..at], if (column == null) "," else "", " ", text, sql[at..] });
}

fn hasConstraint(arena: Allocator, sql: []const u8, name: []const u8) Error!bool {
    var scanner: ConstraintScanner = try .init(sql);
    while (true) {
        const piece = scanner.next();
        if (piece.tag == .invalid or piece.tag == .end) return false;
        if (piece.tag != .CONSTRAINT) continue;
        const written = scanner.peek();
        if (written.tag != .invalid and try isSameName(arena, sql[written.start..written.end], name)) return true;
    }
}

/// names のうち sql の中を指しているものを、to に置き換える。引用符で囲んであった名前は、囲んだまま置き換える
fn replaceNames(arena: Allocator, sql: []const u8, names: []const []const u8, to: []const u8) Error![]const u8 {
    const Span = struct { start: usize, end: usize, is_quoted: bool = false };
    var spans: std.ArrayList(Span) = .empty;
    const base = @intFromPtr(sql.ptr);
    for (names) |name| {
        const address = @intFromPtr(name.ptr);
        if (address < base or address + name.len > base + sql.len) continue;
        const start = address - base;
        const end = start + name.len;
        const is_quoted = start > 0 and end < sql.len and switch (sql[start - 1]) {
            '"', '`', '\'' => sql[end] == sql[start - 1],
            '[' => sql[end] == ']',
            else => false,
        };
        try spans.append(arena, if (is_quoted) .{ .start = start - 1, .end = end + 1, .is_quoted = true } else .{ .start = start, .end = end });
    }
    std.mem.sortUnstable(Span, spans.items, {}, struct {
        fn lessThan(_: void, a: Span, b: Span) bool {
            return a.start < b.start;
        }
    }.lessThan);
    const in_quotes = try inQuotes(arena, to);
    const plain = try quoteName(arena, to);
    var output: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    for (spans.items) |span| {
        // 同じ名前を 2 回束縛することがある
        if (span.start < copied) continue;
        try output.appendSlice(arena, sql[copied..span.start]);
        try output.appendSlice(arena, if (span.is_quoted) in_quotes else plain);
        copied = span.end;
    }
    try output.appendSlice(arena, sql[copied..]);
    return output.items;
}

const Rewriter = struct {
    sql: []const u8,
    token: tokenizer.Token,
    previous: tokenizer.Tag = .end,
    copied: usize = 0,
    output: std.ArrayList(u8) = .empty,

    fn init(sql: []const u8) Rewriter {
        return .{ .sql = sql, .token = tokenizer.nextToken(sql, 0) };
    }

    fn advance(self: *Rewriter) void {
        self.previous = self.token.tag;
        self.token = tokenizer.nextToken(self.sql, self.token.end);
    }

    fn following(self: *const Rewriter) tokenizer.Tag {
        return tokenizer.nextToken(self.sql, self.token.end).tag;
    }

    fn isNamed(self: *const Rewriter, name: []const u8) bool {
        const text = self.sql[self.token.start..self.token.end];
        const is_quoted = self.token.tag == .quoted_identifier or self.token.tag == .string;
        return std.ascii.eqlIgnoreCase(if (is_quoted) text[1 .. text.len - 1] else text, name);
    }

    fn replace(self: *Rewriter, arena: Allocator, name: []const u8) Error!void {
        try self.output.appendSlice(arena, self.sql[self.copied..self.token.start]);
        const is_quoted = self.token.tag == .quoted_identifier or self.token.tag == .string;
        try self.output.appendSlice(arena, if (is_quoted) try inQuotes(arena, name) else try quoteName(arena, name));
        self.copied = self.token.end;
    }

    fn finish(self: *Rewriter, arena: Allocator) Error![]const u8 {
        try self.output.appendSlice(arena, self.sql[self.copied..]);
        return self.output.items;
    }
};

/// 引用符で囲んであってもなくても、書かれた名前 written が name を指すか
fn isNamed(written: []const u8, name: []const u8) bool {
    const is_quoted = written.len >= 2 and (written[0] == '"' or written[0] == '\'' or written[0] == '`' or written[0] == '[');
    return std.ascii.eqlIgnoreCase(if (is_quoted) written[1 .. written.len - 1] else written, name);
}

/// is_own でなければ、この表を指す REFERENCES の列だけを書き換える
fn renameColumnIn(arena: Allocator, sql: []const u8, is_own: bool, table: []const u8, from: []const u8, to: []const u8) Error![]const u8 {
    var rewriter: Rewriter = .init(sql);
    while (rewriter.token.tag != .end and rewriter.token.tag != .left_paren) rewriter.advance();
    var reference: enum { none, same, other } = .none;
    while (rewriter.token.tag != .end) : (rewriter.advance()) {
        if (rewriter.previous == .REFERENCES) {
            if (rewriter.following() == .left_paren) reference = if (rewriter.isNamed(table)) .same else .other;
            continue;
        }
        if (rewriter.token.tag == .right_paren) reference = .none;
        const is_in_scope = if (is_own) reference != .other else reference == .same;
        // 名前が 2 つ続けば 2 つ目は型名、直後が括弧なら関数名
        const is_type = rewriter.previous == .identifier or rewriter.previous == .quoted_identifier;
        if (is_in_scope and !is_type and rewriter.following() != .left_paren and rewriter.isNamed(from)) try rewriter.replace(arena, to);
    }
    return rewriter.finish(arena);
}
