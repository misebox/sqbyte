//! auto_vacuum が有効な DB のポインタマップと、末尾のページを空きページへ移して縮める処理。
//! 根のページは sqlite_master が参照するので、ファイルの先頭側に隙間なく並べて動かさない。
const std = @import("std");
const btree = @import("btree.zig");
const os = @import("os.zig");
const pager_module = @import("pager.zig");
const Error = os.Error;
const Page = pager_module.Page;
const Pager = pager_module.Pager;

const PointerKind = enum(u8) {
    root = 1,
    free = 2,
    /// 親は、あふれた行を持つ B-tree ページ
    first_overflow = 3,
    /// 親は、1 つ前のオーバーフローページ
    overflow = 4,
    tree = 5,
    _,
};

const Pointer = struct { kind: PointerKind, parent: u32 };

const entry_size = 5;

// ---- ポインタマップ ----

fn entryOffset(pager: *const Pager, number: u32) Error!usize {
    const map = pager.mapPageOf(number);
    if (number <= map or number < 3) return error.Corrupt;
    const offset = entry_size * @as(usize, number - map - 1);
    return if (offset + entry_size <= pager.usable_size) offset else error.Corrupt;
}

fn getPointer(pager: *Pager, number: u32) Error!Pointer {
    const offset = try entryOffset(pager, number);
    const map = try pager.get(pager.mapPageOf(number));
    defer pager.release(map);
    return .{ .kind = @enumFromInt(map.data[offset]), .parent = map.readInt(u32, offset + 1) };
}

/// auto_vacuum が無効な DB では何もしない
pub fn setPointer(pager: *Pager, number: u32, kind: PointerKind, parent: u32) Error!void {
    if (!try pager.hasPointerMap()) return;
    const offset = try entryOffset(pager, number);
    const map = try pager.get(pager.mapPageOf(number));
    defer pager.release(map);
    if (map.data[offset] == @intFromEnum(kind) and map.readInt(u32, offset + 1) == parent) return;
    try pager.write(map);
    map.data[offset] = @intFromEnum(kind);
    map.writeInt(u32, offset + 1, parent);
}

/// start から count 個のセルが指すページの親を page にする
pub fn recordCells(pager: *Pager, page: *const Page, start: usize, count: usize) Error!void {
    if (!try pager.hasPointerMap()) return;
    for (start..start + count) |i| {
        const cell = try btree.cellAt(pager, page, i);
        if (cell.payload.overflow != 0) try setPointer(pager, cell.payload.overflow, .first_overflow, page.number);
        if (!btree.isLeaf(page)) try setPointer(pager, btree.childOfCell(page, i), .tree, page.number);
    }
}

pub fn recordPage(pager: *Pager, page: *const Page) Error!void {
    const count = btree.cellCount(page);
    try recordCells(pager, page, 0, count);
    if (!btree.isLeaf(page)) try setPointer(pager, btree.childOfCell(page, count), .tree, page.number);
}

// ---- ページの移動 ----

fn movePage(pager: *Pager, from: u32, to: *Page, is_root: bool) Error!void {
    const pointer = try getPointer(pager, from);
    if (pointer.kind == .free or (pointer.kind == .root) != is_root) return error.Corrupt;
    const is_tree = pointer.kind == .tree or is_root;
    const source = if (is_tree) try btree.getTreePage(pager, from) else try pager.get(from);
    defer pager.release(source);
    try pager.write(to);
    @memcpy(to.data, source.data);
    to.is_verified = is_tree;
    pager.tree_version += 1;
    if (is_tree) {
        try recordPage(pager, to);
    } else if (to.readInt(u32, 0) != 0) try setPointer(pager, to.readInt(u32, 0), .overflow, to.number);
    if (!is_root) try redirect(pager, pointer, from, to.number);
    try setPointer(pager, to.number, pointer.kind, pointer.parent);
}

/// 親のページにある from への参照を to に書き換える
fn redirect(pager: *Pager, pointer: Pointer, from: u32, to: u32) Error!void {
    if (pointer.kind == .overflow) {
        const previous = try pager.get(pointer.parent);
        defer pager.release(previous);
        if (previous.readInt(u32, 0) != from) return error.Corrupt;
        try pager.write(previous);
        previous.writeInt(u32, 0, to);
        return;
    }
    const parent = try btree.getTreePage(pager, pointer.parent);
    defer pager.release(parent);
    const count: usize = btree.cellCount(parent);
    if (pointer.kind == .tree) {
        if (btree.isLeaf(parent)) return error.Corrupt;
        for (0..count + 1) |i| {
            if (btree.childOfCell(parent, i) != from) continue;
            try pager.write(parent);
            btree.setChild(parent, i, to);
            return;
        }
    } else for (0..count) |i| {
        const cell = try btree.cellAt(pager, parent, i);
        if (cell.payload.overflow != from) continue;
        try pager.write(parent);
        parent.writeInt(u32, btree.cellOffset(parent, i) + cell.size - 4, to);
        return;
    }
    return error.Corrupt;
}

/// フリーリストから limit 以下のページを 1 つ抜き出す。is_exact なら limit そのものだけを探す
fn takeFreePage(pager: *Pager, limit: u32, is_exact: bool) Error!?*Page {
    var previous: u32 = 0;
    var number = try pager.headerField(.freelist_trunk);
    var budget = pager.page_count;
    while (number != 0) : (budget -= 1) {
        if (budget == 0) return error.Corrupt;
        const trunk = try pager.get(number);
        defer pager.release(trunk);
        const count = trunk.readInt(u32, 4);
        if (count > pager.usable_size / 4 - 2) return error.Corrupt;
        const taken = for (0..count) |i| {
            const leaf = trunk.readInt(u32, 8 + 4 * i);
            if (if (is_exact) leaf != limit else leaf > limit) continue;
            try pager.write(trunk);
            trunk.writeInt(u32, 8 + 4 * i, trunk.readInt(u32, 4 + 4 * count));
            trunk.writeInt(u32, 4, count - 1);
            break leaf;
        } else if (if (is_exact) number == limit else number <= limit) taken: {
            try unlinkTrunk(pager, trunk, count, previous);
            break :taken number;
        } else {
            previous = number;
            number = trunk.readInt(u32, 0);
            continue;
        };
        try pager.setHeaderField(.freelist_count, try pager.headerField(.freelist_count) -| 1);
        const page = try pager.get(taken);
        errdefer pager.release(page);
        try pager.write(page);
        return page;
    }
    return null;
}

/// trunk を外す。空きページの一覧を持っていれば、その最初のページに引き継ぐ
fn unlinkTrunk(pager: *Pager, trunk: *const Page, count: u32, previous: u32) Error!void {
    var successor = trunk.readInt(u32, 0);
    if (count > 0) {
        const heir = try pager.get(trunk.readInt(u32, 8));
        defer pager.release(heir);
        try pager.write(heir);
        heir.writeInt(u32, 0, successor);
        heir.writeInt(u32, 4, count - 1);
        const size = 4 * @as(usize, count - 1);
        @memcpy(heir.data[8..][0..size], trunk.data[12..][0..size]);
        successor = heir.number;
    }
    if (previous == 0) return pager.setHeaderField(.freelist_trunk, successor);
    const page = try pager.get(previous);
    defer pager.release(page);
    try pager.write(page);
    page.writeInt(u32, 0, successor);
}

// ---- 根のページ ----

/// 既存の根の直後のページを、使用中なら中身を移して空ける
pub fn allocateRoot(pager: *Pager) Error!*Page {
    var number = try pager.headerField(.largest_root) +| 1;
    while (pager.isReserved(number)) number += 1;
    const root = if (number > pager.page_count)
        try pager.allocateAtEnd()
    else
        try takeFreePage(pager, number, true) orelse moved: {
            const vacant = try btree.allocatePage(pager);
            defer pager.release(vacant);
            try movePage(pager, number, vacant, false);
            break :moved try pager.get(number);
        };
    errdefer pager.release(root);
    if (root.number != number) return error.Corrupt;
    try pager.write(root);
    try setPointer(pager, number, .root, 0);
    try pager.setHeaderField(.largest_root, number);
    return root;
}

/// 空いた位置へ最後の根を移したら、その移動前の番号を返す
pub fn releaseRoot(pager: *Pager, root: u32) Error!?u32 {
    const largest = try pager.headerField(.largest_root);
    if (root > largest) return error.Corrupt;
    if (root != largest) {
        const target = try pager.get(root);
        defer pager.release(target);
        try movePage(pager, largest, target, true);
    }
    try btree.freePage(pager, largest);
    var remaining = largest - 1;
    while (pager.isReserved(remaining)) remaining -= 1;
    try pager.setHeaderField(.largest_root, remaining);
    return if (root != largest) largest else null;
}

// ---- ファイルの縮小 ----

/// 空きページと、不要になるポインタマップを全て除いたときのページ数
fn compactedCount(pager: *const Pager, free_count: u32) Error!u32 {
    const last = pager.page_count;
    const entries_per_map = pager.usable_size / entry_size;
    if (free_count >= last or pager.isReserved(last)) return error.Corrupt;
    const surplus = @as(i64, free_count) - (last - pager.mapPageOf(last)) + entries_per_map;
    const map_count = @divTrunc(surplus, entries_per_map);
    var count = std.math.cast(u32, @as(i64, last - free_count) - map_count) orelse return error.Corrupt;
    const lock_page = pager.lockPage();
    if (last > lock_page and count < lock_page) count -|= 1;
    while (count > 1 and pager.isReserved(count)) count -= 1;
    return count;
}

/// コミットの直前に、全ての空きページをファイルから取り除く
pub fn compact(pager: *Pager) Error!void {
    const free_count = try pager.headerField(.freelist_count);
    if (free_count == 0) return;
    const target = try compactedCount(pager, free_count);
    var last = pager.page_count;
    while (last > target) : (last -= 1) {
        if (pager.isReserved(last) or (try getPointer(pager, last)).kind == .free) continue;
        while (true) {
            if (try pager.headerField(.freelist_count) == 0) return error.Corrupt;
            const vacant = try btree.allocatePage(pager);
            defer pager.release(vacant);
            // 切り捨てる範囲の空きページは使わない
            if (vacant.number > target) continue;
            try movePage(pager, last, vacant, false);
            break;
        }
    }
    try pager.setHeaderField(.freelist_trunk, 0);
    try pager.setHeaderField(.freelist_count, 0);
    pager.page_count = target;
}

/// 空きページを末尾から最大 limit 個取り除く。limit が null なら全て
pub fn compactPartly(pager: *Pager, limit: ?u64) Error!void {
    if (!try pager.hasPointerMap()) return;
    var remaining = limit orelse std.math.maxInt(u64);
    while (remaining > 0) : (remaining -= 1) {
        const free_count = try pager.headerField(.freelist_count);
        if (free_count == 0) return;
        const target = try compactedCount(pager, free_count);
        var last = pager.page_count;
        const is_free = (try getPointer(pager, last)).kind == .free;
        const taken = try takeFreePage(pager, if (is_free) last else target, is_free) orelse return error.Corrupt;
        defer pager.release(taken);
        if (!is_free) try movePage(pager, last, taken, false);
        last -= 1;
        while (pager.isReserved(last)) last -= 1;
        pager.page_count = last;
    }
}
