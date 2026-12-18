const std = @import("std");
const ast = @import("ast.zig");
const eval = @import("eval.zig");
const os = @import("os.zig");
const parser_module = @import("parser.zig");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Scope = @import("binder.zig").Scope;
const Context = @import("context.zig").Context;
const Mutation = @import("mutation.zig").Mutation;
const Query = @import("select.zig").Query;
const Row = @import("writer.zig").Row;
const Source = @import("source.zig").Source;
const Error = os.Error;
const Expr = ast.Expr;
const Value = value_module.Value;

/// SQLite の上限は 1000。1 段ごとにスタックを使うので、WASM や別スレッドの小さいスタックでもあふれない値にする
const max_trigger_depth = 100;

/// 実行できる形にした SELECT / INSERT / UPDATE / DELETE
pub const Action = union(enum) {
    query: *Query,
    mutation: *Mutation,

    pub fn compile(binder: *Binder, statement: *ast.Statement) Error!Action {
        return switch (statement.*) {
            .select => |select| .{ .query = try binder.compileSelect(select) },
            else => .{ .mutation = try Mutation.compile(binder, statement) },
        };
    }

    fn run(self: Action) Error!void {
        switch (self) {
            .query => |query| {
                defer query.reset();
                try query.open();
                while (try query.next()) {}
            },
            .mutation => |mutation| {
                defer mutation.reset();
                try mutation.run();
            },
        }
    }
};

/// 文の途中で別の文を動かす間、副問い合わせのキャッシュと変更数を切り替える
const Nested = struct {
    ctx: *Context,
    run: u64,
    parameters: []Value,
    changes: i64,
    last_insert_rowid: i64,

    fn enter(ctx: *Context, parameters: []Value) Error!Nested {
        const saved: Nested = .{
            .ctx = ctx,
            .run = ctx.run,
            .parameters = ctx.parameters,
            .changes = ctx.db.changes,
            .last_insert_rowid = ctx.db.last_insert_rowid,
        };
        if (ctx.trigger_depth == max_trigger_depth) return ctx.fail("too many levels of trigger recursion", .{});
        ctx.trigger_depth += 1;
        ctx.run = ctx.db.nextRun();
        ctx.parameters = parameters;
        return saved;
    }

    fn leave(self: Nested) void {
        self.ctx.trigger_depth -= 1;
        self.ctx.run = self.run;
        self.ctx.parameters = self.parameters;
        self.ctx.db.changes = self.changes;
        self.ctx.db.last_insert_rowid = self.last_insert_rowid;
    }
};

/// 同じ SQL のコンパイル結果を使い回す。自己参照の外部キーでは同じ SQL が再帰するので、実行中のものは渡さない
fn acquire(ctx: *Context, sql: []const u8) Error!Action {
    if (ctx.programs.getPtr(sql)) |idle| if (idle.pop()) |action| return action;
    const arena = ctx.program_arena;
    const parameters = try arena.create(parser_module.Parameters);
    parameters.* = .{};
    var parser = parser_module.Parser.init(arena, try arena.dupe(u8, sql), parameters);
    const statement = try arena.create(ast.Statement);
    statement.* = parser.statement() catch |err| return ctx.parseFailure(&parser, err);
    var binder: Binder = .{ .ctx = ctx, .arena = arena, .schema = ctx.db.schema, .parameters = parameters };
    return Action.compile(&binder, statement);
}

fn giveBack(ctx: *Context, sql: []const u8, action: Action) Error!void {
    const arena = ctx.program_arena;
    if (ctx.programs.getPtr(sql)) |idle| return idle.append(arena, action);
    var idle: std.ArrayList(Action) = .empty;
    try idle.append(arena, action);
    try ctx.programs.put(arena, try arena.dupe(u8, sql), idle);
}

pub fn hasRow(ctx: *Context, sql: []const u8, values: []const Value) Error!bool {
    const action = try acquire(ctx, sql);
    const nested = try Nested.enter(ctx, @constCast(values));
    defer nested.leave();
    const mark = ctx.temp.mark();
    defer ctx.temp.release(mark);
    const is_found = found: {
        defer action.query.reset();
        try action.query.open();
        break :found try action.query.next();
    };
    try giveBack(ctx, sql, action);
    return is_found;
}

pub fn runNested(ctx: *Context, sql: []const u8, values: []const Value) Error!void {
    const action = try acquire(ctx, sql);
    const nested = try Nested.enter(ctx, @constCast(values));
    defer nested.leave();
    const mark = ctx.temp.mark();
    defer ctx.temp.release(mark);
    try action.run();
    try giveBack(ctx, sql, action);
}

// ---- トリガー ----

const Trigger = struct {
    definition: *schema.Trigger,
    when: ?*Expr = null,
    actions: ?[]Action = null,
};

/// 1 つの変更文で起動しうるトリガー。本体は初めて起動するときにコンパイルする
pub const TriggerSet = struct {
    ctx: *Context,
    arena: std.mem.Allocator,
    items: []Trigger,
    old: *Source = undefined,
    new: *Source = undefined,

    pub fn init(binder: *Binder, table: *const schema.Table, definitions: []const *schema.Trigger) Error!TriggerSet {
        const items = try binder.arena.alloc(Trigger, definitions.len);
        for (definitions, items) |definition, *item| item.* = .{ .definition = definition };
        var set: TriggerSet = .{ .ctx = binder.ctx, .arena = binder.arena, .items = items };
        if (items.len > 0) {
            set.old = try binder.rowSource(table, "old");
            set.new = try binder.rowSource(table, "new");
        }
        return set;
    }

    pub fn has(self: *const TriggerSet, timing: ast.TriggerTiming, event: ast.TriggerEvent) bool {
        for (self.items) |item| if (item.definition.timing == timing and item.definition.event == event) return true;
        return false;
    }

    /// RAISE(IGNORE) で中止されたら false
    pub fn fire(self: *TriggerSet, timing: ast.TriggerTiming, old: ?Row, new: ?Row) Error!bool {
        const event: ast.TriggerEvent = if (old == null) .insert else if (new == null) .delete else .update;
        if (!self.has(timing, event)) return true;
        if (old) |row| self.old.scan.row.show(row.rowid, row.values);
        if (new) |row| self.new.scan.row.show(row.rowid, row.values);
        for (self.items) |*item| {
            if (item.definition.timing != timing or item.definition.event != event) continue;
            if (item.definition.is_running and !self.ctx.db.recursive_triggers) continue;
            self.run(item, old != null, new != null) catch |err| {
                if (err == error.Ignore) return false;
                return err;
            };
        }
        return true;
    }

    fn run(self: *TriggerSet, item: *Trigger, has_old: bool, has_new: bool) Error!void {
        const ctx = self.ctx;
        const was_running = item.definition.is_running;
        item.definition.is_running = true;
        defer item.definition.is_running = was_running;
        if (item.actions == null) try self.compile(item, has_old, has_new);
        const nested = try Nested.enter(ctx, &.{});
        defer nested.leave();
        const mark = ctx.temp.mark();
        defer ctx.temp.release(mark);
        if (item.when) |when| if (!try eval.isTrue(ctx, when)) return;
        for (item.actions.?) |action| {
            ctx.run = ctx.db.nextRun();
            try action.run();
        }
    }

    pub fn compile(self: *TriggerSet, item: *Trigger, has_old: bool, has_new: bool) Error!void {
        const was_compiling = item.definition.is_compiling;
        item.definition.is_compiling = true;
        defer item.definition.is_compiling = was_compiling;
        const parameters = try self.arena.create(parser_module.Parameters);
        parameters.* = .{};
        var parser = parser_module.Parser.init(self.arena, item.definition.text, parameters);
        const parsed = parser.statement() catch |err| return self.ctx.parseFailure(&parser, err);
        const definition = parsed.create_trigger;
        var sources: std.ArrayList(*Source) = .empty;
        if (has_old) try sources.append(self.arena, self.old);
        if (has_new) try sources.append(self.arena, self.new);
        var scope: Scope = .{ .sources = sources.items };
        var binder: Binder = .{ .ctx = self.ctx, .arena = self.arena, .schema = self.ctx.db.schema, .parameters = parameters, .scope = &scope, .is_in_definition = true };
        if (definition.when) |when| try binder.bind(when);
        item.when = definition.when;
        const actions = try self.arena.alloc(Action, definition.body.len);
        for (definition.body, actions) |*statement, *action| action.* = try Action.compile(&binder, statement);
        item.actions = actions;
    }
};
