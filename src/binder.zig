const std = @import("std");
const build_options = @import("build_options");
const aggregate = @import("aggregate.zig");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const eval = @import("eval.zig");
const functions = @import("functions.zig");
const json = @import("json.zig");
const pragma = @import("pragma.zig");
const os = @import("os.zig");
const parser_module = @import("parser.zig");
const planner = @import("planner.zig");
const schema = @import("schema.zig");
const select_module = @import("select.zig");
const source_module = @import("source.zig");
const value_module = @import("value.zig");
const window = @import("window.zig");
const Context = @import("context.zig").Context;
const Allocator = std.mem.Allocator;
const ColumnInfo = source_module.ColumnInfo;
const Core = select_module.Core;
const Error = os.Error;
const Expr = ast.Expr;
const Query = select_module.Query;
const Source = source_module.Source;
const rowid_column = schema.rowid_column;

/// 名前を探す範囲。1 つの SELECT に 1 つ対応する
pub const Scope = struct {
    parent: ?*Scope = null,
    query: ?*Query = null,
    sources: []*Source = &.{},
    /// WHERE や ORDER BY から別名で参照できる結果の列
    result: []const ast.ResultColumn = &.{},
    aggregation: ?*select_module.Aggregation = null,
    /// 集約後の行を対象とする式 (結果の列、HAVING、ORDER BY) を解決中か
    is_after_grouping: bool = false,
    is_in_aggregate: bool = false,
    windows: ?*window.Stage = null,
    /// ウィンドウ関数を計算する前の行を対象とする式 (引数、OVER の中、HAVING) を解決中か
    is_before_windows: bool = false,
    /// ORDER BY を解決中か
    is_ordering: bool = false,
    /// SELECT の WHERE を解決中か。集約関数のエラーの文言が変わる
    is_filtering: bool = false,
    /// これまでに参照した sources のビット集合
    used_mask: u64 = 0,
    /// これまでに解決した FROM 句で、最後の RIGHT JOIN の位置。なければ 0
    right_join: usize = 0,
    restriction: Restriction = .none,
};

/// 表やインデックスの定義に書いた式で、使えないもの
pub const Restriction = enum { none, no_subqueries, deterministic };

const CteScope = struct {
    parent: ?*const CteScope,
    tables: []const ast.CommonTable,
    /// 解決中の再帰 CTE
    recursion: ?struct { name: []const u8, rows: *const []const []const value_module.Value, columns: []ColumnInfo, uses: *usize } = null,
};

/// 定義を解決している途中の CTE。自分を参照する定義を見つけるためにたどる
const ResolvingCte = struct {
    table: *const ast.CommonTable,
    parent: ?*const ResolvingCte,
};

pub const Binder = struct {
    ctx: *Context,
    arena: Allocator,
    schema: *const schema.Schema,
    parameters: *parser_module.Parameters,
    scope: ?*Scope = null,
    ctes: ?*const CteScope = null,
    resolving_ctes: ?*const ResolvingCte = null,
    nesting: u32 = 0,
    /// ビューかトリガーの定義を束縛しているか。SQLite と同じく、見つからない表の名前に `main.` を付ける
    is_in_definition: bool = false,
    /// 文が読み取るテーブル
    read_tables: std.ArrayList(*const schema.Table) = .empty,

    fn create(self: *Binder, expr: Expr) Error!*Expr {
        const node = try self.arena.create(Expr);
        node.* = expr;
        return node;
    }

    /// 保存された SQL の断片を解析し直す
    pub fn parseExpression(self: *Binder, text: []const u8) Error!*Expr {
        var parser = parser_module.Parser.init(self.arena, text, self.parameters);
        return parser.expression() catch |err| self.ctx.parseFailure(&parser, err);
    }

    /// 表の定義に書いた式を、その表の行だけを参照する式として解決する
    pub fn bindDefinition(self: *Binder, source: *Source, text: []const u8, restriction: Restriction) Error!*Expr {
        const saved = self.scope;
        defer self.scope = saved;
        var scope: Scope = .{ .sources = try self.arena.dupe(*Source, &.{source}), .restriction = restriction };
        self.scope = &scope;
        const expr = try self.parseExpression(text);
        try self.bind(expr);
        return expr;
    }

    pub fn parseSelect(self: *Binder, text: []const u8) Error!*ast.Select {
        var parser = parser_module.Parser.init(self.arena, text, self.parameters);
        return parser.select() catch |err| self.ctx.parseFailure(&parser, err);
    }

    pub fn columnExpr(self: *Binder, source: *Source, index: u16) Error!*Expr {
        return self.create(.{ .column = .{ .source = source, .index = index } });
    }

    /// 返り値は leaveWith に渡す
    pub fn enterWith(self: *Binder, with: ?*const ast.With) Error!?*const CteScope {
        const saved = self.ctes;
        const definition = with orelse return saved;
        const scope = try self.arena.create(CteScope);
        scope.* = .{ .parent = saved, .tables = definition.tables };
        self.ctes = scope;
        return saved;
    }

    pub fn leaveWith(self: *Binder, saved: ?*const CteScope) void {
        self.ctes = saved;
    }

    // ---- 名前解決 ----

    const Found = struct { source_position: usize, index: u16 };

    fn findInSources(self: *Binder, sources: []*Source, table: ?[]const u8, name: []const u8) Error!?Found {
        var found: ?Found = null;
        for (sources, 0..) |source, position| {
            for (source.columns, 0..) |*column, index| {
                if (if (table) |wanted| !belongsTo(source, column, wanted) else column.is_hidden) continue;
                if (!std.ascii.eqlIgnoreCase(column.name, name)) continue;
                if (found != null) {
                    return self.ctx.fail("ambiguous column name: {s}{s}{s}", .{ table orelse "", if (table != null) "." else "", name });
                }
                found = .{ .source_position = position, .index = @intCast(index) };
                if (!source.is_group) break;
            }
        }
        if (found != null or !schema.isRowidName(name)) return found;
        for (sources, 0..) |source, position| {
            if (table) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, source.alias)) continue;
            if (!source.has_rowid) continue;
            // UPSERT の excluded のように列が全て隠れている表は、修飾なしでは指せない
            const is_reachable = table != null or for (source.columns) |column| {
                if (!column.is_hidden) break true;
            } else false;
            if (!is_reachable) continue;
            if (found != null) return self.ctx.fail("ambiguous column name: {s}", .{name});
            found = .{ .source_position = position, .index = rowid_column };
        }
        return found;
    }

    fn belongsTo(source: *const Source, column: *const ColumnInfo, table: []const u8) bool {
        return std.ascii.eqlIgnoreCase(if (source.is_group) column.table else source.alias, table);
    }

    fn tableOf(source: *const Source) ?*const schema.Table {
        return switch (source.scan) {
            .table => |scan| scan.table,
            .row => |row| row.table,
            .rows => null,
        };
    }

    fn findVisibleColumn(source: *const Source, name: []const u8) ?u16 {
        for (source.columns, 0..) |column, i| {
            if (!column.is_hidden and std.ascii.eqlIgnoreCase(column.name, name)) return @intCast(i);
        }
        return null;
    }

    /// 表の名前を付けずに参照したときの値。まとめられた列があれば、左から順に NULL でない値を探す
    fn visibleColumn(self: *Binder, source: *Source, index: u16) Error!*Expr {
        const own = try self.columnExpr(source, index);
        const merged = source.columns[index].merged.items;
        if (merged.len == 0) return own;
        const args = try self.arena.alloc(*Expr, merged.len + 1);
        args[0] = own;
        for (merged, args[1..]) |other, *arg| arg.* = try self.columnExpr(other.source, other.index);
        return self.create(.{ .call = .{ .name = "coalesce", .args = args, .is_merged_column = true } });
    }

    fn bindName(self: *Binder, expr: *Expr) Error!void {
        const name = expr.name;
        const schema_name: []const u8 = if (name.table) |table| self.ctx.schemaOf(table) orelse "" else "";
        const is_outside_main = schema_name.len > 0 and !parser_module.Parser.isMain(schema_name);
        var current = if (is_outside_main) null else self.scope;
        while (current) |scope| : (current = scope.parent) {
            if (try self.findInSources(scope.sources, name.table, name.column)) |found| {
                if (self.ctx.column_mentions) |mentions| try mentions.note(self.arena, tableOf(scope.sources[found.source_position]), found.index, name.column);
                self.markCorrelated(scope);
                if (name.table != null or found.index == rowid_column) {
                    expr.* = try self.columnOf(scope, found.source_position, found.index);
                    return;
                }
                expr.* = (try self.visibleColumn(scope.sources[found.source_position], found.index)).*;
                const saved = self.scope;
                defer self.scope = saved;
                self.scope = scope;
                return self.bind(expr);
            }
            if (name.table != null) continue;
            for (scope.result) |column| {
                const alias = column.alias orelse continue;
                if (!std.ascii.eqlIgnoreCase(alias, name.column)) continue;
                self.markCorrelated(scope);
                const copy = try self.copyResult(column);
                if (scope.is_in_aggregate and containsAggregate(copy)) return self.ctx.fail("misuse of aliased aggregate {s}", .{alias});
                expr.* = copy.*;
                const saved = self.scope;
                defer self.scope = saved;
                self.scope = scope;
                // 別名が自分自身を指すときに無限に展開しない
                const result = scope.result;
                defer scope.result = result;
                scope.result = &.{};
                return self.bind(expr);
            }
        }
        if (name.table) |table| return self.ctx.fail("no such column: {s}{s}{s}.{s}", .{ schema_name, if (schema_name.len > 0) "." else "", table, name.column });
        if (name.is_quoted) {
            expr.* = .{ .literal = .{ .text = name.column } };
        } else if (std.ascii.eqlIgnoreCase(name.column, "true")) {
            expr.* = .{ .literal = .{ .int = 1 } };
        } else if (std.ascii.eqlIgnoreCase(name.column, "false")) {
            expr.* = .{ .literal = .{ .int = 0 } };
        } else return self.ctx.fail("no such column: {s}", .{name.column});
    }

    fn markCorrelated(self: *Binder, resolved: *const Scope) void {
        var current = self.scope;
        while (current) |scope| : (current = scope.parent) {
            if (scope == resolved) return;
            if (scope.query) |query| query.is_correlated = true;
        }
    }

    /// 保存されていない列を読むなら、値を求める式も用意する
    fn useColumn(self: *Binder, source: *Source, index: u16) Error!void {
        if (index == rowid_column) return;
        const was_used = source.columns[index].is_used;
        source.columns[index].is_used = true;
        if (source.scan != .table) return;
        const scan = &source.scan.table;
        const column = &scan.table.columns[index];
        if (!column.isVirtual() or scan.computed[index] != null) return;
        if (was_used) return self.ctx.fail("generated column loop on \"{s}\"", .{column.name});
        scan.computed[index] = try self.bindDefinition(source, column.generated.?.text, .deterministic);
    }

    fn columnOf(self: *Binder, scope: *Scope, position: usize, index: u16) Error!Expr {
        const source = scope.sources[position];
        scope.used_mask |= @as(u64, 1) << @intCast(position);
        try self.useColumn(source, index);
        if (scope.is_in_aggregate) return .{ .column = .{ .source = source, .index = index } };
        return self.afterWindows(scope, if (scope.is_after_grouping) try self.bareColumn(scope.aggregation.?, source, index) else .{ .column = .{ .source = source, .index = index } });
    }

    fn bareColumn(self: *Binder, aggregation: *select_module.Aggregation, source: *Source, index: u16) Error!Expr {
        const bare = for (aggregation.bare.items) |existing| {
            if (existing.source == source and existing.index == index) break existing;
        } else added: {
            const added = try self.arena.create(select_module.BareColumn);
            added.* = .{ .source = source, .index = index };
            try aggregation.bare.append(self.arena, added);
            break :added added;
        };
        return .{ .group_value = .{
            .value = &bare.value,
            .affinity = source.columnAffinity(index),
            .collation = .{ .collation = source.columnCollation(index), .is_explicit = false },
            .is_json = index != rowid_column and source.columns[index].is_json,
        } };
    }

    // ---- ウィンドウ関数 ----

    /// ウィンドウ関数の計算後に使う値なら、計算前の行から取り出しておく
    fn afterWindows(self: *Binder, scope: *Scope, expr: Expr) Error!Expr {
        const stage = scope.windows orelse return expr;
        if (scope.is_before_windows) return expr;
        const position = try self.windowColumn(stage, &expr);
        return .{ .group_value = .{
            .value = &stage.columns.items[position].value,
            .affinity = eval.affinityOf(&expr),
            .collation = eval.collationOf(&expr),
            .is_json = isJson(&expr),
            .is_computed = expr == .group_value and expr.group_value.is_computed,
        } };
    }

    fn windowColumn(self: *Binder, stage: *window.Stage, expr: *const Expr) Error!usize {
        for (stage.columns.items, 0..) |column, i| {
            const source = column.source orelse continue;
            const is_same = switch (expr.*) {
                .column => |wanted| source.* == .column and source.column.source == wanted.source and source.column.index == wanted.index,
                .group_value => |wanted| source.* == .group_value and source.group_value.value == wanted.value,
                else => source == expr,
            };
            if (is_same) return i;
        }
        return self.addWindowColumn(stage, try self.create(expr.*));
    }

    fn addWindowColumn(self: *Binder, stage: *window.Stage, source: ?*Expr) Error!usize {
        const column = try self.arena.create(window.Column);
        column.* = .{ .source = source };
        try stage.columns.append(self.arena, column);
        return stage.columns.items.len - 1;
    }

    /// 結果の列の別名を通して OVER の中から参照された値を、計算前の式に戻す
    fn beforeWindows(self: *Binder, expr: *Expr) Error!void {
        const scope = self.scope orelse return;
        const stage = scope.windows orelse return;
        if (!scope.is_before_windows) return;
        for (stage.columns.items) |column| if (&column.value == expr.group_value.value) {
            const source = column.source orelse return self.ctx.fail("misuse of aliased window function", .{});
            expr.* = source.*;
            return;
        };
    }

    fn bindWindowCall(self: *Binder, expr: *Expr, over: *const ast.Window) Error!void {
        const call = expr.call;
        const kind = try window.kindOf(self.ctx, &call) orelse {
            if (functions.find(call.name, call.args.len) == .missing) return self.ctx.fail("no such function: {s}", .{call.name});
            return self.ctx.fail("{s}() may not be used as a window function", .{call.name});
        };
        if (call.order_by.len > 0) return self.ctx.fail("ORDER BY may not be used with non-aggregate {s}()", .{call.name});
        const scope = self.scope orelse return self.ctx.fail("misuse of window function {s}()", .{call.name});
        const stage = scope.windows orelse return self.ctx.fail("misuse of window function {s}()", .{call.name});
        if (scope.is_before_windows or scope.is_in_aggregate) return self.ctx.fail("misuse of window function {s}()", .{call.name});
        if (call.is_distinct) return self.ctx.fail("DISTINCT is not supported for window functions", .{});
        if (call.filter != null and !kind.isAggregate()) return self.ctx.fail("FILTER clause may only be used with aggregate window functions", .{});

        scope.is_before_windows = true;
        defer scope.is_before_windows = false;
        const definition = try self.resolveWindow(stage.named, over.*);
        const function = try self.arena.create(window.Function);
        const args = try self.arena.alloc(usize, call.args.len);
        try self.bindAll(call.args);
        if (kind.isAggregate() and kind.aggregate.returnsJson()) {
            const embedded = &call.args[call.args.len - 1];
            embedded.* = try self.toJson(embedded.*);
        }
        for (call.args, args) |arg, *position| position.* = try self.windowColumn(stage, arg);
        if (call.filter) |filter| try self.bind(filter);
        const target = try self.windowFor(stage, definition);
        function.* = .{
            .kind = kind,
            .args = args,
            .filter = if (call.filter) |filter| try self.windowColumn(stage, filter) else null,
            .result = try self.addWindowColumn(stage, null),
            .collation = if (call.args.len > 0) if (eval.collationOf(call.args[0])) |use| use.collation else .binary else .binary,
            .frame = definition.frame orelse .{},
        };
        if (function.frame.unit == .range and target.keys.len - target.partition_count != 1) {
            for ([_]ast.Frame.Bound{ function.frame.start, function.frame.end }) |bound| if (bound == .preceding or bound == .following)
                return self.ctx.fail("RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression", .{});
        }
        try target.functions.append(self.arena, function);
        expr.* = .{ .group_value = .{
            .value = &stage.columns.items[function.result].value,
            .collation = eval.explicitCollationOf(call.args),
            .is_json = kind.isAggregate() and kind.aggregate.returnsJson(),
            .is_computed = true,
        } };
    }

    /// 名前付きウィンドウの内容を補う。元にできるのは、自分より前に定義されたものだけ
    fn resolveWindow(self: *Binder, named: []const ast.Window, definition: ast.Window) Error!ast.Window {
        const base_name = definition.base orelse return definition;
        var position = named.len;
        while (position > 0) {
            position -= 1;
            if (std.ascii.eqlIgnoreCase(named[position].name, base_name)) break;
        } else return self.ctx.fail("no such window: {s}", .{base_name});
        const base = try self.resolveWindow(named[0..position], named[position]);
        if (definition.is_reference) return base;
        const overridden: ?[]const u8 = if (definition.partition.len > 0)
            "PARTITION clause"
        else if (base.order_by.len > 0 and definition.order_by.len > 0)
            "ORDER BY clause"
        else if (base.frame != null)
            "frame specification"
        else
            null;
        if (overridden) |part| return self.ctx.fail("cannot override {s} of window: {s}", .{ part, base_name });
        return .{
            .partition = base.partition,
            .order_by = if (base.order_by.len > 0) base.order_by else definition.order_by,
            .frame = definition.frame,
        };
    }

    /// 区切り方と並べ方が同じウィンドウがあれば、それを使う
    fn windowFor(self: *Binder, stage: *window.Stage, definition: ast.Window) Error!*window.Window {
        const keys = try self.arena.alloc(select_module.SortKey, definition.partition.len + definition.order_by.len);
        for (definition.partition, keys[0..definition.partition.len]) |expr, *key| key.* = try self.windowKey(stage, .{ .expr = expr });
        for (definition.order_by, keys[definition.partition.len..]) |term, *key| key.* = try self.windowKey(stage, term);
        if (definition.frame) |frame| for ([_]ast.Frame.Bound{ frame.start, frame.end }) |bound| switch (bound) {
            .preceding, .following => |distance| {
                const scope = self.scope;
                defer self.scope = scope;
                self.scope = null;
                // 列を参照する式は、実行時に範囲の誤りとする
                self.bind(distance) catch |err| if (err == error.Sql) {
                    distance.* = .{ .literal = .null };
                } else return err;
            },
            else => {},
        };
        for (stage.windows.items) |existing| {
            if (existing.partition_count != definition.partition.len or existing.keys.len != keys.len) continue;
            for (existing.keys, keys) |a, b| {
                if (!std.meta.eql(a, b)) break;
            } else return existing;
        }
        const added = try self.arena.create(window.Window);
        added.* = .{ .keys = keys, .partition_count = definition.partition.len };
        try stage.windows.append(self.arena, added);
        return added;
    }

    fn windowKey(self: *Binder, stage: *window.Stage, term: ast.OrderTerm) Error!select_module.SortKey {
        try self.bind(term.expr);
        return .{
            .column = try self.windowColumn(stage, term.expr),
            .expr = null,
            .collation = if (eval.collationOf(term.expr)) |use| use.collation else .binary,
            .is_descending = term.is_descending,
            .nulls_first = term.nullsComeFirst(),
        };
    }

    // ---- JSON ----

    /// 値が必ず JSON の文字列か NULL になる式か
    fn isJson(expr: *const Expr) bool {
        if (!build_options.json) return false;
        return switch (expr.*) {
            .literal => |literal| literal == .null,
            .column => |column| column.index != rowid_column and column.source.columns[column.index].is_json,
            .group_value => |group| group.is_json,
            .scalar_select => |subquery| subquery.query.?.columns[0].is_json,
            .call => |call| if (call.function) |function| json.returnsJson(function) else false,
            else => false,
        };
    }

    /// JSON に埋め込むため、JSON の文字列か NULL を返す式に直す
    fn toJson(self: *Binder, expr: *Expr) Error!*Expr {
        if (!build_options.json or isJson(expr)) return expr;
        switch (expr.*) {
            .column => |column| if (column.source.scan == .rows and column.source.scan.rows.function != null) {
                if (column.index == @intFromEnum(json.RowColumn.value)) return self.columnExpr(column.source, @intFromEnum(json.RowColumn.raw));
            },
            .case => |case| {
                const branches = try self.arena.dupe(ast.Branch, case.branches);
                for (branches) |*branch| branch.then = try self.toJson(branch.then);
                const otherwise = if (case.otherwise) |otherwise| try self.toJson(otherwise) else null;
                return self.create(.{ .case = .{ .operand = case.operand, .branches = branches, .otherwise = otherwise } });
            },
            .call => |call| {
                const function = call.function.?;
                const is_extract = json.isExtract(function);
                if (is_extract or function.form != .scalar) {
                    var copy = call;
                    if (is_extract) copy.function = &json.extract_json else copy.args = try self.arena.dupe(*Expr, call.args);
                    if (!is_extract) for (copy.args, 0..) |*arg, i| {
                        const is_condition = function.form == .iif and i % 2 == 0 and i + 1 < copy.args.len;
                        if (!is_condition) arg.* = try self.toJson(arg.*);
                    };
                    return self.create(.{ .call = copy });
                }
            },
            else => {},
        }
        return self.create(.{ .call = .{ .name = json.to_json.name, .args = try self.arena.dupe(*Expr, &.{expr}), .function = &json.to_json } });
    }

    /// 結果の列を別の場所で使うための複製。元の式は解決済みかもしれないので、文字列から解析し直す
    fn copyResult(self: *Binder, column: ast.ResultColumn) Error!*Expr {
        switch (column.expr.*) {
            .name, .column, .literal, .group_value => return self.create(column.expr.*),
            .call => |call| if (call.is_merged_column) return self.create(column.expr.*),
            else => {},
        }
        const count = self.parameters.count;
        defer self.parameters.count = count;
        self.parameters.count = column.first_parameter;
        return self.parseExpression(column.text);
    }

    pub fn bindAll(self: *Binder, exprs: []const *Expr) Error!void {
        for (exprs) |expr| try self.bind(expr);
    }

    pub fn bind(self: *Binder, expr: *Expr) Error!void {
        switch (expr.*) {
            .literal, .parameter => {},
            .group_value => try self.beforeWindows(expr),
            .name => try self.bindName(expr),
            .column => |column| {
                const scope = self.scope orelse return;
                const position = std.mem.findScalar(*Source, scope.sources, column.source) orelse return;
                expr.* = try self.columnOf(scope, position, column.index);
            },
            .unary => |unary| try self.bind(unary.operand),
            .binary => |*binary| {
                try self.bind(binary.left);
                try self.bind(binary.right);
                if (binary.op.isComparison()) binary.comparison = try self.compare(binary.left, binary.right);
            },
            .in_list => |*in| {
                // SQLite は空の IN の左辺を解決しない。存在しない列を書いてもエラーにならない
                if (in.list.len == 0) {
                    expr.* = .{ .literal = .{ .int = @intFromBool(in.is_negated) } };
                    return;
                }
                try self.bind(in.operand);
                try self.bindAll(in.list);
                if (in.operand.* == .row) return self.expandRowIn(expr);
                in.comparison = eval.comparisonOf(eval.affinityOf(in.operand), null, eval.collationOf(in.operand), null);
            },
            .in_select => |*in| {
                try self.bind(in.operand);
                try self.bindSubquery(in.subquery);
                const columns = in.subquery.query.?.columns;
                const width = if (in.operand.* == .row) in.operand.row.len else 1;
                if (columns.len != width) return self.ctx.fail("sub-select returns {d} columns - expected {d}", .{ columns.len, width });
                const comparisons = try self.arena.alloc(ast.Comparison, width);
                for (comparisons, columns, 0..) |*comparison, column, i| {
                    comparison.* = eval.comparisonWithColumn(if (in.operand.* == .row) in.operand.row[i] else in.operand, column);
                }
                in.comparisons = comparisons;
            },
            .exists => |subquery| try self.bindSubquery(subquery),
            .scalar_select => |subquery| {
                try self.bindSubquery(subquery);
            },
            .case => |*case| {
                if (case.operand) |operand| try self.bind(operand);
                for (case.branches) |*branch| {
                    try self.bind(branch.when);
                    try self.bind(branch.then);
                    if (case.operand) |operand| branch.comparison = try self.compare(operand, branch.when);
                }
                if (case.otherwise) |otherwise| try self.bind(otherwise);
            },
            .cast => |cast| try self.bind(cast.operand),
            .collate => |collate| try self.bind(collate.operand),
            .call => try self.bindCall(expr),
            .row => |items| try self.bindAll(items),
            .raise => |raise| if (raise.message) |message| try self.bind(message),
        }
    }

    fn compare(self: *Binder, left: *const Expr, right: *const Expr) Error!ast.Comparison {
        if (left.* == .row) {
            const width = switch (right.*) {
                .row => |items| items.len,
                .scalar_select => |subquery| subquery.query.?.columns.len,
                else => 0,
            };
            if (width != left.row.len) return self.ctx.fail("row value misused", .{});
        } else for ([_]*const Expr{ left, right }) |side| {
            if (side.* == .row) return self.ctx.fail("row value misused", .{});
            if (side.* == .scalar_select and side.scalar_select.query.?.columns.len != 1)
                return self.ctx.fail("sub-select returns {d} columns - expected 1", .{side.scalar_select.query.?.columns.len});
        }
        return eval.comparisonOf(eval.affinityOf(left), eval.affinityOf(right), eval.collationOf(left), eval.collationOf(right));
    }

    /// (a, b) IN ((1, 2), (3, 4)) を OR の連なりに直す
    fn expandRowIn(self: *Binder, expr: *Expr) Error!void {
        const in = expr.in_list;
        var result: ?*Expr = null;
        for (in.list) |item| {
            const comparison = try self.compare(in.operand, item);
            const equal = try self.create(.{ .binary = .{ .op = .equal, .left = in.operand, .right = item, .comparison = comparison } });
            result = if (result) |left| try self.create(.{ .binary = .{ .op = .@"or", .left = left, .right = equal } }) else equal;
        }
        const combined = result orelse return;
        expr.* = if (in.is_negated) .{ .unary = .{ .op = .not, .operand = combined } } else combined.*;
    }

    fn bindSubquery(self: *Binder, subquery: *ast.Subquery) Error!void {
        if (subquery.query != null) return;
        const scope = self.scope;
        if (scope) |outer| if (outer.restriction != .none) return self.ctx.fail("subqueries prohibited in table definitions", .{});
        const saved_mask = if (scope) |outer| outer.used_mask else 0;
        if (scope) |outer| outer.used_mask = 0;
        subquery.query = try self.compileSelect(subquery.select);
        if (scope) |outer| {
            subquery.outer_mask = outer.used_mask;
            outer.used_mask |= saved_mask;
        }
    }

    fn bindCall(self: *Binder, expr: *Expr) Error!void {
        const call = &expr.call;
        if (call.function != null) return self.bindAll(call.args);
        if (call.over) |over| return self.bindWindowCall(expr, over);
        if (window.isName(call.name)) return self.ctx.fail("misuse of window function {s}()", .{call.name});
        if (aggregate.kindOf(call)) |kind| return self.bindAggregate(expr, kind);
        if (call.filter != null) return self.ctx.fail("FILTER may not be used with non-aggregate {s}()", .{call.name});
        switch (functions.find(call.name, call.args.len)) {
            .found => |function| call.function = function,
            .wrong_argument_count => return self.ctx.fail("wrong number of arguments to function {s}()", .{call.name}),
            .missing => return self.ctx.fail("no such function: {s}", .{call.name}),
        }
        if (call.order_by.len > 0) return self.ctx.fail("ORDER BY may not be used with non-aggregate {s}()", .{call.name});
        if (call.is_star) return self.ctx.fail("wrong number of arguments to function {s}()", .{call.name});
        if (self.scope) |scope| if (scope.restriction == .deterministic and !functions.isDeterministic(call.function.?))
            return self.ctx.fail("non-deterministic functions prohibited in table definitions", .{});
        try self.bindAll(call.args);
        for (call.args) |arg| {
            if (arg.* == .scalar_select and arg.scalar_select.query.?.columns.len != 1) return self.ctx.fail("sub-select returns {d} columns - expected 1", .{arg.scalar_select.query.?.columns.len});
            if (call.collation == .binary) if (eval.collationOf(arg)) |use| {
                call.collation = use.collation;
            };
        }
        if (build_options.json) for (call.args, 0..) |*arg, i| {
            if (json.embedsArgument(call.function.?, i)) arg.* = try self.toJson(arg.*);
        };
    }

    fn bindAggregate(self: *Binder, expr: *Expr, kind: aggregate.Kind) Error!void {
        const call = expr.call;
        if (!aggregate.acceptsArguments(kind, &call) or (call.is_star and kind != .count))
            return self.ctx.fail("wrong number of arguments to function {s}()", .{call.name});
        const scope = self.scope orelse return self.ctx.fail("misuse of aggregate function {s}()", .{call.name});
        const is_misplaced = scope.is_filtering or scope.is_ordering and scope.aggregation == null;
        // 入れ子の集約は、内側の集約のエラーとして知らせる
        if (is_misplaced and !anyContains(call.args, .aggregate)) return self.ctx.fail("misuse of aggregate: {s}()", .{call.name});
        if (!scope.is_after_grouping or scope.is_in_aggregate) return self.ctx.fail("misuse of aggregate function {s}()", .{call.name});
        if (call.is_distinct and call.args.len != 1) return self.ctx.fail("DISTINCT aggregates must have exactly one argument", .{});
        scope.is_in_aggregate = true;
        defer scope.is_in_aggregate = false;
        const item = try self.arena.create(select_module.AggregateCall);
        item.* = .{ .kind = kind, .call = call };
        const order_keys = try self.arena.alloc(select_module.SortKey, call.order_by.len);
        for (call.order_by, order_keys) |term, *key| {
            try self.bind(term.expr);
            key.* = .{
                .column = null,
                .expr = term.expr,
                .collation = if (eval.collationOf(term.expr)) |use| use.collation else .binary,
                .is_descending = term.is_descending,
                .nulls_first = term.nullsComeFirst(),
            };
        }
        // min / max の結果は、引数を渡す順序によらない
        if (kind == .min or kind == .max) {
            item.call.order_by = &.{};
            item.call.orders_by_argument = false;
        } else item.order_keys = order_keys;
        const query = scope.query.?;
        const saved_mask = scope.used_mask;
        const was_correlated = query.is_correlated;
        scope.used_mask = 0;
        query.is_correlated = false;
        try self.bindAll(call.args);
        if (call.args.len > 0) if (eval.collationOf(call.args[0])) |use| {
            item.call.collation = use.collation;
        };
        if (kind.returnsJson()) {
            const embedded = &call.args[call.args.len - 1];
            if (call.is_distinct) item.call.distinct_by = embedded.*;
            embedded.* = try self.toJson(embedded.*);
        }
        // SQL の規則では外側の SELECT の集約になる
        if (query.is_correlated and scope.used_mask == 0) return self.ctx.fail("aggregates of an outer query are not supported: {s}()", .{call.name});
        scope.used_mask |= saved_mask;
        query.is_correlated = query.is_correlated or was_correlated;
        if (call.filter) |filter| try self.bind(filter);
        try scope.aggregation.?.calls.append(self.arena, item);
        expr.* = try self.afterWindows(scope, .{ .group_value = .{
            .value = &item.result,
            .collation = eval.explicitCollationOf(call.args),
            .is_json = kind.returnsJson(),
            .is_computed = true,
        } });
    }

    // ---- FROM ----

    pub fn tableSource(self: *Binder, table: *const schema.Table, alias: []const u8) Error!*Source {
        const columns = try self.arena.alloc(ColumnInfo, table.columns.len);
        for (table.columns, columns) |column, *info| info.* = .{
            .name = column.name,
            .affinity = column.affinity,
            .collation = column.collation,
            .type_name = column.type_name,
        };
        const source = try self.arena.create(Source);
        source.* = .{ .ctx = self.ctx, .alias = alias, .columns = columns, .has_rowid = table.clustered == null, .scan = .{ .table = .{
            .table = table,
            .cursor = table.openCursor(&self.ctx.db.pager),
            .computed = try self.arena.alloc(?*Expr, table.columns.len),
        } } };
        @memset(source.scan.table.computed, null);
        source.scan.table.row.fields = try self.arena.alloc(@typeInfo(@TypeOf(source.scan.table.row.fields)).pointer.child, table.stored_columns.len);
        try self.read_tables.append(self.arena, table);
        return source;
    }

    /// NEW / OLD などの 1 行だけの表
    pub fn rowSource(self: *Binder, table: *const schema.Table, alias: []const u8) Error!*Source {
        const source = try self.tableSource(table, alias);
        _ = self.read_tables.pop();
        source.scan = .{ .row = .{ .rowid_alias = table.rowid_alias, .table = table } };
        return source;
    }

    pub fn querySource(self: *Binder, query: *Query, alias: []const u8) Error!*Source {
        const source = try self.arena.create(Source);
        const columns = try self.arena.dupe(ColumnInfo, query.columns);
        try query.readAsSource(self.arena);
        source.* = .{ .ctx = self.ctx, .alias = alias, .columns = columns, .scan = .{ .rows = .{ .query = query } } };
        return source;
    }

    /// 引数は、FROM 句の全ての表が揃ってから解決する
    fn pragmaName(name: []const u8) ?[]const u8 {
        const prefix = "pragma_";
        if (!std.ascii.startsWithIgnoreCase(name, prefix)) return null;
        return if (pragma.isTableFunction(name[prefix.len..])) name[prefix.len..] else null;
    }

    fn pragmaSource(self: *Binder, pragma_name: []const u8, args: []*Expr, alias: []const u8) Error!*Source {
        if (args.len > 2) return self.ctx.fail("too many arguments on pragma_{s}() - max 2", .{pragma_name});
        const function = try self.arena.create(source_module.TableFunction);
        function.* = .{ .args = args, .pragma_name = pragma_name, .storage = .init(self.ctx.gpa) };
        const names = pragma.columnNames(pragma_name, true);
        const columns = try self.arena.alloc(ColumnInfo, names.len);
        for (names, columns) |name, *info| info.* = .{ .name = name, .affinity = null };
        const source = try self.arena.create(Source);
        source.* = .{ .ctx = self.ctx, .alias = alias, .columns = columns, .scan = .{ .rows = .{ .function = function } } };
        return source;
    }

    fn functionSource(self: *Binder, name: []const u8, args: []*Expr, alias: []const u8) Error!*Source {
        if (pragmaName(name)) |pragma_name| return self.pragmaSource(pragma_name, args, alias);
        const is_tree = std.ascii.eqlIgnoreCase(name, "json_tree");
        if (!build_options.json or !is_tree and !std.ascii.eqlIgnoreCase(name, "json_each")) return self.ctx.fail("no such table: {s}", .{name});
        if (args.len == 0 or args.len > 2) return self.ctx.fail("wrong number of arguments to {s}()", .{name});
        const function = try self.arena.create(source_module.TableFunction);
        function.* = .{ .args = args, .is_recursive = is_tree, .storage = .init(self.ctx.gpa) };
        const columns = try self.arena.alloc(ColumnInfo, json.row_columns.len);
        for (json.row_columns, columns) |column, *info| {
            const is_raw = column == .raw;
            info.* = .{ .name = if (is_raw) "" else @tagName(column), .affinity = null, .is_hidden = is_raw, .is_json = is_raw };
        }
        const source = try self.arena.create(Source);
        source.* = .{ .ctx = self.ctx, .alias = alias, .columns = columns, .scan = .{ .rows = .{ .function = function } } };
        return source;
    }

    fn bindFunctionArguments(self: *Binder, scope: *Scope, source: *Source, position: usize, has_outer_join: bool) Error!void {
        if (source.scan != .rows) return;
        const function = source.scan.rows.function orelse return;
        scope.used_mask = 0;
        try self.bindAll(function.args);
        source.dependencies = scope.used_mask;
        if (has_outer_join and scope.used_mask >> @intCast(position) != 0) return self.ctx.fail("table-function argument references tables to its right", .{});
    }

    fn bindFromItem(self: *Binder, item: ast.FromItem) Error!*Source {
        const alias = item.alias orelse item.name;
        if (item.select) |select| {
            const source = try self.querySource(try self.compileSelect(select), alias);
            source.is_group = item.is_group and item.alias == null;
            return source;
        }
        if (item.args) |args| return self.functionSource(item.name, args, alias);

        var current = if (item.is_qualified) null else self.ctes;
        while (current) |ctes| : (current = ctes.parent) {
            if (ctes.recursion) |recursion| if (std.ascii.eqlIgnoreCase(recursion.name, item.name)) {
                try self.checkIndexHint(null, item.indexed_by);
                recursion.uses.* += 1;
                const source = try self.arena.create(Source);
                source.* = .{ .ctx = self.ctx, .alias = alias, .columns = try self.arena.dupe(ColumnInfo, recursion.columns), .scan = .{ .rows = .{ .shared = recursion.rows } } };
                return source;
            };
            for (ctes.tables) |*table| {
                if (!std.ascii.eqlIgnoreCase(table.name, item.name)) continue;
                var resolving = self.resolving_ctes;
                while (resolving) |entry| : (resolving = entry.parent) {
                    if (entry.table == table) return self.ctx.fail("circular reference: {s}", .{table.name});
                }
                try self.checkIndexHint(null, item.indexed_by);
                return self.querySource(try self.compileCte(ctes, table), alias);
            }
        }
        if (self.ctx.isOutsideMain(item.name)) return self.noSuchTable(item.name);
        if (self.schema.findTable(item.name)) |table| {
            try self.checkIndexHint(table, item.indexed_by);
            return self.tableSource(table, alias);
        }
        if (self.schema.findView(item.name)) |view| {
            try self.checkIndexHint(null, item.indexed_by);
            return self.querySource(try self.compileView(view), alias);
        }
        if (pragmaName(item.name)) |pragma_name| return self.pragmaSource(pragma_name, &.{}, alias);
        return self.noSuchTable(item.name);
    }

    /// INDEXED BY の名前が table のインデックスかを確かめる。表でないものにはインデックスがない
    pub fn checkIndexHint(self: *Binder, table: ?*const schema.Table, indexed_by: ?[]const u8) Error!void {
        const name = indexed_by orelse return;
        if (table) |known| for (known.indexes) |index| {
            if (std.ascii.eqlIgnoreCase(index.name, name)) return;
        };
        return self.ctx.fail("no such index: {s}", .{name});
    }

    pub fn noSuchTable(self: *Binder, name: []const u8) Error {
        return self.ctx.noSuch("table", name, if (self.is_in_definition) "main" else "");
    }

    pub fn compileView(self: *Binder, view: *schema.View) Error!*Query {
        if (view.is_expanding) return self.ctx.fail("view {s} is circularly defined", .{view.name});
        view.is_expanding = true;
        defer view.is_expanding = false;
        const saved_scope = self.scope;
        const saved_ctes = self.ctes;
        const was_in_definition = self.is_in_definition;
        defer {
            self.scope = saved_scope;
            self.ctes = saved_ctes;
            self.is_in_definition = was_in_definition;
        }
        self.is_in_definition = true;
        self.scope = null;
        self.ctes = null;
        const query = try self.compileSelect(try self.parseSelect(view.select_text));
        try self.renameColumns(query, view.name, view.columns);
        return query;
    }

    fn renameColumns(self: *Binder, query: *Query, name: []const u8, names: []const []const u8) Error!void {
        if (names.len == 0) return;
        if (names.len != query.columns.len)
            return self.ctx.fail("table {s} has {d} values for {d} columns", .{ name, query.columns.len, names.len });
        for (query.columns, names) |*column, renamed| column.name = renamed;
    }

    fn compileCte(self: *Binder, ctes: *const CteScope, table: *const ast.CommonTable) Error!*Query {
        const saved_ctes = self.ctes;
        const count = self.parameters.count;
        const resolving: ResolvingCte = .{ .table = table, .parent = self.resolving_ctes };
        defer {
            self.ctes = saved_ctes;
            self.resolving_ctes = resolving.parent;
            self.parameters.count = count;
        }
        self.parameters.count = table.first_parameter;
        const select = try self.parseSelect(table.text);
        self.parameters.count = count;
        self.ctes = ctes;
        self.resolving_ctes = &resolving;
        // SQLite と同じく、列の名前の数は最初の SELECT と比べ、ほかのエラーより先に報告する
        if (table.columns.len > 0) if (writtenWidth(select.cores[0])) |width| {
            if (width != table.columns.len) return self.ctx.fail("table {s} has {d} values for {d} columns", .{ table.name, width, table.columns.len });
        };

        const is_shadowed = if (select.with) |with| for (with.tables) |inner| {
            if (std.ascii.eqlIgnoreCase(inner.name, table.name)) break true;
        } else false else false;
        const first_recursive = for (select.cores, 0..) |core, i| {
            if (!is_shadowed and referenceCount(core, table.name) > 0) break i;
        } else {
            const query = try self.compileSelect(select);
            try self.renameColumns(query, table.name, table.columns);
            return query;
        };
        return self.compileRecursion(select, first_recursive, table);
    }

    /// FROM のない SELECT の結果の列数。FROM があれば、表の名前のエラーが先になるので null
    fn writtenWidth(core: ast.SelectCore) ?usize {
        if (core.values.len > 0) return core.values[0].len;
        if (core.from.len > 0) return null;
        for (core.columns) |column| if (column.star != .none) return null;
        return core.columns.len;
    }

    /// FROM 句に、修飾のない name がいくつあるか
    fn referenceCount(core: ast.SelectCore, name: []const u8) usize {
        var count: usize = 0;
        for (core.from) |item| {
            if (item.select == null and !item.is_qualified and std.ascii.eqlIgnoreCase(item.name, name)) count += 1;
        }
        return count;
    }

    fn compileRecursion(self: *Binder, select: *ast.Select, first_recursive: usize, table: *const ast.CommonTable) Error!*Query {
        const op = select.cores[first_recursive].op;
        // 再帰する SELECT は末尾にまとまり、同じ演算子でつながっていなければならない
        const is_valid = (op == .@"union" or op == .union_all) and for (select.cores[first_recursive..]) |core| {
            if (core.op != op or referenceCount(core, table.name) == 0) break false;
        } else true;
        if (!is_valid) return self.ctx.fail("circular reference: {s}", .{table.name});
        for (select.cores[first_recursive..]) |core| {
            if (referenceCount(core, table.name) > 1) return self.ctx.fail("multiple references to recursive table: {s}", .{table.name});
        }
        const initial_select = try self.arena.create(ast.Select);
        initial_select.* = .{ .with = select.with, .cores = select.cores[0..first_recursive] };
        const step_select = try self.arena.create(ast.Select);
        step_select.* = .{ .with = select.with, .cores = select.cores[first_recursive..] };

        const query = try self.createQuery();
        const recursion = try self.arena.create(select_module.Recursion);
        step_select.cores[0].op = .none;
        const initial = try self.compileSelect(initial_select);
        // ORDER BY は、CTE の列名ではなく、中の SELECT の列名で解決する
        const initial_names = try self.arena.dupe(ColumnInfo, initial.columns);
        try self.renameColumns(initial, table.name, table.columns);

        var uses: usize = 0;
        const scope: CteScope = .{ .parent = self.ctes, .tables = &.{}, .recursion = .{
            .name = table.name,
            .rows = &recursion.current,
            .columns = initial.columns,
            .uses = &uses,
        } };
        const saved = self.ctes;
        self.ctes = &scope;
        for (initial.columns) |*column| column.is_json = false;
        const step = try self.compileSelect(step_select);
        self.ctes = saved;
        // FROM 句の参照は SELECT ごとに 1 つなので、それより多ければ副問い合わせからも参照している
        if (uses > step_select.cores.len) return self.ctx.fail("multiple recursive references: {s}", .{table.name});
        if (step.columns.len != initial.columns.len) return self.compoundMismatch(op);
        for (step.cores) |core| {
            if (core.windows != null) return self.ctx.fail("cannot use window functions in recursive queries", .{});
            if (core.aggregation != null) return self.ctx.fail("recursive aggregate queries not supported", .{});
        }

        recursion.* = .{ .initial = initial, .step = step, .is_distinct = op == .@"union" };
        query.recursion = recursion;
        try self.setColumns(query, initial.columns);
        query.is_correlated = initial.is_correlated or step.is_correlated;
        query.sort_keys = try self.compoundSortKeys(query, select, &.{ initial_names, step.columns });
        query.limit = select.limit;
        query.offset = select.offset;
        if (query.limit) |limit| try self.bind(limit);
        if (query.offset) |offset| try self.bind(offset);
        return query;
    }

    fn joinUsing(self: *Binder, scope: *Scope, position: usize, item: ast.FromItem, has_right_join: bool) Error!?*Expr {
        const right = scope.sources[position];
        var names: std.ArrayList([]const u8) = .empty;
        if (item.is_natural) {
            for (right.columns) |column| {
                if (column.is_hidden) continue;
                for (scope.sources[0..position]) |left| {
                    if (findVisibleColumn(left, column.name) != null) break try names.append(self.arena, column.name);
                }
            }
        } else try names.appendSlice(self.arena, item.using);

        var condition: ?*Expr = null;
        for (names.items) |name| {
            const right_index = findVisibleColumn(right, name);
            var found: ?Found = null;
            for (scope.sources[0..position], 0..) |source, i| {
                const index = findVisibleColumn(source, name) orelse continue;
                if (found == null) {
                    found = .{ .source_position = i, .index = index };
                } else if (has_right_join) return self.ctx.fail("ambiguous reference to {s} in USING()", .{name});
            }
            if (right_index == null or found == null)
                return self.ctx.fail("cannot join using column {s} - column not present in both tables", .{name});
            const left = scope.sources[found.?.source_position];
            const left_index = found.?.index;
            if (self.ctx.column_mentions) |mentions| {
                const is_left = tableOf(left) == mentions.table and left_index == mentions.column;
                const is_right = tableOf(right) == mentions.table and right_index.? == mentions.column;
                if (is_left or is_right) mentions.join = if (item.is_natural) .natural else .using;
            }
            right.columns[right_index.?].is_hidden = true;
            const equal = try self.create(.{ .binary = .{
                .op = .equal,
                .left = try self.visibleColumn(left, left_index),
                .right = try self.columnExpr(right, right_index.?),
            } });
            if (item.join.keepsRight()) try left.columns[left_index].merged.append(self.arena, .{ .source = right, .index = right_index.? });
            condition = if (condition) |known| try self.create(.{ .binary = .{ .op = .@"and", .left = known, .right = equal } }) else equal;
        }
        return condition;
    }

    // ---- SELECT ----

    pub fn createQuery(self: *Binder) Error!*Query {
        const query = try self.arena.create(Query);
        query.* = .{ .ctx = self.ctx, .storage = .{ .gpa = self.ctx.gpa }, .cache_storage = .{ .gpa = self.ctx.gpa }, .sort_storage = .{ .gpa = self.ctx.gpa } };
        try self.ctx.queries.append(self.ctx.gpa, query);
        return query;
    }

    fn setColumns(self: *Binder, query: *Query, columns: []const ColumnInfo) Error!void {
        query.columns = try self.arena.dupe(ColumnInfo, columns);
        query.row = try self.arena.alloc(value_module.Value, columns.len);
        query.collations = try self.arena.alloc(value_module.Collation, columns.len);
        for (columns, query.collations) |column, *collation| collation.* = column.collation;
    }

    pub fn compileSelect(self: *Binder, select: *ast.Select) Error!*Query {
        const max_nesting = 100;
        self.nesting += 1;
        defer self.nesting -= 1;
        if (self.nesting > max_nesting) return self.ctx.fail("SELECT is nested too deeply or refers to itself", .{});
        const saved_ctes = try self.enterWith(select.with);
        defer self.leaveWith(saved_ctes);
        const query = try self.createQuery();
        query.cores = try self.arena.alloc(Core, select.cores.len);
        @memset(query.cores, .{});
        const core_columns = try self.arena.alloc([]ColumnInfo, select.cores.len);
        for (select.cores, query.cores, core_columns, 0..) |*definition, *core, *columns, i| {
            core.op = definition.op;
            columns.* = try self.compileCore(query, core, definition, if (select.cores.len == 1) select else null);
            if (i == 0) try self.setColumns(query, columns.*) else if (columns.len != query.columns.len) return self.compoundMismatch(definition.op);
            // 並べ替えと重複の判定には、左から見て最初に照合順序を持つ SELECT の照合順序を使う。
            // 外から見た列の照合順序は、最初の SELECT のままにする
            for (query.columns, columns.*, query.collations) |*column, own, *collation| {
                column.is_json = column.is_json and own.is_json;
                if (column.has_collation or !own.has_collation) continue;
                column.has_collation = true;
                collation.* = own.collation;
            }
        }
        if (select.cores.len > 1) {
            query.sort_keys = try self.compoundSortKeys(query, select, core_columns);
            try planner.orderUnion(self.arena, query);
        }
        const saved_scope = self.scope;
        defer self.scope = saved_scope;
        query.limit = select.limit;
        query.offset = select.offset;
        if (query.limit) |limit| try self.bind(limit);
        if (query.offset) |offset| try self.bind(offset);
        return query;
    }

    fn compoundMismatch(self: *Binder, op: ast.CompoundOp) Error {
        const name = switch (op) {
            .none => "VALUES",
            .union_all => "UNION ALL",
            .@"union" => "UNION",
            .intersect => "INTERSECT",
            .except => "EXCEPT",
        };
        return self.ctx.fail("SELECTs to the left and right of {s} do not have the same number of result columns", .{name});
    }

    /// 複合 SELECT の ORDER BY は、どれかの SELECT の結果の列に一致しなければならない
    fn compoundSortKeys(self: *Binder, query: *Query, select: *ast.Select, core_columns: []const []ColumnInfo) Error![]select_module.SortKey {
        const keys = try self.arena.alloc(select_module.SortKey, select.order_by.len);
        for (select.order_by, keys, 1..) |term, *key, number| {
            var expr = term.expr;
            var collation: ?value_module.Collation = null;
            if (expr.* == .collate) {
                collation = expr.collate.collation;
                expr = expr.collate.operand;
            }
            const column = try self.resultPosition(expr, query.columns.len, number) orelse column: {
                for (core_columns) |columns| {
                    for (columns, 0..) |column, i| {
                        const is_named = expr.* == .name and std.ascii.eqlIgnoreCase(column.name, expr.name.column);
                        if (is_named or std.ascii.eqlIgnoreCase(column.name, term.text)) break :column i;
                    }
                }
                for (select.cores) |core| {
                    for (core.columns, 0..) |column, i| if (std.ascii.eqlIgnoreCase(column.text, term.text)) break :column i;
                }
                return self.ctx.fail("{d}{s} ORDER BY term does not match any column in the result set", .{ number, ordinalSuffix(number) });
            };
            key.* = .{
                .column = column,
                .expr = null,
                .collation = collation orelse query.collations[column],
                .is_descending = term.is_descending,
                .nulls_first = term.nullsComeFirst(),
            };
        }
        return keys;
    }

    fn ordinalSuffix(number: usize) []const u8 {
        return switch (number % 10) {
            1 => if (number % 100 == 11) "th" else "st",
            2 => if (number % 100 == 12) "th" else "nd",
            3 => if (number % 100 == 13) "th" else "rd",
            else => "th",
        };
    }

    /// ORDER BY 2 のような番号指定なら、その列の位置
    fn resultPosition(self: *Binder, term: *const Expr, count: usize, number: usize) Error!?usize {
        const expr = if (term.* == .unary and term.unary.op == .plus) term.unary.operand else term;
        if (expr.* != .literal or expr.literal != .int) return null;
        const position = expr.literal.int;
        if (position < 1 or position > count)
            return self.ctx.fail("{d}{s} ORDER BY term out of range - should be between 1 and {d}", .{ number, ordinalSuffix(number), count });
        return @intCast(position - 1);
    }

    /// 結果の列の情報を返す。order_select は、複合 SELECT でないときだけ渡す
    fn compileCore(self: *Binder, query: *Query, core: *Core, definition: *ast.SelectCore, order_select: ?*ast.Select) Error![]ColumnInfo {
        const scope = try self.arena.create(Scope);
        scope.* = .{ .parent = self.scope, .query = query };
        self.scope = scope;
        defer self.scope = scope.parent;

        if (definition.values.len > 0) return self.compileValues(core, definition);
        var filters: planner.Filters = .{};
        scope.result = definition.columns;
        try self.compileFrom(core, scope, definition.from, &filters);

        const result = try self.expandStars(scope, definition.columns, definition.is_group);
        scope.result = result;
        const is_aggregate = definition.group_by.len > 0 or anyAggregate(result) or
            (if (definition.having) |having| containsAggregate(having) else false) or
            for (definition.windows) |named| {
                if (windowContains(&named, .aggregate)) break true;
            } else false;
        const has_windows = for (result) |column| {
            if (contains(column.expr, .window)) break true;
        } else if (order_select) |select| for (select.order_by) |term| {
            if (contains(term.expr, .window)) break true;
        } else false else false;

        scope.is_filtering = true;
        if (definition.where) |where| try self.addConjuncts(scope, where, &filters.terms);
        scope.is_filtering = false;
        var key_positions: []const ?usize = &.{};
        if (is_aggregate) {
            const aggregation = try self.arena.create(select_module.Aggregation);
            aggregation.* = .{};
            core.aggregation = aggregation;
            scope.aggregation = aggregation;
            key_positions = try self.bindGroupBy(scope, aggregation, definition.group_by, result);
            scope.is_after_grouping = true;
        } else if (definition.having != null) return self.ctx.fail("HAVING clause on a non-aggregate query", .{});
        if (has_windows) {
            const stage = try self.arena.create(window.Stage);
            stage.* = .{ .named = definition.windows };
            core.windows = stage;
            scope.windows = stage;
        }

        const columns = try self.arena.alloc(ColumnInfo, result.len);
        core.columns = try self.arena.alloc(*Expr, result.len);
        for (result, columns, core.columns) |column, *info, *expr| {
            info.* = self.describe(scope, column);
            try self.bind(column.expr);
            if (column.expr.* == .row) return self.ctx.fail("row value misused", .{});
            if (column.expr.* == .scalar_select and column.expr.scalar_select.query.?.columns.len != 1)
                return self.ctx.fail("sub-select returns {d} columns - expected 1", .{column.expr.scalar_select.query.?.columns.len});
            info.affinity = eval.affinityOf(column.expr);
            info.is_json = build_options.json and isJson(column.expr);
            if (eval.collationOf(column.expr)) |use| {
                info.collation = use.collation;
                info.has_collation = true;
            }
            expr.* = column.expr;
        }
        for (key_positions, 0..) |key_position, i| {
            if (key_position) |position| try self.useGroupKey(scope, core.columns[position], &core.aggregation.?.key_values[i]);
        }
        if (definition.having) |having| {
            scope.is_before_windows = true;
            defer scope.is_before_windows = false;
            try self.bind(having);
            core.having = having;
        }
        core.is_distinct = definition.is_distinct;
        if (core.aggregation) |aggregation| chooseRepresentative(aggregation);
        scope.is_ordering = true;
        if (order_select) |select| query.sort_keys = try self.sortKeys(select, result, columns);
        try planner.plan(self.arena, query, core, &filters, order_select != null and order_select.?.limit != null);
        return columns;
    }

    fn chooseRepresentative(aggregation: *select_module.Aggregation) void {
        for (aggregation.calls.items, 0..) |call, i| {
            if (call.kind == .min or call.kind == .max) aggregation.representative = i;
        }
    }

    fn compileValues(self: *Binder, core: *Core, definition: *ast.SelectCore) Error![]ColumnInfo {
        for (definition.values) |row| try self.bindAll(row);
        core.values = definition.values;
        const columns = try self.arena.alloc(ColumnInfo, definition.values[0].len);
        for (columns, 1..) |*column, i| {
            column.* = .{ .name = try std.fmt.allocPrint(self.arena, "column{d}", .{i}), .affinity = null };
        }
        return columns;
    }

    pub fn compileFrom(self: *Binder, core: *Core, scope: *Scope, items: []const ast.FromItem, filters: *planner.Filters) Error!void {
        const max_sources = 64;
        if (items.len > max_sources) return self.ctx.fail("at most {d} tables in a join", .{max_sources});
        const base = scope.sources.len;
        const sources = try self.arena.alloc(*Source, base + items.len);
        @memcpy(sources[0..base], scope.sources);
        // FROM 句の副問い合わせからは、同じ FROM 句の表が見えない
        for (items, sources[base..]) |item, *source| source.* = try self.bindFromItem(item);
        core.sources = sources;
        scope.sources = sources;
        for (items, sources[base..], base..) |item, source, position| {
            source.is_left = item.join.keepsLeft();
            source.keeps_unmatched = item.join.keepsRight();
            if (source.keeps_unmatched) filters.right_join = position;
            if (item.join != .inner) filters.fixed_positions |= @as(u64, 1) << @intCast(position);
        }
        const implied = try self.arena.alloc(?*Expr, items.len);
        for (items, implied, base..) |item, *condition, position| {
            condition.* = if (item.is_natural or item.using.len > 0) try self.joinUsing(scope, position, item, filters.right_join > 0) else null;
        }
        for (items, implied, base..) |item, implied_condition, position| {
            try self.bindFunctionArguments(scope, sources[position], position, item.join.isOuter() or filters.right_join > 0);
            if (item.join.keepsRight()) scope.right_join = position;
            var on_terms: std.ArrayList(planner.Term) = .empty;
            const target = if (item.join.isOuter()) &on_terms else &filters.terms;
            const first_term = target.items.len;
            for ([_]?*Expr{ implied_condition, item.on }) |condition| if (condition) |known| try self.addConjuncts(scope, known, target);
            if (item.join.isOuter()) try filters.on_terms.append(self.arena, .{ .position = position, .terms = on_terms.items });
            if (!item.join.isOuter() and filters.right_join == 0) continue;
            for (target.items[first_term..]) |term| {
                if (term.mask >> @intCast(position) > 1) return self.ctx.fail("ON clause references tables to its right", .{});
            }
        }
    }

    /// AND で結合された条件を分解し、それぞれが依存する表を記録する
    pub fn addConjuncts(self: *Binder, scope: *Scope, condition: *Expr, terms: *std.ArrayList(planner.Term)) Error!void {
        if (condition.* == .binary and condition.binary.op == .@"and") {
            try self.addConjuncts(scope, condition.binary.left, terms);
            return self.addConjuncts(scope, condition.binary.right, terms);
        }
        scope.used_mask = 0;
        try self.bind(condition);
        try terms.append(self.arena, .{ .expr = condition, .mask = scope.used_mask, .right_join = scope.right_join });
    }

    /// keeps_hidden なら、元の表の名前でしか参照できない列も含める
    pub fn expandStars(self: *Binder, scope: *Scope, columns: []const ast.ResultColumn, keeps_hidden: bool) Error![]ast.ResultColumn {
        var expanded: std.ArrayList(ast.ResultColumn) = .empty;
        for (columns) |column| {
            if (column.star == .none) {
                try expanded.append(self.arena, column);
                continue;
            }
            var is_found = false;
            for (scope.sources) |source| {
                const is_named = column.star == .table;
                for (source.columns, 0..) |*info, i| {
                    const is_internal = info.is_hidden and info.name.len == 0;
                    if (is_internal or is_named and !belongsTo(source, info, column.star_table)) continue;
                    is_found = true;
                    const is_merged = !is_named and info.merged.items.len > 0;
                    if (is_merged) try expanded.append(self.arena, .{ .expr = try self.visibleColumn(source, @intCast(i)), .text = info.name });
                    const is_hidden = !is_named and (info.is_hidden or is_merged);
                    if (is_hidden and !keeps_hidden) continue;
                    try expanded.append(self.arena, .{ .expr = try self.columnExpr(source, @intCast(i)), .text = info.name, .is_hidden = is_hidden });
                }
            }
            if (is_found) continue;
            if (column.star == .table) return self.ctx.fail("no such table: {s}", .{column.star_table});
            return self.ctx.fail("no tables specified", .{});
        }
        return expanded.items;
    }

    pub fn describe(self: *Binder, scope: *Scope, column: ast.ResultColumn) ColumnInfo {
        var info: ColumnInfo = .{ .name = column.alias orelse column.text, .affinity = null, .is_hidden = column.is_hidden };
        const reference: Found = switch (column.expr.*) {
            .name => |name| (self.findInSources(scope.sources, name.table, name.column) catch null) orelse return info,
            .column => |bound| .{
                .source_position = std.mem.findScalar(*Source, scope.sources, bound.source) orelse return info,
                .index = bound.index,
            },
            else => return info,
        };
        const source = scope.sources[reference.source_position];
        if (reference.index == rowid_column) {
            if (column.alias == null) info.name = "rowid";
            info.type_name = "INTEGER";
            return info;
        }
        const origin = &source.columns[reference.index];
        if (column.alias == null) info.name = origin.name;
        info.type_name = origin.type_name;
        info.table = if (source.is_group) origin.table else source.alias;
        return info;
    }

    /// 番号か別名で指定された結果の列の位置を、キーごとに返す
    fn bindGroupBy(self: *Binder, scope: *Scope, aggregation: *select_module.Aggregation, terms: []*Expr, result: []const ast.ResultColumn) Error![]?usize {
        aggregation.keys = try self.arena.alloc(*Expr, terms.len);
        aggregation.key_collations = try self.arena.alloc(value_module.Collation, terms.len);
        aggregation.key_values = try self.arena.alloc(value_module.Value, terms.len);
        const positions = try self.arena.alloc(?usize, terms.len);
        for (terms, aggregation.keys, aggregation.key_collations, positions, 1..) |term, *key, *collation, *key_position, number| {
            key.* = term;
            key_position.* = try self.aliasPosition(scope, term, result);
            if (term.* == .literal and term.literal == .int) {
                const position = term.literal.int;
                if (position < 1 or position > result.len)
                    return self.ctx.fail("{d}{s} GROUP BY term out of range - should be between 1 and {d}", .{ number, ordinalSuffix(number), result.len });
                key_position.* = @intCast(position - 1);
            }
            if (key_position.*) |position| key.* = try self.copyResult(result[position]);
            if (containsAggregate(key.*)) return self.ctx.fail("aggregate functions are not allowed in the GROUP BY clause", .{});
            try self.bind(key.*);
            collation.* = if (eval.collationOf(key.*)) |use| use.collation else .binary;
        }
        return positions;
    }

    /// 同じ名前の列が表にあれば、そちらを優先する
    fn aliasPosition(self: *Binder, scope: *Scope, term: *const Expr, result: []const ast.ResultColumn) Error!?usize {
        if (term.* != .name or term.name.table != null) return null;
        if (try self.findInSources(scope.sources, null, term.name.column) != null) return null;
        for (result, 0..) |column, i| {
            if (std.ascii.eqlIgnoreCase(column.alias orelse continue, term.name.column)) return i;
        }
        return null;
    }

    /// 式をもう一度計算すると random() などの値が変わるので、グループのキーを使う
    fn useGroupKey(self: *Binder, scope: *Scope, expr: *Expr, value: *value_module.Value) Error!void {
        if (expr.* == .group_value) return;
        expr.* = try self.afterWindows(scope, .{ .group_value = .{
            .value = value,
            .affinity = eval.affinityOf(expr),
            .collation = eval.collationOf(expr),
        } });
    }

    fn sortKeys(self: *Binder, select: *ast.Select, result: []const ast.ResultColumn, columns: []const ColumnInfo) Error![]select_module.SortKey {
        const keys = try self.arena.alloc(select_module.SortKey, select.order_by.len);
        for (select.order_by, keys, 1..) |term, *key, number| {
            var expr = term.expr;
            while (expr.* == .collate) expr = expr.collate.operand;
            key.* = .{
                .column = try self.resultPosition(expr, result.len, number),
                .expr = null,
                .collation = .binary,
                .is_descending = term.is_descending,
                .nulls_first = term.nullsComeFirst(),
            };
            if (key.column == null and expr.* == .name and expr.name.table == null) {
                for (result, 0..) |column, i| {
                    const alias = column.alias orelse continue;
                    if (!std.ascii.eqlIgnoreCase(alias, expr.name.column)) continue;
                    key.column = i;
                    break;
                }
            }
            if (key.column) |position| {
                key.collation = columns[position].collation;
            } else {
                try self.bind(term.expr);
                key.expr = term.expr;
            }
            if (eval.collationOf(term.expr)) |use| key.collation = use.collation;
        }
        return keys;
    }
};

// ---- 集約関数とウィンドウ関数の検出 ----

const FunctionClass = enum { aggregate, window };

fn anyAggregate(columns: []const ast.ResultColumn) bool {
    for (columns) |column| if (containsAggregate(column.expr)) return true;
    return false;
}

fn containsAggregate(expr: *const Expr) bool {
    return contains(expr, .aggregate);
}

fn anyContains(exprs: []const *Expr, class: FunctionClass) bool {
    for (exprs) |expr| if (contains(expr, class)) return true;
    return false;
}

/// 副問い合わせの中は調べない
fn contains(expr: *const Expr, class: FunctionClass) bool {
    return switch (expr.*) {
        .unary => |unary| contains(unary.operand, class),
        .binary => |binary| contains(binary.left, class) or contains(binary.right, class),
        .in_list => |in| contains(in.operand, class) or anyContains(in.list, class),
        .in_select => |in| contains(in.operand, class),
        .case => |case| {
            if (case.operand) |operand| if (contains(operand, class)) return true;
            for (case.branches) |branch| if (contains(branch.when, class) or contains(branch.then, class)) return true;
            return if (case.otherwise) |otherwise| contains(otherwise, class) else false;
        },
        .cast => |cast| contains(cast.operand, class),
        .collate => |collate| contains(collate.operand, class),
        .call => |*call| {
            if (anyContains(call.args, class)) return true;
            const over = call.over orelse return class == .aggregate and aggregate.kindOf(call) != null;
            if (class == .window or windowContains(over, class)) return true;
            return if (call.filter) |filter| contains(filter, class) else false;
        },
        .group_value => |group| class == .aggregate and group.is_computed,
        .row => |items| anyContains(items, class),
        else => false,
    };
}

fn windowContains(definition: *const ast.Window, class: FunctionClass) bool {
    if (anyContains(definition.partition, class)) return true;
    for (definition.order_by) |term| if (contains(term.expr, class)) return true;
    return false;
}
