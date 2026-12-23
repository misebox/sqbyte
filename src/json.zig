const std = @import("std");
const decimal = @import("decimal.zig");
const functions = @import("functions.zig");
const os = @import("os.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Context = @import("context.zig").Context;
const Environment = functions.Environment;
const Error = os.Error;
const Function = functions.Function;
const Value = value_module.Value;

const many = functions.many;

/// json_array や json_set に渡す値は、binder が JSON の文字列を返す式に直してある
pub const table = [_]Function{
    .init("->", 2, 2, arrow),
    .init("->>", 2, 2, doubleArrow),
    .init("json", 1, 1, json),
    .init("json_array", 0, many, array),
    .init("json_array_insert", 1, many, arrayInsert),
    .init("json_array_length", 1, 2, arrayLength),
    .init("json_extract", 1, many, extract),
    .init("json_insert", 1, many, insert),
    .init("json_object", 0, many, object),
    .init("json_patch", 2, 2, patch),
    .init("json_pretty", 1, 2, pretty),
    .init("json_quote", 1, 1, firstArgument),
    .init("json_remove", 1, many, remove),
    .init("json_replace", 1, many, replace),
    .init("json_set", 1, many, set),
    .init("json_type", 1, 2, typeOf),
    .init("json_valid", 1, 2, valid),
};

/// 値を JSON の文字列にする。NULL は NULL のまま返す
pub const to_json: Function = .init("to_json", 1, 1, toJson);
/// json_extract の結果を JSON の文字列にする。配列とオブジェクトは引用符で囲まない
pub const extract_json: Function = .init("extract_json", 1, many, extractJson);

/// 常に JSON の文字列か NULL を返す関数か
pub fn returnsJson(function: *const Function) bool {
    for ([_]*const fn (Environment, []const Value) Error!Value{
        arrow, array, arrayInsert, extractJson, firstArgument, insert, json, object, patch, remove, replace, set, toJson,
    }) |run| if (function.run == run) return true;
    return false;
}

pub fn isExtract(function: *const Function) bool {
    return function.run == &extract;
}

/// JSON に埋め込む値を受け取る引数か
pub fn embedsArgument(function: *const Function, position: usize) bool {
    const run = function.run;
    if (run == &array or run == &firstArgument) return true;
    if (run == &object) return position % 2 == 1;
    const is_edit = run == &set or run == &insert or run == &replace or run == &arrayInsert;
    return is_edit and position > 0 and position % 2 == 0;
}

// ---- 検証 ----

const max_depth = 1000;

const Validator = struct {
    text: []const u8,
    position: usize = 0,
    depth: usize = 0,
    has_space: bool = false,

    fn isValid(self: *Validator) bool {
        if (!self.value()) return false;
        self.skipSpace();
        return self.position == self.text.len;
    }

    fn peek(self: *const Validator) u8 {
        return if (self.position < self.text.len) self.text[self.position] else 0;
    }

    fn accept(self: *Validator, char: u8) bool {
        if (self.peek() != char) return false;
        self.position += 1;
        return true;
    }

    fn skipSpace(self: *Validator) void {
        while (true) : (self.position += 1) switch (self.peek()) {
            ' ', '\t', '\n', '\r' => self.has_space = true,
            else => return,
        };
    }

    fn value(self: *Validator) bool {
        self.skipSpace();
        switch (self.peek()) {
            '"' => return self.string(),
            '[', '{' => return self.container(),
            '-', '0'...'9' => return self.number(),
            else => for ([_][]const u8{ "null", "true", "false" }) |word| {
                if (!std.mem.startsWith(u8, self.text[self.position..], word)) continue;
                self.position += word.len;
                return true;
            } else return false,
        }
    }

    fn container(self: *Validator) bool {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return false;
        const is_object = self.peek() == '{';
        const close: u8 = if (is_object) '}' else ']';
        self.position += 1;
        self.skipSpace();
        if (self.accept(close)) return true;
        while (true) {
            if (is_object) {
                self.skipSpace();
                if (self.peek() != '"' or !self.string()) return false;
                self.skipSpace();
                if (!self.accept(':')) return false;
            }
            if (!self.value()) return false;
            self.skipSpace();
            if (self.accept(close)) return true;
            if (!self.accept(',')) return false;
        }
    }

    fn string(self: *Validator) bool {
        self.position += 1;
        while (self.position < self.text.len) {
            const char = self.text[self.position];
            self.position += 1;
            if (char == '"') return true;
            if (char < ' ') return false;
            if (char != '\\') continue;
            const escaped = self.peek();
            self.position += 1;
            if (escaped == 'u') {
                if (self.position + 4 > self.text.len) return false;
                for (self.text[self.position..][0..4]) |digit| if (!std.ascii.isHex(digit)) return false;
                self.position += 4;
            } else if (std.mem.findScalar(u8, "\"\\/bfnrt", escaped) == null) return false;
        }
        return false;
    }

    fn digits(self: *Validator) bool {
        const start = self.position;
        while (std.ascii.isDigit(self.peek())) self.position += 1;
        return self.position > start;
    }

    fn number(self: *Validator) bool {
        _ = self.accept('-');
        if (!self.accept('0') and !self.digits()) return false;
        if (self.accept('.') and !self.digits()) return false;
        if (!self.accept('e') and !self.accept('E')) return true;
        if (!self.accept('+')) _ = self.accept('-');
        return self.digits();
    }
};

/// JSON5 を、空白のない標準の JSON に直す。標準の JSON として読めなかった入力にだけ使う
const Json5 = struct {
    arena: Allocator,
    text: []const u8,
    position: usize = 0,
    depth: usize = 0,
    output: std.ArrayList(u8) = .empty,

    const Failure = Error || error{Malformed};

    fn convert(arena: Allocator, text: []const u8) Failure![]const u8 {
        var self: Json5 = .{ .arena = arena, .text = text };
        try self.value();
        self.skipSpace();
        return if (self.position == text.len) self.output.items else error.Malformed;
    }

    fn peek(self: *const Json5, offset: usize) u8 {
        const position = self.position + offset;
        return if (position < self.text.len) self.text[position] else 0;
    }

    fn accept(self: *Json5, char: u8) bool {
        if (self.peek(0) != char) return false;
        self.position += 1;
        return true;
    }

    fn append(self: *Json5, text: []const u8) Error!void {
        try self.output.appendSlice(self.arena, text);
    }

    fn skipSpace(self: *Json5) void {
        while (true) {
            const length = spaceLength(self.text[self.position..]);
            if (length == 0) return;
            self.position += length;
        }
    }

    /// 先頭にある 1 つの空白かコメントの長さ
    fn spaceLength(text: []const u8) usize {
        if (text.len == 0) return 0;
        switch (text[0]) {
            '\t'...'\r', ' ' => return 1,
            '/' => {
                if (std.mem.startsWith(u8, text, "/*")) return if (std.mem.findPos(u8, text, 2, "*/")) |end| end + 2 else 0;
                if (!std.mem.startsWith(u8, text, "//")) return 0;
                for (2..text.len) |i| {
                    if (text[i] == '\n' or text[i] == '\r') return i + 1;
                    if (startsWithLineSeparator(text[i..])) return i + 3;
                }
                return text.len;
            },
            0...8, 14...31, '!'...'.', '0'...0x7f => return 0,
            else => {},
        }
        const length = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
        if (length > text.len) return 0;
        return switch (std.unicode.utf8Decode(text[0..length]) catch return 0) {
            0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => length,
            else => 0,
        };
    }

    fn startsWithLineSeparator(text: []const u8) bool {
        return std.mem.startsWith(u8, text, "\u{2028}") or std.mem.startsWith(u8, text, "\u{2029}");
    }

    fn value(self: *Json5) Failure!void {
        self.skipSpace();
        switch (self.peek(0)) {
            '"', '\'' => try self.string(),
            '[', '{' => try self.container(),
            '+', '-', '.', '0'...'9' => try self.number(),
            else => {
                const found = self.word();
                for ([_][]const u8{ "null", "true", "false" }) |known| if (std.mem.eql(u8, found, known)) return self.append(known);
                if (isInfinity(found)) return self.append(infinity);
                for ([_][]const u8{ "nan", "qnan", "snan" }) |known| if (std.ascii.eqlIgnoreCase(found, known)) return self.append("null");
                return error.Malformed;
            },
        }
    }

    const infinity = "9e999";

    fn isInfinity(text: []const u8) bool {
        return std.ascii.eqlIgnoreCase(text, "inf") or std.ascii.eqlIgnoreCase(text, "infinity");
    }

    fn word(self: *Json5) []const u8 {
        const start = self.position;
        while (std.ascii.isAlphanumeric(self.peek(0))) self.position += 1;
        return self.text[start..self.position];
    }

    fn container(self: *Json5) Failure!void {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return error.Malformed;
        const is_object = self.peek(0) == '{';
        const close: u8 = if (is_object) '}' else ']';
        try self.append(if (is_object) "{" else "[");
        self.position += 1;
        var is_first = true;
        while (true) : (is_first = false) {
            self.skipSpace();
            // 最後のコンマの後でも閉じてよい
            if (self.accept(close)) break;
            if (!is_first) try self.append(",");
            if (is_object) {
                if (self.peek(0) == '"' or self.peek(0) == '\'') try self.string() else try self.identifier();
                self.skipSpace();
                if (!self.accept(':')) return error.Malformed;
                try self.append(":");
            }
            try self.value();
            self.skipSpace();
            if (self.accept(',')) continue;
            if (!self.accept(close)) return error.Malformed;
            break;
        }
        try self.append(&.{close});
    }

    /// 引用符のないキー
    fn identifier(self: *Json5) Failure!void {
        const start = self.position;
        while (true) : (self.position += 1) switch (self.peek(0)) {
            'a'...'z', 'A'...'Z', '_', '$' => {},
            '0'...'9' => if (self.position == start) return error.Malformed,
            '\\' => if (self.peek(1) != 'u' or !self.hasHex(2, 4)) return error.Malformed,
            0x80...0xff => if (spaceLength(self.text[self.position..]) > 0) break,
            else => break,
        };
        if (self.position == start) return error.Malformed;
        for ([_][]const u8{ "\"", self.text[start..self.position], "\"" }) |part| try self.append(part);
    }

    fn hasHex(self: *const Json5, offset: usize, count: usize) bool {
        for (offset..offset + count) |i| if (!std.ascii.isHex(self.peek(i))) return false;
        return true;
    }

    fn string(self: *Json5) Failure!void {
        const quote = self.peek(0);
        self.position += 1;
        try self.append("\"");
        while (true) {
            const char = self.peek(0);
            if (char == 0) return error.Malformed;
            self.position += 1;
            if (char == quote) return self.append("\"");
            if (char == '\\') try self.escape() else try appendEscaped(self.arena, &self.output, char);
        }
    }

    fn escape(self: *Json5) Failure!void {
        const char = self.peek(0);
        switch (char) {
            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => try self.append(&.{ '\\', char }),
            'u' => if (self.hasHex(1, 4)) try self.append("\\u") else return error.Malformed,
            'x' => if (self.hasHex(1, 2)) try self.append("\\u00") else return error.Malformed,
            'v' => try self.append("\\u000b"),
            '0' => if (std.ascii.isDigit(self.peek(1))) return error.Malformed else try self.append("\\u0000"),
            '\'' => try self.append("'"),
            // 行の継続は何も残さない
            '\n' => {},
            '\r' => self.position += @intFromBool(self.peek(1) == '\n'),
            else => {
                if (!startsWithLineSeparator(self.text[self.position..])) return error.Malformed;
                self.position += 2;
            },
        }
        self.position += 1;
    }

    fn number(self: *Json5) Failure!void {
        const is_negative = self.accept('-');
        if (!is_negative) _ = self.accept('+');
        if (self.peek(0) == '0' and (self.peek(1) == 'x' or self.peek(1) == 'X') and self.hasHex(2, 1)) return self.hexadecimal(is_negative);
        if (is_negative) try self.append("-");
        if (std.ascii.isAlphabetic(self.peek(0))) return if (isInfinity(self.word())) self.append(infinity) else error.Malformed;
        const whole = self.digits();
        if (whole.len > 1 and whole[0] == '0') return error.Malformed;
        try self.append(if (whole.len > 0) whole else "0");
        if (self.accept('.')) {
            const fraction = self.digits();
            if (whole.len + fraction.len == 0) return error.Malformed;
            try self.append(".");
            try self.append(if (fraction.len > 0) fraction else "0");
        } else if (whole.len == 0) return error.Malformed;
        const start = self.position;
        if (!self.accept('e') and !self.accept('E')) return;
        if (!self.accept('+')) _ = self.accept('-');
        if (self.digits().len == 0) return error.Malformed;
        try self.append(self.text[start..self.position]);
    }

    fn digits(self: *Json5) []const u8 {
        const start = self.position;
        while (std.ascii.isDigit(self.peek(0))) self.position += 1;
        return self.text[start..self.position];
    }

    /// 10 進数に直す。64 ビットに入らなければ実数にする
    fn hexadecimal(self: *Json5, is_negative: bool) Error!void {
        self.position += 2;
        var bits: u64 = 0;
        var scale: f64 = 1;
        while (std.fmt.charToDigit(self.peek(0), 16)) |digit| : (self.position += 1) {
            if (bits >> 60 == 0) bits = bits << 4 | digit else scale *= 16;
        } else |_| {}
        const signed: i128 = if (is_negative) -@as(i128, bits) else bits;
        const converted: Value = if (scale == 1 and std.math.cast(i64, signed) != null)
            .{ .int = @intCast(signed) }
        else
            .{ .real = scale * @as(f64, @floatFromInt(signed)) };
        if (converted == .real and std.math.isInf(converted.real)) return self.append(if (is_negative) "-" ++ infinity else infinity);
        try self.append(try value_module.toText(converted, self.arena));
    }
};

/// 検証し、空白を除いた標準の JSON を返す。以降の関数は全てこの形を前提にする
fn parse(ctx: *Context, value: Value) Error!?[]const u8 {
    if (value == .null) return null;
    const text = try value_module.toText(value, ctx.arena());
    var validator: Validator = .{ .text = text };
    if (!validator.isValid()) return Json5.convert(ctx.arena(), text) catch |err| switch (err) {
        error.Malformed => ctx.fail("malformed JSON", .{}),
        else => |other| other,
    };
    if (!validator.has_space) return text;
    const compact = try ctx.arena().alloc(u8, text.len);
    var len: usize = 0;
    var position: usize = 0;
    while (position < text.len) {
        const start = position;
        position = if (text[start] == '"') stringEnd(text, start) else start + 1;
        if (std.mem.findScalar(u8, " \t\n\r", text[start]) != null) continue;
        @memcpy(compact[len..][0 .. position - start], text[start..position]);
        len += position - start;
    }
    return compact[0..len];
}

// ---- 要素の走査 ----

fn stringEnd(text: []const u8, start: usize) usize {
    var position = start + 1;
    while (text[position] != '"') position += if (text[position] == '\\') 2 else 1;
    return position + 1;
}

fn valueEnd(text: []const u8, start: usize) usize {
    var position = start;
    var depth: usize = 0;
    while (position < text.len) {
        switch (text[position]) {
            '"' => {
                position = stringEnd(text, position);
                if (depth == 0) return position;
                continue;
            },
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return position;
                depth -= 1;
                if (depth == 0) return position + 1;
            },
            ',' => if (depth == 0) return position,
            else => {},
        }
        position += 1;
    }
    return position;
}

/// label は引用符の内側。エスケープは残っている
const Element = struct { start: usize, label: ?[]const u8, value: []const u8 };

const Elements = struct {
    text: []const u8,
    position: usize = 1,

    fn next(self: *Elements) ?Element {
        const start = self.position;
        if (start + 1 >= self.text.len) return null;
        var value_start = start;
        var label: ?[]const u8 = null;
        if (self.text[0] == '{') {
            const label_end = stringEnd(self.text, start);
            label = self.text[start + 1 .. label_end - 1];
            value_start = label_end + 1;
        }
        const end = valueEnd(self.text, value_start);
        self.position = end + 1;
        return .{ .start = start, .label = label, .value = self.text[value_start..end] };
    }
};

fn isContainer(text: []const u8) bool {
    return text[0] == '[' or text[0] == '{';
}

fn countElements(text: []const u8) u64 {
    var elements: Elements = .{ .text = text };
    var count: u64 = 0;
    while (elements.next() != null) count += 1;
    return count;
}

// ---- 値の変換 ----

fn unescape(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    const result = try arena.alloc(u8, text.len);
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        // パスの中のエスケープは検証されていない
        if (text[i] != '\\' or i + 1 == text.len) {
            result[len] = text[i];
            len += 1;
            i += 1;
            continue;
        }
        const escaped = text[i + 1];
        i += 2;
        // JSON5 のエスケープは、パスの中にだけ現れる
        if (escaped == 'x' and i + 2 <= text.len) {
            len += std.unicode.utf8Encode(std.fmt.parseInt(u8, text[i..][0..2], 16) catch 0xff, result[len..][0..2]) catch unreachable;
            i += 2;
            continue;
        }
        if (escaped != 'u' or i + 4 > text.len) {
            result[len] = switch (escaped) {
                '0' => 0,
                'v' => 0x0b,
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => escaped,
            };
            len += 1;
            continue;
        }
        var code: u21 = codeUnit(text[i..]);
        i += 4;
        if (code >= 0xd800 and code < 0xdc00 and i + 6 <= text.len and text[i] == '\\' and text[i + 1] == 'u') {
            const low = codeUnit(text[i + 2 ..]);
            if (low >= 0xdc00 and low < 0xe000) {
                code = 0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00);
                i += 6;
            }
        }
        len += std.unicode.utf8Encode(code, result[len..][0..4]) catch std.unicode.utf8Encode(0xfffd, result[len..][0..4]) catch unreachable;
    }
    return result[0..len];
}

fn codeUnit(digits: []const u8) u16 {
    return std.fmt.parseInt(u16, digits[0..4], 16) catch 0xfffd;
}

fn toSql(arena: Allocator, text: []const u8) Error!Value {
    return switch (text[0]) {
        'n' => .null,
        't' => .{ .int = 1 },
        'f' => .{ .int = 0 },
        '"' => .{ .text = try unescape(arena, text[1 .. text.len - 1]) },
        '[', '{' => .{ .text = text },
        else => if (std.fmt.parseInt(i64, text, 10)) |int| .{ .int = int } else |_| .{ .real = decimal.parse(text) },
    };
}

fn typeName(text: []const u8) []const u8 {
    return switch (text[0]) {
        'n' => "null",
        't' => "true",
        'f' => "false",
        '"' => "text",
        '[' => "array",
        '{' => "object",
        else => if (std.mem.findAny(u8, text, ".eE") == null) "integer" else "real",
    };
}

fn appendQuoted(arena: Allocator, output: *std.ArrayList(u8), text: []const u8) Error!void {
    try output.append(arena, '"');
    for (text) |char| try appendEscaped(arena, output, char);
    try output.append(arena, '"');
}

inline fn appendEscaped(arena: Allocator, output: *std.ArrayList(u8), char: u8) Error!void {
    switch (char) {
        '"', '\\' => try output.appendSlice(arena, &.{ '\\', char }),
        0x08 => try output.appendSlice(arena, "\\b"),
        0x0c => try output.appendSlice(arena, "\\f"),
        '\n' => try output.appendSlice(arena, "\\n"),
        '\r' => try output.appendSlice(arena, "\\r"),
        '\t' => try output.appendSlice(arena, "\\t"),
        else => if (char < ' ') {
            const digits = "0123456789abcdef";
            try output.appendSlice(arena, &.{ '\\', 'u', '0', '0', digits[char >> 4], digits[char & 15] });
        } else try output.append(arena, char),
    }
}

fn toJson(env: Environment, args: []const Value) Error!Value {
    const arena = env.ctx.arena();
    switch (args[0]) {
        .null => return .null,
        .text => |text| {
            var output: std.ArrayList(u8) = .empty;
            try appendQuoted(arena, &output, text);
            return .{ .text = output.items };
        },
        .blob => return env.ctx.fail("JSON cannot hold BLOB values", .{}),
        .real => |real| if (std.math.isInf(real)) return .{ .text = if (real < 0) "-9.0e+999" else "9.0e+999" },
        .int => {},
    }
    return .{ .text = try value_module.toText(args[0], arena) };
}

/// binder が用意した引数の値。NULL は JSON の null になる
fn embedded(value: Value) []const u8 {
    return if (value == .null) "null" else value.text;
}

// ---- パス ----

const Path = struct {
    text: []const u8,
    position: usize = 1,

    const Step = union(enum) { key: Key, index: u64, from_end: u64 };
    const Key = struct {
        text: []const u8,
        is_quoted: bool,

        fn decode(self: Key, arena: Allocator) Error![]const u8 {
            return if (self.is_quoted) unescape(arena, self.text) else self.text;
        }
    };

    fn init(ctx: *Context, value: Value) Error!Path {
        const text = try value_module.toText(value, ctx.arena());
        const path: Path = .{ .text = text };
        return if (text.len > 0 and text[0] == '$') path else path.fail(ctx);
    }

    fn fail(self: Path, ctx: *Context) Error {
        return ctx.fail("bad JSON path: {s}", .{try functions.quoteValue(ctx.arena(), .{ .text = self.text })});
    }

    fn isAtEnd(self: Path) bool {
        return self.position == self.text.len;
    }

    fn next(self: *Path) error{BadPath}!Step {
        const rest = self.text[self.position..];
        if (rest[0] == '.') return self.key(rest[1..]);
        if (rest[0] != '[') return error.BadPath;
        const close = std.mem.findScalar(u8, rest, ']') orelse return error.BadPath;
        self.position += close + 1;
        const inner = rest[1..close];
        if (inner.len > 0 and inner[0] == '#') {
            if (inner.len == 1) return .{ .from_end = 0 };
            return if (inner[1] == '-') .{ .from_end = try number(inner[2..]) } else error.BadPath;
        }
        return .{ .index = try number(inner) };
    }

    fn number(digits: []const u8) error{BadPath}!u64 {
        if (digits.len == 0) return error.BadPath;
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.BadPath;
        return std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
    }

    fn key(self: *Path, rest: []const u8) error{BadPath}!Step {
        if (rest.len > 0 and rest[0] == '"') {
            var end: usize = 1;
            while (end < rest.len and rest[end] != '"') end += if (rest[end] == '\\') 2 else 1;
            if (end >= rest.len) return error.BadPath;
            self.position += end + 2;
            return .{ .key = .{ .text = rest[1..end], .is_quoted = true } };
        }
        const end = std.mem.findAny(u8, rest, ".[") orelse rest.len;
        if (end == 0) return error.BadPath;
        self.position += end + 1;
        return .{ .key = .{ .text = rest[0..end], .is_quoted = false } };
    }
};

const Found = struct {
    /// 文書の中での、ラベルを含む要素の範囲
    start: usize,
    value_start: usize,
    end: usize,
    label: ?[]const u8 = null,
    index: ?u64 = null,

    fn value(self: Found, document: []const u8) []const u8 {
        return document[self.value_start..self.end];
    }
};

/// missing は、position の前に要素を追加すればパスを満たせることを表す。absent はそれもできない
const Lookup = union(enum) {
    found: Found,
    missing: struct { position: usize, is_first: bool, key: ?[]const u8, rest: Path },
    absent,
};

fn equalLabels(arena: Allocator, a: []const u8, b: []const u8) Error!bool {
    return std.mem.eql(u8, try unescape(arena, a), try unescape(arena, b));
}

fn find(ctx: *Context, document: []const u8, full_path: Path) Error!Lookup {
    var path = full_path;
    var current: Found = .{ .start = 0, .value_start = 0, .end = document.len };
    while (!path.isAtEnd()) {
        const container = current.value(document);
        if (path.text[path.position] == '[' and container[0] != '[') return .absent;
        const step = path.next() catch return full_path.fail(ctx);
        if (step == .key and container[0] != '{') return .absent;
        var wanted: u64 = 0;
        var wanted_label: ?[]const u8 = null;
        switch (step) {
            .key => |key| wanted_label = try key.decode(ctx.arena()),
            .index => |index| wanted = index,
            .from_end => |distance| wanted = std.math.sub(u64, countElements(container), distance) catch return .absent,
        }
        var elements: Elements = .{ .text = container };
        var index: u64 = 0;
        const element = while (elements.next()) |element| : (index += 1) {
            if (if (wanted_label) |label| std.mem.eql(u8, try unescape(ctx.arena(), element.label.?), label) else index == wanted) break element;
        } else {
            if (wanted_label == null and index != wanted) return .absent;
            return .{ .missing = .{
                .position = current.end - 1,
                .is_first = index == 0,
                .key = wanted_label,
                .rest = path,
            } };
        };
        const value_start = current.value_start + (@intFromPtr(element.value.ptr) - @intFromPtr(container.ptr));
        current = .{
            .start = current.value_start + element.start,
            .value_start = value_start,
            .end = value_start + element.value.len,
            .label = element.label,
            .index = if (step == .key) null else index,
        };
    }
    return .{ .found = current };
}

// ---- 編集 ----

const Edit = enum { insert, replace, set, array_insert, remove };

fn splice(arena: Allocator, document: []const u8, start: usize, end: usize, parts: []const []const u8) Error![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(arena, document[0..start]);
    for (parts) |part| try output.appendSlice(arena, part);
    try output.appendSlice(arena, document[end..]);
    return output.items;
}

fn edit(ctx: *Context, document: []const u8, path: Path, kind: Edit, value: []const u8) Error![]const u8 {
    const arena = ctx.arena();
    switch (try find(ctx, document, path)) {
        .absent => return document,
        .found => |found| switch (kind) {
            .insert => return document,
            .replace, .set => return splice(arena, document, found.value_start, found.end, &.{value}),
            .array_insert => {
                if (found.index == null) return failNotArray(ctx, path);
                return splice(arena, document, found.start, found.start, &.{ value, "," });
            },
            .remove => {
                const is_last = document[found.end] != ',';
                const has_previous = document[found.start - 1] == ',';
                return splice(arena, document, found.start - @intFromBool(is_last and has_previous), found.end + @intFromBool(!is_last), &.{});
            },
        },
        .missing => |missing| {
            if (kind == .replace or kind == .remove) return document;
            const is_array_insert = kind == .array_insert;
            if (is_array_insert and missing.key != null and !endsWithIndex(missing.rest)) return failNotArray(ctx, path);
            var added: std.ArrayList(u8) = .empty;
            if (!missing.is_first) try added.append(arena, ',');
            if (missing.key) |key| try appendLabel(arena, &added, key);
            if (!try appendNested(ctx, &added, path, missing.rest, value, is_array_insert)) return document;
            return splice(arena, document, missing.position, missing.position, &.{added.items});
        },
    }
}

/// json_array_insert でキーを作る段に来たとき、その後ろのパスが配列の要素で終わるか。
/// SQLite と同じく、残りを解析せずに最後の文字で決める
fn endsWithIndex(rest: Path) bool {
    return !rest.isAtEnd() and rest.text[rest.text.len - 1] == ']';
}

fn failNotArray(ctx: *Context, path: Path) Error {
    return ctx.fail("not an array element: {s}", .{try functions.quoteValue(ctx.arena(), .{ .text = path.text })});
}

fn appendLabel(arena: Allocator, output: *std.ArrayList(u8), key: []const u8) Error!void {
    try appendQuoted(arena, output, key);
    try output.append(arena, ':');
}

/// パスの残りに合わせて、入れ子のオブジェクトと配列を作る。作れなければ false
fn appendNested(ctx: *Context, output: *std.ArrayList(u8), full_path: Path, rest: Path, value: []const u8, is_array_insert: bool) Error!bool {
    const arena = ctx.arena();
    var path = rest;
    var closers: std.ArrayList(u8) = .empty;
    while (!path.isAtEnd()) switch (path.next() catch return full_path.fail(ctx)) {
        .key => |key| {
            if (is_array_insert and !endsWithIndex(path)) return failNotArray(ctx, full_path);
            try output.append(arena, '{');
            try appendLabel(arena, output, try key.decode(arena));
            try closers.append(arena, '}');
        },
        .index, .from_end => |index| {
            if (index != 0) return false;
            try output.append(arena, '[');
            try closers.append(arena, ']');
        },
    };
    try output.appendSlice(arena, value);
    std.mem.reverse(u8, closers.items);
    try output.appendSlice(arena, closers.items);
    return true;
}

fn editAll(env: Environment, args: []const Value, kind: Edit) Error!Value {
    if (args.len % 2 == 0) return env.ctx.fail("json_{s}() needs an odd number of arguments", .{@tagName(kind)});
    var document = try parse(env.ctx, args[0]) orelse return .null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (args[i] == .null) continue;
        document = try edit(env.ctx, document, try .init(env.ctx, args[i]), kind, embedded(args[i + 1]));
    }
    return .{ .text = document };
}

fn set(env: Environment, args: []const Value) Error!Value {
    return editAll(env, args, .set);
}

fn insert(env: Environment, args: []const Value) Error!Value {
    return editAll(env, args, .insert);
}

fn replace(env: Environment, args: []const Value) Error!Value {
    return editAll(env, args, .replace);
}

fn arrayInsert(env: Environment, args: []const Value) Error!Value {
    return editAll(env, args, .array_insert);
}

fn remove(env: Environment, args: []const Value) Error!Value {
    var document = try parse(env.ctx, args[0]) orelse return .null;
    for (args[1..]) |arg| {
        if (arg == .null) return .null;
        const path: Path = try .init(env.ctx, arg);
        if (path.isAtEnd()) return .null;
        document = try edit(env.ctx, document, path, .remove, "");
    }
    return .{ .text = document };
}

fn patch(env: Environment, args: []const Value) Error!Value {
    const target = try parse(env.ctx, args[0]) orelse return .null;
    const changes = try parse(env.ctx, args[1]) orelse return .null;
    return .{ .text = try merge(env.ctx.arena(), target, changes) };
}

/// RFC 7396
fn merge(arena: Allocator, target: []const u8, changes: []const u8) Error![]const u8 {
    if (changes[0] != '{') return changes;
    var members: std.ArrayList(Element) = .empty;
    var existing: Elements = .{ .text = if (target[0] == '{') target else "{}" };
    while (existing.next()) |member| try members.append(arena, member);
    var changed: Elements = .{ .text = changes };
    while (changed.next()) |change| {
        const position = for (members.items, 0..) |member, i| {
            if (try equalLabels(arena, member.label.?, change.label.?)) break i;
        } else null;
        if (change.value[0] == 'n') {
            if (position) |found| _ = members.orderedRemove(found);
        } else if (position) |found| {
            members.items[found].value = try merge(arena, members.items[found].value, change.value);
        } else {
            try members.append(arena, .{ .start = 0, .label = change.label, .value = try merge(arena, "{}", change.value) });
        }
    }
    var output: std.ArrayList(u8) = .empty;
    for (members.items, 0..) |member, i| {
        for ([_][]const u8{ if (i == 0) "{\"" else ",\"", member.label.?, "\":", member.value }) |part| try output.appendSlice(arena, part);
    }
    try output.appendSlice(arena, if (members.items.len == 0) "{}" else "}");
    return output.items;
}

// ---- 取り出し ----

fn json(env: Environment, args: []const Value) Error!Value {
    return .{ .text = try parse(env.ctx, args[0]) orelse return .null };
}

fn firstArgument(_: Environment, args: []const Value) Error!Value {
    return .{ .text = embedded(args[0]) };
}

fn lookup(env: Environment, document: []const u8, path: Path) Error!?[]const u8 {
    const result = try find(env.ctx, document, path);
    return if (result == .found) result.found.value(document) else null;
}

/// パスを 1 つだけ渡したときの値。なければ null
fn extractOne(env: Environment, args: []const Value) Error!?[]const u8 {
    const document = try parse(env.ctx, args[0]) orelse return null;
    if (args[1] == .null) return null;
    return lookup(env, document, try .init(env.ctx, args[1]));
}

fn extractMany(env: Environment, args: []const Value) Error!Value {
    const arena = env.ctx.arena();
    const document = try parse(env.ctx, args[0]) orelse return .null;
    var output: std.ArrayList(u8) = .empty;
    for (args[1..]) |arg| {
        if (arg == .null) return .null;
        try output.append(arena, if (output.items.len == 0) '[' else ',');
        try output.appendSlice(arena, try lookup(env, document, try .init(env.ctx, arg)) orelse "null");
    }
    try output.append(arena, ']');
    return .{ .text = output.items };
}

fn extract(env: Environment, args: []const Value) Error!Value {
    if (args.len == 1) return .null;
    if (args.len > 2) return extractMany(env, args);
    return toSql(env.ctx.arena(), try extractOne(env, args) orelse return .null);
}

fn extractJson(env: Environment, args: []const Value) Error!Value {
    if (args.len == 1) return .null;
    if (args.len > 2) return extractMany(env, args);
    const text = try extractOne(env, args) orelse return .null;
    return if (isContainer(text)) .{ .text = text } else toJson(env, &.{try toSql(env.ctx.arena(), text)});
}

fn arrow(env: Environment, args: []const Value) Error!Value {
    return .{ .text = try follow(env, args) orelse return .null };
}

fn doubleArrow(env: Environment, args: []const Value) Error!Value {
    return toSql(env.ctx.arena(), try follow(env, args) orelse return .null);
}

/// -> の右側は、番号やラベルだけでもよい
fn follow(env: Environment, args: []const Value) Error!?[]const u8 {
    const arena = env.ctx.arena();
    const document = try parse(env.ctx, args[0]) orelse return null;
    if (args[1] == .null) return null;
    const text = try value_module.toText(args[1], arena);
    if (text.len == 0 or text[0] == '$') return lookup(env, document, try .init(env.ctx, args[1]));
    const parts: [3][]const u8 = if (args[1] == .int)
        .{ if (args[1].int < 0) "$[#" else "$[", text, "]" }
    else if (text.len >= 3 and text[0] == '[' and text[text.len - 1] == ']')
        .{ "$", text, "" }
    else
        .{ "$.\"", text, "\"" };
    return lookup(env, document, .{ .text = try std.mem.concat(arena, u8, &parts) });
}

fn elementAt(env: Environment, args: []const Value) Error!?[]const u8 {
    return if (args.len == 2) extractOne(env, args) else parse(env.ctx, args[0]);
}

fn typeOf(env: Environment, args: []const Value) Error!Value {
    return .{ .text = typeName(try elementAt(env, args) orelse return .null) };
}

fn arrayLength(env: Environment, args: []const Value) Error!Value {
    const text = try elementAt(env, args) orelse return .null;
    return .{ .int = if (text[0] == '[') @intCast(countElements(text)) else 0 };
}

fn valid(env: Environment, args: []const Value) Error!Value {
    const flags = if (args.len == 2) value_module.toInt(args[1]) else 1;
    if (flags < 1 or flags > 15) return env.ctx.fail("FLAGS parameter to json_valid() must be between 1 and 15", .{});
    if (args[0] == .null) return .null;
    if (flags & 3 == 0) return .fromBool(false);
    const arena = env.ctx.arena();
    var validator: Validator = .{ .text = try value_module.toText(args[0], arena) };
    if (validator.isValid()) return .fromBool(true);
    if (flags & 2 == 0) return .fromBool(false);
    _ = Json5.convert(arena, validator.text) catch |err| return if (err == error.Malformed) .fromBool(false) else @as(Error, @errorCast(err));
    return .fromBool(true);
}

fn pretty(env: Environment, args: []const Value) Error!Value {
    const document = try parse(env.ctx, args[0]) orelse return .null;
    const indent = if (args.len == 2 and args[1] != .null) try value_module.toText(args[1], env.ctx.arena()) else "    ";
    var output: std.ArrayList(u8) = .empty;
    try appendPretty(env.ctx.arena(), &output, document, indent, 0);
    return .{ .text = output.items };
}

fn appendPretty(arena: Allocator, output: *std.ArrayList(u8), text: []const u8, indent: []const u8, depth: usize) Error!void {
    if (!isContainer(text) or text.len == 2) return output.appendSlice(arena, text);
    var elements: Elements = .{ .text = text };
    var separator: []const u8 = text[0..1];
    while (elements.next()) |element| : (separator = ",") {
        try output.appendSlice(arena, separator);
        try appendLine(arena, output, indent, depth + 1);
        if (element.label) |label| for ([_][]const u8{ "\"", label, "\": " }) |part| try output.appendSlice(arena, part);
        try appendPretty(arena, output, element.value, indent, depth + 1);
    }
    try appendLine(arena, output, indent, depth);
    try output.append(arena, text[text.len - 1]);
}

fn appendLine(arena: Allocator, output: *std.ArrayList(u8), indent: []const u8, depth: usize) Error!void {
    try output.append(arena, '\n');
    for (0..depth) |_| try output.appendSlice(arena, indent);
}

// ---- 作成 ----

fn array(env: Environment, args: []const Value) Error!Value {
    const arena = env.ctx.arena();
    var output: std.ArrayList(u8) = .empty;
    for (args) |arg| try appendArrayItem(arena, &output, arg);
    return .{ .text = try finishArray(arena, output.items) };
}

pub fn appendArrayItem(arena: Allocator, output: *std.ArrayList(u8), item: Value) Error!void {
    try output.append(arena, if (output.items.len == 0) '[' else ',');
    try output.appendSlice(arena, embedded(item));
}

pub fn finishArray(arena: Allocator, items: []const u8) Error![]const u8 {
    return if (items.len == 0) "[]" else std.mem.concat(arena, u8, &.{ items, "]" });
}

fn object(env: Environment, args: []const Value) Error!Value {
    const arena = env.ctx.arena();
    if (args.len % 2 == 1) return env.ctx.fail("json_object() requires an even number of arguments", .{});
    var output: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        if (args[i] != .text) return env.ctx.fail("json_object() labels must be TEXT", .{});
        try appendMember(arena, &output, args[i].text, args[i + 1]);
    }
    return .{ .text = try finishObject(arena, output.items) };
}

pub fn appendMember(arena: Allocator, output: *std.ArrayList(u8), label: []const u8, value: Value) Error!void {
    try output.append(arena, if (output.items.len == 0) '{' else ',');
    try appendQuoted(arena, output, label);
    try output.append(arena, ':');
    try output.appendSlice(arena, embedded(value));
}

pub fn finishObject(arena: Allocator, members: []const u8) Error![]const u8 {
    return if (members.len == 0) "{}" else std.mem.concat(arena, u8, &.{ members, "}" });
}

// ---- json_each / json_tree ----

pub const RowColumn = enum {
    key,
    value,
    type,
    atom,
    id,
    parent,
    fullkey,
    path,
    /// value を JSON の文字列のまま返す、名前で参照できない列
    raw,
};

pub const row_columns = std.enums.values(RowColumn);

/// FROM 句の json_each / json_tree が返す行を作る
pub const RowBuilder = struct {
    ctx: *Context,
    arena: Allocator,
    is_recursive: bool,
    document: []const u8 = "",
    rows: std.ArrayList([]const Value) = .empty,

    pub fn build(self: *RowBuilder, args: []const Value) Error!void {
        const document = try parse(self.ctx, args[0]) orelse return;
        self.document = try self.arena.dupe(u8, document);
        if (args.len == 2 and args[1] == .null) return;
        const path: Path = try .init(self.ctx, if (args.len == 2) args[1] else .{ .text = "$" });
        const found = switch (try find(self.ctx, self.document, path)) {
            .found => |found| found,
            else => return,
        };
        const text = found.value(self.document);
        const root = try self.arena.dupe(u8, path.text);
        if (self.is_recursive) {
            const key: Value = if (found.label) |label| .{ .text = try unescape(self.arena, label) } else if (found.index) |index| .{ .int = @intCast(index) } else .null;
            return self.add(text, key, found.start, null, root, try parentPath(self.ctx, self.document, root));
        }
        if (isContainer(text)) return self.addChildren(text, root, null);
        try self.add(text, .null, found.start, null, root, root);
    }

    /// パスの最後の要素を除いたもの
    fn parentPath(ctx: *Context, document: []const u8, path: []const u8) Error![]const u8 {
        var len = path.len;
        while (len > 1) {
            len -= 1;
            if (path[len] != '[' and path[len] != '.') continue;
            var prefix: Path = .{ .text = path[0..len] };
            const is_path = while (!prefix.isAtEnd()) {
                _ = prefix.next() catch break false;
            } else true;
            if (is_path and try find(ctx, document, .{ .text = path[0..len] }) == .found) break;
        }
        return path[0..len];
    }

    fn addChildren(self: *RowBuilder, container: []const u8, path: []const u8, parent: ?usize) Error!void {
        const offset = @intFromPtr(container.ptr) - @intFromPtr(self.document.ptr);
        var elements: Elements = .{ .text = container };
        var index: i64 = 0;
        while (elements.next()) |element| : (index += 1) {
            var full_key: std.ArrayList(u8) = .empty;
            try full_key.appendSlice(self.arena, path);
            var key: Value = .{ .int = index };
            if (element.label) |label| {
                key = .{ .text = try unescape(self.arena, label) };
                const is_plain = label.len > 0 and std.ascii.isAlphabetic(label[0]) and for (label) |char| {
                    if (!std.ascii.isAlphanumeric(char)) break false;
                } else true;
                for ([_][]const u8{ if (is_plain) "." else ".\"", label, if (is_plain) "" else "\"" }) |part| try full_key.appendSlice(self.arena, part);
            } else {
                var buffer: [40]u8 = undefined;
                for ([_][]const u8{ "[", value_module.formatInt(&buffer, index), "]" }) |part| try full_key.appendSlice(self.arena, part);
            }
            try self.add(element.value, key, offset + element.start, parent, full_key.items, path);
        }
    }

    fn add(self: *RowBuilder, text: []const u8, key: Value, id: usize, parent: ?usize, full_key: []const u8, path: []const u8) Error!void {
        const value = try toSql(self.arena, text);
        const row = try self.arena.alloc(Value, row_columns.len);
        for (row_columns, row) |column, *target| target.* = switch (column) {
            .key => key,
            .value => value,
            .type => .{ .text = typeName(text) },
            .atom => if (isContainer(text)) .null else value,
            .id => .{ .int = @intCast(id) },
            .parent => if (parent) |position| .{ .int = @intCast(position) } else .null,
            .fullkey => .{ .text = full_key },
            .path => .{ .text = path },
            .raw => if (value == .null) .null else .{ .text = text },
        };
        try self.rows.append(self.arena, row);
        if (self.is_recursive and isContainer(text)) try self.addChildren(text, full_key, id);
    }
};
