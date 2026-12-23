//! 値と JSON の変換
//!
//! 値は次の形にする。数の種類と BLOB を、JSON の型だけでは区別できないため
//! - NULL: null
//! - 整数: JavaScript の数で誤差なく表せる範囲は数、それ以外は {"int":"10 進"}
//! - 実数: {"real":"文字列"}
//! - 文字列: 文字列。UTF-8 として正しくないバイトは U+FFFD にする
//! - BLOB: {"blob":"16 進","size":バイト数}
const std = @import("std");
const sqbyte = @import("sqbyte");
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Value = sqbyte.Value;

/// 表示用に送る BLOB の先頭のバイト数
pub const blob_preview_size = 32;
const max_safe_integer = (1 << 53) - 1;

pub fn writeString(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var rest = text;
    while (rest.len > 0) {
        const valid = validPrefixLength(rest);
        try std.json.Stringify.encodeJsonStringChars(rest[0..valid], .{}, w);
        rest = rest[valid..];
        if (rest.len == 0) break;
        try w.writeAll("\\ufffd");
        rest = rest[1..];
    }
    try w.writeByte('"');
}

fn validPrefixLength(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
        if (i + length > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i..][0..length]) catch return i;
        i += length;
    }
    return i;
}

/// 画面に出す値。実数は sqbyte の CLI と同じ書き方にし、BLOB は先頭だけを送る
pub fn writeCell(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .null, .int, .text => try writeExact(w, value),
        .real => {
            var buffer: [40]u8 = undefined;
            try w.print("{{\"real\":\"{s}\"}}", .{sqbyte.formatNumber(&buffer, value)});
        },
        .blob => |bytes| try writeBlob(w, bytes[0..@min(bytes.len, blob_preview_size)], bytes.len),
    }
}

/// parseKey で同じ値に戻せる形
pub fn writeKey(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .real => |real| try w.print("{{\"real\":\"{d}\"}}", .{real}),
        .blob => |bytes| try writeBlob(w, bytes, bytes.len),
        else => try writeExact(w, value),
    }
}

fn writeExact(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .null => try w.writeAll("null"),
        .int => |int| if (@abs(int) <= max_safe_integer)
            try w.print("{d}", .{int})
        else
            try w.print("{{\"int\":\"{d}\"}}", .{int}),
        .text => |text| try writeString(w, text),
        .real, .blob => unreachable,
    }
}

fn writeBlob(w: *Writer, bytes: []const u8, size: usize) Writer.Error!void {
    try w.print("{{\"blob\":\"{x}\",\"size\":{d}}}", .{ bytes, size });
}

/// writeKey で書いた値の配列を読む。文字列と BLOB は arena に置く
pub fn parseKey(arena: Allocator, text: []const u8) ![]Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    if (parsed != .array) return error.InvalidKey;
    const values = try arena.alloc(Value, parsed.array.items.len);
    for (parsed.array.items, values) |item, *value| value.* = try parseValue(arena, item);
    return values;
}

/// writeKey の形の値を読む。数は JSON の数でもよい
pub fn parseValue(arena: Allocator, item: std.json.Value) !Value {
    switch (item) {
        .null => return .null,
        .integer => |int| return .{ .int = int },
        .float => |real| return .fromReal(real),
        .number_string => |text| return .fromReal(try std.fmt.parseFloat(f64, text)),
        .string => |text| return .{ .text = text },
        .object => |object| {
            if (object.count() == 1) if (object.get("int")) |field| if (field == .string)
                return .{ .int = try std.fmt.parseInt(i64, field.string, 10) };
            if (object.count() == 1) if (object.get("real")) |field| if (field == .string)
                return .fromReal(try std.fmt.parseFloat(f64, field.string));
            if (object.get("blob")) |field| if (field == .string) {
                const bytes = try arena.alloc(u8, field.string.len / 2);
                return .{ .blob = try std.fmt.hexToBytes(bytes, field.string) };
            };
            return error.InvalidKey;
        },
        else => return error.InvalidKey,
    }
}

/// 値を SQL のリテラルにする。実数は読み直すと同じ値になる書き方にする
pub fn writeLiteral(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .null => try w.writeAll("NULL"),
        .int => |int| try w.print("{d}", .{int}),
        .real => |real| {
            if (std.math.isInf(real)) return w.writeAll(if (real > 0) "1e999" else "-1e999");
            const magnitude = @abs(real);
            if (magnitude != 0 and (magnitude >= 1e16 or magnitude < 1e-4)) return w.print("{e}", .{real});
            var buffer: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d}", .{real}) catch unreachable;
            try w.writeAll(text);
            if (std.mem.findScalar(u8, text, '.') == null) try w.writeAll(".0");
        },
        .text => |text| {
            try w.writeByte('\'');
            for (text) |byte| {
                if (byte == '\'') try w.writeByte('\'');
                try w.writeByte(byte);
            }
            try w.writeByte('\'');
        },
        .blob => |bytes| try w.print("X'{X}'", .{bytes}),
    }
}

const testing = std.testing;

test "値を SQL のリテラルにする" {
    var output: Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    const values = [_]Value{ .null, .{ .int = -7 }, .{ .real = 4.5 }, .{ .real = 3 }, .{ .real = 0.1 }, .{ .real = 1e300 }, .{ .real = -std.math.inf(f64) }, .{ .text = "it's" }, .{ .blob = "\x00\xab" } };
    for (values) |value| {
        try writeLiteral(&output.writer, value);
        try output.writer.writeByte(' ');
    }
    try testing.expectEqualStrings("NULL -7 4.5 3.0 0.1 1e300 -1e999 'it''s' X'00AB' ", output.written());
}

fn expectCell(value: Value, expected: []const u8) !void {
    var output: Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try writeCell(&output.writer, value);
    try testing.expectEqualStrings(expected, output.written());
}

test "値を JSON にする" {
    try expectCell(.null, "null");
    try expectCell(.{ .int = -42 }, "-42");
    try expectCell(.{ .int = max_safe_integer }, "9007199254740991");
    try expectCell(.{ .int = max_safe_integer + 1 }, "{\"int\":\"9007199254740992\"}");
    try expectCell(.{ .real = 1 }, "{\"real\":\"1.0\"}");
    try expectCell(.{ .real = std.math.inf(f64) }, "{\"real\":\"Inf\"}");
    try expectCell(.{ .text = "a\"b\\c\n\x01é" }, "\"a\\\"b\\\\c\\n\\u0001é\"");
    try expectCell(.{ .text = "a\xffb\xe3\x81" }, "\"a\\ufffdb\\ufffd\\ufffd\"");
    try expectCell(.{ .blob = "\x00\xab" }, "{\"blob\":\"00ab\",\"size\":2}");
    const long_blob: [blob_preview_size + 8]u8 = @splat(0x11);
    const preview: [blob_preview_size * 2]u8 = @splat('1');
    try expectCell(.{ .blob = &long_blob }, "{\"blob\":\"" ++ preview ++ "\",\"size\":40}");
}

test "キーは同じ値に戻せる" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long_blob: [40]u8 = @splat(0x22);
    const values = [_]Value{ .null, .{ .int = std.math.minInt(i64) }, .{ .real = 0.1 }, .{ .text = "k\"" }, .{ .blob = &long_blob } };
    var output: Writer.Allocating = .init(arena);
    try output.writer.writeByte('[');
    for (values, 0..) |value, i| {
        if (i > 0) try output.writer.writeByte(',');
        try writeKey(&output.writer, value);
    }
    try output.writer.writeByte(']');
    const parsed = try parseKey(arena, output.written());
    try testing.expectEqual(values.len, parsed.len);
    for (values, parsed) |expected, actual| switch (expected) {
        .null => try testing.expect(actual == .null),
        .int => |int| try testing.expectEqual(int, actual.int),
        .real => |real| try testing.expectEqual(real, actual.real),
        .text => |text| try testing.expectEqualStrings(text, actual.text),
        .blob => |blob| try testing.expectEqualSlices(u8, blob, actual.blob),
    };
    try testing.expectError(error.InvalidKey, parseKey(arena, "{\"a\":1}"));
}
