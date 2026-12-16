//! include/sqbyte.h の実装。WASM からも同じ関数を使う
const std = @import("std");
const os = @import("os.zig");
const database = @import("database.zig");
const value_module = @import("value.zig");
const Database = database.Database;
const Statement = database.Statement;
const Error = database.Error;
const Value = database.Value;

const gpa = if (os.is_wasm) std.heap.wasm_allocator else std.heap.c_allocator;

const ok = 0;
const row_available = 1;

fn codeOf(err: Error) c_int {
    return switch (err) {
        error.Sql, error.Ignore => -1,
        error.Constraint => -2,
        error.Busy => -3,
        error.ReadOnly => -4,
        error.CantOpen => -5,
        error.Io => -6,
        error.Corrupt => -7,
        error.NotADatabase => -8,
        error.Unsupported => -9,
        error.OutOfMemory => -10,
        error.Interrupted => -11,
        error.SchemaChanged => -12,
    };
}

const Connection = struct {
    db: *Database,
    failure: ?Error = null,

    fn report(self: *Connection, err: Error) c_int {
        self.failure = err;
        return codeOf(err);
    }
};

const Cursor = struct {
    connection: *Connection,
    statement: *Statement,

    fn bind(self: *Cursor, index: c_int, value: Value) c_int {
        self.statement.bindValue(std.math.lossyCast(usize, index), value) catch |err| return self.connection.report(err);
        return ok;
    }

    fn column(self: *const Cursor, index: c_int) Value {
        return self.statement.column(std.math.lossyCast(usize, index));
    }
};

export fn sqbyte_version() [*:0]const u8 {
    const version: [:0]const u8 = @import("build_options").version ++ "";
    return version.ptr;
}

// ---- 接続 ----

export fn sqbyte_open(path: [*:0]const u8, result: *?*Connection) c_int {
    result.* = null;
    const db = Database.open(gpa, std.mem.span(path), .{}) catch |err| return codeOf(err);
    const connection = gpa.create(Connection) catch |err| {
        db.close();
        return codeOf(err);
    };
    connection.* = .{ .db = db };
    result.* = connection;
    return ok;
}

export fn sqbyte_close(connection: ?*Connection) void {
    const known = connection orelse return;
    known.db.close();
    gpa.destroy(known);
}

export fn sqbyte_error(connection: *Connection) [*:0]const u8 {
    const failure = connection.failure orelse return "not an error";
    const message = &connection.db.message;
    // メッセージがなければ、終端つきの文字列リテラルが返る
    if (message.items.len == 0) return @ptrCast(connection.db.errorMessage(failure).ptr);
    message.append(gpa, 0) catch return "out of memory";
    message.items.len -= 1;
    return @ptrCast(message.items.ptr);
}

export fn sqbyte_exec(connection: *Connection, sql: [*:0]const u8) c_int {
    connection.db.exec(std.mem.span(sql)) catch |err| return connection.report(err);
    return ok;
}

export fn sqbyte_changes(connection: *const Connection) i64 {
    return connection.db.changes;
}

export fn sqbyte_last_insert_rowid(connection: *const Connection) i64 {
    return connection.db.last_insert_rowid;
}

// ---- 文 ----

export fn sqbyte_prepare(connection: *Connection, sql: [*:0]const u8, result: *?*Cursor, consumed: ?*usize) c_int {
    result.* = null;
    const text = std.mem.span(sql);
    const statement = connection.db.prepare(text) catch |err| return connection.report(err);
    const cursor = gpa.create(Cursor) catch |err| {
        statement.deinit();
        return connection.report(err);
    };
    cursor.* = .{ .connection = connection, .statement = statement };
    if (consumed) |target| target.* = text.len - statement.tail.len;
    result.* = cursor;
    return ok;
}

export fn sqbyte_finalize(cursor: ?*Cursor) void {
    const known = cursor orelse return;
    known.statement.deinit();
    gpa.destroy(known);
}

export fn sqbyte_step(cursor: *Cursor) c_int {
    const has_row = cursor.statement.step() catch |err| return cursor.connection.report(err);
    return if (has_row) row_available else ok;
}

export fn sqbyte_reset(cursor: *Cursor) void {
    cursor.statement.reset();
}

// ---- パラメータ ----

export fn sqbyte_parameter_count(cursor: *const Cursor) c_int {
    return @intCast(cursor.statement.parameterCount());
}

export fn sqbyte_parameter_index(cursor: *const Cursor, name: [*:0]const u8) c_int {
    return @intCast(cursor.statement.parameterIndex(std.mem.span(name)) orelse 0);
}

export fn sqbyte_bind_null(cursor: *Cursor, index: c_int) c_int {
    return cursor.bind(index, .null);
}

export fn sqbyte_bind_int(cursor: *Cursor, index: c_int, number: i64) c_int {
    return cursor.bind(index, .{ .int = number });
}

export fn sqbyte_bind_real(cursor: *Cursor, index: c_int, number: f64) c_int {
    return cursor.bind(index, .fromReal(number));
}

export fn sqbyte_bind_text(cursor: *Cursor, index: c_int, text: [*]const u8, length: usize) c_int {
    return cursor.bind(index, .{ .text = text[0..length] });
}

export fn sqbyte_bind_blob(cursor: *Cursor, index: c_int, bytes: ?[*]const u8, length: usize) c_int {
    return cursor.bind(index, .{ .blob = if (bytes) |known| known[0..length] else "" });
}

// ---- 結果 ----

export fn sqbyte_column_count(cursor: *const Cursor) c_int {
    return @intCast(cursor.statement.columnCount());
}

export fn sqbyte_column_name(cursor: *const Cursor, index: c_int, length: *usize) ?[*]const u8 {
    const position = std.math.lossyCast(usize, index);
    length.* = 0;
    if (position >= cursor.statement.columnCount()) return null;
    const name = cursor.statement.columnName(position);
    length.* = name.len;
    return name.ptr;
}

export fn sqbyte_column_type(cursor: *const Cursor, index: c_int) c_int {
    return switch (cursor.column(index)) {
        .null => 0,
        .int => 1,
        .real => 2,
        .text => 3,
        .blob => 4,
    };
}

export fn sqbyte_column_int(cursor: *const Cursor, index: c_int) i64 {
    return value_module.toInt(cursor.column(index));
}

export fn sqbyte_column_real(cursor: *const Cursor, index: c_int) f64 {
    return value_module.toReal(cursor.column(index));
}

export fn sqbyte_column_bytes(cursor: *const Cursor, index: c_int, length: *usize) ?[*]const u8 {
    switch (cursor.column(index)) {
        .text, .blob => |bytes| {
            length.* = bytes.len;
            return bytes.ptr;
        },
        else => {
            length.* = 0;
            return null;
        },
    }
}

// ---- バイト列との変換 ----

export fn sqbyte_serialize(connection: *Connection, length: *usize) ?[*]u8 {
    length.* = 0;
    const bytes = connection.db.serialize(gpa) catch |err| {
        _ = connection.report(err);
        return null;
    };
    length.* = bytes.len;
    return bytes.ptr;
}

export fn sqbyte_deserialize(connection: *Connection, bytes: [*]const u8, length: usize) c_int {
    connection.db.deserialize(bytes[0..length]) catch |err| return connection.report(err);
    return ok;
}

export fn sqbyte_alloc(length: usize) ?[*]u8 {
    return (gpa.alloc(u8, length) catch return null).ptr;
}

export fn sqbyte_free(bytes: ?[*]u8, length: usize) void {
    if (bytes) |known| gpa.free(known[0..length]);
}
