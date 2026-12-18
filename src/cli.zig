const std = @import("std");
const sqbyte = @import("sqbyte");
const Allocator = std.mem.Allocator;

const usage =
    \\usage: sqbyte [-header] [-separator TEXT] [-nullvalue TEXT] FILE [SQL]
    \\       sqbyte --version
    \\Reads SQL from standard input when SQL is omitted.
    \\
;

const Options = struct {
    path: ?[]const u8 = null,
    sql: ?[]const u8 = null,
    separator: []const u8 = "|",
    null_text: []const u8 = "",
    shows_header: bool = false,
};

const Output = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    const flush_threshold = 64 * 1024;

    fn write(self: *Output, text: []const u8) !void {
        try self.bytes.appendSlice(self.gpa, text);
    }

    fn endLine(self: *Output) !void {
        try self.bytes.append(self.gpa, '\n');
        if (self.bytes.items.len >= flush_threshold) try self.flush();
    }

    fn flush(self: *Output) !void {
        try writeAll(1, self.bytes.items);
        self.bytes.clearRetainingCapacity();
    }
};

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + done, bytes.len - done);
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

fn parseArguments(arguments: []const [:0]const u8) ?Options {
    var options: Options = .{};
    var i: usize = 1;
    while (i < arguments.len) : (i += 1) {
        const argument = arguments[i];
        if (std.mem.eql(u8, argument, "-header")) {
            options.shows_header = true;
        } else if (std.mem.eql(u8, argument, "-separator") or std.mem.eql(u8, argument, "-nullvalue")) {
            i += 1;
            if (i == arguments.len) return null;
            if (argument[1] == 's') options.separator = arguments[i] else options.null_text = arguments[i];
        } else if (argument.len > 1 and argument[0] == '-') {
            return null;
        } else if (options.path == null) {
            options.path = argument;
        } else if (options.sql == null) {
            options.sql = argument;
        } else return null;
    }
    return if (options.path == null) null else options;
}

const Shell = struct {
    gpa: Allocator,
    db: *sqbyte.Database,
    options: Options,
    output: Output,
    has_failed: bool = false,

    fn report(self: *Shell, err: sqbyte.Error) !void {
        self.has_failed = true;
        try self.output.flush();
        const line = try std.mem.concat(self.gpa, u8, &.{ "Error: ", self.db.errorMessage(err), "\n" });
        defer self.gpa.free(line);
        try writeAll(2, line);
    }

    /// 失敗した文は飛ばし、次の文へ進む
    fn run(self: *Shell, sql: []const u8) !void {
        var rest = sql;
        while (std.mem.trim(u8, rest, " \t\r\n").len > 0) {
            const statement = self.db.prepare(rest) catch |err| {
                try self.report(err);
                rest = rest[sqbyte.statementEnd(rest) orelse rest.len ..];
                continue;
            };
            defer statement.deinit();
            rest = statement.tail;
            self.printRows(statement) catch |err| switch (err) {
                error.WriteFailed => return err,
                else => |known| try self.report(known),
            };
        }
        try self.output.flush();
    }

    fn printRows(self: *Shell, statement: *sqbyte.Statement) !void {
        const output = &self.output;
        var is_first = true;
        while (try statement.step()) : (is_first = false) {
            if (is_first and self.options.shows_header) {
                for (0..statement.columnCount()) |i| {
                    if (i > 0) try output.write(self.options.separator);
                    try output.write(statement.columnName(i));
                }
                try output.endLine();
            }
            for (0..statement.columnCount()) |i| {
                if (i > 0) try output.write(self.options.separator);
                var buffer: [40]u8 = undefined;
                try output.write(switch (statement.column(i)) {
                    .null => self.options.null_text,
                    .text, .blob => |bytes| bytes,
                    else => |number| sqbyte.formatNumber(&buffer, number),
                });
            }
            try output.endLine();
        }
    }
};

/// 標準入力を、終わりまで読めた文から実行する。入力の全体はメモリーに置かない
fn runStandardInput(shell: *Shell) !void {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(shell.gpa);
    const chunk_size = 64 * 1024;
    while (true) {
        // 1 文が長いときは読む量を増やし、文の終わりを探し直す回数を抑える
        try input.ensureUnusedCapacity(shell.gpa, @max(chunk_size, input.items.len));
        const spare = input.unusedCapacitySlice();
        const n = std.c.read(0, spare.ptr, spare.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        input.items.len += @intCast(n);

        var complete: usize = 0;
        while (sqbyte.statementEnd(input.items[complete..])) |end| complete += end;
        try shell.run(input.items[0..complete]);
        const rest = input.items.len - complete;
        std.mem.copyForwards(u8, input.items[0..rest], input.items[complete..]);
        input.items.len = rest;
    }
    try shell.run(input.items);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const gpa = std.heap.c_allocator;
    return start(gpa, init.args) catch |err| {
        writeAll(2, @errorName(err)) catch {};
        writeAll(2, "\n") catch {};
        return 1;
    };
}

fn start(gpa: Allocator, args: std.process.Args) !u8 {
    const words = try args.toSlice(gpa);
    if (words.len == 2 and (std.mem.eql(u8, words[1], "--version") or std.mem.eql(u8, words[1], "-version"))) {
        try writeAll(1, sqbyte.version ++ "\n");
        return 0;
    }
    const options = parseArguments(words) orelse {
        try writeAll(2, usage);
        return 2;
    };
    const db = try sqbyte.Database.open(gpa, options.path.?, .{});
    defer db.close();
    var shell: Shell = .{ .gpa = gpa, .db = db, .options = options, .output = .{ .gpa = gpa } };
    if (options.sql) |sql| try shell.run(sql) else try runStandardInput(&shell);
    return @intFromBool(shell.has_failed);
}
