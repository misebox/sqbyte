//! ER 図の DSL（rusterd）を、sqlite_schema と PRAGMA の結果から作る
//!
//! rusterd の名前は文字、数字、_ だけなので、表と列の名前はその形に直し、重なれば _2、_3 を付ける。
//! 外部キーは、列に `fk ->` を付け、制約ごとに rel の線を引く。
//! 表ごとに、その表と、参照する表、参照される表を描く focus を作る。名前は表の名前と同じ
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;

/// rusterd が列の名前として読まない語。表の中の制約として読む
const reserved_column_names = [_][]const u8{ "primary_key", "foreign_key", "index" };

const Column = struct {
    name: []const u8,
    id: []const u8,
    type: []const u8,
    is_not_null: bool,
    /// 主キーの中の位置。主キーでなければ 0
    primary_key: i64,
};

const ForeignKey = struct {
    parent: []const u8,
    from: []const []const u8,
    /// 省略されたとき（親の主キーを指す）は null
    to: []const ?[]const u8,
};

const Table = struct {
    name: []const u8,
    id: []const u8,
    columns: []const Column,
    foreign_keys: []const ForeignKey,

    fn column(self: Table, name: []const u8) ?Column {
        for (self.columns) |known| {
            if (std.ascii.eqlIgnoreCase(known.name, name)) return known;
        }
        return null;
    }

    /// 主キーの列を主キーの順に返す
    fn primaryKey(self: Table, arena: Allocator) ![]const Column {
        var columns: std.ArrayList(Column) = .empty;
        for (self.columns) |known| {
            if (known.primary_key > 0) try columns.append(arena, known);
        }
        std.mem.sort(Column, columns.items, {}, struct {
            fn lessThan(_: void, a: Column, b: Column) bool {
                return a.primary_key < b.primary_key;
            }
        }.lessThan);
        return columns.items;
    }
};

/// {"erd": DSL, "entities": [{"name": DSL の名前, "table": 表の名前}]} を書く
pub fn writeErd(arena: Allocator, w: *Writer, db: *Database) !void {
    const tables = try readTables(arena, db);
    var dsl: Writer.Allocating = .init(arena);
    try writeDsl(arena, &dsl.writer, tables);
    try w.writeAll("{\"erd\":");
    try json.writeString(w, dsl.written());
    try w.writeAll(",\"entities\":[");
    for (tables, 0..) |table, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, table.id);
        try w.writeAll(",\"table\":");
        try json.writeString(w, table.name);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

/// main スキーマの表。ビューと、sqlite_ で始まる内部の表は除く
fn readTables(arena: Allocator, db: *Database) ![]const Table {
    var names: std.ArrayList([]const u8) = .empty;
    {
        const statement = try db.prepare("SELECT name FROM sqlite_schema WHERE type = 'table'");
        defer statement.deinit();
        while (try statement.step()) {
            const name = api.textOf(statement.column(0));
            if (std.ascii.startsWithIgnoreCase(name, "sqlite_")) continue;
            try names.append(arena, try arena.dupe(u8, name));
        }
    }
    var table_ids: std.StringHashMapUnmanaged(void) = .empty;
    const tables = try arena.alloc(Table, names.items.len);
    for (names.items, tables) |name, *table| {
        const quoted = try api.quoteIdentifier(arena, name);
        table.* = .{
            .name = name,
            .id = try uniqueIdentifier(arena, &table_ids, name),
            .columns = try readColumns(arena, db, quoted),
            .foreign_keys = try readForeignKeys(arena, db, quoted),
        };
    }
    return tables;
}

fn readColumns(arena: Allocator, db: *Database, quoted_table: []const u8) ![]const Column {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA table_xinfo(", quoted_table, ")" }));
    defer statement.deinit();
    var ids: std.StringHashMapUnmanaged(void) = .empty;
    for (reserved_column_names) |name| try ids.put(arena, name, {});
    var columns: std.ArrayList(Column) = .empty;
    while (try statement.step()) {
        // 1 は仮想表の隠れた列。2 と 3 は生成列なので描く
        if (sqbyte.toInt(statement.column(6)) == 1) continue;
        const name = try arena.dupe(u8, api.textOf(statement.column(1)));
        try columns.append(arena, .{
            .name = name,
            .id = try uniqueIdentifier(arena, &ids, name),
            .type = try typeIdentifier(arena, api.textOf(statement.column(2))),
            .is_not_null = sqbyte.toInt(statement.column(3)) != 0,
            .primary_key = sqbyte.toInt(statement.column(5)),
        });
    }
    return columns.items;
}

/// foreign_key_list は複数列のキーを列ごとの行で返すので、id ごとにまとめる
fn readForeignKeys(arena: Allocator, db: *Database, quoted_table: []const u8) ![]const ForeignKey {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA foreign_key_list(", quoted_table, ")" }));
    defer statement.deinit();
    var keys: std.ArrayList(ForeignKey) = .empty;
    var from: std.ArrayList([]const u8) = .empty;
    var to: std.ArrayList(?[]const u8) = .empty;
    var parent: []const u8 = "";
    var current: ?i64 = null;
    while (try statement.step()) {
        const id = sqbyte.toInt(statement.column(0));
        if (current != id) {
            if (current != null) try keys.append(arena, .{ .parent = parent, .from = try from.toOwnedSlice(arena), .to = try to.toOwnedSlice(arena) });
            parent = try arena.dupe(u8, api.textOf(statement.column(2)));
            current = id;
        }
        try from.append(arena, try arena.dupe(u8, api.textOf(statement.column(3))));
        try to.append(arena, switch (statement.column(4)) {
            .text => |text| try arena.dupe(u8, text),
            else => null,
        });
    }
    if (current != null) try keys.append(arena, .{ .parent = parent, .from = try from.toOwnedSlice(arena), .to = try to.toOwnedSlice(arena) });
    return keys.items;
}

fn findTable(tables: []const Table, name: []const u8) ?Table {
    for (tables) |table| {
        if (std.ascii.eqlIgnoreCase(table.name, name)) return table;
    }
    return null;
}

/// 外部キーの列ごとの参照先の列。参照先を決められなければ null
fn targetColumns(arena: Allocator, key: ForeignKey, parent: Table) !?[]const Column {
    const targets = try arena.alloc(Column, key.from.len);
    if (key.to[0] == null) {
        const primary_key = try parent.primaryKey(arena);
        if (primary_key.len != key.from.len) return null;
        @memcpy(targets, primary_key);
        return targets;
    }
    for (key.to, targets) |name, *target| target.* = parent.column(name orelse return null) orelse return null;
    return targets;
}

fn writeDsl(arena: Allocator, w: *Writer, tables: []const Table) !void {
    for (tables) |table| {
        // 列ごとの fk -> の参照先。1 つの列が複数のキーに入るときは、最初のキー
        const targets = try arena.alloc(?[]const u8, table.columns.len);
        @memset(targets, null);
        for (table.foreign_keys) |key| {
            const parent = findTable(tables, key.parent) orelse continue;
            const columns = try targetColumns(arena, key, parent) orelse continue;
            for (key.from, columns) |from, target| {
                for (table.columns, targets) |known, *slot| {
                    if (slot.* == null and std.ascii.eqlIgnoreCase(known.name, from)) slot.* = try std.mem.concat(arena, u8, &.{ parent.id, ".", target.id });
                }
            }
        }
        try w.print("entity {s} {{\n", .{table.id});
        for (table.columns, targets) |known, target| {
            try w.print("    {s} {s}", .{ known.id, known.type });
            if (known.primary_key > 0) try w.writeAll(" pk");
            if (known.is_not_null) try w.writeAll(" not null");
            if (target) |text| try w.print(" fk -> {s}", .{text});
            try w.writeByte('\n');
        }
        try w.writeAll("}\n\n");
    }

    var has_relationships = false;
    for (tables) |table| {
        for (table.foreign_keys) |key| {
            const parent = findTable(tables, key.parent) orelse continue;
            if (!has_relationships) try w.writeAll("rel {\n");
            has_relationships = true;
            try w.print("    {s} {s} -- {s} {s}", .{ parent.id, try parentCardinality(table, key), try childCardinality(arena, table, key), table.id });
            if (countKeysBetween(tables, table, parent) > 1) {
                try w.writeAll(" : ");
                try writeLabel(w, key.from);
            }
            try w.writeByte('\n');
        }
    }
    if (has_relationships) try w.writeAll("}\n\n");

    for (tables) |table| {
        try w.print("focus {s} {{\n    include {s}", .{ table.id, table.id });
        var included: std.StringHashMapUnmanaged(void) = .empty;
        try included.put(arena, table.id, {});
        for (tables) |other| {
            if (included.contains(other.id) or !areRelated(tables, table, other)) continue;
            try included.put(arena, other.id, {});
            try w.print(", {s}", .{other.id});
        }
        try w.writeAll("\n}\n");
    }
}

/// 外部キーの列がすべて NOT NULL なら、子の行には必ず親がある
fn parentCardinality(child: Table, key: ForeignKey) ![]const u8 {
    for (key.from) |name| {
        const known = child.column(name) orelse return "0..1";
        if (!known.is_not_null) return "0..1";
    }
    return "1";
}

/// 外部キーの列が子の主キーと同じなら、親 1 行に子は多くても 1 行
fn childCardinality(arena: Allocator, child: Table, key: ForeignKey) ![]const u8 {
    const primary_key = try child.primaryKey(arena);
    if (primary_key.len != key.from.len) return "*";
    for (primary_key) |known| {
        for (key.from) |name| {
            if (std.ascii.eqlIgnoreCase(known.name, name)) break;
        } else return "*";
    }
    return "0..1";
}

fn countKeysBetween(tables: []const Table, child: Table, parent: Table) usize {
    var count: usize = 0;
    for (child.foreign_keys) |key| {
        const known = findTable(tables, key.parent) orelse continue;
        if (std.mem.eql(u8, known.id, parent.id)) count += 1;
    }
    return count;
}

fn areRelated(tables: []const Table, a: Table, b: Table) bool {
    return countKeysBetween(tables, a, b) > 0 or countKeysBetween(tables, b, a) > 0;
}

/// 列の名前を , でつないだ文字列。rusterd の文字列は \ で " と \ を戻す
fn writeLabel(w: *Writer, columns: []const []const u8) !void {
    try w.writeByte('"');
    for (columns, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        for (name) |byte| switch (byte) {
            '"', '\\' => try w.print("\\{c}", .{byte}),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(byte),
        };
    }
    try w.writeByte('"');
}

/// 名前を rusterd の名前に直し、used にない名前にして加える
fn uniqueIdentifier(arena: Allocator, used: *std.StringHashMapUnmanaged(void), name: []const u8) ![]const u8 {
    const base = try identifier(arena, name);
    var candidate = base;
    var suffix: usize = 2;
    while (used.contains(candidate)) : (suffix += 1) candidate = try std.fmt.allocPrint(arena, "{s}_{d}", .{ base, suffix });
    try used.put(arena, candidate, {});
    return candidate;
}

/// 文字、数字、_ 以外を _ にする。数字で始まるときと空のときは、先頭に _ を付ける
fn identifier(arena: Allocator, name: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    if (name.len == 0 or std.ascii.isDigit(name[0])) try result.append(arena, '_');
    const view = std.unicode.Utf8View.init(name) catch {
        for (name) |byte| try result.append(arena, if (std.ascii.isAlphanumeric(byte)) byte else '_');
        return result.items;
    };
    var codepoints = view.iterator();
    while (codepoints.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch unreachable;
        if (isNameCodepoint(codepoint)) try result.appendSlice(arena, slice) else try result.append(arena, '_');
    }
    return result.items;
}

/// SQLite の型の名前を rusterd の型の名前にする。括弧から後は除き、空白は _ にする。型がなければ any
fn typeIdentifier(arena: Allocator, declared: []const u8) ![]const u8 {
    const name = std.mem.trim(u8, declared[0 .. std.mem.findScalar(u8, declared, '(') orelse declared.len], " \t\r\n");
    if (name.len == 0) return "any";
    return identifier(arena, name);
}

/// rusterd が名前に使える文字（Rust の is_alphanumeric）のうち、よく使う範囲。ほかの文字は _ にする
fn isNameCodepoint(codepoint: u21) bool {
    if (codepoint < 0x80) return std.ascii.isAlphanumeric(@intCast(codepoint)) or codepoint == '_';
    const ranges = [_][2]u21{
        .{ 0x00C0, 0x00D6 }, .{ 0x00D8, 0x00F6 }, .{ 0x00F8, 0x024F }, // ラテン文字
        .{ 0x0391, 0x03A1 }, .{ 0x03A3, 0x03C9 }, // ギリシャ文字
        .{ 0x0400, 0x045F }, // キリル文字
        .{ 0x3041, 0x3096 }, .{ 0x30A1, 0x30FA }, .{ 0x30FC, 0x30FC }, // ひらがな、カタカナ、長音
        .{ 0x3400, 0x4DBF }, .{ 0x4E00, 0x9FFF }, // 漢字
        .{ 0xAC00, 0xD7A3 }, // ハングル
        .{ 0xFF10, 0xFF19 }, .{ 0xFF21, 0xFF3A }, .{ 0xFF41, 0xFF5A }, .{ 0xFF66, 0xFF9D }, // 全角の英数字、半角カタカナ
    };
    for (ranges) |range| {
        if (codepoint >= range[0] and codepoint <= range[1]) return true;
    }
    return false;
}

const testing = std.testing;

fn expectErd(sql: []const u8, expected: []const u8) !void {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try db.exec(sql);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output: Writer.Allocating = .init(arena);
    try writeDsl(arena, &output.writer, try readTables(arena, db));
    try testing.expectEqualStrings(expected, output.written());
}

test "主キー、NOT NULL、型。ビューと内部の表は描かない" {
    try expectErd(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, name VARCHAR(20) NOT NULL, x, n UNSIGNED BIG INT);
        \\CREATE VIEW v AS SELECT * FROM t;
    ,
        \\entity t {
        \\    id INTEGER pk
        \\    name VARCHAR not null
        \\    x any
        \\    n UNSIGNED_BIG_INT
        \\}
        \\
        \\focus t {
        \\    include t
        \\}
        \\
    );
}

test "複数列の外部キー、自分への参照、WITHOUT ROWID" {
    try expectErd(
        \\CREATE TABLE p(a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
        \\CREATE TABLE c(id INTEGER PRIMARY KEY, pa TEXT NOT NULL, pb INT NOT NULL, up INT REFERENCES c, FOREIGN KEY(pb, pa) REFERENCES p);
        \\CREATE TABLE one(pb INT, pa TEXT, PRIMARY KEY(pa, pb), FOREIGN KEY(pa, pb) REFERENCES p(a, b));
    ,
        \\entity p {
        \\    a TEXT pk not null
        \\    b INT pk not null
        \\}
        \\
        \\entity c {
        \\    id INTEGER pk
        \\    pa TEXT not null fk -> p.a
        \\    pb INT not null fk -> p.b
        \\    up INT fk -> c.id
        \\}
        \\
        \\entity one {
        \\    pb INT pk fk -> p.b
        \\    pa TEXT pk fk -> p.a
        \\}
        \\
        \\rel {
        \\    p 1 -- * c
        \\    c 0..1 -- * c
        \\    p 0..1 -- 0..1 one
        \\}
        \\
        \\focus p {
        \\    include p, c, one
        \\}
        \\focus c {
        \\    include c, p
        \\}
        \\focus one {
        \\    include one, p
        \\}
        \\
    );
}

test "名前を rusterd の名前に直す。同じ表への外部キーが複数あれば列の名前を書く" {
    try expectErd(
        \\CREATE TABLE "order items"(id INTEGER PRIMARY KEY, "index" INT, "1st" TEXT, "a""b" INT, 注文 INT, "" INT);
        \\CREATE TABLE order_items("from" INT REFERENCES "order items", "to" INT REFERENCES "order items", gone INT REFERENCES missing);
    ,
        \\entity order_items {
        \\    id INTEGER pk
        \\    index_2 INT
        \\    _1st TEXT
        \\    a_b INT
        \\    注文 INT
        \\    _ INT
        \\}
        \\
        \\entity order_items_2 {
        \\    from INT fk -> order_items.id
        \\    to INT fk -> order_items.id
        \\    gone INT
        \\}
        \\
        \\rel {
        \\    order_items 0..1 -- * order_items_2 : "to"
        \\    order_items 0..1 -- * order_items_2 : "from"
        \\}
        \\
        \\focus order_items {
        \\    include order_items, order_items_2
        \\}
        \\focus order_items_2 {
        \\    include order_items_2, order_items
        \\}
        \\
    );
}

test "名前と JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Ab_9", try identifier(arena, "Ab-9"));
    try testing.expectEqualStrings("_9", try identifier(arena, "9"));
    try testing.expectEqualStrings("顧客ID", try identifier(arena, "顧客ID"));
    try testing.expectEqualStrings("a_b", try identifier(arena, "a\xffb"));
    try testing.expectEqualStrings("a_b", try identifier(arena, "a、b"));

    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try db.exec("CREATE TABLE \"a b\"(x)");
    var output: Writer.Allocating = .init(arena);
    try writeErd(arena, &output.writer, db);
    try testing.expectEqualStrings(
        \\{"erd":"entity a_b {\n    x any\n}\n\nfocus a_b {\n    include a_b\n}\n","entities":[{"name":"a_b","table":"a b"}]}
    , output.written());
}
