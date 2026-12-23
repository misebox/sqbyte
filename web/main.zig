const std = @import("std");
const sqbyte = @import("sqbyte");
const page = @import("page");
const Server = @import("server.zig").Server;
const makeToken = @import("server.zig").makeToken;
const start = @import("start.zig");
const watch = @import("watch.zig");
const Io = std.Io;

const usage =
    \\usage: sqbyte-web FILE [--port N] [--read-only]
    \\Serves FILE to a browser on 127.0.0.1. The default port is 8080; 0 picks a free port.
    \\If FILE does not exist, the page asks whether to create it.
    \\
;

const Options = struct {
    path: []const u8,
    port: u16 = 8080,
    is_read_only: bool = false,
};

fn parseArguments(arguments: []const [:0]const u8) ?Options {
    var path: ?[]const u8 = null;
    var options: Options = .{ .path = "" };
    var i: usize = 1;
    while (i < arguments.len) : (i += 1) {
        const argument = arguments[i];
        if (std.mem.eql(u8, argument, "--read-only")) {
            options.is_read_only = true;
        } else if (std.mem.eql(u8, argument, "--port")) {
            i += 1;
            if (i == arguments.len) return null;
            options.port = std.fmt.parseInt(u16, arguments[i], 10) catch return null;
        } else if ((argument.len > 1 and argument[0] == '-') or path != null) {
            return null;
        } else path = argument;
    }
    options.path = path orelse return null;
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
    var stderr = Io.File.stderr().writer(io, &buffer);
    stderr.interface.print(format, args) catch {};
    stderr.interface.flush() catch {};
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const words = try init.minimal.args.toSlice(init.arena.allocator());
    if (words.len == 2 and std.mem.eql(u8, words[1], "--version")) {
        print(io, "{s}\n", .{sqbyte.version});
        return 0;
    }
    const options = parseArguments(words) orelse {
        print(io, usage, .{});
        return 2;
    };
    const arena = init.arena.allocator();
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

    const address = try Io.net.IpAddress.parseIp4("127.0.0.1", options.port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var server: Server = .{
        .gpa = init.gpa,
        .io = io,
        .db = db,
        .path = path,
        .wal_path = try std.mem.concat(arena, u8, &.{ path, "-wal" }),
        .file_name = std.fs.path.basename(path),
        .token = try makeToken(io),
        .port = listener.socket.address.getPort(),
        .is_read_only = options.is_read_only,
        .page = page.html,
    };
    defer if (server.db) |opened| opened.close();
    server.fingerprint = watch.read(io, server.path, server.wal_path);
    if (db == null) print(io, "sqbyte-web: {s} does not exist. Open the URL to create it.\n", .{path});
    var buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("sqbyte-web{s}: http://127.0.0.1:{d}/?token={s}\n", .{ if (options.is_read_only) " (read-only)" else "", server.port, &server.token });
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
