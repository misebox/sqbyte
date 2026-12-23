//! 起動時に DB を開く。ファイルがなければ、作るかを画面で確かめてから作る
const std = @import("std");
const sqbyte = @import("sqbyte");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Database = sqbyte.Database;

/// path の DB を開く。ファイルがなければ null を返す。読み取り専用ではファイルを作れないので、error.MissingFile を返す
pub fn open(gpa: Allocator, io: Io, path: []const u8, is_read_only: bool) !?*Database {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return if (is_read_only) error.MissingFile else null,
        // ほかの理由は、開くときのエラーで伝える
        else => {},
    };
    return try Database.open(gpa, path, .{ .create = false });
}

pub const Created = enum { created, existed };

/// path に空のファイルを作って開く。ほかのプロセスが先に作っていれば、上書きせずにそのファイルを開く
pub fn create(gpa: Allocator, io: Io, path: []const u8) !struct { *Database, Created } {
    const created: Created = if (Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |file| created: {
        file.close(io);
        break :created .created;
    } else |err| switch (err) {
        error.PathAlreadyExists => .existed,
        else => |known| return known,
    };
    return .{ try Database.open(gpa, path, .{ .create = false }), created };
}

/// path にファイルを作れない理由。作れそうなら null
pub fn directoryProblem(io: Io, path: []const u8) ?[]const u8 {
    const directory = std.fs.path.dirname(path) orelse ".";
    Io.Dir.cwd().access(io, directory, .{ .write = true }) catch |err| return createErrorMessage(err);
    return null;
}

/// ファイルを作るときのエラーを、画面に出す文にする
pub fn createErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound, error.NotDir => "The folder does not exist.",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "You cannot write to the folder.",
        error.NoSpaceLeft => "The disk is full.",
        else => @errorName(err),
    };
}

const testing = std.testing;

const TestDirectory = struct {
    tmp: testing.TmpDir,
    path: []const u8,

    fn init(name: []const u8) !TestDirectory {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
        return .{ .tmp = tmp, .path = try std.fs.path.join(testing.allocator, &.{ base, name }) };
    }

    fn deinit(self: *TestDirectory) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn exists(self: *const TestDirectory) bool {
        Io.Dir.cwd().access(testing.io, self.path, .{}) catch return false;
        return true;
    }
};

test "ファイルがなければ開かずに null を返し、ファイルも作らない" {
    var directory = try TestDirectory.init("new.db");
    defer directory.deinit();
    try testing.expectEqual(null, try open(testing.allocator, testing.io, directory.path, false));
    try testing.expect(!directory.exists());
    try testing.expectEqual(null, directoryProblem(testing.io, directory.path));
}

test "読み取り専用でファイルがなければ断る" {
    var directory = try TestDirectory.init("new.db");
    defer directory.deinit();
    try testing.expectError(error.MissingFile, open(testing.allocator, testing.io, directory.path, true));
    try testing.expect(!directory.exists());
}

test "ないディレクトリーには作れない" {
    var directory = try TestDirectory.init("missing/new.db");
    defer directory.deinit();
    try testing.expectEqualStrings("The folder does not exist.", directoryProblem(testing.io, directory.path).?);
    try testing.expectError(error.FileNotFound, create(testing.allocator, testing.io, directory.path));
}

test "ほかのプロセスが先に作ったファイルは、上書きせずに開く" {
    var directory = try TestDirectory.init("new.db");
    defer directory.deinit();
    {
        const db = try Database.open(testing.allocator, directory.path, .{});
        defer db.close();
        try db.exec("CREATE TABLE t(x); INSERT INTO t VALUES (1)");
    }
    const db, const created = try create(testing.allocator, testing.io, directory.path);
    defer db.close();
    try testing.expectEqual(.existed, created);
    const statement = try db.prepare("SELECT x FROM t");
    defer statement.deinit();
    try testing.expect(try statement.step());
    try testing.expectEqual(sqbyte.Value{ .int = 1 }, statement.column(0));
}
