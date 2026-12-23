//! ほかのプロセスが DB を変えたかを、DB ファイルと WAL ファイルの状態で調べる。
//! ロールバックジャーナルのモードでは、コミットのたびにヘッダーの変更カウンター（24 バイト目）が増える。
//! WAL のモードではカウンターは変わらず、WAL ファイルにフレームが足されるので、WAL ファイルの大きさと更新時刻も見る
const std = @import("std");
const Io = std.Io;

const FileState = struct {
    size: u64 = 0,
    modified: i96 = 0,
    inode: u64 = 0,
};

pub const Fingerprint = struct {
    db: ?FileState = null,
    wal: ?FileState = null,
    change_counter: u32 = 0,

    pub fn eql(a: Fingerprint, b: Fingerprint) bool {
        return std.meta.eql(a, b);
    }
};

fn fileState(io: Io, path: []const u8) ?FileState {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .size = stat.size, .modified = stat.mtime.nanoseconds, .inode = @intCast(stat.inode) };
}

fn changeCounter(io: Io, path: []const u8) u32 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer file.close(io);
    var bytes: [4]u8 = undefined;
    const length = file.readPositionalAll(io, &bytes, 24) catch return 0;
    if (length < bytes.len) return 0;
    return std.mem.readInt(u32, &bytes, .big);
}

/// 開いて 4 バイトを読み、2 つのファイルの状態を調べるだけなので、何度呼んでも軽い
pub fn read(io: Io, path: []const u8, wal_path: []const u8) Fingerprint {
    return .{
        .db = fileState(io, path),
        .wal = fileState(io, wal_path),
        .change_counter = changeCounter(io, path),
    };
}

const testing = std.testing;

test "ファイルを書き換えると変わる" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const io = testing.io;
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try directory.dir.realPath(io, &buffer)];
    const path = try std.fs.path.join(testing.allocator, &.{ base, "a.db" });
    defer testing.allocator.free(path);
    const wal_path = try std.mem.concat(testing.allocator, u8, &.{ path, "-wal" });
    defer testing.allocator.free(wal_path);

    const missing = read(io, path, wal_path);
    try testing.expectEqual(null, missing.db);
    var header: [100]u8 = @splat(0);
    std.mem.writeInt(u32, header[24..28], 7, .big);
    try directory.dir.writeFile(io, .{ .sub_path = "a.db", .data = &header });
    const first = read(io, path, wal_path);
    try testing.expectEqual(7, first.change_counter);
    try testing.expect(!first.eql(missing));
    try testing.expect(first.eql(read(io, path, wal_path)));

    try directory.dir.writeFile(io, .{ .sub_path = "a.db-wal", .data = "frames" });
    const with_wal = read(io, path, wal_path);
    try testing.expect(!with_wal.eql(first));
    try testing.expectEqual(6, with_wal.wal.?.size);
}
