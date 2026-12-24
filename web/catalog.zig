//! インデックス、トリガー、制約、内部の表、DB の設定を JSON で書く。
//! 照合順序、生成列の式、CHECK、トリガーの WHEN と本体は PRAGMA で取れないので、読み込んだスキーマを直接読む
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;
const schema = sqbyte.schema;

/// 今のスキーマを読み込み、参照を 1 つ持って返す。返したものは release で手放す。
/// 途中で文を実行してスキーマが読み直されても、持っている間は解放されない
pub fn retain(db: *Database) !*schema.Schema {
    const statement = try db.prepare("PRAGMA schema_version");
    defer statement.deinit();
    _ = try statement.step();
    db.schema.references += 1;
    return db.schema;
}

/// 表が sqlite_ で始まる内部の表か
pub fn isInternal(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "sqlite_");
}

/// 画面に出す表の名前。sqlite_master は sqlite_schema と呼ぶ
fn tableName(table: *const schema.Table) []const u8 {
    return if (table.root == schema.schema_root) "sqlite_schema" else table.name;
}

/// sqlite_schema に保存されている CREATE 文。自動で作られたインデックスと内部の表にはないので null
pub fn writeStoredSql(w: *Writer, db: *Database, name: []const u8) !void {
    const statement = try api.prepare(db, "SELECT sql FROM sqlite_schema WHERE name = ?", &.{.{ .text = name }});
    defer statement.deinit();
    try json.writeCell(w, if (try statement.step()) statement.column(0) else .null);
}

fn writeOptionalString(w: *Writer, text: ?[]const u8) !void {
    if (text) |known| try json.writeString(w, known) else try w.writeAll("null");
}

fn writeStrings(w: *Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try json.writeString(w, item);
    }
    try w.writeByte(']');
}

fn collationName(collation: anytype) []const u8 {
    return switch (collation) {
        .binary => "BINARY",
        .nocase => "NOCASE",
        .rtrim => "RTRIM",
    };
}

/// サイドメニューに並べる、インデックス、トリガー、内部の表。`"indexes":[...],"triggers":[...],"system":[...]` の形で書く
pub fn writeObjects(w: *Writer, db: *Database) !void {
    const loaded = try retain(db);
    defer loaded.release();
    try w.writeAll("\"indexes\":[");
    for (loaded.indexes.items, 0..) |index, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, index.name);
        try w.writeAll(",\"table\":");
        try json.writeString(w, tableName(index.table));
        try w.writeByte('}');
    }
    try w.writeAll("],\"triggers\":[");
    for (loaded.triggers.items, 0..) |trigger, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, trigger.name);
        try w.writeAll(",\"table\":");
        try json.writeString(w, trigger.table);
        try w.writeByte('}');
    }
    try w.writeAll("],\"system\":[");
    var count: usize = 0;
    for (loaded.tables.items) |table| {
        if (!isInternal(table.name)) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.writeAll("{\"name\":");
        try json.writeString(w, tableName(table));
        try w.writeAll(",\"columns\":[");
        for (table.columns, 0..) |column, i| {
            if (i > 0) try w.writeByte(',');
            try json.writeString(w, column.name);
        }
        try w.writeAll("]}");
    }
    try w.writeByte(']');
}

/// UNIQUE か PRIMARY KEY の制約で作られたインデックスのうち、主キーのもの
fn isPrimaryKeyIndex(index: *const schema.Index) bool {
    if (!index.is_implicit) return false;
    if (index.isClustered()) return true;
    const key = index.table.primary_key;
    if (key.len != index.columns.len) return false;
    for (key, index.columns) |a, b| if (!std.ascii.eqlIgnoreCase(a.name, b.text)) return false;
    return true;
}

fn originOf(index: *const schema.Index) []const u8 {
    if (!index.is_implicit) return "c";
    return if (isPrimaryKeyIndex(index)) "pk" else "u";
}

/// インデックスの列の、表の中での名前。式なら null
fn keyColumnName(table: *const schema.Table, column: schema.IndexColumn) ?[]const u8 {
    const position = column.column orelse return null;
    if (position != schema.rowid_column) return table.columns[position].name;
    return if (table.rowid_alias) |alias| table.columns[alias].name else column.text;
}

fn writeKeyColumns(w: *Writer, table: *const schema.Table, columns: []const schema.IndexColumn) !void {
    try w.writeByte('[');
    for (columns, 0..) |column, i| {
        if (i > 0) try w.writeByte(',');
        // 式のインデックスの列は、名前がなく式がある
        try w.writeAll("{\"name\":");
        try writeOptionalString(w, keyColumnName(table, column));
        try w.writeAll(",\"expression\":");
        try writeOptionalString(w, if (column.column == null) column.text else null);
        try w.writeAll(",\"collation\":");
        try json.writeString(w, collationName(column.collation));
        try w.print(",\"descending\":{}}}", .{column.is_descending});
    }
    try w.writeByte(']');
}

fn writeIndex(w: *Writer, db: *Database, index: *const schema.Index) !void {
    try w.writeAll("{\"name\":");
    try json.writeString(w, index.name);
    try w.writeAll(",\"table\":");
    try json.writeString(w, tableName(index.table));
    try w.print(",\"unique\":{},\"origin\":\"{s}\",\"where\":", .{ index.is_unique, originOf(index) });
    try writeOptionalString(w, index.where_text);
    try w.writeAll(",\"columns\":");
    try writeKeyColumns(w, index.table, index.columns);
    try w.writeAll(",\"sql\":");
    try writeStoredSql(w, db, index.name);
    try w.writeByte('}');
}

/// インデックスの、対象の表、列（順序、照合順序、式）、UNIQUE、部分インデックスの WHERE、作られ方、CREATE 文
pub fn writeIndexDetails(w: *Writer, db: *Database, name: []const u8) !void {
    const loaded = try retain(db);
    defer loaded.release();
    try writeIndex(w, db,loaded.findIndex(name) orelse return error.NotFound);
}

fn timingName(timing: anytype) []const u8 {
    return switch (timing) {
        .before => "BEFORE",
        .after => "AFTER",
        .instead_of => "INSTEAD OF",
    };
}

fn eventName(event: anytype) []const u8 {
    return switch (event) {
        .insert => "INSERT",
        .update => "UPDATE",
        .delete => "DELETE",
    };
}

/// トリガーの、対象、時機、契機（UPDATE OF の列）、WHEN、本体、CREATE 文
pub fn writeTriggerDetails(w: *Writer, db: *Database, name: []const u8) !void {
    const loaded = try retain(db);
    defer loaded.release();
    const trigger = loaded.findTrigger(name) orelse return error.NotFound;
    try w.writeAll("{\"name\":");
    try json.writeString(w, trigger.name);
    try w.writeAll(",\"table\":");
    try json.writeString(w, trigger.table);
    try w.print(",\"onView\":{},\"timing\":\"{s}\",\"event\":\"{s}\",\"columns\":", .{ loaded.findView(trigger.table) != null, timingName(trigger.timing), eventName(trigger.event) });
    try writeStrings(w, trigger.update_columns);
    try w.writeAll(",\"when\":");
    try writeOptionalString(w, trigger.when_text);
    try w.writeAll(",\"body\":");
    try json.writeString(w, trigger.body_text);
    try w.writeAll(",\"sql\":");
    try writeStoredSql(w, db, trigger.name);
    try w.writeByte('}');
}

fn writeTriggerSummaries(w: *Writer, triggers: []const *schema.Trigger) !void {
    try w.writeByte('[');
    for (triggers, 0..) |trigger, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, trigger.name);
        try w.print(",\"timing\":\"{s}\",\"event\":\"{s}\",\"columns\":", .{ timingName(trigger.timing), eventName(trigger.event) });
        try writeStrings(w, trigger.update_columns);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeCheck(w: *Writer, check: anytype) !void {
    try w.writeAll("{\"name\":");
    try writeOptionalString(w, if (check.is_named) check.name else null);
    try w.writeAll(",\"expression\":");
    try json.writeString(w, check.text);
    try w.writeByte('}');
}

/// 1 列だけの UNIQUE の制約があるか
fn isUniqueColumn(table: *const schema.Table, position: usize) bool {
    for (table.indexes) |index| {
        if (!index.is_implicit or isPrimaryKeyIndex(index) or index.columns.len != 1) continue;
        const column = index.columns[0].column orelse continue;
        if (column == position or (column == schema.rowid_column and table.rowid_alias == position)) return true;
    }
    return false;
}

/// 表の列の、PRAGMA にない情報。`,"collation":...,"generated":...,"unique":...,"checks":[...]` の形で書く。
/// 表の列でなければ（ビューの列）、ないものとして書く
pub fn writeColumnDetails(w: *Writer, table: ?*const schema.Table, name: []const u8) !void {
    const known = table orelse return w.writeAll(",\"collation\":null,\"generated\":null,\"unique\":false,\"checks\":[]");
    const position = known.columnPosition(name) orelse return error.NotFound;
    const column = known.columns[position];
    try w.writeAll(",\"collation\":");
    try writeOptionalString(w, if (column.collation == .binary) null else collationName(column.collation));
    try w.writeAll(",\"generated\":");
    try writeOptionalString(w, if (column.generated) |generated| generated.text else null);
    try w.print(",\"unique\":{},\"checks\":[", .{isUniqueColumn(known, position)});
    var count: usize = 0;
    for (known.checks) |check| {
        const owner = check.column orelse continue;
        if (!std.ascii.eqlIgnoreCase(owner, name)) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try writeCheck(w, check);
    }
    try w.writeByte(']');
}

/// 表の、列に付かない情報。`,"strict":...,"autoincrement":...,"constraints":[...],"indexes":[...],"triggers":[...]` の形で書く。
/// constraints は、複数の列の PRIMARY KEY と UNIQUE、表の CHECK。1 列だけのものは列の情報に書く
pub fn writeTableDetails(w: *Writer, db: *Database, loaded: *const schema.Schema, name: []const u8) !void {
    if (loaded.findView(name)) |view| {
        try w.writeAll(",\"strict\":false,\"autoincrement\":false,\"constraints\":[],\"indexes\":[],\"triggers\":");
        return writeTriggerSummaries(w, view.triggers);
    }
    const table = loaded.findTable(name) orelse return error.NotFound;
    try w.print(",\"strict\":{},\"autoincrement\":{},\"constraints\":[", .{ table.is_strict, table.is_autoincrement });
    var count: usize = 0;
    if (table.primary_key.len > 1) {
        count += 1;
        try w.writeAll("{\"kind\":\"PRIMARY KEY\",\"name\":null,\"columns\":[");
        for (table.primary_key, 0..) |key, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try json.writeString(w, key.name);
            try w.writeAll(",\"expression\":null,\"collation\":");
            try writeOptionalString(w, if (key.collation) |collation| collationName(collation) else null);
            try w.print(",\"descending\":{}}}", .{key.is_descending});
        }
        try w.writeAll("],\"expression\":null}");
    }
    for (table.indexes) |index| {
        if (!index.is_implicit or isPrimaryKeyIndex(index) or index.columns.len < 2) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.writeAll("{\"kind\":\"UNIQUE\",\"name\":null,\"columns\":");
        try writeKeyColumns(w, table, index.columns);
        try w.writeAll(",\"expression\":null}");
    }
    for (table.checks) |check| {
        if (check.column != null) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.writeAll("{\"kind\":\"CHECK\",\"name\":");
        try writeOptionalString(w, if (check.is_named) check.name else null);
        try w.writeAll(",\"columns\":[],\"expression\":");
        try json.writeString(w, check.text);
        try w.writeByte('}');
    }
    try w.writeAll("],\"indexes\":[");
    for (table.indexes, 0..) |index, i| {
        if (i > 0) try w.writeByte(',');
        try writeIndex(w, db, index);
    }
    try w.writeAll("],\"triggers\":");
    try writeTriggerSummaries(w, table.triggers);
}

/// child の表の、foreign_key_list の id の外部キーが、遅延するか（DEFERRABLE INITIALLY DEFERRED）
pub fn isDeferred(loaded: *const schema.Schema, child: []const u8, id: i64) bool {
    const table = loaded.findTable(child) orelse return false;
    const keys = table.foreign_keys;
    // foreign_key_list は、後に書いた外部キーから id を振る
    const position = std.math.cast(usize, id) orelse return false;
    if (position >= keys.len) return false;
    return keys[keys.len - 1 - position].is_deferred;
}

fn pragmaValue(arena: Allocator, db: *Database, name: []const u8) !sqbyte.Value {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA ", name }));
    defer statement.deinit();
    if (!try statement.step()) return .null;
    return switch (statement.column(0)) {
        .text => |text| .{ .text = try arena.dupe(u8, text) },
        else => |value| value,
    };
}

/// DB の大きさと設定。file_size と wal_size は、ファイルがなければ null
pub fn writeDatabase(arena: Allocator, w: *Writer, db: *Database, file_size: ?u64, wal_size: ?u64) !void {
    try w.writeAll("{\"fileSize\":");
    if (file_size) |size| try w.print("{d}", .{size}) else try w.writeAll("null");
    try w.writeAll(",\"walSize\":");
    if (wal_size) |size| try w.print("{d}", .{size}) else try w.writeAll("null");
    const auto_vacuum_modes = [_][]const u8{ "none", "full", "incremental" };
    const fields = [_]struct { key: []const u8, pragma: []const u8 }{
        .{ .key = "pageSize", .pragma = "page_size" },
        .{ .key = "pageCount", .pragma = "page_count" },
        .{ .key = "freelistCount", .pragma = "freelist_count" },
        .{ .key = "encoding", .pragma = "encoding" },
        .{ .key = "journalMode", .pragma = "journal_mode" },
        .{ .key = "autoVacuum", .pragma = "auto_vacuum" },
        .{ .key = "userVersion", .pragma = "user_version" },
        .{ .key = "applicationId", .pragma = "application_id" },
        .{ .key = "schemaVersion", .pragma = "schema_version" },
    };
    for (fields) |field| {
        try w.print(",\"{s}\":", .{field.key});
        const value = try pragmaValue(arena, db, field.pragma);
        if (std.mem.eql(u8, field.pragma, "auto_vacuum")) {
            const mode = std.math.cast(usize, sqbyte.toInt(value)) orelse 0;
            try json.writeString(w, auto_vacuum_modes[@min(mode, auto_vacuum_modes.len - 1)]);
        } else try json.writeCell(w, value);
    }
    try w.writeByte('}');
}

const testing = std.testing;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    db: *Database,
    output: Writer.Allocating,

    fn init(sql: []const u8) !Fixture {
        const db = try Database.open(testing.allocator, ":memory:", .{});
        errdefer db.close();
        try db.exec(sql);
        return .{ .arena_state = .init(testing.allocator), .db = db, .output = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.db.close();
        self.arena_state.deinit();
    }

    fn take(self: *Fixture) []const u8 {
        const text = self.arena_state.allocator().dupe(u8, self.output.written()) catch unreachable;
        self.output.clearRetainingCapacity();
        return text;
    }
};

const sample =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT COLLATE NOCASE UNIQUE CONSTRAINT short CHECK(length(name) < 9), n INT CHECK(n > 0), m AS (n * 2) STORED, v GENERATED ALWAYS AS (n + 1), UNIQUE(name, n DESC), CHECK(n <> 5));
    \\CREATE INDEX t_expr ON t(lower(name) DESC, n COLLATE RTRIM) WHERE n > 1;
    \\CREATE VIEW tv AS SELECT id, name FROM t;
    \\CREATE TRIGGER t_upd AFTER UPDATE OF name, n ON t FOR EACH ROW WHEN new.n > 1 BEGIN SELECT 1; UPDATE t SET n = 2 WHERE id = new.id; END;
    \\CREATE TRIGGER tv_ins INSTEAD OF INSERT ON tv BEGIN INSERT INTO t(name) VALUES(new.name); END;
    \\CREATE TABLE c(a ANY, t_id INT REFERENCES t(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED, b INT REFERENCES t) STRICT;
    \\INSERT INTO t(name, n) VALUES('x', 2);
;

test "サイドメニューの、インデックス、トリガー、内部の表" {
    var fixture: Fixture = try .init(sample);
    defer fixture.deinit();
    try writeObjects(&fixture.output.writer, fixture.db);
    try testing.expectEqualStrings(
        \\"indexes":[{"name":"sqlite_autoindex_t_1","table":"t"},{"name":"sqlite_autoindex_t_2","table":"t"},{"name":"t_expr","table":"t"}],"triggers":[{"name":"t_upd","table":"t"},{"name":"tv_ins","table":"tv"}],"system":[{"name":"sqlite_schema","columns":["type","name","tbl_name","rootpage","sql"]},{"name":"sqlite_sequence","columns":["name","seq"]}]
    , fixture.take());
}

test "インデックスとトリガーの中身" {
    var fixture: Fixture = try .init(sample);
    defer fixture.deinit();
    const w = &fixture.output.writer;
    try writeIndexDetails(w, fixture.db, "t_expr");
    try testing.expectEqualStrings(
        \\{"name":"t_expr","table":"t","unique":false,"origin":"c","where":"n > 1","columns":[{"name":null,"expression":"lower(name)","collation":"BINARY","descending":true},{"name":"n","expression":null,"collation":"RTRIM","descending":false}],"sql":"CREATE INDEX t_expr ON t(lower(name) DESC, n COLLATE RTRIM) WHERE n > 1"}
    , fixture.take());
    try writeIndexDetails(w, fixture.db, "sqlite_autoindex_t_2");
    try testing.expectEqualStrings(
        \\{"name":"sqlite_autoindex_t_2","table":"t","unique":true,"origin":"u","where":null,"columns":[{"name":"name","expression":null,"collation":"NOCASE","descending":false},{"name":"n","expression":null,"collation":"BINARY","descending":true}],"sql":null}
    , fixture.take());
    try writeTriggerDetails(w, fixture.db, "t_upd");
    try testing.expectEqualStrings(
        \\{"name":"t_upd","table":"t","onView":false,"timing":"AFTER","event":"UPDATE","columns":["name","n"],"when":"new.n > 1","body":"SELECT 1; UPDATE t SET n = 2 WHERE id = new.id;","sql":"CREATE TRIGGER t_upd AFTER UPDATE OF name, n ON t FOR EACH ROW WHEN new.n > 1 BEGIN SELECT 1; UPDATE t SET n = 2 WHERE id = new.id; END"}
    , fixture.take());
    try writeTriggerDetails(w, fixture.db, "tv_ins");
    try testing.expect(std.mem.startsWith(u8, fixture.take(),
        \\{"name":"tv_ins","table":"tv","onView":true,"timing":"INSTEAD OF","event":"INSERT","columns":[],"when":null,"body":"INSERT INTO t(name) VALUES(new.name);"
    ));
    try testing.expectError(error.NotFound, writeIndexDetails(w, fixture.db, "missing"));
    try testing.expectError(error.NotFound, writeTriggerDetails(w, fixture.db, "missing"));
}

test "表の列と制約" {
    var fixture: Fixture = try .init(sample);
    defer fixture.deinit();
    const w = &fixture.output.writer;
    const loaded = try retain(fixture.db);
    defer loaded.release();
    const table = loaded.findTable("t");
    try writeColumnDetails(w, table, "name");
    try testing.expectEqualStrings(
        \\,"collation":"NOCASE","generated":null,"unique":true,"checks":[{"name":"short","expression":"length(name) < 9"}]
    , fixture.take());
    try writeColumnDetails(w, table, "n");
    try testing.expectEqualStrings(
        \\,"collation":null,"generated":null,"unique":false,"checks":[{"name":null,"expression":"n > 0"}]
    , fixture.take());
    try writeColumnDetails(w, table, "m");
    try testing.expectEqualStrings(
        \\,"collation":null,"generated":"n * 2","unique":false,"checks":[]
    , fixture.take());
    try writeTableDetails(w, fixture.db, loaded, "t");
    try testing.expect(std.mem.startsWith(u8, fixture.take(),
        \\,"strict":false,"autoincrement":true,"constraints":[{"kind":"UNIQUE","name":null,"columns":[{"name":"name","expression":null,"collation":"NOCASE","descending":false},{"name":"n","expression":null,"collation":"BINARY","descending":true}],"expression":null},{"kind":"CHECK","name":null,"columns":[],"expression":"n <> 5"}],"indexes":[
    ));
    try writeTableDetails(w, fixture.db, loaded, "tv");
    try testing.expectEqualStrings(
        \\,"strict":false,"autoincrement":false,"constraints":[],"indexes":[],"triggers":[{"name":"tv_ins","timing":"INSTEAD OF","event":"INSERT","columns":[]}]
    , fixture.take());
    try testing.expect(isDeferred(loaded, "c", 1));
    try testing.expect(!isDeferred(loaded, "c", 0));
}

test "DB の大きさと設定" {
    var fixture: Fixture = try .init("PRAGMA user_version = 7; CREATE TABLE t(a)");
    defer fixture.deinit();
    try writeDatabase(fixture.arena_state.allocator(), &fixture.output.writer, fixture.db, null, null);
    const text = fixture.take();
    try testing.expect(std.mem.startsWith(u8, text, "{\"fileSize\":null,\"walSize\":null,\"pageSize\":4096,\"pageCount\":2,\"freelistCount\":0,\"encoding\":\"UTF-8\",\"journalMode\":\"memory\",\"autoVacuum\":\"none\",\"userVersion\":7,\"applicationId\":0,\"schemaVersion\":"));
}
