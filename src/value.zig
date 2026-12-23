const std = @import("std");
const decimal_module = @import("decimal.zig");
const Order = std.math.Order;
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    null,
    int: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,

    pub fn fromBool(condition: bool) Value {
        return .{ .int = @intFromBool(condition) };
    }

    pub fn fromReal(number: f64) Value {
        return if (std.math.isNan(number)) .null else .{ .real = number };
    }

    pub fn dupe(value: Value, gpa: Allocator) Allocator.Error!Value {
        return switch (value) {
            .text => |text| .{ .text = try gpa.dupe(u8, text) },
            .blob => |blob| .{ .blob = try gpa.dupe(u8, blob) },
            else => value,
        };
    }
};

pub const Collation = enum {
    binary,
    nocase,
    rtrim,

    pub fn parse(name: []const u8) ?Collation {
        for (std.enums.values(Collation)) |collation| if (std.ascii.eqlIgnoreCase(name, @tagName(collation))) return collation;
        return null;
    }
};

pub const Affinity = enum {
    blob,
    text,
    numeric,
    integer,
    real,

    pub fn isNumeric(affinity: Affinity) bool {
        return @intFromEnum(affinity) >= @intFromEnum(Affinity.numeric);
    }

    pub fn fromDeclaration(declaration: []const u8) Affinity {
        const contains = std.ascii.findIgnoreCase;
        if (contains(declaration, "INT") != null) return .integer;
        for ([_][]const u8{ "CHAR", "CLOB", "TEXT" }) |word| if (contains(declaration, word) != null) return .text;
        if (declaration.len == 0 or contains(declaration, "BLOB") != null) return .blob;
        for ([_][]const u8{ "REAL", "FLOA", "DOUB" }) |word| if (contains(declaration, word) != null) return .real;
        return .numeric;
    }
};

// ---- 比較 ----

fn typeRank(value: Value) u8 {
    return switch (value) {
        .null => 0,
        .int, .real => 1,
        .text => 2,
        .blob => 3,
    };
}

pub fn compare(a: Value, b: Value, collation: Collation) Order {
    if (a == .int and b == .int) return std.math.order(a.int, b.int);
    const rank = typeRank(a);
    const rank_order = std.math.order(rank, typeRank(b));
    if (rank_order != .eq) return rank_order;
    return switch (a) {
        .null => .eq,
        .int => |x| compareIntReal(x, b.real),
        .real => |x| if (b == .int) compareIntReal(b.int, x).invert() else std.math.order(x, b.real),
        .text => |x| compareText(x, b.text, collation),
        .blob => |x| orderBytes(x, b.blob),
    };
}

fn compareIntReal(int: i64, real: f64) Order {
    if (real >= 9223372036854775808.0) return .lt;
    if (real < -9223372036854775808.0) return .gt;
    const truncated: i64 = @intFromFloat(real);
    const order = std.math.order(int, truncated);
    if (order != .eq) return order;
    return std.math.order(0.0, real - @trunc(real));
}

/// std.mem.order と同じ結果を、8 バイトずつ比べて返す
pub fn orderBytes(a: []const u8, b: []const u8) Order {
    const shared = @min(a.len, b.len);
    var position: usize = 0;
    while (position + 8 <= shared) : (position += 8) {
        const x = std.mem.readInt(u64, a[position..][0..8], .big);
        const y = std.mem.readInt(u64, b[position..][0..8], .big);
        if (x != y) return std.math.order(x, y);
    }
    for (a[position..shared], b[position..shared]) |x, y| if (x != y) return std.math.order(x, y);
    return std.math.order(a.len, b.len);
}

pub fn compareText(a: []const u8, b: []const u8, collation: Collation) Order {
    return switch (collation) {
        .binary => orderBytes(a, b),
        .nocase => std.ascii.orderIgnoreCase(a, b),
        .rtrim => std.mem.order(u8, std.mem.trimEnd(u8, a, " "), std.mem.trimEnd(u8, b, " ")),
    };
}

/// compare で等しい値は同じハッシュになる
pub fn hash(seed: u64, value: Value, collation: Collation) u64 {
    const Wyhash = std.hash.Wyhash;
    return switch (value) {
        .null => Wyhash.hash(seed, &.{0}),
        .int => |number| Wyhash.hash(seed, std.mem.asBytes(&@as(f64, @floatFromInt(number)))),
        .real => |number| Wyhash.hash(seed, std.mem.asBytes(&@as(f64, if (number == 0) 0 else number))),
        .blob => |blob| Wyhash.hash(seed, blob),
        .text => |text| switch (collation) {
            .binary => Wyhash.hash(seed, text),
            .rtrim => Wyhash.hash(seed, std.mem.trimEnd(u8, text, " ")),
            .nocase => lowered: {
                var hasher: Wyhash = .init(seed);
                for (text) |byte| hasher.update(&.{std.ascii.toLower(byte)});
                break :lowered hasher.final();
            },
        },
    };
}

// ---- 文字列から数値への変換 ----

fn isSpace(byte: u8) bool {
    return byte == ' ' or (byte >= 9 and byte <= 13);
}

const ParsedNumber = struct {
    value: Value,
    /// 前後の空白を除いた全体が数値だったか
    is_complete: bool,
};

/// 先頭の数値部分を読む。数値がなければ整数 0 になる
pub fn parseNumberPrefix(text: []const u8) ParsedNumber {
    var start: usize = 0;
    while (start < text.len and isSpace(text[start])) start += 1;
    var i = start;
    if (i < text.len and (text[i] == '-' or text[i] == '+')) i += 1;
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    var digit_count = i - digits_start;
    var is_integer = true;
    if (i < text.len and text[i] == '.') {
        const fraction_start = i + 1;
        var end = fraction_start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (digit_count + end - fraction_start > 0) {
            digit_count += end - fraction_start;
            is_integer = false;
            i = end;
        }
    }
    if (digit_count == 0) return .{ .value = .{ .int = 0 }, .is_complete = false };
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var end = i + 1;
        if (end < text.len and (text[end] == '-' or text[end] == '+')) end += 1;
        const exponent_start = end;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end > exponent_start) {
            is_integer = false;
            i = end;
        }
    }
    const number = text[start..i];
    var rest = i;
    while (rest < text.len and isSpace(text[rest])) rest += 1;
    const is_complete = rest == text.len;
    if (is_integer) {
        if (std.fmt.parseInt(i64, number, 10)) |int| return .{ .value = .{ .int = int }, .is_complete = is_complete } else |_| {}
    }
    return .{ .value = .{ .real = decimal_module.parse(number) }, .is_complete = is_complete };
}

/// 情報を失わずに整数へ変換できるときだけ返す
pub fn exactInt(real: f64) ?i64 {
    if (real < -9223372036854775808.0 or real >= 9223372036854775808.0) return null;
    const int: i64 = @intFromFloat(real);
    return if (@as(f64, @floatFromInt(int)) == real) int else null;
}

fn clampToInt(real: f64) i64 {
    if (real <= -9223372036854775808.0) return std.math.minInt(i64);
    if (real >= 9223372036854775808.0) return std.math.maxInt(i64);
    return @intFromFloat(real);
}

pub fn toNumber(value: Value) Value {
    return switch (value) {
        .null, .int, .real => value,
        .text, .blob => |text| parseNumberPrefix(text).value,
    };
}

pub fn toInt(value: Value) i64 {
    return switch (value) {
        .null => 0,
        .int => |int| int,
        .real => |real| clampToInt(real),
        .text, .blob => |text| switch (parseNumberPrefix(text).value) {
            .int => |int| int,
            .real => |real| if (std.mem.findAny(u8, text, ".eE") == null) clampToInt(real) else parseIntPrefix(text),
            else => 0,
        },
    };
}

/// '1.9e3' のような文字列は、整数部だけを見る
fn parseIntPrefix(text: []const u8) i64 {
    const end = std.mem.findAny(u8, text, ".eE") orelse text.len;
    return switch (parseNumberPrefix(text[0..end]).value) {
        .int => |int| int,
        .real => |real| clampToInt(real),
        else => 0,
    };
}

pub fn toReal(value: Value) f64 {
    return switch (toNumber(value)) {
        .int => |int| @floatFromInt(int),
        .real => |real| real,
        else => 0,
    };
}

/// SQL の真偽値。NULL は null を返す
pub fn toBool(value: Value) ?bool {
    return switch (value) {
        .null => null,
        .int => |int| int != 0,
        else => toReal(value) != 0,
    };
}

/// applyAffinity を呼んでも変わらない型の値か
pub inline fn hasAffinity(value: *const Value, affinity: Affinity) bool {
    return switch (value.*) {
        .null, .blob => true,
        .int => affinity != .text and affinity != .real,
        .real => affinity == .real or affinity == .blob,
        .text => affinity == .text or affinity == .blob,
    };
}

pub fn applyAffinity(value: Value, affinity: Affinity, arena: Allocator) Allocator.Error!Value {
    switch (affinity) {
        .blob => return value,
        .text => return switch (value) {
            .int, .real => .{ .text = try toText(value, arena) },
            else => value,
        },
        .numeric, .integer => return numericAffinity(value),
        .real => switch (value) {
            .int => |int| return .{ .real = @floatFromInt(int) },
            .text => |text| {
                const parsed = parseNumberPrefix(text);
                return if (parsed.is_complete) .{ .real = toReal(parsed.value) } else value;
            },
            else => return value,
        },
    }
}

/// 比較の前に使う。実数を整数へ変えず、文字列だけを数値にする
pub fn applyNumericToText(value: Value) Value {
    if (value != .text) return value;
    const parsed = parseNumberPrefix(value.text);
    return if (parsed.is_complete) parsed.value else value;
}

/// NUMERIC / INTEGER の親和性。SQLite と同じく -0.0 は整数にせず実数のまま残す
fn numericAffinity(value: Value) Value {
    const number = switch (value) {
        .text => |text| number: {
            const parsed = parseNumberPrefix(text);
            if (!parsed.is_complete) return value;
            break :number parsed.value;
        },
        else => value,
    };
    if (number == .real and number.real == 0 and std.math.signbit(number.real)) return number;
    return preferInt(number);
}

/// rowid や LIMIT のように整数が要る所の値。実数は -0.0 も整数にし、文字列は親和性と同じく数値にする
pub fn mustBeInt(value: Value) Value {
    return if (value == .real) preferInt(value) else numericAffinity(value);
}

fn preferInt(value: Value) Value {
    if (value != .real) return value;
    // 両端の 2 値は f64 との往復で一致しても元の整数と異なることがある
    const int = exactInt(value.real) orelse return value;
    if (int == std.math.minInt(i64) or int == std.math.maxInt(i64)) return value;
    return .{ .int = int };
}

pub fn cast(value: Value, affinity: Affinity, arena: Allocator) Allocator.Error!Value {
    if (value == .null) return .null;
    return switch (affinity) {
        .blob => switch (value) {
            .blob => value,
            else => .{ .blob = try toText(value, arena) },
        },
        .text => .{ .text = try toText(value, arena) },
        .integer => .{ .int = toInt(value) },
        .real => .{ .real = toReal(value) },
        .numeric => switch (value) {
            .text, .blob => |text| preferInt(parseNumberPrefix(text).value),
            else => value,
        },
    };
}

// ---- 文字列への変換 ----

pub fn toText(value: Value, arena: Allocator) Allocator.Error![]const u8 {
    switch (value) {
        .null => return "",
        .text, .blob => |text| return text,
        .int, .real => {
            var buffer: [40]u8 = undefined;
            return arena.dupe(u8, formatNumber(&buffer, value));
        },
    }
}

pub fn formatNumber(buffer: *[40]u8, value: Value) []const u8 {
    return switch (value) {
        .int => |int| formatInt(buffer, int),
        .real => |real| formatReal(buffer, real),
        else => "",
    };
}

pub fn formatInt(buffer: *[40]u8, int: i64) []const u8 {
    var rest = @abs(int);
    var i: usize = buffer.len;
    while (true) {
        i -= 1;
        buffer[i] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    if (int < 0) {
        i -= 1;
        buffer[i] = '-';
    }
    return buffer[i..];
}

pub fn formatReal(buffer: *[40]u8, real: f64) []const u8 {
    if (std.math.isInf(real)) return if (real < 0) "-Inf" else "Inf";
    if (real == 0) return "0.0";
    var writer: std.Io.Writer = .fixed(buffer);
    writeReal(&writer, real) catch unreachable;
    return writer.buffered();
}

fn writeReal(writer: *std.Io.Writer, real: f64) std.Io.Writer.Error!void {
    const max_precision = 17;
    const shortest = decimal_module.shortest(@abs(real));
    const decimal = &shortest;
    const digits = decimal.digits();
    if (real < 0) try writer.writeByte('-');
    const exponent = decimal.point - 1;
    if (exponent < -4 or exponent >= max_precision) {
        try writer.writeByte(digits[0]);
        try writer.writeByte('.');
        try writer.writeAll(if (digits.len > 1) digits[1..] else "0");
        try writer.writeAll(if (exponent < 0) "e-" else "e+");
        const magnitude = @abs(exponent);
        if (magnitude < 10) try writer.writeByte('0');
        var scratch: [40]u8 = undefined;
        return writer.writeAll(formatInt(&scratch, magnitude));
    }
    if (decimal.point <= 0) {
        try writer.writeAll("0.");
        try writer.splatByteAll('0', @intCast(-decimal.point));
        return writer.writeAll(digits);
    }
    const point: usize = @intCast(decimal.point);
    if (digits.len <= point) {
        try writer.writeAll(digits);
        try writer.splatByteAll('0', point - digits.len);
        return writer.writeAll(".0");
    }
    try writer.writeAll(digits[0..point]);
    try writer.writeByte('.');
    try writer.writeAll(digits[point..]);
}

test "実数の表記" {
    var buffer: [40]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 1.0, "1.0" },
        .{ -2.5, "-2.5" },
        .{ 0.1, "0.1" },
        .{ 123456789012345.0, "123456789012345.0" },
        .{ 1e16, "10000000000000000.0" },
        .{ 1e17, "1.0e+17" },
        .{ 1.5e300, "1.5e+300" },
        .{ 0.00001, "1.0e-05" },
        .{ 0.0001, "0.0001" },
        .{ 1.0 / 3.0, "0.33333333333333332" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], formatReal(&buffer, case[0]));
}

test "型の異なる値の比較" {
    try std.testing.expectEqual(.lt, compare(.null, .{ .int = 0 }, .binary));
    try std.testing.expectEqual(.lt, compare(.{ .int = 5 }, .{ .text = "1" }, .binary));
    try std.testing.expectEqual(.eq, compare(.{ .int = 2 }, .{ .real = 2.0 }, .binary));
    try std.testing.expectEqual(.gt, compare(.{ .int = 9007199254740993 }, .{ .real = 9007199254740992.0 }, .binary));
    try std.testing.expectEqual(.eq, compare(.{ .text = "AbC" }, .{ .text = "aBc" }, .nocase));
}
