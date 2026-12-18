const std = @import("std");
const auto_vacuum = @import("auto_vacuum.zig");
const os = @import("os.zig");
const record = @import("record.zig");
const pager_module = @import("pager.zig");
const Pager = pager_module.Pager;
const Page = pager_module.Page;
const Value = @import("value.zig").Value;
const Allocator = std.mem.Allocator;
const Error = os.Error;

pub const TreeKind = enum { table, index };

const interior_index = 2;
const interior_table = 5;
const leaf_index = 10;
const leaf_table = 13;

const max_depth = 20;
const min_cell_size = 4;

/// ページ 1 だけは先頭に DB ヘッダーがある
fn headerOffset(page: *const Page) usize {
    return if (page.number == 1) 100 else 0;
}

fn pageType(page: *const Page) u8 {
    return page.data[headerOffset(page)];
}

pub fn isLeaf(page: *const Page) bool {
    return pageType(page) & 8 != 0;
}

pub fn cellCount(page: *const Page) u16 {
    return page.readInt(u16, headerOffset(page) + 3);
}

fn setCellCount(page: *Page, count: usize) void {
    page.writeInt(u16, headerOffset(page) + 3, @intCast(count));
}

fn pointerArray(page: *const Page) usize {
    return headerOffset(page) + @as(usize, if (isLeaf(page)) 8 else 12);
}

pub fn cellOffset(page: *const Page, index: usize) usize {
    return page.readInt(u16, pointerArray(page) + 2 * index);
}

fn contentStart(page: *const Page) usize {
    const start = page.readInt(u16, headerOffset(page) + 5);
    return if (start == 0) 65536 else start;
}

fn setContentStart(page: *Page, start: usize) void {
    page.writeInt(u16, headerOffset(page) + 5, @truncate(start));
}

/// セルの領域の手前にある、続けて使える空き
fn gapSize(page: *const Page) usize {
    return contentStart(page) - (pointerArray(page) + 2 * @as(usize, cellCount(page)));
}

/// 空きブロックと断片も含めた空き
fn freeSpace(page: *const Page) usize {
    const header = headerOffset(page);
    var space = gapSize(page) + page.data[header + 7];
    var block: usize = page.readInt(u16, header + 1);
    while (block != 0 and block + 4 <= page.data.len) {
        space += page.readInt(u16, block + 2);
        const next = page.readInt(u16, block);
        if (next <= block) break;
        block = next;
    }
    return space;
}

pub fn childOfCell(page: *const Page, index: usize) u32 {
    if (index == cellCount(page)) return page.readInt(u32, headerOffset(page) + 8);
    return page.readInt(u32, cellOffset(page, index));
}

pub fn setChild(page: *Page, index: usize, child: u32) void {
    const offset = if (index == cellCount(page)) headerOffset(page) + 8 else cellOffset(page, index);
    page.writeInt(u32, offset, child);
}

pub const Payload = struct {
    local: []const u8,
    total: usize,
    overflow: u32,
};

pub const Cell = struct {
    rowid: i64 = 0,
    payload: Payload = .{ .local = &.{}, .total = 0, .overflow = 0 },
    size: usize,
};

fn localPayloadSize(usable: usize, kind: TreeKind, total: usize) usize {
    const max_local = if (kind == .table) usable - 35 else (usable - 12) * 64 / 255 - 23;
    if (total <= max_local) return total;
    const min_local = (usable - 12) * 32 / 255 - 23;
    const candidate = min_local + (total - min_local) % (usable - 4);
    return if (candidate <= max_local) candidate else min_local;
}

fn parseCell(pager: *const Pager, page_type: u8, bytes: []const u8, cell: *Cell) Error!void {
    var position: usize = if (page_type & 8 == 0) 4 else 0;
    if (bytes.len <= position) return error.Corrupt;
    if (page_type == interior_table) {
        const rowid = record.readVarint(bytes[position..]) orelse return error.Corrupt;
        cell.* = .{ .rowid = @bitCast(rowid.value), .size = position + rowid.len };
        return;
    }
    const stored_total = record.readVarint(bytes[position..]) orelse return error.Corrupt;
    position += stored_total.len;
    if (stored_total.value > std.math.maxInt(i32)) return error.Corrupt;
    const total: usize = @intCast(stored_total.value);
    const kind: TreeKind = if (page_type == leaf_table) .table else .index;
    cell.rowid = 0;
    if (kind == .table) {
        const rowid = record.readVarint(bytes[position..]) orelse return error.Corrupt;
        cell.rowid = @bitCast(rowid.value);
        position += rowid.len;
    }
    const local = localPayloadSize(pager.usable_size, kind, total);
    const has_overflow = local < total;
    const end = position + local + @as(usize, if (has_overflow) 4 else 0);
    if (end > bytes.len) return error.Corrupt;
    cell.payload = .{
        .local = bytes[position..][0..local],
        .total = total,
        .overflow = if (has_overflow) std.mem.readInt(u32, bytes[position + local ..][0..4], .big) else 0,
    };
    cell.size = @max(end, min_cell_size);
}

pub fn cellAt(pager: *const Pager, page: *const Page, index: usize) Error!Cell {
    var cell: Cell = undefined;
    try readCellAt(pager, page, index, &cell);
    return cell;
}

fn readCellAt(pager: *const Pager, page: *const Page, index: usize, cell: *Cell) Error!void {
    const offset = cellOffset(page, index);
    if (offset >= pager.usable_size) return error.Corrupt;
    return parseCell(pager, pageType(page), page.data[offset..pager.usable_size], cell);
}

/// 葉にある 127 バイト以下のレコードなら、cell に読んで true を返す。
/// 走査で最も多い形のセルを parseCell を呼ばずに読む。読めたときの結果は parseCell と同じ
inline fn readShortCell(pager: *const Pager, page: *const Page, index: usize, cell: *Cell) bool {
    const page_type = pageType(page);
    if (page_type & 8 == 0) return false;
    const offset = cellOffset(page, index);
    if (offset >= pager.usable_size) return false;
    const bytes = page.data[offset..pager.usable_size];
    const total: usize = bytes[0];
    const kind: TreeKind = if (page_type == leaf_table) .table else .index;
    if (total >= 0x80 or localPayloadSize(pager.usable_size, kind, total) != total) return false;
    var start: usize = 1;
    var rowid: i64 = 0;
    if (kind == .table) {
        const stored = record.readVarint(bytes[1..]) orelse return false;
        rowid = @bitCast(stored.value);
        start += stored.len;
    }
    if (start + total > bytes.len) return false;
    cell.* = .{
        .rowid = rowid,
        .payload = .{ .local = bytes[start..][0..total], .total = total, .overflow = 0 },
        .size = @max(start + total, min_cell_size),
    };
    return true;
}

fn cellBytes(pager: *const Pager, page: *const Page, index: usize) Error![]const u8 {
    const cell = try cellAt(pager, page, index);
    const offset = cellOffset(page, index);
    if (offset + cell.size > pager.usable_size) return error.Corrupt;
    return page.data[offset..][0..cell.size];
}

pub fn getTreePage(pager: *Pager, number: u32) Error!*Page {
    const page = try pager.get(number);
    errdefer pager.release(page);
    const is_known_type = switch (pageType(page)) {
        interior_index, interior_table, leaf_index, leaf_table => true,
        else => false,
    };
    if (!is_known_type) return error.Corrupt;
    if (!page.is_verified) try verifyPointers(pager, page);
    return page;
}

fn verifyPointers(pager: *const Pager, page: *Page) Error!void {
    const pointers_end = pointerArray(page) + 2 * @as(usize, cellCount(page));
    if (pointers_end > pager.usable_size) return error.Corrupt;
    for (0..cellCount(page)) |i| {
        const offset = cellOffset(page, i);
        if (offset < pointers_end or offset + min_cell_size > pager.usable_size) return error.Corrupt;
    }
    page.is_verified = true;
}

fn initPage(pager: *const Pager, page: *Page, page_type: u8) void {
    const header = headerOffset(page);
    @memset(page.data[header..], 0);
    page.data[header] = page_type;
    setContentStart(page, pager.usable_size);
}

// ---- ページ内の編集 ----
// 削除したセルは空きブロックとして残し、挿入で続きの空きが足りなくなったときにまとめて詰める。

fn makeWritable(pager: *Pager, page: *Page) Error!void {
    try pager.write(page);
    if (contentStart(page) > pager.usable_size) try defragment(pager, page);
    if (contentStart(page) < pointerArray(page) + 2 * @as(usize, cellCount(page))) return error.Corrupt;
}

fn defragment(pager: *Pager, page: *Page) Error!void {
    const original: Page = .{ .data = try pager.scratchCopy(page.data), .number = page.number };
    var start: usize = pager.usable_size;
    const floor = pointerArray(page) + 2 * @as(usize, cellCount(page));
    for (0..cellCount(page)) |i| {
        const bytes = try cellBytes(pager, &original, i);
        if (start < floor + bytes.len) return error.Corrupt;
        start -= bytes.len;
        @memcpy(page.data[start..][0..bytes.len], bytes);
        page.writeInt(u16, pointerArray(page) + 2 * i, @intCast(start));
    }
    const header = headerOffset(page);
    page.writeInt(u16, header + 1, 0);
    page.data[header + 7] = 0;
    setContentStart(page, start);
}

/// 続きの空きが足りているページに使う
fn insertInPage(page: *Page, index: usize, bytes: []const u8) void {
    const start = contentStart(page) - @max(bytes.len, min_cell_size);
    setContentStart(page, start);
    placeInPage(page, index, bytes, start);
}

/// 空きブロックから size バイトを取り出す。合うものがなければ null
fn takeFreeBlock(page: *Page, size: usize) ?usize {
    const header = headerOffset(page);
    const max_fragments = 60;
    var link = header + 1;
    var block: usize = page.readInt(u16, link);
    while (block != 0 and block + 4 <= page.data.len) {
        const block_size: usize = page.readInt(u16, block + 2);
        const next: usize = page.readInt(u16, block);
        if (block + block_size > page.data.len) return null;
        if (block_size >= size) {
            const rest = block_size - size;
            if (rest >= 4) {
                page.writeInt(u16, block + 2, @intCast(rest));
                return block + rest;
            }
            if (page.data[header + 7] + rest <= max_fragments) {
                page.writeInt(u16, link, @intCast(next));
                page.data[header + 7] += @intCast(rest);
                return block;
            }
        }
        if (next <= block) return null;
        link = block;
        block = next;
    }
    return null;
}

/// start から確保済みの領域に bytes を書き、index 番目のセルにする
fn placeInPage(page: *Page, index: usize, bytes: []const u8, start: usize) void {
    const size = @max(bytes.len, min_cell_size);
    @memcpy(page.data[start..][0..bytes.len], bytes);
    @memset(page.data[start + bytes.len ..][0 .. size - bytes.len], 0);
    const count: usize = cellCount(page);
    const pointers = page.data[pointerArray(page)..];
    @memmove(pointers[2 * index + 2 ..][0 .. 2 * (count - index)], pointers[2 * index ..][0 .. 2 * (count - index)]);
    std.mem.writeInt(u16, pointers[2 * index ..][0..2], @intCast(start), .big);
    setCellCount(page, count + 1);
}

/// needs_gap なら、できるだけ続きの空きを広げる
fn removeFromPage(pager: *Pager, page: *Page, index: usize, needs_gap: bool) Error!void {
    const offset = cellOffset(page, index);
    const size = (try cellBytes(pager, page, index)).len;
    if (offset < contentStart(page)) return error.Corrupt;
    const count: usize = cellCount(page);
    const pointers = page.data[pointerArray(page)..];
    @memmove(pointers[2 * index ..][0 .. 2 * (count - index - 1)], pointers[2 * index + 2 ..][0 .. 2 * (count - index - 1)]);
    setCellCount(page, count - 1);
    const header = headerOffset(page);
    const has_holes = page.readInt(u16, header + 1) != 0 or page.data[header + 7] != 0;
    if (has_holes or !needs_gap) return addFreeBlock(pager, page, offset, offset + size);
    // 穴がなければ、手前のセルをずらすだけで続きの空きにできる
    const start = contentStart(page);
    @memmove(page.data[start + size ..][0 .. offset - start], page.data[start..][0 .. offset - start]);
    setContentStart(page, start + size);
    for (0..count - 1) |i| {
        const pointer = pointers[2 * i ..][0..2];
        const value = std.mem.readInt(u16, pointer, .big);
        if (value < offset) std.mem.writeInt(u16, pointer, @intCast(value + size), .big);
    }
}

/// index 番目のセルを、それ以下の長さの bytes で上書きできたら true
fn overwriteInPage(pager: *Pager, page: *Page, index: usize, bytes: []const u8) Error!bool {
    const offset = cellOffset(page, index);
    const old_size = (try cellBytes(pager, page, index)).len;
    const size = @max(bytes.len, min_cell_size);
    if (size > old_size) return false;
    const rest = old_size - size;
    const header = headerOffset(page);
    const max_fragments = 60;
    if (rest > 0 and rest < 4 and page.data[header + 7] + rest > max_fragments) return false;
    @memcpy(page.data[offset..][0..bytes.len], bytes);
    @memset(page.data[offset + bytes.len ..][0 .. size - bytes.len], 0);
    if (rest >= 4) try addFreeBlock(pager, page, offset + size, offset + old_size) else page.data[header + 7] += @intCast(rest);
    return true;
}

/// start から end までを空きにする。空きブロックは位置の順に並べ、間が 3 バイト以下の隣とはつなげる
fn addFreeBlock(pager: *const Pager, page: *Page, block_start: usize, block_end: usize) Error!void {
    const header = headerOffset(page);
    var start = block_start;
    var end = block_end;
    var fragments: usize = page.data[header + 7];
    // 新しいブロックを指すことになるリンクと、その持ち主のブロック
    var link = header + 1;
    var previous: usize = 0;
    var previous_link = link;
    var next: usize = page.readInt(u16, link);
    while (next != 0 and next < start) {
        if (next <= previous or next + 4 > pager.usable_size) return error.Corrupt;
        previous_link = link;
        previous = next;
        link = next;
        next = page.readInt(u16, next);
    }
    if (next != 0 and end + 3 >= next) {
        if (next < end or next + 4 > pager.usable_size or fragments < next - end) return error.Corrupt;
        fragments -= next - end;
        end = next + page.readInt(u16, next + 2);
        next = page.readInt(u16, next);
    }
    if (previous != 0) {
        const previous_end = previous + page.readInt(u16, previous + 2);
        if (previous_end + 3 >= start) {
            if (previous_end > start or fragments < start - previous_end) return error.Corrupt;
            fragments -= start - previous_end;
            start = previous;
            link = previous_link;
        }
    }
    if (end > pager.usable_size) return error.Corrupt;
    page.data[header + 7] = @intCast(fragments);
    if (start == contentStart(page)) {
        page.writeInt(u16, link, @intCast(next));
        setContentStart(page, end);
        return;
    }
    page.writeInt(u16, link, @intCast(start));
    page.writeInt(u16, start, @intCast(next));
    page.writeInt(u16, start + 2, @intCast(end - start));
}

// ---- フリーリスト ----

pub fn allocatePage(pager: *Pager) Error!*Page {
    const trunk_number = try pager.headerField(.freelist_trunk);
    if (trunk_number == 0) return pager.allocateAtEnd();
    const trunk = try pager.get(trunk_number);
    errdefer pager.release(trunk);
    try pager.write(trunk);
    try pager.setHeaderField(.freelist_count, try pager.headerField(.freelist_count) -| 1);
    const leaf_count = trunk.readInt(u32, 4);
    if (leaf_count == 0) {
        try pager.setHeaderField(.freelist_trunk, trunk.readInt(u32, 0));
        return trunk;
    }
    if (leaf_count > pager.usable_size / 4 - 2) return error.Corrupt;
    const page = try pager.get(trunk.readInt(u32, 4 + 4 * leaf_count));
    errdefer pager.release(page);
    try pager.write(page);
    trunk.writeInt(u32, 4, leaf_count - 1);
    pager.release(trunk);
    return page;
}

pub fn freePage(pager: *Pager, number: u32) Error!void {
    pager.tree_version += 1;
    try auto_vacuum.setPointer(pager, number, .free, 0);
    const trunk_number = try pager.headerField(.freelist_trunk);
    try pager.setHeaderField(.freelist_count, try pager.headerField(.freelist_count) + 1);
    if (trunk_number != 0) {
        const trunk = try pager.get(trunk_number);
        defer pager.release(trunk);
        const leaf_count = trunk.readInt(u32, 4);
        if (leaf_count < pager.usable_size / 4 - 8) {
            try pager.write(trunk);
            trunk.writeInt(u32, 8 + 4 * leaf_count, number);
            trunk.writeInt(u32, 4, leaf_count + 1);
            return;
        }
    }
    const page = try pager.get(number);
    defer pager.release(page);
    try pager.write(page);
    page.writeInt(u32, 0, trunk_number);
    page.writeInt(u32, 4, 0);
    try pager.setHeaderField(.freelist_trunk, number);
}

// ---- オーバーフロー ----

fn writeOverflow(pager: *Pager, bytes: []const u8) Error!u32 {
    const capacity = pager.usable_size - 4;
    var rest = bytes;
    var first: u32 = 0;
    var previous: ?*Page = null;
    defer if (previous) |page| pager.release(page);
    while (rest.len > 0) {
        const page = try allocatePage(pager);
        if (previous) |linked| {
            linked.writeInt(u32, 0, page.number);
            try auto_vacuum.setPointer(pager, page.number, .overflow, linked.number);
            pager.release(linked);
        } else first = page.number;
        previous = page;
        const n = @min(capacity, rest.len);
        page.writeInt(u32, 0, 0);
        @memcpy(page.data[4..][0..n], rest[0..n]);
        rest = rest[n..];
    }
    return first;
}

fn freeOverflow(pager: *Pager, first: u32) Error!void {
    var number = first;
    var budget = pager.page_count;
    while (number != 0) : (budget -= 1) {
        if (budget == 0) return error.Corrupt;
        const page = try pager.get(number);
        const next = page.readInt(u32, 0);
        pager.release(page);
        try freePage(pager, number);
        number = next;
    }
}

pub fn readPayload(pager: *Pager, payload: Payload, buffer: []u8) Error!void {
    @memcpy(buffer[0..payload.local.len], payload.local);
    var rest = buffer[payload.local.len..];
    var number = payload.overflow;
    while (rest.len > 0) {
        const page = try pager.get(number);
        defer pager.release(page);
        const n = @min(pager.usable_size - 4, rest.len);
        @memcpy(rest[0..n], page.data[4..][0..n]);
        rest = rest[n..];
        number = page.readInt(u32, 0);
    }
}

// ---- 木全体の操作 ----

pub fn createTree(pager: *Pager, kind: TreeKind) Error!u32 {
    const page = if (try pager.hasPointerMap()) try auto_vacuum.allocateRoot(pager) else try allocatePage(pager);
    defer pager.release(page);
    initPage(pager, page, if (kind == .table) leaf_table else leaf_index);
    return page.number;
}

pub fn initSchemaTree(pager: *Pager) Error!void {
    const page = try pager.get(1);
    defer pager.release(page);
    if (pageType(page) != 0) return;
    try pager.write(page);
    initPage(pager, page, leaf_table);
}

/// 空いた位置へ別の木の根を移したら、その移動前の番号を返す
pub fn dropTree(pager: *Pager, root: u32) Error!?u32 {
    try freeSubtree(pager, root, 0);
    if (try pager.hasPointerMap()) return auto_vacuum.releaseRoot(pager, root);
    try freePage(pager, root);
    return null;
}

pub fn clearTree(pager: *Pager, root: u32) Error!void {
    try freeSubtree(pager, root, 0);
    const page = try pager.get(root);
    defer pager.release(page);
    try pager.write(page);
    initPage(pager, page, pageType(page) | 8);
}

/// root 自身は解放しない
fn freeSubtree(pager: *Pager, root: u32, depth: usize) Error!void {
    if (depth > max_depth) return error.Corrupt;
    const page = try getTreePage(pager, root);
    defer pager.release(page);
    for (0..cellCount(page)) |i| {
        const cell = try cellAt(pager, page, i);
        if (cell.payload.overflow != 0) try freeOverflow(pager, cell.payload.overflow);
    }
    if (isLeaf(page)) return;
    for (0..@as(usize, cellCount(page)) + 1) |i| {
        const child = childOfCell(page, i);
        try freeSubtree(pager, child, depth + 1);
        try freePage(pager, child);
    }
}

pub fn countEntries(pager: *Pager, root: u32, depth: usize) Error!u64 {
    if (pager.page_count == 0) return 0;
    if (depth > max_depth) return error.Corrupt;
    const page = try getTreePage(pager, root);
    defer pager.release(page);
    if (isLeaf(page)) return cellCount(page);
    var total: u64 = if (pageType(page) == interior_index) cellCount(page) else 0;
    for (0..@as(usize, cellCount(page)) + 1) |i| total += try countEntries(pager, childOfCell(page, i), depth + 1);
    return total;
}

/// 左端の経路のページだけを読んで、エントリーの数を見積もる
pub fn estimateEntries(pager: *Pager, root: u32) Error!f64 {
    if (pager.page_count == 0) return 0;
    var estimate: f64 = 1;
    var number = root;
    for (0..max_depth + 1) |_| {
        const page = try getTreePage(pager, number);
        defer pager.release(page);
        if (isLeaf(page)) return estimate * @as(f64, @floatFromInt(cellCount(page)));
        estimate *= @floatFromInt(@as(u32, cellCount(page)) + 1);
        number = childOfCell(page, 0);
    }
    return error.Corrupt;
}

const Edit = struct {
    start: usize = 0,
    remove: usize = 0,
    insert: []const []const u8 = &.{},

    fn appliesInPlace(edit: Edit, pager: *Pager, page: *const Page) Error!bool {
        if (edit.insert.len == 0) return true;
        var space = freeSpace(page);
        for (edit.start..edit.start + edit.remove) |i| space += 2 + (try cellBytes(pager, page, i)).len;
        for (edit.insert) |cell| {
            const needed = 2 + @max(cell.len, min_cell_size);
            if (needed > space) return false;
            space -= needed;
        }
        return true;
    }

    fn apply(edit: Edit, pager: *Pager, page: *Page) Error!void {
        if (edit.remove == 1 and edit.insert.len == 1 and try overwriteInPage(pager, page, edit.start, edit.insert[0])) return;
        var needed: usize = 0;
        for (edit.insert) |cell| needed += 2 + @max(cell.len, min_cell_size);
        // セルの配列は、削除した数だけ縮む
        for (0..edit.remove) |_| try removeFromPage(pager, page, edit.start, needed > gapSize(page) + 2 * edit.remove);
        for (edit.insert, edit.start..) |cell, i| {
            const size = @max(cell.len, min_cell_size);
            // セルの配列を伸ばす分は、続きの空きから取る
            if (gapSize(page) >= 2) if (takeFreeBlock(page, size)) |start| {
                placeInPage(page, i, cell, start);
                continue;
            };
            if (gapSize(page) < size + 2) try defragment(pager, page);
            insertInPage(page, i, cell);
        }
    }
};

/// バランス調整中に 1 ページへ入れるセルの範囲
const CellRange = struct {
    start: usize,
    end: usize,
    used: usize,
};

pub const SeekBias = enum { before_equal, after_equal };

pub const Cursor = struct {
    pager: *Pager,
    root: u32,
    kind: TreeKind,
    keys: []const record.KeyPart = &.{},
    depth: usize = 0,
    pages: [max_depth]*Page = undefined,
    indexes: [max_depth]usize = undefined,
    state: enum { unpositioned, valid, end } = .unpositioned,
    /// pages をたどったときの Pager.tree_version
    tree_version: u64 = 0,
    /// 前回の park のときにいた葉のページ番号。葉にいなかったら 0
    parked_leaf: u32 = 0,

    pub fn init(pager: *Pager, root: u32, kind: TreeKind, keys: []const record.KeyPart) Cursor {
        return .{ .pager = pager, .root = root, .kind = kind, .keys = keys };
    }

    /// ページのピンを全て外す
    pub fn reset(self: *Cursor) void {
        while (self.depth > 0) self.popPage();
        self.state = .unpositioned;
    }

    /// ページを持ち続けて、すぐに同じ木を探し直すときに取得し直さずに済むようにする。
    /// 2 回続けて同じ葉で終わったら、次も近くを探すとみて葉まで保つ (seekRowid が葉の中だけで探せる)。
    /// そうでなければ根だけを保つ。ばらばらの位置を探すときに、当たらない葉を調べる手間をかけない
    pub fn park(self: *Cursor) void {
        const leaf = if (self.depth > 0 and isLeaf(self.top())) self.top().number else 0;
        const is_same_leaf = leaf != 0 and leaf == self.parked_leaf;
        self.parked_leaf = leaf;
        self.state = .unpositioned;
        if (is_same_leaf) return;
        while (self.depth > 1) self.popPage();
        self.indexes[0] = 0;
    }

    /// 同じ木をたどる other と同じ位置へ移動する
    pub fn follow(self: *Cursor, other: *const Cursor) void {
        self.reset();
        for (other.pages[0..other.depth]) |page| page.pins += 1;
        self.pages = other.pages;
        self.indexes = other.indexes;
        self.depth = other.depth;
        self.state = other.state;
        self.tree_version = other.tree_version;
    }

    fn pushPage(self: *Cursor, number: u32) Error!void {
        if (self.depth == max_depth) return error.Corrupt;
        const page = try getTreePage(self.pager, number);
        const expects_table = self.kind == .table;
        if ((pageType(page) == interior_table or pageType(page) == leaf_table) != expects_table) {
            self.pager.release(page);
            return error.Corrupt;
        }
        self.pages[self.depth] = page;
        self.indexes[self.depth] = 0;
        self.depth += 1;
    }

    fn popPage(self: *Cursor) void {
        self.depth -= 1;
        self.pager.release(self.pages[self.depth]);
    }

    fn top(self: *const Cursor) *Page {
        return self.pages[self.depth - 1];
    }

    fn topIndex(self: *Cursor) *usize {
        return &self.indexes[self.depth - 1];
    }

    fn descendToFirst(self: *Cursor) Error!void {
        while (!isLeaf(self.top())) try self.pushPage(childOfCell(self.top(), self.topIndex().*));
    }

    fn descendToLast(self: *Cursor) Error!void {
        while (true) {
            const page = self.top();
            self.topIndex().* = cellCount(page);
            if (isLeaf(page)) break;
            try self.pushPage(childOfCell(page, cellCount(page)));
        }
    }

    /// まだ 1 ページもない DB なら false
    fn openRoot(self: *Cursor) Error!bool {
        // 木の形が変わっていなければ、保持している根から始める
        if (self.depth > 0 and self.tree_version == self.pager.tree_version) {
            while (self.depth > 1) self.popPage();
            self.indexes[0] = 0;
            self.state = .unpositioned;
            return true;
        }
        self.reset();
        self.tree_version = self.pager.tree_version;
        if (self.pager.page_count == 0) {
            self.state = .end;
            return false;
        }
        try self.pushPage(self.root);
        return true;
    }

    pub fn first(self: *Cursor) Error!bool {
        if (!try self.openRoot()) return false;
        try self.descendToFirst();
        return self.settleForward();
    }

    pub fn last(self: *Cursor) Error!bool {
        return try self.moveToEnd() and try self.stepBackward();
    }

    /// 最後の要素の直後へ移動する。まだ 1 ページもない DB なら false
    fn moveToEnd(self: *Cursor) Error!bool {
        if (self.isOnLeaf() and self.isOnRightEdge()) {
            self.topIndex().* = cellCount(self.top());
            return true;
        }
        if (!try self.openRoot()) return false;
        try self.descendToLast();
        return true;
    }

    /// 現在位置がページの末尾を越えていれば、次の要素まで進める
    fn settleForward(self: *Cursor) Error!bool {
        while (self.topIndex().* >= cellCount(self.top())) {
            if (self.depth == 1) {
                self.state = .end;
                return false;
            }
            self.popPage();
            if (self.topIndex().* >= cellCount(self.top())) continue;
            if (self.kind == .index) break;
            self.topIndex().* += 1;
            try self.descendToFirst();
        }
        self.state = .valid;
        return true;
    }

    fn stepBackward(self: *Cursor) Error!bool {
        while (self.topIndex().* == 0) {
            if (self.depth == 1) {
                self.state = .end;
                return false;
            }
            self.popPage();
            if (self.topIndex().* == 0) continue;
            if (self.kind == .index) break;
            self.topIndex().* -= 1;
            try self.pushPage(childOfCell(self.top(), self.topIndex().*));
            try self.descendToLast();
        }
        self.topIndex().* -= 1;
        self.state = .valid;
        return true;
    }

    pub inline fn next(self: *Cursor) Error!bool {
        if (self.state != .valid) return false;
        const index = self.topIndex();
        index.* += 1;
        if (isLeaf(self.top()) and index.* < cellCount(self.top())) return true;
        return self.leavePage();
    }

    noinline fn leavePage(self: *Cursor) Error!bool {
        if (!isLeaf(self.top())) try self.descendToFirst();
        return self.settleForward();
    }

    pub fn previous(self: *Cursor) Error!bool {
        if (self.state != .valid) return false;
        if (!isLeaf(self.top())) {
            try self.pushPage(childOfCell(self.top(), self.topIndex().*));
            try self.descendToLast();
        }
        return self.stepBackward();
    }

    // ---- 検索 ----

    /// 前回たどった葉に今もいるか
    fn isOnLeaf(self: *const Cursor) bool {
        return self.depth > 0 and self.tree_version == self.pager.tree_version and isLeaf(self.top()) and cellCount(self.top()) > 0;
    }

    fn isOnRightEdge(self: *const Cursor) bool {
        for (self.pages[0 .. self.depth - 1], self.indexes[0 .. self.depth - 1]) |page, index| {
            if (index != cellCount(page)) return false;
        }
        return true;
    }

    /// 一致する行があれば true。なければ挿入位置を指す
    pub fn seekRowid(self: *Cursor, rowid: i64) Error!bool {
        if (self.isOnLeaf()) {
            if (try self.seekRowidInLeaf(rowid)) |is_match| return is_match;
        }
        if (!try self.openRoot()) return false;
        while (true) {
            const page = self.top();
            const is_leaf = isLeaf(page);
            const found = try self.searchRowid(page, rowid, is_leaf);
            self.topIndex().* = found.index;
            if (is_leaf) {
                if (found.is_match) self.state = .valid;
                return found.is_match;
            }
            try self.pushPage(childOfCell(page, found.index));
        }
    }

    /// 今いる葉だけを調べて位置を決める。この葉からは決められなければ null
    fn seekRowidInLeaf(self: *Cursor, rowid: i64) Error!?bool {
        const page = self.top();
        const count = cellCount(page);
        const index = self.topIndex();
        // 同じ行か、その次の行を続けて探すことが多い
        if (index.* < count) {
            const here_key = try rowidAt(self.pager, page, index.*, true);
            const is_following = rowid > here_key and index.* + 1 < count and
                try rowidAt(self.pager, page, index.* + 1, true) == rowid;
            if (is_following) index.* += 1;
            if (rowid == here_key or is_following) {
                self.state = .valid;
                return true;
            }
        }
        const last_key = try rowidAt(self.pager, page, count - 1, true);
        if (rowid > last_key) {
            // 木の最後の行より後ろなら、末尾の葉の終わりが挿入位置
            if (!self.isOnRightEdge()) return null;
            index.* = count;
            return false;
        }
        const first_key = try rowidAt(self.pager, page, 0, true);
        if (rowid < first_key) return null;
        const found: SearchResult = if (rowid == first_key)
            .{ .index = 0, .is_match = true }
        else
            try self.searchBetween(page, rowid, true, 0, first_key, count - 1, last_key);
        index.* = found.index;
        if (found.is_match) self.state = .valid;
        return found.is_match;
    }

    const SearchResult = struct { index: usize, is_match: bool };

    /// rowid 以上の最初のセルを探す
    fn searchRowid(self: *const Cursor, page: *const Page, rowid: i64, is_leaf: bool) Error!SearchResult {
        const count = cellCount(page);
        if (count == 0) return .{ .index = 0, .is_match = false };
        const high_key = try rowidAt(self.pager, page, count - 1, is_leaf);
        if (rowid > high_key) return .{ .index = count, .is_match = false };
        const low_key = try rowidAt(self.pager, page, 0, is_leaf);
        if (rowid <= low_key) return .{ .index = 0, .is_match = rowid == low_key };
        return self.searchBetween(page, rowid, is_leaf, 0, low_key, count - 1, high_key);
    }

    /// start のキー < rowid <= end のキー の範囲で、rowid 以上の最初のセルを探す。
    /// rowid は連番に近いことが多いので、予測が当たる間は両端の値から位置を決める
    inline fn searchBetween(self: *const Cursor, page: *const Page, rowid: i64, is_leaf: bool, start: usize, start_key: i64, end: usize, end_key: i64) Error!SearchResult {
        var low = start;
        var low_key = start_key;
        var high = end;
        var high_key = end_key;
        // 範囲を狭めた後の予測はほぼ当たる。偏った並びでは二分探索に切り替える
        var predictions_left: u8 = 4;
        while (high - low > 1) {
            const width = high - low;
            defer predictions_left -|= 1;
            const middle = if (predictions_left > 0) predicted: {
                const ratio = distance(low_key, rowid) / distance(low_key, high_key);
                const offset: usize = @intFromFloat(@as(f64, @floatFromInt(width)) * ratio);
                break :predicted low + std.math.clamp(offset, 1, width - 1);
            } else (low + high) / 2;
            const key = try rowidAt(self.pager, page, middle, is_leaf);
            if (key == rowid) return .{ .index = middle, .is_match = true };
            if (key < rowid) {
                low = middle;
                low_key = key;
            } else {
                high = middle;
                high_key = key;
            }
        }
        return .{ .index = high, .is_match = high_key == rowid };
    }

    fn distance(from: i64, to: i64) f64 {
        return @floatFromInt(@as(u64, @bitCast(to -% from)));
    }

    fn rowidAt(pager: *const Pager, page: *const Page, index: usize, is_leaf: bool) Error!i64 {
        const offset = cellOffset(page, index);
        var bytes: []const u8 = page.data[offset..pager.usable_size];
        if (is_leaf) {
            var size_len: usize = 1;
            while (size_len < @min(9, bytes.len) and bytes[size_len - 1] >= 0x80) size_len += 1;
            bytes = bytes[size_len..];
        } else bytes = bytes[4..];
        const rowid = record.readVarint(bytes) orelse return error.Corrupt;
        return @bitCast(rowid.value);
    }

    /// rowid 以上の最初の行へ移動する
    pub fn seekRowidForward(self: *Cursor, rowid: i64) Error!bool {
        if (try self.seekRowid(rowid)) return true;
        return self.depth > 0 and try self.settleForward();
    }

    /// rowid 以下の最後の行へ移動する
    pub fn seekRowidBackward(self: *Cursor, rowid: i64) Error!bool {
        if (try self.seekRowid(rowid)) return true;
        return self.depth > 0 and try self.stepBackward();
    }

    /// key の前方一致で、等しい要素の直前または直後の境界へ移動する
    fn seekBoundary(self: *Cursor, key: []const Value, bias: SeekBias) Error!void {
        if (!try self.openRoot()) return error.Corrupt;
        while (true) {
            const page = self.top();
            const is_leaf = isLeaf(page);
            // 二分探索の間は変わらない値。比較のたびにページのヘッダーから求め直さない
            const data = page.data;
            const pointers = data[pointerArray(page)..];
            const record_offset: usize = if (is_leaf) 0 else 4;
            var low: usize = 0;
            var high: usize = cellCount(page);
            while (low < high) {
                const middle = (low + high) / 2;
                const offset = std.mem.readInt(u16, pointers[2 * middle ..][0..2], .big) + record_offset;
                const order = self.compareSimple(data, offset, key) orelse try self.compareAt(page, middle, key);
                const is_before = switch (order) {
                    .lt => true,
                    .gt => false,
                    .eq => bias == .after_equal,
                };
                if (is_before) low = middle + 1 else high = middle;
            }
            self.topIndex().* = low;
            if (is_leaf) return;
            try self.pushPage(childOfCell(page, low));
        }
    }

    noinline fn compareAt(self: *Cursor, page: *const Page, index: usize, key: []const Value) Error!std.math.Order {
        const cell = try cellAt(self.pager, page, index);
        return self.comparePayload(&cell.payload, key);
    }

    /// data の offset から始まる短いレコードの、整数と文字列だけのキーなら、セルを解析せずに順序を返す
    inline fn compareSimple(self: *const Cursor, data: []const u8, offset: usize, key: []const Value) ?std.math.Order {
        // 最小のページでもオーバーフローしない長さ
        const max_size = 100;
        const size = data[offset];
        // compareSimple は、レコードの後ろ 8 バイトまで読む
        if (size > max_size or offset + 1 + size + 8 > data.len) return null;
        return record.compareSimple(data[offset + 1 ..][0..size], key, self.keys);
    }

    /// 現在の要素を key と比べる。found は現在の要素のペイロード
    pub fn compareCurrentTo(self: *Cursor, found: *const Payload, key: []const Value) Error!std.math.Order {
        const page = self.top();
        const offset = cellOffset(page, self.indexes[self.depth - 1]) + @as(usize, if (isLeaf(page)) 0 else 4);
        return self.compareSimple(page.data, offset, key) orelse self.comparePayload(found, key);
    }

    pub fn comparePayload(self: *Cursor, found: *const Payload, key: []const Value) Error!std.math.Order {
        if (found.overflow == 0) return record.compare(found.local, key, self.keys);
        const full = try self.pager.gpa.alloc(u8, found.total);
        defer self.pager.gpa.free(full);
        try readPayload(self.pager, found.*, full);
        return record.compare(full, key, self.keys);
    }

    pub fn seekKeyForward(self: *Cursor, key: []const Value, bias: SeekBias) Error!bool {
        try self.seekBoundary(key, bias);
        return self.settleForward();
    }

    pub fn seekKeyBackward(self: *Cursor, key: []const Value, bias: SeekBias) Error!bool {
        try self.seekBoundary(key, bias);
        return self.stepBackward();
    }

    /// 現在の要素が key の前方一致で等しいか
    pub fn matchesKey(self: *Cursor, key: []const Value) Error!bool {
        return try self.compareCurrent(key) == .eq;
    }

    pub fn compareCurrent(self: *Cursor, key: []const Value) Error!std.math.Order {
        const current = try self.payload();
        return self.comparePayload(&current, key);
    }

    // ---- 現在の要素 ----

    pub fn rowidOfCurrent(self: *Cursor) Error!i64 {
        return rowidAt(self.pager, self.top(), self.topIndex().*, true);
    }

    pub fn payload(self: *const Cursor) Error!Payload {
        var cell: Cell = undefined;
        try self.readCell(&cell);
        return cell.payload;
    }

    pub inline fn readCell(self: *const Cursor, cell: *Cell) Error!void {
        if (self.state != .valid) return error.Corrupt;
        const page = self.top();
        const index = self.indexes[self.depth - 1];
        if (readShortCell(self.pager, page, index, cell)) return;
        return readCellAt(self.pager, page, index, cell);
    }

    // ---- 変更 ----

    /// 直前の seekRowid が false を返した位置に挿入する
    pub fn insertRow(self: *Cursor, rowid: i64, bytes: []const u8) Error!void {
        var header: [18]u8 = undefined;
        var len = record.writeVarint(&header, bytes.len);
        len += record.writeVarint(header[len..], @bitCast(rowid));
        try self.insertPayload(header[0..len], bytes);
    }

    /// 既にある全ての行より大きい rowid だけを渡す
    pub fn appendRow(self: *Cursor, rowid: i64, bytes: []const u8) Error!void {
        if (!try self.moveToEnd()) return error.Corrupt;
        try self.insertRow(rowid, bytes);
    }

    pub fn insertKey(self: *Cursor, key: []const Value, bytes: []const u8) Error!void {
        try self.seekBoundary(key, .before_equal);
        try self.insertKeyHere(bytes);
    }

    /// 既にある全ての要素より後ろに並ぶ key だけを渡す
    pub fn appendKey(self: *Cursor, bytes: []const u8) Error!void {
        if (!try self.moveToEnd()) return error.Corrupt;
        try self.insertKeyHere(bytes);
    }

    fn insertKeyHere(self: *Cursor, bytes: []const u8) Error!void {
        var header: [9]u8 = undefined;
        const len = record.writeVarint(&header, bytes.len);
        try self.insertPayload(header[0..len], bytes);
    }

    fn insertPayload(self: *Cursor, header: []const u8, bytes: []const u8) Error!void {
        return self.writePayload(header, bytes, 0);
    }

    /// 現在位置から replaced 個の要素を、新しい 1 つの要素で置き換える
    fn writePayload(self: *Cursor, header: []const u8, bytes: []const u8, replaced: usize) Error!void {
        self.pager.cell_writes += 1;
        const gpa = self.pager.gpa;
        const local = localPayloadSize(self.pager.usable_size, self.kind, bytes.len);
        const has_overflow = local < bytes.len;
        const size = header.len + local + @as(usize, if (has_overflow) 4 else 0);
        var stack_buffer: [1024]u8 = undefined;
        const cell = if (size <= stack_buffer.len) stack_buffer[0..size] else try gpa.alloc(u8, size);
        defer if (size > stack_buffer.len) gpa.free(cell);
        @memcpy(cell[0..header.len], header);
        @memcpy(cell[header.len..][0..local], bytes[0..local]);
        if (has_overflow) {
            const overflow = try writeOverflow(self.pager, bytes[local..]);
            std.mem.writeInt(u32, cell[header.len + local ..][0..4], overflow, .big);
        }
        const level = self.depth - 1;
        try self.applyEdit(level, .{ .start = self.indexes[level], .remove = replaced, .insert = &.{cell} });
        if (self.isOnLeaf()) self.state = .unpositioned else self.reset();
    }

    /// 現在の行の内容を同じ rowid のまま置き換える
    pub fn replaceRow(self: *Cursor, rowid: i64, bytes: []const u8) Error!void {
        const page = self.top();
        // 書き込み可能にするとセルが動くことがあるので、先に済ませてから読む
        try makeWritable(self.pager, page);
        const old = (try cellAt(self.pager, page, self.topIndex().*)).payload;
        if (old.overflow == 0 and old.total == bytes.len) {
            @memcpy(@constCast(old.local), bytes);
            return;
        }
        if (old.overflow != 0) try freeOverflow(self.pager, old.overflow);
        var header: [18]u8 = undefined;
        var len = record.writeVarint(&header, bytes.len);
        len += record.writeVarint(header[len..], @bitCast(rowid));
        try self.writePayload(header[0..len], bytes, 1);
    }

    pub fn deleteCurrent(self: *Cursor) Error!void {
        self.pager.cell_writes += 1;
        const level = self.depth - 1;
        const page = self.pages[level];
        const index = self.indexes[level];
        const cell = try cellAt(self.pager, page, index);
        if (cell.payload.overflow != 0) try freeOverflow(self.pager, cell.payload.overflow);
        if (isLeaf(page)) {
            try self.applyEdit(level, .{ .start = index, .remove = 1 });
        } else try self.replaceWithPredecessor(level);
        self.reset();
    }

    /// 内部ページの要素は、左の部分木の最大要素で置き換えてから、葉の側を削除する
    fn replaceWithPredecessor(self: *Cursor, level: usize) Error!void {
        const gpa = self.pager.gpa;
        const index = self.indexes[level];
        const left_child = childOfCell(self.pages[level], index);
        try self.pushPage(left_child);
        try self.descendToLast();
        if (cellCount(self.top()) == 0) return error.Corrupt;
        const leaf_bytes = try cellBytes(self.pager, self.top(), cellCount(self.top()) - 1);

        const promoted = try gpa.alloc(u8, leaf_bytes.len + 4);
        defer gpa.free(promoted);
        std.mem.writeInt(u32, promoted[0..4], left_child, .big);
        @memcpy(promoted[4..], leaf_bytes);

        const predecessor = try cellAt(self.pager, self.top(), cellCount(self.top()) - 1);
        const key_bytes = try gpa.alloc(u8, predecessor.payload.total);
        defer gpa.free(key_bytes);
        try readPayload(self.pager, predecessor.payload, key_bytes);
        var key: std.ArrayList(Value) = .empty;
        defer key.deinit(gpa);
        try record.decodeAll(gpa, key_bytes, &key);

        while (self.depth - 1 > level) self.popPage();
        try self.applyEdit(level, .{ .start = index, .remove = 1, .insert = &.{promoted} });

        try self.seekBoundary(key.items, .before_equal);
        const leaf_level = self.depth - 1;
        try self.applyEdit(leaf_level, .{ .start = self.indexes[leaf_level], .remove = 1 });
    }

    fn applyEdit(self: *Cursor, level: usize, edit: Edit) Error!void {
        const page = self.pages[level];
        try makeWritable(self.pager, page);
        if (!try edit.appliesInPlace(self.pager, page)) return self.balance(level, edit);
        try edit.apply(self.pager, page);
        try auto_vacuum.recordCells(self.pager, page, edit.start, edit.insert.len);
        if (level == 0) return self.collapseRoot();
        if (edit.remove <= edit.insert.len) return;
        // 空きの合計は空きブロックを全てたどって求める。セルの多いページでは 4 回に 1 回だけ調べ、
        // 併合を最大 3 回の削除だけ遅らせる
        const count = cellCount(page);
        if (count >= 8 and count % 4 != 0) return;
        const is_underfull = freeSpace(page) > self.pager.usable_size * 2 / 3;
        if (is_underfull) try self.balance(level, .{});
    }

    /// 子が 1 つだけになった根に、その子の内容を移して木を低くする
    fn collapseRoot(self: *Cursor) Error!void {
        const root = self.pages[0];
        while (!isLeaf(root) and cellCount(root) == 0) {
            const child = try getTreePage(self.pager, childOfCell(root, 0));
            defer self.pager.release(child);
            const copy = try self.pager.gpa.dupe(u8, child.data);
            defer self.pager.gpa.free(copy);
            const source: Page = .{ .data = copy, .number = child.number };
            var needed = pointerArray(&source) + headerOffset(root);
            for (0..cellCount(&source)) |i| needed += 2 + (try cellBytes(self.pager, &source, i)).len;
            if (needed > self.pager.usable_size) return;
            try self.copyPage(&source, root);
            try auto_vacuum.recordPage(self.pager, root);
            try freePage(self.pager, child.number);
        }
    }

    fn copyPage(self: *Cursor, source: *const Page, target: *Page) Error!void {
        initPage(self.pager, target, pageType(source));
        for (0..cellCount(source)) |i| insertInPage(target, i, try cellBytes(self.pager, source, i));
        if (!isLeaf(source)) setChild(target, cellCount(target), childOfCell(source, cellCount(source)));
    }

    /// 根の内容を新しい子へ移し、スタックに子の段を挟む
    fn deepenRoot(self: *Cursor) Error!void {
        if (self.depth == max_depth) return error.Corrupt;
        const root = self.pages[0];
        const child = try allocatePage(self.pager);
        errdefer self.pager.release(child);
        try self.copyPage(root, child);
        // 内部ページには移動済みの区切りが残っているので、balance が書き直した後に記録する
        if (isLeaf(child)) try auto_vacuum.recordPage(self.pager, child);
        initPage(self.pager, root, pageType(root) & ~@as(u8, 8));
        setChild(root, 0, child.number);
        try auto_vacuum.recordPage(self.pager, root);
        std.mem.copyBackwards(*Page, self.pages[1 .. self.depth + 1], self.pages[0..self.depth]);
        std.mem.copyBackwards(usize, self.indexes[1 .. self.depth + 1], self.indexes[0..self.depth]);
        self.pages[1] = child;
        self.indexes[0] = 0;
        self.depth += 1;
    }

    /// level のページに edit を適用した結果を、隣接ページを含めて詰め直す
    fn balance(self: *Cursor, requested_level: usize, edit: Edit) Error!void {
        self.pager.tree_version += 1;
        var level = requested_level;
        if (level == 0) {
            try self.deepenRoot();
            level = 1;
        }
        const page = self.pages[level];
        const parent = self.pages[level - 1];
        const position = self.indexes[level - 1];
        try makeWritable(self.pager, parent);

        const is_append = edit.remove == 0 and edit.insert.len == 1 and edit.start == cellCount(page) and
            position == cellCount(parent) and isLeaf(page) and edit.start > 1;
        if (is_append) return self.appendPage(level, edit.insert[0]);

        var arena_state: std.heap.ArenaAllocator = .init(self.pager.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // あふれたページは、隣が空いていれば隣と均し、そうでなければ 2 つに分ける。
        // 常に両隣と均すと、3 ページ分のセルを頻繁に並べ直すことになる
        const span: usize = if (edit.insert.len <= edit.remove) 2 else if (try self.hasRoomBeside(parent, position)) 1 else 0;
        const first_sibling = if (span > 0 and position == cellCount(parent)) position -| span else position -| (span -| 1);
        const last_sibling = @min(first_sibling + span, cellCount(parent));
        const is_leaf = isLeaf(page);
        const keeps_dividers = pageType(page) != leaf_table;
        const page_type = pageType(page);

        var cells: std.ArrayList([]const u8) = .empty;
        var siblings: std.ArrayList(*Page) = .empty;
        defer for (siblings.items) |sibling| self.pager.release(sibling);
        var right_child: u32 = 0;
        for (first_sibling..last_sibling + 1) |i| {
            const sibling = try getTreePage(self.pager, childOfCell(parent, i));
            try siblings.append(arena, sibling);
            if (pageType(sibling) != page_type) return error.Corrupt;
            const source: Page = .{ .data = try arena.dupe(u8, sibling.data), .number = sibling.number };
            const sibling_edit: Edit = if (i == position) edit else .{};
            const count: usize = cellCount(&source);
            for (0..sibling_edit.start) |j| try cells.append(arena, try cellBytes(self.pager, &source, j));
            try cells.appendSlice(arena, sibling_edit.insert);
            for (sibling_edit.start + sibling_edit.remove..count) |j| try cells.append(arena, try cellBytes(self.pager, &source, j));
            if (!is_leaf) right_child = childOfCell(&source, count);
            if (i == last_sibling or !keeps_dividers) continue;
            const divider = try arena.dupe(u8, try cellBytes(self.pager, parent, i));
            if (is_leaf) {
                try cells.append(arena, divider[4..]);
            } else {
                std.mem.writeInt(u32, divider[0..4], right_child, .big);
                try cells.append(arena, divider);
            }
        }

        const ranges = try self.distribute(arena, cells.items, is_leaf, keeps_dividers);
        while (siblings.items.len < ranges.len) {
            const added = try allocatePage(self.pager);
            try siblings.append(arena, added);
        }
        const dividers = try arena.alloc([]const u8, ranges.len - 1);
        for (ranges, 0..) |range, i| {
            const target = siblings.items[i];
            try self.pager.write(target);
            initPage(self.pager, target, page_type);
            for (cells.items[range.start..range.end], 0..) |cell, j| insertInPage(target, j, cell);
            const is_last = i + 1 == ranges.len;
            if (!is_leaf) {
                const child = if (is_last) right_child else std.mem.readInt(u32, cells.items[range.end][0..4], .big);
                setChild(target, cellCount(target), child);
            }
            try auto_vacuum.recordPage(self.pager, target);
            if (!is_last) dividers[i] = try makeDivider(self.pager, arena, target, cells.items, range.end, is_leaf, keeps_dividers);
        }
        const last_child = siblings.items[ranges.len - 1].number;
        setChild(parent, last_sibling, last_child);
        try auto_vacuum.setPointer(self.pager, last_child, .tree, parent.number);
        for (siblings.items[ranges.len..]) |surplus| try freePage(self.pager, surplus.number);
        self.indexes[level - 1] = first_sibling;
        try self.applyEdit(level - 1, .{ .start = first_sibling, .remove = last_sibling - first_sibling, .insert = dividers });
    }

    /// balance があふれたページと一緒に均す隣のページに、均す手間に見合う空きがあるか
    fn hasRoomBeside(self: *Cursor, parent: *const Page, position: usize) Error!bool {
        if (cellCount(parent) == 0) return false;
        const beside = if (position == cellCount(parent)) position - 1 else position + 1;
        const page = try getTreePage(self.pager, childOfCell(parent, beside));
        defer self.pager.release(page);
        return freeSpace(page) > self.pager.usable_size / 4;
    }

    fn makeDivider(pager: *const Pager, arena: Allocator, page: *const Page, cells: []const []const u8, end: usize, is_leaf: bool, keeps_dividers: bool) Error![]u8 {
        if (!keeps_dividers) {
            var last_cell: Cell = undefined;
            try parseCell(pager, leaf_table, cells[end - 1], &last_cell);
            const divider = try arena.alloc(u8, 13);
            std.mem.writeInt(u32, divider[0..4], page.number, .big);
            return divider[0 .. 4 + record.writeVarint(divider[4..], @bitCast(last_cell.rowid))];
        }
        const content = if (is_leaf) cells[end] else cells[end][4..];
        const divider = try arena.alloc(u8, content.len + 4);
        std.mem.writeInt(u32, divider[0..4], page.number, .big);
        @memcpy(divider[4..], content);
        return divider;
    }

    /// セルを必要最小限のページ数に分け、末尾のページが空きすぎないように右へ移す
    fn distribute(self: *Cursor, arena: Allocator, cells: []const []const u8, is_leaf: bool, keeps_dividers: bool) Error![]CellRange {
        const capacity = self.pager.usable_size - @as(usize, if (is_leaf) 8 else 12);
        const divider_count: usize = if (keeps_dividers) 1 else 0;
        var ranges: std.ArrayList(CellRange) = .empty;
        var current: CellRange = .{ .start = 0, .end = 0, .used = 0 };
        for (cells, 0..) |cell, i| {
            const size = spaceFor(cell);
            if (current.used + size > capacity) {
                current.end = i;
                try ranges.append(arena, current);
                current = .{ .start = i + divider_count, .end = 0, .used = if (keeps_dividers) 0 else size };
            } else current.used += size;
        }
        current.end = cells.len;
        try ranges.append(arena, current);

        var i = ranges.items.len - 1;
        while (i > 0) : (i -= 1) {
            const right = &ranges.items[i];
            const left = &ranges.items[i - 1];
            while (left.end > left.start + 1) {
                const leaving = spaceFor(cells[left.end - 1]);
                const arriving = if (keeps_dividers) spaceFor(cells[left.end]) else leaving;
                const is_right_empty = right.end == right.start;
                if (right.used + arriving > capacity) break;
                if (!is_right_empty and right.used + arriving > left.used - leaving) break;
                right.start -= 1;
                right.used += arriving;
                left.end -= 1;
                left.used -= leaving;
            }
        }
        return ranges.items;
    }

    fn spaceFor(cell: []const u8) usize {
        return 2 + @max(cell.len, min_cell_size);
    }

    /// 昇順の挿入では既存ページを詰めたまま残し、新しい要素だけを次のページに置く
    fn appendPage(self: *Cursor, level: usize, cell: []const u8) Error!void {
        const page = self.pages[level];
        const parent = self.pages[level - 1];
        const added = try allocatePage(self.pager);
        defer self.pager.release(added);
        initPage(self.pager, added, pageType(page));
        insertInPage(added, 0, cell);
        try auto_vacuum.recordPage(self.pager, added);
        try auto_vacuum.setPointer(self.pager, added.number, .tree, parent.number);
        const last_index = cellCount(page) - 1;
        const last_cell = try cellBytes(self.pager, page, last_index);
        const buffer = try self.pager.gpa.alloc(u8, 13 + last_cell.len);
        defer self.pager.gpa.free(buffer);
        std.mem.writeInt(u32, buffer[0..4], page.number, .big);
        const divider = if (self.kind == .table)
            buffer[0 .. 4 + record.writeVarint(buffer[4..], @bitCast(try rowidAt(self.pager, page, last_index, true)))]
        else divider: {
            // インデックスでは、区切りも要素の 1 つになる
            @memcpy(buffer[4..][0..last_cell.len], last_cell);
            const moved = buffer[0 .. 4 + last_cell.len];
            try removeFromPage(self.pager, page, last_index, false);
            break :divider moved;
        };
        const position = cellCount(parent);
        setChild(parent, position, added.number);
        try self.applyEdit(level - 1, .{ .start = position, .insert = &.{divider} });
    }
};
