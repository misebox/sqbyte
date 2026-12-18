const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    OutOfMemory,
    Io,
    CantOpen,
    ReadOnly,
    Busy,
    Corrupt,
    NotADatabase,
    Constraint,
    Sql,
    Unsupported,
    Interrupted,
    SchemaChanged,
    /// RAISE(IGNORE) の制御用。利用者には返らない
    Ignore,
};

pub const is_wasm = builtin.os.tag == .freestanding;

pub const File = if (is_wasm) NoFile else PosixFile;

const NoFile = struct {
    read_only: bool = false,

    pub fn open(_: [:0]const u8, _: bool) Error!NoFile {
        return error.CantOpen;
    }
    pub fn openTemporary(_: []const u8) Error!NoFile {
        return error.CantOpen;
    }
    pub fn close(_: NoFile) void {}
    pub fn read(_: NoFile, _: []u8, _: u64) Error!usize {
        return error.Io;
    }
    pub fn write(_: NoFile, _: []const u8, _: u64) Error!void {
        return error.Io;
    }
    pub fn size(_: NoFile) Error!u64 {
        return error.Io;
    }
    pub fn truncate(_: NoFile, _: u64) Error!void {
        return error.Io;
    }
    pub fn sync(_: NoFile) Error!void {}
    pub fn lock(_: NoFile, _: LockKind, _: u64, _: u64) Error!void {}
    pub fn heldLock(_: NoFile, _: u64, _: u64) Error!LockKind {
        return .none;
    }
};

pub const LockKind = enum { none, shared, exclusive };
pub const MappedBytes = []align(std.heap.page_size_min) u8;

const PosixFile = struct {
    fd: c_int,
    read_only: bool = false,

    const c = std.c;
    const is_darwin = builtin.os.tag.isDarwin();
    const ofd_setlk: c_int = if (is_darwin) 90 else 37;
    const ofd_getlk: c_int = if (is_darwin) 92 else 36;

    pub fn open(path: [:0]const u8, create: bool) Error!PosixFile {
        const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = create, .CLOEXEC = true }, @as(c_uint, 0o644));
        if (fd >= 0) return .{ .fd = fd };
        const read_only_fd = c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (read_only_fd < 0) return error.CantOpen;
        return .{ .fd = read_only_fd, .read_only = true };
    }

    /// base に乱数を付けた名前でファイルを作り、すぐに名前を消す。閉じると内容も消える
    pub fn openTemporary(base: []const u8) Error!PosixFile {
        var buffer: [1024]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}-tmp{x:0>16}", .{ base, randomSeed() }, 0) catch return error.CantOpen;
        const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.CantOpen;
        _ = c.unlink(path);
        return .{ .fd = fd };
    }

    pub fn close(file: PosixFile) void {
        _ = c.close(file.fd);
    }

    pub fn read(file: PosixFile, buffer: []u8, offset: u64) Error!usize {
        var done: usize = 0;
        while (done < buffer.len) {
            const n = c.pread(file.fd, buffer.ptr + done, buffer.len - done, @intCast(offset + done));
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.Io;
            }
            if (n == 0) break;
            done += @intCast(n);
        }
        return done;
    }

    pub fn write(file: PosixFile, bytes: []const u8, offset: u64) Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c.pwrite(file.fd, bytes.ptr + done, bytes.len - done, @intCast(offset + done));
            if (n <= 0) {
                if (n < 0 and c.errno(n) == .INTR) continue;
                return error.Io;
            }
            done += @intCast(n);
        }
    }

    pub fn size(file: PosixFile) Error!u64 {
        const end = c.lseek(file.fd, 0, c.SEEK.END);
        if (end < 0) return error.Io;
        return @intCast(end);
    }

    pub fn truncate(file: PosixFile, length: u64) Error!void {
        if (c.ftruncate(file.fd, @intCast(length)) != 0) return error.Io;
    }

    pub fn sync(file: PosixFile) Error!void {
        while (c.fsync(file.fd) != 0) {
            if (c.errno(@as(c_int, -1)) != .INTR) return error.Io;
        }
    }

    pub fn lock(file: PosixFile, kind: LockKind, start: u64, len: u64) Error!void {
        var request = flockRequest(kind, start, len);
        while (c.fcntl(file.fd, ofd_setlk, &request) != 0) {
            switch (c.errno(@as(c_int, -1))) {
                .INTR => continue,
                .ACCES, .AGAIN => return error.Busy,
                else => return error.Io,
            }
        }
    }

    /// 他の接続が取っているロック
    pub fn heldLock(file: PosixFile, start: u64, len: u64) Error!LockKind {
        var request = flockRequest(.exclusive, start, len);
        if (c.fcntl(file.fd, ofd_getlk, &request) != 0) return error.Io;
        if (request.type == c.F.UNLCK) return .none;
        return if (request.type == c.F.RDLCK) .shared else .exclusive;
    }

    /// 他のプロセスと共有するメモリとして割り当てる
    pub fn map(file: PosixFile, offset: u64, len: usize) Error!MappedBytes {
        const memory = c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, file.fd, @intCast(offset));
        if (memory == c.MAP_FAILED) return error.CantOpen;
        const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(memory));
        return bytes[0..len];
    }

    pub fn unmap(bytes: MappedBytes) void {
        _ = c.munmap(bytes.ptr, bytes.len);
    }

    fn flockRequest(kind: LockKind, start: u64, len: u64) c.Flock {
        var request = std.mem.zeroes(c.Flock);
        request.type = switch (kind) {
            .none => c.F.UNLCK,
            .shared => c.F.RDLCK,
            .exclusive => c.F.WRLCK,
        };
        request.whence = c.SEEK.SET;
        request.start = @intCast(start);
        request.len = @intCast(len);
        return request;
    }
};

pub fn exists(path: [:0]const u8) bool {
    if (is_wasm) return false;
    return std.c.access(path, 0) == 0;
}

pub fn delete(path: [:0]const u8) Error!void {
    if (is_wasm) return;
    if (std.c.unlink(path) != 0) return error.Io;
}

/// ジャーナルの作成と削除をディレクトリに確定させる
pub fn syncParentDirectory(path: []const u8) void {
    if (is_wasm) return;
    var buffer: [std.c.PATH_MAX]u8 = undefined;
    const parent = std.fs.path.dirname(path) orelse ".";
    if (parent.len >= buffer.len) return;
    @memcpy(buffer[0..parent.len], parent);
    buffer[parent.len] = 0;
    const fd = std.c.open(buffer[0..parent.len :0], .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    _ = std.c.fsync(fd);
}

const libc = struct {
    extern "c" fn usleep(microseconds: c_uint) c_int;
    extern "c" fn getentropy(buffer: [*]u8, len: usize) c_int;
    extern "c" fn localtime_r(seconds: *const c_long, result: *BrokenDownTime) ?*BrokenDownTime;

    const BrokenDownTime = extern struct {
        fields: [9]c_int,
        utc_offset_seconds: c_long,
        zone: ?[*:0]const u8,
    };
};

const host = struct {
    extern "env" fn sqbyte_now_ms() f64;
};

pub fn sleepMs(milliseconds: u32) void {
    if (!is_wasm) _ = libc.usleep(milliseconds * 1000);
}

pub fn nowMs() i64 {
    if (is_wasm) return @intFromFloat(host.sqbyte_now_ms());
    var now: std.c.timeval = undefined;
    _ = std.c.gettimeofday(&now, null);
    return @as(i64, now.sec) * 1000 + @divTrunc(@as(i64, now.usec), 1000);
}

/// WASM では UTC を現地時刻とみなす
pub fn localOffsetMs(unix_ms: i64) i64 {
    if (is_wasm) return 0;
    const seconds: c_long = @intCast(@divFloor(unix_ms, 1000));
    var local: libc.BrokenDownTime = undefined;
    if (libc.localtime_r(&seconds, &local) == null) return 0;
    return @as(i64, local.utc_offset_seconds) * 1000;
}

pub fn randomSeed() u64 {
    var seed: u64 = undefined;
    if (is_wasm or libc.getentropy(std.mem.asBytes(&seed), 8) != 0) seed = @bitCast(nowMs());
    return seed;
}
