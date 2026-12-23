const std = @import("std");
const builtin = @import("builtin");
const sqbyte = @import("sqbyte");
const page = @import("page");
const auth = @import("auth.zig");
const Server = @import("server.zig").Server;
const makeToken = @import("server.zig").makeToken;
const start = @import("start.zig");
const watch = @import("watch.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\usage: sqbyte-web FILE [--port N] [--read-only] [--host ADDRESS [--allow-host NAME]...]
    \\Serves FILE to a browser on 127.0.0.1. The default port is 8080; 0 picks a free port.
    \\If FILE does not exist, the page asks whether to create it.
    \\--host listens on ADDRESS (an IP address such as 0.0.0.0) and asks for a password
    \\on the page. The password comes from SQBYTE_WEB_PASSWORD, or is asked on the terminal.
    \\--allow-host lets the page be opened by NAME as well as by IP address.
    \\
;
const password_variable = "SQBYTE_WEB_PASSWORD";

const Options = struct {
    path: []const u8,
    port: u16 = 8080,
    is_read_only: bool = false,
    host: ?[]const u8 = null,
    allowed_names: []const []const u8 = &.{},
};

fn parseArguments(arena: Allocator, arguments: []const [:0]const u8) !?Options {
    var path: ?[]const u8 = null;
    var options: Options = .{ .path = "" };
    var allowed_names: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < arguments.len) : (i += 1) {
        const argument = arguments[i];
        if (std.mem.eql(u8, argument, "--read-only")) {
            options.is_read_only = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--port") or std.mem.eql(u8, argument, "--host") or std.mem.eql(u8, argument, "--allow-host")) {
            i += 1;
            if (i == arguments.len) return null;
            const value = arguments[i];
            if (std.mem.eql(u8, argument, "--port")) {
                options.port = std.fmt.parseInt(u16, value, 10) catch return null;
            } else if (std.mem.eql(u8, argument, "--host")) {
                options.host = value;
            } else {
                if (value.len == 0 or std.mem.findAny(u8, value, ":/[]") != null) return null;
                try allowed_names.append(arena, value);
            }
            continue;
        }
        if ((argument.len > 1 and argument[0] == '-') or path != null) return null;
        path = argument;
    }
    if (options.host == null and allowed_names.items.len > 0) return null;
    options.path = path orelse return null;
    options.allowed_names = allowed_names.items;
    return options;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        print(init.io, "sqbyte-web: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn print(io: Io, comptime format: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    // 位置を指定して書くと、ファイルに向けたときに前の行を上書きする
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    stderr.interface.print(format, args) catch {};
    stderr.interface.flush() catch {};
}

/// SQBYTE_WEB_PASSWORD か、端末で入力を表示せずに聞いたパスワード。どちらもなければ null
fn readPassword(init: std.process.Init) !?[]const u8 {
    if (init.environ_map.get(password_variable)) |password| return password;
    if (builtin.os.tag == .windows) return null;
    const io = init.io;
    const stdin = Io.File.stdin();
    if (!try stdin.isTty(io)) return null;
    const original = try std.posix.tcgetattr(stdin.handle);
    var silent = original;
    silent.lflag.ECHO = false;
    try std.posix.tcsetattr(stdin.handle, .FLUSH, silent);
    defer {
        std.posix.tcsetattr(stdin.handle, .FLUSH, original) catch {};
        print(io, "\n", .{});
    }
    print(io, "Password for sqbyte-web: ", .{});
    const buffer = try init.arena.allocator().alloc(u8, auth.max_password_length + 2);
    var reader = stdin.reader(io, buffer);
    const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.PasswordTooLong,
        else => |known| return known,
    } orelse return null;
    return std.mem.trimEnd(u8, line, "\r");
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const words = try init.minimal.args.toSlice(arena);
    if (words.len == 2 and std.mem.eql(u8, words[1], "--version")) {
        print(io, "{s}\n", .{sqbyte.version});
        return 0;
    }
    const options = try parseArguments(arena, words) orelse {
        print(io, usage, .{});
        return 2;
    };
    const address = Io.net.IpAddress.parse(options.host orelse "127.0.0.1", options.port) catch {
        print(io, "sqbyte-web: --host needs an IP address, such as 0.0.0.0 or 192.168.1.10\n", .{});
        return 2;
    };
    var login: ?auth.Login = null;
    if (options.host != null) {
        const password = try readPassword(init) orelse {
            print(io, "sqbyte-web: --host needs a password. Set {s}, or start sqbyte-web on a terminal to type it.\n", .{password_variable});
            return 1;
        };
        if (password.len < auth.min_password_length or password.len > auth.max_password_length) {
            print(io, "sqbyte-web: the password needs {d} to {d} characters.\n", .{ auth.min_password_length, auth.max_password_length });
            return 1;
        }
        login = .init(password);
    }

    const path = try std.fs.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(io, arena), options.path });
    const db = start.open(init.gpa, io, path, options.is_read_only) catch |err| switch (err) {
        error.MissingFile => {
            print(io, "sqbyte-web: {s} does not exist. It cannot be created with --read-only.\n", .{path});
            return 1;
        },
        else => {
            print(io, "sqbyte-web: cannot open {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        },
    };

    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var server: Server = .{
        .gpa = init.gpa,
        .io = io,
        .db = db,
        .path = path,
        .wal_path = try std.mem.concat(arena, u8, &.{ path, "-wal" }),
        .file_name = std.fs.path.basename(path),
        .token = try makeToken(io),
        .hosts = if (login == null)
            .{ .port = port }
        else
            .{ .port = port, .names = try std.mem.concat(arena, []const u8, &.{ &.{"localhost"}, options.allowed_names }), .allows_ip_literals = true },
        .login = if (login) |*known| known else null,
        .is_read_only = options.is_read_only,
        .page = page.html,
    };
    defer if (server.db) |opened| opened.close();
    server.fingerprint = watch.read(io, server.path, server.wal_path);
    if (db == null) print(io, "sqbyte-web: {s} does not exist. Open the URL to create it.\n", .{path});
    const mode = if (options.is_read_only) " (read-only)" else "";
    var buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    if (login == null) {
        try stdout.interface.print("sqbyte-web{s}: http://127.0.0.1:{d}/?token={s}\n", .{ mode, port, &server.token });
    } else {
        try stdout.interface.print("sqbyte-web{s}: http://{f}/ (sign in with the password)\n", .{ mode, listener.socket.address });
        if (isUnspecified(address)) print(io, "sqbyte-web: listening on all addresses. Open the page with an IP address of this machine, or a name given with --allow-host.\n", .{});
        print(io, "sqbyte-web: warning: this is plain HTTP. The password and the data travel unencrypted. Use it only on a network you trust, or behind a TLS proxy.\n", .{});
    }
    try stdout.interface.flush();

    var connections: Io.Group = .init;
    defer connections.cancel(io);
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => |known| return known,
        };
        connections.concurrent(io, Server.serveConnection, .{ &server, stream }) catch stream.close(io);
    }
}

/// 0.0.0.0 か ::
fn isUnspecified(address: Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| std.mem.allEqual(u8, &ip4.bytes, 0),
        .ip6 => |ip6| std.mem.allEqual(u8, &ip6.bytes, 0),
    };
}
