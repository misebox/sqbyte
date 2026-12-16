const std = @import("std");
const decimal = @import("decimal.zig");
const os = @import("os.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

const Spec = struct {
    is_left: bool = false,
    plus: ?u8 = null,
    has_zero_padding: bool = false,
    has_commas: bool = false,
    is_alternate: bool = false,
    width: usize = 0,
    precision: ?usize = null,
};

const max_field_size = 100_000_000;

pub fn format(arena: Allocator, template: []const u8, args: []const Value) Error![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    var remaining = args;
    var i: usize = 0;
    while (i < template.len) {
        const percent = std.mem.findScalarPos(u8, template, i, '%') orelse template.len;
        try output.appendSlice(arena, template[i..percent]);
        i = percent + 1;
        if (i >= template.len) {
            if (percent < template.len) try output.append(arena, '%');
            break;
        }
        var spec: Spec = .{};
        while (i < template.len) : (i += 1) {
            switch (template[i]) {
                '-' => spec.is_left = true,
                '+', ' ' => |sign| spec.plus = sign,
                '0' => spec.has_zero_padding = true,
                ',' => spec.has_commas = true,
                '#', '!' => spec.is_alternate = true,
                else => break,
            }
        }
        if (readSize(template, &i, &remaining)) |width| {
            if (width < 0) spec.is_left = true;
            spec.width = @intCast(@min(@abs(width), max_field_size));
        }
        if (i < template.len and template[i] == '.') {
            i += 1;
            spec.precision = @intCast(@min(@abs(readSize(template, &i, &remaining) orelse 0), max_field_size));
        }
        while (i < template.len and template[i] == 'l') i += 1;
        if (i >= template.len) break;
        const conversion = template[i];
        i += 1;
        if (conversion == '%') {
            try output.append(arena, '%');
            continue;
        }
        if (conversion == 'n') continue;
        const argument = nextArgument(&remaining);
        const body = try convert(arena, conversion, spec, argument) orelse break;
        try pad(arena, &output, body, spec);
    }
    return output.items;
}

fn nextArgument(args: *[]const Value) Value {
    if (args.len == 0) return .null;
    defer args.* = args.*[1..];
    return args.*[0];
}

fn readSize(template: []const u8, i: *usize, args: *[]const Value) ?i64 {
    if (i.* < template.len and template[i.*] == '*') {
        i.* += 1;
        return value_module.toInt(nextArgument(args));
    }
    var size: ?i64 = null;
    while (i.* < template.len and std.ascii.isDigit(template[i.*])) : (i.* += 1) {
        size = @min((size orelse 0) * 10 + (template[i.*] - '0'), max_field_size);
    }
    return size;
}

const Body = struct {
    sign: []const u8 = "",
    text: []const u8,
    is_number: bool = false,
    /// 幅をバイト数ではなく文字数で数えるか
    counts_characters: bool = false,
};

fn convert(arena: Allocator, conversion: u8, spec: Spec, argument: Value) Error!?Body {
    switch (conversion) {
        'd', 'i' => {
            const int = value_module.toInt(argument);
            return .{ .sign = signText(int < 0, spec), .text = try groupDigits(arena, @abs(int), spec), .is_number = true };
        },
        'u' => return .{ .text = try groupDigits(arena, @bitCast(value_module.toInt(argument)), spec), .is_number = true },
        'x', 'X', 'o', 'p' => {
            const bits: u64 = @bitCast(value_module.toInt(argument));
            const text = switch (conversion) {
                'x' => try std.fmt.allocPrint(arena, "{x}", .{bits}),
                'o' => try std.fmt.allocPrint(arena, "{o}", .{bits}),
                else => try std.fmt.allocPrint(arena, "{X}", .{bits}),
            };
            const prefix = if (!spec.is_alternate or bits == 0) "" else if (conversion == 'o') "0" else if (conversion == 'x') "0x" else "0X";
            return .{ .sign = prefix, .text = try zeroExtend(arena, text, spec.precision orelse 0), .is_number = true };
        },
        'f', 'e', 'E', 'g', 'G' => return try convertReal(arena, conversion, spec, value_module.toReal(argument)),
        'c' => {
            const text = try value_module.toText(argument, arena);
            const first = if (text.len == 0) "" else text[0..@min(text.len, std.unicode.utf8ByteSequenceLength(text[0]) catch 1)];
            var repeated: std.ArrayList(u8) = .empty;
            for (0..@max(1, spec.precision orelse 1)) |_| try repeated.appendSlice(arena, first);
            return .{ .text = repeated.items, .counts_characters = true };
        },
        's', 'z' => return .{ .text = truncate(try value_module.toText(argument, arena), spec) },
        'q', 'Q', 'w' => {
            if (argument == .null) return .{ .text = if (conversion == 'Q') "NULL" else "(NULL)" };
            const text = truncate(try value_module.toText(argument, arena), spec);
            const mark = if (conversion == 'w') "\"" else "'";
            const escaped = try std.mem.replaceOwned(u8, arena, text, mark, if (conversion == 'w') "\"\"" else "''");
            return .{ .text = if (conversion == 'Q') try std.mem.concat(arena, u8, &.{ "'", escaped, "'" }) else escaped };
        },
        else => return null,
    }
}

fn truncate(text: []const u8, spec: Spec) []const u8 {
    const limit = spec.precision orelse return text;
    if (!spec.is_alternate) return text[0..@min(limit, text.len)];
    var end: usize = 0;
    for (0..limit) |_| {
        if (end >= text.len) break;
        end += 1;
        while (end < text.len and text[end] & 0xc0 == 0x80) end += 1;
    }
    return text[0..end];
}

fn signText(is_negative: bool, spec: Spec) []const u8 {
    if (is_negative) return "-";
    const plus = spec.plus orelse return "";
    return if (plus == '+') "+" else " ";
}

fn zeroExtend(arena: Allocator, digits: []const u8, size: usize) Error![]const u8 {
    if (digits.len >= size) return digits;
    const extended = try arena.alloc(u8, size);
    @memset(extended, '0');
    @memcpy(extended[size - digits.len ..], digits);
    return extended;
}

fn groupDigits(arena: Allocator, number: u64, spec: Spec) Error![]const u8 {
    const digits = try zeroExtend(arena, try std.fmt.allocPrint(arena, "{d}", .{number}), spec.precision orelse 0);
    return if (spec.has_commas) insertCommas(arena, digits) else digits;
}

fn insertCommas(arena: Allocator, digits: []const u8) Error![]const u8 {
    var grouped: std.ArrayList(u8) = .empty;
    for (digits, 0..) |digit, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try grouped.append(arena, ',');
        try grouped.append(arena, digit);
    }
    return grouped.items;
}

fn convertReal(arena: Allocator, conversion: u8, spec: Spec, real: f64) Error!Body {
    const sign = signText(real < 0, spec);
    if (std.math.isInf(real)) return .{ .sign = sign, .text = "Inf" };
    var precision = spec.precision orelse 6;
    const magnitude = @abs(real);
    const is_general = conversion == 'g' or conversion == 'G';
    if (is_general) precision = @max(precision, 1);
    var number: decimal.Decimal = .{ .point = 1 };
    if (magnitude != 0) {
        number = switch (conversion) {
            'f' => decimal.roundToPlaces(magnitude, precision),
            'g', 'G' => decimal.round(magnitude, @min(precision, 17)),
            else => decimal.round(magnitude, @min(precision + 1, 17)),
        };
    }
    const exponent = number.point - 1;
    const is_scientific = switch (conversion) {
        'f' => false,
        'g', 'G' => exponent < -4 or exponent >= precision,
        else => true,
    };
    const places = if (!is_general) precision else if (is_scientific) precision - 1 else @as(usize, @intCast(@as(i64, @intCast(precision)) - 1 - exponent));

    var text: std.ArrayList(u8) = .empty;
    const digits = number.digits();
    const point: i64 = if (is_scientific) 1 else number.point;
    const whole: usize = @intCast(@max(point, 0));
    var integer_part: std.ArrayList(u8) = .empty;
    for (0..whole) |i| try integer_part.append(arena, if (i < digits.len) digits[i] else '0');
    if (whole == 0) try integer_part.append(arena, '0');
    try text.appendSlice(arena, if (spec.has_commas) try insertCommas(arena, integer_part.items) else integer_part.items);

    if (places > 0 or spec.is_alternate) try text.append(arena, '.');
    const fraction_start = text.items.len;
    for (0..places) |i| {
        const index = point + @as(i64, @intCast(i));
        const is_digit = index >= 0 and index < digits.len;
        try text.append(arena, if (is_digit) digits[@intCast(index)] else '0');
    }
    if (is_general or spec.is_alternate) {
        while (text.items.len > fraction_start and text.items[text.items.len - 1] == '0') _ = text.pop();
        if (text.items.len == fraction_start and fraction_start > 0 and text.items[fraction_start - 1] == '.') {
            if (spec.is_alternate) try text.append(arena, '0') else _ = text.pop();
        }
    }
    if (is_scientific) {
        const mark: u8 = if (conversion == 'E' or conversion == 'G') 'E' else 'e';
        const shown: u64 = @abs(if (magnitude == 0) 0 else exponent);
        try text.print(arena, "{c}{c}", .{ mark, @as(u8, if (magnitude != 0 and exponent < 0) '-' else '+') });
        try text.appendSlice(arena, try zeroExtend(arena, try std.fmt.allocPrint(arena, "{d}", .{shown}), 2));
    }
    return .{ .sign = sign, .text = text.items, .is_number = true };
}

fn pad(arena: Allocator, output: *std.ArrayList(u8), body: Body, spec: Spec) Error!void {
    const size = body.sign.len + if (spec.is_alternate or body.counts_characters) countCharacters(body.text) else body.text.len;
    const padding = spec.width -| size;
    const uses_zeros = spec.has_zero_padding and body.is_number and !spec.is_left;
    if (!spec.is_left and !uses_zeros) try output.appendNTimes(arena, ' ', padding);
    try output.appendSlice(arena, body.sign);
    if (uses_zeros) try output.appendNTimes(arena, '0', padding);
    try output.appendSlice(arena, body.text);
    if (spec.is_left) try output.appendNTimes(arena, ' ', padding);
}

fn countCharacters(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| count += @intFromBool(byte & 0xc0 != 0x80);
    return count;
}

test "printf の書式" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expect = std.testing.expectEqualStrings;
    try expect("00042|-7   |+3", try format(arena, "%05d|%-5d|%+d", &.{ .{ .int = 42 }, .{ .int = -7 }, .{ .int = 3 } }));
    try expect("1,234,567", try format(arena, "%,d", &.{.{ .int = 1234567 }}));
    try expect("3.14|1.500000|1.500000e+03|1500", try format(arena, "%.2f|%f|%e|%g", &.{ .{ .real = 3.14159 }, .{ .real = 1.5 }, .{ .real = 1500 }, .{ .real = 1500 } }));
    try expect("'it''s'|ab|100%", try format(arena, "%Q|%.2s|100%%", &.{ .{ .text = "it's" }, .{ .text = "abc" } }));
    try expect("ff|0x1f|0.05", try format(arena, "%x|%#x|%g", &.{ .{ .int = 255 }, .{ .int = 31 }, .{ .real = 0.05 } }));
}
