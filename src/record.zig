const std = @import("std");
const os = @import("os.zig");
const value_module = @import("value.zig");
const Value = value_module.Value;
const Collation = value_module.Collation;
const Allocator = std.mem.Allocator;
const Error = os.Error;

pub const KeyPart = struct {
    collation: Collation = .binary,
    descending: bool = false,
};

const Varint = struct { value: u64, len: usize };

pub inline fn readVarint(bytes: []const u8) ?Varint {
    if (bytes.len == 0) return null;
    if (bytes[0] < 0x80) return .{ .value = bytes[0], .len = 1 };
    if (bytes.len >= 3) {
        const high = @as(u64, bytes[0] & 0x7f) << 7 | (bytes[1] & 0x7f);
        if (bytes[1] < 0x80) return .{ .value = high, .len = 2 };
        if (bytes[2] < 0x80) return .{ .value = high << 7 | bytes[2], .len = 3 };
    }
    return readLongVarint(bytes);
}

fn readLongVarint(bytes: []const u8) ?Varint {
    var value: u64 = 0;
    for (0..8) |i| {
        if (i >= bytes.len) return null;
        value = value << 7 | (bytes[i] & 0x7f);
        if (bytes[i] < 0x80) return .{ .value = value, .len = i + 1 };
    }
    if (bytes.len < 9) return null;
    return .{ .value = value << 8 | bytes[8], .len = 9 };
}

pub fn varintSize(value: u64) usize {
    if (value >> 56 != 0) return 9;
    return @max(1, (64 - @as(usize, @clz(value)) + 6) / 7);
}

pub fn writeVarint(buffer: []u8, value: u64) usize {
    const len = varintSize(value);
    var rest = value;
    if (len == 9) {
        buffer[8] = @truncate(rest);
        rest >>= 8;
        var i: usize = 8;
        while (i > 0) : (rest >>= 7) {
            i -= 1;
            buffer[i] = @as(u8, @truncate(rest)) | 0x80;
        }
        return 9;
    }
    var i = len;
    while (i > 0) : (rest >>= 7) {
        i -= 1;
        buffer[i] = @as(u8, @truncate(rest & 0x7f)) | @as(u8, if (i + 1 == len) 0 else 0x80);
    }
    return len;
}

/// シリアルタイプ 0〜9 の本体の長さ
const fixed_sizes = [_]u8{ 0, 1, 2, 3, 4, 6, 8, 8, 0, 0, 0, 0 };

pub inline fn serialSize(serial_type: u64) usize {
    // 壊れたファイルの巨大な値でも、32 ビット環境の usize に収める
    return if (serial_type < 12) fixed_sizes[@intCast(serial_type)] else @intCast(@min((serial_type - 12) / 2, std.math.maxInt(i32)));
}

pub fn decode(serial_type: u64, bytes: []const u8) Value {
    return switch (serial_type) {
        0, 10, 11 => .null,
        1...6 => .{ .int = decodeInt(serial_type, bytes) },
        7 => real: {
            const number: f64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .big));
            break :real if (std.math.isNan(number)) .null else .{ .real = number };
        },
        8 => .{ .int = 0 },
        9 => .{ .int = 1 },
        else => if (serial_type & 1 == 1) .{ .text = bytes } else .{ .blob = bytes },
    };
}

fn decodeInt(serial_type: u64, bytes: []const u8) i64 {
    return switch (serial_type) {
        1 => std.mem.readInt(i8, bytes[0..1], .big),
        2 => std.mem.readInt(i16, bytes[0..2], .big),
        3 => std.mem.readInt(i24, bytes[0..3], .big),
        4 => std.mem.readInt(i32, bytes[0..4], .big),
        5 => std.mem.readInt(i48, bytes[0..6], .big),
        else => std.mem.readInt(i64, bytes[0..8], .big),
    };
}

pub fn decodeAll(gpa: Allocator, bytes: []const u8, values: *std.ArrayList(Value)) Error!void {
    var fields = FieldIterator.init(bytes) orelse return error.Corrupt;
    while (try fields.next()) |value| try values.append(gpa, value);
}

pub const FieldIterator = struct {
    bytes: []const u8,
    header_position: usize,
    header_end: usize,
    body_position: usize,

    pub fn init(bytes: []const u8) ?FieldIterator {
        const header_size = readVarint(bytes) orelse return null;
        if (header_size.value > bytes.len) return null;
        const end: usize = @intCast(header_size.value);
        return .{ .bytes = bytes, .header_position = header_size.len, .header_end = end, .body_position = end };
    }

    pub inline fn next(self: *FieldIterator) Error!?Value {
        if (self.header_position >= self.header_end) return null;
        const serial_type = readVarint(self.bytes[self.header_position..]) orelse return error.Corrupt;
        self.header_position += serial_type.len;
        const size = serialSize(serial_type.value);
        if (size > self.bytes.len - self.body_position) return error.Corrupt;
        defer self.body_position += size;
        return decode(serial_type.value, self.bytes[self.body_position..][0..size]);
    }
};

/// key が短いときは先頭の列だけを比べる
pub fn compare(bytes: []const u8, key: []const Value, parts: []const KeyPart) Error!std.math.Order {
    var fields = FieldIterator.init(bytes) orelse return error.Corrupt;
    for (key, 0..) |expected, i| {
        const actual = try fields.next() orelse return .lt;
        const part: KeyPart = if (i < parts.len) parts[i] else .{};
        const order = value_module.compare(actual, expected, part.collation);
        if (order != .eq) return if (part.descending) order.invert() else order;
    }
    return .eq;
}

/// compare と同じ結果を、整数と文字列だけの短いレコードに限って速く求める。扱えない形なら null。
/// bytes の後ろ 8 バイトも読める領域であること
pub inline fn compareSimple(bytes: []const u8, key: []const Value, parts: []const KeyPart) ?std.math.Order {
    if (bytes.len == 0 or bytes[0] >= 0x80 or bytes[0] > bytes.len) return null;
    const header_size: usize = bytes[0];
    var start = header_size;
    for (key, 0..) |*expected, i| {
        if (i + 1 >= header_size) return null;
        const serial_type = bytes[i + 1];
        if (serial_type >= 0x80) return null;
        const end = start + serialSize(serial_type);
        if (end > bytes.len) return null;
        const part: KeyPart = if (i < parts.len) parts[i] else .{};
        const order = switch (expected.*) {
            .int => |int| switch (serial_type) {
                // 8 バイトをまとめて読み、上位の size バイトを符号付きで取り出す
                1...6 => std.math.order(std.mem.readInt(i64, bytes.ptr[start..][0..8], .big) >> @intCast(64 - 8 * (end - start)), int),
                8, 9 => std.math.order(serial_type - 8, int),
                else => return null,
            },
            .text => |text| if (serial_type >= 13 and serial_type & 1 == 1 and part.collation == .binary)
                value_module.orderBytes(bytes[start..end], text)
            else
                return null,
            else => return null,
        };
        if (order != .eq) return if (part.descending) order.invert() else order;
        start = end;
    }
    return .eq;
}

fn serialType(value: Value) u64 {
    return switch (value) {
        .null => 0,
        .int => |number| intSerialType(number),
        .real => 7,
        .text => |text| text.len * 2 + 13,
        .blob => |blob| blob.len * 2 + 12,
    };
}

fn intSerialType(number: i64) u64 {
    if (number == 0) return 8;
    if (number == 1) return 9;
    const magnitude = if (number < 0) ~number else number;
    if (magnitude <= 0x7f) return 1;
    if (magnitude <= 0x7fff) return 2;
    if (magnitude <= 0x7fffff) return 3;
    if (magnitude <= 0x7fffffff) return 4;
    if (magnitude <= 0x7fffffffffff) return 5;
    return 6;
}

/// buffer の内容を values のレコードで置き換える
pub fn encode(gpa: Allocator, buffer: *std.ArrayList(u8), values: []const Value) Error!void {
    var types_size: usize = 0;
    var body_size: usize = 0;
    for (values) |*value| {
        const serial_type = serialType(value.*);
        types_size += if (serial_type < 0x80) 1 else varintSize(serial_type);
        body_size += serialSize(serial_type);
    }
    var header_size = types_size + 1;
    while (types_size + varintSize(header_size) > header_size) header_size += 1;
    // 整数は 8 バイトまとめて書くので、末尾に余白を持つ
    try buffer.resize(gpa, header_size + body_size + 8);
    buffer.items.len -= 8;
    const bytes = buffer.items.ptr;
    var header_position = writeVarint(bytes[0..9], header_size);
    var position = header_size;
    for (values) |*value| {
        const serial_type = serialType(value.*);
        if (serial_type < 0x80) {
            bytes[header_position] = @intCast(serial_type);
            header_position += 1;
        } else header_position += writeVarint(bytes[header_position..][0..9], serial_type);
        const size = serialSize(serial_type);
        switch (value.*) {
            .null => {},
            .int => |number| writeInt(bytes[position..][0..8], number, size),
            .real => |number| writeInt(bytes[position..][0..8], @bitCast(number), size),
            .text, .blob => |content| @memcpy(bytes[position..][0..size], content),
        }
        position += size;
    }
}

/// buffer の内容を、old のレコードの列のうち is_changed の列だけを values の値に替えたレコードで置き換える。
/// 変わらない列は、続く範囲ごとにまとめてバイト列を写す。変わる列がないか、old の列が最後に変わる列まで届かなければ false (buffer の内容は不定)
pub fn encodeReplacing(gpa: Allocator, buffer: *std.ArrayList(u8), old: []const u8, values: []const Value, is_changed: []const bool) Error!bool {
    const old_header = readVarint(old) orelse return error.Corrupt;
    if (old_header.value > old.len) return error.Corrupt;
    const old_end: usize = @intCast(old_header.value);
    const count = (std.mem.lastIndexOfScalar(bool, is_changed, true) orelse return false) + 1;
    // 変わる列の分だけ、古いレコードの大きさを直す。最後に変わる列より後ろは読まない
    var types_size: usize = old_end - old_header.len;
    var body_size: usize = old.len - old_end;
    var old_position = old_header.len;
    for (values[0..count], is_changed[0..count]) |*value, changed| {
        if (old_position >= old_end) return false;
        const stored = readVarint(old[old_position..old_end]) orelse return error.Corrupt;
        old_position += stored.len;
        if (!changed) continue;
        const serial_type = serialType(value.*);
        const old_size = serialSize(stored.value);
        if (old_size > body_size) return error.Corrupt;
        types_size = types_size - stored.len + varintSize(serial_type);
        body_size = body_size - old_size + serialSize(serial_type);
    }
    var header_size = types_size + 1;
    while (types_size + varintSize(header_size) > header_size) header_size += 1;
    try buffer.resize(gpa, header_size + body_size + 8);
    buffer.items.len -= 8;
    const bytes = buffer.items.ptr;
    var header_position = writeVarint(bytes[0..9], header_size);
    var position = header_size;
    old_position = old_header.len;
    var old_body = old_end;
    // 変わらない列の続く範囲の、古いレコードでの始まり
    var run_type = old_position;
    var run_body = old_body;
    for (values[0..count], is_changed[0..count]) |*value, changed| {
        const stored = readVarint(old[old_position..old_end]) orelse return error.Corrupt;
        const old_size = serialSize(stored.value);
        if (old_size > old.len - old_body) return error.Corrupt;
        if (changed) {
            header_position += copy(bytes[header_position..], old[run_type..old_position]);
            position += copy(bytes[position..], old[run_body..old_body]);
            const serial_type = serialType(value.*);
            header_position += writeVarint(bytes[header_position..][0..9], serial_type);
            const size = serialSize(serial_type);
            switch (value.*) {
                .null => {},
                .int => |number| writeInt(bytes[position..][0..8], number, size),
                .real => |number| writeInt(bytes[position..][0..8], @bitCast(number), size),
                .text, .blob => |content| @memcpy(bytes[position..][0..size], content),
            }
            position += size;
        }
        old_position += stored.len;
        old_body += old_size;
        if (changed) {
            run_type = old_position;
            run_body = old_body;
        }
    }
    header_position += copy(bytes[header_position..], old[run_type..old_end]);
    position += copy(bytes[position..], old[run_body..]);
    return header_position == header_size and position == buffer.items.len;
}

/// source を target の先頭へ写し、写したバイト数を返す。続く変わる列の間は空になるので、memcpy を呼ばない
inline fn copy(target: [*]u8, source: []const u8) usize {
    if (source.len > 0) @memcpy(target[0..source.len], source);
    return source.len;
}

/// number の下位 size バイトをビッグエンディアンで書く。target の残りは書き換わる
inline fn writeInt(target: *[8]u8, number: i64, size: usize) void {
    if (size == 0) return;
    const shifted = @as(u64, @bitCast(number)) << @intCast(64 - 8 * size);
    std.mem.writeInt(u64, target, shifted, .big);
}

test "varint は全長で往復する" {
    var buffer: [9]u8 = undefined;
    for (0..64) |shift| {
        for ([_]u64{ 0, 1 }) |delta| {
            const value = (@as(u64, 1) << @intCast(shift)) -% delta;
            const len = writeVarint(&buffer, value);
            const decoded = readVarint(buffer[0..len]).?;
            try std.testing.expectEqual(value, decoded.value);
            try std.testing.expectEqual(len, decoded.len);
        }
    }
    try std.testing.expectEqual(9, writeVarint(&buffer, std.math.maxInt(u64)));
    try std.testing.expectEqual(std.math.maxInt(u64), readVarint(&buffer).?.value);
}

test "レコードは全ての型で往復する" {
    const gpa = std.testing.allocator;
    const values = [_]Value{
        .null,
        .{ .int = 0 },
        .{ .int = 1 },
        .{ .int = -1 },
        .{ .int = 127 },
        .{ .int = -32769 },
        .{ .int = 1 << 40 },
        .{ .int = std.math.minInt(i64) },
        .{ .real = 1.5 },
        .{ .text = "文字列" },
        .{ .blob = "\x00\xff" },
    };
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    try encode(gpa, &buffer, &values);
    var decoded: std.ArrayList(Value) = .empty;
    defer decoded.deinit(gpa);
    try decodeAll(gpa, buffer.items, &decoded);
    try std.testing.expectEqualDeep(@as([]const Value, &values), decoded.items);
    try std.testing.expectEqual(.eq, try compare(buffer.items, &values, &.{}));
}

test "encodeReplacing は変わる列だけを替えたレコードを作る" {
    const gpa = std.testing.allocator;
    const old_values = [_]Value{ .null, .{ .int = 1 }, .{ .text = "abc" }, .{ .int = 300 }, .{ .blob = "\x00" } };
    // 変わる列の型とバイト数が変わり、ヘッダーの serial type も 1 バイトから 2 バイトになる
    const long: [70]u8 = @splat('x');
    const new_values = [_]Value{ .null, .{ .text = &long }, .{ .text = "abc" }, .{ .real = 2.5 }, .{ .blob = "\x00" } };
    const is_changed = [_]bool{ false, true, false, true, false };
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(gpa);
    try encode(gpa, &old, &old_values);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try encode(gpa, &expected, &new_values);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    try std.testing.expect(try encodeReplacing(gpa, &buffer, old.items, &new_values, &is_changed));
    try std.testing.expectEqualSlices(u8, expected.items, buffer.items);
    // 古いレコードに変わる列がなければ写さない
    try encode(gpa, &old, old_values[0..3]);
    try std.testing.expect(!try encodeReplacing(gpa, &buffer, old.items, &new_values, &is_changed));
}
