const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const os = @import("os.zig");
const schema = @import("schema.zig");
const select_module = @import("select.zig");
const source_module = @import("source.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Expr = ast.Expr;
const Path = source_module.Path;
const Source = source_module.Source;
const rowid_column = schema.rowid_column;
/// どの列でもない番号。使わないことにした条件に付ける
const unused_column = rowid_column - 1;

/// AND で分解した条件。mask は依存する表の、FROM 句での位置
pub const Term = struct {
    expr: *Expr,
    mask: u64,
    /// この条件より前にある最後の RIGHT JOIN の位置。その結合が終わるまで行を除けない。なければ 0
    right_join: usize,
    is_used: bool = false,
    /// 他の条件から導いた条件か。経路にだけ使い、行ごとには評価しない
    is_derived: bool = false,

    fn canRestrict(self: *const Term, position: usize) bool {
        return self.mask & bit(position) != 0 and (self.right_join == 0 or position > self.right_join);
    }
};

pub const Filters = struct {
    terms: std.ArrayList(Term) = .empty,
    on_terms: std.ArrayList(OnTerms) = .empty,
    /// 最後の RIGHT JOIN の位置。なければ 0
    right_join: usize = 0,
    /// 外部結合や CROSS JOIN で、順序を入れ替えられない位置
    fixed_positions: u64 = 0,

    const OnTerms = struct { position: usize, terms: []Term };
};

fn bit(position: usize) u64 {
    return @as(u64, 1) << @intCast(position);
}

// ---- 条件の分類 ----

const Constraint = struct {
    column: u16,
    kind: enum { equal, multiple, lower, upper },
    is_inclusive: bool = false,
    equality: source_module.Equality,
    /// 比較相手の値が依存する表
    value_mask: u64,
    term: *Term,
    /// GLOB / LIKE の前方一致から作った範囲なら、元の条件。上限と下限を同じ条件から取ったときだけ使える
    pattern: ?*const Term = null,
};

fn maskOf(sources: []const *Source, expr: *const Expr) u64 {
    return switch (expr.*) {
        .column => |column| if (std.mem.findScalar(*Source, sources, column.source)) |position| bit(position) else 0,
        .unary => |unary| maskOf(sources, unary.operand),
        .binary => |binary| maskOf(sources, binary.left) | maskOf(sources, binary.right),
        .in_list => |in| maskOf(sources, in.operand) | maskOfAll(sources, in.list),
        .in_select => |in| maskOf(sources, in.operand) | in.subquery.outer_mask,
        .exists, .scalar_select => |subquery| subquery.outer_mask,
        .case => |case| {
            var mask: u64 = if (case.operand) |operand| maskOf(sources, operand) else 0;
            for (case.branches) |branch| mask |= maskOf(sources, branch.when) | maskOf(sources, branch.then);
            return mask | if (case.otherwise) |otherwise| maskOf(sources, otherwise) else 0;
        },
        .cast => |cast| maskOf(sources, cast.operand),
        .collate => |collate| maskOf(sources, collate.operand),
        .call => |call| maskOfAll(sources, call.args),
        .row => |items| maskOfAll(sources, items),
        .literal, .parameter, .name, .group_value, .raise => 0,
    };
}

fn maskOfAll(sources: []const *Source, exprs: []const *Expr) u64 {
    var mask: u64 = 0;
    for (exprs) |expr| mask |= maskOf(sources, expr);
    return mask;
}

const Planner = struct {
    arena: Allocator,
    sources: []*Source,
    /// 表ごとの、その表の列に対する条件
    constraints: []std.ArrayList(Constraint),
    fixed_positions: u64,
    /// 表ごとの行数の見積もり
    totals: []f64,
    /// 表ごとの、rowid を集めて読める OR の条件。最初に見つけた 1 つだけ
    unions: []?Union,

    order: [64]usize = undefined,
    choices: [64]Choice = undefined,
    best_order: [64]usize = undefined,
    best_choices: [64]Choice = undefined,
    best_cost: f64 = std.math.inf(f64),
    /// 各段で最も安い表だけを試すか
    is_greedy: bool = true,
    budget: usize = 20_000,

    fn collect(self: *Planner, position: usize, term: *Term) Error!void {
        const source = self.sources[position];
        switch (term.expr.*) {
            .binary => |binary| {
                if (binary.op == .@"or") return self.addUnion(position, term.expr);
                if (!binary.op.isComparison() or binary.op == .not_equal or binary.op == .is_not) return;
                if (columnIn(source, binary.left)) |column| try self.addComparison(position, term, column, binary.left, binary.op, binary.right, binary.comparison);
                if (columnIn(source, binary.right)) |column| try self.addComparison(position, term, column, binary.right, binary.op.mirrored(), binary.left, binary.comparison);
            },
            .unary => |unary| {
                if (unary.op != .is_null) return;
                const column = columnIn(source, unary.operand) orelse return;
                const null_literal = try self.arena.create(Expr);
                null_literal.* = .{ .literal = .null };
                try self.constraints[position].append(self.arena, .{
                    .column = column,
                    .kind = .equal,
                    .equality = .{ .expr = null_literal, .matches_null = true, .own = unary.operand, .comparison = .{ .collation = source.columnCollation(column) } },
                    .value_mask = 0,
                    .term = term,
                });
            },
            .in_list => |in| {
                const column = columnIn(source, in.operand) orelse return;
                if (in.is_negated or !isIndexable(source, column, in.comparison)) return;
                try self.constraints[position].append(self.arena, .{
                    .column = column,
                    .kind = .multiple,
                    .equality = .{ .list = in.list, .own = in.operand, .comparison = in.comparison },
                    .value_mask = maskOfAll(self.sources, in.list),
                    .term = term,
                });
            },
            .in_select => |in| {
                const column = columnIn(source, in.operand) orelse return;
                if (in.is_negated or in.subquery.query.?.is_correlated or !isIndexable(source, column, in.comparisons[0])) return;
                try self.constraints[position].append(self.arena, .{
                    .column = column,
                    .kind = .multiple,
                    .equality = .{ .subquery = in.subquery, .own = in.operand, .comparison = in.comparisons[0] },
                    .value_mask = 0,
                    .term = term,
                });
            },
            .call => |call| try self.addPrefixRange(position, term, &call),
            else => {},
        }
    }

    /// 最適化: `c GLOB 'abc*'` と `c LIKE 'abc%'` を、インデックスの範囲 `c >= 'abc' AND c < 'abd'` で絞る。300 文で 3252 ms が 11 ms になる。
    /// 範囲は一致する行を全て含むだけなので、元の条件は行ごとに評価し続ける。
    /// 列が TEXT のときだけ使える。値は文字列か BLOB で、BLOB も一致するので、走査は BLOB の範囲も読む
    fn addPrefixRange(self: *Planner, position: usize, term: *Term, call: *const ast.Call) Error!void {
        const is_glob = std.ascii.eqlIgnoreCase(call.name, "glob");
        if (!is_glob and !std.ascii.eqlIgnoreCase(call.name, "like")) return;
        if (call.args.len != 2 or call.args[0].* != .literal or call.args[0].literal != .text) return;
        const source = self.sources[position];
        const column = columnIn(source, call.args[1]) orelse return;
        if (column == rowid_column or source.columnAffinity(column) != .text) return;
        const pattern = call.args[0].literal.text;
        const wildcards: []const u8 = if (is_glob) "*?[" else "%_";
        const length = std.mem.findAny(u8, pattern, wildcards) orelse pattern.len;
        if (length == 0 or pattern[length - 1] == 0xff) return;
        // LIKE は NOCASE のインデックスで絞る。下限を大文字、上限を小文字にすると、
        // バイト列で比べる BLOB の範囲も、大文字と小文字の違う値を全て含む
        const lower = try self.arena.dupe(u8, pattern[0..length]);
        const upper = try self.arena.dupe(u8, pattern[0..length]);
        if (!is_glob) {
            for (lower) |*byte| byte.* = std.ascii.toUpper(byte.*);
            for (upper) |*byte| byte.* = std.ascii.toLower(byte.*);
        }
        upper[length - 1] += 1;
        const shadow = try self.arena.create(Term);
        shadow.* = term.*;
        for ([_][]const u8{ lower, upper }, [_]bool{ true, false }) |text, is_lower| {
            const bound = try self.arena.create(Expr);
            bound.* = .{ .literal = .{ .text = text } };
            try self.constraints[position].append(self.arena, .{
                .column = column,
                .kind = if (is_lower) .lower else .upper,
                .is_inclusive = is_lower,
                .equality = .{ .expr = bound, .own = call.args[1], .comparison = .{ .collation = if (is_glob) .binary else .nocase } },
                .value_mask = 0,
                .term = shadow,
                .pattern = term,
            });
        }
    }

    const Union = struct {
        branches: []const source_module.Branch,
        /// 比べる値が依存する表
        value_mask: u64,
        rows: f64,
    };

    /// 最適化: `a = ? OR b = ?` のように、OR の全ての項がインデックスの先頭の列か rowid の等値条件を含むとき、
    /// 項ごとに rowid を集めて、その行だけを読む。50 文で 924 ms が 5 ms になる。
    /// 集めた行は一致する行を全て含むだけなので、元の条件は行ごとに評価し続ける
    fn addUnion(self: *Planner, position: usize, expr: *const Expr) Error!void {
        const source = self.sources[position];
        if (self.unions[position] != null or source.scan != .table or source.scan.table.table.clustered != null) return;
        var branches: std.ArrayList(source_module.Branch) = .empty;
        var found: Union = .{ .branches = &.{}, .value_mask = 0, .rows = 0 };
        if (!try self.addBranches(position, expr, &branches, &found)) return;
        found.branches = branches.items;
        self.unions[position] = found;
    }

    fn addBranches(self: *Planner, position: usize, expr: *const Expr, branches: *std.ArrayList(source_module.Branch), found: *Union) Error!bool {
        if (expr.* == .binary and expr.binary.op == .@"or") {
            return try self.addBranches(position, expr.binary.left, branches, found) and try self.addBranches(position, expr.binary.right, branches, found);
        }
        const branch = self.branchIn(position, expr, found) orelse return false;
        try branches.append(self.arena, branch);
        return true;
    }

    /// AND でつないだ条件のどれか 1 つが使えればよい
    fn branchIn(self: *Planner, position: usize, expr: *const Expr, found: *Union) ?source_module.Branch {
        if (expr.* != .binary) return null;
        const binary = expr.binary;
        if (binary.op == .@"and") return self.branchIn(position, binary.left, found) orelse self.branchIn(position, binary.right, found);
        if (binary.op != .equal) return null;
        return self.branchOf(position, binary.left, binary.right, binary.comparison, found) orelse
            self.branchOf(position, binary.right, binary.left, binary.comparison, found);
    }

    fn branchOf(self: *Planner, position: usize, own: *const Expr, other: *const Expr, comparison: ast.Comparison, found: *Union) ?source_module.Branch {
        const source = self.sources[position];
        const column = columnIn(source, own) orelse return null;
        if (other.* == .row or !isIndexable(source, column, comparison)) return null;
        const value_mask = maskOf(self.sources, other);
        if (value_mask & bit(position) != 0) return null;
        var branch: source_module.Branch = .{ .index = null, .expr = other, .comparison = comparison };
        var rows: f64 = 1;
        if (column != rowid_column) {
            branch.index = for (source.scan.table.table.indexes) |index| {
                const first = index.columns[0];
                if (index.where_text == null and first.column == column and first.collation == comparison.collation) break index;
            } else return null;
            if (!branch.index.?.is_unique or branch.index.?.columns.len > 1) rows = 10;
        }
        found.value_mask |= value_mask;
        found.rows += rows;
        return branch;
    }

    fn addComparison(
        self: *Planner,
        position: usize,
        term: *Term,
        column: u16,
        own: *const Expr,
        op: ast.BinaryOp,
        other: *const Expr,
        comparison: ast.Comparison,
    ) Error!void {
        if (other.* == .row or !isIndexable(self.sources[position], column, comparison)) return;
        const value_mask = maskOf(self.sources, other);
        if (value_mask & bit(position) != 0) return;
        try self.constraints[position].append(self.arena, .{
            .column = column,
            .kind = switch (op) {
                .equal, .is => .equal,
                .greater, .greater_equal => .lower,
                else => .upper,
            },
            .is_inclusive = op == .greater_equal or op == .less_equal,
            .equality = .{ .expr = other, .matches_null = op == .is, .own = own, .comparison = comparison },
            .value_mask = value_mask,
            .term = term,
        });
    }

    fn columnIn(source: *const Source, expr: *const Expr) ?u16 {
        if (expr.* != .column or expr.column.source != source) return null;
        if (source.scan == .table and expr.column.index == source.scan.table.table.rowid_alias) return rowid_column;
        return expr.column.index;
    }

    /// 比較のときの変換が、列に保存されている値の型と矛盾しないか
    fn isIndexable(source: *const Source, column: u16, comparison: ast.Comparison) bool {
        const affinity = source.columnAffinity(column) orelse .blob;
        return switch (comparison.conversion) {
            .none => true,
            .to_number => affinity.isNumeric(),
            .to_text => affinity == .text,
        };
    }

    // ---- 1 つの表の経路 ----

    const Choice = struct {
        kind: @FieldType(Path, "kind") = .full,
        index: ?*const schema.Index = null,
        equal_count: usize = 0,
        has_range: bool = false,
        rows: f64,
        cost: f64,
        /// 最初に 1 度だけかかるコスト
        setup: f64 = 0,
    };

    const table_rows = 1_000_000;
    const subquery_rows = 1_000;
    /// 多くの表を結合しても、見積もりが無限大にならないようにする
    const max_rows = 1e60;

    fn isAvailable(constraint: *const Constraint, placed: u64) bool {
        return constraint.value_mask & ~placed == 0;
    }

    fn find(self: *const Planner, position: usize, placed: u64, column: u16, collation: ?value_module.Collation, kind: @FieldType(Constraint, "kind")) ?*Constraint {
        for (self.constraints[position].items) |*constraint| {
            if (constraint.column != column or constraint.kind != kind or !isAvailable(constraint, placed)) continue;
            if (collation) |wanted| if (constraint.equality.comparison.collation != wanted) continue;
            return constraint;
        }
        return null;
    }

    fn findEquality(self: *const Planner, position: usize, placed: u64, column: u16, collation: ?value_module.Collation, has_multiple: bool) ?*Constraint {
        if (self.find(position, placed, column, collation, .equal)) |constraint| return constraint;
        return if (has_multiple) null else self.find(position, placed, column, collation, .multiple);
    }

    fn candidateCount(constraint: *const Constraint) f64 {
        if (constraint.kind != .multiple) return 1;
        return if (constraint.equality.subquery != null) 25 else @floatFromInt(@max(1, constraint.equality.list.len));
    }

    fn rangeSelectivity(self: *const Planner, position: usize, placed: u64, column: u16, collation: ?value_module.Collation) f64 {
        var selectivity: f64 = 1;
        if (self.find(position, placed, column, collation, .lower) != null) selectivity /= 4;
        if (self.find(position, placed, column, collation, .upper) != null) selectivity /= 4;
        return selectivity;
    }

    fn choose(self: *Planner, position: usize, placed: u64) Choice {
        const source = self.sources[position];
        const total = self.totals[position];
        var best: Choice = .{ .rows = total, .cost = total };
        if (source.scan == .table) {
            if (self.findEquality(position, placed, rowid_column, null, false)) |constraint| {
                const count = candidateCount(constraint);
                return .{ .kind = .rowid_equal, .rows = count, .cost = count * 2, .equal_count = 1 };
            }
            const selectivity = self.rangeSelectivity(position, placed, rowid_column, null);
            if (selectivity < 1) best = .{ .kind = .rowid_range, .rows = total * selectivity, .cost = total * selectivity, .has_range = true };
            for (source.scan.table.table.indexes) |index| {
                const choice = self.chooseIndex(position, placed, index) orelse continue;
                if (choice.cost < best.cost) best = choice;
            }
            if (self.unions[position]) |found| {
                const cost = found.rows * 3 + @as(f64, @floatFromInt(found.branches.len)) * 5;
                if (found.value_mask & ~placed == 0 and cost < best.cost) best = .{ .kind = .rowid_union, .rows = found.rows, .cost = cost };
            }
        }
        // 再帰 CTE の自己参照は回ごとに行が変わるので、ハッシュを作り置きできない
        const is_recursive = source.scan == .rows and source.scan.rows.shared != null;
        if (is_recursive) return .{ .rows = 1, .cost = 1 };
        // 引数が他の表に依存する関数は、開くたびに行が変わる
        if (source.dependencies != 0) return .{ .rows = 25, .cost = 25 };
        if (placed != 0 and best.kind == .full) {
            for (self.constraints[position].items) |*constraint| {
                if (!isHashable(constraint, placed)) continue;
                return .{ .kind = .hash, .rows = 10, .cost = 20, .setup = total * 2 };
            }
        }
        return best;
    }

    fn isHashable(constraint: *const Constraint, placed: u64) bool {
        return constraint.kind == .equal and !constraint.equality.matches_null and !constraint.term.is_derived and isAvailable(constraint, placed);
    }

    fn chooseIndex(self: *Planner, position: usize, placed: u64, index: *const schema.Index) ?Choice {
        if (index.where_text != null) return null;
        var choice: Choice = .{ .kind = .index, .index = index, .rows = self.totals[position], .cost = 0 };
        var has_multiple = false;
        var count: f64 = 1;
        for (index.columns) |column| {
            const key = column.column orelse break;
            const constraint = self.findEquality(position, placed, key, column.collation, has_multiple) orelse break;
            if (constraint.kind == .multiple) has_multiple = true;
            count *= candidateCount(constraint);
            choice.equal_count += 1;
        }
        if (choice.equal_count > 0) {
            const is_unique_match = index.is_unique and choice.equal_count == index.columns.len;
            choice.rows = count * if (is_unique_match) 1 else @max(2, 11 - @as(f64, @floatFromInt(choice.equal_count)));
        }
        if (choice.equal_count < index.columns.len) {
            const column = index.columns[choice.equal_count];
            const selectivity = if (column.column) |key| self.rangeSelectivity(position, placed, key, column.collation) else 1;
            if (selectivity < 1) choice.has_range = true;
            choice.rows = @max(1, choice.rows * selectivity);
        }
        if (choice.equal_count == 0 and !choice.has_range) return null;
        const row_cost: f64 = if (coversUsedColumns(self.sources[position], index)) 1 else 3;
        choice.cost = choice.rows * row_cost + count * 5;
        return choice;
    }

    fn coversUsedColumns(source: *const Source, index: *const schema.Index) bool {
        columns: for (source.columns, 0..) |column, i| {
            if (!column.is_used or i == index.table.rowid_alias) continue;
            for (index.fields) |field| if (field == @as(u16, @intCast(i))) continue :columns;
            return false;
        }
        return true;
    }

    // ---- 結合順 ----

    fn isEligible(self: *const Planner, position: usize, placed: u64) bool {
        if ((placed & bit(position)) | (self.sources[position].dependencies & ~placed) != 0) return false;
        var fixed = self.fixed_positions;
        while (fixed != 0) : (fixed &= fixed - 1) {
            const outer: usize = @ctz(fixed);
            if (position > outer and placed & bit(outer) == 0) return false;
            if (position == outer and ~placed & (bit(outer) - 1) != 0) return false;
        }
        return true;
    }

    fn search(self: *Planner, depth: usize, placed: u64, cost: f64, rows: f64) void {
        if (cost >= self.best_cost or self.budget == 0) return;
        if (depth == self.sources.len) {
            self.best_cost = cost;
            self.best_order = self.order;
            self.best_choices = self.choices;
            return;
        }
        var cheapest: ?usize = null;
        var cheapest_choice: Choice = undefined;
        for (0..self.sources.len) |position| {
            if (!self.isEligible(position, placed)) continue;
            const choice = self.choose(position, placed);
            self.budget -|= 1;
            if (!self.is_greedy) {
                self.descend(depth, placed, position, choice, cost, rows);
            } else if (cheapest == null or choice.cost + choice.setup < cheapest_choice.cost + cheapest_choice.setup) {
                cheapest = position;
                cheapest_choice = choice;
            }
        }
        if (cheapest) |position| self.descend(depth, placed, position, cheapest_choice, cost, rows);
    }

    fn descend(self: *Planner, depth: usize, placed: u64, position: usize, choice: Choice, cost: f64, rows: f64) void {
        self.order[depth] = position;
        self.choices[depth] = choice;
        self.search(depth + 1, placed | bit(position), cost + choice.setup + rows * choice.cost, @min(max_rows, rows * @max(1, choice.rows)));
    }

    // ---- 経路の組み立て ----

    fn build(self: *Planner, position: usize, placed: u64, choice: Choice) Error!Path {
        var path: Path = .{ .kind = choice.kind, .index = choice.index };
        var equalities: std.ArrayList(source_module.Equality) = .empty;
        switch (choice.kind) {
            .full => {},
            .rowid_equal => {
                const constraint = self.findEquality(position, placed, rowid_column, null, false).?;
                constraint.term.is_used = true;
                try equalities.append(self.arena, constraint.equality);
            },
            .rowid_union => path.branches = self.unions[position].?.branches,
            .rowid_range => self.buildRange(&path, position, placed, rowid_column, null),
            .index => {
                const index = choice.index.?;
                var has_multiple = false;
                for (index.columns[0..choice.equal_count]) |column| {
                    const constraint = self.findEquality(position, placed, column.column.?, column.collation, has_multiple).?;
                    if (constraint.kind == .multiple) has_multiple = true;
                    constraint.term.is_used = true;
                    try equalities.append(self.arena, constraint.equality);
                }
                if (choice.has_range) {
                    const column = index.columns[choice.equal_count];
                    self.buildRange(&path, position, placed, column.column.?, column.collation);
                }
            },
            // ハッシュ表はハッシュ値が等しいだけの行も返すので、条件は使用済みにせず、後で評価する
            .hash => for (self.constraints[position].items) |*constraint| {
                if (!isHashable(constraint, placed)) continue;
                try equalities.append(self.arena, constraint.equality);
            },
        }
        path.equalities = equalities.items;
        return path;
    }

    fn buildRange(self: *Planner, path: *Path, position: usize, placed: u64, column: u16, collation: ?value_module.Collation) void {
        const lower_pattern = if (self.find(position, placed, column, collation, .lower)) |constraint| constraint.pattern else null;
        const upper_pattern = if (self.find(position, placed, column, collation, .upper)) |constraint| constraint.pattern else null;
        if (lower_pattern != upper_pattern) {
            // 前方一致の範囲は、上限と下限がそろわないと BLOB の範囲を作れない。ほかの条件と混ざるときは使わない
            for (self.constraints[position].items) |*constraint| {
                if (constraint.pattern != null and constraint.column == column) constraint.column = unused_column;
            }
        } else if (lower_pattern != null) path.also_blobs = true;
        if (self.find(position, placed, column, collation, .lower)) |constraint| {
            path.lower = .{ .expr = constraint.equality.expr.?, .is_inclusive = constraint.is_inclusive, .comparison = constraint.equality.comparison };
            constraint.term.is_used = true;
        }
        if (self.find(position, placed, column, collation, .upper)) |constraint| {
            path.upper = .{ .expr = constraint.equality.expr.?, .is_inclusive = constraint.is_inclusive, .comparison = constraint.equality.comparison };
            constraint.term.is_used = true;
        }
    }
};

// ---- 並び順 ----

const OrderTerm = struct { column: u16, collation: value_module.Collation, is_descending: bool, nulls_first: bool };

fn orderTerms(arena: Allocator, core: *const select_module.Core, source: *const Source, keys: []const select_module.SortKey) Error!?[]OrderTerm {
    const terms = try arena.alloc(OrderTerm, keys.len);
    for (keys, terms) |key, *term| {
        const expr = if (key.column) |column| core.columns[column] else key.expr.?;
        term.* = .{
            .column = Planner.columnIn(source, expr) orelse return null,
            .collation = key.collation,
            .is_descending = key.is_descending,
            .nulls_first = key.nulls_first,
        };
    }
    return terms;
}

/// 経路が返す行の順序が terms を満たすなら、逆順に走査するべきかを返す
fn reverseToSatisfy(path: Path, terms: []const OrderTerm) ?bool {
    for (path.equalities) |equality| if (equality.isMultiple()) return null;
    if (path.kind == .rowid_equal) return false;
    if (path.kind == .hash or path.kind == .rowid_union) return null;
    const equal_count = path.equalities.len;
    const columns: []const schema.IndexColumn = if (path.index) |index| index.columns else &.{};
    var position = equal_count;
    var is_reverse: ?bool = null;
    terms: for (terms) |term| {
        for (columns[0..equal_count]) |fixed| if (fixed.column == term.column) continue :terms;
        const is_rowid_position = position >= columns.len;
        const expected = if (is_rowid_position) rowid_column else columns[position].column;
        if (expected != term.column) return null;
        const is_descending = !is_rowid_position and columns[position].is_descending;
        if (!is_rowid_position and columns[position].collation != term.collation) return null;
        if (term.nulls_first == term.is_descending and !is_rowid_position) return null;
        const wanted = term.is_descending != is_descending;
        if (is_reverse) |known| if (known != wanted) return null;
        is_reverse = wanted;
        // rowid は一意なので、残りの条件は順序に影響しない
        if (is_rowid_position) break;
        position += 1;
    }
    return is_reverse orelse false;
}

/// 条件なしで走査する表について、terms の順に並んだインデックスを探す
fn orderedScan(source: *const Source, terms: []const OrderTerm, allows_lookups: bool) ?Path {
    for (source.scan.table.table.indexes) |index| {
        if (index.where_text != null) continue;
        if (!allows_lookups and !Planner.coversUsedColumns(source, index)) continue;
        var path: Path = .{ .kind = .index, .index = index };
        path.is_reverse = reverseToSatisfy(path, terms) orelse continue;
        return path;
    }
    return null;
}

fn satisfyOrder(arena: Allocator, query: *select_module.Query, core: *select_module.Core, source: *const Source, path: *Path, has_limit: bool) Error!void {
    if (query.sort_keys.len == 0 or core.aggregation != null or core.windows != null or source.scan != .table) return;
    const terms = try orderTerms(arena, core, source, query.sort_keys) orelse return;
    if (reverseToSatisfy(path.*, terms)) |is_reverse| {
        path.is_reverse = is_reverse;
        query.is_presorted = true;
    } else if (path.kind == .full) {
        path.* = orderedScan(source, terms, has_limit) orelse return;
        query.is_presorted = true;
    }
}

/// UNION だけでつないだ SELECT の全てが、結果の列の順に行を返せるなら、その順に読む経路にする。
/// 実行のときは、並べ替えずに併合する。対象は、1 つの表を読むだけの、DISTINCT のない SELECT。
/// 条件のない走査は、順に並んだインデックスか rowid の順に替える。インデックスは必要な列が揃ったものだけを使う
pub fn orderUnion(arena: Allocator, query: *select_module.Query) Error!void {
    if (query.cores.len < 2 or query.recursion != null) return;
    const keys = try query.unionKeys(arena) orelse return;
    const paths = try arena.alloc(Path, query.cores.len);
    for (query.cores, paths) |*core, *path| {
        if (core.loops.len != 1 or core.aggregation != null or core.windows != null or core.is_distinct) return;
        const source = core.loops[0];
        if (source.scan != .table) return;
        const terms = try orderTerms(arena, core, source, keys) orelse return;
        path.* = source.scan.table.path;
        if (reverseToSatisfy(path.*, terms)) |is_reverse| {
            path.is_reverse = is_reverse;
            continue;
        }
        const is_plain_scan = path.equalities.len == 0 and path.lower == null and path.upper == null and (path.kind == .full or path.kind == .index);
        if (!is_plain_scan or source.scan.table.table.clustered != null) return;
        path.* = .{};
        if (reverseToSatisfy(path.*, terms)) |is_reverse| {
            path.is_reverse = is_reverse;
            continue;
        }
        path.* = orderedScan(source, terms, false) orelse return;
    }
    for (query.cores, paths) |*core, path| try core.loops[0].scan.table.usePath(arena, &query.ctx.db.pager, path);
    query.reads_union_in_order = true;
}

/// 全件を走査するなら、必要な列が揃っていて、テーブルより列の少ないインデックスを読む
fn coveringScan(source: *const Source) ?Path {
    if (source.scan != .table) return null;
    const table = source.scan.table.table;
    const stored_columns = table.stored_columns.len - @intFromBool(table.rowid_alias != null);
    var narrowest: ?*const schema.Index = null;
    for (table.indexes) |index| {
        if (index.where_text != null or index.fields.len >= stored_columns) continue;
        if (!Planner.coversUsedColumns(source, index)) continue;
        if (narrowest == null or index.fields.len < narrowest.?.fields.len) narrowest = index;
    }
    return if (narrowest) |index| .{ .kind = .index, .index = index } else null;
}

/// 条件のない min(x) / max(x) は、端の 1 行だけを読む
fn shortenExtreme(aggregation: *select_module.Aggregation, core: *select_module.Core, source: *const Source, path: *Path) void {
    if (aggregation.keys.len > 0 or aggregation.calls.items.len != 1 or source.scan != .table) return;
    const call = aggregation.calls.items[0];
    if (call.call.filter != null) return;
    if (call.kind == .count and call.call.args.len == 0 and aggregation.bare.items.len == 0) {
        aggregation.counts_whole_table = true;
        return;
    }
    if (call.kind != .min and call.kind != .max) return;
    const is_max = call.kind == .max;
    const term: OrderTerm = .{
        .column = Planner.columnIn(source, call.call.args[0]) orelse return,
        .collation = call.call.collation,
        .is_descending = is_max,
        .nulls_first = !is_max,
    };
    if (term.column == rowid_column) {
        path.is_reverse = is_max;
    } else {
        path.* = orderedScan(source, &.{term}, true) orelse return;
        // 全て NULL でも、他の列には行の値を返す
        path.skips_null = aggregation.bare.items.len == 0;
    }
    core.stops_after_match = true;
}

/// a = b AND a < 5 から b < 5 を導く
fn deriveTerms(arena: Allocator, sources: []const *Source, terms: *std.ArrayList(Term)) Error!void {
    const given = try arena.dupe(Term, terms.items);
    for (given) |link| {
        if (link.expr.* != .binary) continue;
        const equality = link.expr.binary;
        if (equality.op != .equal or equality.left.* != .column or equality.right.* != .column) continue;
        const a = equality.left.column;
        const b = equality.right.column;
        // 型か照合順序が違う列では、等しい値でも定数との比較結果が変わりうる
        if (a.source == b.source or a.source.columnAffinity(a.index) != b.source.columnAffinity(b.index)) continue;
        if (a.source.columnCollation(a.index) != b.source.columnCollation(b.index)) continue;
        for (given) |known| {
            if (known.expr.* != .binary) continue;
            const condition = known.expr.binary;
            const is_supported = switch (condition.op) {
                .equal, .less, .less_equal, .greater, .greater_equal => true,
                else => false,
            };
            if (!is_supported or condition.left.* != .column) continue;
            if (condition.right.* != .literal and condition.right.* != .parameter) continue;
            const column = condition.left.column;
            const other = if (column.source == a.source and column.index == a.index)
                equality.right
            else if (column.source == b.source and column.index == b.index)
                equality.left
            else
                continue;
            const derived = try arena.create(Expr);
            derived.* = .{ .binary = .{ .op = condition.op, .left = other, .right = condition.right, .comparison = condition.comparison } };
            try terms.append(arena, .{ .expr = derived, .mask = maskOf(sources, other), .right_join = 0, .is_derived = true });
        }
    }
}

/// 結合順と各表の経路を決め、残った条件を評価する場所へ割り当てる
pub fn plan(arena: Allocator, query: *select_module.Query, core: *select_module.Core, filters: *Filters, has_limit: bool) Error!void {
    const sources = core.sources;
    if (sources.len > 1 and filters.right_join == 0) try deriveTerms(arena, sources, &filters.terms);
    const constraints = try arena.alloc(std.ArrayList(Constraint), sources.len);
    @memset(constraints, .empty);
    const totals = try arena.alloc(f64, sources.len);
    for (sources, totals) |source, *total| {
        total.* = if (source.scan == .table) Planner.table_rows else Planner.subquery_rows;
        // 結合の順序は、表の大きさの違いで決まる。表が 1 つなら順序を選ばないので、ページを読まない。
        // 小さい表どうしは順序で速さが変わらないので、下限を置いて FROM 句の順を保つ
        if (sources.len > 1 and source.scan == .table) {
            const entries = btree.estimateEntries(&query.ctx.db.pager, source.scan.table.table.root) catch continue;
            total.* = @max(entries, Planner.subquery_rows);
        }
    }
    const unions = try arena.alloc(?Planner.Union, sources.len);
    @memset(unions, null);
    const planner = try arena.create(Planner);
    planner.* = .{ .arena = arena, .sources = sources, .constraints = constraints, .fixed_positions = filters.fixed_positions, .totals = totals, .unions = unions };
    for (sources, 0..) |source, position| {
        if (source.is_left) continue;
        for (filters.terms.items) |*term| {
            if (term.canRestrict(position)) try planner.collect(position, term);
        }
    }
    if (filters.right_join > 0) for (filters.terms.items) |*term| {
        const is_constant = term.mask == 0 and term.right_join == filters.right_join;
        if (!is_constant) term.mask |= bit(term.right_join);
    };
    for (filters.on_terms.items) |entry| {
        for (entry.terms) |*term| {
            if (term.mask & bit(entry.position) != 0) try planner.collect(entry.position, term);
        }
    }
    planner.search(0, 0, 0, 1);
    planner.is_greedy = false;
    if (sources.len > 1) planner.search(0, 0, 0, 1);
    if (std.math.isInf(planner.best_cost)) return query.ctx.fail("no query solution", .{});

    core.loops = try arena.alloc(*Source, sources.len);
    core.constant_terms = try takeTerms(arena, filters.terms.items, 0);
    var placed: u64 = 0;
    const has_filters = filters.terms.items.len > 0;
    for (core.loops, planner.best_order[0..sources.len], planner.best_choices[0..sources.len], 0..) |*loop, position, choice, level| {
        const source = sources[position];
        loop.* = source;
        var path = try planner.build(position, placed, choice);
        if (level == 0 and filters.right_join == 0) {
            try satisfyOrder(arena, query, core, source, &path, has_limit);
            if (core.aggregation) |aggregation| if (sources.len == 1 and !has_filters) shortenExtreme(aggregation, core, source, &path);
        }
        const needs_path_order = level == 0 and (query.is_presorted or core.stops_after_match or query.finds_target_rows);
        if (path.kind == .full and !needs_path_order) path = coveringScan(source) orelse path;
        placed |= bit(position);
        switch (source.scan) {
            .table => |*scan| try scan.usePath(arena, &query.ctx.db.pager, path),
            .rows => |*rows| {
                rows.path = path;
                rows.is_streaming = level == 0 and rows.query != null;
            },
            .row => {},
        }
        source.where_terms = try takeTerms(arena, filters.terms.items, placed);
    }
    for (filters.on_terms.items) |entry| sources[entry.position].on_terms = try takeTerms(arena, entry.terms, ~@as(u64, 0));
}

fn takeTerms(arena: Allocator, terms: []Term, placed: u64) Error![]const *Expr {
    var taken: std.ArrayList(*Expr) = .empty;
    for (terms) |*term| {
        if (term.is_used or term.is_derived or term.mask & ~placed != 0) continue;
        term.is_used = true;
        try taken.append(arena, term.expr);
    }
    return taken.items;
}
