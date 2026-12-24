const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const eval = @import("eval.zig");
const os = @import("os.zig");
const planner = @import("planner.zig");
const rowmap = @import("rowmap.zig");
const schema = @import("schema.zig");
const tokenizer = @import("tokenizer.zig");
const select_module = @import("select.zig");
const value_module = @import("value.zig");
const writer_module = @import("writer.zig");
const Binder = @import("binder.zig").Binder;
const Scope = @import("binder.zig").Scope;
const Context = @import("context.zig").Context;
const Error = os.Error;
const Expr = ast.Expr;
const Query = select_module.Query;
const Row = writer_module.Row;
const Source = select_module.Source;
const TableWriter = writer_module.TableWriter;
const Value = value_module.Value;

/// 代入先の列と、新しい値を求める式
const Assignment = struct {
    /// rowid への代入なら null
    position: ?usize,
    expr: *Expr,
};

/// SET の代入の並びと、代入する列
const Assignments = struct {
    items: []Assignment = &.{},
    columns: TableWriter.AssignedColumns = .{},
};

const Upsert = struct {
    definition: *const ast.Upsert,
    assignments: Assignments,
    where: ?*Expr,
};

/// INSERT / UPDATE / DELETE の実行計画
pub const Mutation = struct {
    ctx: *Context,
    event: ast.TriggerEvent,
    writer: *TableWriter,
    is_view: bool,
    /// INSERT なら挿入する行、UPDATE / DELETE なら対象の行を特定する列を返す
    source: ?*Query = null,
    /// INSERT で、source の各列を入れる位置。rowid なら null
    targets: []const ?usize = &.{},
    /// INSERT で、値を指定されず DEFAULT の値になる列
    defaulted: []const usize = &.{},
    streams_source: bool = false,
    /// INSERT で、レコードを復号せずに写せる元の表
    copies_from: ?*const schema.Table = null,
    /// 1 行の VALUES なら、その式。問い合わせを動かさずに計算する
    single_values: ?[]const *Expr = null,
    conflict: ?ast.ConflictAction = null,
    definitions: []const ast.Upsert = &.{},
    upserts: []Upsert = &.{},
    assignments: Assignments = .{},
    /// UPDATE FROM のように、新しい値も source が返すか
    takes_values_from_source: bool = false,
    /// WHERE のない UPDATE で、表を 1 回走査しながら書き換えられるか
    updates_in_scan: bool = false,
    /// WHERE のない DELETE で、木を丸ごと空にできるか
    clears_table: bool = false,
    /// 式が参照する行。UPDATE では更新前、RETURNING では更新後の値
    current: *Source,
    excluded: ?*Source = null,
    returning: []const *Expr = &.{},
    columns: []select_module.ColumnInfo = &.{},
    /// 途中で失敗しうる変更が 2 つ以上あるか
    needs_savepoint: bool = true,
    /// collectTargets が集めた、UPDATE / DELETE の対象の行
    found: ?[]const []const Value = null,
    /// 最適化: 対象を rowid だけで表せる UPDATE / DELETE は、行の一覧 (1 行に 40 バイト以上) の代わりに rowid の配列を持つ。
    /// 15 万行の DELETE で、最大メモリーが 28 MB から 15 MB に減る
    found_rowids: ?std.ArrayList(i64) = null,
    /// rowid の等値条件で、対象が 1 行以下に決まるときの表
    single_target: ?*Source = null,
    single_identity: [1]Value = undefined,
    single_rows: [1][]const Value = undefined,

    results: std.ArrayList([]const Value) = .empty,
    result_storage: std.heap.ArenaAllocator.State = .init,

    // ---- コンパイル ----

    pub fn compile(binder: *Binder, statement: *ast.Statement) Error!*Mutation {
        const with = switch (statement.*) {
            inline .insert, .update, .delete => |definition| definition.with,
            else => unreachable,
        };
        const saved = try binder.enterWith(with);
        defer binder.leaveWith(saved);
        return switch (statement.*) {
            .insert => |*definition| compileInsert(binder, definition),
            .update => |*definition| compileUpdate(binder, definition),
            .delete => |*definition| compileDelete(binder, definition),
            else => unreachable,
        };
    }

    fn create(binder: *Binder, event: ast.TriggerEvent, name: []const u8, alias: ?[]const u8, changed_columns: []const ast.Assignment) Error!*Mutation {
        const ctx = binder.ctx;
        var is_view = false;
        var definitions: []const *schema.Trigger = undefined;
        if (ctx.isOutsideMain(name)) return binder.noSuchTable(name);
        const table: *const schema.Table = if (binder.schema.findTable(name)) |table| table: {
            if (table.root == schema.schema_root) return ctx.fail("table {s} may not be modified", .{name});
            if (table.is_read_only) return ctx.fail("table {s} uses unsupported features and is read-only", .{name});
            definitions = if (table == ctx.db.dropping_table) &.{} else table.triggers;
            break :table table;
        } else if (binder.schema.findView(name)) |view| view: {
            is_view = true;
            definitions = view.triggers;
            break :view try tableOfView(binder, view);
        } else return binder.noSuchTable(name);

        var triggers: std.ArrayList(*schema.Trigger) = .empty;
        for (definitions) |trigger| {
            const is_upsert = event == .insert and trigger.event == .update and changed_columns.len > 0;
            if ((trigger.event == event or is_upsert) and watches(trigger, changed_columns)) try triggers.append(binder.arena, trigger);
            // REPLACE で消える行のための DELETE トリガー
            if (ctx.db.recursive_triggers and trigger.event == .delete and event != .delete and !is_view) try triggers.append(binder.arena, trigger);
        }
        if (is_view and triggers.items.len == 0) return ctx.fail("cannot modify {s} because it is a view", .{name});
        const mutation = try binder.arena.create(Mutation);
        mutation.* = .{
            .ctx = ctx,
            .event = event,
            .writer = try .init(binder, table, triggers.items),
            .is_view = is_view,
            .current = try binder.rowSource(table, alias orelse table.name),
        };
        // SQLite と同じく、起動しないトリガーの本体のエラーも知らせる。コンパイル中のトリガーが自分を起動する場合と、
        // REPLACE で消える行のための DELETE トリガーは、起動するときにコンパイルする
        const set = &mutation.writer.triggers;
        if (!ctx.checks_names_only) for (set.items) |*item| {
            const trigger = item.definition;
            const fires = trigger.event == event or event == .insert and trigger.event == .update;
            if (fires and !trigger.is_compiling) try set.compile(item, trigger.event != .insert, trigger.event != .delete);
        };
        return mutation;
    }

    /// UPDATE OF で列を絞ったトリガーが、この代入で起動するか
    fn watches(trigger: *const schema.Trigger, assignments: []const ast.Assignment) bool {
        if (trigger.update_columns.len == 0) return true;
        for (trigger.update_columns) |watched| {
            for (assignments) |assignment| {
                for (assignment.columns) |column| if (std.ascii.eqlIgnoreCase(column, watched)) return true;
            }
        }
        return false;
    }

    pub fn tableOfView(binder: *Binder, view: *schema.View) Error!*schema.Table {
        const query = try binder.compileView(view);
        const columns = try binder.arena.alloc(schema.Column, query.columns.len);
        for (query.columns, columns) |info, *column| column.* = .{ .name = info.name, .type_name = info.type_name, .affinity = .blob, .collation = info.collation };
        const table = try binder.arena.create(schema.Table);
        table.* = .{ .name = view.name, .root = 0, .columns = columns };
        return table;
    }

    fn compileInsert(binder: *Binder, definition: *ast.Insert) Error!*Mutation {
        var changed: std.ArrayList(ast.Assignment) = .empty;
        for (definition.upserts) |upsert| if (upsert.assignments) |assignments| try changed.appendSlice(binder.arena, assignments);
        const self = try create(binder, .insert, definition.table, definition.alias, changed.items);
        const ctx = binder.ctx;
        const table = self.writer.table;
        self.conflict = definition.on_conflict;
        self.definitions = definition.upserts;

        if (definition.columns.len > 0) {
            const targets = try binder.arena.alloc(?usize, definition.columns.len);
            for (definition.columns, targets) |name, *target| {
                target.* = table.columnPosition(name);
                if (ctx.column_mentions) |mentions| try mentions.note(binder.arena, table, target.*, name);
                if (target.* == null and (!table.hasRowidNamed(name) or self.is_view) and !ctx.checks_names_only)
                    return ctx.fail("table {s} has no column named {s}", .{ table.name, name });
                // rowid の名前は別名の列への代入にする。両方を書いたら、後に書いたほうを使う
                if (target.* == null and table.hasRowidNamed(name)) target.* = table.rowid_alias;
                if (target.*) |position| if (table.columns[position].generated != null)
                    return ctx.fail("cannot INSERT into generated column \"{s}\"", .{table.columns[position].name});
            }
            self.targets = targets;
        } else {
            var targets: std.ArrayList(?usize) = .empty;
            for (table.columns, 0..) |column, i| if (column.generated == null) try targets.append(binder.arena, i);
            self.targets = targets.items;
        }
        if (!self.is_view) {
            var defaulted: std.ArrayList(usize) = .empty;
            for (table.columns, 0..) |column, i| {
                const is_supplied = definition.select != null and std.mem.findScalar(?usize, self.targets, i) != null;
                if (column.default_text != null and !is_supplied) try defaulted.append(binder.arena, i);
            }
            self.defaulted = defaulted.items;
        }
        if (definition.select) |select| {
            const reads_before = binder.read_tables.items.len;
            const query = try binder.compileSelect(select);
            const width = query.columns.len;
            if (definition.columns.len > 0 and width != definition.columns.len)
                return ctx.fail("{d} values for {d} columns", .{ width, definition.columns.len });
            self.copies_from = self.copySource(binder, definition);
            const is_copied_whole = self.copies_from != null and self.copiesGenerated();
            if (definition.columns.len == 0 and width != self.targets.len and !ctx.checks_names_only and !is_copied_whole)
                return ctx.fail("table {s} has {d} columns but {d} values were supplied", .{ table.name, self.targets.len, width });
            self.source = query;
            const reads_target = for (binder.read_tables.items[reads_before..]) |read| {
                if (read == table) break true;
            } else false;
            const has_side_effects = self.writer.triggers.items.len > 0 or self.writer.foreign_keys.is_active;
            self.streams_source = !reads_target and !has_side_effects;
            const is_single_row = select.cores.len == 1 and select.cores[0].values.len == 1;
            const is_plain = query.limit == null and query.offset == null and query.sort_keys.len == 0;
            if (is_single_row and is_plain and query.cores.len == 1 and query.cores[0].values.len == 1) self.single_values = query.cores[0].values[0];
            self.needs_savepoint = has_side_effects or !is_single_row or self.canReplace() or definition.upserts.len > 0;
        }
        try self.compileUpserts(binder, definition);
        try self.compileReturning(binder, definition.returning);
        return self;
    }

    /// 重複した行を削除してから挿入することがあるか
    fn canReplace(self: *const Mutation) bool {
        if (self.conflict == .replace or self.writer.table.rowid_conflict == .replace) return true;
        for (self.writer.table.indexes) |index| if (index.conflict == .replace) return true;
        return false;
    }

    fn compileUpserts(self: *Mutation, binder: *Binder, definition: *ast.Insert) Error!void {
        if (definition.upserts.len == 0) return;
        if (self.is_view) return self.ctx.fail("cannot UPSERT a view", .{});
        // 表を excluded という名前で書いていれば、その名前は表を指す
        const is_shadowed = std.ascii.eqlIgnoreCase(self.current.alias, "excluded");
        const excluded = try binder.rowSource(self.writer.table, if (is_shadowed) "" else "excluded");
        self.excluded = excluded;
        // 修飾のない列名は、既存の行を指す
        for (excluded.columns) |*column| column.is_hidden = true;
        const saved = binder.scope;
        defer binder.scope = saved;
        var scope: Scope = .{ .parent = saved, .sources = try binder.arena.dupe(*Source, &.{ self.current, excluded }) };
        binder.scope = &scope;
        self.upserts = try binder.arena.alloc(Upsert, definition.upserts.len);
        for (definition.upserts, self.upserts) |*item, *upsert| {
            const has_target = try self.writer.resolveUpsertTarget(binder, item);
            // 対象は挿入先の表だけを見る
            const sources = scope.sources;
            scope.sources = sources[0..1];
            for (item.target) |term| try binder.bind(term.expr);
            if (item.target_where) |where| try binder.bind(where);
            scope.sources = sources;
            if (!has_target) return self.ctx.fail("ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint", .{});
            upsert.* = .{
                .definition = item,
                .assignments = if (item.assignments) |assignments| try self.compileAssignments(binder, assignments) else .{},
                .where = item.where,
            };
            if (item.where) |where| try binder.bind(where);
        }
    }

    fn compileAssignments(self: *Mutation, binder: *Binder, definitions: []ast.Assignment) Error!Assignments {
        const table = self.writer.table;
        var assignments: std.ArrayList(Assignment) = .empty;
        const is_assigned = try binder.arena.alloc(bool, table.columns.len);
        @memset(is_assigned, false);
        for (definitions) |definition| {
            try binder.bind(definition.expr);
            if (definition.columns.len > 1 and definition.expr.* != .row)
                return self.ctx.fail("assigning a subquery to multiple columns is not supported", .{});
            const exprs: []const *Expr = if (definition.expr.* == .row) definition.expr.row else &.{definition.expr};
            if (exprs.len != definition.columns.len) return self.ctx.fail("{d} columns assigned {d} values", .{ definition.columns.len, exprs.len });
            for (definition.columns, exprs) |name, expr| {
                const position = table.columnPosition(name);
                if (self.ctx.column_mentions) |mentions| try mentions.note(binder.arena, table, position, name);
                if (position == null and (!table.hasRowidNamed(name) or self.is_view) and !self.ctx.checks_names_only) return self.ctx.fail("no such column: {s}", .{name});
                if (position) |i| if (table.columns[i].generated != null) return self.ctx.fail("cannot UPDATE generated column \"{s}\"", .{table.columns[i].name});
                try assignments.append(binder.arena, .{ .position = position, .expr = expr });
                if (position) |i| is_assigned[i] = true;
            }
        }
        return .{ .items = assignments.items, .columns = try self.writer.assignedColumns(is_assigned) };
    }

    fn compileReturning(self: *Mutation, binder: *Binder, columns: []ast.ResultColumn) Error!void {
        if (columns.len == 0) return;
        const saved = binder.scope;
        defer binder.scope = saved;
        var scope: Scope = .{ .sources = try binder.arena.dupe(*Source, &.{self.current}) };
        binder.scope = &scope;
        const expanded = try binder.expandStars(&scope, columns, false);
        const exprs = try binder.arena.alloc(*Expr, expanded.len);
        self.columns = try binder.arena.alloc(select_module.ColumnInfo, expanded.len);
        for (expanded, exprs, self.columns) |column, *expr, *info| {
            info.* = binder.describe(&scope, column);
            try binder.bind(column.expr);
            expr.* = column.expr;
        }
        self.returning = exprs;
    }

    const TargetQuery = struct { query: *Query, core: *select_module.Core, scope: *Scope, filters: planner.Filters = .{} };

    /// 対象の行を探す問い合わせを作る
    fn openTargetQuery(self: *Mutation, binder: *Binder, alias: ?[]const u8, from: []const ast.FromItem) Error!TargetQuery {
        const table = self.writer.table;
        const name = alias orelse table.name;
        const query = try binder.createQuery();
        query.cores = try binder.arena.alloc(select_module.Core, 1);
        query.cores[0] = .{};
        const scope = try binder.arena.create(Scope);
        scope.* = .{ .parent = binder.scope, .query = query };
        const source = if (self.is_view)
            try binder.querySource(try binder.compileView(binder.schema.findView(table.name).?), name)
        else
            try binder.tableSource(table, name);
        scope.sources = try binder.arena.dupe(*Source, &.{source});
        var target: TargetQuery = .{ .query = query, .core = &query.cores[0], .scope = scope };
        binder.scope = scope;
        try binder.compileFrom(target.core, scope, from, &target.filters);
        return target;
    }

    fn finishTargetQuery(self: *Mutation, binder: *Binder, target: *TargetQuery, where: ?*Expr, values: []const Assignment) Error!void {
        if (where) |condition| try binder.addConjuncts(target.scope, condition, &target.filters.terms);
        const source = target.scope.sources[0];
        var columns: std.ArrayList(*Expr) = .empty;
        if (self.is_view) {
            for (0..source.columns.len) |i| try columns.append(binder.arena, try binder.columnExpr(source, @intCast(i)));
        } else for (self.writer.table.identity) |key| try columns.append(binder.arena, try binder.columnExpr(source, key.column.?));
        for (values) |assignment| try columns.append(binder.arena, assignment.expr);
        target.core.columns = columns.items;
        target.query.row = try binder.arena.alloc(Value, columns.items.len);
        target.query.finds_target_rows = true;
        try planner.plan(binder.arena, target.query, target.core, &target.filters, false);
        self.source = target.query;
        if (self.is_view or target.core.loops.len != 1 or source.scan != .table) return;
        const path = source.scan.table.path;
        if (path.kind == .rowid_equal and !path.equalities[0].isMultiple()) self.single_target = source;
    }

    fn compileUpdate(binder: *Binder, definition: *ast.Update) Error!*Mutation {
        const self = try create(binder, .update, definition.table, definition.alias, definition.assignments);
        try binder.checkIndexHint(if (self.is_view) null else self.writer.table, definition.indexed_by);
        self.conflict = definition.on_conflict;
        self.takes_values_from_source = definition.from.len > 0 or self.is_view;
        const saved = binder.scope;
        defer binder.scope = saved;
        var target = try self.openTargetQuery(binder, definition.alias, definition.from);
        if (self.takes_values_from_source) {
            self.assignments = try self.compileAssignments(binder, definition.assignments);
        } else {
            var scope: Scope = .{ .parent = saved, .sources = try binder.arena.dupe(*Source, &.{self.current}) };
            binder.scope = &scope;
            const reads_before = binder.read_tables.items.len;
            self.assignments = try self.compileAssignments(binder, definition.assignments);
            binder.scope = target.scope;
            self.updates_in_scan = definition.where == null and binder.read_tables.items.len == reads_before and self.canUpdateInScan();
        }
        try self.finishTargetQuery(binder, &target, definition.where, if (self.takes_values_from_source) self.assignments.items else &.{});
        binder.scope = saved;
        try self.compileReturning(binder, definition.returning);
        return self;
    }

    /// 最適化: WHERE のない UPDATE は、対象の行を先に集めず、表を 1 回走査しながら書き換える。30 万行で命令数が約 17% 減る。
    /// 走査の途中でほかの行が動かないことが条件。rowid を変える代入、行を消す REPLACE、表を書き換えうるトリガーと外部キーを除く。
    /// 代入の式が表を読む副問い合わせを含む場合は、呼び出し側で除く
    fn canUpdateInScan(self: *const Mutation) bool {
        const table = self.writer.table;
        if (self.is_view or table.clustered != null or self.canReplace()) return false;
        if (self.writer.triggers.items.len > 0 or self.writer.foreign_keys.is_active) return false;
        for (self.assignments.items) |assignment| {
            const position = assignment.position orelse return false;
            if (position == table.rowid_alias) return false;
        }
        return true;
    }

    fn updateInScan(self: *Mutation) Error!void {
        const writer = self.writer;
        const mark = self.ctx.temp.mark();
        var is_present = try writer.cursor.first();
        while (is_present) {
            defer self.ctx.temp.release(mark);
            const old = try writer.currentRow();
            show(self.current, old);
            try self.assign(old, self.assignments, null, self.conflict);
            // 書き換えでページが分かれても、同じ rowid から続きを走査できる
            if (!try writer.cursor.seekRowid(old.rowid)) return error.Corrupt;
            is_present = try writer.cursor.next();
        }
    }

    fn compileDelete(binder: *Binder, definition: *ast.Delete) Error!*Mutation {
        const self = try create(binder, .delete, definition.table, definition.alias, &.{});
        try binder.checkIndexHint(if (self.is_view) null else self.writer.table, definition.indexed_by);
        const saved = binder.scope;
        defer binder.scope = saved;
        var target = try self.openTargetQuery(binder, definition.alias, &.{});
        try self.finishTargetQuery(binder, &target, definition.where, &.{});
        binder.scope = saved;
        try self.compileReturning(binder, definition.returning);
        const has_side_effects = self.writer.triggers.items.len > 0 or self.writer.foreign_keys.is_active;
        self.clears_table = definition.where == null and !has_side_effects and definition.returning.len == 0;
        return self;
    }

    // ---- 実行 ----

    pub fn closeCursors(self: *Mutation) void {
        if (self.source) |source| source.reset();
        self.writer.reset();
    }

    pub fn reset(self: *Mutation) void {
        self.closeCursors();
        if (self.found_rowids) |*rowids| rowids.deinit(self.ctx.gpa);
        self.found_rowids = null;
        self.result_storage.promote(self.ctx.gpa).deinit();
        self.result_storage = .init;
        self.results = .empty;
    }

    /// 書き込みの前に呼ぶ。文の途中で失敗したときに、取り消す変更がありうるなら true。
    /// 制約は行ごとに書き込みの前に調べるので、対象が 1 行なら取り消すものがない
    pub fn collectTargets(self: *Mutation) Error!bool {
        if (self.event == .insert) return self.needs_savepoint or self.returning.len > 0;
        const has_side_effects = self.writer.triggers.items.len > 0 or self.writer.foreign_keys.is_active;
        if (self.clears_table or self.is_view or has_side_effects or self.canReplace() or self.returning.len > 0) return true;
        if (self.updates_in_scan) return true;
        if (self.single_target != null) return false;
        if (self.findsRowids()) {
            self.found_rowids = try self.findRowids();
            return self.found_rowids.?.items.len > 1;
        }
        const found = try self.source.?.materialize();
        self.found = found;
        return found.len > 1;
    }

    fn findsRowids(self: *const Mutation) bool {
        return !self.is_view and !self.takes_values_from_source and self.writer.table.clustered == null and self.single_target == null;
    }

    /// 返した配列は、呼び出し側が解放する
    fn findRowids(self: *Mutation) Error!std.ArrayList(i64) {
        const query = self.source.?;
        var rowids: std.ArrayList(i64) = .empty;
        errdefer rowids.deinit(self.ctx.gpa);
        const mark = self.ctx.temp.mark();
        defer self.ctx.temp.release(mark);
        try query.open();
        defer query.reset();
        while (try query.next()) try rowids.append(self.ctx.gpa, query.row[0].int);
        return rowids;
    }

    /// 対象の行を探したカーソルの位置を、書き込みに引き継ぐ
    fn findSingleTarget(self: *Mutation, target: *Source) Error![]const []const Value {
        const query = self.source.?;
        try query.open();
        defer query.reset();
        if (!try query.next()) return &.{};
        self.writer.cursor.follow(&target.scan.table.cursor);
        self.single_identity[0] = query.row[0];
        self.single_rows[0] = &self.single_identity;
        return &self.single_rows;
    }

    fn findTargets(self: *Mutation) Error![]const []const Value {
        if (self.found) |found| return found;
        if (self.single_target) |target| return self.findSingleTarget(target);
        return self.source.?.materialize();
    }

    pub fn run(self: *Mutation) Error!void {
        defer self.found = null;
        if (self.clears_table) return self.clearTable();
        const mark = self.ctx.temp.mark();
        defer self.ctx.temp.release(mark);
        if (self.event == .insert) {
            try self.runInsert();
        } else if (self.updates_in_scan) {
            try self.updateInScan();
        } else if (self.findsRowids()) {
            // 入れ子で同じ文が動いても配列を取り違えないよう、ここで受け取る
            var rowids = self.found_rowids orelse try self.findRowids();
            self.found_rowids = null;
            defer rowids.deinit(self.ctx.gpa);
            const row_mark = self.ctx.temp.mark();
            for (rowids.items) |rowid| {
                defer self.ctx.temp.release(row_mark);
                const identity: writer_module.Identity = .{ .rowid = rowid };
                if (self.event == .update) try self.updateOne(identity, &.{}) else if (try self.writer.deleteRow(identity, true, self.returning.len > 0)) |row| try self.addResult(row);
            }
        } else {
            var updated: rowmap.RowMap = .init(&.{});
            var arena_state: std.heap.ArenaAllocator = .init(self.ctx.gpa);
            defer arena_state.deinit();
            const row_mark = self.ctx.temp.mark();
            const identity_len = self.writer.table.identity.len;
            for (try self.findTargets()) |found| {
                defer self.ctx.temp.release(row_mark);
                // UPDATE FROM の RIGHT JOIN では、対象のない行も返る
                if (!self.is_view and found[0] == .null) continue;
                // UPDATE FROM で同じ行が何度も一致しても、更新は 1 度だけ
                if (self.takes_values_from_source and !self.is_view and !try updated.insert(arena_state.allocator(), found[0..identity_len])) continue;
                if (self.is_view) {
                    try self.changeView(found);
                    continue;
                }
                const identity = self.writer.toIdentity(found[0..identity_len]);
                if (self.event == .update) try self.updateOne(identity, found[identity_len..]) else if (try self.writer.deleteRow(identity, true, self.returning.len > 0)) |row| try self.addResult(row);
            }
        }
        try self.writer.flushSequence();
    }

    fn clearTable(self: *Mutation) Error!void {
        const pager = &self.ctx.db.pager;
        const table = self.writer.table;
        const count = try btree.countEntries(pager, table.root, 0);
        try btree.clearTree(pager, table.root);
        for (table.indexes) |index| if (!index.isClustered()) try btree.clearTree(pager, index.root);
        self.ctx.db.changes += @intCast(count);
        self.ctx.db.total_changes += @intCast(count);
    }

    /// 最適化: `INSERT INTO t SELECT * FROM s` で、s のレコードを復号せずに t へ写せるなら、s を返す。30 万行で命令数が約 65% 減る。
    /// 写せるのは、同じバイト列が t でも同じ値として読め、行ごとの検査や副作用が何もないときだけ
    fn copySource(self: *const Mutation, binder: *const Binder, definition: *const ast.Insert) ?*const schema.Table {
        const select = definition.select orelse return null;
        const to = self.writer.table;
        const is_unchecked = !self.is_view and definition.columns.len == 0 and definition.upserts.len == 0 and definition.returning.len == 0 and
            to.indexes.len == 0 and to.clustered == null and !to.is_autoincrement and
            self.writer.triggers.items.len == 0 and !self.writer.foreign_keys.is_active;
        if (!is_unchecked or binder.ctes != null or select.with != null or select.cores.len != 1) return null;
        if (select.order_by.len > 0 or select.limit != null or select.offset != null) return null;
        const core = select.cores[0];
        const is_whole_table = core.columns.len == 1 and core.columns[0].star == .all and core.from.len == 1 and !core.is_distinct and
            core.where == null and core.group_by.len == 0 and core.having == null and core.values.len == 0;
        if (!is_whole_table or core.from[0].select != null or core.from[0].args != null) return null;
        const from = binder.schema.findTable(core.from[0].name) orelse return null;
        if (from == to or from.clustered != null or from.is_strict != to.is_strict) return null;
        if (from.columns.len != to.columns.len or from.rowid_alias != to.rowid_alias or from.checks.len != to.checks.len) return null;
        for (from.checks, to.checks) |source, target| if (!tokenizer.sameTokens(source.text, target.text)) return null;
        // 生成列があると、SQLite は複写できない文を列数のエラーにする。複写をやめて普通の経路に移れないので、
        // rowid の重複を複写の中で調べられる ABORT と ROLLBACK だけを受け付ける
        const action = self.rowidConflict();
        if (self.copiesGenerated() and action != .abort and action != .rollback) return null;
        for (from.columns, to.columns) |source, target| {
            if ((source.generated == null) != (target.generated == null) or source.affinity != target.affinity) return null;
            if (source.generated) |generated| {
                const other = target.generated.?;
                if (generated.is_stored != other.is_stored or !tokenizer.sameTokens(generated.text, other.text)) return null;
            }
            if (target.is_not_null and !source.is_not_null) return null;
            if (to.is_strict and !std.ascii.eqlIgnoreCase(source.type_name, target.type_name)) return null;
            // 列の少ない古いレコードは、足りない列を DEFAULT の値として読む
            const source_default = source.default_text orelse "";
            if (!std.mem.eql(u8, source_default, target.default_text orelse "")) return null;
        }
        return from;
    }

    /// 列リストのない INSERT の代入先が、表の列より少ないか
    fn copiesGenerated(self: *const Mutation) bool {
        return self.targets.len != self.writer.table.columns.len;
    }

    fn rowidConflict(self: *const Mutation) ast.ConflictAction {
        return self.conflict orelse self.writer.table.rowid_conflict orelse .abort;
    }

    /// 写せなかったら false。rowid の別名列がある表に行があるとき、生成列がなければ写さず、
    /// あれば 1 行ごとに rowid の重複を調べる
    fn copyRows(self: *Mutation, from: *const schema.Table) Error!bool {
        const writer = self.writer;
        const keeps_rowid = writer.table.rowid_alias != null;
        const checks_rowid = keeps_rowid and try writer.cursor.first();
        if (checks_rowid and !self.copiesGenerated()) return false;
        var cursor = from.openCursor(&self.ctx.db.pager);
        defer cursor.reset();
        const mark = self.ctx.temp.mark();
        var is_present = try cursor.first();
        while (is_present) : (is_present = try cursor.next()) {
            defer self.ctx.temp.release(mark);
            var cell: btree.Cell = undefined;
            try cursor.readCell(&cell);
            var bytes = cell.payload.local;
            if (cell.payload.overflow != 0) {
                const whole = try self.ctx.arena().alloc(u8, cell.payload.total);
                try btree.readPayload(&self.ctx.db.pager, cell.payload, whole);
                bytes = whole;
            }
            if (checks_rowid) {
                try writer.insertEncodedUnique(cell.rowid, bytes, self.rowidConflict());
            } else try writer.insertEncoded(if (keeps_rowid) cell.rowid else null, bytes);
        }
        return true;
    }

    fn runInsert(self: *Mutation) Error!void {
        if (self.copies_from) |from| if (try self.copyRows(from)) return;
        const source = self.source orelse return self.insertOne(null);
        if (self.single_values) |exprs| {
            for (exprs, source.row) |expr, *value| try eval.evalInto(self.ctx, expr, value);
            return self.insertOne(source.row);
        }
        const mark = self.ctx.temp.mark();
        // 書き込みが読み取りに影響するなら、元の行を全て読んでから書く。メモリーに収まらない分は一時ファイルに置く
        var read_rows: select_module.SortBuffer = .{};
        defer read_rows.close();
        if (!self.streams_source) {
            const pager = &self.ctx.db.pager;
            read_rows.start(self.ctx.gpa, &.{}, pager, @as(usize, pager.cache_limit) * pager.page_size / 4);
        }
        try source.open();
        const row_mark = self.ctx.temp.mark();
        while (try source.next()) {
            if (self.streams_source) try self.insertOne(source.row) else try read_rows.add(source.row);
            if (!source.releasesRowsLate()) self.ctx.temp.release(row_mark);
        }
        source.reset();
        if (self.streams_source) return;
        try read_rows.finish();
        read_rows.releaseStorage();
        while (try read_rows.next()) |row| {
            try self.insertOne(row);
            self.ctx.temp.release(mark);
        }
    }

    fn insertOne(self: *Mutation, supplied: ?[]const Value) Error!void {
        const table = self.writer.table;
        const values = try self.ctx.arena().alloc(Value, table.columns.len);
        var explicit_rowid: ?Value = null;
        @memset(values, .null);
        for (self.defaulted) |i| values[i] = try self.writer.defaultValue(i);
        if (supplied) |row| for (self.targets, row) |target, value| {
            if (target) |position| values[position] = value else explicit_rowid = value;
        };
        if (self.is_view) {
            _ = try self.writer.triggers.fire(.instead_of, null, .{ .rowid = -1, .values = values });
            self.ctx.db.countChange();
            return self.addResult(.{ .rowid = -1, .values = values });
        }
        const outcome, const row = try self.writer.insertRow(values, explicit_rowid, self.conflict, self.definitions);
        switch (outcome) {
            .written => try self.addResult(row),
            .ignored => {},
            .conflict => |conflict| try self.resolveConflict(conflict.identity, conflict.upsert, row),
        }
    }

    fn resolveConflict(self: *Mutation, identity: writer_module.Identity, definition: *const ast.Upsert, proposed: Row) Error!void {
        const upsert = for (self.upserts) |*candidate| {
            if (candidate.definition == definition) break candidate;
        } else return;
        if (definition.assignments == null) return;
        const old = try self.writer.load(identity) orelse return error.Corrupt;
        show(self.current, old);
        show(self.excluded.?, proposed);
        if (upsert.where) |where| if (!try eval.isTrue(self.ctx, where)) return;
        // SQLite と同じく、制約に付けた ON CONFLICT には従わない
        try self.assign(old, upsert.assignments, null, .abort);
    }

    fn show(source: *Source, row: Row) void {
        source.scan.row.values = row.values;
        source.scan.row.rowid = row.rowid;
    }

    fn updateOne(self: *Mutation, identity: writer_module.Identity, supplied: []const Value) Error!void {
        const old = try self.writer.load(identity) orelse return;
        show(self.current, old);
        try self.assign(old, self.assignments, if (self.takes_values_from_source) supplied else null, self.conflict);
    }

    fn assign(self: *Mutation, old: Row, assignments: Assignments, supplied: ?[]const Value, conflict: ?ast.ConflictAction) Error!void {
        const values = try self.ctx.arena().dupe(Value, old.values);
        var explicit_rowid: ?Value = null;
        for (assignments.items, 0..) |assignment, i| {
            // 式が読むのは old の値なので、結果は代入先へ直接書ける
            const position = assignment.position orelse {
                explicit_rowid = if (supplied) |row| row[i] else try eval.eval(self.ctx, assignment.expr);
                continue;
            };
            if (supplied) |row| values[position] = row[i] else try eval.evalInto(self.ctx, assignment.expr, &values[position]);
        }
        const outcome, const row = try self.writer.updateRow(old, values, assignments.columns, explicit_rowid, conflict);
        if (outcome == .written) try self.addResult(row);
    }

    fn changeView(self: *Mutation, found: []const Value) Error!void {
        const width = self.writer.table.columns.len;
        const old: Row = .{ .rowid = -1, .values = try self.ctx.arena().dupe(Value, found[0..width]) };
        var new: ?Row = null;
        if (self.event == .update) {
            new = .{ .rowid = -1, .values = try self.ctx.arena().dupe(Value, old.values) };
            for (self.assignments.items, found[width..]) |assignment, value| new.?.values[assignment.position.?] = value;
        }
        _ = try self.writer.triggers.fire(.instead_of, old, new);
        self.ctx.db.countChange();
        try self.addResult(new orelse old);
    }

    fn addResult(self: *Mutation, row: Row) Error!void {
        if (self.returning.len == 0) return;
        var storage = self.result_storage.promote(self.ctx.gpa);
        defer self.result_storage = storage.state;
        const arena = storage.allocator();
        show(self.current, row);
        try self.results.append(arena, try rowmap.dupeRow(arena, try eval.evalRow(self.ctx, self.returning)));
    }
};
