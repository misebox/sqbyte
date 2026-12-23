//! 書き出し（CSV、JSON、SQL）と取り込み（CSV、JSON）。
//! CSV と JSON の書き方は、SQLite の CLI の .mode csv（.headers on）と .mode json に合わせる
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const edit = @import("edit.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;
const Statement = sqbyte.Statement;
const Value = sqbyte.Value;

pub const Format = enum { csv, json, sql };

/// 書き出すもの。表かビューの名前か、読むだけの 1 つの文
pub const Source = union(enum) { table: []const u8, query: []const u8 };

fn reject(rejection: *edit.Rejection, message: []const u8) error{BadRequest} {
    rejection.message = message;
    return error.BadRequest;
}

pub fn writeExport(arena: Allocator, w: *Writer, db: *Database, format: Format, source: Source, rejection: *edit.Rejection) !void {
    switch (source) {
        .query => |sql| {
            const statement = db.prepare(sql) catch |err| return reject(rejection, try arena.dupe(u8, db.errorMessage(err)));
            defer statement.deinit();
            if (std.mem.trim(u8, statement.tail, " \t\r\n;").len > 0) return reject(rejection, "Only one statement can be exported.");
            if (!statement.isReadOnly()) return reject(rejection, "Only a statement that reads can be exported.");
            return writeRows(w, db, statement, format, "query");
        },
        .table => |name| {
            const relation = try api.findRelation(arena, db, name);
            const quoted = try api.quoteIdentifier(arena, name);
            if (format != .sql or relation.is_view) {
                const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "SELECT * FROM ", quoted }));
                defer statement.deinit();
                return writeRows(w, db, statement, format, name);
            }
            return writeTableSql(arena, w, db, relation, name);
        },
    }
}

fn writeRows(w: *Writer, db: *Database, statement: *Statement, format: Format, name: []const u8) !void {
    switch (format) {
        .csv => {
            for (0..statement.columnCount()) |i| {
                if (i > 0) try w.writeByte(',');
                try writeCsvField(w, statement.columnName(i));
            }
            try w.writeAll("\r\n");
            while (try statement.step()) {
                for (0..statement.columnCount()) |i| {
                    if (i > 0) try w.writeByte(',');
                    try writeCsvValue(w, statement.column(i));
                }
                try w.writeAll("\r\n");
            }
        },
        .json => {
            var count: usize = 0;
            try w.writeByte('[');
            while (try statement.step()) : (count += 1) {
                if (count > 0) try w.writeAll(",\n");
                try w.writeByte('{');
                for (0..statement.columnCount()) |i| {
                    if (i > 0) try w.writeByte(',');
                    try json.writeString(w, statement.columnName(i));
                    try w.writeByte(':');
                    try writeJsonValue(w, statement.column(i));
                }
                try w.writeByte('}');
            }
            try w.writeAll("]\n");
        },
        .sql => {
            var columns: Writer.Allocating = .init(db.gpa);
            defer columns.deinit();
            for (0..statement.columnCount()) |i| {
                if (i > 0) try columns.writer.writeByte(',');
                try writeIdentifier(&columns.writer, statement.columnName(i));
            }
            try w.writeAll("BEGIN TRANSACTION;\nCREATE TABLE ");
            try writeIdentifier(w, name);
            try w.print("({s});\n", .{columns.written()});
            try writeInserts(w, statement, name, columns.written());
            try w.writeAll("COMMIT;\n");
        },
    }
}

/// 表を作り直す SQL。.dump と同じく、表、行、その表のインデックスとトリガーの順に書く。
/// 生成列には値を入れられないので、INSERT の列から除く
fn writeTableSql(arena: Allocator, w: *Writer, db: *Database, relation: api.Relation, name: []const u8) !void {
    var columns: Writer.Allocating = .init(arena);
    for (relation.columns) |column| {
        if (column.is_generated) continue;
        if (columns.written().len > 0) try columns.writer.writeByte(',');
        try writeIdentifier(&columns.writer, column.name);
    }
    try w.writeAll("PRAGMA foreign_keys=OFF;\nBEGIN TRANSACTION;\n");
    {
        const statement = try api.prepare(db, "SELECT sql FROM sqlite_schema WHERE name = ? AND type = 'table'", &.{.{ .text = name }});
        defer statement.deinit();
        if (try statement.step()) try w.print("{s};\n", .{api.textOf(statement.column(0))});
    }
    {
        const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "SELECT ", columns.written(), " FROM ", try api.quoteIdentifier(arena, name) }));
        defer statement.deinit();
        try writeInserts(w, statement, name, columns.written());
    }
    {
        const statement = try api.prepare(db, "SELECT sql FROM sqlite_schema WHERE tbl_name = ? AND type IN ('index', 'trigger') AND sql IS NOT NULL ORDER BY rowid", &.{.{ .text = name }});
        defer statement.deinit();
        while (try statement.step()) try w.print("{s};\n", .{api.textOf(statement.column(0))});
    }
    try w.writeAll("COMMIT;\n");
}

fn writeInserts(w: *Writer, statement: *Statement, name: []const u8, columns: []const u8) !void {
    while (try statement.step()) {
        try w.writeAll("INSERT INTO ");
        try writeIdentifier(w, name);
        try w.print("({s}) VALUES(", .{columns});
        for (0..statement.columnCount()) |i| {
            if (i > 0) try w.writeByte(',');
            try json.writeLiteral(w, statement.column(i));
        }
        try w.writeAll(");\n");
    }
}

fn writeIdentifier(w: *Writer, name: []const u8) !void {
    try w.writeByte('"');
    for (name) |byte| {
        if (byte == '"') try w.writeByte('"');
        try w.writeByte(byte);
    }
    try w.writeByte('"');
}

/// SQLite の CLI と同じく、空白、制御文字、引用符、ASCII 以外のバイト、区切りを含む値と、空の文字列を引用符で囲む
fn writeCsvField(w: *Writer, text: []const u8) !void {
    const needs_quote = text.len == 0 or for (text) |byte| {
        if (byte <= ' ' or byte == '"' or byte == '\'' or byte == ',' or byte >= 0x7f) break true;
    } else false;
    if (!needs_quote) return w.writeAll(text);
    try w.writeByte('"');
    for (text) |byte| {
        if (byte == '"') try w.writeByte('"');
        try w.writeByte(byte);
    }
    try w.writeByte('"');
}

/// NULL は空の欄。数は CLI と同じ書き方
fn writeCsvValue(w: *Writer, value: Value) !void {
    switch (value) {
        .null => {},
        .int, .real => {
            var buffer: [40]u8 = undefined;
            try w.writeAll(sqbyte.formatNumber(&buffer, value));
        },
        .text, .blob => |bytes| try writeCsvField(w, bytes),
    }
}

/// 無限大は CLI と同じく 9.0e+999 と書く。BLOB は CLI と同じく、各バイトを \u00XX の文字にする
fn writeJsonValue(w: *Writer, value: Value) !void {
    switch (value) {
        .null => try w.writeAll("null"),
        .int => |int| try w.print("{d}", .{int}),
        .real => |real| {
            if (std.math.isInf(real)) return w.writeAll(if (real > 0) "9.0e+999" else "-9.0e+999");
            var buffer: [40]u8 = undefined;
            try w.writeAll(sqbyte.formatNumber(&buffer, value));
        },
        .text => |text| try json.writeString(w, text),
        .blob => |bytes| {
            try w.writeByte('"');
            for (bytes) |byte| try w.print("\\u{x:0>4}", .{byte});
            try w.writeByte('"');
        },
    }
}

// ---- 取り込み ----

pub const ImportOptions = struct {
    table: []const u8,
    format: enum { csv, json },
    /// 表を作ってから入れる。列は、SQLite の CLI の .import と同じく型なしで作る
    create: bool,
    /// CSV の 1 行目が列の名前か
    header: bool,
    /// [[元, 列], ...]。元は CSV と配列の JSON では欄の位置、オブジェクトの JSON ではキー
    map: []const u8,
};

const Mapping = struct {
    column: []const u8,
    source: union(enum) { index: usize, key: []const u8 },
};

fn parseMap(arena: Allocator, text: []const u8, rejection: *edit.Rejection) ![]const Mapping {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return reject(rejection, "map is not JSON");
    if (parsed != .array or parsed.array.items.len == 0) return reject(rejection, "map must be a non-empty array");
    const mappings = try arena.alloc(Mapping, parsed.array.items.len);
    for (parsed.array.items, mappings) |item, *mapping| {
        if (item != .array or item.array.items.len != 2 or item.array.items[1] != .string) return reject(rejection, "each entry of map must be [source, column]");
        const source = item.array.items[0];
        mapping.column = item.array.items[1].string;
        mapping.source = switch (source) {
            .integer => |index| if (index < 0) return reject(rejection, "a source index is negative") else .{ .index = @intCast(index) },
            .string => |key| .{ .key = key },
            else => return reject(rejection, "a source must be an index or a key"),
        };
    }
    return mappings;
}

/// RFC 4180 の CSV を 1 行ずつ読む。改行は CRLF でも LF でもよい
pub const CsvReader = struct {
    text: []const u8,
    position: usize = 0,

    pub fn init(text: []const u8) CsvReader {
        const bom = "\xef\xbb\xbf";
        return .{ .text = text, .position = if (std.mem.startsWith(u8, text, bom)) bom.len else 0 };
    }

    /// 次の行の欄を fields に入れる。終わりなら false
    pub fn next(self: *CsvReader, arena: Allocator, fields: *std.ArrayList([]const u8)) !bool {
        fields.clearRetainingCapacity();
        if (self.position >= self.text.len) return false;
        while (true) {
            try fields.append(arena, try self.field(arena));
            if (self.position >= self.text.len) return true;
            const byte = self.text[self.position];
            self.position += 1;
            if (byte == ',') continue;
            if (byte == '\r' and self.position < self.text.len and self.text[self.position] == '\n') self.position += 1;
            return true;
        }
    }

    fn field(self: *CsvReader, arena: Allocator) ![]const u8 {
        const text = self.text;
        if (self.position >= text.len or text[self.position] != '"') {
            const end = fieldEnd(text, self.position);
            defer self.position = end;
            return text[self.position..end];
        }
        var value: std.ArrayList(u8) = .empty;
        var i = self.position + 1;
        while (i < text.len) : (i += 1) {
            if (text[i] != '"') {
                try value.append(arena, text[i]);
            } else if (i + 1 < text.len and text[i + 1] == '"') {
                try value.append(arena, '"');
                i += 1;
            } else {
                i += 1;
                break;
            }
        }
        // 閉じた引用符の後ろから区切りまでは、そのまま足す
        const end = fieldEnd(text, i);
        try value.appendSlice(arena, text[@min(i, end)..end]);
        self.position = end;
        return value.items;
    }

    fn fieldEnd(text: []const u8, start: usize) usize {
        return std.mem.findAnyPos(u8, text, start, ",\r\n") orelse text.len;
    }
};

/// 取り込みの全体を 1 つのトランザクションで行い、入れた行数を書く。失敗したら何も残さない
pub fn writeImport(arena: Allocator, w: *Writer, db: *Database, options: ImportOptions, body: []const u8, rejection: *edit.Rejection) !void {
    const mappings = try parseMap(arena, options.map, rejection);
    var names: Writer.Allocating = .init(arena);
    for (mappings, 0..) |mapping, i| {
        if (i > 0) try names.writer.writeAll(", ");
        try writeIdentifier(&names.writer, mapping.column);
    }
    const quoted = try api.quoteIdentifier(arena, options.table);
    const create = try std.mem.concat(arena, u8, &.{ "CREATE TABLE ", quoted, "(", names.written(), ")" });
    const placeholders = try arena.alloc([]const u8, mappings.len);
    @memset(placeholders, "?");
    const insert = try std.mem.concat(arena, u8, &.{ "INSERT INTO ", quoted, "(", names.written(), ") VALUES(", try std.mem.join(arena, ", ", placeholders), ")" });

    var rows: std.ArrayList([]const Value) = .empty;
    switch (options.format) {
        .csv => {
            var reader: CsvReader = .init(body);
            var fields: std.ArrayList([]const u8) = .empty;
            var is_first = true;
            while (try reader.next(arena, &fields)) {
                // 空の行は読み飛ばす
                if (fields.items.len == 1 and fields.items[0].len == 0) continue;
                defer is_first = false;
                if (is_first and options.header) continue;
                const row = try arena.alloc(Value, mappings.len);
                for (mappings, row) |mapping, *value| value.* = switch (mapping.source) {
                    .index => |index| if (index < fields.items.len) .{ .text = fields.items[index] } else .null,
                    .key => return reject(rejection, "CSV sources must be field positions"),
                };
                try rows.append(arena, row);
            }
        },
        .json => {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return reject(rejection, "the file is not JSON");
            if (parsed != .array) return reject(rejection, "the JSON must be an array of objects or of arrays");
            for (parsed.array.items) |item| {
                const row = try arena.alloc(Value, mappings.len);
                for (mappings, row) |mapping, *value| {
                    const found: ?std.json.Value = switch (mapping.source) {
                        .index => |index| if (item == .array and index < item.array.items.len) item.array.items[index] else null,
                        .key => |key| if (item == .object) item.object.get(key) else null,
                    };
                    value.* = try jsonToValue(arena, found orelse .null);
                }
                try rows.append(arena, row);
            }
        },
    }

    if (db.in_transaction) return reject(rejection, "A transaction is open. Commit or roll it back in the SQL editor first.");
    db.exec("BEGIN IMMEDIATE") catch |err| return reject(rejection, try arena.dupe(u8, db.errorMessage(err)));
    errdefer if (db.in_transaction) db.exec("ROLLBACK") catch {};
    if (options.create) db.exec(create) catch |err| return reject(rejection, try arena.dupe(u8, db.errorMessage(err)));
    const statement = db.prepare(insert) catch |err| return reject(rejection, try arena.dupe(u8, db.errorMessage(err)));
    defer statement.deinit();
    for (rows.items, 1..) |row, number| {
        statement.reset();
        for (row, 1..) |value, index| try statement.bindValue(index, value);
        while (statement.step() catch |err| return reject(rejection, try std.fmt.allocPrint(arena, "row {d}: {s}", .{ number, db.errorMessage(err) }))) {}
    }
    db.exec("COMMIT") catch |err| return reject(rejection, try arena.dupe(u8, db.errorMessage(err)));
    try w.print("{{\"inserted\":{d}}}", .{rows.items.len});
}

/// 数は整数か実数、真偽は 1 と 0、オブジェクトと配列は JSON の文字列にする
fn jsonToValue(arena: Allocator, item: std.json.Value) !Value {
    return switch (item) {
        .null => .null,
        .bool => |flag| .{ .int = @intFromBool(flag) },
        .integer => |int| .{ .int = int },
        .float => |real| .fromReal(real),
        .number_string => |text| .fromReal(std.fmt.parseFloat(f64, text) catch 0),
        .string => |text| .{ .text = text },
        .array, .object => .{ .text = try std.json.Stringify.valueAlloc(arena, item, .{}) },
    };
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

    fn query(self: *Fixture, sql: []const u8) ![]const u8 {
        var rejection: edit.Rejection = .{};
        try writeExport(self.arena_state.allocator(), &self.output.writer, self.db, .csv, .{ .query = sql }, &rejection);
        return self.take();
    }
};

test "表を CSV、JSON、SQL で書き出す" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE t(a INTEGER PRIMARY KEY, b, c TEXT, g AS (a * 2));
        \\CREATE INDEX tb ON t(b);
        \\INSERT INTO t(a, b, c) VALUES (1, 1.0, 'x y,"z"'), (2, NULL, ''), (3, x'00ff', 'plain');
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    var rejection: edit.Rejection = .{};
    try writeExport(arena, w, fixture.db, .csv, .{ .table = "t" }, &rejection);
    try testing.expectEqualStrings("a,b,c,g\r\n1,1.0,\"x y,\"\"z\"\"\",2\r\n2,,\"\",4\r\n3,\"\x00\xff\",plain,6\r\n", fixture.take());
    try writeExport(arena, w, fixture.db, .json, .{ .table = "t" }, &rejection);
    try testing.expectEqualStrings(
        \\[{"a":1,"b":1.0,"c":"x y,\"z\"","g":2},
        \\{"a":2,"b":null,"c":"","g":4},
        \\{"a":3,"b":"\u0000\u00ff","c":"plain","g":6}]
        \\
    , fixture.take());
    try writeExport(arena, w, fixture.db, .sql, .{ .table = "t" }, &rejection);
    try testing.expectEqualStrings(
        \\PRAGMA foreign_keys=OFF;
        \\BEGIN TRANSACTION;
        \\CREATE TABLE t(a INTEGER PRIMARY KEY, b, c TEXT, g AS (a * 2));
        \\INSERT INTO "t"("a","b","c") VALUES(1,1.0,'x y,"z"');
        \\INSERT INTO "t"("a","b","c") VALUES(2,NULL,'');
        \\INSERT INTO "t"("a","b","c") VALUES(3,X'00FF','plain');
        \\CREATE INDEX tb ON t(b);
        \\COMMIT;
        \\
    , fixture.take());
}

test "読むだけの 1 つの文の結果を書き出す" {
    var fixture: Fixture = try .init("CREATE TABLE t(a)");
    defer fixture.deinit();
    try testing.expectEqualStrings("x,y\r\n1,Inf\r\n", try fixture.query("SELECT 1 AS x, 9e999 AS y"));
    const arena = fixture.arena_state.allocator();
    var rejection: edit.Rejection = .{};
    try testing.expectError(error.BadRequest, writeExport(arena, &fixture.output.writer, fixture.db, .csv, .{ .query = "DELETE FROM t" }, &rejection));
    try testing.expectEqualStrings("Only a statement that reads can be exported.", rejection.message);
    try testing.expectError(error.BadRequest, writeExport(arena, &fixture.output.writer, fixture.db, .csv, .{ .query = "SELECT 1; SELECT 2" }, &rejection));
    try writeExport(arena, &fixture.output.writer, fixture.db, .sql, .{ .query = "SELECT 1 AS \"a\"\"b\", 'it''s'" }, &rejection);
    try testing.expectEqualStrings(
        \\BEGIN TRANSACTION;
        \\CREATE TABLE "query"("a""b","'it''s'");
        \\INSERT INTO "query"("a""b","'it''s'") VALUES(1,'it''s');
        \\COMMIT;
        \\
    , fixture.take());
}

test "CSV を読む" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reader: CsvReader = .init("\xef\xbb\xbfa,\"b \"\"q\"\"\"\r\n\"multi\nline\",\n,x\n");
    var fields: std.ArrayList([]const u8) = .empty;
    const expected = [_][]const []const u8{ &.{ "a", "b \"q\"" }, &.{ "multi\nline", "" }, &.{ "", "x" } };
    for (expected) |row| {
        try testing.expect(try reader.next(arena, &fields));
        try testing.expectEqual(row.len, fields.items.len);
        for (row, fields.items) |want, got| try testing.expectEqualStrings(want, got);
    }
    try testing.expect(!try reader.next(arena, &fields));
}

test "CSV と JSON を 1 つのトランザクションで取り込む" {
    var fixture: Fixture = try .init("CREATE TABLE t(id INTEGER PRIMARY KEY, n INTEGER, s TEXT)");
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    var rejection: edit.Rejection = .{};
    try writeImport(arena, w, fixture.db, .{ .table = "t", .format = .csv, .create = false, .header = true, .map = "[[0,\"n\"],[1,\"s\"]]" }, "n,s\r\n7,007\r\n,\r\n", &rejection);
    try testing.expectEqualStrings("{\"inserted\":2}", fixture.take());
    try testing.expectEqualStrings("n,typeof(n),s\r\n7,integer,007\r\n\"\",text,\"\"\r\n", try fixture.query("SELECT n, typeof(n), s FROM t"));

    try writeImport(arena, w, fixture.db, .{ .table = "j", .format = .json, .create = true, .header = false, .map = "[[\"a\",\"a\"],[\"b\",\"b\"]]" }, "[{\"a\":1,\"b\":1.5},{\"a\":\"x\",\"b\":{\"k\":true}},{\"a\":null}]", &rejection);
    try testing.expectEqualStrings("{\"inserted\":3}", fixture.take());
    try testing.expectEqualStrings("a,typeof(a),b,typeof(b)\r\n1,integer,1.5,real\r\nx,text,\"{\"\"k\"\":true}\",text\r\n,null,,null\r\n", try fixture.query("SELECT a, typeof(a), b, typeof(b) FROM j"));

    // 途中の行で失敗したら、表を作ったことも含めて何も残さない
    try testing.expectError(error.BadRequest, writeImport(arena, w, fixture.db, .{ .table = "k", .format = .csv, .create = true, .header = false, .map = "[[0,\"a\"],[0,\"a\"]]" }, "1\n", &rejection));
    try testing.expectError(error.BadRequest, writeImport(arena, w, fixture.db, .{ .table = "t", .format = .csv, .create = false, .header = false, .map = "[[0,\"id\"]]" }, "5\n5\n", &rejection));
    try testing.expectEqualStrings("row 2: UNIQUE constraint failed: t.id", rejection.message);
    try testing.expectEqualStrings("count(*)\r\n2\r\n", try fixture.query("SELECT count(*) FROM t"));
    try testing.expect(!fixture.db.in_transaction);
}
