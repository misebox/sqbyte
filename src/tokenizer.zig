const std = @import("std");

/// 大文字で始まる項目はキーワード。`ABORT` より前は予約語で、識別子として使えない
pub const Tag = enum {
    end,
    invalid,
    identifier,
    quoted_identifier,
    string,
    blob,
    integer,
    float,
    parameter,
    semicolon,
    comma,
    dot,
    left_paren,
    right_paren,
    plus,
    minus,
    star,
    slash,
    percent,
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    shift_left,
    shift_right,
    ampersand,
    pipe,
    concat,
    tilde,
    arrow,
    double_arrow,

    ADD,
    ALL,
    ALTER,
    AND,
    AS,
    AUTOINCREMENT,
    BETWEEN,
    CASE,
    CHECK,
    COLLATE,
    COMMIT,
    CONSTRAINT,
    CREATE,
    DEFAULT,
    DEFERRABLE,
    DELETE,
    DISTINCT,
    DROP,
    ELSE,
    ESCAPE,
    EXISTS,
    FOREIGN,
    FROM,
    GROUP,
    HAVING,
    IN,
    INDEX,
    INSERT,
    INTO,
    IS,
    ISNULL,
    JOIN,
    LIMIT,
    NOT,
    NOTHING,
    NOTNULL,
    NULL,
    ON,
    OR,
    ORDER,
    PRIMARY,
    REFERENCES,
    RETURNING,
    SELECT,
    SET,
    TABLE,
    THEN,
    TO,
    TRANSACTION,
    UNION,
    UNIQUE,
    UPDATE,
    USING,
    VALUES,
    WHEN,
    WHERE,
    INTERSECT,
    EXCEPT,

    CROSS,
    FULL,
    INNER,
    LEFT,
    NATURAL,
    OUTER,
    RIGHT,

    ABORT,
    ACTION,
    AFTER,
    ALWAYS,
    ANALYZE,
    ASC,
    ATTACH,
    BEFORE,
    BEGIN,
    BY,
    CASCADE,
    CAST,
    COLUMN,
    CONFLICT,
    CURRENT_DATE,
    CURRENT_TIME,
    CURRENT_TIMESTAMP,
    DEFERRED,
    DESC,
    DO,
    EACH,
    END,
    EXCLUSIVE,
    EXPLAIN,
    FAIL,
    FILTER,
    FIRST,
    FOR,
    GENERATED,
    GLOB,
    IF,
    IGNORE,
    IMMEDIATE,
    INDEXED,
    INITIALLY,
    INSTEAD,
    KEY,
    LAST,
    LIKE,
    MATCH,
    MATERIALIZED,
    NO,
    NULLS,
    OF,
    OFFSET,
    PLAN,
    PRAGMA,
    QUERY,
    RAISE,
    RECURSIVE,
    REGEXP,
    REINDEX,
    RELEASE,
    RENAME,
    REPLACE,
    RESTRICT,
    ROLLBACK,
    ROW,
    SAVEPOINT,
    TEMP,
    TEMPORARY,
    TRIGGER,
    VACUUM,
    VIEW,
    VIRTUAL,
    WITH,
    WITHOUT,

    pub fn isJoinKeyword(tag: Tag) bool {
        return @intFromEnum(tag) >= @intFromEnum(Tag.CROSS) and @intFromEnum(tag) < @intFromEnum(Tag.ABORT);
    }

    pub fn isUnreservedKeyword(tag: Tag) bool {
        return @intFromEnum(tag) >= @intFromEnum(Tag.ABORT);
    }
};

const keywords = blk: {
    @setEvalBranchQuota(20000);
    const tags = std.enums.values(Tag);
    const first = @intFromEnum(Tag.ADD);
    var entries: [tags.len - first]struct { []const u8, Tag } = undefined;
    for (tags[first..], &entries) |tag, *entry| entry.* = .{ @tagName(tag), tag };
    break :blk std.StaticStringMapWithEql(Tag, std.static_string_map.eqlAsciiIgnoreCase).initComptime(entries);
};

pub const Token = struct {
    tag: Tag,
    start: u32,
    end: u32,
};

pub fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

pub fn nextToken(sql: []const u8, position: usize) Token {
    const start = skipBlank(sql, position);
    if (start >= sql.len) return .{ .tag = .end, .start = @intCast(sql.len), .end = @intCast(sql.len) };
    const tag, const len = scan(sql[start..]);
    return .{ .tag = tag, .start = @intCast(start), .end = @intCast(start + len) };
}

/// 空白と、文字列の外の大文字小文字だけが違う SQL の断片か
pub fn sameTokens(a: []const u8, b: []const u8) bool {
    var left = nextToken(a, 0);
    var right = nextToken(b, 0);
    while (left.tag == right.tag) : ({
        left = nextToken(a, left.end);
        right = nextToken(b, right.end);
    }) {
        if (left.tag == .end) return true;
        const left_text = a[left.start..left.end];
        const right_text = b[right.start..right.end];
        const is_same = if (left.tag == .string) std.mem.eql(u8, left_text, right_text) else std.ascii.eqlIgnoreCase(left_text, right_text);
        if (!is_same) return false;
    }
    return false;
}

/// 最初の文が `;` で終わっていれば、その直後の位置。CREATE TRIGGER の本体の `;` では終わらない
pub fn statementEnd(sql: []const u8) ?usize {
    const first = nextToken(sql, 0);
    if (first.tag != .CREATE) return semicolonEnd(sql);
    const second = nextToken(sql, first.end);
    const is_temporary = second.tag == .TEMP or second.tag == .TEMPORARY;
    const object = if (is_temporary) nextToken(sql, second.end) else second;
    const is_trigger = first.tag == .CREATE and object.tag == .TRIGGER;

    var previous: [2]Tag = .{ .end, .end };
    var token = first;
    while (token.tag != .end) : (token = nextToken(sql, token.end)) {
        const closes_body = previous[0] == .semicolon and previous[1] == .END;
        if (token.tag == .semicolon and (!is_trigger or closes_body)) return token.end;
        previous = .{ previous[1], token.tag };
    }
    return null;
}

/// 文字列、引用符付きの名前、注釈の外にある最初の `;` の直後。nextToken で分けたときと同じ位置になる
fn semicolonEnd(sql: []const u8) ?usize {
    var i: usize = 0;
    while (i < sql.len) {
        const closing: u8 = switch (sql[i]) {
            ';' => return i + 1,
            '\'', '"', '`' => |quote| quote,
            '[' => ']',
            '-' => if (i + 1 < sql.len and sql[i + 1] == '-') '\n' else 0,
            '/' => {
                const is_comment = sql.len - i > 2 and sql[i + 1] == '*';
                i = if (is_comment) (std.mem.findPos(u8, sql, i + 2, "*/") orelse return null) + 2 else i + 1;
                continue;
            },
            else => 0,
        };
        i = if (closing == 0) i + 1 else (std.mem.findScalarPos(u8, sql, i + 1, closing) orelse return null) + 1;
    }
    return null;
}

fn skipBlank(sql: []const u8, position: usize) usize {
    var i = position;
    while (i < sql.len) {
        const rest = sql[i..];
        if (std.ascii.isWhitespace(rest[0])) {
            i += 1;
        } else if (std.mem.startsWith(u8, rest, "--")) {
            i += std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        } else if (std.mem.startsWith(u8, rest, "/*") and rest.len > 2) {
            i += if (std.mem.findPos(u8, rest, 2, "*/")) |end| end + 2 else rest.len;
        } else break;
    }
    return i;
}

const Scanned = struct { Tag, usize };

fn scan(text: []const u8) Scanned {
    const following: u8 = if (text.len > 1) text[1] else 0;
    return switch (text[0]) {
        ';' => .{ .semicolon, 1 },
        ',' => .{ .comma, 1 },
        '(' => .{ .left_paren, 1 },
        ')' => .{ .right_paren, 1 },
        '+' => .{ .plus, 1 },
        '-' => if (following != '>') .{ .minus, 1 } else if (text.len > 2 and text[2] == '>') .{ .double_arrow, 3 } else .{ .arrow, 2 },
        '*' => .{ .star, 1 },
        '/' => .{ .slash, 1 },
        '%' => .{ .percent, 1 },
        '=' => .{ .equal, if (following == '=') 2 else 1 },
        '!' => if (following == '=') .{ .not_equal, 2 } else .{ .invalid, 1 },
        '<' => switch (following) {
            '=' => .{ .less_equal, 2 },
            '>' => .{ .not_equal, 2 },
            '<' => .{ .shift_left, 2 },
            else => .{ .less, 1 },
        },
        '>' => switch (following) {
            '=' => .{ .greater_equal, 2 },
            '>' => .{ .shift_right, 2 },
            else => .{ .greater, 1 },
        },
        '&' => .{ .ampersand, 1 },
        '|' => if (following == '|') .{ .concat, 2 } else .{ .pipe, 1 },
        '~' => .{ .tilde, 1 },
        '\'' => scanQuoted(text, '\'', .string),
        '"', '`' => |quote| scanQuoted(text, quote, .quoted_identifier),
        '[' => if (std.mem.findScalar(u8, text, ']')) |end| .{ .quoted_identifier, end + 1 } else .{ .invalid, text.len },
        '0'...'9' => scanNumber(text),
        '.' => if (std.ascii.isDigit(following)) scanNumber(text) else .{ .dot, 1 },
        '?', ':', '@', '$', '#' => scanParameter(text),
        'x', 'X' => if (following == '\'') scanBlob(text) else scanWord(text),
        else => |byte| if (isIdentifierByte(byte)) scanWord(text) else .{ .invalid, 1 },
    };
}

fn scanQuoted(text: []const u8, quote: u8, tag: Tag) Scanned {
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i] != quote) continue;
        if (i + 1 < text.len and text[i + 1] == quote) {
            i += 1;
            continue;
        }
        return .{ tag, i + 1 };
    }
    return .{ .invalid, text.len };
}

fn scanBlob(text: []const u8) Scanned {
    const end = std.mem.findScalarPos(u8, text, 2, '\'') orelse return .{ .invalid, text.len };
    const digits = text[2..end];
    for (digits) |digit| if (!std.ascii.isHex(digit)) return .{ .invalid, end + 1 };
    return .{ if (digits.len % 2 == 0) .blob else .invalid, end + 1 };
}

/// 1_000 のように、数字の間には下線を 1 つ置ける
fn skipDigits(text: []const u8, start: usize, isDigit: *const fn (u8) bool) usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (isDigit(text[i])) continue;
        const is_separator = text[i] == '_' and i > start and text[i - 1] != '_' and i + 1 < text.len and isDigit(text[i + 1]);
        if (!is_separator) break;
    }
    return i;
}

fn countDigits(text: []const u8, start: usize) usize {
    return skipDigits(text, start, std.ascii.isDigit);
}

fn scanNumber(text: []const u8) Scanned {
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X') and std.ascii.isHex(text[2])) {
        const digits_end = skipDigits(text, 2, std.ascii.isHex);
        var end = digits_end;
        while (end < text.len and isIdentifierByte(text[end])) end += 1;
        return .{ if (end == digits_end) .integer else .invalid, end };
    }
    var tag: Tag = .integer;
    var i = countDigits(text, 0);
    // SQLite と同じく、区切りの `_` の位置が誤っていても、小数部までを 1 つの不正なトークンにする
    const has_stray_separator = i + 1 < text.len and text[i] == '_' and text[i + 1] == '.';
    if (has_stray_separator) i += 1;
    if (i < text.len and text[i] == '.') {
        tag = .float;
        i = countDigits(text, i + 1);
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var exponent = i + 1;
        if (exponent < text.len and (text[exponent] == '+' or text[exponent] == '-')) exponent += 1;
        const end = countDigits(text, exponent);
        if (end > exponent) {
            tag = .float;
            i = end;
        }
    }
    const number_end = i;
    while (i < text.len and isIdentifierByte(text[i])) i += 1;
    return .{ if (i == number_end and !has_stray_separator) tag else .invalid, i };
}

fn scanParameter(text: []const u8) Scanned {
    if (text[0] == '?') return .{ .parameter, countDigits(text, 1) };
    var i: usize = 1;
    while (i < text.len and isIdentifierByte(text[i])) i += 1;
    return .{ if (i > 1 and text[0] != '#') .parameter else .invalid, i };
}

fn scanWord(text: []const u8) Scanned {
    var i: usize = 1;
    while (i < text.len and isIdentifierByte(text[i])) i += 1;
    return .{ keywords.get(text[0..i]) orelse .identifier, i };
}

test "文の終わり" {
    try std.testing.expectEqual(9, statementEnd("SELECT 1; SELECT 2"));
    try std.testing.expectEqual(null, statementEnd("SELECT ';'"));
    try std.testing.expectEqual(null, statementEnd("SELECT 'it''s;', \";\", `;`, [;] -- ;\n /* ; */ 'open;"));
    try std.testing.expectEqual(25, statementEnd("SELECT 1 -- ;\n /*;*/ - 2; SELECT 3;"));
    try std.testing.expectEqual(1, statementEnd("; SELECT 1;"));
    const trigger = "CREATE TRIGGER a AFTER INSERT ON t BEGIN SELECT 1; SELECT 2; END;";
    try std.testing.expectEqual(trigger.len, statementEnd(trigger ++ " SELECT 3;"));
}

test "トークンの分割" {
    const sql = "SELECT a.\"b\"\"c\", 1.5e3, x'0F', ?1 -- 注釈\n FROM t WHERE a<>'it''s' /* */ || 0x1F;";
    const expected = [_]Tag{
        .SELECT,  .identifier, .dot,       .quoted_identifier, .comma, .float,   .comma,  .blob,   .comma,     .parameter,
        .FROM,    .identifier, .WHERE,     .identifier,        .not_equal, .string, .concat, .integer, .semicolon, .end,
    };
    var position: usize = 0;
    for (expected) |tag| {
        const token = nextToken(sql, position);
        try std.testing.expectEqual(tag, token.tag);
        position = token.end;
    }
}
