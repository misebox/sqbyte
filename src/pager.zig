const std = @import("std");
const os = @import("os.zig");
const wal_module = @import("wal.zig");
const Wal = wal_module.Wal;
const Allocator = std.mem.Allocator;
const Error = os.Error;

pub const header_magic = "SQLite format 3\x00";
const journal_magic = [8]u8{ 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7 };
const journal_sector_size = 512;
const default_page_size = 4096;
const sqlite_version_number = 3055000;

const pending_byte = 0x40000000;
const reserved_byte = pending_byte + 1;
const shared_first = pending_byte + 2;
const shared_size = 510;

pub const HeaderField = enum(usize) {
    change_counter = 24,
    page_count = 28,
    freelist_trunk = 32,
    freelist_count = 36,
    schema_cookie = 40,
    schema_format = 44,
    largest_root = 52,
    text_encoding = 56,
    user_version = 60,
    is_incremental = 64,
    application_id = 68,
    version_valid_for = 92,
    sqlite_version = 96,
};

pub const Page = struct {
    data: []u8,
    number: u32,
    pins: u32 = 0,
    dirty: bool = false,
    recently_used: bool = true,
    /// B-tree ページとしてセルの位置を検査済みか
    is_verified: bool = false,
    /// このページの内容を退避済みの最新セーブポイント
    saved_in: u64 = 0,
    hash_next: ?*Page = null,

    pub fn readInt(page: *const Page, comptime T: type, offset: usize) T {
        return std.mem.readInt(T, page.data[offset..][0..@sizeOf(T)], .big);
    }

    pub fn writeInt(page: *Page, comptime T: type, offset: usize, value: T) void {
        std.mem.writeInt(T, page.data[offset..][0..@sizeOf(T)], value, .big);
    }
};

const Savepoint = struct {
    id: u64,
    page_count: u32,
    /// 外側も含め、取り消しで元に戻す必要がある最後のページ。途中で DB が縮むと page_count より大きい
    last_needed: u32,
    originals: std.AutoHashMapUnmanaged(u32, Original) = .empty,
};

/// セーブポイントへ戻すための、ページの元の内容
const Original = union(enum) {
    memory: []u8,
    /// 一時ファイルの中の、ページ単位の位置
    record: u32,
};

/// 値は PRAGMA auto_vacuum の番号
pub const AutoVacuum = enum(u8) { none, full, incremental };

/// 値は PRAGMA synchronous の番号
pub const Synchronous = enum(u8) {
    off,
    /// WAL では、電源が落ちると直前のコミットを失うことがある。DB は壊れない
    normal,
    full,
};

const LockLevel = enum { none, shared, reserved, exclusive };

/// 書き込みトランザクションの間に書いているロールバックジャーナル。
/// 書き出しのたびに 1 つの区画 (ヘッダーとレコードの並び) を足す。区画は同期してから DB ファイルを書くので、
/// 途中で止まっても、同期済みの区画だけで DB を元に戻せる
const Journal = struct {
    file: os.File,
    /// 次の区画を書く位置
    position: u64 = 0,
    nonce: u32,
    /// 元の内容を書いたページ。添字はページ番号
    saved: std.DynamicBitSetUnmanaged,
};

pub const Pager = struct {
    gpa: Allocator,
    file: ?os.File,
    path: [:0]const u8,
    journal_path: [:0]const u8,
    wal_path: [:0]const u8,
    shared_path: [:0]const u8,
    statement_path: [:0]const u8,
    /// WAL モードの DB を一度読むと、閉じるまで開いたままにする。その間は DB ファイルの共有ロックも放さない
    wal: ?Wal = null,
    /// キャッシュの内容と一致する WAL の状態
    cached_header: Wal.Header = .{},
    /// コミット後の WAL がこのフレーム数以上なら、チェックポイントを行う。0 なら行わない
    auto_checkpoint: u32 = 1000,
    needs_checkpoint: bool = false,
    page_size: u32 = default_page_size,
    usable_size: u32 = default_page_size,
    page_count: u32 = 0,
    file_page_count: u32 = 0,
    lock: LockLevel = .none,
    readers: u32 = 0,
    in_write: bool = false,
    change_counter: u32 = 0,
    synchronous: Synchronous = .full,
    busy_timeout_ms: u32 = 0,
    cache_limit: u32 = 2000,
    /// 新しい DB を作るときと VACUUM のときに使う。null なら変更しない
    requested_auto_vacuum: ?AutoVacuum = null,
    /// ページの親子関係が変わるたびに増える。カーソルが位置を使い回せるかの判定に使う
    tree_version: u64 = 0,
    /// B 木のセルを書くか消すたびに増える。追記した rowid を次の行に使えるかの判定に使う
    cell_writes: u64 = 0,

    buckets: []?*Page = &.{},
    pages: std.ArrayList(*Page) = .empty,
    clock_hand: usize = 0,
    /// ページを組み直すときに、元の内容を置く領域
    scratch: []u8 = &.{},
    dirty_pages: std.ArrayList(*Page) = .empty,
    journal: ?Journal = null,
    /// コミット前の内容を書き出した最後のページ。書き出していなければ 0。
    /// 0 でない間は、DB ファイルと、変更済みでないキャッシュのページが、コミット前の内容を持つ
    spilled_page_count: u32 = 0,
    /// 次の書き出しを試すまでに読み込むページの数。
    /// 間を空けると、その間に使われたページを書き出しの対象から外せる
    spill_wait: u32 = 0,
    savepoints: std.ArrayList(Savepoint) = .empty,
    /// セーブポイントがメモリーに持つ元の内容の合計
    original_bytes: usize = 0,
    /// メモリーの上限を超えた元の内容を置く一時ファイル。開いたら Pager を閉じるまで使い回す
    statement_file: ?os.File = null,
    statement_records: u32 = 0,
    next_savepoint_id: u64 = 1,

    pub fn open(gpa: Allocator, path: []const u8, create: bool) Error!Pager {
        const is_memory = path.len == 0 or std.mem.eql(u8, path, ":memory:");
        const owned_path = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(owned_path);
        const journal_path = try std.mem.concatWithSentinel(gpa, u8, &.{ path, "-journal" }, 0);
        errdefer gpa.free(journal_path);
        const wal_path = try std.mem.concatWithSentinel(gpa, u8, &.{ path, "-wal" }, 0);
        errdefer gpa.free(wal_path);
        const shared_path = try std.mem.concatWithSentinel(gpa, u8, &.{ path, "-shm" }, 0);
        errdefer gpa.free(shared_path);
        const statement_path = try std.mem.concatWithSentinel(gpa, u8, &.{ path, "-stmtjrnl" }, 0);
        errdefer gpa.free(statement_path);
        return .{
            .statement_path = statement_path,
            .gpa = gpa,
            .file = if (is_memory) null else try os.File.open(owned_path, create),
            .path = owned_path,
            .journal_path = journal_path,
            .wal_path = wal_path,
            .shared_path = shared_path,
        };
    }

    /// 次に呼ぶまで有効な、bytes の複製を返す
    pub fn scratchCopy(self: *Pager, bytes: []const u8) Error![]u8 {
        if (self.scratch.len < bytes.len) self.scratch = try self.gpa.realloc(self.scratch, bytes.len);
        @memcpy(self.scratch[0..bytes.len], bytes);
        return self.scratch[0..bytes.len];
    }

    pub fn close(self: *Pager) void {
        if (self.in_write) self.rollback();
        if (self.activeWal()) |wal| {
            wal.endRead();
            self.removeWal() catch wal.close();
        }
        self.dropAllPages();
        self.pages.deinit(self.gpa);
        self.gpa.free(self.buckets);
        self.gpa.free(self.scratch);
        self.dirty_pages.deinit(self.gpa);
        self.savepoints.deinit(self.gpa);
        if (self.file) |file| file.close();
        if (self.statement_file) |file| file.close();
        self.gpa.free(self.statement_path);
        self.gpa.free(self.path);
        self.gpa.free(self.journal_path);
        self.gpa.free(self.wal_path);
        self.gpa.free(self.shared_path);
    }

    /// WASM では常に null とわかるので、WAL の処理はバイナリに入らない
    inline fn activeWal(self: *Pager) ?*Wal {
        if (os.is_wasm) return null;
        return if (self.wal) |*wal| wal else null;
    }

    // ---- キャッシュ ----

    pub fn get(self: *Pager, number: u32) Error!*Page {
        if (self.lookup(number)) |page| {
            page.pins += 1;
            page.recently_used = true;
            return page;
        }
        if (number == 0 or number > self.page_count) return error.Corrupt;
        return self.load(number);
    }

    /// キャッシュにないページを読み込む
    fn load(self: *Pager, number: u32) Error!*Page {
        const page = try self.addPage(number);
        errdefer self.removePage(page);
        if (number <= @max(self.file_page_count, self.spilled_page_count)) {
            try self.readCommitted(number, page.data);
        } else @memset(page.data, 0);
        page.pins = 1;
        return page;
    }

    /// 最後にコミットされた内容を読む。buffer はページより短くてもよい
    fn readCommitted(self: *Pager, number: u32, buffer: []u8) Error!void {
        if (self.activeWal()) |wal| {
            if (try wal.findFrame(number)) |frame| return wal.readFrame(frame, buffer);
        }
        const file = self.file orelse return error.Corrupt;
        const n = try file.read(buffer, self.pageOffset(number));
        @memset(buffer[n..], 0);
    }

    pub fn release(_: *Pager, page: *Page) void {
        page.pins -= 1;
    }

    fn pageOffset(self: *const Pager, number: u32) u64 {
        return @as(u64, number - 1) * self.page_size;
    }

    fn lookup(self: *const Pager, number: u32) ?*Page {
        if (self.buckets.len == 0) return null;
        var candidate = self.buckets[number & (self.buckets.len - 1)];
        while (candidate) |page| : (candidate = page.hash_next) {
            if (page.number == number) return page;
        }
        return null;
    }

    fn addPage(self: *Pager, number: u32) Error!*Page {
        if (self.file != null and self.pages.items.len >= self.cache_limit) {
            self.evictOne();
            self.evictOne();
            // 変更済みでないページを追い出せる間は書き出さない。書き出すと、コミットまでほかの接続が読めなくなる
            if (self.pages.items.len >= self.cache_limit) {
                if (self.spill_wait > 0) {
                    self.spill_wait -= 1;
                } else if (self.dirty_pages.items.len >= self.cache_limit / 2) {
                    // 書き出せなくても、キャッシュが上限を超えるだけで続けられる。そのときは次に試すまでの間を長くする
                    self.spill_wait = if (self.spill()) |_| self.spillBatch() else |_| self.cache_limit;
                    self.evictOne();
                    self.evictOne();
                }
            }
        }
        if (self.pages.items.len >= self.buckets.len) try self.growBuckets();
        try self.pages.ensureUnusedCapacity(self.gpa, 1);
        const page = try self.gpa.create(Page);
        errdefer self.gpa.destroy(page);
        page.* = .{ .number = number, .data = try self.gpa.alloc(u8, self.page_size) };
        self.pages.appendAssumeCapacity(page);
        self.linkPage(page);
        return page;
    }

    fn linkPage(self: *Pager, page: *Page) void {
        const bucket = &self.buckets[page.number & (self.buckets.len - 1)];
        page.hash_next = bucket.*;
        bucket.* = page;
    }

    fn growBuckets(self: *Pager) Error!void {
        const grown = try self.gpa.alloc(?*Page, @max(64, self.buckets.len * 2));
        @memset(grown, null);
        self.gpa.free(self.buckets);
        self.buckets = grown;
        for (self.pages.items) |page| self.linkPage(page);
    }

    fn evictOne(self: *Pager) void {
        const max_steps = 64;
        for (0..max_steps) |_| {
            if (self.pages.items.len == 0) return;
            if (self.clock_hand >= self.pages.items.len) self.clock_hand = 0;
            const page = self.pages.items[self.clock_hand];
            if (page.pins == 0 and !page.dirty) {
                if (!page.recently_used) return self.removePageAt(self.clock_hand);
                page.recently_used = false;
            }
            self.clock_hand += 1;
        }
    }

    fn removePage(self: *Pager, page: *Page) void {
        self.removePageAt(self.pageIndex(page));
    }

    fn removePageAt(self: *Pager, index: usize) void {
        const page = self.pages.swapRemove(index);
        var link = &self.buckets[page.number & (self.buckets.len - 1)];
        while (link.*) |candidate| : (link = &candidate.hash_next) {
            if (candidate == page) {
                link.* = page.hash_next;
                break;
            }
        }
        self.gpa.free(page.data);
        self.gpa.destroy(page);
    }

    fn dropAllPages(self: *Pager) void {
        self.tree_version += 1;
        for (self.pages.items) |page| {
            self.gpa.free(page.data);
            self.gpa.destroy(page);
        }
        self.pages.clearRetainingCapacity();
        self.dirty_pages.clearRetainingCapacity();
        @memset(self.buckets, null);
    }

    // ---- 読み取りトランザクション ----

    pub fn beginRead(self: *Pager) Error!void {
        if (self.readers == 0 and !self.in_write) try self.retryWhileBusy(enterShared);
        self.readers += 1;
    }

    /// 続けて beginWrite を呼ぶときに使う。読み取りを始める前なら、書き込みの権利が空くまで待てる
    pub fn beginReadForWrite(self: *Pager) Error!void {
        if (self.readers == 0 and !self.in_write) try self.retryWhileBusy(enterReserved);
        self.readers += 1;
    }

    pub fn endRead(self: *Pager) void {
        self.readers -= 1;
        self.unlockIfIdle();
    }

    fn unlockIfIdle(self: *Pager) void {
        if (self.readers != 0 or self.in_write) return;
        if (self.activeWal()) |wal| {
            if (self.lock == .reserved) wal.unlockWrite();
            self.lock = .shared;
            wal.endRead();
            if (!self.needs_checkpoint) return;
            self.needs_checkpoint = false;
            // 失敗しても WAL に残るので、次の機会にやり直せる
            _ = wal.checkpoint(.passive, 0, self.synchronous != .off) catch {};
            return;
        }
        if (self.file) |file| file.lock(.none, pending_byte, shared_size + 2) catch {};
        self.lock = .none;
    }

    fn retryWhileBusy(self: *Pager, comptime attempt: fn (*Pager) Error!void) Error!void {
        const interval_ms = 5;
        var waited_ms: u32 = 0;
        while (true) {
            attempt(self) catch |err| {
                if (err != error.Busy or waited_ms >= self.busy_timeout_ms) return err;
                os.sleepMs(interval_ms);
                waited_ms += interval_ms;
                continue;
            };
            return;
        }
    }

    /// 取れなければ全てのロックを放す。持ったまま待つと、他のプロセスのコミットを止めてしまう
    fn enterShared(self: *Pager) Error!void {
        const file = self.file orelse return;
        if (self.activeWal()) |wal| return self.enterWal(wal);
        try self.tryLockShared();
        self.lock = .shared;
        errdefer self.unlockIfIdle();
        if (os.exists(self.journal_path)) try self.recoverHotJournal(file);
        var header: [100]u8 = undefined;
        const n = try file.read(&header, 0);
        if (n < header.len or header[19] != 2) return self.loadHeader(header[0..n], null);
        if (os.is_wasm) return error.Unsupported;
        self.wal = try .open(self.gpa, file, self.wal_path, self.shared_path);
        self.cached_header = .{};
        if (self.activeWal()) |wal| try self.enterWal(wal);
    }

    fn enterWal(self: *Pager, wal: *Wal) Error!void {
        try wal.beginRead();
        if (wal.header.equals(&self.cached_header)) return;
        errdefer wal.endRead();
        self.dropAllPages();
        self.cached_header = .{};
        var header: [100]u8 = undefined;
        try self.readCommitted(1, &header);
        try self.loadHeader(&header, if (wal.header.page_count != 0) wal.header.page_count else null);
        if (wal.header.last_frame != 0 and wal.pageSize() != self.page_size) return error.Corrupt;
        self.cached_header = wal.header;
    }

    /// 他に開いている接続がなければ、全て書き戻して WAL のファイルを消す。成功すると、DB ファイルの排他ロックを持ったままになる
    fn removeWal(self: *Pager) Error!void {
        const file = self.file orelse return;
        const wal = self.activeWal() orelse return;
        self.tryLockExclusive() catch |err| {
            file.lock(.none, pending_byte, 1) catch {};
            return err;
        };
        errdefer {
            file.lock(.shared, shared_first, shared_size) catch {};
            file.lock(.none, pending_byte, 1) catch {};
        }
        try self.enterWal(wal);
        wal.endRead();
        const result = try wal.checkpoint(.passive, 0, self.synchronous != .off);
        if (result.is_busy or result.backfilled_frames != result.log_frames) return error.Busy;
        wal.close();
        self.wal = null;
        self.lock = .exclusive;
        os.delete(self.shared_path) catch {};
        os.delete(self.wal_path) catch {};
    }

    /// 続けて setFormatVersion と commit を呼ぶ。それまで他の接続は DB を開けない
    pub fn leaveWal(self: *Pager) Error!void {
        try self.retryWhileBusy(removeWal);
        self.in_write = true;
        errdefer self.rollback();
        // 残っていると、次に開いた SQLite が古い内容を書き戻す
        if (os.exists(self.wal_path)) return error.Io;
    }

    /// 2 なら WAL、1 ならロールバックジャーナルを使う DB になる
    pub fn setFormatVersion(self: *Pager, version: u8) Error!void {
        const page = try self.get(1);
        defer self.release(page);
        try self.write(page);
        @memset(page.data[18..20], version);
    }

    /// 読み取りも書き込みもしていないときだけ呼べる
    pub fn usesWal(self: *Pager) Error!bool {
        try self.beginRead();
        defer self.endRead();
        return self.activeWal() != null;
    }

    /// 読み取りも書き込みもしていないときだけ呼べる
    pub fn checkpoint(self: *Pager, mode: wal_module.CheckpointMode) Error!wal_module.CheckpointResult {
        _ = try self.usesWal();
        const wal = self.activeWal() orelse return .{ .is_busy = false };
        return wal.checkpoint(mode, self.busy_timeout_ms, self.synchronous != .off);
    }

    fn enterReserved(self: *Pager) Error!void {
        if (self.activeWal()) |wal| {
            if (self.file.?.read_only) return error.ReadOnly;
            // 先に書き込みロックを取れば、読み取った内容が古くなることはない
            try wal.lockWrite();
            self.lock = .reserved;
            errdefer self.unlockIfIdle();
            return self.enterShared();
        }
        try self.enterShared();
        errdefer self.unlockIfIdle();
        try self.tryLockReserved();
    }

    fn tryLockShared(self: *Pager) Error!void {
        const file = self.file orelse return;
        try file.lock(.shared, pending_byte, 1);
        defer file.lock(.none, pending_byte, 1) catch {};
        try file.lock(.shared, shared_first, shared_size);
    }

    /// known_page_count が null なら、ファイルの大きさからページ数を求める
    fn loadHeader(self: *Pager, header: []const u8, known_page_count: ?u32) Error!void {
        if (header.len == 0) {
            if (self.page_count != 0) self.dropAllPages();
            self.page_count = 0;
            self.file_page_count = 0;
            return;
        }
        if (header.len < 100 or !std.mem.eql(u8, header[0..16], header_magic)) return error.NotADatabase;
        const counter = std.mem.readInt(u32, header[24..28], .big);
        const raw_page_size = std.mem.readInt(u16, header[16..18], .big);
        const page_size: u32 = if (raw_page_size == 1) 65536 else raw_page_size;
        if (page_size < 512 or !std.math.isPowerOfTwo(page_size)) return error.NotADatabase;
        const encoding = std.mem.readInt(u32, header[56..60], .big);
        if (header[18] > 2 or header[19] > 2 or encoding > 1) return error.Unsupported;

        const file_pages: u32 = known_page_count orelse @intCast(try self.file.?.size() / page_size);
        const header_pages = std.mem.readInt(u32, header[28..32], .big);
        const is_header_count_valid = header_pages != 0 and counter == std.mem.readInt(u32, header[92..96], .big);
        const page_count = if (is_header_count_valid) header_pages else file_pages;
        if (page_count > file_pages) return error.Corrupt;

        if (counter != self.change_counter or page_size != self.page_size or page_count != self.page_count) {
            self.dropAllPages();
        }
        self.change_counter = counter;
        self.page_size = page_size;
        self.usable_size = page_size - header[20];
        if (self.usable_size < 480) return error.Corrupt;
        self.page_count = page_count;
        self.file_page_count = page_count;
    }

    // ---- 書き込みトランザクション ----

    pub fn beginWrite(self: *Pager) Error!void {
        if (self.in_write) return;
        if (self.readers == 0) try self.retryWhileBusy(enterReserved) else if (self.lock == .shared) try self.tryLockReserved();
        self.in_write = true;
        errdefer self.rollback();
        if (self.file == null) _ = try self.pushSavepoint();
        if (self.page_count == 0) try self.initializeDatabase();
    }

    fn tryLockReserved(self: *Pager) Error!void {
        const file = self.file orelse return;
        if (file.read_only) return error.ReadOnly;
        if (self.activeWal()) |wal| try wal.upgradeToWrite() else try file.lock(.exclusive, reserved_byte, 1);
        self.lock = .reserved;
    }

    fn tryLockExclusive(self: *Pager) Error!void {
        const file = self.file orelse return;
        try file.lock(.exclusive, pending_byte, 1);
        try file.lock(.exclusive, shared_first, shared_size);
    }

    fn initializeDatabase(self: *Pager) Error!void {
        const page = try self.allocateAtEnd();
        defer self.release(page);
        const header = page.data[0..100];
        @memcpy(header[0..16], header_magic);
        page.writeInt(u16, 16, if (self.page_size == 65536) 1 else @intCast(self.page_size));
        @memcpy(header[18..24], &[_]u8{ 1, 1, 0, 64, 32, 32 });
        page.writeInt(u32, @intFromEnum(HeaderField.schema_format), 4);
        page.writeInt(u32, @intFromEnum(HeaderField.text_encoding), 1);
        const mode = self.requested_auto_vacuum orelse .none;
        page.writeInt(u32, @intFromEnum(HeaderField.largest_root), @intFromBool(mode != .none));
        page.writeInt(u32, @intFromEnum(HeaderField.is_incremental), @intFromBool(mode == .incremental));
        self.usable_size = self.page_size;
    }

    pub fn allocateAtEnd(self: *Pager) Error!*Page {
        const has_map = try self.hasPointerMap();
        while (true) {
            self.page_count += 1;
            if (self.page_count == self.lockPage()) self.page_count += 1;
            const page = try self.get(self.page_count);
            errdefer self.release(page);
            try self.write(page);
            @memset(page.data, 0);
            page.is_verified = false;
            if (!has_map or self.mapPageOf(page.number) != page.number) return page;
            self.release(page);
        }
    }

    // ---- ポインタマップの配置 ----

    pub fn autoVacuum(self: *Pager) Error!AutoVacuum {
        if (!try self.hasPointerMap()) return .none;
        return if (try self.headerField(.is_incremental) != 0) .incremental else .full;
    }

    pub fn hasPointerMap(self: *Pager) Error!bool {
        return try self.headerField(.largest_root) != 0;
    }

    /// ロックに使うバイトがあり、データを置けないページ
    pub fn lockPage(self: *const Pager) u32 {
        return pending_byte / self.page_size + 1;
    }

    /// number の親を記録するページ。ページ 1 には親がないので 0
    pub fn mapPageOf(self: *const Pager, number: u32) u32 {
        if (number < 2) return 0;
        const pages_per_map = self.usable_size / 5 + 1;
        const map = (number - 2) / pages_per_map * pages_per_map + 2;
        return if (map == self.lockPage()) map + 1 else map;
    }

    /// auto_vacuum が有効な DB で、木やオーバーフローに使えないページか
    pub fn isReserved(self: *const Pager, number: u32) bool {
        return number == self.lockPage() or (number >= 2 and self.mapPageOf(number) == number);
    }

    /// ページを変更する前に必ず呼ぶ。セーブポイント用に元の内容を退避する
    pub fn write(self: *Pager, page: *Page) Error!void {
        if (self.savepoints.lastPtr()) |savepoint| {
            if (page.saved_in < savepoint.id) {
                if (page.number <= savepoint.last_needed) {
                    const entry = try savepoint.originals.getOrPut(self.gpa, page.number);
                    if (!entry.found_existing) {
                        errdefer savepoint.originals.removeByPtr(entry.key_ptr);
                        entry.value_ptr.* = try self.saveOriginal(page.data);
                    }
                }
                page.saved_in = savepoint.id;
            }
        }
        try self.markDirty(page);
    }

    fn markDirty(self: *Pager, page: *Page) Error!void {
        if (page.dirty) return;
        try self.dirty_pages.append(self.gpa, page);
        page.dirty = true;
    }

    pub fn commit(self: *Pager) Error!void {
        if (!self.in_write) return;
        if (self.dirty_pages.items.len != 0 or self.spilled_page_count != 0) {
            if (self.activeWal()) |wal| {
                // 他の接続は WAL の状態で変更に気づくので、ページ 1 を毎回書く必要はない
                const is_first_dirty = if (self.lookup(1)) |first| first.dirty else false;
                const needs_stamp = is_first_dirty or self.page_count != self.file_page_count;
                if (needs_stamp) try self.stampHeader();
                try self.commitToWal(wal);
                if (needs_stamp) self.change_counter +%= 1;
            } else {
                try self.stampHeader();
                if (self.file) |file| try self.commitToFile(file);
            }
        }
        for (self.dirty_pages.items) |page| page.dirty = false;
        self.dirty_pages.clearRetainingCapacity();
        self.file_page_count = self.page_count;
        self.finishWrite();
    }

    fn stampHeader(self: *Pager) Error!void {
        const page = try self.get(1);
        defer self.release(page);
        try self.write(page);
        const counter = self.change_counter +% 1;
        page.writeInt(u32, @intFromEnum(HeaderField.change_counter), counter);
        page.writeInt(u32, @intFromEnum(HeaderField.page_count), self.page_count);
        page.writeInt(u32, @intFromEnum(HeaderField.version_valid_for), counter);
        page.writeInt(u32, @intFromEnum(HeaderField.sqlite_version), sqlite_version_number);
    }

    fn sortDirtyPages(self: *Pager) void {
        std.mem.sortUnstable(*Page, self.dirty_pages.items, {}, struct {
            fn lessThan(_: void, a: *Page, b: *Page) bool {
                return a.number < b.number;
            }
        }.lessThan);
    }

    fn commitToWal(self: *Pager, wal: *Wal) Error!void {
        self.sortDirtyPages();
        var pages: []const *Page = self.dirty_pages.items;
        while (pages.len > 0 and pages[pages.len - 1].number > self.page_count) pages.len -= 1;
        // 書き出したフレームは、コミットのフレームが続かなければ捨てられる。
        // 変更済みのページが残っていなければ、ページ 1 をコミットのフレームにする
        var first: [1]*Page = undefined;
        if (pages.len == 0) {
            if (self.spilled_page_count == 0) return;
            first[0] = try self.get(1);
            pages = &first;
        }
        defer if (pages.ptr == &first) self.release(first[0]);
        try wal.append(pages, self.page_count, .{
            .syncs_header = self.synchronous != .off,
            .syncs_commit = self.synchronous == .full,
        });
        self.cached_header = wal.header;
        self.needs_checkpoint = self.auto_checkpoint != 0 and wal.header.last_frame >= self.auto_checkpoint;
    }

    /// 失敗したら、呼び出し側が rollback を呼ぶ。DB ファイルはそこでジャーナルから戻す
    fn commitToFile(self: *Pager, file: os.File) Error!void {
        self.sortDirtyPages();
        try self.journalSegment(file, true);
        if (self.lock != .exclusive) {
            self.retryWhileBusy(tryLockExclusive) catch |err| {
                file.lock(.none, pending_byte, 1) catch {};
                return err;
            };
            self.lock = .exclusive;
        }
        const file_end = @max(self.file_page_count, self.spilled_page_count);
        self.spilled_page_count = @max(self.spilled_page_count, self.page_count);
        for (self.dirty_pages.items) |page| {
            if (page.number <= self.page_count) try file.write(page.data, self.pageOffset(page.number));
        }
        if (self.page_count < file_end) try file.truncate(self.pageOffset(self.page_count + 1));
        if (self.synchronous != .off) try file.sync();
        self.closeJournal();
        try os.delete(self.journal_path);
        if (self.synchronous != .off) os.syncParentDirectory(self.path);
        self.change_counter +%= 1;
    }

    /// 変更済みで使用中でないページを DB ファイルへ書き出し、キャッシュから追い出せるようにする。
    /// 書き出した後は、コミットかロールバックまで排他ロックを持つ
    fn spill(self: *Pager) Error!void {
        const file = self.file orelse return;
        if (!self.in_write) return;
        self.sortDirtyPages();
        const wal = self.activeWal();
        if (wal == null) {
            // ジャーナルを同期してから排他ロックを取る。同期の間は、ほかの接続がまだ読める。
            // journalSegment は番号順に並んだ一覧を読むので、下で並べ替える前に呼ぶ
            try self.journalSegment(file, false);
            if (self.lock != .exclusive) {
                self.tryLockExclusive() catch |err| {
                    file.lock(.none, pending_byte, 1) catch {};
                    return err;
                };
                self.lock = .exclusive;
            }
        }
        const dirty = self.dirty_pages.items;
        // 次に試すまでに読み込む数だけ空けば足りる。多く書くと、同じページを何度も書くことになる
        const budget = self.spillBatch();
        var count: usize = 0;
        for (dirty, 0..) |page, i| {
            if (count == budget) break;
            if (!self.canSpill(page)) continue;
            std.mem.swap(*Page, &dirty[count], &dirty[i]);
            count += 1;
        }
        const chosen = dirty[0..count];
        if (wal) |log| {
            if (count > 0) try log.append(chosen, 0, .{ .syncs_header = self.synchronous != .off, .syncs_commit = false });
        } else {
            for (chosen) |page| {
                // 途中で失敗しても、ここまでに書いたページをロールバックで戻せるようにする
                self.spilled_page_count = @max(self.spilled_page_count, page.number);
                try file.write(page.data, self.pageOffset(page.number));
            }
        }
        // 全て書けてから印を外す。途中で失敗したら、どのページも変更済みのまま残る
        for (chosen) |page| {
            self.spilled_page_count = @max(self.spilled_page_count, page.number);
            page.dirty = false;
        }
        // 残したページは、次の書き出しまでに使われなければ対象になる
        for (dirty[count..]) |page| page.recently_used = false;
        std.mem.copyForwards(*Page, dirty[0 .. dirty.len - count], dirty[count..]);
        self.dirty_pages.items.len -= count;
    }

    /// 1 回に書き出すページの数。書き出しのたびにジャーナルを同期するので、小さいキャッシュでも少なくしすぎない
    fn spillBatch(self: *const Pager) u32 {
        return @max(self.cache_limit / 8, 16);
    }

    /// 使用中のページは、write を呼び直さずに書き換えられることがあるので書き出さない。
    /// 前の書き出しの後に使われたページも残す。すぐにまた書き換えられることが多い
    fn canSpill(self: *const Pager, page: *const Page) bool {
        return page.pins == 0 and !page.recently_used and page.number <= self.page_count;
    }

    /// まだ書いていない元の内容を、1 つの区画としてジャーナルに足して同期する。
    /// dirty_pages は番号順に並んでいること。is_commit なら、切り詰めで消えるページの内容も書く
    fn journalSegment(self: *Pager, file: os.File, is_commit: bool) Error!void {
        if (self.journal == null) {
            const journal_file = try os.File.open(self.journal_path, true);
            errdefer journal_file.close();
            if (journal_file.read_only) return error.CantOpen;
            self.journal = .{
                .file = journal_file,
                .nonce = @truncate(os.randomSeed()),
                .saved = try .initEmpty(self.gpa, self.file_page_count + 1),
            };
        }
        const journal = &self.journal.?;

        var numbers: std.ArrayList(u32) = .empty;
        defer numbers.deinit(self.gpa);
        for (self.dirty_pages.items) |page| {
            if (page.number > self.file_page_count) break;
            if (!journal.saved.isSet(page.number)) try numbers.append(self.gpa, page.number);
        }
        if (is_commit) {
            var number = self.page_count + 1;
            while (number <= self.file_page_count) : (number += 1) {
                if (journal.saved.isSet(number)) continue;
                if (self.lookup(number)) |page| if (page.dirty) continue;
                try numbers.append(self.gpa, number);
            }
        }
        // 最初の区画は、レコードがなくても書く。復旧のときに、ファイルを元の大きさへ切り詰めるのに使う
        const is_first = journal.position == 0;
        if (numbers.items.len == 0 and !is_first) return;

        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.gpa);
        try buffer.resize(self.gpa, journal_sector_size);
        @memset(buffer.items, 0);
        var offset = journal.position;
        const flush_threshold = 256 * 1024;
        for (numbers.items) |number| {
            try self.appendJournalRecord(file, &buffer, number, journal.nonce);
            if (buffer.items.len >= flush_threshold) {
                try journal.file.write(buffer.items, offset);
                offset += buffer.items.len;
                buffer.clearRetainingCapacity();
            }
        }
        try journal.file.write(buffer.items, offset);
        offset += buffer.items.len;

        // ヘッダーは最後に書く。それまでは区画がないものとして読まれる
        var header: [28]u8 = undefined;
        @memcpy(header[0..8], &journal_magic);
        std.mem.writeInt(u32, header[8..12], @intCast(numbers.items.len), .big);
        std.mem.writeInt(u32, header[12..16], journal.nonce, .big);
        std.mem.writeInt(u32, header[16..20], self.file_page_count, .big);
        std.mem.writeInt(u32, header[20..24], journal_sector_size, .big);
        std.mem.writeInt(u32, header[24..28], self.page_size, .big);
        try journal.file.write(&header, journal.position);
        if (self.synchronous != .off) {
            try journal.file.sync();
            if (is_first) os.syncParentDirectory(self.path);
        }
        journal.position = std.mem.alignForward(u64, offset, journal_sector_size);
        for (numbers.items) |number| journal.saved.set(number);
    }

    fn closeJournal(self: *Pager) void {
        const journal = if (self.journal) |*open_journal| open_journal else return;
        journal.file.close();
        journal.saved.deinit(self.gpa);
        self.journal = null;
    }

    fn appendJournalRecord(self: *Pager, file: os.File, buffer: *std.ArrayList(u8), number: u32, nonce: u32) Error!void {
        const record = try buffer.addManyAsSlice(self.gpa, self.page_size + 8);
        std.mem.writeInt(u32, record[0..4], number, .big);
        const content = record[4..][0..self.page_size];
        const n = try file.read(content, self.pageOffset(number));
        @memset(content[n..], 0);
        std.mem.writeInt(u32, record[4 + self.page_size ..][0..4], journalChecksum(content, nonce), .big);
    }

    fn journalChecksum(content: []const u8, nonce: u32) u32 {
        var sum = nonce;
        var i = content.len - 200;
        while (i > 0) : (i -|= 200) sum +%= content[i];
        return sum;
    }

    fn recoverHotJournal(self: *Pager, file: os.File) Error!void {
        if (try file.heldLock(reserved_byte, 1) != .none) return;
        if (file.read_only) return error.ReadOnly;
        try self.tryLockExclusive();
        defer {
            file.lock(.shared, shared_first, shared_size) catch {};
            file.lock(.none, pending_byte, 1) catch {};
        }
        if (os.exists(self.journal_path)) try self.playJournal(file);
    }

    fn playJournal(self: *Pager, file: os.File) Error!void {
        const journal = try os.File.open(self.journal_path, false);
        defer journal.close();
        const journal_size = try journal.size();
        var position: u64 = 0;
        var is_first_segment = true;
        while (position + 28 <= journal_size) {
            var header: [28]u8 = undefined;
            if (try journal.read(&header, position) != 28) break;
            if (!std.mem.eql(u8, header[0..8], &journal_magic)) break;
            const record_count = std.mem.readInt(u32, header[8..12], .big);
            const nonce = std.mem.readInt(u32, header[12..16], .big);
            const sector_size = std.mem.readInt(u32, header[20..24], .big);
            const page_size = std.mem.readInt(u32, header[24..28], .big);
            if (page_size < 512 or page_size > 65536 or !std.math.isPowerOfTwo(page_size) or sector_size < 28) break;
            if (is_first_segment) try file.truncate(@as(u64, std.mem.readInt(u32, header[16..20], .big)) * page_size);
            is_first_segment = false;
            position += sector_size;

            const record = try self.gpa.alloc(u8, page_size + 8);
            defer self.gpa.free(record);
            const is_count_unknown = record_count == 0xffffffff;
            var remaining = record_count;
            while (is_count_unknown or remaining > 0) : (remaining -%= 1) {
                if (try journal.read(record, position) != record.len) break;
                const number = std.mem.readInt(u32, record[0..4], .big);
                const content = record[4..][0..page_size];
                const checksum = std.mem.readInt(u32, record[4 + page_size ..][0..4], .big);
                if (number == 0 or checksum != journalChecksum(content, nonce)) break;
                try file.write(content, @as(u64, number - 1) * page_size);
                position += record.len;
            }
            position = std.mem.alignForward(u64, position, sector_size);
        }
        try file.sync();
        try os.delete(self.journal_path);
        os.syncParentDirectory(self.path);
    }

    pub fn rollback(self: *Pager) void {
        if (!self.in_write) return;
        self.tree_version += 1;
        if (self.file == null) {
            // メモリ上の DB では、ページを読み込まないので失敗しない
            self.rollbackToSavepoint(0) catch {};
            for (self.dirty_pages.items) |page| page.dirty = false;
            self.dirty_pages.clearRetainingCapacity();
        } else if (self.spilled_page_count == 0) {
            if (self.journal != null) {
                self.closeJournal();
                os.delete(self.journal_path) catch {};
            }
            while (self.dirty_pages.pop()) |page| {
                page.dirty = false;
                self.discard(self.pageIndex(page));
            }
            self.page_count = self.file_page_count;
        } else {
            if (self.activeWal()) |wal| wal.undo() else {
                self.closeJournal();
                // 戻せなければジャーナルがファイルに残り、次に開いたときに復旧する
                self.playJournal(self.file.?) catch {};
            }
            self.spilled_page_count = 0;
            self.page_count = self.file_page_count;
            // 書き出したページは、変更済みの印がなくてもコミット前の内容を持つ
            self.dirty_pages.clearRetainingCapacity();
            var i = self.pages.items.len;
            while (i > 0) {
                i -= 1;
                self.pages.items[i].dirty = false;
                self.discard(i);
            }
        }
        self.finishWrite();
    }

    fn pageIndex(self: *const Pager, page: *Page) usize {
        return std.mem.findScalar(*Page, self.pages.items, page).?;
    }

    /// キャッシュのページを、最後にコミットされた内容に戻す。使用中でなければキャッシュから外す
    fn discard(self: *Pager, index: usize) void {
        const page = self.pages.items[index];
        if (page.pins == 0) return self.removePageAt(index);
        page.saved_in = 0;
        page.is_verified = false;
        self.readCommitted(page.number, page.data) catch @memset(page.data, 0);
    }

    fn finishWrite(self: *Pager) void {
        self.spilled_page_count = 0;
        self.spill_wait = 0;
        while (self.savepoints.pop()) |popped| {
            var savepoint = popped;
            self.freeOriginals(&savepoint);
        }
        self.in_write = false;
        if (self.file) |file| {
            if (self.activeWal()) |wal| {
                if (self.readers > 0) {
                    wal.unlockWrite();
                    self.lock = .shared;
                }
            } else if (self.readers > 0) {
                file.lock(.shared, shared_first, shared_size) catch {};
                file.lock(.none, pending_byte, 2) catch {};
                self.lock = .shared;
            }
        }
        self.unlockIfIdle();
    }

    // ---- セーブポイント ----

    fn saveOriginal(self: *Pager, data: []const u8) Error!Original {
        const memory_limit = @as(usize, @max(self.cache_limit / 8, 16)) * self.page_size;
        if (self.file != null and self.original_bytes >= memory_limit) {
            // 一時ファイルを使えないときは、上限を超えてメモリーに置く
            if (self.appendStatementRecord(data)) |record| return .{ .record = record } else |_| {}
        }
        const copy = try self.gpa.dupe(u8, data);
        self.original_bytes += copy.len;
        return .{ .memory = copy };
    }

    fn appendStatementRecord(self: *Pager, data: []const u8) Error!u32 {
        const file = self.statement_file orelse opened: {
            const opened = try os.File.open(self.statement_path, true);
            // 名前を消しておくと、プロセスが途中で終わってもファイルが残らない
            os.delete(self.statement_path) catch {};
            self.statement_file = opened;
            break :opened opened;
        };
        try file.write(data, @as(u64, self.statement_records) * self.page_size);
        self.statement_records += 1;
        return self.statement_records - 1;
    }

    fn restoreOriginal(self: *Pager, original: Original, data: []u8) Error!void {
        switch (original) {
            .memory => |bytes| @memcpy(data, bytes),
            .record => |record| {
                const file = self.statement_file orelse return error.Io;
                if (try file.read(data, @as(u64, record) * self.page_size) != data.len) return error.Io;
            },
        }
    }

    /// 返り値は rollbackToSavepoint / releaseSavepoint に渡す深さ
    pub fn pushSavepoint(self: *Pager) Error!usize {
        const outer_needed = if (self.savepoints.lastPtr()) |outer| outer.last_needed else 0;
        try self.savepoints.append(self.gpa, .{
            .id = self.next_savepoint_id,
            .page_count = self.page_count,
            .last_needed = @max(self.page_count, outer_needed),
        });
        self.next_savepoint_id += 1;
        return self.savepoints.items.len - 1;
    }

    pub fn releaseSavepoint(self: *Pager, depth: usize) Error!void {
        while (self.savepoints.items.len > depth) {
            var inner = self.savepoints.items[self.savepoints.items.len - 1];
            if (self.savepoints.items.len >= 2) {
                const outer = &self.savepoints.items[self.savepoints.items.len - 2];
                try outer.originals.ensureUnusedCapacity(self.gpa, inner.originals.count());
                var entries = inner.originals.iterator();
                while (entries.next()) |entry| {
                    const is_needed = entry.key_ptr.* <= outer.last_needed and !outer.originals.contains(entry.key_ptr.*);
                    if (!is_needed) continue;
                    outer.originals.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                    entry.value_ptr.* = .{ .record = 0 };
                }
            }
            _ = self.savepoints.pop();
            self.freeOriginals(&inner);
        }
    }

    /// 指定した深さのセーブポイントは有効なまま残る。
    /// 失敗したら途中まで戻した状態が残るので、呼び出し側はトランザクション全体を取り消す
    pub fn rollbackToSavepoint(self: *Pager, depth: usize) Error!void {
        self.tree_version += 1;
        while (self.savepoints.items.len > depth) {
            const savepoint = &self.savepoints.items[self.savepoints.items.len - 1];
            var entries = savepoint.originals.iterator();
            while (entries.next()) |entry| {
                // 書き出してキャッシュから外したページは、読み込んでから戻す
                const cached = self.lookup(entry.key_ptr.*);
                const page = cached orelse if (self.spilled_page_count != 0) try self.load(entry.key_ptr.*) else continue;
                defer if (cached == null) self.release(page);
                try self.markDirty(page);
                try self.restoreOriginal(entry.value_ptr.*, page.data);
                page.saved_in = 0;
                page.is_verified = false;
            }
            self.page_count = savepoint.page_count;
            self.freeOriginals(savepoint);
            if (self.savepoints.items.len == depth + 1) break;
            _ = self.savepoints.pop();
        }
        const last_needed = if (self.savepoints.lastPtr()) |remaining| remaining.last_needed else self.page_count;
        var i = self.dirty_pages.items.len;
        while (i > 0) {
            i -= 1;
            const page = self.dirty_pages.items[i];
            if (page.number <= last_needed) continue;
            _ = self.dirty_pages.swapRemove(i);
            page.dirty = false;
            if (page.pins == 0) self.removePage(page);
        }
    }

    fn freeOriginals(self: *Pager, savepoint: *Savepoint) void {
        var values = savepoint.originals.valueIterator();
        while (values.next()) |original| switch (original.*) {
            .memory => |bytes| {
                self.original_bytes -= bytes.len;
                self.gpa.free(bytes);
            },
            .record => {},
        };
        savepoint.originals.deinit(self.gpa);
        savepoint.originals = .empty;
        // 残っているセーブポイントが一時ファイルの内容を指していることがある。全部なくなったら先頭から使い直す
        if (self.savepoints.items.len == 0) self.statement_records = 0;
    }

    // ---- ヘッダー ----

    pub fn headerField(self: *Pager, field: HeaderField) Error!u32 {
        if (self.page_count == 0) return 0;
        const page = try self.get(1);
        defer self.release(page);
        return page.readInt(u32, @intFromEnum(field));
    }

    pub fn setHeaderField(self: *Pager, field: HeaderField, value: u32) Error!void {
        const page = try self.get(1);
        defer self.release(page);
        try self.write(page);
        page.writeInt(u32, @intFromEnum(field), value);
    }

    /// まだページがない DB だけで使える
    pub fn setPageSize(self: *Pager, page_size: u32) void {
        self.dropAllPages();
        self.page_size = page_size;
        self.usable_size = page_size;
    }

    /// 各ページの末尾に使わない領域を残す。木を作る前だけ呼べる
    pub fn reserveBytes(self: *Pager, size: u32) Error!void {
        const page = try self.get(1);
        defer self.release(page);
        try self.write(page);
        page.data[20] = @intCast(size);
        self.usable_size = self.page_size - size;
    }

    /// 書き込みトランザクションの中で、全てのページを other の内容に置き換える
    pub fn replaceContent(self: *Pager, other: *Pager) Error!void {
        self.tree_version += 1;
        const format_version: u8 = if (self.activeWal() != null) 2 else 1;
        while (self.page_count < other.page_count) self.release(try self.allocateAtEnd());
        for (1..other.page_count + 1) |number| {
            const source = try other.get(@intCast(number));
            defer other.release(source);
            const page = try self.get(@intCast(number));
            defer self.release(page);
            try self.write(page);
            @memcpy(page.data, source.data);
            page.is_verified = false;
        }
        self.page_count = other.page_count;
        try self.setFormatVersion(format_version);
    }

    // ---- バイト列との変換 ----

    pub fn serialize(self: *Pager, gpa: Allocator) Error![]u8 {
        const bytes = try gpa.alloc(u8, @as(usize, self.page_count) * self.page_size);
        errdefer gpa.free(bytes);
        for (0..self.page_count) |i| {
            const page = try self.get(@intCast(i + 1));
            defer self.release(page);
            @memcpy(bytes[i * self.page_size ..][0..self.page_size], page.data);
        }
        return bytes;
    }

    /// メモリ上の DB の内容を置き換える
    pub fn deserialize(self: *Pager, bytes: []const u8) Error!void {
        if (self.file != null or self.in_write or self.readers != 0) return error.Unsupported;
        if (bytes.len < 512 or !std.mem.eql(u8, bytes[0..16], header_magic)) return error.NotADatabase;
        const raw_page_size = std.mem.readInt(u16, bytes[16..18], .big);
        const page_size: u32 = if (raw_page_size == 1) 65536 else raw_page_size;
        if (page_size < 512 or !std.math.isPowerOfTwo(page_size) or bytes.len % page_size != 0) return error.NotADatabase;
        if (page_size - bytes[20] < 480) return error.Corrupt;
        if (std.mem.readInt(u32, bytes[56..60], .big) > 1) return error.Unsupported;
        self.dropAllPages();
        self.page_size = page_size;
        self.usable_size = page_size - bytes[20];
        self.page_count = @intCast(bytes.len / page_size);
        self.file_page_count = 0;
        for (0..self.page_count) |i| {
            const page = try self.addPage(@intCast(i + 1));
            @memcpy(page.data, bytes[i * page_size ..][0..page_size]);
        }
        // 取り込んだ DB はジャーナルモードが WAL でも、メモリ上では通常モードで扱う
        const first = try self.get(1);
        defer self.release(first);
        first.data[18] = 1;
        first.data[19] = 1;
    }
};
