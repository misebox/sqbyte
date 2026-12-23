//! HTTP の処理。要求ごとに Host とトークンを確かめてから、ページか JSON API を返す
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const edit = @import("edit.zig");
const erd = @import("erd.zig");
const json = @import("json.zig");
const transfer = @import("transfer.zig");
const watch = @import("watch.zig");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;

pub const token_length = 32;
pub const token_header = "x-sqbyte-token";
const max_sql_size = 1 << 20;
const max_import_size = 64 << 20;
/// /api/changes は、DB が変わるか、この時間がたつまで待つ
const change_wait_ms = 20_000;
const change_check_interval_ms = 250;

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    db: *sqbyte.Database,
    /// sqbyte の Database は 1 つのスレッドからしか使えない。fingerprint と version もこれで守る
    db_mutex: Io.Mutex = .init,
    path: []const u8,
    wal_path: []const u8,
    file_name: []const u8,
    token: [token_length]u8,
    port: u16,
    is_read_only: bool,
    page: []const u8,
    /// 最後に見た DB ファイルの状態
    fingerprint: watch.Fingerprint = .{},
    /// ほかのプロセスが DB を変えたのを見つけるたびに増える
    version: u64 = 0,

    pub fn serveConnection(self: *Server, stream: Io.net.Stream) void {
        defer stream.close(self.io);
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buffer);
        var writer = stream.writer(self.io, &write_buffer);
        var connection: http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = connection.receiveHead() catch return;
            self.handle(&request) catch return;
            if (!request.head.keep_alive) return;
        }
    }

    fn handle(self: *Server, request: *http.Server.Request) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // 別のサイトからの DNS リバインディングを断る
        if (!isAllowedHost(headerValue(request, "host") orelse "", self.port)) return respondText(request, .forbidden, "Host is not allowed\n");
        const target = try arena.dupe(u8, request.head.target);
        const path, const query = splitTarget(target);
        if (std.mem.eql(u8, path, "/")) {
            const token = try queryParameter(arena, query, "token") orelse "";
            if (!self.hasToken(token)) return respondText(request, .forbidden, "Open the URL printed by sqbyte-web\n");
            return request.respond(self.page, .{ .extra_headers = &(common_headers ++ page_headers) });
        }
        if (!std.mem.startsWith(u8, path, "/api/")) return respondText(request, .not_found, "Not found\n");
        // トークンは独自のヘッダーで受ける。別のサイトの fetch はヘッダーを付けると事前の確認が要り、このサーバーはそれに応じない
        if (!self.hasToken(headerValue(request, token_header) orelse "")) return respondError(request, .forbidden, "missing or wrong token");

        var body: Writer.Allocating = .init(arena);
        var rejection: edit.Rejection = .{};
        const result = self.route(arena, request, path, query, &body.writer, &rejection);
        const content_type = result catch |err| switch (err) {
            error.NotFound => return respondError(request, .not_found, "no such table"),
            error.BadRequest => return respondError(request, .bad_request, rejection.message),
            error.InvalidFilter => return respondError(request, .bad_request, "the filter must be one expression that only reads"),
            error.ReadOnly => return respondError(request, .forbidden, "the server is read-only"),
            error.MethodNotAllowed => return respondError(request, .method_not_allowed, "method not allowed"),
            error.OutOfMemory, error.WriteFailed, error.ReadFailed, error.HttpExpectationFailed, error.Canceled => |known| return known,
            else => |known| return respondError(request, .bad_request, self.db.errorMessage(known)),
        };
        var headers = common_headers ++ [_]http.Header{.{ .name = "content-type", .value = "" }};
        headers[headers.len - 1].value = content_type;
        return request.respond(body.written(), .{ .extra_headers = &headers });
    }

    /// 応答の本文を w に書き、その content-type を返す
    fn route(self: *Server, arena: Allocator, request: *http.Server.Request, path: []const u8, query: []const u8, w: *Writer, rejection: *edit.Rejection) ![]const u8 {
        const method = request.head.method;
        if (std.mem.eql(u8, path, "/api/sql")) {
            if (method != .POST) return error.MethodNotAllowed;
            const sql = try readBody(arena, request, max_sql_size);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            self.checkChanges();
            // 読むだけの文でも、終わってからのファイルの状態を自分の変更として受け入れる。ほかのプロセスの変更は、直前の checkChanges で数えてある
            defer self.acceptOwnChanges();
            try api.writeSql(arena, self.io, w, self.db, sql, self.is_read_only);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/edit")) {
            if (method != .POST) return error.MethodNotAllowed;
            const body = try readBody(arena, request, max_sql_size);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            self.checkChanges();
            defer self.acceptOwnChanges();
            try edit.writeEdit(arena, w, self.db, body, self.is_read_only, rejection);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/import")) {
            if (method != .POST) return error.MethodNotAllowed;
            if (self.is_read_only) return error.ReadOnly;
            const format = std.meta.stringToEnum(@FieldType(transfer.ImportOptions, "format"), try queryParameter(arena, query, "format") orelse "") orelse return error.BadRequest;
            const options: transfer.ImportOptions = .{
                .table = try queryParameter(arena, query, "table") orelse return error.BadRequest,
                .format = format,
                .create = try queryParameter(arena, query, "create") != null,
                .header = try queryParameter(arena, query, "header") != null,
                .map = try queryParameter(arena, query, "map") orelse return error.BadRequest,
            };
            const body = try readBody(arena, request, max_import_size);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            self.checkChanges();
            defer self.acceptOwnChanges();
            try transfer.writeImport(arena, w, self.db, options, body, rejection);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/export")) {
            const format = std.meta.stringToEnum(transfer.Format, try queryParameter(arena, query, "format") orelse "") orelse return error.BadRequest;
            const source: transfer.Source = switch (method) {
                .POST => .{ .query = try readBody(arena, request, max_sql_size) },
                .GET => .{ .table = try queryParameter(arena, query, "table") orelse return error.BadRequest },
                else => return error.MethodNotAllowed,
            };
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            try transfer.writeExport(arena, w, self.db, format, source, rejection);
            return switch (format) {
                .csv => "text/csv; charset=utf-8",
                .json => json_type,
                .sql => "application/sql; charset=utf-8",
            };
        }
        if (method != .GET) return error.MethodNotAllowed;
        if (std.mem.eql(u8, path, "/api/changes")) {
            const since = std.fmt.parseInt(u64, try queryParameter(arena, query, "since") orelse "", 10) catch return error.BadRequest;
            try w.print("{{\"version\":{d}}}", .{try self.waitForChange(since)});
            return json_type;
        }
        try self.lockDatabase();
        defer self.db_mutex.unlock(self.io);
        if (std.mem.eql(u8, path, "/api/tables")) {
            self.checkChanges();
            try w.writeAll("{\"file\":");
            try json.writeString(w, self.file_name);
            try w.print(",\"readOnly\":{},\"version\":{d},\"tables\":", .{ self.is_read_only, self.version });
            try api.writeTableList(arena, w, self.db);
            try w.writeByte('}');
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/download")) {
            // 読み取りのトランザクションの中で全てのページを読むので、ほかのプロセスが書いている途中の状態は入らない
            const bytes = try self.db.serialize(arena);
            try w.writeAll(bytes);
            return bytes_type;
        }
        if (std.mem.eql(u8, path, "/api/erd")) {
            try erd.writeErd(arena, w, self.db);
            return json_type;
        }
        const table = try queryParameter(arena, query, "table") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/structure")) {
            try api.writeStructure(arena, w, self.db, table);
            return json_type;
        }
        const view: api.View = .{
            .sort = try queryParameter(arena, query, "sort"),
            .is_descending = try queryParameter(arena, query, "desc") != null,
            .filter = try queryParameter(arena, query, "where"),
        };
        if (std.mem.eql(u8, path, "/api/open")) {
            try api.writeOpen(arena, w, self.db, table, view);
            return json_type;
        }
        const key = try queryParameter(arena, query, "key") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/block")) {
            try api.writeBlock(arena, w, self.db, table, key, view);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/bytes")) {
            const column = try queryParameter(arena, query, "column") orelse return error.BadRequest;
            try api.writeValueBytes(arena, w, self.db, table, key, column);
            return bytes_type;
        }
        return error.NotFound;
    }

    fn lockDatabase(self: *Server) !void {
        self.db_mutex.lock(self.io) catch return error.Canceled;
    }

    /// DB ファイルの状態が最後に見たときと違えば、ほかのプロセスが変えたとして version を進める。db_mutex を持って呼ぶ
    fn checkChanges(self: *Server) void {
        const current = watch.read(self.io, self.path, self.wal_path);
        if (current.eql(self.fingerprint)) return;
        self.fingerprint = current;
        self.version += 1;
    }

    /// 自分が書いた後のファイルの状態を、version を進めずに覚える。db_mutex を持って呼ぶ
    fn acceptOwnChanges(self: *Server) void {
        self.fingerprint = watch.read(self.io, self.path, self.wal_path);
    }

    /// version が since と違うか、change_wait_ms がたつまで待って、version を返す
    fn waitForChange(self: *Server, since: u64) !u64 {
        var waited: u32 = 0;
        while (true) : (waited += change_check_interval_ms) {
            {
                try self.lockDatabase();
                defer self.db_mutex.unlock(self.io);
                self.checkChanges();
                if (self.version != since or waited >= change_wait_ms) return self.version;
            }
            self.io.sleep(.fromMilliseconds(change_check_interval_ms), .awake) catch return error.Canceled;
        }
    }

    fn hasToken(self: *const Server, given: []const u8) bool {
        return tokensMatch(&self.token, given);
    }
};

const common_headers = [_]http.Header{
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
};
const page_headers = [_]http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
    // スクリプトと CSS はページに埋め込んであり、外のものは読まない。
    // 'wasm-unsafe-eval' は、ページに埋め込んだ rusterd の WASM をコンパイルするため。JS の eval は許さない
    .{ .name = "content-security-policy", .value = "default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'" },
};
const json_type = "application/json";
const bytes_type = "application/octet-stream";
const json_headers = [_]http.Header{
    .{ .name = "content-type", .value = json_type },
};

fn respondText(request: *http.Server.Request, status: http.Status, text: []const u8) !void {
    return request.respond(text, .{ .status = status, .extra_headers = &(common_headers ++ [_]http.Header{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }}) });
}

fn respondError(request: *http.Server.Request, status: http.Status, message: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    w.writeAll("{\"error\":") catch {};
    json.writeString(&w, message[0..@min(message.len, 900)]) catch {};
    w.writeByte('}') catch {};
    return request.respond(w.buffered(), .{ .status = status, .extra_headers = &(common_headers ++ json_headers) });
}

fn readBody(arena: Allocator, request: *http.Server.Request, limit: usize) ![]const u8 {
    if ((request.head.content_length orelse 0) > limit) return error.BadRequest;
    var buffer: [4096]u8 = undefined;
    const reader = try request.readerExpectContinue(&buffer);
    return reader.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.BadRequest,
        else => |known| known,
    };
}

fn headerValue(request: *const http.Server.Request, name: []const u8) ?[]const u8 {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn splitTarget(target: []const u8) struct { []const u8, []const u8 } {
    const mark = std.mem.findScalar(u8, target, '?') orelse return .{ target, "" };
    return .{ target[0..mark], target[mark + 1 ..] };
}

/// URL の query の値を、% と + を戻して返す
fn queryParameter(arena: Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        const value = try arena.dupe(u8, pair[equals + 1 ..]);
        std.mem.replaceScalar(u8, value, '+', ' ');
        return std.Uri.percentDecodeInPlace(value);
    }
    return null;
}

/// localhost か 127.0.0.1 に、待ち受けているポートを付けた Host だけを通す
pub fn isAllowedHost(host: []const u8, port: u16) bool {
    var buffer: [8]u8 = undefined;
    const port_text = std.fmt.bufPrint(&buffer, ":{d}", .{port}) catch unreachable;
    const name = if (std.mem.endsWith(u8, host, port_text))
        host[0 .. host.len - port_text.len]
    else if (port == 80)
        host
    else
        return false;
    return std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.eql(u8, name, "127.0.0.1");
}

/// 一致しない位置によって時間が変わらないように比べる
pub fn tokensMatch(expected: *const [token_length]u8, given: []const u8) bool {
    if (given.len != token_length) return false;
    var difference: u8 = 0;
    for (expected, given) |a, b| difference |= a ^ b;
    return difference == 0;
}

pub fn makeToken(io: Io) ![token_length]u8 {
    var bytes: [token_length / 2]u8 = undefined;
    try io.randomSecure(&bytes);
    var token: [token_length]u8 = undefined;
    _ = std.fmt.bufPrint(&token, "{x}", .{&bytes}) catch unreachable;
    return token;
}

const testing = std.testing;

test "Host は localhost か 127.0.0.1 と、待ち受けているポートだけ" {
    try testing.expect(isAllowedHost("127.0.0.1:8080", 8080));
    try testing.expect(isAllowedHost("LocalHost:8080", 8080));
    try testing.expect(isAllowedHost("localhost", 80));
    try testing.expect(!isAllowedHost("localhost", 8080));
    try testing.expect(!isAllowedHost("localhost:8081", 8080));
    try testing.expect(!isAllowedHost("evil.example.com:8080", 8080));
    try testing.expect(!isAllowedHost("127.0.0.1.example.com:8080", 8080));
    try testing.expect(!isAllowedHost("", 8080));
}

test "トークンは長さと全ての文字が一致したときだけ通す" {
    const token = try makeToken(testing.io);
    try testing.expect(tokensMatch(&token, &token));
    try testing.expect(!tokensMatch(&token, token[0 .. token_length - 1]));
    try testing.expect(!tokensMatch(&token, ""));
    var other = token;
    other[token_length - 1] +%= 1;
    try testing.expect(!tokensMatch(&token, &other));
    try testing.expect(!std.mem.eql(u8, &token, &(try makeToken(testing.io))));
}

test "query の値を戻す" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("a b\"c", (try queryParameter(arena, "x=1&table=a+b%22c", "table")).?);
    try testing.expectEqual(null, try queryParameter(arena, "tables=1", "table"));
}

test {
    _ = api;
    _ = edit;
    _ = erd;
    _ = json;
    _ = transfer;
    _ = watch;
}
