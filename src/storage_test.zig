const std = @import("std");
const btree = @import("btree.zig");
const record = @import("record.zig");
const Pager = @import("pager.zig").Pager;
const Value = @import("value.zig").Value;
const testing = std.testing;

const Model = std.AutoArrayHashMapUnmanaged(i64, u32);

fn expectSameRows(cursor: *btree.Cursor, expected: *Model) !void {
    const SortByRowid = struct {
        keys: []const i64,
        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return self.keys[a] < self.keys[b];
        }
    };
    expected.sort(SortByRowid{ .keys = expected.keys() });

    var is_present = try cursor.first();
    for (expected.keys(), expected.values()) |rowid, size| {
        try testing.expect(is_present);
        try testing.expectEqual(rowid, try cursor.rowidOfCurrent());
        try testing.expectEqual(size, (try cursor.payload()).total);
        is_present = try cursor.next();
    }
    try testing.expect(!is_present);

    is_present = try cursor.last();
    var i = expected.count();
    while (i > 0) {
        i -= 1;
        try testing.expect(is_present);
        try testing.expectEqual(expected.keys()[i], try cursor.rowidOfCurrent());
        is_present = try cursor.previous();
    }
    try testing.expect(!is_present);
    try testing.expectEqual(expected.count(), try btree.countEntries(cursor.pager, cursor.root, 0));
}

test "テーブルの木はランダムな挿入・更新・削除のあとも順序を保つ" {
    const gpa = testing.allocator;
    for ([_]u32{ 512, 4096 }) |page_size| {
        var pager = try Pager.open(gpa, ":memory:", true);
        defer pager.close();
        pager.page_size = page_size;
        try pager.beginWrite();
        const root = try btree.createTree(&pager, .table);
        var cursor = btree.Cursor.init(&pager, root, .table, &.{});
        defer cursor.reset();
        var model: Model = .empty;
        defer model.deinit(gpa);

        var prng: std.Random.DefaultPrng = .init(page_size);
        const random = prng.random();
        const content: [9000]u8 = @splat('x');
        for (0..12000) |step| {
            const rowid = random.intRangeLessThan(i64, -2000, 2000);
            const is_shrinking = step > 8000;
            const is_found = try cursor.seekRowid(rowid);
            try testing.expectEqual(model.contains(rowid), is_found);
            if (random.uintLessThan(u32, 10) < @as(u32, if (is_shrinking) 8 else 3)) {
                if (!is_found) continue;
                try cursor.deleteCurrent();
                _ = model.swapRemove(rowid);
            } else {
                const max_size: u32 = if (random.uintLessThan(u32, 50) == 0) content.len else 120;
                const size = random.uintAtMost(u32, max_size);
                if (is_found) try cursor.replaceRow(rowid, content[0..size]) else try cursor.insertRow(rowid, content[0..size]);
                try model.put(gpa, rowid, size);
            }
        }
        try expectSameRows(&cursor, &model);
        try btree.clearTree(&pager, root);
        try testing.expect(!try cursor.first());
        try pager.commit();
    }
}

test "インデックスの木はランダムな挿入と削除のあとも順序を保つ" {
    const gpa = testing.allocator;
    var pager = try Pager.open(gpa, ":memory:", true);
    defer pager.close();
    pager.page_size = 512;
    try pager.beginWrite();
    const root = try btree.createTree(&pager, .index);
    const parts = [_]record.KeyPart{ .{ .descending = true }, .{} };
    var cursor = btree.Cursor.init(&pager, root, .index, &parts);
    defer cursor.reset();
    var model: Model = .empty;
    defer model.deinit(gpa);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);

    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    const content: [400]u8 = @splat('k');
    for (0..12000) |step| {
        const id = random.uintLessThan(u32, 3000);
        // 同じ id からは常に同じキーを作る
        const key = [_]Value{ .{ .text = content[0 .. id * 7 % 399] }, .{ .int = id } };
        const is_found = try cursor.seekKeyForward(&key, .before_equal) and try cursor.matchesKey(&key);
        try testing.expectEqual(model.contains(id), is_found);
        const is_delete = random.uintLessThan(u32, 10) < @as(u32, if (step > 8000) 8 else 3);
        if (is_delete and is_found) {
            try cursor.deleteCurrent();
            _ = model.swapRemove(id);
        } else if (!is_delete and !is_found) {
            try record.encode(gpa, &buffer, &key);
            try cursor.insertKey(&key, buffer.items);
            try model.put(gpa, id, 0);
        }
    }

    var count: usize = 0;
    var previous_len: usize = content.len;
    var is_present = try cursor.first();
    while (is_present) : (is_present = try cursor.next()) {
        const payload = try cursor.payload();
        const bytes = try gpa.alloc(u8, payload.total);
        defer gpa.free(bytes);
        try btree.readPayload(&pager, payload, bytes);
        var fields = record.FieldIterator.init(bytes).?;
        const text = (try fields.next()).?.text;
        try testing.expect(text.len <= previous_len);
        try testing.expect(model.contains((try fields.next()).?.int));
        previous_len = text.len;
        count += 1;
    }
    try testing.expectEqual(model.count(), count);
    try testing.expectEqual(model.count(), try btree.countEntries(&pager, root, 0));
}

test "セーブポイントとロールバックで元の内容に戻る" {
    const gpa = testing.allocator;
    var pager = try Pager.open(gpa, ":memory:", true);
    defer pager.close();
    try pager.beginWrite();
    const root = try btree.createTree(&pager, .table);
    var cursor = btree.Cursor.init(&pager, root, .table, &.{});
    defer cursor.reset();
    const content: [100]u8 = @splat('a');

    var model: Model = .empty;
    defer model.deinit(gpa);
    for (0..500) |i| {
        _ = try cursor.seekRowid(@intCast(i));
        try cursor.insertRow(@intCast(i), &content);
        try model.put(gpa, @intCast(i), content.len);
    }
    const outer = try pager.pushSavepoint();
    const inner = try pager.pushSavepoint();
    for (500..1500) |i| {
        _ = try cursor.seekRowid(@intCast(i));
        try cursor.insertRow(@intCast(i), &content);
    }
    try pager.releaseSavepoint(inner);
    for (0..100) |i| {
        _ = try cursor.seekRowid(@intCast(i));
        try cursor.deleteCurrent();
    }
    try pager.rollbackToSavepoint(outer);
    try expectSameRows(&cursor, &model);
    cursor.reset();
    pager.rollback();
    try testing.expectEqual(0, pager.page_count);
}
