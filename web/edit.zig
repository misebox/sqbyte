//! 表の編集。画面から受けた変更を、パラメーター付きの文にして、1 つのトランザクションで実行する
//!
//! 要求の形:
//! {"table":"t","preview":false,"edits":[
//!   {"op":"update","key":[...],"values":{"列":値}},
//!   {"op":"insert","values":{"列":値},"from":[...]},  // from があれば、その行の値を写し、values で上書きする
//!   {"op":"delete","key":[...]}]}
//! key は行のキー（rowid か主キー）の値、値は json.zig の形
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const json = @import("json.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;
const Value = sqbyte.Value;

/// 要求を断った理由。画面にそのまま出す
pub const Rejection = struct {
    message: []const u8 = "bad request",
};

pub const Statement = struct {
    sql: []const u8,
    parameters: []const Value,
    /// パラメーターをリテラルにした SQL。画面に出す
    text: []const u8,
    /// 変える行がなければ失敗にする。UPDATE、DELETE と、行を写す INSERT
    needs_row: bool,
};

pub const Failure = struct {
    /// 失敗した文の位置。BEGIN と COMMIT は null
    index: ?usize,
    sql: []const u8,
    message: []const u8,
};

fn reject(rejection: *Rejection, message: []const u8) error{BadRequest} {
    rejection.message = message;
    return error.BadRequest;
}

const Builder = struct {
    arena: Allocator,
    sql: std.ArrayList(u8) = .empty,
    text: Writer.Allocating,
    parameters: std.ArrayList(Value) = .empty,

    fn init(arena: Allocator) Builder {
        return .{ .arena = arena, .text = .init(arena) };
    }

    fn add(self: *Builder, parts: []const []const u8) !void {
        for (parts) |part| {
            try self.sql.appendSlice(self.arena, part);
            try self.text.writer.writeAll(part);
        }
    }

    fn parameter(self: *Builder, value: Value) !void {
        try self.sql.append(self.arena, '?');
        try json.writeLiteral(&self.text.writer, value);
        try self.parameters.append(self.arena, value);
    }

    fn keyCondition(self: *Builder, key_columns: []const []const u8, key: []const Value) !void {
        for (key_columns, key, 0..) |column, value, i| {
            try self.add(&.{ if (i > 0) " AND " else "", column, " = " });
            try self.parameter(value);
        }
    }

    fn finish(self: *Builder, needs_row: bool) Statement {
        return .{ .sql = self.sql.items, .parameters = self.parameters.items, .text = self.text.written(), .needs_row = needs_row };
    }
};

const Assignment = struct { column: api.Column, value: Value };

fn parseKey(arena: Allocator, relation: api.Relation, item: ?std.json.Value, rejection: *Rejection) ![]const Value {
    const known = item orelse return reject(rejection, "an edit has no key");
    if (known != .array or known.array.items.len != relation.key_columns.len) return reject(rejection, "a key does not match the table's key columns");
    const key = try arena.alloc(Value, known.array.items.len);
    for (known.array.items, key) |part, *value| value.* = json.parseValue(arena, part) catch return reject(rejection, "a key has a value that cannot be read");
    return key;
}

fn parseValues(arena: Allocator, relation: api.Relation, item: ?std.json.Value, rejection: *Rejection) ![]const Assignment {
    const known = item orelse return &.{};
    if (known != .object) return reject(rejection, "values must be an object");
    var assignments: std.ArrayList(Assignment) = .empty;
    var entries = known.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const column = relation.findColumn(name) orelse return reject(rejection, try std.fmt.allocPrint(arena, "no such column: {s}", .{name}));
        if (column.is_generated) return reject(rejection, try std.fmt.allocPrint(arena, "{s} is a generated column and cannot be set", .{column.name}));
        const value = json.parseValue(arena, entry.value_ptr.*) catch return reject(rejection, try std.fmt.allocPrint(arena, "the value for {s} cannot be read", .{column.name}));
        try assignments.append(arena, .{ .column = column, .value = value });
    }
    return assignments.items;
}

fn findAssignment(assignments: []const Assignment, column: api.Column) ?Value {
    for (assignments) |assignment| {
        if (std.mem.eql(u8, assignment.column.name, column.name)) return assignment.value;
    }
    return null;
}

/// 編集を文にする。表は編集できること（relation.read_only_reason が null）
pub fn buildStatements(arena: Allocator, relation: api.Relation, table: []const u8, edits: []const std.json.Value, rejection: *Rejection) ![]const Statement {
    const quoted_table = try api.quoteIdentifier(arena, table);
    const statements = try arena.alloc(Statement, edits.len);
    for (edits, statements) |edit, *statement| {
        if (edit != .object) return reject(rejection, "an edit must be an object");
        const operation = edit.object.get("op") orelse return reject(rejection, "an edit has no op");
        if (operation != .string) return reject(rejection, "op must be a string");
        var builder: Builder = .init(arena);
        if (std.mem.eql(u8, operation.string, "update")) {
            const key = try parseKey(arena, relation, edit.object.get("key"), rejection);
            const assignments = try parseValues(arena, relation, edit.object.get("values"), rejection);
            if (assignments.len == 0) return reject(rejection, "an update has no values");
            try builder.add(&.{ "UPDATE ", quoted_table, " SET " });
            for (assignments, 0..) |assignment, i| {
                try builder.add(&.{ if (i > 0) ", " else "", try api.quoteIdentifier(arena, assignment.column.name), " = " });
                try builder.parameter(assignment.value);
            }
            try builder.add(&.{" WHERE "});
            try builder.keyCondition(relation.key_columns, key);
            statement.* = builder.finish(true);
        } else if (std.mem.eql(u8, operation.string, "delete")) {
            const key = try parseKey(arena, relation, edit.object.get("key"), rejection);
            try builder.add(&.{ "DELETE FROM ", quoted_table, " WHERE " });
            try builder.keyCondition(relation.key_columns, key);
            statement.* = builder.finish(true);
        } else if (std.mem.eql(u8, operation.string, "insert")) {
            const assignments = try parseValues(arena, relation, edit.object.get("values"), rejection);
            const from = edit.object.get("from");
            if (from == null or from.? == .null) {
                statement.* = try buildInsert(arena, &builder, quoted_table, assignments);
            } else {
                const key = try parseKey(arena, relation, from, rejection);
                statement.* = try buildCopy(arena, &builder, relation, quoted_table, assignments, key);
            }
        } else return reject(rejection, "op must be update, insert or delete");
    }
    return statements;
}

fn buildInsert(arena: Allocator, builder: *Builder, quoted_table: []const u8, assignments: []const Assignment) !Statement {
    if (assignments.len == 0) {
        try builder.add(&.{ "INSERT INTO ", quoted_table, " DEFAULT VALUES" });
        return builder.finish(false);
    }
    try builder.add(&.{ "INSERT INTO ", quoted_table, " (" });
    for (assignments, 0..) |assignment, i| try builder.add(&.{ if (i > 0) ", " else "", try api.quoteIdentifier(arena, assignment.column.name) });
    try builder.add(&.{") VALUES ("});
    for (assignments, 0..) |assignment, i| {
        if (i > 0) try builder.add(&.{", "});
        try builder.parameter(assignment.value);
    }
    try builder.add(&.{")"});
    return builder.finish(false);
}

/// key の行を写した行を足す。生成列と rowid の別名の列は写さず、assignments の列は値で上書きする
fn buildCopy(arena: Allocator, builder: *Builder, relation: api.Relation, quoted_table: []const u8, assignments: []const Assignment, key: []const Value) !Statement {
    var columns: std.ArrayList(api.Column) = .empty;
    for (relation.columns) |column| {
        if (column.is_generated) continue;
        if (relation.isRowidAlias(column) and findAssignment(assignments, column) == null) continue;
        try columns.append(arena, column);
    }
    try builder.add(&.{ "INSERT INTO ", quoted_table, " (" });
    for (columns.items, 0..) |column, i| try builder.add(&.{ if (i > 0) ", " else "", try api.quoteIdentifier(arena, column.name) });
    try builder.add(&.{") SELECT "});
    for (columns.items, 0..) |column, i| {
        if (i > 0) try builder.add(&.{", "});
        if (findAssignment(assignments, column)) |value| try builder.parameter(value) else try builder.add(&.{try api.quoteIdentifier(arena, column.name)});
    }
    try builder.add(&.{ " FROM ", quoted_table, " WHERE " });
    try builder.keyCondition(relation.key_columns, key);
    return builder.finish(true);
}

/// 文を 1 つのトランザクションで実行する。失敗したら全体を戻し、失敗した文を返す
pub fn execute(arena: Allocator, db: *Database, statements: []const Statement, changes: *i64) Allocator.Error!?Failure {
    if (db.in_transaction) return .{ .index = null, .sql = "BEGIN", .message = "A transaction is open. Commit or roll it back in the SQL editor first." };
    db.exec("BEGIN IMMEDIATE") catch |err| return .{ .index = null, .sql = "BEGIN IMMEDIATE", .message = try arena.dupe(u8, db.errorMessage(err)) };
    const start = db.total_changes;
    for (statements, 0..) |statement, i| {
        run(db, statement) catch |err| {
            const message = switch (err) {
                error.NoRow => "No row has this key. It may have been changed or deleted elsewhere.",
                else => |known| try arena.dupe(u8, db.errorMessage(known)),
            };
            if (db.in_transaction) db.exec("ROLLBACK") catch {};
            return .{ .index = i, .sql = statement.text, .message = message };
        };
    }
    changes.* = db.total_changes - start;
    db.exec("COMMIT") catch |err| {
        const message = try arena.dupe(u8, db.errorMessage(err));
        if (db.in_transaction) db.exec("ROLLBACK") catch {};
        return .{ .index = null, .sql = "COMMIT", .message = message };
    };
    return null;
}

fn run(db: *Database, statement: Statement) !void {
    const prepared = try api.prepare(db, statement.sql, statement.parameters);
    defer prepared.deinit();
    const before = db.total_changes;
    while (try prepared.step()) {}
    if (statement.needs_row and db.total_changes == before) return error.NoRow;
}

/// 編集の要求を読んで実行し、実行した文（preview なら実行する文）と結果を書く
pub fn writeEdit(arena: Allocator, w: *Writer, db: *Database, body: []const u8, is_read_only: bool, rejection: *Rejection) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return reject(rejection, "the body is not JSON");
    if (parsed != .object) return reject(rejection, "the body must be an object");
    const table = parsed.object.get("table") orelse return reject(rejection, "table is missing");
    const edits = parsed.object.get("edits") orelse return reject(rejection, "edits is missing");
    if (table != .string or edits != .array) return reject(rejection, "table must be a string and edits an array");
    const preview = parsed.object.get("preview");
    const is_preview = preview != null and preview.? == .bool and preview.?.bool;
    const relation = try api.findRelation(arena, db, table.string);
    if (relation.read_only_reason) |reason| return reject(rejection, reason);
    if (is_read_only and !is_preview) return error.ReadOnly;
    const statements = try buildStatements(arena, relation, table.string, edits.array.items, rejection);

    try w.writeAll("{\"statements\":[");
    for (statements, 0..) |statement, i| {
        if (i > 0) try w.writeByte(',');
        try json.writeString(w, statement.text);
    }
    try w.writeByte(']');
    if (is_preview) return w.writeAll(",\"changes\":null,\"error\":null}");
    var changes: i64 = 0;
    const failure = try execute(arena, db, statements, &changes);
    const known = failure orelse return w.print(",\"changes\":{d},\"error\":null}}", .{changes});
    try w.writeAll(",\"changes\":null,\"error\":{\"index\":");
    if (known.index) |index| try w.print("{d}", .{index}) else try w.writeAll("null");
    try w.writeAll(",\"sql\":");
    try json.writeString(w, known.sql);
    try w.writeAll(",\"message\":");
    try json.writeString(w, known.message);
    try w.writeAll("}}");
}

const testing = std.testing;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    db: *Database,

    fn init(sql: []const u8) !Fixture {
        const db = try Database.open(testing.allocator, ":memory:", .{});
        errdefer db.close();
        try db.exec(sql);
        return .{ .arena_state = .init(testing.allocator), .db = db };
    }

    fn deinit(self: *Fixture) void {
        self.db.close();
        self.arena_state.deinit();
    }

    fn build(self: *Fixture, table: []const u8, edits: []const u8, rejection: *Rejection) ![]const Statement {
        const arena = self.arena_state.allocator();
        const relation = try api.findRelation(arena, self.db, table);
        if (relation.read_only_reason) |reason| return reject(rejection, reason);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, edits, .{});
        return buildStatements(arena, relation, table, parsed.array.items, rejection);
    }

    fn query(self: *Fixture, sql: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const statement = try self.db.prepare(sql);
        defer statement.deinit();
        var output: Writer.Allocating = .init(arena);
        while (try statement.step()) {
            for (0..statement.columnCount()) |i| {
                if (i > 0) try output.writer.writeByte('|');
                try json.writeLiteral(&output.writer, statement.column(i));
            }
            try output.writer.writeByte('\n');
        }
        return output.written();
    }
};

fn expectTexts(expected: []const []const u8, statements: []const Statement) !void {
    try testing.expectEqual(expected.len, statements.len);
    for (expected, statements) |text, statement| try testing.expectEqualStrings(text, statement.text);
}

test "rowid の表の編集を、引用符付きの識別子とパラメーターの文にする" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE "t""1"(id INTEGER PRIMARY KEY, "na""me" TEXT, n NUMERIC, r REAL, b BLOB, g AS (n + 1));
        \\INSERT INTO "t""1" VALUES (1, 'a', 1, 1.5, x'00');
    );
    defer fixture.deinit();
    var rejection: Rejection = .{};
    const statements = try fixture.build("t\"1",
        \\[{"op":"update","key":[1],"values":{"na\"me":null,"n":{"int":"9007199254740993"},"r":{"real":"0.5"},"b":{"blob":"ab01"}}},
        \\ {"op":"delete","key":[2]},
        \\ {"op":"insert","values":{}},
        \\ {"op":"insert","values":{"na\"me":"it's","n":"7"}},
        \\ {"op":"insert","from":[1],"values":{"r":2.25}}]
    , &rejection);
    try expectTexts(&.{
        \\UPDATE "t""1" SET "na""me" = NULL, "n" = 9007199254740993, "r" = 0.5, "b" = X'AB01' WHERE rowid = 1
        ,
        \\DELETE FROM "t""1" WHERE rowid = 2
        ,
        \\INSERT INTO "t""1" DEFAULT VALUES
        ,
        \\INSERT INTO "t""1" ("na""me", "n") VALUES ('it''s', '7')
        ,
        \\INSERT INTO "t""1" ("na""me", "n", "r", "b") SELECT "na""me", "n", 2.25, "b" FROM "t""1" WHERE rowid = 1
        ,
    }, statements);
    try testing.expectEqualStrings("UPDATE \"t\"\"1\" SET \"na\"\"me\" = ?, \"n\" = ?, \"r\" = ?, \"b\" = ? WHERE rowid = ?", statements[0].sql);
    try testing.expectEqual(5, statements[0].parameters.len);
    try testing.expect(statements[0].parameters[0] == .null);
    try testing.expectEqual(9007199254740993, statements[0].parameters[1].int);
    try testing.expectEqual(0.5, statements[0].parameters[2].real);
    try testing.expectEqualSlices(u8, "\xab\x01", statements[0].parameters[3].blob);
    try testing.expectEqualStrings("7", statements[3].parameters[1].text);

    try testing.expectError(error.BadRequest, fixture.build("t\"1", "[{\"op\":\"update\",\"key\":[1],\"values\":{\"g\":1}}]", &rejection));
    try testing.expectEqualStrings("g is a generated column and cannot be set", rejection.message);
    try testing.expectError(error.BadRequest, fixture.build("t\"1", "[{\"op\":\"update\",\"key\":[1],\"values\":{\"nope\":1}}]", &rejection));
    try testing.expectEqualStrings("no such column: nope", rejection.message);
    try testing.expectError(error.BadRequest, fixture.build("t\"1", "[{\"op\":\"delete\",\"key\":[1,2]}]", &rejection));
    try testing.expectError(error.BadRequest, fixture.build("t\"1", "[{\"op\":\"drop\"}]", &rejection));
}

test "WITHOUT ROWID の表は主キーの列で行を見分け、ビューと rowid が隠れた表は断る" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE w(a TEXT, b INTEGER, v, PRIMARY KEY(b, a)) WITHOUT ROWID;
        \\CREATE TABLE hidden(rowid, oid, _rowid_);
        \\CREATE VIEW vw AS SELECT * FROM w;
    );
    defer fixture.deinit();
    var rejection: Rejection = .{};
    const statements = try fixture.build("w",
        \\[{"op":"update","key":[2,"x"],"values":{"v":{"real":"1e300"}}},{"op":"insert","from":[2,"x"],"values":{"a":"y"}}]
    , &rejection);
    try expectTexts(&.{
        \\UPDATE "w" SET "v" = 1e300 WHERE "b" = 2 AND "a" = 'x'
        ,
        \\INSERT INTO "w" ("a", "b", "v") SELECT 'y', "b", "v" FROM "w" WHERE "b" = 2 AND "a" = 'x'
        ,
    }, statements);
    try testing.expectError(error.BadRequest, fixture.build("vw", "[]", &rejection));
    try testing.expectEqualStrings("Views cannot be edited.", rejection.message);
    try testing.expectError(error.BadRequest, fixture.build("hidden", "[]", &rejection));
    try testing.expectEqualStrings("Columns named rowid, _rowid_ and oid hide the rowid, so rows cannot be identified.", rejection.message);
}

test "すべての文を 1 つのトランザクションで実行し、失敗したら全体を戻す" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT UNIQUE, n INTEGER CHECK (n >= 0));
        \\INSERT INTO t VALUES (1, 'a', 1), (2, 'b', 2);
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var rejection: Rejection = .{};
    var changes: i64 = 0;
    const before = try fixture.query("SELECT * FROM t");

    const failing = try fixture.build("t",
        \\[{"op":"update","key":[1],"values":{"n":10}},{"op":"insert","values":{"name":"c"}},{"op":"update","key":[2],"values":{"name":"a"}}]
    , &rejection);
    const failure = (try execute(arena, fixture.db, failing, &changes)).?;
    try testing.expectEqual(2, failure.index.?);
    try testing.expectEqualStrings("UPDATE \"t\" SET \"name\" = 'a' WHERE rowid = 2", failure.sql);
    try testing.expect(std.mem.indexOf(u8, failure.message, "UNIQUE") != null);
    try testing.expectEqualStrings(before, try fixture.query("SELECT * FROM t"));
    try testing.expect(!fixture.db.in_transaction);

    const missing = try fixture.build("t", "[{\"op\":\"delete\",\"key\":[1]},{\"op\":\"delete\",\"key\":[99]}]", &rejection);
    const no_row = (try execute(arena, fixture.db, missing, &changes)).?;
    try testing.expectEqual(1, no_row.index.?);
    try testing.expectEqualStrings(before, try fixture.query("SELECT * FROM t"));

    const passing = try fixture.build("t",
        \\[{"op":"delete","key":[1]},{"op":"update","key":[2],"values":{"n":"5"}},{"op":"insert","from":[2],"values":{"name":"c"}}]
    , &rejection);
    try testing.expectEqual(null, try execute(arena, fixture.db, passing, &changes));
    try testing.expectEqual(3, changes);
    try testing.expectEqualStrings("2|'b'|5\n3|'c'|5\n", try fixture.query("SELECT * FROM t"));
    try testing.expectEqualStrings("'integer'\n'integer'\n", try fixture.query("SELECT typeof(n) FROM t"));

    try fixture.db.exec("BEGIN");
    const open = (try execute(arena, fixture.db, passing, &changes)).?;
    try testing.expectEqualStrings("BEGIN", open.sql);
    try fixture.db.exec("ROLLBACK");
}

test "読み取り専用のサーバーは、確かめるだけの要求だけを受ける" {
    var fixture: Fixture = try .init("CREATE TABLE t(a); INSERT INTO t VALUES (1)");
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var output: Writer.Allocating = .init(arena);
    var rejection: Rejection = .{};
    const body = "{\"table\":\"t\",\"preview\":true,\"edits\":[{\"op\":\"update\",\"key\":[1],\"values\":{\"a\":2}}]}";
    try writeEdit(arena, &output.writer, fixture.db, body, true, &rejection);
    try testing.expectEqualStrings("{\"statements\":[\"UPDATE \\\"t\\\" SET \\\"a\\\" = 2 WHERE rowid = 1\"],\"changes\":null,\"error\":null}", output.written());
    const write = "{\"table\":\"t\",\"edits\":[{\"op\":\"update\",\"key\":[1],\"values\":{\"a\":2}}]}";
    try testing.expectError(error.ReadOnly, writeEdit(arena, &output.writer, fixture.db, write, true, &rejection));
    try testing.expectEqualStrings("1\n", try fixture.query("SELECT * FROM t"));
    output.clearRetainingCapacity();
    try writeEdit(arena, &output.writer, fixture.db, write, false, &rejection);
    try testing.expect(std.mem.endsWith(u8, output.written(), "\"changes\":1,\"error\":null}"));
    try testing.expectEqualStrings("2\n", try fixture.query("SELECT * FROM t"));
}
