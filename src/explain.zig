//! EXPLAIN QUERY PLAN の行を、コンパイルした計画から作る。文は実行しない。
//! 行の列は SQLite と同じ id、parent、notused、detail。detail の書き方も SQLite に合わせる
const std = @import("std");
const ast = @import("ast.zig");
const os = @import("os.zig");
const planner = @import("planner.zig");
const program = @import("program.zig");
const schema = @import("schema.zig");
const select_module = @import("select.zig");
const source_module = @import("source.zig");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Expr = ast.Expr;
const Mutation = @import("mutation.zig").Mutation;
const Query = select_module.Query;
const Core = select_module.Core;
const Source = source_module.Source;
const Value = value_module.Value;

pub const column_names: []const []const u8 = &.{ "id", "parent", "notused", "detail" };

pub fn rows(arena: Allocator, action: program.Action) Error![]const []const Value {
    var explainer: Explainer = .{ .arena = arena };
    switch (action) {
        .query => |query| try explainer.query(query, 0),
        .mutation => |mutation| try explainer.mutation(mutation),
    }
    return explainer.rows.items;
}

/// detail は文字列をつないで作る。書式の文字列ごとに整形の関数が増えるので、std.fmt は数にだけ使う
const Explainer = struct {
    arena: Allocator,
    rows: std.ArrayList([]Value) = .empty,
    /// 表示した副問い合わせ。同じ副問い合わせを、等値条件と WHERE の両方から見つけることがある
    shown: std.ArrayList(*const ast.Subquery) = .empty,
    /// 副問い合わせの番号。SQLite と同じく、内側と左の副問い合わせほど小さい番号にする
    subquery_count: usize = 0,

    fn add(self: *Explainer, parent: i64, parts: []const []const u8) Error!i64 {
        const id: i64 = @intCast(self.rows.items.len + 1);
        const row = try self.arena.alloc(Value, 4);
        row[0] = .{ .int = id };
        row[1] = .{ .int = parent };
        row[2] = .{ .int = 0 };
        row[3] = .{ .text = try std.mem.concat(self.arena, u8, parts) };
        try self.rows.append(self.arena, row);
        return id;
    }

    /// 副問い合わせの番号は中を示した後に決まるので、detail を後から書く
    fn relabel(self: *Explainer, id: i64, parts: []const []const u8) Error!void {
        self.rows.items[@intCast(id - 1)][3] = .{ .text = try std.mem.concat(self.arena, u8, parts) };
    }

    fn decimal(self: *Explainer, number: usize) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, "{d}", .{number});
    }

    fn mutation(self: *Explainer, target: *const Mutation) Error!void {
        // 1 行の VALUES と、木を丸ごと空にする DELETE は、表を読まない
        if (target.single_values) |values| {
            try self.exprs(values, 0);
        } else if (!target.clears_table) if (target.source) |source| try self.query(source, 0);
        for (target.assignments.items) |assignment| try self.expr(assignment.expr, 0);
    }

    fn query(self: *Explainer, target: *const Query, parent: i64) Error!void {
        // LIMIT と OFFSET は、行を読む前に 1 度だけ評価する
        for ([_]?*Expr{ target.limit, target.offset }) |bound| if (bound) |known| try self.expr(known, parent);
        if (target.recursion) |recursion| {
            try self.query(recursion.initial, try self.add(parent, &.{"SETUP"}));
            return self.query(recursion.step, try self.add(parent, &.{"RECURSIVE STEP"}));
        }
        const is_union_all = for (target.cores[1..]) |core| {
            if (core.op != .union_all) break false;
        } else true;
        if (target.cores.len == 1) {
            try self.selectCore(target, &target.cores[0], parent);
        } else if (target.reads_union_in_order) {
            try self.merge(target, target.cores.len, parent);
        } else try self.compound(target, parent);
        for (target.sort_keys) |key| if (key.expr) |known| try self.expr(known, parent);
        // UNION の並べ替えは ORDER BY のキーを先頭に置くので、ORDER BY のための並べ替えは要らない
        const sorts = target.sort_keys.len > 0 and if (is_union_all) !target.is_presorted else try target.unionKeys(self.arena) == null;
        if (sorts) _ = try self.add(parent, &.{"USE TEMP B-TREE FOR ORDER BY"});
    }

    /// UNION の全ての SELECT を、結果の列の順に読んで併合する。SQLite と同じく、2 つずつの併合の形で示す
    fn merge(self: *Explainer, target: *const Query, count: usize, parent: i64) Error!void {
        if (count == 1) return self.selectCore(target, &target.cores[0], parent);
        const top = try self.add(parent, &.{"MERGE (UNION)"});
        try self.merge(target, count - 1, try self.add(top, &.{"LEFT"}));
        try self.selectCore(target, &target.cores[count - 1], try self.add(top, &.{"RIGHT"}));
    }

    fn compound(self: *Explainer, target: *const Query, parent: i64) Error!void {
        const top = try self.add(parent, &.{"COMPOUND QUERY"});
        for (target.cores, 0..) |*core, i| {
            const label = if (i == 0) "LEFT-MOST SUBQUERY" else switch (core.op) {
                .none, .union_all => "UNION ALL",
                .@"union" => "UNION USING TEMP B-TREE",
                .intersect => "INTERSECT USING TEMP B-TREE",
                .except => "EXCEPT USING TEMP B-TREE",
            };
            try self.selectCore(target, core, try self.add(top, &.{label}));
        }
    }

    fn selectCore(self: *Explainer, target: *const Query, selected: *const Core, parent: i64) Error!void {
        if (selected.values.len > 0) {
            if (selected.values.len == 1) {
                _ = try self.add(parent, &.{"SCAN CONSTANT ROW"});
            } else _ = try self.add(parent, &.{ "SCAN ", try self.decimal(selected.values.len), "-ROW VALUES CLAUSE" });
            for (selected.values) |row| try self.exprs(row, parent);
            return;
        }
        if (selected.loops.len == 0) _ = try self.add(parent, &.{"SCAN CONSTANT ROW"});
        // FROM 句の副問い合わせは、結合のループより先に示す
        const names = try self.arena.alloc([]const u8, selected.loops.len);
        for (selected.loops, names) |source, *name| {
            name.* = source.alias;
            if (source.scan != .rows) continue;
            const rows_scan = source.scan.rows;
            const inner = rows_scan.query orelse continue;
            const label = if (rows_scan.is_streaming) "CO-ROUTINE " else "MATERIALIZE ";
            const id = try self.add(parent, &.{ label, name.* });
            try self.query(inner, id);
            self.subquery_count += 1;
            if (name.len > 0) continue;
            name.* = try std.mem.concat(self.arena, u8, &.{ "(subquery-", try self.decimal(self.subquery_count), ")" });
            try self.relabel(id, &.{ label, name.* });
        }
        for (selected.loops, names) |source, name| try self.loop(target, selected, source, name, parent);
        for (selected.loops, names) |source, name| {
            if (source.keeps_unmatched) _ = try self.add(try self.add(parent, &.{ "RIGHT-JOIN ", name }), &.{ "SCAN ", name });
        }
        try self.exprs(selected.constant_terms, parent);
        for (selected.loops) |source| try self.sourceExprs(source, parent);
        try self.exprs(selected.columns, parent);
        if (selected.aggregation) |aggregation| {
            try self.exprs(aggregation.keys, parent);
            for (aggregation.calls.items) |call| {
                try self.exprs(call.call.args, parent);
                if (call.call.filter) |filter| try self.expr(filter, parent);
            }
        }
        if (selected.having) |having| try self.expr(having, parent);
        // グループと DISTINCT は、インデックスの順に読めるときもハッシュ表で集める
        if (selected.aggregation) |aggregation| if (aggregation.keys.len > 0) {
            _ = try self.add(parent, &.{"USE TEMP B-TREE FOR GROUP BY"});
        };
        if (selected.is_distinct) _ = try self.add(parent, &.{"USE TEMP B-TREE FOR DISTINCT"});
    }

    fn loop(self: *Explainer, target: *const Query, selected: *const Core, source: *const Source, name: []const u8, parent: i64) Error!void {
        const join = if (source.is_left) " LEFT-JOIN" else "";
        switch (source.scan) {
            .table => try self.table(target, selected, source, name, join, parent),
            .rows => |*rows_scan| {
                if (rows_scan.path.kind == .hash) {
                    _ = try self.add(parent, &.{ "SEARCH ", name, " USING AUTOMATIC COVERING INDEX (", try self.hashed(source, rows_scan.path), ")", join });
                } else if (rows_scan.function != null) {
                    _ = try self.add(parent, &.{ "SCAN ", name, " VIRTUAL TABLE", join });
                } else _ = try self.add(parent, &.{ "SCAN ", name, join });
            },
            .row => {},
        }
    }

    fn table(self: *Explainer, target: *const Query, selected: *const Core, source: *const Source, name: []const u8, join: []const u8, parent: i64) Error!void {
        const scan = &source.scan.table;
        const path = scan.path;
        // min / max は端の 1 行だけを読む
        const reads_edge = selected.stops_after_match;
        switch (path.kind) {
            .full => _ = try self.add(parent, &.{ if (reads_edge) "SEARCH " else "SCAN ", name, join }),
            .rowid_equal => _ = try self.add(parent, &.{ "SEARCH ", name, " USING INTEGER PRIMARY KEY (rowid=?)", join }),
            .rowid_range => _ = try self.add(parent, &.{ "SEARCH ", name, " USING INTEGER PRIMARY KEY (", try self.range(scan.table, null, path), ")", join }),
            .rowid_union => {
                const top = try self.add(parent, &.{"MULTI-INDEX OR"});
                for (path.branches, 1..) |branch, i| {
                    const item = try self.add(top, &.{ "INDEX ", try self.decimal(i) });
                    const index = branch.index orelse {
                        _ = try self.add(item, &.{ "SEARCH ", name, " USING INTEGER PRIMARY KEY (rowid=?)" });
                        continue;
                    };
                    _ = try self.add(item, &.{ "SEARCH ", name, " USING INDEX ", index.name, " (", columnName(scan.table, index.columns[0].column), "=?)" });
                }
            },
            .index => {
                const index = path.index.?;
                const constraints = try self.range(scan.table, index, path);
                const verb = if (constraints.len > 0 or reads_edge) "SEARCH " else "SCAN ";
                const terms = if (constraints.len > 0) try std.mem.concat(self.arena, u8, &.{ " (", constraints, ")" }) else "";
                if (index.isClustered()) {
                    // WITHOUT ROWID の表の本体は、主キーの順に並んだ表そのもの
                    const using = if (constraints.len > 0) " USING PRIMARY KEY" else "";
                    _ = try self.add(parent, &.{ verb, name, using, terms, join });
                    return;
                }
                // UPDATE と DELETE は、対象の行を書き換えるときに表の行も読む
                const covering = if (!target.finds_target_rows and planner.coversUsedColumns(source, index)) "COVERING " else "";
                _ = try self.add(parent, &.{ verb, name, " USING ", covering, "INDEX ", index.name, terms, join });
            },
            // ハッシュ表は rowid を持つだけなので、行は表から読む
            .hash => _ = try self.add(parent, &.{ "SEARCH ", name, " USING AUTOMATIC INDEX (", try self.hashed(source, path), ")", join }),
        }
    }

    /// `a=? AND b>?` のように、等値条件と範囲条件の列を並べる
    fn range(self: *Explainer, table_definition: *const schema.Table, index: ?*const schema.Index, path: source_module.Path) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        const columns: []const schema.IndexColumn = if (index) |known| known.columns else &.{};
        for (columns[0..path.equalities.len]) |column| try self.term(&text, columnName(table_definition, column.column), "=?");
        const bounded = if (path.equalities.len < columns.len) columns[path.equalities.len].column else schema.rowid_column;
        if (path.lower != null) try self.term(&text, columnName(table_definition, bounded), ">?");
        if (path.upper != null) try self.term(&text, columnName(table_definition, bounded), "<?");
        return text.items;
    }

    fn hashed(self: *Explainer, source: *const Source, path: source_module.Path) Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        for (path.equalities) |equality| {
            const own = equality.own;
            const name = if (own.* == .column and own.column.index != schema.rowid_column) source.columns[own.column.index].name else "rowid";
            try self.term(&text, name, "=?");
        }
        return text.items;
    }

    fn term(self: *Explainer, text: *std.ArrayList(u8), column: []const u8, operator: []const u8) Error!void {
        if (text.items.len > 0) try text.appendSlice(self.arena, " AND ");
        try text.appendSlice(self.arena, column);
        try text.appendSlice(self.arena, operator);
    }

    fn sourceExprs(self: *Explainer, source: *const Source, parent: i64) Error!void {
        switch (source.scan) {
            .table => |*scan| {
                const path = scan.path;
                for (path.equalities) |equality| {
                    if (equality.expr) |known| try self.expr(known, parent);
                    try self.exprs(equality.list, parent);
                    if (equality.subquery) |subquery| try self.nested(subquery, "LIST", parent);
                }
                for ([_]?source_module.Bound{ path.lower, path.upper }) |bound| if (bound) |known| try self.expr(known.expr, parent);
                for (path.branches) |branch| try self.expr(branch.expr, parent);
            },
            .rows => |*rows_scan| if (rows_scan.function) |function| try self.exprs(function.args, parent),
            .row => {},
        }
        try self.exprs(source.on_terms, parent);
        try self.exprs(source.where_terms, parent);
    }

    fn exprs(self: *Explainer, items: []const *Expr, parent: i64) Error!void {
        for (items) |item| try self.expr(item, parent);
    }

    /// 式の中の副問い合わせを示す
    fn expr(self: *Explainer, item: *const Expr, parent: i64) Error!void {
        switch (item.*) {
            .scalar_select, .exists => |subquery| try self.nested(subquery, "SCALAR", parent),
            .in_select => |in| {
                try self.expr(in.operand, parent);
                try self.nested(in.subquery, "LIST", parent);
            },
            .unary => |unary| try self.expr(unary.operand, parent),
            .binary => |binary| {
                try self.expr(binary.left, parent);
                try self.expr(binary.right, parent);
            },
            .in_list => |in| {
                try self.expr(in.operand, parent);
                try self.exprs(in.list, parent);
            },
            .case => |case| {
                if (case.operand) |operand| try self.expr(operand, parent);
                for (case.branches) |branch| {
                    try self.expr(branch.when, parent);
                    try self.expr(branch.then, parent);
                }
                if (case.otherwise) |otherwise| try self.expr(otherwise, parent);
            },
            .cast => |cast| try self.expr(cast.operand, parent),
            .collate => |collate| try self.expr(collate.operand, parent),
            .call => |call| try self.exprs(call.args, parent),
            .row => |items| try self.exprs(items, parent),
            .raise => |raise| if (raise.message) |message| try self.expr(message, parent),
            .literal, .parameter, .name, .column, .group_value => {},
        }
    }

    fn nested(self: *Explainer, item: *const ast.Subquery, kind: []const u8, parent: i64) Error!void {
        for (self.shown.items) |known| if (known == item) return;
        try self.shown.append(self.arena, item);
        const target = item.query.?;
        const id = try self.add(parent, &.{});
        try self.query(target, id);
        self.subquery_count += 1;
        const correlated = if (target.is_correlated) "CORRELATED " else "";
        try self.relabel(id, &.{ correlated, kind, " SUBQUERY ", try self.decimal(self.subquery_count) });
    }
};

fn columnName(table: *const schema.Table, column: ?u16) []const u8 {
    const known = column orelse return "<expr>";
    if (known == schema.rowid_column) return "rowid";
    return table.columns[known].name;
}
