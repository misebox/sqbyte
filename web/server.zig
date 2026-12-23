//! HTTP の処理。要求ごとに Host とトークンを確かめてから、ページか JSON API を返す
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const edit = @import("edit.zig");
const erd = @import("erd.zig");
const json = @import("json.zig");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;

pub const token_length = 32;
pub const token_header = "x-sqbyte-token";
const max_sql_size = 1 << 20;

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    db: *sqbyte.Database,
    /// sqbyte の Database は 1 つのスレッドからしか使えない
    db_mutex: Io.Mutex = .init,
    file_name: []const u8,
    token: [token_length]u8,
    port: u16,
    is_read_only: bool,
    page: []const u8,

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
        result catch |err| switch (err) {
            error.NotFound => return respondError(request, .not_found, "no such table"),
            error.BadRequest => return respondError(request, .bad_request, rejection.message),
            error.InvalidFilter => return respondError(request, .bad_request, "the filter must be one expression that only reads"),
            error.ReadOnly => return respondError(request, .forbidden, "the server is read-only"),
            error.MethodNotAllowed => return respondError(request, .method_not_allowed, "method not allowed"),
            error.OutOfMemory, error.WriteFailed, error.ReadFailed, error.HttpExpectationFailed, error.Canceled => |known| return known,
            else => |known| return respondError(request, .bad_request, self.db.errorMessage(known)),
        };
        const headers = if (std.mem.eql(u8, path, "/api/bytes")) &(common_headers ++ bytes_headers) else &(common_headers ++ json_headers);
        return request.respond(body.written(), .{ .extra_headers = headers });
    }

    fn route(self: *Server, arena: Allocator, request: *http.Server.Request, path: []const u8, query: []const u8, w: *Writer, rejection: *edit.Rejection) !void {
        const method = request.head.method;
        if (std.mem.eql(u8, path, "/api/sql")) {
            if (method != .POST) return error.MethodNotAllowed;
            const sql = try readBody(arena, request);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            return api.writeSql(arena, self.io, w, self.db, sql, self.is_read_only);
        }
        if (std.mem.eql(u8, path, "/api/edit")) {
            if (method != .POST) return error.MethodNotAllowed;
            const body = try readBody(arena, request);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            return edit.writeEdit(arena, w, self.db, body, self.is_read_only, rejection);
        }
        if (method != .GET) return error.MethodNotAllowed;
        try self.lockDatabase();
        defer self.db_mutex.unlock(self.io);
        if (std.mem.eql(u8, path, "/api/tables")) {
            try w.writeAll("{\"file\":");
            try json.writeString(w, self.file_name);
            try w.print(",\"readOnly\":{},\"tables\":", .{self.is_read_only});
            try api.writeTableList(w, self.db);
            return w.writeByte('}');
        }
        if (std.mem.eql(u8, path, "/api/erd")) return erd.writeErd(arena, w, self.db);
        const table = try queryParameter(arena, query, "table") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/structure")) return api.writeStructure(arena, w, self.db, table);
        const view: api.View = .{
            .sort = try queryParameter(arena, query, "sort"),
            .is_descending = try queryParameter(arena, query, "desc") != null,
            .filter = try queryParameter(arena, query, "where"),
        };
        if (std.mem.eql(u8, path, "/api/open")) return api.writeOpen(arena, w, self.db, table, view);
        const key = try queryParameter(arena, query, "key") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/block")) return api.writeBlock(arena, w, self.db, table, key, view);
        if (std.mem.eql(u8, path, "/api/bytes")) {
            const column = try queryParameter(arena, query, "column") orelse return error.BadRequest;
            return api.writeValueBytes(arena, w, self.db, table, key, column);
        }
        return error.NotFound;
    }

    fn lockDatabase(self: *Server) !void {
        self.db_mutex.lock(self.io) catch return error.Canceled;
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
const json_headers = [_]http.Header{
    .{ .name = "content-type", .value = "application/json" },
};
const bytes_headers = [_]http.Header{
    .{ .name = "content-type", .value = "application/octet-stream" },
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

fn readBody(arena: Allocator, request: *http.Server.Request) ![]const u8 {
    if ((request.head.content_length orelse 0) > max_sql_size) return error.BadRequest;
    var buffer: [4096]u8 = undefined;
    const reader = try request.readerExpectContinue(&buffer);
    return reader.allocRemaining(arena, .limited(max_sql_size)) catch |err| switch (err) {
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
}
