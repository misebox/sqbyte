//! メモリーに収まらない並べ替えの行を、一時ファイルに置く。
//! 並べ替えた行のまとまり (ラン) を順に書き、最後に全てのランを併合しながら読む

const std = @import("std");
const os = @import("os.zig");
const record = @import("record.zig");
const select = @import("select.zig");
const Value = @import("value.zig").Value;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const SortKey = select.SortKey;

const io_size = 64 * 1024;

pub const Runs = struct {
    gpa: Allocator,
    file: os.File,
    keys: []const SortKey,
    /// 1 行の値の数
    width: usize,
    size: u64 = 0,
    /// 各ランの終わりの位置
    ends: std.ArrayList(u64) = .empty,
    pending: std.ArrayList(u8) = .empty,
    encoded: std.ArrayList(u8) = .empty,
    fields: std.ArrayList(Value) = .empty,
    readers: []Reader = &.{},
    /// 行が残っているランの二分ヒープ。先頭は、次に返す行のラン。先頭から heap_count 個を使う
    heap: []*Reader = &.{},
    heap_count: usize = 0,
    /// 直前の next で行を返したラン。ヒープの先頭にある
    current: ?*Reader = null,

    /// base は一時ファイルの名前の元になるパス
    pub fn create(gpa: Allocator, base: []const u8, keys: []const SortKey, width: usize) Error!*Runs {
        const file = try os.File.openTemporary(base);
        errdefer file.close();
        const self = try gpa.create(Runs);
        self.* = .{ .gpa = gpa, .file = file, .keys = keys, .width = width };
        return self;
    }

    pub fn destroy(self: *Runs) void {
        for (self.readers) |*reader| {
            reader.bytes.deinit(self.gpa);
            self.gpa.free(reader.keys);
            self.gpa.free(reader.values);
        }
        self.gpa.free(self.readers);
        self.gpa.free(self.heap);
        self.ends.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.encoded.deinit(self.gpa);
        self.fields.deinit(self.gpa);
        self.file.close();
        self.gpa.destroy(self);
    }

    /// rows は並べ替え済み。後から書いたランの行は、キーが等しければ先に書いたランの行より後に返る
    pub fn writeRun(self: *Runs, rows: []const select.SortRow) Error!void {
        for (rows) |row| {
            // 結果の列をそのまま使うキーは、値から読み直せるので書かない
            self.fields.clearRetainingCapacity();
            for (self.keys, row.keys) |sort_key, key| if (sort_key.column == null) try self.fields.append(self.gpa, key);
            try self.fields.appendSlice(self.gpa, row.values);
            try record.encode(self.gpa, &self.encoded, self.fields.items);
            var length: [4]u8 = undefined;
            std.mem.writeInt(u32, &length, @intCast(self.encoded.items.len), .little);
            try self.pending.appendSlice(self.gpa, &length);
            try self.pending.appendSlice(self.gpa, self.encoded.items);
            if (self.pending.items.len >= io_size) try self.flush();
        }
        try self.flush();
        try self.ends.append(self.gpa, self.size);
    }

    fn flush(self: *Runs) Error!void {
        try self.file.write(self.pending.items, self.size);
        self.size += self.pending.items.len;
        self.pending.clearRetainingCapacity();
    }

    /// 全てのランを書き終えてから呼ぶ
    pub fn startMerge(self: *Runs) Error!void {
        self.pending.clearAndFree(self.gpa);
        self.encoded.clearAndFree(self.gpa);
        const readers = try self.gpa.alloc(Reader, self.ends.items.len);
        for (readers) |*reader| reader.* = .{ .position = 0, .end = 0, .keys = &.{}, .values = &.{} };
        self.readers = readers;
        var start: u64 = 0;
        for (readers, self.ends.items) |*reader, end| {
            reader.position = start;
            reader.end = end;
            reader.keys = try self.gpa.alloc(Value, self.keys.len);
            reader.values = try self.gpa.alloc(Value, self.width);
            try reader.advance(self);
            start = end;
        }
        self.heap = try self.gpa.alloc(*Reader, readers.len);
        for (readers) |*reader| {
            if (reader.is_done) continue;
            self.heap[self.heap_count] = reader;
            self.heap_count += 1;
        }
        var parent = self.heap_count / 2;
        while (parent > 0) {
            parent -= 1;
            self.siftDown(parent);
        }
    }

    /// キーが等しければ、先に書いたランが先
    fn isBefore(self: *const Runs, a: *const Reader, b: *const Reader) bool {
        return switch (select.compareKeys(self.keys, a.keys, b.keys)) {
            .lt => true,
            .gt => false,
            .eq => @intFromPtr(a) < @intFromPtr(b),
        };
    }

    fn siftDown(self: *Runs, start: usize) void {
        const heap = self.heap[0..self.heap_count];
        var parent = start;
        while (true) {
            var first = parent;
            for ([_]usize{ 2 * parent + 1, 2 * parent + 2 }) |child| {
                if (child < heap.len and self.isBefore(heap[child], heap[first])) first = child;
            }
            if (first == parent) return;
            std.mem.swap(*Reader, &heap[parent], &heap[first]);
            parent = first;
        }
    }

    /// 直前の next で返した行を、次の next でもう一度返す
    pub fn unread(self: *Runs) void {
        self.current = null;
    }

    /// 返した値は、次の next まで有効
    pub fn next(self: *Runs) Error!?[]const Value {
        if (self.current) |reader| {
            try reader.advance(self);
            if (reader.is_done) {
                self.heap_count -= 1;
                self.heap[0] = self.heap[self.heap_count];
            }
            self.siftDown(0);
        }
        self.current = if (self.heap_count > 0) self.heap[0] else null;
        return if (self.current) |reader| reader.values else null;
    }
};

const Reader = struct {
    /// ファイルの中の、まだ読み込んでいない位置
    position: u64,
    end: u64,
    bytes: std.ArrayList(u8) = .empty,
    consumed: usize = 0,
    /// 現在の行。bytes の中を指す
    keys: []Value,
    values: []Value,
    is_done: bool = false,

    fn advance(reader: *Reader, runs: *Runs) Error!void {
        const header = try reader.take(runs, 4) orelse {
            reader.is_done = true;
            return;
        };
        const length = std.mem.readInt(u32, header[0..4], .little);
        const bytes = try reader.take(runs, length) orelse return error.Corrupt;
        var fields = record.FieldIterator.init(bytes) orelse return error.Corrupt;
        for (runs.keys, reader.keys) |sort_key, *key| {
            if (sort_key.column == null) key.* = try fields.next() orelse return error.Corrupt;
        }
        for (reader.values) |*value| value.* = try fields.next() orelse return error.Corrupt;
        for (runs.keys, reader.keys) |sort_key, *key| {
            if (sort_key.column) |column| key.* = reader.values[column];
        }
    }

    /// ランの続きの count バイト。次の take まで有効。ランの終わりなら null
    fn take(reader: *Reader, runs: *Runs, count: usize) Error!?[]const u8 {
        const buffered = reader.bytes.items.len - reader.consumed;
        if (buffered < count) {
            const unread = reader.end - reader.position;
            if (buffered == 0 and unread == 0) return null;
            if (buffered + unread < count) return error.Corrupt;
            std.mem.copyForwards(u8, reader.bytes.items[0..buffered], reader.bytes.items[reader.consumed..]);
            reader.bytes.items.len = buffered;
            reader.consumed = 0;
            // ランの数だけバッファーがあるので、1 行が収まる限り io_size より大きくしない
            const wanted: usize = @intCast(@min(unread, @max(count, io_size) - buffered));
            try reader.bytes.ensureTotalCapacityPrecise(runs.gpa, buffered + wanted);
            const target = reader.bytes.unusedCapacitySlice()[0..wanted];
            if (try runs.file.read(target, reader.position) != wanted) return error.Io;
            reader.bytes.items.len += wanted;
            reader.position += wanted;
        }
        defer reader.consumed += count;
        return reader.bytes.items[reader.consumed..][0..count];
    }
};
