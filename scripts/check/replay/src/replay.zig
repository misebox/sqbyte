//! SQL ファイルを sqbyte で実行する。期待値のファイルを渡すと比較する
//! 使い方: replay FILE.sql [FILE.expected]
const std = @import("std");
const sqbyte = @import("sqbyte");
const Allocator = std.mem.Allocator;

const separator = "--==";

const Replay = struct {
    gpa: Allocator,
    output: std.ArrayList(u8) = .empty,
    trace: bool = false,

    fn print(self: *Replay, comptime format: []const u8, args: anytype) !void {
        try self.output.print(self.gpa, format, args);
    }

    fn escaped(self: *Replay, text: []const u8) !void {
        for (text) |byte| {
            if (byte == '\n') try self.output.appendSlice(self.gpa, "\\n") else try self.output.append(self.gpa, byte);
        }
    }

    fn fail(self: *Replay, db: *sqbyte.Database, err: sqbyte.Error) !void {
        try self.print("Error: ", .{});
        try self.escaped(db.errorMessage(err));
        try self.print("\n", .{});
    }

    fn column(self: *Replay, value: sqbyte.Value) !void {
        var buffer: [40]u8 = undefined;
        switch (value) {
            .null => try self.print("NULL", .{}),
            .blob => |bytes| try self.print("x'{x}'", .{bytes}),
            .text => |text| try self.escaped(text),
            else => try self.print("{s}", .{sqbyte.formatNumber(&buffer, value)}),
        }
    }

    fn runBlock(self: *Replay, db: *sqbyte.Database, sql: []const u8) !void {
        var rest = sql;
        while (rest.len > 0) {
            const statement = db.prepare(rest) catch |err| return self.fail(db, err);
            defer statement.deinit();
            rest = statement.tail;
            while (statement.step() catch |err| return self.fail(db, err)) {
                for (0..statement.columnCount()) |i| {
                    if (i > 0) try self.print("|", .{});
                    try self.column(statement.column(i));
                }
                try self.print("\n", .{});
            }
        }
    }

    fn runFile(self: *Replay, sql: []const u8) !void {
        var db = try sqbyte.Database.open(self.gpa, ":memory:", .{});
        defer db.close();
        db.enforces_foreign_keys = false;
        var number: usize = 1;
        var rest: ?[]const u8 = sql;
        while (rest) |text| : (number += 1) {
            const end = if (std.mem.startsWith(u8, text, separator)) 0 else if (std.mem.find(u8, text, "\n" ++ separator)) |position| position + 1 else text.len;
            const block = std.mem.trimEnd(u8, text[0..end], "\n");
            const marker = text[end..];
            rest = if (std.mem.findScalar(u8, marker, '\n')) |line_end| marker[line_end + 1 ..] else null;
            if (block.len > 0) {
                if (self.trace) std.debug.print("{d} ", .{number});
                try self.print("# {d}\n", .{number});
                try self.runBlock(db, block);
            }
            if (std.mem.startsWith(u8, marker, separator ++ "reset")) {
                const fresh = try sqbyte.Database.open(self.gpa, ":memory:", .{});
                fresh.enforces_foreign_keys = false;
                db.close();
                db = fresh;
            }
        }
    }
};

/// 最初に食い違った行を表示する
fn reportDifference(expected: []const u8, actual: []const u8) void {
    var expected_lines = std.mem.splitScalar(u8, expected, '\n');
    var actual_lines = std.mem.splitScalar(u8, actual, '\n');
    var block: []const u8 = "";
    while (true) {
        const wanted = expected_lines.next() orelse "(end)";
        const found = actual_lines.next() orelse "(end)";
        if (std.mem.startsWith(u8, wanted, "# ")) block = wanted;
        if (std.mem.eql(u8, wanted, found)) continue;
        std.debug.print("block {s}\n  expected: {s}\n  actual:   {s}\n", .{ block, wanted, found });
        return;
    }
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const arguments = try init.minimal.args.toSlice(arena);
    const directory = std.Io.Dir.cwd();
    const sql = try directory.readFileAlloc(init.io, arguments[1], arena, .unlimited);
    var replay: Replay = .{ .gpa = init.gpa, .trace = arguments.len == 3 and std.mem.eql(u8, arguments[2], "trace") };
    defer replay.output.deinit(init.gpa);
    try replay.runFile(sql);
    if (arguments.len < 3) {
        try std.Io.File.stdout().writeStreamingAll(init.io, replay.output.items);
        return 0;
    }
    const expected = try directory.readFileAlloc(init.io, arguments[2], arena, .unlimited);
    if (std.mem.eql(u8, expected, replay.output.items)) return 0;
    reportDifference(expected, replay.output.items);
    return 1;
}
