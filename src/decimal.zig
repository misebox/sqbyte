const std = @import("std");

/// 10 の 2^i 乗
const powers = blk: {
    var table: [9]f128 = undefined;
    table[0] = 10;
    for (1..table.len) |i| table[i] = table[i - 1] * table[i - 1];
    break :blk table;
};

fn scaleByPowerOf10(number: f128, exponent: i32) f128 {
    var power: f128 = 1;
    var rest = @abs(exponent);
    for (powers) |factor| {
        if (rest & 1 != 0) power *= factor;
        rest >>= 1;
    }
    return if (exponent < 0) number / power else number * power;
}

/// digits × 10^exponent
pub fn toReal(digits: u64, exponent: i32) f64 {
    if (digits == 0 or exponent < -400) return 0;
    if (exponent > 310) return std.math.inf(f64);
    if (digits < 1 << 53 and exponent >= -22 and exponent <= 22) {
        const small_powers = comptime blk: {
            var table: [23]f64 = undefined;
            table[0] = 1;
            for (1..table.len) |i| table[i] = table[i - 1] * 10;
            break :blk table;
        };
        const number: f64 = @floatFromInt(digits);
        const power = small_powers[@abs(exponent)];
        return if (exponent < 0) number / power else number * power;
    }
    return @floatCast(scaleByPowerOf10(@floatFromInt(digits), exponent));
}

/// 符号・整数部・小数部・指数部からなる数値を読む。構文は検査済みとする
pub fn parse(text: []const u8) f64 {
    const max_digits = 19;
    var digits: u64 = 0;
    var digit_count: usize = 0;
    var exponent: i32 = 0;
    var is_fraction = false;
    var i: usize = 0;
    const is_negative = text[0] == '-';
    if (text[0] == '-' or text[0] == '+') i = 1;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte == '.') {
            is_fraction = true;
            continue;
        }
        if (byte == 'e' or byte == 'E') {
            const out_of_range: i32 = if (text[i + 1] == '-') -100000 else 100000;
            const written = std.fmt.parseInt(i32, text[i + 1 ..], 10) catch out_of_range;
            exponent = exponent +| written;
            break;
        }
        if (digit_count < max_digits) {
            digits = digits * 10 + (byte - '0');
            if (digits != 0) digit_count += 1;
            if (is_fraction) exponent -= 1;
        } else if (!is_fraction) exponent += 1;
    }
    const magnitude = toReal(digits, exponent);
    return if (is_negative) -magnitude else magnitude;
}

pub const Decimal = struct {
    buffer: [20]u8 = undefined,
    start: usize = 20,
    len: usize = 0,
    /// 小数点の位置。先頭の桁から数える
    point: i32 = 0,

    pub fn digits(self: *const Decimal) []const u8 {
        return self.buffer[self.start..][0..self.len];
    }

    fn fill(self: *Decimal, number: u64) void {
        var rest = number;
        self.start = self.buffer.len;
        while (rest > 0) : (rest /= 10) {
            self.start -= 1;
            self.buffer[self.start] = '0' + @as(u8, @intCast(rest % 10));
        }
        self.len = self.buffer.len - self.start;
        while (self.len > 1 and self.buffer[self.start + self.len - 1] == '0') self.len -= 1;
    }
};

fn powerOf10(exponent: usize) u64 {
    var result: u64 = 1;
    for (0..exponent) |_| result *= 10;
    return result;
}

const max_extracted_digits = 18;

/// 正の有限値を有効桁数 1〜17 に丸める。末尾の 0 は含めない。
/// SQLite と同じ結果にするため、余分に取り出した桁をさらに 10 進で丸める
pub fn round(real: f64, precision: usize) Decimal {
    return shorten(extract(real, @min(precision + 3, max_extracted_digits)), precision);
}

fn shorten(decimal: Decimal, precision: usize) Decimal {
    const digits = decimal.digits();
    if (digits.len <= precision) return decimal;
    var number: u64 = 0;
    for (digits[0..precision]) |digit| number = number * 10 + (digit - '0');
    var result: Decimal = .{ .point = decimal.point };
    if (digits[precision] >= '5') number += 1;
    if (number == powerOf10(precision)) result.point += 1;
    result.fill(number);
    return result;
}

/// precision 桁、または 1 桁多く取り出す。SQLite と同じく、桁数は 2 進の指数だけで決める
fn extract(real: f64, precision: usize) Decimal {
    const binary_exponent: f64 = @floatFromInt(std.math.frexp(real).exponent);
    const point: i32 = @intFromFloat(@floor((binary_exponent - 1) * 0.30102999566398120) + 1);
    const scaled = scaleByPowerOf10(real, @as(i32, @intCast(precision)) - point);
    var number: u64 = @intFromFloat(scaled);
    if (precision == max_extracted_digits and scaled - @as(f128, @floatFromInt(number)) >= 0.5) number += 1;
    const has_extra_digit = number >= powerOf10(precision);
    var result: Decimal = .{ .point = point + @intFromBool(has_extra_digit) };
    result.fill(number);
    return result;
}

/// 小数点以下 places 桁に丸める
pub fn roundToPlaces(real: f64, places: usize) Decimal {
    const full = extract(real, max_extracted_digits);
    const wanted = full.point + @as(i32, @intCast(@min(places, 1000)));
    if (wanted > 0) return shorten(full, @intCast(wanted));
    var result: Decimal = .{ .point = full.point, .len = 0 };
    if (wanted == 0 and full.digits()[0] >= '5') {
        result.fill(1);
        result.point += 1;
    }
    return result;
}

/// 元の値に戻せる範囲で桁を減らした 17 桁表現
pub fn shortest(real: f64) Decimal {
    const extracted = extract(real, max_extracted_digits);
    const full = shorten(extracted, 17);
    if (full.len <= 14) return full;
    const digits = extracted.digits();
    const has_trailing_nines = digits.len >= 16 and digits[14] == '9' and digits[15] == '9';
    const has_trailing_zeros = digits.len >= 16 and digits[13] == '0' and digits[14] == '0' and digits[15] == '0';
    const is_large_integer = extracted.point >= extracted.buffer.len - extracted.start;
    if (!has_trailing_nines and !has_trailing_zeros and !is_large_integer) return full;
    const reduced = round(real, 14);
    var number: u64 = 0;
    for (reduced.digits()) |digit| number = number * 10 + (digit - '0');
    return if (toReal(number, reduced.point - @as(i32, @intCast(reduced.len))) == real) reduced else full;
}

test "文字列と実数の往復" {
    const cases = [_]f64{ 1, 0.1, 49.47, 1.0 / 3.0, 1e23, 5e-324, 1.7976931348623157e308, 123456789.125, 9007199254740994, 0.3, 2.5e-10 };
    for (cases) |expected| {
        const decimal = shortest(expected);
        var buffer: [64]u8 = undefined;
        const exponent = decimal.point - @as(i32, @intCast(decimal.len));
        const text = try std.fmt.bufPrint(&buffer, "{s}e{d}", .{ decimal.digits(), exponent });
        try std.testing.expectEqual(expected, parse(text));
    }
}

test "10 進の桁" {
    try std.testing.expectEqualStrings("33333333333333332", shortest(1.0 / 3.0).digits());
    try std.testing.expectEqualStrings("4947", shortest(49.47).digits());
    try std.testing.expectEqualStrings("9", roundToPlaces(0.95, 1).digits());
    try std.testing.expectEqualStrings("13", roundToPlaces(1.25, 1).digits());
}
