const std = @import("std");
const build_options = @import("build_options");
const date = @import("date.zig");
const decimal = @import("decimal.zig");
const json = @import("json.zig");
const os = @import("os.zig");
const printf = @import("printf.zig");
const value_module = @import("value.zig");
const Context = @import("context.zig").Context;
const Error = os.Error;
const Value = value_module.Value;

pub const Environment = struct {
    ctx: *Context,
    collation: value_module.Collation,
    /// 呼ばれている関数の名前
    name: []const u8,
};

pub const Function = struct {
    name: []const u8,
    min_args: u8,
    max_args: u8,
    /// coalesce と iif は、必要な引数だけを評価する
    form: enum { scalar, coalesce, iif } = .scalar,
    run: *const fn (Environment, []const Value) Error!Value = unused,

    pub fn init(name: []const u8, min_args: u8, max_args: u8, run: *const fn (Environment, []const Value) Error!Value) Function {
        return .{ .name = name, .min_args = min_args, .max_args = max_args, .run = run };
    }
};

pub const many = 255;

const table = if (build_options.json) base_table ++ json.table else base_table;

const base_table = [_]Function{
    .{ .name = "coalesce", .min_args = 2, .max_args = many, .form = .coalesce },
    .{ .name = "ifnull", .min_args = 2, .max_args = 2, .form = .coalesce },
    .{ .name = "iif", .min_args = 2, .max_args = many, .form = .iif },
    .{ .name = "if", .min_args = 2, .max_args = many, .form = .iif },
    .init("abs", 1, 1, abs),
    .init("changes", 0, 0, changes),
    .init("char", 0, many, char),
    .init("concat", 1, many, concat),
    .init("concat_ws", 2, many, concatWithSeparator),
    .init("current_date", 0, 0, date.date),
    .init("current_time", 0, 0, date.time),
    .init("current_timestamp", 0, 0, date.datetime),
    .init("date", 0, many, date.date),
    .init("datetime", 0, many, date.datetime),
    .init("format", 1, many, format),
    .init("glob", 2, 2, glob),
    .init("hex", 1, 1, hex),
    .init("instr", 2, 2, instr),
    .init("julianday", 0, many, date.julianday),
    .init("last_insert_rowid", 0, 0, lastInsertRowid),
    .init("length", 1, 1, length),
    .init("like", 2, 3, like),
    .init("likelihood", 2, 2, firstArgument),
    .init("likely", 1, 1, firstArgument),
    .init("lower", 1, 1, lower),
    .init("ltrim", 1, 2, trimLeft),
    .init("max", 2, many, max),
    .init("min", 2, many, min),
    .init("nullif", 2, 2, nullif),
    .init("octet_length", 1, 1, octetLength),
    .init("printf", 1, many, format),
    .init("quote", 1, 1, quote),
    .init("random", 0, 0, random),
    .init("randomblob", 1, 1, randomBlob),
    .init("replace", 3, 3, replace),
    .init("round", 1, 2, round),
    .init("rtrim", 1, 2, trimRight),
    .init("sign", 1, 1, sign),
    .init("sqlite_version", 0, 0, version),
    .init("strftime", 1, many, date.strftime),
    .init("substr", 2, 3, substr),
    .init("substring", 2, 3, substr),
    .init("time", 0, many, date.time),
    .init("total_changes", 0, 0, totalChanges),
    .init("trim", 1, 2, trimBoth),
    .init("typeof", 1, 1, typeOf),
    .init("unhex", 1, 1, unhex),
    .init("unicode", 1, 1, unicode),
    .init("unixepoch", 0, many, date.unixepoch),
    .init("unlikely", 1, 1, firstArgument),
    .init("upper", 1, 1, upper),
    .init("zeroblob", 1, 1, zeroBlob),
};

pub const Lookup = union(enum) { found: *const Function, wrong_argument_count, missing };

pub fn find(name: []const u8, arg_count: usize) Lookup {
    for (&table) |*function| {
        if (!std.ascii.eqlIgnoreCase(function.name, name)) continue;
        const is_accepted = arg_count >= function.min_args and (arg_count <= function.max_args or function.max_args == many);
        return if (is_accepted) .{ .found = function } else .wrong_argument_count;
    }
    return .missing;
}

/// 同じ引数なら必ず同じ値を返すか
pub fn isDeterministic(function: *const Function) bool {
    for ([_][]const u8{ "random", "randomblob", "changes", "total_changes", "last_insert_rowid", "current_date", "current_time", "current_timestamp" }) |name| {
        if (std.mem.eql(u8, function.name, name)) return false;
    }
    return true;
}

fn unused(_: Environment, _: []const Value) Error!Value {
    return .null;
}

fn firstArgument(_: Environment, args: []const Value) Error!Value {
    return args[0];
}

fn textOf(env: Environment, value: Value) Error![]const u8 {
    return value_module.toText(value, env.ctx.arena());
}

fn hasNull(args: []const Value) bool {
    for (args) |arg| if (arg == .null) return true;
    return false;
}

// ---- 数値 ----

fn abs(env: Environment, args: []const Value) Error!Value {
    return switch (value_module.toNumber(args[0])) {
        .int => |int| if (int == std.math.minInt(i64)) env.ctx.fail("integer overflow", .{}) else if (args[0] == .int) .{ .int = @intCast(@abs(int)) } else .{ .real = @floatFromInt(@abs(int)) },
        .real => |real| .{ .real = @abs(real) },
        else => .null,
    };
}

fn sign(_: Environment, args: []const Value) Error!Value {
    const number = switch (args[0]) {
        .text => |text| numeric: {
            const parsed = value_module.parseNumberPrefix(text);
            break :numeric if (parsed.is_complete) parsed.value else return .null;
        },
        .null, .blob => return .null,
        else => args[0],
    };
    const real = value_module.toReal(number);
    return .{ .int = if (real > 0) 1 else if (real < 0) -1 else 0 };
}

fn round(_: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    const places: usize = if (args.len == 2) @intCast(std.math.clamp(value_module.toInt(args[1]), 0, 30)) else 0;
    const real = value_module.toReal(args[0]);
    if (@abs(real) > 4503599627370496.0 or real == 0) return .{ .real = real };
    if (places == 0) return .{ .real = @trunc(real + @as(f64, if (real < 0) -0.5 else 0.5)) };
    const rounded = decimal.roundToPlaces(@abs(real), places);
    var number: u64 = 0;
    for (rounded.digits()) |digit| number = number * 10 + (digit - '0');
    const magnitude = decimal.toReal(number, rounded.point - @as(i32, @intCast(rounded.len)));
    return .{ .real = if (real < 0) -magnitude else magnitude };
}

fn random(env: Environment, _: []const Value) Error!Value {
    return .{ .int = env.ctx.db.prng.random().int(i64) };
}

fn randomBlob(env: Environment, args: []const Value) Error!Value {
    const size = std.math.clamp(value_module.toInt(args[0]), 1, max_blob_size);
    const bytes = try env.ctx.arena().alloc(u8, @intCast(size));
    env.ctx.db.prng.random().bytes(bytes);
    return .{ .blob = bytes };
}

const max_blob_size = 1_000_000_000;

fn zeroBlob(env: Environment, args: []const Value) Error!Value {
    const size = @max(value_module.toInt(args[0]), 0);
    if (size > max_blob_size) return env.ctx.fail("string or blob too big", .{});
    const bytes = try env.ctx.arena().alloc(u8, @intCast(size));
    @memset(bytes, 0);
    return .{ .blob = bytes };
}

// ---- 比較 ----

fn extreme(env: Environment, args: []const Value, wanted: std.math.Order) Value {
    var best = args[0];
    for (args) |arg| {
        if (arg == .null) return .null;
        if (value_module.compare(arg, best, env.collation) == wanted) best = arg;
    }
    return best;
}

fn max(env: Environment, args: []const Value) Error!Value {
    return extreme(env, args, .gt);
}

fn min(env: Environment, args: []const Value) Error!Value {
    return extreme(env, args, .lt);
}

fn nullif(env: Environment, args: []const Value) Error!Value {
    const is_equal = args[0] != .null and value_module.compare(args[0], args[1], env.collation) == .eq;
    return if (is_equal) .null else args[0];
}

fn typeOf(_: Environment, args: []const Value) Error!Value {
    return .{ .text = switch (args[0]) {
        .null => "null",
        .int => "integer",
        .real => "real",
        .text => "text",
        .blob => "blob",
    } };
}

// ---- 文字列 ----

fn sequenceLength(first: u8) usize {
    return if (first < 0xc0) 1 else if (first < 0xe0) 2 else if (first < 0xf0) 3 else 4;
}

/// 不正な UTF-8 でも範囲を越えない、次の文字の位置
fn nextCharacter(text: []const u8, position: usize) usize {
    if (text[position] < 0xc0) return position + 1;
    var i = position + 1;
    while (i < text.len and text[i] & 0xc0 == 0x80) i += 1;
    return i;
}

fn countCharacters(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (count += 1) i = nextCharacter(text, i);
    return count;
}

/// 最初の NUL より前の文字数
fn countUntilNul(text: []const u8) usize {
    var ascii: usize = 0;
    while (ascii < text.len and text[ascii] != 0 and text[ascii] < 0x80) ascii += 1;
    if (ascii == text.len or text[ascii] == 0) return ascii;
    return ascii + countCharacters(std.mem.sliceTo(text[ascii..], 0));
}

fn length(env: Environment, args: []const Value) Error!Value {
    return switch (args[0]) {
        .null => .null,
        .blob => |blob| .{ .int = @intCast(blob.len) },
        .text => |text| .{ .int = @intCast(countUntilNul(text)) },
        else => .{ .int = @intCast((try textOf(env, args[0])).len) },
    };
}

fn octetLength(env: Environment, args: []const Value) Error!Value {
    return if (args[0] == .null) .null else .{ .int = @intCast((try textOf(env, args[0])).len) };
}

fn upper(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    return .{ .text = try std.ascii.allocUpperString(env.ctx.arena(), try textOf(env, args[0])) };
}

fn lower(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    return .{ .text = try std.ascii.allocLowerString(env.ctx.arena(), try textOf(env, args[0])) };
}

fn substr(env: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    const is_blob = args[0] == .blob;
    const text = try textOf(env, args[0]);
    const total: i64 = @intCast(if (is_blob) text.len else countCharacters(text));
    var start = value_module.toInt(args[1]);
    var count: i64 = if (args.len == 3) value_module.toInt(args[2]) else std.math.maxInt(i32);
    if (start > 0) {
        start -= 1;
    } else if (start < 0) {
        start +|= total;
        if (start < 0) {
            if (count > 0) count = @max(0, count +| start);
            start = 0;
        }
    } else if (count > 0) count -= 1;
    if (count < 0) {
        const end = start;
        start = @max(0, start +| count);
        count = end - start;
    }
    const first: usize = @intCast(@min(start, total));
    const last: usize = @intCast(@min(start +| count, total));
    if (is_blob) return .{ .blob = text[first..last] };
    var begin: usize = 0;
    for (0..first) |_| begin = nextCharacter(text, begin);
    var end = begin;
    for (first..last) |_| end = nextCharacter(text, end);
    return .{ .text = text[begin..end] };
}

fn instr(env: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    const haystack = try textOf(env, args[0]);
    const position = std.mem.find(u8, haystack, try textOf(env, args[1])) orelse return .{ .int = 0 };
    const is_bytes = args[0] == .blob and args[1] == .blob;
    return .{ .int = @intCast(1 + if (is_bytes) position else countCharacters(haystack[0..position])) };
}

fn replace(env: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    const text = try textOf(env, args[0]);
    const pattern = try textOf(env, args[1]);
    if (pattern.len == 0) return .{ .text = text };
    return .{ .text = try std.mem.replaceOwned(u8, env.ctx.arena(), text, pattern, try textOf(env, args[2])) };
}

fn trim(env: Environment, args: []const Value, from_left: bool, from_right: bool) Error!Value {
    if (hasNull(args)) return .null;
    var text = try textOf(env, args[0]);
    const set = if (args.len == 2) try textOf(env, args[1]) else " ";
    while (from_left and text.len > 0) {
        const end = nextCharacter(text, 0);
        if (!containsCharacter(set, text[0..end])) break;
        text = text[end..];
    }
    while (from_right and text.len > 0) {
        var start = text.len - 1;
        while (start > 0 and text[start] & 0xc0 == 0x80) start -= 1;
        if (!containsCharacter(set, text[start..])) break;
        text = text[0..start];
    }
    return .{ .text = text };
}

fn containsCharacter(set: []const u8, character: []const u8) bool {
    var i: usize = 0;
    while (i < set.len) {
        const end = nextCharacter(set, i);
        if (std.mem.eql(u8, set[i..end], character)) return true;
        i = end;
    }
    return false;
}

fn trimBoth(env: Environment, args: []const Value) Error!Value {
    return trim(env, args, true, true);
}

fn trimLeft(env: Environment, args: []const Value) Error!Value {
    return trim(env, args, true, false);
}

fn trimRight(env: Environment, args: []const Value) Error!Value {
    return trim(env, args, false, true);
}

fn concat(env: Environment, args: []const Value) Error!Value {
    return join(env, args, "");
}

fn concatWithSeparator(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    return join(env, args[1..], try textOf(env, args[0]));
}

fn join(env: Environment, args: []const Value, separator: []const u8) Error!Value {
    var joined: std.ArrayList(u8) = .empty;
    const arena = env.ctx.arena();
    var is_first = true;
    for (args) |arg| {
        if (arg == .null) continue;
        if (!is_first) try joined.appendSlice(arena, separator);
        is_first = false;
        try joined.appendSlice(arena, try textOf(env, arg));
    }
    return .{ .text = joined.items };
}

fn hex(env: Environment, args: []const Value) Error!Value {
    const bytes = try textOf(env, args[0]);
    const digits = try env.ctx.arena().alloc(u8, bytes.len * 2);
    writeHex(digits, bytes);
    return .{ .text = digits };
}

fn writeHex(digits: []u8, bytes: []const u8) void {
    for (bytes, 0..) |byte, i| {
        digits[2 * i] = "0123456789ABCDEF"[byte >> 4];
        digits[2 * i + 1] = "0123456789ABCDEF"[byte & 15];
    }
}

fn unhex(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    const digits = try textOf(env, args[0]);
    if (digits.len % 2 != 0) return .null;
    const bytes = try env.ctx.arena().alloc(u8, digits.len / 2);
    _ = std.fmt.hexToBytes(bytes, digits) catch return .null;
    return .{ .blob = bytes };
}

fn char(env: Environment, args: []const Value) Error!Value {
    var text: std.ArrayList(u8) = .empty;
    for (args) |arg| {
        const code = value_module.toInt(arg);
        const is_valid = code >= 0 and code <= 0x10ffff and !(code >= 0xd800 and code < 0xe000);
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(if (is_valid) @intCast(code) else 0xfffd, &buffer) catch unreachable;
        try text.appendSlice(env.ctx.arena(), buffer[0..len]);
    }
    return .{ .text = text.items };
}

fn unicode(env: Environment, args: []const Value) Error!Value {
    const text = try textOf(env, args[0]);
    if (text.len == 0) return .null;
    const len = sequenceLength(text[0]);
    if (len > text.len) return .{ .int = 0xfffd };
    return .{ .int = std.unicode.utf8Decode(text[0..len]) catch 0xfffd };
}

pub fn quoteValue(arena: std.mem.Allocator, value: Value) Error![]const u8 {
    return switch (value) {
        .null => "NULL",
        .int, .real => value_module.toText(value, arena),
        .text => |text| std.mem.concat(arena, u8, &.{ "'", try std.mem.replaceOwned(u8, arena, std.mem.sliceTo(text, 0), "'", "''"), "'" }),
        .blob => |blob| {
            const literal = try arena.alloc(u8, blob.len * 2 + 3);
            literal[0..2].* = "X'".*;
            writeHex(literal[2..][0 .. blob.len * 2], blob);
            literal[literal.len - 1] = '\'';
            return literal;
        },
    };
}

fn quote(env: Environment, args: []const Value) Error!Value {
    return .{ .text = try quoteValue(env.ctx.arena(), args[0]) };
}

fn format(env: Environment, args: []const Value) Error!Value {
    if (args[0] == .null) return .null;
    return .{ .text = try printf.format(env.ctx.arena(), try textOf(env, args[0]), args[1..]) };
}

// ---- パターン ----

const Wildcards = struct {
    many: u8,
    one: u8,
    has_classes: bool,
    ignores_case: bool,
    escape: ?u8 = null,
};

fn like(env: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    var wildcards: Wildcards = .{ .many = '%', .one = '_', .has_classes = false, .ignores_case = true };
    if (args.len == 3) {
        const escape = try textOf(env, args[2]);
        if (countCharacters(escape) != 1) return env.ctx.fail("ESCAPE expression must be a single character", .{});
        wildcards.escape = escape[0];
    }
    return .fromBool(matches(try textOf(env, args[0]), try textOf(env, args[1]), wildcards));
}

fn glob(env: Environment, args: []const Value) Error!Value {
    if (hasNull(args)) return .null;
    const wildcards: Wildcards = .{ .many = '*', .one = '?', .has_classes = true, .ignores_case = false };
    return .fromBool(matches(try textOf(env, args[0]), try textOf(env, args[1]), wildcards));
}

/// 最後に現れた「任意の長さ」の位置だけへ戻るので、後戻りは入力長に比例する
fn matches(pattern: []const u8, text: []const u8, wildcards: Wildcards) bool {
    var p: usize = 0;
    var t: usize = 0;
    var retry: ?struct { pattern: usize, text: usize } = null;
    while (true) {
        if (p < pattern.len and pattern[p] == wildcards.many and wildcards.escape != wildcards.many) {
            p += 1;
            retry = .{ .pattern = p, .text = t };
            continue;
        }
        if (t < text.len) {
            if (matchOne(pattern, p, text, t, wildcards)) |next| {
                p = next.pattern;
                t = next.text;
                continue;
            }
        } else if (p == pattern.len) return true;
        const from = retry orelse return false;
        if (from.text >= text.len) return false;
        t = nextCharacter(text, from.text);
        p = from.pattern;
        // 次が通常の文字なら、その文字が現れる位置まで進める。文字の途中のバイトは、文字の先頭のバイトと一致しない
        if (literalAt(pattern, p, wildcards)) |wanted| {
            if (wildcards.ignores_case) {
                const lowered = std.ascii.toLower(wanted);
                while (t < text.len and std.ascii.toLower(text[t]) != lowered) t += 1;
            } else {
                t = std.mem.findScalarPos(u8, text, t, wanted) orelse text.len;
            }
        }
        retry = .{ .pattern = p, .text = t };
    }
}

/// p の位置が、特別な意味を持たない文字ならその文字
fn literalAt(pattern: []const u8, p: usize, wildcards: Wildcards) ?u8 {
    if (p >= pattern.len) return null;
    const character = pattern[p];
    const is_special = character == wildcards.many or character == wildcards.one or character == wildcards.escape or
        (wildcards.has_classes and character == '[');
    return if (is_special) null else character;
}

const Position = struct { pattern: usize, text: usize };

inline fn matchOne(pattern: []const u8, start: usize, text: []const u8, t: usize, wildcards: Wildcards) ?Position {
    var p = start;
    if (p >= pattern.len) return null;
    if (wildcards.escape == pattern[p]) {
        p += 1;
        if (p >= pattern.len) return null;
    } else if (pattern[p] == wildcards.one) {
        return .{ .pattern = p + 1, .text = nextCharacter(text, t) };
    } else if (wildcards.has_classes and pattern[p] == '[') {
        const end = matchClass(pattern, p, text[t..nextCharacter(text, t)]) orelse return null;
        return .{ .pattern = end, .text = nextCharacter(text, t) };
    }
    const is_equal = if (wildcards.ignores_case)
        std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])
    else
        pattern[p] == text[t];
    return if (is_equal) .{ .pattern = p + 1, .text = t + 1 } else null;
}

/// `[a-z]` や `[^0-9]` に一致したら、`]` の次の位置を返す
fn matchClass(pattern: []const u8, start: usize, character: []const u8) ?usize {
    var p = start + 1;
    const is_negated = p < pattern.len and pattern[p] == '^';
    if (is_negated) p += 1;
    var is_member = false;
    var is_first = true;
    while (p < pattern.len and (pattern[p] != ']' or is_first)) {
        is_first = false;
        const low_end = nextCharacter(pattern, p);
        const low = pattern[p..low_end];
        p = low_end;
        var high = low;
        if (p + 1 < pattern.len and pattern[p] == '-' and pattern[p + 1] != ']') {
            const high_end = nextCharacter(pattern, p + 1);
            high = pattern[p + 1 .. high_end];
            p = high_end;
        }
        // UTF-8 はバイト列の順序が文字コードの順序と一致する
        const is_in_range = std.mem.order(u8, character, low) != .lt and std.mem.order(u8, character, high) != .gt;
        if (is_in_range) is_member = true;
    }
    if (p >= pattern.len or is_member == is_negated) return null;
    return p + 1;
}

// ---- 接続の状態 ----

fn changes(env: Environment, _: []const Value) Error!Value {
    return .{ .int = env.ctx.db.changes };
}

fn totalChanges(env: Environment, _: []const Value) Error!Value {
    return .{ .int = env.ctx.db.total_changes };
}

fn lastInsertRowid(env: Environment, _: []const Value) Error!Value {
    return .{ .int = env.ctx.db.last_insert_rowid };
}

fn version(_: Environment, _: []const Value) Error!Value {
    return .{ .text = "3.55.0" };
}

test "LIKE と GLOB" {
    const like_rules: Wildcards = .{ .many = '%', .one = '_', .has_classes = false, .ignores_case = true, .escape = '\\' };
    const glob_rules: Wildcards = .{ .many = '*', .one = '?', .has_classes = true, .ignores_case = false };
    const expect = std.testing.expect;
    try expect(matches("a%c", "ABBC", like_rules));
    try expect(matches("%b%b%", "abcb", like_rules));
    try expect(!matches("a_c", "ac", like_rules));
    try expect(matches("_本", "日本", like_rules));
    try expect(matches("10\\%", "10%", like_rules));
    try expect(!matches("10\\%", "100", like_rules));
    try expect(matches("", "", like_rules));
    try expect(matches("*[0-9]?", "ab1c", glob_rules));
    try expect(matches("[^a]*", "bcd", glob_rules));
    try expect(!matches("[]a]", "b", glob_rules));
}
