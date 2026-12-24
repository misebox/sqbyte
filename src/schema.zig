const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const os = @import("os.zig");
const parser_module = @import("parser.zig");
const record = @import("record.zig");
const value_module = @import("value.zig");
const Pager = @import("pager.zig").Pager;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Parser = parser_module.Parser;
const Value = value_module.Value;

pub const rowid_column = 0xffff;
pub const schema_root = 1;

pub const Column = struct {
    name: []const u8,
    type_name: []const u8,
    affinity: value_module.Affinity,
    collation: value_module.Collation = .binary,
    is_not_null: bool = false,
    not_null_conflict: ?ast.ConflictAction = null,
    default_text: ?[]const u8 = null,
    /// 列の追加より前に書かれた行が返す値
    missing_value: Value = .null,
    generated: ?ast.Generated = null,
    /// レコードの中での位置。保存しない列は null
    storage: ?u16 = null,

    pub fn isVirtual(self: *const Column) bool {
        return if (self.generated) |generated| !generated.is_stored else false;
    }
};

pub const IndexColumn = struct {
    /// 式インデックスなら null。rowid の別名なら rowid_column
    column: ?u16,
    text: []const u8,
    collation: value_module.Collation,
    is_descending: bool,
};

pub const Index = struct {
    name: []const u8,
    table: *Table,
    root: u32,
    columns: []IndexColumn,
    /// レコードの各要素に入っている列。columns の後ろに、行を特定する列が続く。式なら null
    fields: []const ?u16 = &.{},
    /// fields の並び順
    key_parts: []record.KeyPart = &.{},
    /// 行を特定する列が、fields の何番目にあるか
    identity: []const u16 = &.{},
    is_unique: bool,
    conflict: ?ast.ConflictAction = null,
    where_text: ?[]const u8 = null,
    /// CREATE INDEX ではなく UNIQUE / PRIMARY KEY 制約で作られたか
    is_implicit: bool,

    /// WITHOUT ROWID の表の本体か
    pub fn isClustered(self: *const Index) bool {
        return self.table.clustered == self;
    }
};

pub const Table = struct {
    name: []const u8,
    root: u32,
    columns: []Column,
    /// レコードに保存する列を、保存する順に並べたもの
    stored_columns: []const u16 = &.{},
    /// 行を特定する列。rowid の表では rowid だけ
    identity: []const IndexColumn = &.{.{ .column = rowid_column, .text = "", .collation = .binary, .is_descending = false }},
    /// WITHOUT ROWID の表の本体。主キーの順に並び、全ての保存する列を含む
    clustered: ?*Index = null,
    rowid_alias: ?usize = null,
    rowid_conflict: ?ast.ConflictAction = null,
    is_autoincrement: bool = false,
    is_strict: bool = false,
    is_read_only: bool = false,
    indexes: []*Index = &.{},
    checks: []ast.CheckConstraint = &.{},
    foreign_keys: []ast.ForeignKey = &.{},
    triggers: []*Trigger = &.{},
    primary_key: []const ast.KeyColumn = &.{},
    text: []const u8 = "",

    pub fn findColumn(self: *const Table, name: []const u8) ?u16 {
        for (self.columns, 0..) |column, i| {
            if (std.ascii.eqlIgnoreCase(column.name, name)) return if (i == self.rowid_alias) rowid_column else @intCast(i);
        }
        return if (self.hasRowidNamed(name)) rowid_column else null;
    }

    pub fn hasRowidNamed(self: *const Table, name: []const u8) bool {
        return self.clustered == null and isRowidName(name);
    }

    pub fn openCursor(self: *const Table, pager: *Pager) btree.Cursor {
        return if (self.clustered) |index| .init(pager, self.root, .index, index.key_parts) else .init(pager, self.root, .table, &.{});
    }

    /// rowid の別名でも、定義順の位置を返す
    pub fn columnPosition(self: *const Table, name: []const u8) ?usize {
        for (self.columns, 0..) |column, i| if (std.ascii.eqlIgnoreCase(column.name, name)) return i;
        return null;
    }
};

pub fn isRowidName(name: []const u8) bool {
    for ([_][]const u8{ "rowid", "oid", "_rowid_" }) |alias| if (std.ascii.eqlIgnoreCase(name, alias)) return true;
    return false;
}

/// ある表の列を指す名前を、束縛の間に集める。ALTER TABLE ... RENAME COLUMN が使う。
/// 名前の文字列は解析した SQL の中を指しているので、書き換える位置が分かる
pub const ColumnMentions = struct {
    table: *const Table,
    column: usize,
    names: std.ArrayList([]const u8) = .empty,
    /// その列でつなぐ USING か NATURAL JOIN があったか。名前を変えると結合の意味が変わる
    join: ?enum { using, natural } = null,

    pub fn note(self: *ColumnMentions, arena: Allocator, table: ?*const Table, column: ?usize, name: []const u8) Allocator.Error!void {
        if (table == self.table and column == self.column) try self.names.append(arena, name);
    }
};

pub const View = struct {
    name: []const u8,
    columns: []const []const u8,
    select_text: []const u8,
    text: []const u8,
    triggers: []*Trigger = &.{},
    is_expanding: bool = false,
};

pub const Trigger = struct {
    name: []const u8,
    table: []const u8,
    timing: ast.TriggerTiming,
    event: ast.TriggerEvent,
    update_columns: []const []const u8,
    when_text: ?[]const u8,
    body_text: []const u8,
    text: []const u8,
    is_running: bool = false,
    is_compiling: bool = false,
};

pub const Schema = struct {
    arena_state: std.heap.ArenaAllocator,
    cookie: u32 = 0,
    references: u32 = 1,
    /// cookie が同じでも読み込み直すべきか
    is_stale: bool = false,
    tables: std.ArrayList(*Table) = .empty,
    indexes: std.ArrayList(*Index) = .empty,
    views: std.ArrayList(*View) = .empty,
    triggers: std.ArrayList(*Trigger) = .empty,

    pub fn release(self: *Schema) void {
        self.references -= 1;
        if (self.references > 0) return;
        const gpa = self.arena_state.child_allocator;
        self.arena_state.deinit();
        gpa.destroy(self);
    }

    fn find(comptime T: type, items: []const *T, name: []const u8) ?*T {
        for (items) |item| if (std.ascii.eqlIgnoreCase(item.name, name)) return item;
        return null;
    }

    pub fn findTable(self: *const Schema, name: []const u8) ?*Table {
        const actual = if (std.ascii.eqlIgnoreCase(name, "sqlite_schema")) "sqlite_master" else name;
        return find(Table, self.tables.items, actual);
    }

    pub fn findIndex(self: *const Schema, name: []const u8) ?*Index {
        return find(Index, self.indexes.items, name);
    }

    pub fn findView(self: *const Schema, name: []const u8) ?*View {
        return find(View, self.views.items, name);
    }

    pub fn findTrigger(self: *const Schema, name: []const u8) ?*Trigger {
        return find(Trigger, self.triggers.items, name);
    }

    /// 解釈できない定義 (仮想テーブルなど) は無視し、残りを使えるようにする
    pub fn load(gpa: Allocator, pager: *Pager) Error!*Schema {
        const schema = try gpa.create(Schema);
        schema.* = .{ .arena_state = .init(gpa) };
        errdefer schema.release();
        const arena = schema.arena_state.allocator();
        try schema.addSchemaTable(arena);
        if (pager.page_count == 0) return schema;
        schema.cookie = try pager.headerField(.schema_cookie);

        var cursor = btree.Cursor.init(pager, schema_root, .table, &.{});
        defer cursor.reset();
        var entries: std.ArrayList([]const Value) = .empty;
        var is_present = try cursor.first();
        while (is_present) : (is_present = try cursor.next()) {
            const payload = try cursor.payload();
            const bytes = try arena.alloc(u8, payload.total);
            try btree.readPayload(pager, payload, bytes);
            var values: std.ArrayList(Value) = .empty;
            try record.decodeAll(arena, bytes, &values);
            if (values.items.len < 5 or values.items[0] != .text or values.items[1] != .text or values.items[2] != .text) return error.Corrupt;
            try entries.append(arena, values.items);
        }
        // インデックスやトリガーは対象のテーブルより先に現れることがある
        for ([_]bool{ true, false }) |wants_tables| {
            for (entries.items) |entry| {
                if (std.mem.eql(u8, entry[0].text, "table") == wants_tables) try schema.addEntry(arena, entry);
            }
        }
        try schema.attachTriggers(arena);
        return schema;
    }

    fn addSchemaTable(self: *Schema, arena: Allocator) Error!void {
        const text = "CREATE TABLE sqlite_master(type TEXT,name TEXT,tbl_name TEXT,rootpage INT,sql TEXT)";
        var parameters: parser_module.Parameters = .{};
        var parser = Parser.init(arena, text, &parameters);
        try self.addTable(arena, (try parser.statement()).create_table, schema_root);
    }

    fn addEntry(self: *Schema, arena: Allocator, entry: []const Value) Error!void {
        const root: u32 = std.math.cast(u32, value_module.toInt(entry[3])) orelse return error.Corrupt;
        if (entry[4] != .text) return self.setImplicitRoot(entry[1].text, entry[2].text, root);
        var parameters: parser_module.Parameters = .{};
        var parser = Parser.init(arena, entry[4].text, &parameters);
        const statement = parser.statement() catch |err| {
            if (err != error.Sql) return err;
            // 理解できないインデックスやトリガーを無視して書き込むと、DB の整合性が壊れる
            if (self.findTable(entry[2].text)) |table| table.is_read_only = true;
            return;
        };
        switch (statement) {
            .create_table => |definition| try self.addTable(arena, definition, root),
            .create_index => |definition| try self.addIndex(arena, definition, root),
            .create_view => |definition| {
                const view = try arena.create(View);
                view.* = .{ .name = definition.name, .columns = definition.columns, .select_text = definition.select_text, .text = definition.text };
                try self.views.append(arena, view);
            },
            .create_trigger => |definition| {
                const trigger = try arena.create(Trigger);
                trigger.* = .{
                    .name = definition.name,
                    .table = definition.table,
                    .timing = definition.timing,
                    .event = definition.event,
                    .update_columns = definition.update_columns,
                    .when_text = definition.when_text,
                    .body_text = definition.body_text,
                    .text = definition.text,
                };
                try self.triggers.append(arena, trigger);
            },
            else => return error.Corrupt,
        }
    }

    fn attachTriggers(self: *Schema, arena: Allocator) Error!void {
        for (self.triggers.items) |trigger| {
            const target = if (self.findTable(trigger.table)) |table| &table.triggers else if (self.findView(trigger.table)) |view| &view.triggers else continue;
            // SQLite と同じく、後から作ったトリガーを先に実行する
            target.* = try std.mem.concat(arena, *Trigger, &.{ &.{trigger}, target.* });
        }
    }

    fn setImplicitRoot(self: *Schema, name: []const u8, table_name: []const u8, root: u32) Error!void {
        const table = self.findTable(table_name) orelse return;
        for (table.indexes) |index| {
            if (std.ascii.eqlIgnoreCase(index.name, name)) index.root = root;
        }
    }

    pub fn addTable(self: *Schema, arena: Allocator, definition: ast.CreateTable, root: u32) Error!void {
        const table = try arena.create(Table);
        const columns = try arena.alloc(Column, definition.columns.len);
        var stored: std.ArrayList(u16) = .empty;
        for (definition.columns, columns, 0..) |column, *target, i| {
            // STRICT 表の ANY 列は値を変えずに保存する
            const is_strict_any = definition.is_strict and std.ascii.eqlIgnoreCase(column.type_name, "ANY");
            const affinity: value_module.Affinity = if (is_strict_any) .blob else .fromDeclaration(column.type_name);
            target.* = .{
                .name = column.name,
                .type_name = column.type_name,
                .affinity = affinity,
                .collation = column.collation,
                .is_not_null = column.is_not_null,
                .not_null_conflict = column.not_null_conflict,
                .default_text = column.default_text,
                .missing_value = if (column.default_text) |text| try constantValue(arena, text, affinity) orelse .null else .null,
                .generated = column.generated,
            };
            if (target.isVirtual()) continue;
            target.storage = @intCast(stored.items.len);
            try stored.append(arena, @intCast(i));
        }
        table.* = .{
            .name = definition.name,
            .root = root,
            .columns = columns,
            .stored_columns = stored.items,
            .is_autoincrement = definition.is_autoincrement,
            .is_strict = definition.is_strict,
            .checks = definition.checks,
            .foreign_keys = definition.foreign_keys,
            .text = definition.text,
        };
        var integer_key: ?ast.UniqueConstraint = null;
        for (definition.uniques) |unique| {
            if (!unique.is_primary) continue;
            table.primary_key = unique.columns;
            if (definition.is_without_rowid) {
                table.identity = try distinctColumns(arena, try indexColumns(arena, table, unique.columns));
                for (table.identity) |key| columns[key.column.?].is_not_null = true;
            }
            const position = table.columnPosition(unique.columns[0].name) orelse continue;
            const is_rowid = unique.columns.len == 1 and std.ascii.eqlIgnoreCase(columns[position].type_name, "INTEGER");
            // 列定義に書いた INTEGER PRIMARY KEY DESC だけは rowid の別名にならない
            if (!is_rowid or (unique.columns[0].is_descending and unique.is_column_constraint)) continue;
            integer_key = unique;
            if (definition.is_without_rowid) continue;
            table.rowid_alias = position;
            table.rowid_conflict = unique.conflict;
        }
        if (definition.is_without_rowid and table.primary_key.len == 0) return error.Corrupt;
        try self.tables.append(arena, table);
        for (definition.uniques) |unique| {
            if (!unique.is_primary or integer_key == null) try self.addImplicitIndex(arena, table, unique, definition.is_without_rowid);
        }
        // SQLite と同じ番号の名前にするため、INTEGER の主キーは最後に加える
        if (definition.is_without_rowid) if (integer_key) |unique| try self.addImplicitIndex(arena, table, unique, true);
        if (definition.is_without_rowid) try cluster(arena, table);
    }

    fn indexColumns(arena: Allocator, table: *const Table, keys: []const ast.KeyColumn) Error![]IndexColumn {
        const columns = try arena.alloc(IndexColumn, keys.len);
        for (keys, columns) |key, *target| {
            const column = table.findColumn(key.name) orelse return error.Corrupt;
            target.* = .{
                .column = column,
                .text = key.name,
                .collation = key.collation orelse if (column == rowid_column) .binary else table.columns[column].collation,
                .is_descending = key.is_descending,
            };
        }
        return columns;
    }

    fn positionOf(columns: []const IndexColumn, wanted: IndexColumn) ?u16 {
        for (columns, 0..) |column, i| if (column.column == wanted.column and column.collation == wanted.collation) return @intCast(i);
        return null;
    }

    fn distinctColumns(arena: Allocator, columns: []const IndexColumn) Error![]IndexColumn {
        var distinct: std.ArrayList(IndexColumn) = .empty;
        for (columns) |column| if (positionOf(distinct.items, column) == null) try distinct.append(arena, column);
        return distinct.items;
    }

    /// 主キーのインデックスに残りの列を加え、表の本体にする
    fn cluster(arena: Allocator, table: *Table) Error!void {
        const index = table.clustered orelse return error.Corrupt;
        var stored: std.ArrayList(u16) = .empty;
        for (table.identity) |key| try stored.append(arena, key.column.?);
        for (table.stored_columns) |column| {
            if (std.mem.findScalar(u16, stored.items[0..table.identity.len], column) == null) try stored.append(arena, column);
        }
        const fields = try arena.alloc(?u16, stored.items.len);
        index.key_parts = try arena.alloc(record.KeyPart, stored.items.len);
        @memset(index.key_parts, .{});
        for (table.identity, index.key_parts[0..table.identity.len]) |key, *part| part.* = .{ .collation = key.collation, .descending = key.is_descending };
        for (stored.items, fields, 0..) |column, *field, i| {
            field.* = column;
            if (std.mem.findScalar(u16, stored.items[0..i], column) == null) table.columns[column].storage = @intCast(i);
        }
        index.fields = fields;
        index.root = table.root;
        table.stored_columns = stored.items;
    }

    /// 既存のインデックスと同じ列の制約には、新しいインデックスを作らない
    fn addImplicitIndex(self: *Schema, arena: Allocator, table: *Table, unique: ast.UniqueConstraint, is_without_rowid: bool) Error!void {
        const is_clustered = unique.is_primary and is_without_rowid;
        const columns = if (is_clustered) try arena.dupe(IndexColumn, table.identity) else try indexColumns(arena, table, unique.columns);
        for (table.indexes) |existing| {
            if (existing.columns.len != columns.len) continue;
            const is_same = for (existing.columns, columns) |a, b| {
                if (a.column != b.column or a.collation != b.collation) break false;
            } else true;
            if (!is_same) continue;
            if (is_clustered) {
                existing.columns = columns;
                existing.conflict = existing.conflict orelse unique.conflict;
                table.clustered = existing;
            }
            return;
        }
        const name = try std.fmt.allocPrint(arena, "sqlite_autoindex_{s}_{d}", .{ table.name, table.indexes.len + 1 });
        try self.appendIndex(arena, .{
            .name = name,
            .table = table,
            .root = 0,
            .columns = columns,
            .is_unique = true,
            .conflict = unique.conflict,
            .is_implicit = true,
        });
        if (is_clustered) table.clustered = table.indexes[table.indexes.len - 1];
    }

    pub fn addIndex(self: *Schema, arena: Allocator, definition: ast.CreateIndex, root: u32) Error!void {
        const table = self.findTable(definition.table) orelse return;
        const columns = try arena.alloc(IndexColumn, definition.columns.len);
        for (definition.columns, columns) |item, *target| {
            const column = if (item.name) |name| table.findColumn(name) else null;
            const table_collation: value_module.Collation = if (column != null and column.? != rowid_column) table.columns[column.?].collation else .binary;
            target.* = .{
                .column = column,
                .text = item.text,
                .collation = item.collation orelse table_collation,
                .is_descending = item.is_descending,
            };
        }
        try self.appendIndex(arena, .{
            .name = definition.name,
            .table = table,
            .root = root,
            .columns = columns,
            .is_unique = definition.is_unique,
            .where_text = definition.where_text,
            .is_implicit = false,
        });
    }

    fn appendIndex(self: *Schema, arena: Allocator, definition: Index) Error!void {
        const index = try arena.create(Index);
        index.* = definition;
        var fields: std.ArrayList(?u16) = .empty;
        var parts: std.ArrayList(record.KeyPart) = .empty;
        for (definition.columns) |column| {
            try fields.append(arena, column.column);
            try parts.append(arena, .{ .collation = column.collation, .descending = column.is_descending });
        }
        const identity = try arena.alloc(u16, index.table.identity.len);
        for (index.table.identity, identity) |key, *position| {
            const existing = if (key.column == rowid_column) null else positionOf(definition.columns, key);
            position.* = existing orelse added: {
                try fields.append(arena, key.column);
                // 制約から作ったインデックスでは、主キーの DESC を無視するのが SQLite の形式
                try parts.append(arena, .{ .collation = key.collation, .descending = key.is_descending and !definition.is_implicit });
                break :added @intCast(fields.items.len - 1);
            };
        }
        index.fields = fields.items;
        index.key_parts = parts.items;
        index.identity = identity;
        index.table.indexes = try std.mem.concat(arena, *Index, &.{ index.table.indexes, &.{index} });
        try self.indexes.append(arena, index);
    }
};

/// DEFAULT の値。定数でなければ null
pub fn constantValue(arena: Allocator, text: []const u8, affinity: value_module.Affinity) Error!?Value {
    var parameters: parser_module.Parameters = .{};
    var parser = Parser.init(arena, text, &parameters);
    const expr = parser.expression() catch return null;
    const value = switch (expr.*) {
        .literal => |literal| literal,
        .unary => |unary| if (unary.op == .plus and unary.operand.* == .literal) unary.operand.literal else return null,
        .name => |name| if (std.ascii.eqlIgnoreCase(name.column, "true")) Value{ .int = 1 } else if (std.ascii.eqlIgnoreCase(name.column, "false")) Value{ .int = 0 } else return null,
        else => return null,
    };
    return try value_module.applyAffinity(value, affinity, arena);
}
