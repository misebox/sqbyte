//! HTTP の処理。要求ごとに Host と、トークンかログインのセッションを確かめてから、ページか JSON API を返す
const std = @import("std");
const sqbyte = @import("sqbyte");
const api = @import("api.zig");
const auth = @import("auth.zig");
const catalog = @import("catalog.zig");
const edit = @import("edit.zig");
const erd = @import("erd.zig");
const json = @import("json.zig");
const start = @import("start.zig");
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
    /// ファイルがなく、作るかを画面で確かめている間は null。一度開いたら変わらない
    db: ?*sqbyte.Database,
    /// sqbyte の Database は 1 つのスレッドからしか使えない。db、fingerprint、version もこれで守る
    db_mutex: Io.Mutex = .init,
    /// 絶対パス
    path: []const u8,
    wal_path: []const u8,
    file_name: []const u8,
    /// login が null のときだけ使う
    token: [token_length]u8,
    hosts: HostCheck,
    /// --host で待ち受けるときのログイン。null ならトークンで確かめる
    login: ?*auth.Login = null,
    login_mutex: Io.Mutex = .init,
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
            self.handle(&request, stream.socket.address) catch return;
            if (!request.head.keep_alive) return;
        }
    }

    fn handle(self: *Server, request: *http.Server.Request, peer: Io.net.IpAddress) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // 別のサイトからの DNS リバインディングを断る
        const host = headerValue(request, "host") orelse "";
        if (!isAllowedHost(host, self.hosts)) return respondText(request, .forbidden, "Host is not allowed\n");
        const target = try arena.dupe(u8, request.head.target);
        const path, const query = splitTarget(target);
        if (std.mem.eql(u8, path, "/")) {
            const token = try queryParameter(arena, query, "token") orelse "";
            if (self.login == null and !self.hasToken(token)) return respondText(request, .forbidden, "Open the URL printed by sqbyte-web\n");
            return request.respond(self.page, .{ .extra_headers = &(common_headers ++ page_headers) });
        }
        if (!std.mem.startsWith(u8, path, "/api/")) return respondText(request, .not_found, "Not found\n");
        if (request.head.method != .GET and !auth.isSameOrigin(headerValue(request, "origin"), headerValue(request, "sec-fetch-site"), host)) {
            return respondError(request, .forbidden, "requests from other sites are not allowed");
        }
        // トークンは独自のヘッダーで受ける。別のサイトの fetch はヘッダーを付けると事前の確認が要り、このサーバーはそれに応じない
        if (self.login) |login| {
            if (std.mem.eql(u8, path, "/api/login")) return self.handleLogin(request, arena, login, peer);
            if (std.mem.eql(u8, path, "/api/session")) return self.handleSession(request, login);
            switch (self.checkSession(request, login)) {
                .allowed => {},
                .no_session => return respondError(request, .unauthorized, "not signed in"),
                .wrong_token => return respondError(request, .forbidden, "missing or wrong token"),
            }
            if (std.mem.eql(u8, path, "/api/logout")) return self.handleLogout(request, login);
        } else if (!self.hasToken(headerValue(request, token_header) orelse "")) return respondError(request, .forbidden, "missing or wrong token");
        if (std.mem.eql(u8, path, "/api/create")) return self.handleCreate(request);
        const db = try self.openedDatabase() orelse return self.respondMissing(request, arena);

        var body: Writer.Allocating = .init(arena);
        var rejection: edit.Rejection = .{};
        const result = self.route(arena, request, db, path, query, &body.writer, &rejection);
        const content_type = result catch |err| switch (err) {
            error.NotFound => return respondError(request, .not_found, "no such table"),
            error.BadRequest => return respondError(request, .bad_request, rejection.message),
            error.InvalidFilter => return respondError(request, .bad_request, "the filter must be one expression that only reads"),
            error.ReadOnly => return respondError(request, .forbidden, "the server is read-only"),
            error.MethodNotAllowed => return respondError(request, .method_not_allowed, "method not allowed"),
            error.OutOfMemory, error.WriteFailed, error.ReadFailed, error.HttpExpectationFailed, error.Canceled => |known| return known,
            else => |known| return respondError(request, .bad_request, db.errorMessage(known)),
        };
        var headers = common_headers ++ [_]http.Header{.{ .name = "content-type", .value = "" }};
        headers[headers.len - 1].value = content_type;
        return request.respond(body.written(), .{ .extra_headers = &headers });
    }

    /// POST /api/create。DB がまだないときだけ、ファイルを作って開く
    fn handleCreate(self: *Server, request: *http.Server.Request) !void {
        if (request.head.method != .POST) return respondError(request, .method_not_allowed, "method not allowed");
        const created = self.createDatabase() catch |err| switch (err) {
            error.AlreadyOpen => return respondError(request, .conflict, "the database is already open"),
            error.ReadOnly => return respondError(request, .forbidden, "the server is read-only"),
            error.OutOfMemory, error.Canceled => |known| return known,
            else => return respondError(request, .bad_request, start.createErrorMessage(err)),
        };
        const body = switch (created) {
            .created => "{\"opened\":\"created\"}",
            .existed => "{\"opened\":\"existed\"}",
        };
        return request.respond(body, .{ .extra_headers = &(common_headers ++ json_headers) });
    }

    /// POST /api/login。本文はパスワード。合えばセッションの Cookie を渡し、CSRF トークンを返す
    fn handleLogin(self: *Server, request: *http.Server.Request, arena: Allocator, login: *auth.Login, peer: Io.net.IpAddress) !void {
        if (request.head.method != .POST) return respondError(request, .method_not_allowed, "method not allowed");
        const password = readBody(arena, request, auth.max_password_length) catch |err| switch (err) {
            error.BadRequest => return respondError(request, .bad_request, "the password is too long"),
            else => |known| return known,
        };
        switch (try self.attemptLogin(login, auth.addressKey(peer), password)) {
            .locked_ms => |wait_ms| {
                var buffer: [16]u8 = undefined;
                const seconds = std.fmt.bufPrint(&buffer, "{d}", .{@divFloor(wait_ms + 999, 1000)}) catch unreachable;
                var headers = common_headers ++ json_headers ++ [_]http.Header{.{ .name = "retry-after", .value = "" }};
                headers[headers.len - 1].value = seconds;
                return request.respond("{\"error\":\"too many failed attempts\"}", .{ .status = .too_many_requests, .extra_headers = &headers });
            },
            .failures => |count| {
                log(self.io, "sqbyte-web: wrong password from {f} ({d} in a row)\n", .{ peer, count });
                return respondError(request, .unauthorized, "wrong password");
            },
            .session => |session| {
                var cookie_buffer: [128]u8 = undefined;
                const cookie = std.fmt.bufPrint(&cookie_buffer, "{s}={s}; " ++ cookie_attributes, .{ auth.cookie_name, &session.id }) catch unreachable;
                return respondCsrf(request, &session.csrf, cookie);
            },
        }
    }

    /// パスワードを確かめる。同じアドレスから並べて送っても待つ時間を飛ばせないように、確かめるのと数えるのを 1 つのロックの中で行う
    fn attemptLogin(self: *Server, login: *auth.Login, address: [16]u8, password: []const u8) !union(enum) { locked_ms: i64, failures: u32, session: auth.Session } {
        self.login_mutex.lock(self.io) catch return error.Canceled;
        defer self.login_mutex.unlock(self.io);
        const now = self.nowMs();
        const wait_ms = login.lockedFor(address, now);
        if (wait_ms > 0) return .{ .locked_ms = wait_ms };
        if (!login.passwordMatches(password)) return .{ .failures = login.recordFailure(address, now) };
        login.clearFailures(address);
        return .{ .session = try login.createSession(self.io, now) };
    }

    /// GET /api/session。Cookie のセッションが生きていれば、その CSRF トークンを返す。画面を開き直したときに使う
    fn handleSession(self: *Server, request: *http.Server.Request, login: *auth.Login) !void {
        if (request.head.method != .GET) return respondError(request, .method_not_allowed, "method not allowed");
        const id = auth.cookieValue(headerValue(request, "cookie") orelse "", auth.cookie_name) orelse "";
        self.login_mutex.lock(self.io) catch return error.Canceled;
        const csrf = if (login.findSession(id, self.nowMs())) |session| session.csrf else null;
        self.login_mutex.unlock(self.io);
        const known = csrf orelse return respondError(request, .unauthorized, "not signed in");
        return respondCsrf(request, &known, null);
    }

    /// POST /api/logout。セッションを終え、Cookie を消させる
    fn handleLogout(self: *Server, request: *http.Server.Request, login: *auth.Login) !void {
        if (request.head.method != .POST) return respondError(request, .method_not_allowed, "method not allowed");
        const id = auth.cookieValue(headerValue(request, "cookie") orelse "", auth.cookie_name) orelse "";
        self.login_mutex.lock(self.io) catch return error.Canceled;
        login.endSession(id);
        self.login_mutex.unlock(self.io);
        const headers = common_headers ++ json_headers ++ [_]http.Header{.{ .name = "set-cookie", .value = auth.cookie_name ++ "=; Max-Age=0; " ++ cookie_attributes }};
        return request.respond("{}", .{ .extra_headers = &headers });
    }

    fn checkSession(self: *Server, request: *http.Server.Request, login: *auth.Login) auth.Access {
        self.login_mutex.lock(self.io) catch return .no_session;
        defer self.login_mutex.unlock(self.io);
        return login.check(headerValue(request, "cookie"), headerValue(request, token_header), self.nowMs());
    }

    fn nowMs(self: *const Server) i64 {
        return Io.Clock.boot.now(self.io).toMilliseconds();
    }

    /// DB がまだないことを、ファイルの絶対パスと、作れないならその理由を付けて返す
    fn respondMissing(self: *Server, request: *http.Server.Request, arena: Allocator) !void {
        var body: Writer.Allocating = .init(arena);
        const w = &body.writer;
        try w.writeAll("{\"error\":\"no database yet\",\"missing\":{\"path\":");
        try json.writeString(w, self.path);
        try w.writeAll(",\"problem\":");
        if (start.directoryProblem(self.io, self.path)) |problem| try json.writeString(w, problem) else try w.writeAll("null");
        try w.writeAll("}}");
        return request.respond(body.written(), .{ .status = .conflict, .extra_headers = &(common_headers ++ json_headers) });
    }

    /// 開いている DB。まだなければ null
    fn openedDatabase(self: *Server) !?*sqbyte.Database {
        try self.lockDatabase();
        defer self.db_mutex.unlock(self.io);
        return self.db;
    }

    /// DB がまだなければ、path にファイルを作って開く。開いた DB は閉じずに使い続ける
    pub fn createDatabase(self: *Server) !start.Created {
        try self.lockDatabase();
        defer self.db_mutex.unlock(self.io);
        if (self.db != null) return error.AlreadyOpen;
        if (self.is_read_only) return error.ReadOnly;
        const db, const created = try start.create(self.gpa, self.io, self.path);
        self.db = db;
        self.fingerprint = watch.read(self.io, self.path, self.wal_path);
        return created;
    }

    /// 応答の本文を w に書き、その content-type を返す
    fn route(self: *Server, arena: Allocator, request: *http.Server.Request, db: *sqbyte.Database, path: []const u8, query: []const u8, w: *Writer, rejection: *edit.Rejection) ![]const u8 {
        const method = request.head.method;
        if (std.mem.eql(u8, path, "/api/sql")) {
            if (method != .POST) return error.MethodNotAllowed;
            const sql = try readBody(arena, request, max_sql_size);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            self.checkChanges();
            // 読むだけの文でも、終わってからのファイルの状態を自分の変更として受け入れる。ほかのプロセスの変更は、直前の checkChanges で数えてある
            defer self.acceptOwnChanges();
            try api.writeSql(arena, self.io, w, db, sql, self.is_read_only);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/edit")) {
            if (method != .POST) return error.MethodNotAllowed;
            const body = try readBody(arena, request, max_sql_size);
            try self.lockDatabase();
            defer self.db_mutex.unlock(self.io);
            self.checkChanges();
            defer self.acceptOwnChanges();
            try edit.writeEdit(arena, w, db, body, self.is_read_only, rejection);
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
            try transfer.writeImport(arena, w, db, options, body, rejection);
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
            try transfer.writeExport(arena, w, db, format, source, rejection);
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
            try api.writeTableList(arena, w, db);
            try w.writeByte(',');
            try catalog.writeObjects(w, db);
            try w.writeByte('}');
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/database")) {
            try catalog.writeDatabase(arena, w, db, fileSize(self.io, self.path), fileSize(self.io, self.wal_path));
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/index")) {
            try catalog.writeIndexDetails(w, db, try queryParameter(arena, query, "name") orelse return error.BadRequest);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/trigger")) {
            try catalog.writeTriggerDetails(w, db, try queryParameter(arena, query, "name") orelse return error.BadRequest);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/download")) {
            // 読み取りのトランザクションの中で全てのページを読むので、ほかのプロセスが書いている途中の状態は入らない
            const bytes = try db.serialize(arena);
            try w.writeAll(bytes);
            return bytes_type;
        }
        if (std.mem.eql(u8, path, "/api/erd")) {
            try erd.writeErd(arena, w, db);
            return json_type;
        }
        const table = try queryParameter(arena, query, "table") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/structure")) {
            try api.writeStructure(arena, w, db, table);
            return json_type;
        }
        const view: api.View = .{
            .sort = try queryParameter(arena, query, "sort"),
            .is_descending = try queryParameter(arena, query, "desc") != null,
            .filter = try queryParameter(arena, query, "where"),
        };
        if (std.mem.eql(u8, path, "/api/open")) {
            try api.writeOpen(arena, w, db, table, view);
            return json_type;
        }
        const key = try queryParameter(arena, query, "key") orelse return error.BadRequest;
        if (std.mem.eql(u8, path, "/api/block")) {
            try api.writeBlock(arena, w, db, table, key, view);
            return json_type;
        }
        if (std.mem.eql(u8, path, "/api/bytes")) {
            const column = try queryParameter(arena, query, "column") orelse return error.BadRequest;
            try api.writeValueBytes(arena, w, db, table, key, column);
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
/// TLS は扱わないので Secure は付けない。Max-Age を付けず、ブラウザーを閉じると消える
const cookie_attributes = "HttpOnly; SameSite=Strict; Path=/";

/// CSRF トークンを返す。cookie があれば Set-Cookie で渡す
fn respondCsrf(request: *http.Server.Request, csrf: *const auth.Secret, cookie: ?[]const u8) !void {
    var buffer: [128]u8 = undefined;
    const body = std.fmt.bufPrint(&buffer, "{{\"csrf\":\"{s}\"}}", .{csrf}) catch unreachable;
    var headers = common_headers ++ json_headers ++ [_]http.Header{.{ .name = "set-cookie", .value = "" }};
    headers[headers.len - 1].value = cookie orelse "";
    return request.respond(body, .{ .extra_headers = if (cookie == null) headers[0 .. headers.len - 1] else &headers });
}

fn log(io: Io, comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    // 位置を指定して書くと、ファイルに向けたときに前の行を上書きする
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    stderr.interface.print(format, args) catch {};
    stderr.interface.flush() catch {};
}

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

/// ファイルの大きさ。ファイルがなければ null
fn fileSize(io: Io, path: []const u8) ?u64 {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.size;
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

/// 通す Host。どれも待ち受けているポートを付けたものだけを通す
pub const HostCheck = struct {
    port: u16,
    names: []const []const u8 = &.{ "localhost", "127.0.0.1" },
    /// IP アドレスで書いた Host を全て通す。DNS リバインディングでは Host が攻撃者の名前になるので、IP アドレスなら通してよい
    allows_ip_literals: bool = false,
};

pub fn isAllowedHost(host: []const u8, check: HostCheck) bool {
    var buffer: [8]u8 = undefined;
    const port_text = std.fmt.bufPrint(&buffer, ":{d}", .{check.port}) catch unreachable;
    const name = if (std.mem.endsWith(u8, host, port_text))
        host[0 .. host.len - port_text.len]
    else if (check.port == 80)
        host
    else
        return false;
    if (check.allows_ip_literals and isIpLiteral(name)) return true;
    for (check.names) |allowed| {
        if (std.ascii.eqlIgnoreCase(name, allowed)) return true;
    }
    return false;
}

/// 192.0.2.1 か [2001:db8::1]
fn isIpLiteral(name: []const u8) bool {
    if (name.len > 2 and name[0] == '[' and name[name.len - 1] == ']') {
        _ = Io.net.IpAddress.parseIp6(name[1 .. name.len - 1], 0) catch return false;
        return true;
    }
    _ = Io.net.IpAddress.parseIp4(name, 0) catch return false;
    return true;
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

test "Host は既定では localhost か 127.0.0.1 と、待ち受けているポートだけ" {
    try testing.expect(isAllowedHost("127.0.0.1:8080", .{ .port = 8080 }));
    try testing.expect(isAllowedHost("LocalHost:8080", .{ .port = 8080 }));
    try testing.expect(isAllowedHost("localhost", .{ .port = 80 }));
    try testing.expect(!isAllowedHost("localhost", .{ .port = 8080 }));
    try testing.expect(!isAllowedHost("localhost:8081", .{ .port = 8080 }));
    try testing.expect(!isAllowedHost("evil.example.com:8080", .{ .port = 8080 }));
    try testing.expect(!isAllowedHost("127.0.0.1.example.com:8080", .{ .port = 8080 }));
    try testing.expect(!isAllowedHost("192.0.2.1:8080", .{ .port = 8080 }));
    try testing.expect(!isAllowedHost("", .{ .port = 8080 }));
}

test "--host のときは、IP アドレスの Host と --allow-host の名前を通す" {
    const check: HostCheck = .{ .port = 8080, .names = &.{ "localhost", "db.example" }, .allows_ip_literals = true };
    try testing.expect(isAllowedHost("192.0.2.1:8080", check));
    try testing.expect(isAllowedHost("[2001:db8::1]:8080", check));
    try testing.expect(isAllowedHost("DB.example:8080", check));
    try testing.expect(isAllowedHost("localhost:8080", check));
    try testing.expect(!isAllowedHost("192.0.2.1:8081", check));
    try testing.expect(!isAllowedHost("evil.example:8080", check));
    try testing.expect(!isAllowedHost("192.0.2.1.evil.example:8080", check));
    try testing.expect(!isAllowedHost("[evil]:8080", check));
    try testing.expect(!isAllowedHost("db.example", check));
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

test "DB がない間は作れる。作ったら開き、2 度目は作り直さない" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const io = testing.io;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try directory.dir.realPath(io, &buffer)];
    const path = try std.fs.path.join(testing.allocator, &.{ base, "new.db" });
    defer testing.allocator.free(path);
    const wal_path = try std.mem.concat(testing.allocator, u8, &.{ path, "-wal" });
    defer testing.allocator.free(wal_path);
    var server: Server = .{
        .gpa = testing.allocator,
        .io = io,
        .db = try start.open(testing.allocator, io, path, false),
        .path = path,
        .wal_path = wal_path,
        .file_name = "new.db",
        .token = try makeToken(io),
        .hosts = .{ .port = 8080 },
        .is_read_only = false,
        .page = "",
    };
    try testing.expectEqual(null, try server.openedDatabase());
    try testing.expectError(error.FileNotFound, directory.dir.access(io, "new.db", .{}));

    try testing.expectEqual(.created, try server.createDatabase());
    const db = (try server.openedDatabase()).?;
    defer db.close();
    try db.exec("CREATE TABLE t(x)");
    try testing.expectError(error.AlreadyOpen, server.createDatabase());
    try testing.expect(db == (try server.openedDatabase()).?);
    const statement = try db.prepare("SELECT count(*) FROM sqlite_schema");
    defer statement.deinit();
    try testing.expect(try statement.step());
    try testing.expectEqual(sqbyte.Value{ .int = 1 }, statement.column(0));
}

test {
    _ = api;
    _ = auth;
    _ = catalog;
    _ = edit;
    _ = erd;
    _ = json;
    _ = start;
    _ = transfer;
    _ = watch;
}
