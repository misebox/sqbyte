//! JSON API の中身。DB を読み、結果を JSON で書く
const std = @import("std");
const sqbyte = @import("sqbyte");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;
const Statement = sqbyte.Statement;
const Value = sqbyte.Value;

pub const block_size = 200;

/// セルの数（行数 × 列数）がこれ以下の表は、開くときに全行を送る。
/// 超える表は、block_size 行ごとのキーだけを送り、画面は見えている範囲のブロックを読む。SQL の結果もこの数で打ち切る。
/// 根拠（Apple Silicon、ReleaseFast、4 列と 61 列の表）: 全行を読んで JSON で受け取るまでの時間と、
/// bun の JSON.parse の時間は、どちらもセルの数にほぼ比例した。
/// - 4 列: 50,000 セルで 5.2 ms + 1.5 ms、100,000 セルで 9.2 ms + 3.2 ms、200,000 セルで 18.3 ms + 6.4 ms
/// - 61 列: 50,000 セルで 3.3 ms + 2.2 ms、100,000 セルで 5.1 ms + 4.3 ms、200,000 セルで 9.8 ms + 9.9 ms
/// 全行の表は、セルごとに DOM の要素を作るので、時間の大半は描画にかかる。描画の時間はブラウザーで測っていないため、
/// 読み込みと解析が 10 ms 以内に収まる 50,000 セルを上限にする。
/// 大きい表で開くときに読むのはキーだけで、1,000,000 行の表は 43 ms で開けた。
pub const full_load_cell_limit = 50_000;

pub const Failure = error{ NotFound, BadRequest };

const Relation = struct {
    is_view: bool,
    /// 行を順に読むためのキー。ビューは空
    key_columns: []const []const u8,
};

pub fn quoteIdentifier(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    try quoted.append(arena, '"');
    for (name) |byte| {
        if (byte == '"') try quoted.append(arena, '"');
        try quoted.append(arena, byte);
    }
    try quoted.append(arena, '"');
    return quoted.items;
}

fn prepare(db: *Database, sql: []const u8, parameters: []const Value) !*Statement {
    const statement = try db.prepare(sql);
    errdefer statement.deinit();
    for (parameters, 1..) |value, index| try statement.bindValue(index, value);
    return statement;
}

pub fn textOf(value: Value) []const u8 {
    return switch (value) {
        .text => |text| text,
        else => "",
    };
}

/// main スキーマの表とビュー。sqlite_ で始まる内部の表は除く
pub fn writeTableList(w: *Writer, db: *Database) !void {
    const statement = try db.prepare("PRAGMA table_list");
    defer statement.deinit();
    try w.writeByte('[');
    var count: usize = 0;
    while (try statement.step()) {
        const name = textOf(statement.column(1));
        if (!std.mem.eql(u8, textOf(statement.column(0)), "main") or std.ascii.startsWithIgnoreCase(name, "sqlite_")) continue;
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.writeAll("{\"name\":");
        try json.writeString(w, name);
        try w.writeAll(",\"type\":");
        try json.writeString(w, textOf(statement.column(2)));
        try w.print(",\"columns\":{d},\"withoutRowid\":{}}}", .{ sqbyte.toInt(statement.column(3)), sqbyte.toInt(statement.column(4)) != 0 });
    }
    try w.writeByte(']');
}

fn findRelation(arena: Allocator, db: *Database, name: []const u8) !Relation {
    const statement = try db.prepare("PRAGMA table_list");
    defer statement.deinit();
    while (try statement.step()) {
        if (!std.mem.eql(u8, textOf(statement.column(0)), "main") or !std.mem.eql(u8, textOf(statement.column(1)), name)) continue;
        if (std.mem.eql(u8, textOf(statement.column(2)), "view")) return .{ .is_view = true, .key_columns = &.{} };
        if (sqbyte.toInt(statement.column(4)) == 0) return .{ .is_view = false, .key_columns = &.{"rowid"} };
        return .{ .is_view = false, .key_columns = try primaryKeyColumns(arena, db, name) };
    }
    return error.NotFound;
}

/// WITHOUT ROWID の表の主キーの列を、主キーの順に引用符付きで返す
fn primaryKeyColumns(arena: Allocator, db: *Database, name: []const u8) ![]const []const u8 {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA table_xinfo(", try quoteIdentifier(arena, name), ")" }));
    defer statement.deinit();
    var columns: std.ArrayList([]const u8) = .empty;
    var order: std.ArrayList(i64) = .empty;
    while (try statement.step()) {
        const position = sqbyte.toInt(statement.column(5));
        if (position == 0) continue;
        try columns.append(arena, try quoteIdentifier(arena, textOf(statement.column(1))));
        try order.append(arena, position);
    }
    // table_xinfo は列の順に返すので、主キーの順に並べ替える
    for (1..columns.items.len) |i| {
        var j = i;
        while (j > 0 and order.items[j - 1] > order.items[j]) : (j -= 1) {
            std.mem.swap(i64, &order.items[j - 1], &order.items[j]);
            std.mem.swap([]const u8, &columns.items[j - 1], &columns.items[j]);
        }
    }
    return columns.items;
}

fn writeColumnNames(w: *Writer, statement: *const Statement) !void {
    try w.writeByte('[');
    for (0..statement.columnCount()) |i| {
        if (i > 0) try w.writeByte(',');
        try json.writeString(w, statement.columnName(i));
    }
    try w.writeByte(']');
}

fn writeRow(w: *Writer, statement: *const Statement) !void {
    try w.writeByte('[');
    for (0..statement.columnCount()) |i| {
        if (i > 0) try w.writeByte(',');
        try json.writeCell(w, statement.column(i));
    }
    try w.writeByte(']');
}

/// 最大 max_rows 行を書き、それより多くの行があれば true を返す
fn writeRows(w: *Writer, statement: *Statement, max_rows: usize) !bool {
    try w.writeByte('[');
    var count: usize = 0;
    const is_truncated = while (try statement.step()) : (count += 1) {
        if (count == max_rows) break true;
        if (count > 0) try w.writeByte(',');
        try writeRow(w, statement);
    } else false;
    try w.writeByte(']');
    return is_truncated;
}

fn rowLimit(column_count: usize) usize {
    return @max(1, full_load_cell_limit / @max(1, column_count));
}

/// 列、インデックス、外部キー
pub fn writeStructure(arena: Allocator, w: *Writer, db: *Database, name: []const u8) !void {
    const relation = try findRelation(arena, db, name);
    const quoted = try quoteIdentifier(arena, name);
    try w.writeAll("{\"name\":");
    try json.writeString(w, name);
    try w.print(",\"type\":\"{s}\",\"sql\":", .{if (relation.is_view) "view" else "table"});
    {
        const statement = try prepare(db, "SELECT sql FROM sqlite_schema WHERE name = ?", &.{.{ .text = name }});
        defer statement.deinit();
        try json.writeCell(w, if (try statement.step()) statement.column(0) else .null);
    }
    try w.writeAll(",\"columns\":[");
    {
        const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA table_xinfo(", quoted, ")" }));
        defer statement.deinit();
        var count: usize = 0;
        while (try statement.step()) : (count += 1) {
            if (count > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try json.writeString(w, textOf(statement.column(1)));
            try w.writeAll(",\"type\":");
            try json.writeString(w, textOf(statement.column(2)));
            try w.print(",\"notNull\":{},\"default\":", .{sqbyte.toInt(statement.column(3)) != 0});
            try json.writeCell(w, statement.column(4));
            try w.print(",\"primaryKey\":{d},\"hidden\":{d}}}", .{ sqbyte.toInt(statement.column(5)), sqbyte.toInt(statement.column(6)) });
        }
    }
    try w.writeAll("],\"indexes\":[");
    try writeIndexes(arena, w, db, quoted);
    try w.writeAll("],\"foreignKeys\":[");
    try writeForeignKeys(arena, w, db, quoted);
    try w.writeAll("]}");
}

fn writeIndexes(arena: Allocator, w: *Writer, db: *Database, quoted_table: []const u8) !void {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA index_list(", quoted_table, ")" }));
    defer statement.deinit();
    var count: usize = 0;
    while (try statement.step()) : (count += 1) {
        const index_name = textOf(statement.column(1));
        if (count > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, index_name);
        try w.print(",\"unique\":{},\"origin\":", .{sqbyte.toInt(statement.column(2)) != 0});
        try json.writeString(w, textOf(statement.column(3)));
        try w.print(",\"partial\":{},\"columns\":[", .{sqbyte.toInt(statement.column(4)) != 0});
        const columns = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA index_info(", try quoteIdentifier(arena, index_name), ")" }));
        defer columns.deinit();
        var column_count: usize = 0;
        while (try columns.step()) : (column_count += 1) {
            if (column_count > 0) try w.writeByte(',');
            try json.writeCell(w, columns.column(2));
        }
        try w.writeAll("]}");
    }
}

/// foreign_key_list は複数列のキーを列ごとの行で返すので、id ごとにまとめる
fn writeForeignKeys(arena: Allocator, w: *Writer, db: *Database, quoted_table: []const u8) !void {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA foreign_key_list(", quoted_table, ")" }));
    defer statement.deinit();
    var from: Writer.Allocating = .init(arena);
    var to: Writer.Allocating = .init(arena);
    var current: ?i64 = null;
    while (try statement.step()) {
        const id = sqbyte.toInt(statement.column(0));
        if (current != id) {
            if (current != null) try endForeignKey(w, &from, &to);
            try w.writeAll(if (current == null) "{\"table\":" else ",{\"table\":");
            try json.writeString(w, textOf(statement.column(2)));
            try w.writeAll(",\"onUpdate\":");
            try json.writeString(w, textOf(statement.column(5)));
            try w.writeAll(",\"onDelete\":");
            try json.writeString(w, textOf(statement.column(6)));
            current = id;
        } else {
            try from.writer.writeByte(',');
            try to.writer.writeByte(',');
        }
        try json.writeCell(&from.writer, statement.column(3));
        try json.writeCell(&to.writer, statement.column(4));
    }
    if (current != null) try endForeignKey(w, &from, &to);
}

fn endForeignKey(w: *Writer, from: *Writer.Allocating, to: *Writer.Allocating) !void {
    try w.print(",\"from\":[{s}],\"to\":[{s}]}}", .{ from.written(), to.written() });
    from.clearRetainingCapacity();
    to.clearRetainingCapacity();
}

/// 表を開く。小さい表は全行を、大きい表は block_size 行ごとの先頭のキーを書く。
/// ビューはキーがないので、先頭から full_load_cell_limit セルまでを書く
pub fn writeOpen(arena: Allocator, w: *Writer, db: *Database, name: []const u8) !void {
    const relation = try findRelation(arena, db, name);
    const quoted = try quoteIdentifier(arena, name);
    if (relation.is_view) {
        const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "SELECT * FROM ", quoted }));
        defer statement.deinit();
        try w.writeAll("{\"mode\":\"all\",\"columns\":");
        try writeColumnNames(w, statement);
        try w.writeAll(",\"rows\":");
        const is_truncated = try writeRows(w, statement, rowLimit(statement.columnCount()));
        try w.print(",\"truncated\":{}}}", .{is_truncated});
        return;
    }
    const keys = try std.mem.join(arena, ", ", relation.key_columns);
    var key_index: Writer.Allocating = .init(arena);
    var row_count: usize = 0;
    {
        const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "SELECT ", keys, " FROM ", quoted, " ORDER BY ", keys }));
        defer statement.deinit();
        while (try statement.step()) : (row_count += 1) {
            if (row_count % block_size != 0) continue;
            if (row_count > 0) try key_index.writer.writeByte(',');
            try key_index.writer.writeByte('[');
            for (0..statement.columnCount()) |i| {
                if (i > 0) try key_index.writer.writeByte(',');
                try json.writeKey(&key_index.writer, statement.column(i));
            }
            try key_index.writer.writeByte(']');
        }
    }
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "SELECT * FROM ", quoted, " ORDER BY ", keys }));
    defer statement.deinit();
    const is_small = row_count * statement.columnCount() <= full_load_cell_limit;
    try w.print("{{\"mode\":\"{s}\",\"rowCount\":{d},\"blockSize\":{d},\"columns\":", .{ if (is_small) "all" else "blocks", row_count, block_size });
    try writeColumnNames(w, statement);
    if (is_small) {
        try w.writeAll(",\"rows\":");
        _ = try writeRows(w, statement, row_count);
        try w.writeAll(",\"truncated\":false}");
    } else {
        try w.print(",\"keys\":[{s}]}}", .{key_index.written()});
    }
}

/// key（writeOpen が書いたキーの 1 つ）以降の block_size 行
pub fn writeBlock(arena: Allocator, w: *Writer, db: *Database, name: []const u8, key_text: []const u8) !void {
    const relation = try findRelation(arena, db, name);
    const key = json.parseKey(arena, key_text) catch return error.BadRequest;
    if (relation.key_columns.len == 0 or key.len != relation.key_columns.len) return error.BadRequest;
    const keys = try std.mem.join(arena, ", ", relation.key_columns);
    const placeholders = try arena.alloc([]const u8, key.len);
    @memset(placeholders, "?");
    // 1 列のキーは括弧を付けない。rowid の範囲で読めるようにするため
    const condition = if (key.len == 1)
        try std.mem.concat(arena, u8, &.{ keys, " >= ?" })
    else
        try std.mem.concat(arena, u8, &.{ "(", keys, ") >= (", try std.mem.join(arena, ", ", placeholders), ")" });
    const sql = try std.fmt.allocPrint(arena, "SELECT * FROM {s} WHERE {s} ORDER BY {s} LIMIT {d}", .{ try quoteIdentifier(arena, name), condition, keys, block_size });
    const statement = try prepare(db, sql, key);
    defer statement.deinit();
    try w.writeAll("{\"rows\":");
    _ = try writeRows(w, statement, block_size);
    try w.writeByte('}');
}

/// SQL の文を順に実行する。失敗した文で止め、その文とメッセージを書く
pub fn writeSql(arena: Allocator, io: std.Io, w: *Writer, db: *Database, sql: []const u8, is_read_only: bool) !void {
    try w.writeAll("{\"results\":[");
    var rest = sql;
    var count: usize = 0;
    const failure: ?struct { sql: []const u8, message: []const u8 } = while (std.mem.trim(u8, rest, " \t\r\n").len > 0) : (count += 1) {
        const text = std.mem.trim(u8, rest[0 .. sqbyte.statementEnd(rest) orelse rest.len], " \t\r\n;");
        const started = std.Io.Clock.awake.now(io);
        const statement = db.prepare(rest) catch |err| break .{ .sql = text, .message = try arena.dupe(u8, db.errorMessage(err)) };
        defer statement.deinit();
        rest = statement.tail;
        if (is_read_only and !statement.isReadOnly()) break .{ .sql = text, .message = "the server is read-only" };
        const total_changes = db.total_changes;
        // 途中で失敗した文の結果は書かない
        var result: Writer.Allocating = .init(arena);
        const rw = &result.writer;
        try rw.writeAll("{\"sql\":");
        try json.writeString(rw, text);
        try rw.writeAll(",\"columns\":");
        try writeColumnNames(rw, statement);
        try rw.writeAll(",\"rows\":");
        const is_truncated = writeRows(rw, statement, rowLimit(statement.columnCount())) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => |known| return known,
            else => |known| break .{ .sql = text, .message = try arena.dupe(u8, db.errorMessage(known)) },
        };
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
        try rw.print(",\"truncated\":{},\"changes\":", .{is_truncated});
        if (statement.isReadOnly()) try rw.writeAll("null") else try rw.print("{d}", .{db.total_changes - total_changes});
        try rw.print(",\"elapsedMs\":{d:.3}}}", .{@as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_ms});
        if (count > 0) try w.writeByte(',');
        try w.writeAll(result.written());
    } else null;
    try w.writeAll("],\"error\":");
    if (failure) |known| {
        try w.writeAll("{\"sql\":");
        try json.writeString(w, known.sql);
        try w.writeAll(",\"message\":");
        try json.writeString(w, known.message);
        try w.writeByte('}');
    } else try w.writeAll("null");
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

test "識別子を引用符で囲む" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("\"a\"\"b\"", try quoteIdentifier(arena_state.allocator(), "a\"b"));
}

test "表の一覧と構造" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x');
        \\CREATE TABLE "c""1"(a, b, pid REFERENCES p(id) ON DELETE CASCADE, PRIMARY KEY(b, a)) WITHOUT ROWID;
        \\CREATE INDEX ci ON "c""1"(pid);
        \\CREATE VIEW v AS SELECT * FROM p;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeTableList(w, fixture.db);
    try testing.expectEqualStrings(
        \\[{"name":"p","type":"table","columns":2,"withoutRowid":false},{"name":"c\"1","type":"table","columns":3,"withoutRowid":true},{"name":"v","type":"view","columns":2,"withoutRowid":false}]
    , fixture.take());
    try writeStructure(arena, w, fixture.db, "c\"1");
    try testing.expectEqualStrings(
        \\{"name":"c\"1","type":"table","sql":"CREATE TABLE \"c\"\"1\"(a, b, pid REFERENCES p(id) ON DELETE CASCADE, PRIMARY KEY(b, a)) WITHOUT ROWID","columns":[{"name":"a","type":"","notNull":true,"default":null,"primaryKey":2,"hidden":0},{"name":"b","type":"","notNull":true,"default":null,"primaryKey":1,"hidden":0},{"name":"pid","type":"","notNull":false,"default":null,"primaryKey":0,"hidden":0}],"indexes":[{"name":"ci","unique":false,"origin":"c","partial":false,"columns":["pid"]},{"name":"sqlite_autoindex_c\"1_1","unique":true,"origin":"pk","partial":false,"columns":["b","a"]}],"foreignKeys":[{"table":"p","onUpdate":"NO ACTION","onDelete":"CASCADE","from":["pid"],"to":["id"]}]}
    , fixture.take());
    try testing.expectError(error.NotFound, writeStructure(arena, w, fixture.db, "missing"));
}

test "小さい表は全行を、大きい表はキーとブロックで読む" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE small(a, b);
        \\INSERT INTO small VALUES(1, 'x'), (2.5, NULL);
        \\CREATE TABLE big(k TEXT PRIMARY KEY, v) WITHOUT ROWID;
        \\WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 100001)
        \\INSERT INTO big SELECT printf('k%06d', x), x FROM s;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeOpen(arena, w, fixture.db, "small");
    try testing.expectEqualStrings(
        \\{"mode":"all","rowCount":2,"blockSize":200,"columns":["a","b"],"rows":[[1,"x"],[{"real":"2.5"},null]],"truncated":false}
    , fixture.take());

    try writeOpen(arena, w, fixture.db, "big");
    const opened = fixture.take();
    try testing.expect(std.mem.startsWith(u8, opened,
        \\{"mode":"blocks","rowCount":100001,"blockSize":200,"columns":["k","v"],"keys":[["k000001"],["k000201"],
    ));
    try testing.expect(std.mem.endsWith(u8, opened,
        \\["k099801"],["k100001"]]}
    ));

    try writeBlock(arena, w, fixture.db, "big", "[\"k099801\"]");
    const block = fixture.take();
    try testing.expect(std.mem.startsWith(u8, block, "{\"rows\":[[\"k099801\",99801],"));
    try testing.expect(std.mem.endsWith(u8, block, ",[\"k100000\",100000]]}"));
    try testing.expectError(error.BadRequest, writeBlock(arena, w, fixture.db, "big", "[1,2]"));
}

test "SQL を実行し、結果、変わった行数、エラーを書く" {
    var fixture: Fixture = try .init("CREATE TABLE t(a)");
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeSql(arena, testing.io, w, fixture.db, "INSERT INTO t VALUES(1), (2); SELECT a FROM t; SELECT nope; SELECT 3", false);
    const text = fixture.take();
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const results = parsed.value.object.get("results").?.array.items;
    try testing.expectEqual(2, results.len);
    try testing.expectEqual(2, results[0].object.get("changes").?.integer);
    try testing.expect(results[1].object.get("changes").? == .null);
    try testing.expectEqual(2, results[1].object.get("rows").?.array.items.len);
    const failure = parsed.value.object.get("error").?.object;
    try testing.expectEqualStrings("SELECT nope", failure.get("sql").?.string);
    try testing.expectEqualStrings("no such column: nope", failure.get("message").?.string);

    try writeSql(arena, testing.io, w, fixture.db, "SELECT 1; DELETE FROM t", true);
    const read_only = fixture.take();
    try testing.expect(std.mem.endsWith(u8, read_only, "\"error\":{\"sql\":\"DELETE FROM t\",\"message\":\"the server is read-only\"}}"));
}
