const std = @import("std");
const ast = @import("ast.zig");
const decimal = @import("decimal.zig");
const os = @import("os.zig");
const tokenizer = @import("tokenizer.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Expr = ast.Expr;
const Tag = tokenizer.Tag;
const Token = tokenizer.Token;
const Value = value_module.Value;

pub const Parameters = struct {
    count: u16 = 0,
    names: std.ArrayList(Named) = .empty,

    pub const Named = struct { name: []const u8, index: u16 };

    pub fn find(self: *const Parameters, name: []const u8) ?u16 {
        for (self.names.items) |named| if (std.mem.eql(u8, named.name, name)) return named.index;
        return null;
    }
};

/// 定義の SQL の中で、表を指す名前か、それを隠す名前がある位置。
/// ALTER TABLE ... RENAME TO が、名前を解決せずに SQL を書き換えるために使う
pub const TableMention = struct {
    start: u32,
    end: u32,
    kind: Kind,

    pub const Kind = enum {
        /// 作る表、書き込む表、トリガーやインデックスの対象。CTE や別名では隠れない
        target,
        /// FROM と IN の表。同じ名前の CTE があれば、そちらを指す
        source,
        /// REFERENCES の親
        parent,
        /// `t.c` の `t`。同じ名前の別名があれば、そちらを指す
        qualifier,
        alias,
        common_table,
    };
};

const max_expression_depth = 400;

pub const Parser = struct {
    arena: Allocator,
    sql: []const u8,
    token: Token,
    previous_end: u32 = 0,
    /// 最後に読んだ名前の位置
    name_start: u32 = 0,
    depth: u32 = 0,
    parameters: *Parameters,
    error_message: []const u8 = "",
    /// null でなければ、表を指す名前の位置を書かれた順に記録する
    mentions: ?*std.ArrayList(TableMention) = null,
    /// トリガーの本体を読んでいるか。WITH で始まる書き込みと RETURNING を拒否する
    is_in_trigger: bool = false,
    /// スキーマ名を付けて書かれた名前。main 以外なら、その名前のものはないとして扱う
    qualified: std.ArrayList(Qualified) = .empty,

    pub const Qualified = struct { name: [*]const u8, schema: []const u8 };

    pub fn init(arena: Allocator, sql: []const u8, parameters: *Parameters) Parser {
        return .{ .arena = arena, .sql = sql, .token = tokenizer.nextToken(sql, 0), .parameters = parameters };
    }

    /// 次に読むトークンの位置
    pub fn position(self: *const Parser) usize {
        return self.token.start;
    }

    // ---- トークン操作 ----

    fn advance(self: *Parser) void {
        self.previous_end = self.token.end;
        self.token = tokenizer.nextToken(self.sql, self.token.end);
    }

    fn peekAfter(self: *const Parser) Tag {
        return tokenizer.nextToken(self.sql, self.token.end).tag;
    }

    fn text(self: *const Parser) []const u8 {
        return self.sql[self.token.start..self.token.end];
    }

    fn textSince(self: *const Parser, start: u32) []const u8 {
        return self.sql[start..@max(start, self.previous_end)];
    }

    fn at(self: *const Parser, tag: Tag) bool {
        return self.token.tag == tag;
    }

    fn accept(self: *Parser, tag: Tag) bool {
        if (self.token.tag != tag) return false;
        self.advance();
        return true;
    }

    fn expect(self: *Parser, tag: Tag) Error!void {
        if (!self.accept(tag)) return self.syntaxError();
    }

    pub fn fail(self: *Parser, comptime format: []const u8, args: anytype) Error {
        self.error_message = try std.fmt.allocPrint(self.arena, format, args);
        return error.Sql;
    }

    fn syntaxError(self: *Parser) Error {
        return switch (self.token.tag) {
            .end => self.fail("incomplete input", .{}),
            .invalid => self.fail("unrecognized token: \"{s}\"", .{self.text()}),
            else => self.fail("near \"{s}\": syntax error", .{self.text()}),
        };
    }

    fn create(self: *Parser, expr: Expr) Error!*Expr {
        const node = try self.arena.create(Expr);
        node.* = expr;
        return node;
    }

    fn unquote(self: *Parser, quoted: []const u8) Error![]const u8 {
        const quote = quoted[0];
        const inner = quoted[1 .. quoted.len - 1];
        if (quote == '[' or std.mem.findScalar(u8, inner, quote) == null) return inner;
        return std.mem.replaceOwned(u8, self.arena, inner, &.{ quote, quote }, &.{quote});
    }

    fn atName(self: *const Parser) bool {
        return switch (self.token.tag) {
            .identifier, .quoted_identifier, .string => true,
            else => |tag| tag.isUnreservedKeyword() or tag.isJoinKeyword(),
        };
    }

    fn name(self: *Parser) Error![]const u8 {
        if (!self.atName()) return self.syntaxError();
        const raw = self.text();
        const is_quoted = self.at(.quoted_identifier) or self.at(.string);
        self.name_start = self.token.start;
        self.advance();
        return if (is_quoted) self.unquote(raw) else raw;
    }

    /// 直前に読んだ名前を記録する
    fn mention(self: *Parser, kind: TableMention.Kind) Error!void {
        const mentions = self.mentions orelse return;
        try mentions.append(self.arena, .{ .start = self.name_start, .end = self.previous_end, .kind = kind });
    }

    fn tableName(self: *Parser, kind: TableMention.Kind) Error![]const u8 {
        const qualified_before = self.qualified.items.len;
        const table = try self.objectName();
        if (kind == .target and self.is_in_trigger and self.qualified.items.len > qualified_before)
            return self.fail("qualified table names are not allowed on INSERT, UPDATE, and DELETE statements within triggers", .{});
        try self.mention(kind);
        return table;
    }

    /// すでにあるものの名前。`x.t` の `x` は名前に含めず、qualified に記録する
    fn objectName(self: *Parser) Error![]const u8 {
        const first = try self.name();
        if (!self.accept(.dot)) return first;
        const object = try self.name();
        try self.qualified.append(self.arena, .{ .name = object.ptr, .schema = first });
        return object;
    }

    /// 新しく作るものの名前。作れるのは main の中だけ
    fn newName(self: *Parser) Error![]const u8 {
        const first = try self.name();
        if (!self.accept(.dot)) return first;
        if (isTemp(first)) return self.fail("temporary objects are not supported", .{});
        if (!isMain(first)) return self.fail("unknown database {s}", .{first});
        return self.name();
    }

    /// objectName が直前に記録したスキーマ名が main でも temp でもなければ失敗する
    fn expectKnownSchema(self: *Parser, qualified_before: usize) Error!void {
        if (self.qualified.items.len == qualified_before) return;
        const schema = self.qualified.items[qualified_before].schema;
        if (!isMain(schema) and !isTemp(schema)) return self.fail("unknown database {s}", .{schema});
    }

    /// ビューとトリガーの定義は main の外を参照できない。
    /// 保存された定義に残るスキーマ名が main だけになるので、定義を読み直すときはスキーマ名を無視できる
    fn expectOnlyMain(self: *Parser, kind: []const u8, defined: []const u8) Error!void {
        for (self.qualified.items) |entry| {
            if (!isMain(entry.schema)) return self.fail("{s} {s} cannot reference objects in database {s}", .{ kind, defined, entry.schema });
        }
    }

    pub fn isMain(schema: []const u8) bool {
        return std.ascii.eqlIgnoreCase(schema, "main");
    }

    pub fn isTemp(schema: []const u8) bool {
        return std.ascii.eqlIgnoreCase(schema, "temp");
    }

    fn nameList(self: *Parser) Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            try names.append(self.arena, try self.name());
            if (!self.accept(.comma)) return names.items;
        }
    }

    fn parenthesizedNames(self: *Parser) Error![]const []const u8 {
        try self.expect(.left_paren);
        const names = try self.nameList();
        try self.expect(.right_paren);
        return names;
    }

    // ---- 式 ----

    pub fn expression(self: *Parser) Error!*Expr {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_expression_depth) return self.fail("Expression tree is too large (maximum depth {d})", .{max_expression_depth});
        var left = try self.andExpression();
        while (self.accept(.OR)) left = try self.binary(.@"or", left, try self.andExpression());
        return left;
    }

    fn binary(self: *Parser, op: ast.BinaryOp, left: *Expr, right: *Expr) Error!*Expr {
        return self.create(.{ .binary = .{ .op = op, .left = left, .right = right } });
    }

    fn unary(self: *Parser, op: ast.UnaryOp, operand: *Expr) Error!*Expr {
        return self.create(.{ .unary = .{ .op = op, .operand = operand } });
    }

    fn andExpression(self: *Parser) Error!*Expr {
        var left = try self.notExpression();
        while (self.accept(.AND)) left = try self.binary(.@"and", left, try self.notExpression());
        return left;
    }

    fn notExpression(self: *Parser) Error!*Expr {
        if (self.at(.NOT) and self.peekAfter() != .EXISTS) {
            self.advance();
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_expression_depth) return self.fail("Expression tree is too large (maximum depth {d})", .{max_expression_depth});
            return self.unary(.not, try self.notExpression());
        }
        return self.equalityExpression();
    }

    fn equalityExpression(self: *Parser) Error!*Expr {
        var left = try self.relationalExpression();
        while (true) {
            switch (self.token.tag) {
                .equal, .not_equal => {
                    const op: ast.BinaryOp = if (self.at(.equal)) .equal else .not_equal;
                    self.advance();
                    left = try self.binary(op, left, try self.relationalExpression());
                },
                .IS => left = try self.isExpression(left),
                .ISNULL => {
                    self.advance();
                    left = try self.unary(.is_null, left);
                },
                .NOTNULL => {
                    self.advance();
                    left = try self.unary(.not_null, left);
                },
                .NOT => {
                    switch (self.peekAfter()) {
                        .NULL => {
                            self.advance();
                            self.advance();
                            left = try self.unary(.not_null, left);
                        },
                        .IN, .LIKE, .GLOB, .BETWEEN, .MATCH, .REGEXP => {
                            self.advance();
                            left = try self.predicate(left, true);
                        },
                        else => return left,
                    }
                },
                .IN, .LIKE, .GLOB, .BETWEEN, .MATCH, .REGEXP => left = try self.predicate(left, false),
                else => return left,
            }
        }
    }

    fn isExpression(self: *Parser, left: *Expr) Error!*Expr {
        self.advance();
        var is_negated = self.accept(.NOT);
        if (self.accept(.DISTINCT)) {
            try self.expect(.FROM);
            is_negated = !is_negated;
        }
        const right = try self.relationalExpression();
        if (right.* == .literal and right.literal == .null) return self.unary(if (is_negated) .not_null else .is_null, left);
        if (truthOf(right)) |expected| {
            const truth = try self.unary(.not, try self.unary(.not, left));
            return self.binary(if (is_negated) .is_not else .is, truth, try self.create(.{ .literal = .{ .int = expected } }));
        }
        return self.binary(if (is_negated) .is_not else .is, left, right);
    }

    /// TRUE なら 1、FALSE なら 0
    fn truthOf(expr: *const Expr) ?i64 {
        var bare = expr;
        while (bare.* == .collate) bare = bare.collate.operand;
        if (bare.* != .name or bare.name.table != null or bare.name.is_quoted) return null;
        if (std.ascii.eqlIgnoreCase(bare.name.column, "true")) return 1;
        return if (std.ascii.eqlIgnoreCase(bare.name.column, "false")) 0 else null;
    }

    fn predicate(self: *Parser, left: *Expr, is_negated: bool) Error!*Expr {
        const operator = self.token.tag;
        const operator_text = self.text();
        self.advance();
        const result = switch (operator) {
            .IN => return self.inExpression(left, is_negated),
            .BETWEEN => between: {
                const low = try self.relationalExpression();
                try self.expect(.AND);
                const high = try self.relationalExpression();
                const lower = try self.binary(.greater_equal, left, low);
                const upper = try self.binary(.less_equal, left, high);
                break :between try self.binary(.@"and", lower, upper);
            },
            else => like: {
                const pattern = try self.relationalExpression();
                var args: std.ArrayList(*Expr) = .empty;
                try args.appendSlice(self.arena, &.{ pattern, left });
                if (self.accept(.ESCAPE)) try args.append(self.arena, try self.relationalExpression());
                break :like try self.create(.{ .call = .{ .name = operator_text, .args = args.items } });
            },
        };
        return if (is_negated) self.unary(.not, result) else result;
    }

    fn inExpression(self: *Parser, left: *Expr, is_negated: bool) Error!*Expr {
        if (!self.at(.left_paren)) {
            const table = try self.tableName(.source);
            const subquery = try self.subqueryOf(try self.selectAllFrom(table));
            return self.create(.{ .in_select = .{ .operand = left, .subquery = subquery, .is_negated = is_negated } });
        }
        self.advance();
        if (self.atSelect()) {
            const subquery = try self.subqueryOf(try self.select());
            try self.expect(.right_paren);
            return self.create(.{ .in_select = .{ .operand = left, .subquery = subquery, .is_negated = is_negated } });
        }
        const list: []*Expr = if (self.at(.right_paren)) &.{} else try self.expressionList();
        try self.expect(.right_paren);
        if (list.len == 1 and list[0].* == .scalar_select)
            return self.create(.{ .in_select = .{ .operand = left, .subquery = list[0].scalar_select, .is_negated = is_negated } });
        return self.create(.{ .in_list = .{ .operand = left, .list = list, .is_negated = is_negated } });
    }

    fn selectAllFrom(self: *Parser, table: []const u8) Error!*ast.Select {
        const columns = try self.arena.dupe(ast.ResultColumn, &.{.{ .expr = try self.create(.{ .literal = .null }), .star = .all }});
        const from = try self.arena.dupe(ast.FromItem, &.{.{ .name = table }});
        const node = try self.arena.create(ast.Select);
        node.* = .{ .cores = try self.arena.dupe(ast.SelectCore, &.{.{ .columns = columns, .from = from }}) };
        return node;
    }

    fn subqueryOf(self: *Parser, node: *ast.Select) Error!*ast.Subquery {
        const subquery = try self.arena.create(ast.Subquery);
        subquery.* = .{ .select = node };
        return subquery;
    }

    fn relationalExpression(self: *Parser) Error!*Expr {
        var left = try self.bitwiseExpression();
        while (true) {
            const op: ast.BinaryOp = switch (self.token.tag) {
                .less => .less,
                .less_equal => .less_equal,
                .greater => .greater,
                .greater_equal => .greater_equal,
                else => return left,
            };
            self.advance();
            left = try self.binary(op, left, try self.bitwiseExpression());
        }
    }

    fn bitwiseExpression(self: *Parser) Error!*Expr {
        var left = try self.additiveExpression();
        while (true) {
            const op: ast.BinaryOp = switch (self.token.tag) {
                .ampersand => .bit_and,
                .pipe => .bit_or,
                .shift_left => .shift_left,
                .shift_right => .shift_right,
                else => return left,
            };
            self.advance();
            left = try self.binary(op, left, try self.additiveExpression());
        }
    }

    fn additiveExpression(self: *Parser) Error!*Expr {
        var left = try self.multiplicativeExpression();
        while (true) {
            const op: ast.BinaryOp = switch (self.token.tag) {
                .plus => .add,
                .minus => .subtract,
                else => return left,
            };
            self.advance();
            left = try self.binary(op, left, try self.multiplicativeExpression());
        }
    }

    fn multiplicativeExpression(self: *Parser) Error!*Expr {
        var left = try self.concatExpression();
        while (true) {
            const op: ast.BinaryOp = switch (self.token.tag) {
                .star => .multiply,
                .slash => .divide,
                .percent => .remainder,
                else => return left,
            };
            self.advance();
            left = try self.binary(op, left, try self.concatExpression());
        }
    }

    fn concatExpression(self: *Parser) Error!*Expr {
        var left = try self.collateExpression();
        while (true) {
            switch (self.token.tag) {
                .concat => {
                    self.advance();
                    left = try self.binary(.concat, left, try self.collateExpression());
                },
                .arrow, .double_arrow => {
                    const function = self.text();
                    self.advance();
                    const args = try self.arena.dupe(*Expr, &.{ left, try self.collateExpression() });
                    left = try self.create(.{ .call = .{ .name = function, .args = args } });
                },
                else => return left,
            }
        }
    }

    fn collateExpression(self: *Parser) Error!*Expr {
        var operand = try self.unaryExpression();
        while (self.accept(.COLLATE)) operand = try self.create(.{ .collate = .{ .operand = operand, .collation = try self.collationName() } });
        return operand;
    }

    fn collationName(self: *Parser) Error!value_module.Collation {
        const collation = try self.name();
        return value_module.Collation.parse(collation) orelse self.fail("no such collation sequence: {s}", .{collation});
    }

    fn unaryExpression(self: *Parser) Error!*Expr {
        const op: ast.UnaryOp = switch (self.token.tag) {
            .minus => .negate,
            .plus => .plus,
            .tilde => .bit_not,
            else => return self.primary(),
        };
        self.advance();
        if (op == .negate and (self.at(.integer) or self.at(.float))) {
            const digits = try std.mem.replaceOwned(u8, self.arena, self.text(), "_", "");
            if (std.mem.eql(u8, digits, "9223372036854775808")) {
                self.advance();
                return self.create(.{ .literal = .{ .int = std.math.minInt(i64) } });
            }
            const operand = try self.primary();
            return self.create(.{ .literal = switch (operand.literal) {
                .int => |int| if (int == std.math.minInt(i64)) .{ .real = 9223372036854775808.0 } else .{ .int = -int },
                .real => |real| .{ .real = -real },
                else => .null,
            } });
        }
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_expression_depth) return self.fail("Expression tree is too large (maximum depth {d})", .{max_expression_depth});
        return self.unary(op, try self.unaryExpression());
    }

    fn primary(self: *Parser) Error!*Expr {
        const raw = self.text();
        switch (self.token.tag) {
            .integer, .float => |tag| {
                self.advance();
                const digits = try std.mem.replaceOwned(u8, self.arena, raw, "_", "");
                return self.create(.{ .literal = if (tag == .integer) try self.integerLiteral(digits) else .{ .real = decimal.parse(digits) } });
            },
            .string => {
                self.advance();
                return self.create(.{ .literal = .{ .text = try self.unquote(raw) } });
            },
            .blob => {
                self.advance();
                const digits = raw[2 .. raw.len - 1];
                const bytes = try self.arena.alloc(u8, digits.len / 2);
                _ = std.fmt.hexToBytes(bytes, digits) catch unreachable;
                return self.create(.{ .literal = .{ .blob = bytes } });
            },
            .NULL => {
                self.advance();
                return self.create(.{ .literal = .null });
            },
            .parameter => return self.parameter(),
            .left_paren => return self.parenthesized(),
            .CASE => return self.caseExpression(),
            .CAST => if (self.peekAfter() == .left_paren) return self.castExpression(),
            .RAISE => if (self.peekAfter() == .left_paren) return self.raiseExpression(),
            .EXISTS => return self.existsExpression(false),
            .NOT => {
                self.advance();
                return self.existsExpression(true);
            },
            .CURRENT_DATE, .CURRENT_TIME, .CURRENT_TIMESTAMP => {
                self.advance();
                return self.create(.{ .call = .{ .name = raw, .args = &.{} } });
            },
            else => {},
        }
        if (!self.atName()) return self.syntaxError();
        const is_quoted = self.at(.quoted_identifier);
        const first = try self.name();
        if (self.at(.left_paren) and !is_quoted) return self.callExpression(first);
        if (!self.at(.dot)) return self.create(.{ .name = .{ .table = null, .column = first, .is_quoted = is_quoted } });
        // `t.c` か `main.t.c` かは次の名前まで分からないので、両方の位置を覚えておく
        const first_mention: TableMention = .{ .start = self.name_start, .end = self.previous_end, .kind = .qualifier };
        self.advance();
        const second = try self.name();
        if (!self.at(.dot)) {
            if (self.mentions) |mentions| try mentions.append(self.arena, first_mention);
            return self.create(.{ .name = .{ .table = first, .column = second, .is_quoted = false } });
        }
        try self.mention(.qualifier);
        try self.qualified.append(self.arena, .{ .name = second.ptr, .schema = first });
        self.advance();
        return self.create(.{ .name = .{ .table = second, .column = try self.name(), .is_quoted = false } });
    }

    fn integerLiteral(self: *Parser, digits: []const u8) Error!Value {
        if (digits.len > 2 and (digits[1] == 'x' or digits[1] == 'X')) {
            const bits = std.fmt.parseInt(u64, digits[2..], 16) catch return self.fail("hex literal too big: {s}", .{digits});
            return .{ .int = @bitCast(bits) };
        }
        if (std.fmt.parseInt(i64, digits, 10)) |int| return .{ .int = int } else |_| {}
        return .{ .real = decimal.parse(digits) };
    }

    fn parameter(self: *Parser) Error!*Expr {
        const raw = self.text();
        self.advance();
        const index = index: {
            if (raw.len == 1) break :index self.parameters.count +| 1;
            if (raw[0] == '?') {
                const number = std.fmt.parseInt(u16, raw[1..], 10) catch 0;
                if (number == 0 or number > 32766) return self.fail("variable number must be between ?1 and ?32766", .{});
                break :index number;
            }
            if (self.parameters.find(raw)) |known| break :index known;
            const added = self.parameters.count +| 1;
            try self.parameters.names.append(self.arena, .{ .name = raw, .index = added });
            break :index added;
        };
        if (index > 32766) return self.fail("too many SQL variables", .{});
        self.parameters.count = @max(self.parameters.count, index);
        return self.create(.{ .parameter = index });
    }

    fn parenthesized(self: *Parser) Error!*Expr {
        self.advance();
        if (self.atSelect()) {
            const subquery = try self.subqueryOf(try self.select());
            try self.expect(.right_paren);
            return self.create(.{ .scalar_select = subquery });
        }
        const items = try self.expressionList();
        try self.expect(.right_paren);
        return if (items.len == 1) items[0] else self.create(.{ .row = items });
    }

    fn expressionList(self: *Parser) Error![]*Expr {
        var items: std.ArrayList(*Expr) = .empty;
        while (true) {
            try items.append(self.arena, try self.expression());
            if (!self.accept(.comma)) return items.items;
        }
    }

    fn caseExpression(self: *Parser) Error!*Expr {
        self.advance();
        const operand = if (self.at(.WHEN)) null else try self.expression();
        var branches: std.ArrayList(ast.Branch) = .empty;
        while (self.accept(.WHEN)) {
            const when = try self.expression();
            try self.expect(.THEN);
            try branches.append(self.arena, .{ .when = when, .then = try self.expression() });
        }
        if (branches.items.len == 0) return self.syntaxError();
        const otherwise = if (self.accept(.ELSE)) try self.expression() else null;
        try self.expect(.END);
        return self.create(.{ .case = .{ .operand = operand, .branches = branches.items, .otherwise = otherwise } });
    }

    fn castExpression(self: *Parser) Error!*Expr {
        self.advance();
        self.advance();
        const operand = try self.expression();
        try self.expect(.AS);
        const type_name = try self.typeName();
        try self.expect(.right_paren);
        return self.create(.{ .cast = .{ .operand = operand, .affinity = .fromDeclaration(type_name) } });
    }

    fn raiseExpression(self: *Parser) Error!*Expr {
        self.advance();
        self.advance();
        const action: ast.ConflictAction = switch (self.token.tag) {
            .IGNORE => .ignore,
            .ROLLBACK => .rollback,
            .ABORT => .abort,
            .FAIL => .fail,
            else => return self.syntaxError(),
        };
        self.advance();
        var message: ?*Expr = null;
        if (action != .ignore) {
            try self.expect(.comma);
            message = try self.expression();
        }
        try self.expect(.right_paren);
        return self.create(.{ .raise = .{ .action = action, .message = message } });
    }

    fn existsExpression(self: *Parser, is_negated: bool) Error!*Expr {
        try self.expect(.EXISTS);
        try self.expect(.left_paren);
        const subquery = try self.subqueryOf(try self.select());
        try self.expect(.right_paren);
        const node = try self.create(.{ .exists = subquery });
        return if (is_negated) self.unary(.not, node) else node;
    }

    fn callExpression(self: *Parser, function: []const u8) Error!*Expr {
        self.advance();
        var call: ast.Call = .{ .name = function, .args = &.{} };
        if (self.accept(.star)) {
            call.is_star = true;
        } else if (!self.at(.right_paren)) {
            call.is_distinct = self.accept(.DISTINCT);
            if (!call.is_distinct) _ = self.accept(.ALL);
            const args_start = self.token.start;
            if (!self.at(.ORDER)) call.args = try self.expressionList();
            const args_text = self.textSince(args_start);
            if (self.accept(.ORDER)) {
                try self.expect(.BY);
                const terms = try self.orderTerms();
                // SQLite と同じく、引数のない関数の ORDER BY は読み捨てる
                if (call.args.len > 0) call.order_by = terms;
                call.orders_by_argument = call.is_distinct and terms.len == 1 and std.ascii.eqlIgnoreCase(terms[0].text, args_text);
            }
        }
        try self.expect(.right_paren);
        if (self.at(.FILTER) and self.peekAfter() == .left_paren) {
            self.advance();
            self.advance();
            try self.expect(.WHERE);
            call.filter = try self.expression();
            try self.expect(.right_paren);
        }
        call.over = try self.overClause();
        return self.create(.{ .call = call });
    }

    // ---- ウィンドウ ----

    /// 予約語ではないので、文脈によって名前にもなる語か
    fn atWord(self: *const Parser, word: []const u8) bool {
        return self.at(.identifier) and std.ascii.eqlIgnoreCase(self.text(), word);
    }

    fn acceptWord(self: *Parser, word: []const u8) bool {
        const is_found = self.atWord(word);
        if (is_found) self.advance();
        return is_found;
    }

    fn expectWord(self: *Parser, word: []const u8) Error!void {
        if (!self.acceptWord(word)) return self.syntaxError();
    }

    fn overClause(self: *Parser) Error!?*const ast.Window {
        if (!self.atWord("OVER")) return null;
        const saved = self.*;
        self.advance();
        const over = try self.arena.create(ast.Window);
        if (self.at(.left_paren)) {
            over.* = try self.window();
        } else if (self.atName()) {
            over.* = .{ .base = try self.name(), .is_reference = true };
        } else {
            self.* = saved;
            return null;
        }
        return over;
    }

    fn window(self: *Parser) Error!ast.Window {
        var result: ast.Window = .{};
        try self.expect(.left_paren);
        const is_base = self.atName() and !(self.atWord("PARTITION") or self.atWord("ROWS") or self.atWord("RANGE") or self.atWord("GROUPS"));
        if (is_base) result.base = try self.name();
        if (self.acceptWord("PARTITION")) {
            try self.expect(.BY);
            result.partition = try self.expressionList();
        }
        if (self.accept(.ORDER)) {
            try self.expect(.BY);
            result.order_by = try self.orderTerms();
        }
        result.frame = try self.frame();
        try self.expect(.right_paren);
        return result;
    }

    fn frame(self: *Parser) Error!?ast.Frame {
        var result: ast.Frame = .{};
        result.unit = if (self.acceptWord("ROWS")) .rows else if (self.acceptWord("RANGE")) .range else if (self.acceptWord("GROUPS")) .groups else return null;
        if (self.accept(.BETWEEN)) {
            result.start = try self.frameBound("PRECEDING");
            try self.expect(.AND);
            result.end = try self.frameBound("FOLLOWING");
        } else result.start = try self.frameBound("PRECEDING");
        const is_reversed = switch (result.start) {
            .current_row => result.end == .preceding,
            .following => result.end == .preceding or result.end == .current_row,
            else => false,
        };
        if (is_reversed) return self.fail("unsupported frame specification", .{});
        if (!self.acceptWord("EXCLUDE")) return result;
        if (self.accept(.NO)) {
            try self.expectWord("OTHERS");
        } else if (self.acceptWord("CURRENT")) {
            try self.expect(.ROW);
            result.exclusion = .current_row;
        } else if (self.accept(.GROUP)) {
            result.exclusion = .group;
        } else {
            try self.expectWord("TIES");
            result.exclusion = .ties;
        }
        return result;
    }

    fn frameBound(self: *Parser, unbounded_direction: []const u8) Error!ast.Frame.Bound {
        if (self.acceptWord("UNBOUNDED")) {
            try self.expectWord(unbounded_direction);
            return .unbounded;
        }
        if (self.acceptWord("CURRENT")) {
            try self.expect(.ROW);
            return .current_row;
        }
        const distance = try self.expression();
        if (self.acceptWord("PRECEDING")) return .{ .preceding = distance };
        try self.expectWord("FOLLOWING");
        return .{ .following = distance };
    }

    fn atWindowClause(self: *const Parser) bool {
        if (!self.atWord("WINDOW")) return false;
        var ahead = self.*;
        ahead.advance();
        return ahead.atName() and ahead.peekAfter() == .AS;
    }

    fn windowClause(self: *Parser) Error![]const ast.Window {
        if (!self.atWindowClause()) return &.{};
        self.advance();
        var windows: std.ArrayList(ast.Window) = .empty;
        while (true) {
            const window_name = try self.name();
            try self.expect(.AS);
            var definition = try self.window();
            definition.name = window_name;
            try windows.append(self.arena, definition);
            if (!self.accept(.comma)) return windows.items;
        }
    }

    // ---- SELECT ----

    fn atSelect(self: *const Parser) bool {
        return self.at(.SELECT) or self.at(.VALUES) or self.at(.WITH);
    }

    fn withClause(self: *Parser) Error!?*ast.With {
        if (!self.accept(.WITH)) return null;
        // SQLite と同じく、RECURSIVE がなくても自分自身を参照できる
        _ = self.accept(.RECURSIVE);
        var tables: std.ArrayList(ast.CommonTable) = .empty;
        while (true) {
            const table_name = try self.name();
            try self.mention(.common_table);
            for (tables.items) |table| {
                if (std.ascii.eqlIgnoreCase(table.name, table_name)) return self.fail("duplicate WITH table name: {s}", .{table_name});
            }
            const columns: []const []const u8 = if (self.at(.left_paren)) try self.parenthesizedNames() else &.{};
            try self.expect(.AS);
            _ = self.accept(.NOT);
            _ = self.accept(.MATERIALIZED);
            try self.expect(.left_paren);
            const start = self.token.start;
            const first_parameter = self.parameters.count;
            _ = try self.select();
            const body = self.textSince(start);
            try self.expect(.right_paren);
            try tables.append(self.arena, .{
                .name = table_name,
                .columns = columns,
                .text = body,
                .first_parameter = first_parameter,
            });
            if (!self.accept(.comma)) break;
        }
        const with = try self.arena.create(ast.With);
        with.* = .{ .tables = tables.items };
        return with;
    }

    pub fn select(self: *Parser) Error!*ast.Select {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_expression_depth) return self.fail("parser stack overflow", .{});
        const with = try self.withClause();
        return self.selectBody(with);
    }

    fn selectBody(self: *Parser, with: ?*ast.With) Error!*ast.Select {
        var cores: std.ArrayList(ast.SelectCore) = .empty;
        var op: ast.CompoundOp = .none;
        while (true) {
            var core = try self.selectCore();
            core.op = op;
            try cores.append(self.arena, core);
            op = switch (self.token.tag) {
                .UNION => .@"union",
                .INTERSECT => .intersect,
                .EXCEPT => .except,
                else => break,
            };
            self.advance();
            if (op == .@"union" and self.accept(.ALL)) op = .union_all;
        }
        const node = try self.arena.create(ast.Select);
        node.* = .{ .with = with, .cores = cores.items };
        if (self.accept(.ORDER)) {
            try self.expect(.BY);
            node.order_by = try self.orderTerms();
        }
        if (self.accept(.LIMIT)) {
            node.limit = try self.expression();
            if (self.accept(.OFFSET)) {
                node.offset = try self.expression();
            } else if (self.accept(.comma)) {
                node.offset = node.limit;
                node.limit = try self.expression();
            }
        }
        if (self.at(.UNION) or self.at(.INTERSECT) or self.at(.EXCEPT)) {
            const clause = if (node.order_by.len > 0) "ORDER BY" else if (node.limit != null) "LIMIT" else return node;
            const suffix = if (self.at(.UNION) and self.peekAfter() == .ALL) " ALL" else "";
            return self.fail("{s} clause should come after {s}{s} not before", .{ clause, @tagName(self.token.tag), suffix });
        }
        return node;
    }

    fn orderTerms(self: *Parser) Error![]ast.OrderTerm {
        var terms: std.ArrayList(ast.OrderTerm) = .empty;
        while (true) {
            const start = self.token.start;
            var term: ast.OrderTerm = .{ .expr = try self.expression() };
            term.text = self.textSince(start);
            if (self.accept(.DESC)) term.is_descending = true else _ = self.accept(.ASC);
            if (self.accept(.NULLS)) {
                if (self.accept(.FIRST)) {
                    term.nulls = .first;
                } else {
                    try self.expect(.LAST);
                    term.nulls = .last;
                }
            }
            try terms.append(self.arena, term);
            if (!self.accept(.comma)) return terms.items;
        }
    }

    /// キーの列の向きを読み、降順なら true。キーには NULLS FIRST / LAST を指定できない
    fn keyDirection(self: *Parser) Error!bool {
        const is_descending = self.accept(.DESC);
        if (!is_descending) _ = self.accept(.ASC);
        if (self.accept(.NULLS)) return self.fail("unsupported use of NULLS {s}", .{if (self.at(.FIRST)) "FIRST" else "LAST"});
        return is_descending;
    }

    fn selectCore(self: *Parser) Error!ast.SelectCore {
        if (self.accept(.VALUES)) return .{ .values = try self.valueRows() };
        try self.expect(.SELECT);
        var core: ast.SelectCore = .{};
        core.is_distinct = self.accept(.DISTINCT);
        if (!core.is_distinct) _ = self.accept(.ALL);
        core.columns = try self.resultColumns();
        if (self.accept(.FROM)) core.from = try self.fromClause();
        if (self.accept(.WHERE)) core.where = try self.expression();
        if (self.accept(.GROUP)) {
            try self.expect(.BY);
            core.group_by = try self.expressionList();
        }
        if (self.accept(.HAVING)) core.having = try self.expression();
        core.windows = try self.windowClause();
        return core;
    }

    fn valueRows(self: *Parser) Error![]const []*Expr {
        var rows: std.ArrayList([]*Expr) = .empty;
        while (true) {
            try self.expect(.left_paren);
            const row = try self.expressionList();
            try self.expect(.right_paren);
            if (rows.items.len > 0 and rows.items[0].len != row.len)
                return self.fail("all VALUES must have the same number of terms", .{});
            try rows.append(self.arena, row);
            if (!self.accept(.comma)) return rows.items;
        }
    }

    fn resultColumns(self: *Parser) Error![]ast.ResultColumn {
        var columns: std.ArrayList(ast.ResultColumn) = .empty;
        while (true) {
            try columns.append(self.arena, try self.resultColumn());
            if (!self.accept(.comma)) return columns.items;
        }
    }

    fn resultColumn(self: *Parser) Error!ast.ResultColumn {
        const start = self.token.start;
        if (self.accept(.star)) return .{ .expr = try self.create(.{ .literal = .null }), .star = .all };
        if (self.atName() and self.peekAfter() == .dot) {
            const saved = self.*;
            const table = try self.name();
            const table_mention: TableMention = .{ .start = self.name_start, .end = self.previous_end, .kind = .qualifier };
            self.advance();
            if (self.at(.star)) if (self.mentions) |mentions| try mentions.append(self.arena, table_mention);
            if (self.accept(.star)) return .{ .expr = try self.create(.{ .literal = .null }), .star = .table, .star_table = table };
            self.* = saved;
        }
        const first_parameter = self.parameters.count;
        const expr = try self.expression();
        const expr_text = self.textSince(start);
        return .{ .expr = expr, .text = expr_text, .first_parameter = first_parameter, .alias = try self.optionalAlias() };
    }

    fn optionalAlias(self: *Parser) Error!?[]const u8 {
        if (self.accept(.AS)) return try self.name();
        if (self.token.tag.isJoinKeyword() or !self.atName() or self.atWindowClause()) return null;
        return try self.name();
    }

    fn fromClause(self: *Parser) Error![]ast.FromItem {
        var items: std.ArrayList(ast.FromItem) = .empty;
        var item = try self.fromItem();
        try self.flatten(&items, &item);
        while (true) {
            const condition = self.token.tag;
            if (self.accept(.ON)) {
                item.on = try self.expression();
            } else if (self.accept(.USING)) {
                item.using = try self.parenthesizedNames();
            }
            if (condition == .ON or condition == .USING) {
                // SQLite と同じく、条件が 2 つ続く構文エラーを先に報告する
                if (self.at(.ON) or self.at(.USING)) return self.syntaxError();
                if (items.items.len == 0) return self.fail("a JOIN clause is required before {s}", .{@tagName(condition)});
                if (item.is_natural) return self.fail("a NATURAL join may not have an ON or USING clause", .{});
            }
            try items.append(self.arena, item);
            const join = try self.joinOperator() orelse return items.items;
            item = try self.fromItem();
            item.join = join.kind;
            item.is_natural = join.is_natural;
            if (!self.at(.USING)) try self.flatten(&items, &item);
        }
    }

    /// 括弧で囲んだ結合を、外側からも表の名前で参照できるように展開する。意味が変わる場合は副問い合わせのままにする
    fn flatten(self: *Parser, items: *std.ArrayList(ast.FromItem), item: *ast.FromItem) Error!void {
        if (!item.is_group or item.alias != null or item.join.isOuter() or item.is_natural) return;
        const nested = item.select.?.cores[0].from;
        const last = &nested[nested.len - 1];
        if (items.items.len > 0) {
            for (nested) |inner| if (inner.join.isOuter() or inner.is_natural or inner.using.len > 0) return;
        }
        if (items.items.len == 0 and (self.at(.ON) or self.at(.USING))) return;
        nested[0].join = item.join;
        try items.appendSlice(self.arena, nested[0 .. nested.len - 1]);
        const inner_on = last.on;
        item.* = last.*;
        if (inner_on) |condition| if (self.accept(.ON)) {
            item.on = try self.binary(.@"and", condition, try self.expression());
        };
    }

    const Join = struct { kind: ast.JoinKind = .inner, is_natural: bool = false };

    fn joinOperator(self: *Parser) Error!?Join {
        if (self.accept(.comma)) return .{};
        var join: Join = .{};
        const start = self.token.start;
        var word_count: usize = 0;
        var is_inner = false;
        var is_outer = false;
        var is_unknown = false;
        // SQLite と同じく、種類は 3 語まで。2 語目からは知らない語も種類の一部として読み、まとめてエラーにする
        while (word_count < 3 and (self.token.tag.isJoinKeyword() or (word_count > 0 and self.at(.identifier)))) : (word_count += 1) {
            switch (self.token.tag) {
                .NATURAL => join.is_natural = true,
                .LEFT => join.kind = if (join.kind.keepsRight()) .full else .left,
                .RIGHT => join.kind = if (join.kind.keepsLeft()) .full else .right,
                .FULL => join.kind = .full,
                .CROSS => join.kind = .cross,
                .INNER => is_inner = true,
                .OUTER => is_outer = true,
                else => is_unknown = true,
            }
            self.advance();
        }
        if (!self.at(.JOIN)) return if (word_count > 0) self.syntaxError() else null;
        const has_side = join.kind != .inner and join.kind != .cross;
        if (is_unknown or (is_inner and (is_outer or has_side)) or (is_outer and !has_side))
            return self.fail("unknown join type: {s}", .{self.textSince(start)});
        self.advance();
        return join;
    }

    fn fromItem(self: *Parser) Error!ast.FromItem {
        var item: ast.FromItem = .{};
        if (self.accept(.left_paren)) {
            if (self.atSelect()) {
                item.select = try self.select();
            } else {
                // 括弧で囲んだ結合は、全ての列を返す副問い合わせとして扱う
                const from = try self.fromClause();
                if (from.len == 1) {
                    try self.expect(.right_paren);
                    item = from[0];
                    if (try self.optionalAlias()) |alias| {
                        item.alias = alias;
                        try self.mention(.alias);
                    }
                    return item;
                }
                item.select = try self.selectAllFrom("");
                item.select.?.cores[0].from = from;
                item.select.?.cores[0].is_group = true;
                item.is_group = true;
            }
            try self.expect(.right_paren);
        } else {
            item.is_qualified = self.peekAfter() == .dot;
            item.name = try self.tableName(.source);
            if (self.accept(.left_paren)) {
                item.args = if (self.at(.right_paren)) &.{} else try self.expressionList();
                try self.expect(.right_paren);
            }
        }
        const suffix = try self.optionalAliasOrIndexHint();
        item.alias = suffix.alias;
        item.indexed_by = suffix.indexed_by;
        return item;
    }

    const AliasAndHint = struct { alias: ?[]const u8, indexed_by: ?[]const u8 = null };

    fn optionalAliasOrIndexHint(self: *Parser) Error!AliasAndHint {
        const is_hint = self.at(.INDEXED) and self.peekAfter() == .BY;
        var result: AliasAndHint = .{ .alias = if (is_hint) null else try self.optionalAlias() };
        if (result.alias != null) try self.mention(.alias);
        if (self.at(.INDEXED) and self.peekAfter() == .BY) {
            self.advance();
            self.advance();
            result.indexed_by = try self.name();
        } else if (self.at(.NOT) and self.peekAfter() == .INDEXED) {
            self.advance();
            self.advance();
        }
        return result;
    }

    // ---- 変更文 ----

    fn conflictAction(self: *Parser) Error!ast.ConflictAction {
        const action: ast.ConflictAction = switch (self.token.tag) {
            .ABORT => .abort,
            .ROLLBACK => .rollback,
            .FAIL => .fail,
            .IGNORE => .ignore,
            .REPLACE => .replace,
            else => return self.syntaxError(),
        };
        self.advance();
        return action;
    }

    fn orConflict(self: *Parser) Error!?ast.ConflictAction {
        return if (self.accept(.OR)) try self.conflictAction() else null;
    }

    fn onConflict(self: *Parser) Error!?ast.ConflictAction {
        if (!self.accept(.ON)) return null;
        try self.expect(.CONFLICT);
        return try self.conflictAction();
    }

    fn insert(self: *Parser, with: ?*ast.With) Error!ast.Statement {
        const is_replace = self.at(.REPLACE);
        self.advance();
        const on_conflict = if (is_replace) .replace else try self.orConflict();
        try self.expect(.INTO);
        const table = try self.tableName(.target);
        const alias = if (self.accept(.AS)) try self.name() else null;
        if (alias != null) try self.mention(.alias);
        const columns: []const []const u8 = if (self.at(.left_paren)) try self.parenthesizedNames() else &.{};
        var source: ?*ast.Select = null;
        if (self.accept(.DEFAULT)) {
            try self.expect(.VALUES);
        } else {
            if (!self.atSelect()) return self.syntaxError();
            source = try self.select();
        }
        return .{ .insert = .{
            .with = with,
            .table = table,
            .alias = alias,
            .columns = columns,
            .select = source,
            .on_conflict = on_conflict,
            .upserts = try self.upsertClauses(),
            .returning = try self.returningClause(),
        } };
    }

    fn upsertClauses(self: *Parser) Error![]ast.Upsert {
        var clauses: std.ArrayList(ast.Upsert) = .empty;
        while (self.accept(.ON)) {
            try self.expect(.CONFLICT);
            var upsert: ast.Upsert = .{ .target = &.{}, .target_where = null, .assignments = null, .where = null };
            if (self.accept(.left_paren)) {
                upsert.target = try self.orderTerms();
                for (upsert.target) |term| switch (term.nulls) {
                    .default => {},
                    .first => return self.fail("unsupported use of NULLS FIRST", .{}),
                    .last => return self.fail("unsupported use of NULLS LAST", .{}),
                };
                try self.expect(.right_paren);
                if (self.accept(.WHERE)) upsert.target_where = try self.expression();
            }
            try self.expect(.DO);
            if (!self.accept(.NOTHING)) {
                try self.expect(.UPDATE);
                try self.expect(.SET);
                upsert.assignments = try self.assignmentList();
                if (self.accept(.WHERE)) upsert.where = try self.expression();
            }
            try clauses.append(self.arena, upsert);
        }
        return clauses.items;
    }

    /// SQLite と同じく、トリガーの中の UPDATE と DELETE の RETURNING は構文エラーにする。INSERT は別の文言で拒否する
    fn returningOutsideTrigger(self: *Parser) Error![]ast.ResultColumn {
        if (self.is_in_trigger and self.at(.RETURNING)) return self.syntaxError();
        return self.returningClause();
    }

    fn returningClause(self: *Parser) Error![]ast.ResultColumn {
        return if (self.accept(.RETURNING)) self.resultColumns() else &.{};
    }

    fn assignmentList(self: *Parser) Error![]ast.Assignment {
        var items: std.ArrayList(ast.Assignment) = .empty;
        while (true) {
            const columns = if (self.at(.left_paren)) try self.parenthesizedNames() else try self.arena.dupe([]const u8, &.{try self.name()});
            try self.expect(.equal);
            try items.append(self.arena, .{ .columns = columns, .expr = try self.expression() });
            if (!self.accept(.comma)) return items.items;
        }
    }

    fn update(self: *Parser, with: ?*ast.With) Error!ast.Statement {
        self.advance();
        const on_conflict = try self.orConflict();
        const table = try self.tableName(.target);
        const suffix: AliasAndHint = if (self.at(.SET)) .{ .alias = null } else try self.optionalAliasOrIndexHint();
        try self.expect(.SET);
        const assignments = try self.assignmentList();
        return .{ .update = .{
            .with = with,
            .table = table,
            .alias = suffix.alias,
            .indexed_by = suffix.indexed_by,
            .assignments = assignments,
            .from = if (self.accept(.FROM)) try self.fromClause() else &.{},
            .where = if (self.accept(.WHERE)) try self.expression() else null,
            .on_conflict = on_conflict,
            .returning = try self.returningOutsideTrigger(),
        } };
    }

    fn delete(self: *Parser, with: ?*ast.With) Error!ast.Statement {
        self.advance();
        try self.expect(.FROM);
        const table = try self.tableName(.target);
        const suffix = try self.optionalAliasOrIndexHint();
        return .{ .delete = .{
            .with = with,
            .table = table,
            .alias = suffix.alias,
            .indexed_by = suffix.indexed_by,
            .where = if (self.accept(.WHERE)) try self.expression() else null,
            .returning = try self.returningOutsideTrigger(),
        } };
    }

    // ---- 定義文 ----

    fn ifNotExists(self: *Parser) Error!bool {
        if (!self.accept(.IF)) return false;
        try self.expect(.NOT);
        try self.expect(.EXISTS);
        return true;
    }

    fn createStatement(self: *Parser) Error!ast.Statement {
        self.advance();
        if (self.accept(.TEMP) or self.accept(.TEMPORARY)) return self.fail("temporary objects are not supported", .{});
        switch (self.token.tag) {
            .TABLE => {
                self.advance();
                return .{ .create_table = try self.createTable() };
            },
            .UNIQUE, .INDEX => {
                const is_unique = self.accept(.UNIQUE);
                try self.expect(.INDEX);
                return .{ .create_index = try self.createIndex(is_unique) };
            },
            .VIEW => {
                self.advance();
                return .{ .create_view = try self.createView() };
            },
            .TRIGGER => {
                self.advance();
                return .{ .create_trigger = try self.createTrigger() };
            },
            .VIRTUAL => return self.fail("virtual tables are not supported", .{}),
            else => return self.syntaxError(),
        }
    }

    const TableBuilder = struct {
        columns: std.ArrayList(ast.ColumnDef) = .empty,
        uniques: std.ArrayList(ast.UniqueConstraint) = .empty,
        checks: std.ArrayList(ast.CheckConstraint) = .empty,
        foreign_keys: std.ArrayList(ast.ForeignKey) = .empty,
        is_autoincrement: bool = false,
        has_primary_key: bool = false,
    };

    /// SQLite と同じく、IF NOT EXISTS とスキーマ名を除いた定義を保存する
    fn definitionText(self: *Parser, prefix: []const u8, name_start: u32) Error![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ prefix, self.textSince(name_start) });
    }

    fn createTable(self: *Parser) Error!ast.CreateTable {
        const if_not_exists = try self.ifNotExists();
        const table_name = try self.newName();
        try self.mention(.target);
        const name_start = self.name_start;
        var table: ast.CreateTable = .{
            .name = table_name,
            .if_not_exists = if_not_exists,
            .columns = &.{},
            .uniques = &.{},
            .checks = &.{},
            .foreign_keys = &.{},
            .is_autoincrement = false,
            .is_without_rowid = false,
            .is_strict = false,
            .as_select = null,
            .text = "",
        };
        if (self.accept(.AS)) {
            const start = self.token.start;
            table.as_select = try self.select();
            table.as_select_text = self.textSince(start);
            return table;
        }
        try self.expect(.left_paren);
        var builder: TableBuilder = .{};
        while (true) {
            if (builder.columns.items.len > 0 and self.atTableConstraint()) break;
            try self.columnDef(&builder, table_name);
            if (!self.accept(.comma)) break;
        }
        while (!self.at(.right_paren)) {
            try self.tableConstraint(&builder, table_name);
            _ = self.accept(.comma);
        }
        try self.expect(.right_paren);
        while (self.atName()) {
            if (self.accept(.WITHOUT)) {
                const option = try self.name();
                if (!std.ascii.eqlIgnoreCase(option, "rowid")) return self.fail("unknown table option: {s}", .{option});
                table.is_without_rowid = true;
            } else {
                const option = try self.name();
                if (!std.ascii.eqlIgnoreCase(option, "strict")) return self.fail("unknown table option: {s}", .{option});
                table.is_strict = true;
            }
            if (!self.accept(.comma)) break;
        }
        table.columns = builder.columns.items;
        table.columns_end = table.columns[table.columns.len - 1].end;
        table.uniques = builder.uniques.items;
        table.checks = builder.checks.items;
        table.foreign_keys = builder.foreign_keys.items;
        table.is_autoincrement = builder.is_autoincrement;
        table.text = try self.definitionText("CREATE TABLE ", name_start);
        return table;
    }

    fn atTableConstraint(self: *const Parser) bool {
        return switch (self.token.tag) {
            .CONSTRAINT, .PRIMARY, .UNIQUE, .CHECK, .FOREIGN => true,
            else => false,
        };
    }

    fn typeName(self: *Parser) Error![]const u8 {
        const start = self.token.start;
        self.previous_end = start;
        while ((self.atName() and !self.token.tag.isJoinKeyword()) and !self.at(.GENERATED)) self.advance();
        if (self.previous_end == start) return "";
        if (self.accept(.left_paren)) {
            while (!self.at(.right_paren)) {
                if (self.at(.end)) return self.syntaxError();
                self.advance();
            }
            self.advance();
        }
        return self.textSince(start);
    }

    fn columnDef(self: *Parser, builder: *TableBuilder, table_name: []const u8) Error!void {
        const start = self.token.start;
        const column_name = try self.name();
        for (builder.columns.items) |existing| {
            if (std.ascii.eqlIgnoreCase(existing.name, column_name)) return self.fail("duplicate column name: {s}", .{column_name});
        }
        var column: ast.ColumnDef = .{ .name = column_name, .type_name = try self.typeName(), .start = start };
        var constraint_name: ?[]const u8 = null;
        while (true) {
            switch (self.token.tag) {
                .CONSTRAINT => {
                    self.advance();
                    constraint_name = try self.name();
                    continue;
                },
                .PRIMARY => {
                    self.advance();
                    try self.expect(.KEY);
                    if (builder.has_primary_key) return self.fail("table \"{s}\" has more than one primary key", .{table_name});
                    builder.has_primary_key = true;
                    const is_descending = try self.keyDirection();
                    const conflict = try self.onConflict();
                    if (self.accept(.AUTOINCREMENT)) {
                        if (!std.ascii.eqlIgnoreCase(column.type_name, "INTEGER"))
                            return self.fail("AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY", .{});
                        builder.is_autoincrement = true;
                    }
                    const key = try self.arena.dupe(ast.KeyColumn, &.{.{ .name = column_name, .is_descending = is_descending }});
                    try builder.uniques.append(self.arena, .{ .columns = key, .is_primary = true, .is_column_constraint = true, .conflict = conflict });
                },
                .UNIQUE => {
                    self.advance();
                    const key = try self.arena.dupe(ast.KeyColumn, &.{.{ .name = column_name }});
                    try builder.uniques.append(self.arena, .{ .columns = key, .is_primary = false, .is_column_constraint = true, .conflict = try self.onConflict() });
                },
                // SQLite と同じく、列制約として書いた DEFERRABLE は、表の直前の外部キーに付く
                .DEFERRABLE => try self.deferLastForeignKey(builder),
                .NOT => if (self.peekAfter() == .DEFERRABLE) try self.deferLastForeignKey(builder) else {
                    self.advance();
                    try self.expect(.NULL);
                    column.is_not_null = true;
                    column.not_null_conflict = try self.onConflict();
                },
                .NULL => {
                    self.advance();
                    _ = try self.onConflict();
                },
                .DEFAULT => column.default_text = try self.defaultValue(),
                .COLLATE => {
                    self.advance();
                    column.collation = try self.collationName();
                },
                .CHECK => {
                    var check = try self.checkConstraint(constraint_name);
                    check.column = column_name;
                    try builder.checks.append(self.arena, check);
                },
                .REFERENCES => {
                    const columns = try self.arena.dupe([]const u8, &.{column_name});
                    const key = try self.references(columns);
                    if (key.parent_columns.len > 1)
                        return self.fail("foreign key on {s} should reference only one column of table {s}", .{ column_name, key.parent });
                    try builder.foreign_keys.append(self.arena, key);
                },
                .GENERATED, .AS => column.generated = try self.generatedValue(column_name),
                else => break,
            }
            constraint_name = null;
        }
        if (column.generated != null and column.default_text != null) return self.fail("cannot use DEFAULT on a generated column", .{});
        column.end = self.previous_end;
        try builder.columns.append(self.arena, column);
    }

    fn defaultValue(self: *Parser) Error![]const u8 {
        self.advance();
        const start = self.token.start;
        if (self.at(.left_paren)) _ = try self.primary() else if (self.atName() and !self.at(.string)) {
            // DEFAULT の裸の識別子は文字列として扱う
            switch (self.token.tag) {
                .CURRENT_DATE, .CURRENT_TIME, .CURRENT_TIMESTAMP => self.advance(),
                else => {
                    const is_quoted = self.at(.quoted_identifier);
                    const word = try self.name();
                    const is_boolean = std.ascii.eqlIgnoreCase(word, "true") or std.ascii.eqlIgnoreCase(word, "false");
                    if (is_boolean and !is_quoted) return word;
                    return std.fmt.allocPrint(self.arena, "'{s}'", .{word});
                },
            }
        } else _ = try self.unaryExpression();
        return self.textSince(start);
    }

    fn generatedValue(self: *Parser, column_name: []const u8) Error!ast.Generated {
        if (self.accept(.GENERATED)) try self.expect(.ALWAYS);
        try self.expect(.AS);
        const body = try self.parenthesizedText();
        const is_stored = self.acceptWord("stored");
        if (!is_stored and !self.accept(.VIRTUAL) and self.at(.identifier))
            return self.fail("error in generated column \"{s}\"", .{column_name});
        return .{ .text = body, .is_stored = is_stored };
    }

    fn parenthesizedText(self: *Parser) Error![]const u8 {
        try self.expect(.left_paren);
        const start = self.token.start;
        _ = try self.expression();
        const body = self.textSince(start);
        try self.expect(.right_paren);
        return body;
    }

    fn checkConstraint(self: *Parser, constraint_name: ?[]const u8) Error!ast.CheckConstraint {
        self.advance();
        const body = try self.parenthesizedText();
        _ = try self.onConflict();
        return .{ .name = constraint_name orelse body, .text = body, .is_named = constraint_name != null };
    }

    fn references(self: *Parser, columns: []const []const u8) Error!ast.ForeignKey {
        self.advance();
        var key: ast.ForeignKey = .{ .columns = columns, .parent = try self.name(), .parent_columns = &.{} };
        try self.mention(.parent);
        if (self.at(.left_paren)) key.parent_columns = try self.parenthesizedNames();
        while (true) {
            if (self.accept(.ON)) {
                const is_delete = self.accept(.DELETE);
                if (!is_delete) try self.expect(.UPDATE);
                const action = try self.foreignKeyAction();
                if (is_delete) key.on_delete = action else key.on_update = action;
            } else if (self.accept(.MATCH)) {
                _ = try self.name();
            } else break;
        }
        if (try self.deferClause()) |is_deferred| key.is_deferred = is_deferred;
        return key;
    }

    fn deferLastForeignKey(self: *Parser, builder: *TableBuilder) Error!void {
        const is_deferred = try self.deferClause() orelse return;
        const keys = builder.foreign_keys.items;
        if (keys.len > 0) keys[keys.len - 1].is_deferred = is_deferred;
    }

    /// [NOT] DEFERRABLE [INITIALLY DEFERRED | IMMEDIATE] を読み、遅延するなら true。句がなければ null
    fn deferClause(self: *Parser) Error!?bool {
        const is_negated = self.at(.NOT) and self.peekAfter() == .DEFERRABLE;
        if (is_negated) self.advance();
        if (!self.accept(.DEFERRABLE)) return null;
        if (!self.accept(.INITIALLY)) return false;
        const is_deferred = self.accept(.DEFERRED);
        if (!is_deferred) try self.expect(.IMMEDIATE);
        return is_deferred and !is_negated;
    }

    fn foreignKeyAction(self: *Parser) Error!ast.ForeignKeyAction {
        if (self.accept(.CASCADE)) return .cascade;
        if (self.accept(.RESTRICT)) return .restrict;
        if (self.accept(.NO)) {
            try self.expect(.ACTION);
            return .no_action;
        }
        try self.expect(.SET);
        if (self.accept(.NULL)) return .set_null;
        try self.expect(.DEFAULT);
        return .set_default;
    }

    fn tableConstraint(self: *Parser, builder: *TableBuilder, table_name: []const u8) Error!void {
        var constraint_name: ?[]const u8 = null;
        while (self.accept(.CONSTRAINT)) constraint_name = try self.name();
        switch (self.token.tag) {
            // SQLite と同じく、名前だけで本体のない制約を読み捨てる
            .comma, .right_paren => if (constraint_name == null) return self.syntaxError(),
            .PRIMARY, .UNIQUE => {
                const is_primary = self.accept(.PRIMARY);
                if (is_primary) {
                    if (builder.has_primary_key) return self.fail("table \"{s}\" has more than one primary key", .{table_name});
                    builder.has_primary_key = true;
                    try self.expect(.KEY);
                } else self.advance();
                try self.expect(.left_paren);
                var key: std.ArrayList(ast.KeyColumn) = .empty;
                while (true) {
                    var column: ast.KeyColumn = .{ .name = try self.name() };
                    if (self.accept(.COLLATE)) column.collation = try self.collationName();
                    column.is_descending = try self.keyDirection();
                    try key.append(self.arena, column);
                    if (self.accept(.AUTOINCREMENT)) builder.is_autoincrement = true;
                    if (!self.accept(.comma)) break;
                }
                try self.expect(.right_paren);
                try builder.uniques.append(self.arena, .{ .columns = key.items, .is_primary = is_primary, .conflict = try self.onConflict() });
            },
            .CHECK => try builder.checks.append(self.arena, try self.checkConstraint(constraint_name)),
            .FOREIGN => {
                self.advance();
                try self.expect(.KEY);
                const columns = try self.parenthesizedNames();
                if (!self.at(.REFERENCES)) return self.syntaxError();
                const key = try self.references(columns);
                if (key.parent_columns.len != 0 and key.parent_columns.len != columns.len)
                    return self.fail("number of columns in foreign key does not match the number of columns in the referenced table", .{});
                try builder.foreign_keys.append(self.arena, key);
            },
            else => return self.syntaxError(),
        }
    }

    fn createIndex(self: *Parser, is_unique: bool) Error!ast.CreateIndex {
        const if_not_exists = try self.ifNotExists();
        const index_name = try self.newName();
        const name_start = self.name_start;
        try self.expect(.ON);
        const table = try self.name();
        try self.mention(.target);
        try self.expect(.left_paren);
        var columns: std.ArrayList(ast.IndexedExpr) = .empty;
        while (true) {
            const expr_start = self.token.start;
            var expr = try self.expression();
            const expr_text = self.textSince(expr_start);
            var collation: ?value_module.Collation = null;
            while (expr.* == .collate) {
                if (collation == null) collation = expr.collate.collation;
                expr = expr.collate.operand;
            }
            const is_descending = try self.keyDirection();
            try columns.append(self.arena, .{
                .name = switch (expr.*) {
                    .name => |column| if (column.table == null) column.column else null,
                    .literal => |literal| if (literal == .text) literal.text else null,
                    else => null,
                },
                .text = expr_text,
                .collation = collation,
                .is_descending = is_descending,
            });
            if (!self.accept(.comma)) break;
        }
        try self.expect(.right_paren);
        var where_text: ?[]const u8 = null;
        if (self.accept(.WHERE)) {
            const where_start = self.token.start;
            _ = try self.expression();
            where_text = self.textSince(where_start);
        }
        return .{
            .name = index_name,
            .table = table,
            .if_not_exists = if_not_exists,
            .is_unique = is_unique,
            .columns = columns.items,
            .where_text = where_text,
            .text = try self.definitionText(if (is_unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ", name_start),
        };
    }

    fn createView(self: *Parser) Error!ast.CreateView {
        const if_not_exists = try self.ifNotExists();
        const view_name = try self.newName();
        const name_start = self.name_start;
        const columns: []const []const u8 = if (self.at(.left_paren)) try self.parenthesizedNames() else &.{};
        try self.expect(.AS);
        const select_start = self.token.start;
        _ = try self.select();
        try self.expectOnlyMain("view", view_name);
        if (self.parameters.count != 0) return self.fail("parameters are not allowed in views", .{});
        return .{
            .name = view_name,
            .if_not_exists = if_not_exists,
            .columns = columns,
            .select_text = self.textSince(select_start),
            .text = try self.definitionText("CREATE VIEW ", name_start),
        };
    }

    fn createTrigger(self: *Parser) Error!ast.CreateTrigger {
        const if_not_exists = try self.ifNotExists();
        const trigger_name = try self.newName();
        const name_start = self.name_start;
        var timing: ast.TriggerTiming = .before;
        if (self.accept(.AFTER)) {
            timing = .after;
        } else if (self.accept(.INSTEAD)) {
            try self.expect(.OF);
            timing = .instead_of;
        } else _ = self.accept(.BEFORE);
        var update_columns: []const []const u8 = &.{};
        const event: ast.TriggerEvent = switch (self.token.tag) {
            .INSERT => .insert,
            .DELETE => .delete,
            .UPDATE => .update,
            else => return self.syntaxError(),
        };
        self.advance();
        if (event == .update and self.accept(.OF)) update_columns = try self.nameList();
        try self.expect(.ON);
        const table = try self.tableName(.target);
        try self.expectOnlyMain("trigger", trigger_name);
        if (self.accept(.FOR)) {
            try self.expect(.EACH);
            try self.expect(.ROW);
        }
        var when: ?*ast.Expr = null;
        var when_text: ?[]const u8 = null;
        if (self.accept(.WHEN)) {
            const when_start = self.token.start;
            when = try self.expression();
            when_text = self.textSince(when_start);
        }
        try self.expect(.BEGIN);
        const body_start = self.token.start;
        var body: std.ArrayList(ast.Statement) = .empty;
        self.is_in_trigger = true;
        defer self.is_in_trigger = false;
        while (!self.at(.END)) {
            const statement_in_body = try self.dataStatement() orelse return self.syntaxError();
            if (statement_in_body == .insert and statement_in_body.insert.returning.len > 0) return self.fail("cannot use RETURNING in a trigger", .{});
            try body.append(self.arena, statement_in_body);
            try self.expect(.semicolon);
        }
        if (body.items.len == 0) return self.syntaxError();
        const body_text = self.textSince(body_start);
        self.advance();
        try self.expectOnlyMain("trigger", trigger_name);
        if (self.parameters.count != 0) return self.fail("trigger cannot use variables", .{});
        return .{
            .name = trigger_name,
            .if_not_exists = if_not_exists,
            .timing = timing,
            .event = event,
            .update_columns = update_columns,
            .table = table,
            .when = when,
            .when_text = when_text,
            .body = body.items,
            .body_text = body_text,
            .text = try self.definitionText("CREATE TRIGGER ", name_start),
        };
    }

    fn dropStatement(self: *Parser) Error!ast.Statement {
        self.advance();
        const kind: ast.ObjectKind = switch (self.token.tag) {
            .TABLE => .table,
            .INDEX => .index,
            .VIEW => .view,
            .TRIGGER => .trigger,
            else => return self.syntaxError(),
        };
        self.advance();
        var if_exists = false;
        if (self.accept(.IF)) {
            try self.expect(.EXISTS);
            if_exists = true;
        }
        return .{ .drop = .{ .kind = kind, .name = try self.objectName(), .if_exists = if_exists } };
    }

    fn alterStatement(self: *Parser) Error!ast.Statement {
        self.advance();
        try self.expect(.TABLE);
        const table = try self.objectName();
        if (self.accept(.RENAME)) {
            if (self.accept(.TO)) return .{ .alter = .{ .table = table, .action = .{ .rename_table = try self.name() } } };
            _ = self.accept(.COLUMN);
            const from = try self.name();
            try self.expect(.TO);
            return .{ .alter = .{ .table = table, .action = .{ .rename_column = .{ .from = from, .to = try self.name() } } } };
        }
        if (self.accept(.DROP)) {
            if (self.accept(.CONSTRAINT)) return .{ .alter = .{ .table = table, .action = .{ .drop_constraint = try self.name() } } };
            _ = self.accept(.COLUMN);
            return .{ .alter = .{ .table = table, .action = .{ .drop_column = try self.name() } } };
        }
        if (self.accept(.ALTER)) {
            _ = self.accept(.COLUMN);
            const column = try self.name();
            if (self.accept(.DROP)) {
                try self.expect(.NOT);
                try self.expect(.NULL);
                return .{ .alter = .{ .table = table, .action = .{ .drop_not_null = column } } };
            }
            try self.expect(.SET);
            const start = self.token.start;
            try self.expect(.NOT);
            try self.expect(.NULL);
            _ = try self.onConflict();
            return .{ .alter = .{ .table = table, .action = .{ .set_not_null = .{ .column = column, .text = self.textSince(start) } } } };
        }
        try self.expect(.ADD);
        if (self.at(.CONSTRAINT) or self.at(.CHECK)) {
            const start = self.token.start;
            const constraint_name = if (self.accept(.CONSTRAINT)) try self.name() else null;
            try self.expect(.CHECK);
            const condition = try self.parenthesizedText();
            _ = try self.onConflict();
            return .{ .alter = .{ .table = table, .action = .{ .add_check = .{ .name = constraint_name, .text = self.textSince(start), .condition = condition } } } };
        }
        _ = self.accept(.COLUMN);
        const start = self.token.start;
        var builder: TableBuilder = .{};
        try self.columnDef(&builder, table);
        return .{ .alter = .{ .table = table, .action = .{ .add_column = .{
            .definition = builder.columns.items[0],
            .text = self.textSince(start),
            .has_key = builder.uniques.items.len > 0,
            .checks = builder.checks.items.len,
        } } } };
    }

    fn pragmaStatement(self: *Parser) Error!ast.Statement {
        self.advance();
        const qualified_before = self.qualified.items.len;
        const pragma_name = try self.objectName();
        try self.expectKnownSchema(qualified_before);
        var argument: ?[]const u8 = null;
        const has_parens = self.at(.left_paren);
        if (has_parens or self.at(.equal)) {
            self.advance();
            const start = self.token.start;
            if (self.at(.string) or self.at(.quoted_identifier)) {
                argument = try self.name();
            } else {
                if (self.at(.minus) or self.at(.plus)) self.advance();
                if (self.at(.end) or self.at(.semicolon)) return self.syntaxError();
                self.advance();
                argument = self.textSince(start);
            }
            if (has_parens) try self.expect(.right_paren);
        }
        return .{ .pragma = .{ .name = pragma_name, .argument = argument } };
    }

    // ---- 文 ----

    fn dataStatement(self: *Parser) Error!?ast.Statement {
        const with = try self.withClause();
        if (self.is_in_trigger and with != null and !self.at(.SELECT) and !self.at(.VALUES)) return self.syntaxError();
        return switch (self.token.tag) {
            .SELECT, .VALUES => .{ .select = try self.selectBody(with) },
            .INSERT, .REPLACE => try self.insert(with),
            .UPDATE => try self.update(with),
            .DELETE => try self.delete(with),
            else => if (with != null) self.syntaxError() else null,
        };
    }

    /// 1 文を解析し、末尾の `;` まで読み進める
    pub fn statement(self: *Parser) Error!ast.Statement {
        while (self.accept(.semicolon)) {}
        if (self.at(.end)) return .empty;
        const result = try self.dataStatement() orelse try self.otherStatement();
        if (!self.at(.end)) try self.expect(.semicolon);
        return result;
    }

    fn otherStatement(self: *Parser) Error!ast.Statement {
        switch (self.token.tag) {
            .CREATE => return self.createStatement(),
            .DROP => return self.dropStatement(),
            .ALTER => return self.alterStatement(),
            .PRAGMA => return self.pragmaStatement(),
            .BEGIN => {
                self.advance();
                const is_immediate = self.accept(.IMMEDIATE) or self.accept(.EXCLUSIVE);
                if (!is_immediate) _ = self.accept(.DEFERRED);
                _ = self.accept(.TRANSACTION);
                return .{ .begin = if (is_immediate) .immediate else .deferred };
            },
            .COMMIT, .END => {
                self.advance();
                _ = self.accept(.TRANSACTION);
                return .commit;
            },
            .ROLLBACK => {
                self.advance();
                _ = self.accept(.TRANSACTION);
                if (!self.accept(.TO)) return .{ .rollback = null };
                _ = self.accept(.SAVEPOINT);
                return .{ .rollback = try self.name() };
            },
            .SAVEPOINT => {
                self.advance();
                return .{ .savepoint = try self.name() };
            },
            .RELEASE => {
                self.advance();
                _ = self.accept(.SAVEPOINT);
                return .{ .release = try self.name() };
            },
            .VACUUM => {
                self.advance();
                return .vacuum;
            },
            .REINDEX, .ANALYZE => {
                const is_reindex = self.at(.REINDEX);
                self.advance();
                const qualified_before = self.qualified.items.len;
                const target = if (self.atName()) try self.objectName() else null;
                try self.expectKnownSchema(qualified_before);
                return if (is_reindex) .{ .reindex = target } else .{ .analyze = target };
            },
            .ATTACH => return self.fail("ATTACH is not supported", .{}),
            .EXPLAIN => {
                self.advance();
                if (!self.accept(.QUERY)) return self.fail("EXPLAIN without QUERY PLAN is not supported", .{});
                try self.expect(.PLAN);
                if (self.at(.EXPLAIN)) return self.syntaxError();
                const target = try self.arena.create(ast.Statement);
                target.* = try self.dataStatement() orelse try self.otherStatement();
                return .{ .explain = target };
            },
            else => return self.syntaxError(),
        }
    }
};
