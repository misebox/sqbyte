//! WAL。変更したページを FILE-wal の末尾に追加し、後でまとめて DB ファイルへ書き戻す (チェックポイント)。
//! どのページがどのフレームにあるかは、全プロセスが共有する FILE-shm のハッシュ表で探す。
//! 形式とロックの手順は SQLite 3 と同じで、SQLite と同時に開ける。
const std = @import("std");
const os = @import("os.zig");
const Page = @import("pager.zig").Page;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Endian = std.builtin.Endian;

const native_endian = @import("builtin").cpu.arch.endian();
/// 最下位ビットが 1 なら、チェックサムをビッグエンディアンで計算する
const log_magic = 0x377f0682;
const format_version = 3007000;
const log_header_size = 32;
const frame_header_size = 24;

const segment_size = 32768;
const words_per_segment = segment_size / 4;
const slot_count = 8192;
const frames_per_segment = 4096;
const info_words = 34;
const frames_in_first_segment = frames_per_segment - info_words;

/// 共有領域の先頭から数えた、4 バイト単位の位置
const backfilled_word = 24;
const first_mark_word = 25;
const backfill_attempted_word = 32;
const unused_mark = 0xffffffff;

const reader_count = 5;
const Lock = struct {
    const base = 120;
    const write = 0;
    const checkpoint = 1;
    const recover = 2;
    const first_reader = 3;
    /// 共有領域を使っている全ての接続が共有ロックを取る
    const in_use = 8;
};

/// 共有領域の先頭に 2 つ並べて置く。片方だけ書いた状態は、比べればわかる
const IndexHeader = extern struct {
    version: u32 = 0,
    unused: u32 = 0,
    change_count: u32 = 0,
    is_initialized: u8 = 0,
    is_big_endian_checksum: u8 = 0,
    page_size: u16 = 0,
    last_frame: u32 = 0,
    page_count: u32 = 0,
    frame_checksum: [2]u32 = .{ 0, 0 },
    salt: [8]u8 = @splat(0),
    checksum: [2]u32 = .{ 0, 0 },

    const word_count = @sizeOf(IndexHeader) / 4;
    const checked_size = @offsetOf(IndexHeader, "checksum");

    fn words(self: *IndexHeader) *[word_count]u32 {
        return @ptrCast(self);
    }

    fn ownChecksum(self: *const IndexHeader) [2]u32 {
        return checksum(native_endian, std.mem.asBytes(self)[0..checked_size], .{ 0, 0 });
    }

    pub fn equals(a: *const IndexHeader, b: *const IndexHeader) bool {
        return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
    }

    fn setPageSize(self: *IndexHeader, page_size: u32) void {
        self.page_size = if (page_size == 65536) 1 else @intCast(page_size);
    }
};

const Attempt = Error || error{Retry};

pub const CheckpointMode = enum { passive, full, restart, truncate };

pub const CheckpointResult = struct {
    is_busy: bool,
    log_frames: i64 = -1,
    backfilled_frames: i64 = -1,
};

fn checksum(endian: Endian, bytes: []const u8, seed: [2]u32) [2]u32 {
    var a, var b = seed;
    var i: usize = 0;
    while (i < bytes.len) : (i += 8) {
        a +%= std.mem.readInt(u32, bytes[i..][0..4], endian) +% b;
        b +%= std.mem.readInt(u32, bytes[i + 4 ..][0..4], endian) +% a;
    }
    return .{ a, b };
}

fn writeWords(target: []u8, words: []const u32) void {
    for (words, 0..) |word, i| std.mem.writeInt(u32, target[i * 4 ..][0..4], word, .big);
}

fn readWord(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

/// 共有領域の 1 区画にある、フレームのページ番号とハッシュ表
const Table = struct {
    pages: [*]u32,
    slots: [*]u16,
    /// この区画より前にあるフレームの数
    frames_before: u32,
    capacity: u32,

    fn segmentOf(frame: u32) u32 {
        return (frame + info_words - 1) / frames_per_segment;
    }

    fn init(words: [*]u32, segment: u32) Table {
        const skipped: u32 = if (segment == 0) info_words else 0;
        return .{
            .pages = words + skipped,
            .slots = @ptrCast(words + frames_per_segment),
            .frames_before = if (segment == 0) 0 else frames_in_first_segment + (segment - 1) * frames_per_segment,
            .capacity = frames_per_segment - skipped,
        };
    }

    fn firstSlot(page: u32) u32 {
        return page *% 383 % slot_count;
    }

    /// last_committed より後の登録は、書き込みの途中で止まったプロセスが残したもの
    fn add(self: Table, frame: u32, page: u32, last_committed: u32) Error!void {
        const position = frame - self.frames_before;
        if (position == 1) self.removeAfter(0) else if (self.pages[position - 1] != 0) self.removeAfter(last_committed -| self.frames_before);
        var slot = firstSlot(page);
        var budget = position;
        while (@atomicLoad(u16, &self.slots[slot], .monotonic) != 0) : (slot = (slot + 1) % slot_count) {
            if (budget == 0) return error.Corrupt;
            budget -= 1;
        }
        @atomicStore(u32, &self.pages[position - 1], page, .monotonic);
        @atomicStore(u16, &self.slots[slot], @intCast(position), .release);
    }

    fn removeAfter(self: Table, kept: u32) void {
        for (0..slot_count) |i| if (self.slots[i] > kept) @atomicStore(u16, &self.slots[i], 0, .monotonic);
        for (kept..self.capacity) |i| @atomicStore(u32, &self.pages[i], 0, .monotonic);
    }

    /// first から last までのフレームのうち、page の最も新しいもの
    fn find(self: Table, page: u32, first: u32, last: u32) Error!?u32 {
        var found: ?u32 = null;
        var slot = firstSlot(page);
        for (0..slot_count) |_| {
            const position = @atomicLoad(u16, &self.slots[slot], .acquire);
            if (position == 0) return found;
            if (position > self.capacity) return error.Corrupt;
            const frame = self.frames_before + position;
            if (frame >= first and frame <= last and @atomicLoad(u32, &self.pages[position - 1], .monotonic) == page) found = frame;
            slot = (slot + 1) % slot_count;
        }
        return error.Corrupt;
    }
};

pub const Wal = struct {
    pub const Header = IndexHeader;

    gpa: Allocator,
    database: os.File,
    log: os.File,
    shared: os.File,
    segments: std.ArrayList(os.MappedBytes) = .empty,
    /// 読み取りを始めた時点の状態。書き込むと進む
    header: IndexHeader = .{},
    /// 未コミットのフレームを追加する前のヘッダー
    uncommitted_from: ?IndexHeader = null,
    read_lock: ?u32 = null,
    /// これより前のフレームは DB ファイルへ書き戻してある
    first_needed_frame: u32 = 1,
    holds_write_lock: bool = false,
    holds_checkpoint_lock: bool = false,
    restart_count: u32 = 0,

    /// DB ファイルの共有ロックを取った状態で呼ぶ
    pub fn open(gpa: Allocator, database: os.File, log_path: [:0]const u8, shared_path: [:0]const u8) Error!Wal {
        const log = try os.File.open(log_path, true);
        errdefer log.close();
        const shared = try os.File.open(shared_path, true);
        errdefer shared.close();
        if (shared.read_only or (log.read_only and !database.read_only)) return error.CantOpen;

        const in_use = Lock.base + Lock.in_use;
        switch (try shared.heldLock(in_use, 1)) {
            .none => {
                // 最初に開いた接続が、前回の残りを捨てる
                try shared.lock(.exclusive, in_use, 1);
                try shared.truncate(3);
            },
            .shared => {},
            .exclusive => return error.Busy,
        }
        try shared.lock(.shared, in_use, 1);
        return .{ .gpa = gpa, .database = database, .log = log, .shared = shared };
    }

    pub fn close(self: *Wal) void {
        for (self.segments.items) |segment| os.File.unmap(segment);
        self.segments.deinit(self.gpa);
        self.shared.close();
        self.log.close();
    }

    // ---- ロック ----

    fn lock(self: *Wal, kind: os.LockKind, index: u32, count: u32) Error!void {
        try self.shared.lock(kind, Lock.base + index, count);
    }

    fn unlock(self: *Wal, index: u32, count: u32) void {
        self.lock(.none, index, count) catch {};
    }

    /// 待った時間を remaining_ms から引く
    fn lockWithin(self: *Wal, remaining_ms: *u32, index: u32, count: u32) Error!void {
        const interval_ms = 5;
        while (true) {
            return self.lock(.exclusive, index, count) catch |err| {
                if (err != error.Busy or remaining_ms.* == 0) return err;
                os.sleepMs(interval_ms);
                remaining_ms.* -|= interval_ms;
                continue;
            };
        }
    }

    // ---- 共有領域 ----

    /// ファイルを伸ばすのは、書き込みロックを持つ接続だけ
    fn segmentWords(self: *Wal, index: u32) Error!?[*]u32 {
        while (self.segments.items.len <= index) {
            const next: u64 = self.segments.items.len;
            const needed = (next + 1) * segment_size;
            var size = try self.shared.size();
            if (size < needed) {
                if (!self.holds_write_lock) return null;
                // 穴のあるファイルにすると、ディスクが足りないときにメモリの読み書きで異常終了する
                const block_size = 4096;
                size -= size % block_size;
                while (size < needed) : (size += block_size) try self.shared.write(&.{0}, size + block_size - 1);
            }
            try self.segments.ensureUnusedCapacity(self.gpa, 1);
            self.segments.appendAssumeCapacity(try self.shared.map(next * segment_size, segment_size));
        }
        return @ptrCast(@alignCast(self.segments.items[index].ptr));
    }

    fn tableOf(self: *Wal, frame: u32) Error!Table {
        const segment = Table.segmentOf(frame);
        return .init(try self.segmentWords(segment) orelse return error.Corrupt, segment);
    }

    /// 最初の区画を割り当てた後だけ使える
    fn word(self: *Wal, position: usize) *u32 {
        const words: [*]u32 = @ptrCast(@alignCast(self.segments.items[0].ptr));
        return &words[position];
    }

    fn load(self: *Wal, position: usize) u32 {
        return @atomicLoad(u32, self.word(position), .seq_cst);
    }

    fn store(self: *Wal, position: usize, value: u32) void {
        @atomicStore(u32, self.word(position), value, .seq_cst);
    }

    fn sharedHeader(self: *Wal, copy: usize) IndexHeader {
        var header: IndexHeader = undefined;
        for (header.words(), 0..) |*target, i| target.* = self.load(copy * IndexHeader.word_count + i);
        return header;
    }

    fn publishHeader(self: *Wal) void {
        self.header.version = format_version;
        self.header.is_initialized = 1;
        self.header.checksum = self.header.ownChecksum();
        for ([_]usize{ 1, 0 }) |copy| {
            for (self.header.words(), 0..) |value, i| self.store(copy * IndexHeader.word_count + i, value);
        }
    }

    fn isCurrent(self: *Wal) bool {
        return self.sharedHeader(0).equals(&self.header);
    }

    fn tryLoadHeader(self: *Wal) Error!bool {
        _ = try self.segmentWords(0) orelse return false;
        const first = self.sharedHeader(0);
        const second = self.sharedHeader(1);
        if (!first.equals(&second) or first.is_initialized == 0) return false;
        if (!std.mem.eql(u32, &first.checksum, &first.ownChecksum())) return false;
        self.header = first;
        return true;
    }

    fn loadHeader(self: *Wal) Error!void {
        if (!try self.tryLoadHeader()) {
            const held_before = self.holds_write_lock;
            if (!held_before) try self.lockWrite();
            defer if (!held_before) self.unlockWrite();
            if (!try self.tryLoadHeader()) try self.recover();
        }
        if (self.header.version != format_version) return error.Unsupported;
    }

    /// ログを先頭から読み、最後に完了したコミットまでの共有領域を作り直す
    fn recover(self: *Wal) Error!void {
        const first_lock: u32 = if (self.holds_checkpoint_lock) Lock.recover else Lock.checkpoint;
        const lock_count = Lock.first_reader - first_lock;
        try self.lock(.exclusive, first_lock, lock_count);
        defer self.unlock(first_lock, lock_count);

        _ = try self.segmentWords(0);
        self.header = .{};
        try self.scanLog();
        self.publishHeader();
        self.store(backfilled_word, 0);
        self.store(backfill_attempted_word, self.header.last_frame);
        self.store(first_mark_word, 0);
        for (1..reader_count) |i| {
            const reader: u32 = @intCast(i);
            self.lock(.exclusive, Lock.first_reader + reader, 1) catch |err| switch (err) {
                error.Busy => continue,
                else => return err,
            };
            self.store(first_mark_word + i, if (i == 1 and self.header.last_frame != 0) self.header.last_frame else unused_mark);
            self.unlock(Lock.first_reader + reader, 1);
        }
    }

    fn scanLog(self: *Wal) Error!void {
        var bytes: [log_header_size]u8 = undefined;
        if (try self.log.read(&bytes, 0) != bytes.len) return;
        const magic = readWord(&bytes, 0);
        const size = readWord(&bytes, 8);
        if (magic & ~@as(u32, 1) != log_magic or size < 512 or size > 65536 or !std.math.isPowerOfTwo(size)) return;
        self.header.is_big_endian_checksum = @intCast(magic & 1);
        self.restart_count = readWord(&bytes, 12);
        self.header.salt = bytes[16..24].*;
        var sum = checksum(self.checksumEndian(), bytes[0..24], .{ 0, 0 });
        if (sum[0] != readWord(&bytes, 24) or sum[1] != readWord(&bytes, 28)) return;
        if (readWord(&bytes, 4) != format_version) return error.Unsupported;
        self.header.frame_checksum = sum;

        const frame_size = size + frame_header_size;
        const last: u32 = std.math.lossyCast(u32, (try self.log.size() - log_header_size) / frame_size);
        const buffer = try self.gpa.alloc(u8, frame_size);
        defer self.gpa.free(buffer);
        // 読み取り中の接続から途中の状態が見えないよう、区画ごとに手元で作ってから写す
        const private = try self.gpa.alloc(u32, words_per_segment);
        defer self.gpa.free(private);
        @memset(private, 0);
        for (1..@as(u64, last) + 1) |i| {
            const frame: u32 = @intCast(i);
            const is_read = try self.log.read(buffer, frameOffset(frame, size)) == buffer.len;
            const page = readWord(buffer, 0);
            if (is_read) sum = self.frameChecksum(buffer, sum);
            const is_valid = is_read and page != 0 and std.mem.eql(u8, buffer[8..16], &self.header.salt) and
                sum[0] == readWord(buffer, 16) and sum[1] == readWord(buffer, 20);
            const segment = Table.segmentOf(frame);
            const table: Table = .init(private.ptr, segment);
            if (!is_valid and frame == table.frames_before + 1) return;
            if (is_valid) {
                try table.add(frame, page, 0);
                const page_count = readWord(buffer, 4);
                if (page_count != 0) {
                    self.header.last_frame = frame;
                    self.header.page_count = page_count;
                    self.header.setPageSize(size);
                    self.header.frame_checksum = sum;
                }
            }
            const is_segment_end = frame == table.frames_before + table.capacity;
            if (!is_valid or frame == last or is_segment_end) {
                const target = try self.segmentWords(segment) orelse return error.Corrupt;
                const skipped: usize = if (segment == 0) info_words else 0;
                for (private[skipped..], target[skipped..words_per_segment]) |value, *shared_word| {
                    if (shared_word.* != value) @atomicStore(u32, shared_word, value, .monotonic);
                }
            }
            if (!is_valid) return;
        }
    }

    // ---- フレーム ----

    fn checksumEndian(self: *const Wal) Endian {
        return if (self.header.is_big_endian_checksum != 0) .big else .little;
    }

    fn frameChecksum(self: *const Wal, frame: []const u8, seed: [2]u32) [2]u32 {
        return checksum(self.checksumEndian(), frame[frame_header_size..], checksum(self.checksumEndian(), frame[0..8], seed));
    }

    fn frameOffset(frame: u32, page_size: u32) u64 {
        return log_header_size + @as(u64, frame - 1) * (page_size + frame_header_size);
    }

    /// ログが空なら 0
    pub fn pageSize(self: *const Wal) u32 {
        return if (self.header.page_size == 1) 65536 else self.header.page_size;
    }

    pub fn findFrame(self: *Wal, page: u32) Error!?u32 {
        const last = self.header.last_frame;
        if (last == 0 or self.read_lock == 0) return null;
        const first = self.first_needed_frame;
        if (first > last) return null;
        var segment = Table.segmentOf(last);
        while (true) : (segment -= 1) {
            const table: Table = .init(try self.segmentWords(segment) orelse return error.Corrupt, segment);
            if (try table.find(page, first, last)) |frame| return frame;
            if (segment <= Table.segmentOf(first)) return null;
        }
    }

    /// buffer はページより短くてもよい
    pub fn readFrame(self: *Wal, frame: u32, buffer: []u8) Error!void {
        const n = try self.log.read(buffer, frameOffset(frame, self.pageSize()) + frame_header_size);
        if (n != buffer.len) return error.Corrupt;
    }

    // ---- 読み取り ----

    pub fn beginRead(self: *Wal) Error!void {
        const max_attempts = 50;
        for (0..max_attempts) |attempt| {
            if (attempt > 5) os.sleepMs(1);
            return self.tryBeginRead(true) catch |err| switch (err) {
                error.Retry => continue,
                else => |known| return known,
            };
        }
        return error.Busy;
    }

    pub fn endRead(self: *Wal) void {
        if (self.read_lock) |reader| self.unlock(Lock.first_reader + reader, 1);
        self.read_lock = null;
    }

    /// 取った読み取りロックの印より後のフレームは、チェックポイントで DB ファイルへ書き戻されない
    fn tryBeginRead(self: *Wal, may_skip_log: bool) Attempt!void {
        if (may_skip_log) {
            self.loadHeader() catch |err| return if (err == error.Busy) error.Retry else err;
            if (self.load(backfilled_word) == self.header.last_frame) {
                if (self.lock(.shared, Lock.first_reader, 1)) {
                    if (!self.isCurrent()) {
                        self.unlock(Lock.first_reader, 1);
                        return error.Retry;
                    }
                    self.read_lock = 0;
                    return;
                } else |err| if (err != error.Busy) return err;
            }
        }

        const last = self.header.last_frame;
        var best_mark: u32 = 0;
        var reader: u32 = 0;
        for (1..reader_count) |i| {
            const mark = self.load(first_mark_word + i);
            if (mark < best_mark or mark > last) continue;
            best_mark = mark;
            reader = @intCast(i);
        }
        if (best_mark < last or reader == 0) {
            for (1..reader_count) |i| {
                const candidate: u32 = @intCast(i);
                self.lock(.exclusive, Lock.first_reader + candidate, 1) catch |err| switch (err) {
                    error.Busy => continue,
                    else => return err,
                };
                self.store(first_mark_word + i, last);
                self.unlock(Lock.first_reader + candidate, 1);
                best_mark = last;
                reader = candidate;
                break;
            }
        }
        if (reader == 0) return error.Retry;
        self.lock(.shared, Lock.first_reader + reader, 1) catch |err| return if (err == error.Busy) error.Retry else err;
        self.first_needed_frame = self.load(backfilled_word) +| 1;
        if (self.load(first_mark_word + reader) != best_mark or !self.isCurrent()) {
            self.unlock(Lock.first_reader + reader, 1);
            return error.Retry;
        }
        self.read_lock = reader;
    }

    // ---- 書き込み ----

    pub fn lockWrite(self: *Wal) Error!void {
        try self.lock(.exclusive, Lock.write, 1);
        self.holds_write_lock = true;
    }

    pub fn unlockWrite(self: *Wal) void {
        self.unlock(Lock.write, 1);
        self.holds_write_lock = false;
    }

    /// 読み取りを始めた後に他の接続がコミットしていたら、古い内容を元に書き込むことになるので失敗する
    pub fn upgradeToWrite(self: *Wal) Error!void {
        try self.lockWrite();
        if (self.isCurrent()) return;
        self.unlockWrite();
        return error.Busy;
    }

    fn restart(self: *Wal) void {
        self.restart_count +%= 1;
        self.header.last_frame = 0;
        std.mem.writeInt(u32, self.header.salt[0..4], readWord(&self.header.salt, 0) +% 1, .big);
        std.mem.writeInt(u32, self.header.salt[4..8], @truncate(os.randomSeed()), .big);
        self.publishHeader();
        self.store(backfilled_word, 0);
        self.store(backfill_attempted_word, 0);
        self.store(first_mark_word + 1, 0);
        for (2..reader_count) |i| self.store(first_mark_word + i, unused_mark);
    }

    /// 全て書き戻してあり、ログを読んでいる接続もなければ、ログを先頭から使い直す
    fn restartIfBackfilled(self: *Wal) Error!void {
        if (self.read_lock != 0) return;
        if (self.load(backfilled_word) > 0) {
            if (self.lock(.exclusive, Lock.first_reader + 1, reader_count - 1)) {
                self.restart();
                self.unlock(Lock.first_reader + 1, reader_count - 1);
            } else |err| if (err != error.Busy) return err;
        }
        self.endRead();
        const max_attempts = 50;
        for (0..max_attempts) |attempt| {
            if (attempt > 5) os.sleepMs(1);
            return self.tryBeginRead(false) catch |err| switch (err) {
                error.Retry => continue,
                else => |known| return known,
            };
        }
        return error.Busy;
    }

    fn writeLogHeader(self: *Wal, header: *IndexHeader, page_size: u32, is_synchronous: bool) Error!void {
        if (self.restart_count == 0) header.salt = @bitCast(os.randomSeed());
        var bytes: [log_header_size]u8 = undefined;
        const is_big_endian = native_endian == .big;
        writeWords(bytes[0..16], &.{ @as(u32, log_magic) | @intFromBool(is_big_endian), format_version, page_size, self.restart_count });
        bytes[16..24].* = header.salt;
        header.frame_checksum = checksum(native_endian, bytes[0..24], .{ 0, 0 });
        writeWords(bytes[24..32], &header.frame_checksum);
        header.is_big_endian_checksum = @intFromBool(is_big_endian);
        header.setPageSize(page_size);
        try self.log.write(&bytes, 0);
        // ヘッダーより先にフレームがディスクに届くと、古いフレームを有効とみなすことがある
        if (is_synchronous) try self.log.sync();
    }

    pub const Durability = struct { syncs_header: bool, syncs_commit: bool };

    /// pages を追加する。page_count が 0 でなければ、それまでの未コミットのフレームと合わせて 1 つのコミットになる。
    /// 0 なら未コミットのフレームになり、この接続だけが読める。失敗したら、何も追加していないのと同じ
    pub fn append(self: *Wal, pages: []const *Page, page_count: u32, durability: Durability) Error!void {
        const is_commit = page_count != 0;
        const page_size: u32 = @intCast(pages[0].data.len);
        try self.restartIfBackfilled();
        const before = self.header;
        errdefer self.header = before;
        if (before.last_frame == 0) try self.writeLogHeader(&self.header, page_size, durability.syncs_header);
        if (self.pageSize() != page_size) return error.Corrupt;

        const frame_size = page_size + frame_header_size;
        const frames_per_write = @max(1, 256 * 1024 / frame_size);
        const buffer = try self.gpa.alloc(u8, @min(pages.len, frames_per_write) * frame_size);
        defer self.gpa.free(buffer);
        var sum = self.header.frame_checksum;
        var used: usize = 0;
        var offset = frameOffset(before.last_frame + 1, page_size);
        for (pages, 1..) |page, position| {
            const frame = buffer[used..][0..frame_size];
            writeWords(frame[0..8], &.{ page.number, if (is_commit and position == pages.len) page_count else 0 });
            frame[8..16].* = self.header.salt;
            @memcpy(frame[frame_header_size..], page.data);
            sum = self.frameChecksum(frame, sum);
            writeWords(frame[16..24], &sum);
            used += frame_size;
            if (used < buffer.len and position < pages.len) continue;
            try self.log.write(buffer[0..used], offset);
            offset += used;
            used = 0;
        }
        if (is_commit and durability.syncs_commit) try self.log.sync();

        for (pages, before.last_frame + 1..) |page, frame| {
            const table = try self.tableOf(@intCast(frame));
            try table.add(@intCast(frame), page.number, before.last_frame);
        }
        self.header.last_frame += @intCast(pages.len);
        self.header.frame_checksum = sum;
        if (!is_commit) {
            // 共有領域のヘッダーは書き換えないので、ほかの接続は未コミットのフレームを読まない
            if (self.uncommitted_from == null) self.uncommitted_from = before;
            return;
        }
        self.uncommitted_from = null;
        self.header.page_count = page_count;
        self.header.change_count +%= 1;
        self.publishHeader();
    }

    /// 未コミットのフレームを捨てる
    pub fn undo(self: *Wal) void {
        if (self.uncommitted_from) |header| self.header = header;
        self.uncommitted_from = null;
    }

    // ---- チェックポイント ----

    /// この接続が読み取りも書き込みもしていないときだけ呼べる。
    /// passive 以外は、timeout_ms まで他の接続を待つ
    pub fn checkpoint(self: *Wal, mode: CheckpointMode, timeout_ms: u32, is_synchronous: bool) Error!CheckpointResult {
        return self.runCheckpoint(mode, timeout_ms, is_synchronous) catch |err| if (err == error.Busy) .{ .is_busy = true } else err;
    }

    fn runCheckpoint(self: *Wal, mode: CheckpointMode, timeout_ms: u32, is_synchronous: bool) Error!CheckpointResult {
        if (self.database.read_only) return error.ReadOnly;
        try self.lock(.exclusive, Lock.checkpoint, 1);
        self.holds_checkpoint_lock = true;
        defer {
            self.unlock(Lock.checkpoint, 1);
            self.holds_checkpoint_lock = false;
        }
        var remaining_ms = if (mode == .passive) 0 else timeout_ms;
        if (mode != .passive) {
            if (self.lockWithin(&remaining_ms, Lock.write, 1)) {
                self.holds_write_lock = true;
            } else |err| if (err != error.Busy) return err;
        }
        defer if (self.holds_write_lock) self.unlockWrite();

        try self.loadHeader();
        try self.backfill(&remaining_ms, is_synchronous);
        const last = self.header.last_frame;
        const backfilled = self.load(backfilled_word);
        var result: CheckpointResult = .{ .is_busy = false, .log_frames = last, .backfilled_frames = backfilled };
        if (mode == .passive) return result;
        if (!self.holds_write_lock or backfilled < last) {
            result.is_busy = true;
            return result;
        }
        if (mode == .full) return result;
        self.lockWithin(&remaining_ms, Lock.first_reader + 1, reader_count - 1) catch |err| {
            if (err != error.Busy) return err;
            result.is_busy = true;
            return result;
        };
        defer self.unlock(Lock.first_reader + 1, reader_count - 1);
        if (mode == .truncate) {
            self.restart();
            try self.log.truncate(0);
            result.log_frames = 0;
            result.backfilled_frames = 0;
        }
        return result;
    }

    /// 読み取り中の接続がまだ必要としない範囲だけを、DB ファイルへ書き戻す
    fn backfill(self: *Wal, remaining_ms: *u32, is_synchronous: bool) Error!void {
        if (self.load(backfilled_word) >= self.header.last_frame) return;
        var last = self.header.last_frame;
        for (1..reader_count) |i| {
            const mark = self.load(first_mark_word + i);
            if (last <= mark) continue;
            const index = Lock.first_reader + @as(u32, @intCast(i));
            if (self.lockWithin(remaining_ms, index, 1)) {
                self.store(first_mark_word + i, if (i == 1) last else unused_mark);
                self.unlock(index, 1);
            } else |err| {
                if (err != error.Busy) return err;
                last = mark;
                remaining_ms.* = 0;
            }
        }
        if (self.load(backfilled_word) >= last) return;

        self.lockWithin(remaining_ms, Lock.first_reader, 1) catch |err| return if (err == error.Busy) {} else err;
        defer self.unlock(Lock.first_reader, 1);
        // ログが使い直されていたら、調べた範囲にはもう別の内容がある
        if (!std.mem.eql(u8, &self.sharedHeader(0).salt, &self.header.salt)) return;
        const first = self.load(backfilled_word) + 1;
        if (first > last) return;
        self.store(backfill_attempted_word, last);
        if (is_synchronous) try self.log.sync();
        try self.copyFrames(first, last);
        if (last == self.sharedHeader(0).last_frame) try self.database.truncate(@as(u64, self.header.page_count) * self.pageSize());
        if (is_synchronous) try self.database.sync();
        self.store(backfilled_word, last);
    }

    fn copyFrames(self: *Wal, first: u32, last: u32) Error!void {
        const Source = struct {
            page: u32,
            frame: u32,
            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return if (a.page == b.page) a.frame < b.frame else a.page < b.page;
            }
        };
        const sources = try self.gpa.alloc(Source, last - first + 1);
        defer self.gpa.free(sources);
        for (sources, first..) |*source, frame| {
            const table = try self.tableOf(@intCast(frame));
            source.* = .{ .page = table.pages[@as(u32, @intCast(frame)) - table.frames_before - 1], .frame = @intCast(frame) };
        }
        std.mem.sortUnstable(Source, sources, {}, Source.lessThan);

        const page_size = self.pageSize();
        const buffer = try self.gpa.alloc(u8, page_size);
        defer self.gpa.free(buffer);
        for (sources, 1..) |source, next| {
            if (source.page == 0) return error.Corrupt;
            if (source.page > self.header.page_count) return;
            if (next < sources.len and sources[next].page == source.page) continue;
            try self.readFrame(source.frame, buffer);
            try self.database.write(buffer, @as(u64, source.page - 1) * page_size);
        }
    }
};
