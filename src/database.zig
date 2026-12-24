const std = @import("std");
const ast = @import("ast.zig");
const auto_vacuum = @import("auto_vacuum.zig");
const btree = @import("btree.zig");
const ddl = @import("ddl.zig");
const explain = @import("explain.zig");
const foreign_key = @import("foreign_key.zig");
const os = @import("os.zig");
const parser_module = @import("parser.zig");
const pragma = @import("pragma.zig");
const program = @import("program.zig");
const rowmap = @import("rowmap.zig");
const schema_module = @import("schema.zig");
const tokenizer = @import("tokenizer.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Context = @import("context.zig").Context;
const Temp = @import("context.zig").Temp;
const Pager = @import("pager.zig").Pager;
const CheckpointMode = @import("wal.zig").CheckpointMode;
const CheckpointResult = @import("wal.zig").CheckpointResult;
const Allocator = std.mem.Allocator;
const Schema = schema_module.Schema;

pub const Error = os.Error;
pub const Value = value_module.Value;

const NamedSavepoint = struct {
    name: []const u8,
    /// まだ何も書き込んでいない時点で作られたなら null
    depth: ?usize,
};

/// 後で確かめる外部キー。値の複製を arena が持つ
const CheckList = struct {
    arena_state: std.heap.ArenaAllocator,
    items: std.ArrayList(foreign_key.PendingCheck) = .empty,

    fn clear(self: *CheckList) void {
        self.items = .empty;
        _ = self.arena_state.reset(.free_all);
    }
};

pub const Database = struct {
    gpa: Allocator,
    pager: Pager,
    schema: *Schema,
    prng: std.Random.DefaultPrng,
    changes: i64 = 0,
    total_changes: i64 = 0,
    last_insert_rowid: i64 = 0,
    enforces_foreign_keys: bool = true,
    /// DROP TABLE のために行を消している表。DELETE トリガーを起動しない
    dropping_table: ?*const schema_module.Table = null,
    /// UPDATE の途中で、REPLACE の DELETE トリガーを実行している書き込み。その間、ほかからは同じ表に書き込めない
    pinned_writer: ?*const @import("writer.zig").TableWriter = null,
    /// 次のコミットまで、全ての外部キーを遅延制約として扱う
    defers_foreign_keys: bool = false,
    /// トリガーが自分自身を起動してよいか。REPLACE で消える行の DELETE トリガーも、これが真のときだけ実行する
    recursive_triggers: bool = false,
    message: std.ArrayList(u8) = .empty,
    /// 直前の prepare が SQL の解析で失敗したときの、渡した SQL の中のバイト位置。ほかの失敗では null
    error_offset: ?usize = null,
    in_transaction: bool = false,
    /// BEGIN ではなく SAVEPOINT で始めたトランザクションか
    starts_with_savepoint: bool = false,
    /// トランザクション全体で 1 つ持つ読み取りロック
    holds_read: bool = false,
    savepoints: std.ArrayList(NamedSavepoint) = .empty,
    immediate_checks: CheckList,
    deferred_checks: CheckList,
    /// 行を返している途中の SELECT
    active: std.ArrayList(*Statement) = .empty,
    run_count: u64 = 0,
    /// 解放した文の領域。短い文を続けて実行するときに使い回す
    spare_arena: Temp,
    /// 解放した文の一時領域
    spare_temp: ?Temp = null,
    /// 書き込むレコードを組み立てる領域。組み立てた直後に B-tree へ渡す
    record_buffer: std.ArrayList(u8) = .empty,

    pub const Options = struct { create: bool = true };

    /// path が空か ":memory:" なら、メモリ上だけの DB を作る
    pub fn open(gpa: Allocator, path: []const u8, options: Options) Error!*Database {
        const db = try gpa.create(Database);
        errdefer gpa.destroy(db);
        var pager = try Pager.open(gpa, path, options.create);
        errdefer pager.close();
        const schema = try gpa.create(Schema);
        // 最初に使うときに読み込む
        schema.* = .{ .arena_state = .init(gpa), .is_stale = true };
        db.* = .{
            .gpa = gpa,
            .pager = pager,
            .schema = schema,
            .prng = .init(os.randomSeed()),
            .immediate_checks = .{ .arena_state = .init(gpa) },
            .deferred_checks = .{ .arena_state = .init(gpa) },
            .spare_arena = .{ .gpa = gpa },
        };
        return db;
    }

    /// 全ての Statement を先に解放しておく
    pub fn close(self: *Database) void {
        if (self.in_transaction) self.rollbackTransaction();
        const gpa = self.gpa;
        self.pager.close();
        self.schema.release();
        self.message.deinit(gpa);
        self.savepoints.deinit(gpa);
        self.active.deinit(gpa);
        self.immediate_checks.arena_state.deinit();
        self.deferred_checks.arena_state.deinit();
        self.spare_arena.deinit();
        if (self.spare_temp) |*temp| temp.deinit();
        self.record_buffer.deinit(gpa);
        gpa.destroy(self);
    }

    // ---- エラー ----

    pub fn fail(self: *Database, err: Error, comptime format: []const u8, args: anytype) Error {
        var message: std.ArrayList(u8) = .empty;
        message.print(self.gpa, format, args) catch return error.OutOfMemory;
        // args が古いメッセージを指すことがあるので、書き終えてから解放する
        self.message.deinit(self.gpa);
        self.message = message;
        return err;
    }

    /// 直前に失敗した操作の説明
    pub fn errorMessage(self: *const Database, err: Error) []const u8 {
        if (self.message.items.len > 0) return self.message.items;
        return switch (err) {
            error.OutOfMemory => "out of memory",
            error.Io => "disk I/O error",
            error.CantOpen => "unable to open database file",
            error.ReadOnly => "attempt to write a readonly database",
            error.Busy => "database is locked",
            error.Corrupt => "database disk image is malformed",
            error.NotADatabase => "file is not a database",
            error.Constraint => "constraint failed",
            error.Sql => "SQL logic error",
            error.Unsupported => "unsupported database format",
            error.Interrupted => "interrupted",
            error.SchemaChanged => "database schema has changed",
            error.Ignore => "RAISE() may only be used within a trigger-program",
        };
    }

    // ---- SQL の実行 ----

    /// 最初の 1 文だけを準備する。残りは Statement.tail に入る
    pub fn prepare(self: *Database, sql: []const u8) Error!*Statement {
        self.message.clearRetainingCapacity();
        self.error_offset = null;
        const statement = try self.gpa.create(Statement);
        errdefer self.gpa.destroy(statement);
        // 長いスクリプトの残り全部を、1 文ごとに複製しない
        const first = sql[0 .. tokenizer.statementEnd(sql) orelse sql.len];
        statement.* = .{ .db = self, .arena_state = self.spare_arena, .ctx = .init(self), .sql = try self.gpa.dupe(u8, first) };
        self.spare_arena = .{ .gpa = self.gpa };
        errdefer statement.release();
        try statement.compile();
        statement.tail = sql[statement.consumed..];
        return statement;
    }

    /// 全ての文を実行し、結果の行は捨てる
    pub fn exec(self: *Database, sql: []const u8) Error!void {
        var rest = sql;
        while (rest.len > 0) {
            const statement = try self.prepare(rest);
            defer statement.deinit();
            while (try statement.step()) {}
            rest = statement.tail;
        }
    }

    /// DB ファイルと同じ形式のバイト列を返す。解放は呼び出し側で行う
    pub fn serialize(self: *Database, gpa: Allocator) Error![]u8 {
        self.message.clearRetainingCapacity();
        try self.pager.beginRead();
        defer self.pager.endRead();
        return self.pager.serialize(gpa);
    }

    /// メモリ上の DB の内容を、DB ファイルの内容で置き換える
    pub fn deserialize(self: *Database, bytes: []const u8) Error!void {
        self.message.clearRetainingCapacity();
        if (self.in_transaction) return self.fail(error.Sql, "cannot deserialize within a transaction", .{});
        try self.pager.deserialize(bytes);
        self.schema.is_stale = true;
    }

    pub fn nextRun(self: *Database) u64 {
        self.run_count += 1;
        return self.run_count;
    }

    pub fn countChange(self: *Database) void {
        self.changes += 1;
        self.total_changes += 1;
    }

    // ---- スキーマ ----

    /// 読み取りロックを取った状態で呼ぶ
    fn refreshSchema(self: *Database) Error!void {
        if (!self.schema.is_stale and self.schema.cookie == try self.pager.headerField(.schema_cookie)) return;
        try self.reloadSchema();
    }

    pub fn reloadSchema(self: *Database) Error!void {
        const loaded = try Schema.load(self.gpa, &self.pager);
        self.schema.release();
        self.schema = loaded;
    }

    // ---- トランザクション ----

    fn beginRead(self: *Database, will_write: bool) Error!void {
        if (will_write) try self.pager.beginReadForWrite() else try self.pager.beginRead();
    }

    fn holdTransactionRead(self: *Database, will_write: bool) Error!void {
        if (!self.in_transaction or self.holds_read) return;
        try self.beginRead(will_write);
        self.holds_read = true;
    }

    /// 書き込みで B-tree が変わる前に、実行中の SELECT の残りを読み出しておく
    fn drainActive(self: *Database) Error!void {
        while (self.active.items.len > 0) {
            const statement = self.active.items[self.active.items.len - 1];
            try statement.action.query.drain();
            statement.stopReading();
        }
    }

    fn beginWrite(self: *Database) Error!void {
        try self.drainActive();
        const is_new = self.pager.page_count == 0;
        try self.pager.beginWrite();
        if (is_new) try btree.initSchemaTree(&self.pager);
    }

    pub fn begin(self: *Database, is_immediate: bool) Error!void {
        if (self.in_transaction) return self.fail(error.Sql, "cannot start a transaction within a transaction", .{});
        self.in_transaction = true;
        if (!is_immediate) return;
        errdefer self.rollbackTransaction();
        try self.holdTransactionRead(true);
        try self.beginWrite();
    }

    pub fn commit(self: *Database, ctx: *Context) Error!void {
        if (!self.in_transaction) return self.fail(error.Sql, "cannot commit - no transaction is active", .{});
        try self.verify(ctx, &self.deferred_checks);
        try self.commitPages();
        self.endTransaction();
    }

    fn commitPages(self: *Database) Error!void {
        if (self.pager.in_write and try self.pager.autoVacuum() == .full) {
            try self.drainActive();
            try auto_vacuum.compact(&self.pager);
        }
        try self.pager.commit();
    }

    pub fn rollback(self: *Database) Error!void {
        if (!self.in_transaction) return self.fail(error.Sql, "cannot rollback - no transaction is active", .{});
        try self.drainActive();
        self.rollbackTransaction();
    }

    fn rollbackTransaction(self: *Database) void {
        self.pager.rollback();
        self.endTransaction();
    }

    fn endTransaction(self: *Database) void {
        self.in_transaction = false;
        self.starts_with_savepoint = false;
        self.defers_foreign_keys = false;
        self.truncateSavepoints(0);
        self.deferred_checks.clear();
        if (self.holds_read) self.pager.endRead();
        self.holds_read = false;
    }

    fn autocommit(self: *Database, ctx: *Context) Error!void {
        if (self.in_transaction) return;
        errdefer self.pager.rollback();
        defer self.deferred_checks.clear();
        try self.verify(ctx, &self.deferred_checks);
        try self.commitPages();
    }

    // ---- WAL ----

    fn isBusyReading(self: *const Database) bool {
        return self.in_transaction or self.pager.readers != 0;
    }

    pub fn setWal(self: *Database, enabled: bool) Error!void {
        // SQLite と同じく、書き込みの途中なら何もしない
        if (self.pager.file == null or self.pager.in_write or try self.pager.usesWal() == enabled) return;
        if (self.isBusyReading()) {
            return self.fail(error.Sql, "cannot change {s} wal mode from within a transaction", .{if (enabled) "into" else "out of"});
        }
        if (enabled) try self.beginWrite() else try self.pager.leaveWal();
        errdefer self.pager.rollback();
        try self.pager.setFormatVersion(if (enabled) 2 else 1);
        try self.pager.commit();
    }

    pub fn checkpoint(self: *Database, mode: CheckpointMode) Error!CheckpointResult {
        if (self.isBusyReading()) return self.fail(error.Busy, "database table is locked", .{});
        return self.pager.checkpoint(mode);
    }

    // ---- セーブポイント ----

    fn truncateSavepoints(self: *Database, len: usize) void {
        while (self.savepoints.items.len > len) self.gpa.free(self.savepoints.pop().?.name);
    }

    fn findSavepoint(self: *Database, name: []const u8) Error!usize {
        var i = self.savepoints.items.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(self.savepoints.items[i].name, name)) return i;
        }
        return self.fail(error.Sql, "no such savepoint: {s}", .{name});
    }

    pub fn savepoint(self: *Database, name: []const u8) Error!void {
        try self.savepoints.ensureUnusedCapacity(self.gpa, 1);
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        const depth = if (self.pager.in_write) try self.pager.pushSavepoint() else null;
        self.savepoints.appendAssumeCapacity(.{ .name = owned_name, .depth = depth });
        if (!self.in_transaction) self.starts_with_savepoint = true;
        self.in_transaction = true;
    }

    /// BEGIN なしで始めた最も外側のセーブポイントなら、コミットする
    pub fn releaseSavepoint(self: *Database, ctx: *Context, name: []const u8) Error!void {
        const position = try self.findSavepoint(name);
        if (position == 0 and self.starts_with_savepoint) return self.commit(ctx);
        for (self.savepoints.items[position..]) |entry| {
            const depth = entry.depth orelse continue;
            try self.pager.releaseSavepoint(depth);
            break;
        }
        self.truncateSavepoints(position);
    }

    pub fn rollbackToSavepoint(self: *Database, name: []const u8) Error!void {
        const position = try self.findSavepoint(name);
        try self.drainActive();
        if (self.savepoints.items[position].depth) |depth| {
            self.pager.rollbackToSavepoint(depth) catch |err| {
                self.rollbackTransaction();
                return err;
            };
        } else self.pager.rollback();
        self.truncateSavepoints(position + 1);
    }

    // ---- 外部キー ----

    pub fn postponeCheck(self: *Database, is_deferred: bool, check: foreign_key.PendingCheck) Error!void {
        const list = if (is_deferred or self.defers_foreign_keys) &self.deferred_checks else &self.immediate_checks;
        const arena = list.arena_state.allocator();
        try list.items.append(arena, .{
            .child = try arena.dupe(u8, check.child),
            .key_position = check.key_position,
            .values = try rowmap.dupeRow(arena, check.values),
        });
    }

    fn verify(self: *Database, ctx: *Context, list: *CheckList) Error!void {
        for (list.items.items) |check| {
            if (!try foreign_key.holds(ctx, check)) return self.fail(error.Constraint, "FOREIGN KEY constraint failed", .{});
        }
    }

    /// 失敗した文の変更を、競合時の動作に従って取り消す
    fn undo(self: *Database, depth: ?usize, err: Error, raised: ?ast.ConflictAction) void {
        self.immediate_checks.clear();
        const action = if (err == error.Constraint) raised orelse .abort else .abort;
        if (!self.in_transaction) {
            self.deferred_checks.clear();
            if (action == .fail) self.commitPages() catch self.pager.rollback() else self.pager.rollback();
            return;
        }
        const leaves_partial_write = depth == null and err != error.Constraint and err != error.Sql;
        if (action == .rollback or leaves_partial_write) return self.rollbackTransaction();
        const known = depth orelse return;
        if (action != .fail) self.pager.rollbackToSavepoint(known) catch return self.rollbackTransaction();
        self.pager.releaseSavepoint(known) catch self.rollbackTransaction();
    }
};

const Action = union(enum) {
    empty,
    query: *@import("select.zig").Query,
    mutation: *@import("mutation.zig").Mutation,
    command: *ast.Statement,
    /// EXPLAIN QUERY PLAN の行。コンパイルのときに作る
    explain: []const []const Value,
};

pub const Statement = struct {
    db: *Database,
    arena_state: Temp,
    ctx: Context,
    sql: []const u8,
    consumed: usize = 0,
    /// prepare に渡した SQL のうち、この文より後の部分
    tail: []const u8 = "",
    schema: ?*Schema = null,
    action: Action = .empty,
    parameters: parser_module.Parameters = .{},
    bound: []Value = &.{},
    column_names: []const []const u8 = &.{},
    /// RETURNING や PRAGMA のように、実行し終えてから返す行
    rows: ?[]const []const Value = null,
    row_position: usize = 0,
    current: []const Value = &.{},
    is_running: bool = false,
    is_reading: bool = false,
    /// DDL や PRAGMA は実行のたびに解析し直す
    needs_compile: bool = false,

    pub fn deinit(self: *Statement) void {
        self.reset();
        self.release();
        self.db.gpa.destroy(self);
    }

    fn release(self: *Statement) void {
        const gpa = self.db.gpa;
        for (self.bound) |value| freeValue(gpa, value);
        gpa.free(self.bound);
        self.ctx.deinit();
        self.arena_state.reset(64 * 1024);
        std.mem.swap(Temp, &self.arena_state, &self.db.spare_arena);
        self.arena_state.deinit();
        if (self.schema) |schema| schema.release();
        gpa.free(self.sql);
    }

    // ---- 準備 ----

    fn needsSchema(statement: *const ast.Statement) bool {
        return switch (statement.*) {
            .empty, .begin, .commit, .rollback, .savepoint, .release => false,
            .pragma => |definition| !pragma.isSetting(definition.name),
            else => true,
        };
    }

    fn compile(self: *Statement) Error!void {
        const db = self.db;
        self.ctx.deinit();
        self.ctx = .init(db);
        self.action = .empty;
        self.arena_state.release(.{});
        const arena = self.arena_state.allocator();
        self.ctx.program_arena = arena;
        self.parameters = .{};
        self.column_names = &.{};
        self.needs_compile = false;

        var parser = parser_module.Parser.init(arena, self.sql, &self.parameters);
        const statement = try arena.create(ast.Statement);
        statement.* = parser.statement() catch |err| {
            if (err == error.Sql) db.error_offset = parser.position();
            return self.ctx.parseFailure(&parser, err);
        };
        self.consumed = parser.position();
        self.ctx.qualified = parser.qualified.items;
        if (needsSchema(statement)) {
            try db.pager.beginRead();
            defer db.pager.endRead();
            try db.refreshSchema();
            if (self.schema) |schema| schema.release();
            self.schema = db.schema;
            db.schema.references += 1;
            try self.plan(arena, statement);
        } else if (statement.* != .empty) try self.plan(arena, statement);
        try self.resizeBound();
    }

    fn plan(self: *Statement, arena: Allocator, statement: *ast.Statement) Error!void {
        switch (statement.*) {
            .select, .insert, .update, .delete => {},
            .pragma => |definition| {
                self.column_names = pragma.columnNames(definition.name, definition.argument != null);
                self.action = .{ .command = statement };
                return;
            },
            .explain => |target| {
                self.column_names = explain.column_names;
                var binder: Binder = .{ .ctx = &self.ctx, .arena = arena, .schema = self.db.schema, .parameters = &self.parameters };
                // 表を読み書きしない文には、計画の行がない
                const is_data = switch (target.*) {
                    .select, .insert, .update, .delete => true,
                    else => false,
                };
                self.action = .{ .explain = if (is_data) try explain.rows(arena, try program.Action.compile(&binder, target)) else &.{} };
                return;
            },
            else => {
                self.action = .{ .command = statement };
                return;
            },
        }
        var binder: Binder = .{ .ctx = &self.ctx, .arena = arena, .schema = self.db.schema, .parameters = &self.parameters };
        self.action = switch (try program.Action.compile(&binder, statement)) {
            .query => |query| .{ .query = query },
            .mutation => |mutation| .{ .mutation = mutation },
        };
        const columns = switch (self.action) {
            .query => |query| query.columns,
            .mutation => |mutation| mutation.columns,
            else => unreachable,
        };
        const names = try arena.alloc([]const u8, columns.len);
        for (columns, names) |info, *name| name.* = info.name;
        self.column_names = names;
    }

    // ---- パラメータ ----

    fn freeValue(gpa: Allocator, value: Value) void {
        switch (value) {
            .text, .blob => |bytes| gpa.free(bytes),
            else => {},
        }
    }

    fn resizeBound(self: *Statement) Error!void {
        if (self.bound.len == self.parameters.count) return;
        const resized = try self.db.gpa.alloc(Value, self.parameters.count);
        @memset(resized, .null);
        self.db.gpa.free(self.bound);
        self.bound = resized;
    }

    pub fn parameterCount(self: *const Statement) usize {
        return self.bound.len;
    }

    /// 名前は先頭の `:` `@` `$` も含む。番号は 1 から始まる
    pub fn parameterIndex(self: *const Statement, name: []const u8) ?usize {
        return self.parameters.find(name) orelse null;
    }

    /// 番号は 1 から始まる。文字列と BLOB は複製する
    pub fn bindValue(self: *Statement, index: usize, value: Value) Error!void {
        if (index == 0 or index > self.bound.len) return self.db.fail(error.Sql, "column index out of range", .{});
        const copy = try value.dupe(self.db.gpa);
        const slot = &self.bound[index - 1];
        freeValue(self.db.gpa, slot.*);
        slot.* = copy;
    }

    pub fn clearBindings(self: *Statement) void {
        for (self.bound) |*value| {
            freeValue(self.db.gpa, value.*);
            value.* = .null;
        }
    }

    // ---- 実行 ----

    /// 次の行があれば true。false を返した後にもう一度呼ぶと、最初から実行する
    pub fn step(self: *Statement) Error!bool {
        errdefer self.reset();
        if (!self.is_running) try self.start();
        if (try self.advance()) return true;
        self.reset();
        return false;
    }

    fn advance(self: *Statement) Error!bool {
        if (self.rows) |rows| {
            if (self.row_position == rows.len) return false;
            self.current = rows[self.row_position];
            self.row_position += 1;
            return true;
        }
        if (self.action != .query) return false;
        if (!try self.action.query.next()) return false;
        self.current = self.action.query.row;
        return true;
    }

    /// 実行しても DB を変えない文か。BEGIN と COMMIT も書く文として扱う
    pub fn isReadOnly(self: *const Statement) bool {
        return !self.writes();
    }

    fn writes(self: *const Statement) bool {
        return switch (self.action) {
            .empty, .query, .explain => false,
            .mutation => true,
            .command => |command| switch (command.*) {
                .pragma => |definition| pragma.isWrite(definition.name, definition.argument != null),
                .analyze => false,
                else => true,
            },
        };
    }

    fn start(self: *Statement) Error!void {
        const db = self.db;
        db.message.clearRetainingCapacity();
        if (self.needs_compile) try self.compile();
        self.is_running = true;
        if (self.schema != null) {
            const will_write = self.writes();
            try db.holdTransactionRead(will_write);
            try db.beginRead(will_write);
            self.is_reading = true;
            try db.refreshSchema();
            if (self.schema != db.schema) try self.compile();
        }
        self.ctx.run = db.nextRun();
        self.ctx.raised = null;
        self.ctx.parameters = self.bound;
        switch (self.action) {
            .empty => {},
            .explain => |rows| self.rows = rows,
            .query => |query| {
                try db.active.append(db.gpa, self);
                try query.open();
            },
            .mutation => |mutation| {
                try self.write();
                self.rows = mutation.results.items;
            },
            .command => |command| {
                self.needs_compile = true;
                try self.runCommand(command);
            },
        }
    }

    fn runCommand(self: *Statement, command: *ast.Statement) Error!void {
        const db = self.db;
        switch (command.*) {
            .begin => |kind| try db.begin(kind == .immediate),
            .commit => try db.commit(&self.ctx),
            .rollback => |name| if (name) |known| try db.rollbackToSavepoint(known) else try db.rollback(),
            .savepoint => |name| try db.savepoint(name),
            .release => |name| try db.releaseSavepoint(&self.ctx, name),
            .analyze => |target| try ddl.checkAnalyzeTarget(&self.ctx, target),
            .pragma => |definition| {
                const is_write = pragma.isWrite(definition.name, definition.argument != null) or
                    try pragma.changesAutoVacuum(&db.pager, definition.name, definition.argument != null);
                if (is_write) return self.write();
                self.rows = try pragma.run(&self.ctx, definition.name, definition.argument);
            },
            else => try self.write(),
        }
    }

    /// 文全体が成功するか、何も変わらないかのどちらかにする
    fn write(self: *Statement) Error!void {
        const db = self.db;
        try db.beginWrite();
        var depth: ?usize = null;
        self.performIn(&depth) catch |err| {
            self.closeCursors();
            // FAIL で残す行も、外部キーには違反できない
            if (self.ctx.raised == .fail) db.verify(&self.ctx, &db.immediate_checks) catch {
                self.ctx.raised = .abort;
            };
            db.undo(depth, err, self.ctx.raised);
            return err;
        };
        self.closeCursors();
        if (depth) |known| try db.pager.releaseSavepoint(known);
        try db.autocommit(&self.ctx);
    }

    /// depth には、作ったセーブポイントの深さを書く
    fn performIn(self: *Statement, depth: *?usize) Error!void {
        const db = self.db;
        const is_needed = self.action != .mutation or try self.action.mutation.collectTargets();
        if (db.in_transaction and is_needed) depth.* = try db.pager.pushSavepoint();
        return self.perform();
    }

    fn perform(self: *Statement) Error!void {
        switch (self.action) {
            .mutation => |mutation| {
                self.db.changes = 0;
                try mutation.run();
            },
            .command => |command| switch (command.*) {
                .pragma => |definition| self.rows = try pragma.run(&self.ctx, definition.name, definition.argument),
                else => try ddl.run(&self.ctx, command),
            },
            else => unreachable,
        }
        defer self.db.immediate_checks.clear();
        try self.db.verify(&self.ctx, &self.db.immediate_checks);
    }

    fn closeCursors(self: *Statement) void {
        if (self.action == .mutation) self.action.mutation.closeCursors();
    }

    fn stopReading(self: *Statement) void {
        if (std.mem.findScalar(*Statement, self.db.active.items, self)) |position| _ = self.db.active.swapRemove(position);
        // 相関副問い合わせが持ち続けた根のページを手放す
        for (self.ctx.queries.items) |query| query.reset();
        if (self.is_reading) self.db.pager.endRead();
        self.is_reading = false;
    }

    /// 実行を中断して最初に戻す。バインドした値は残る
    pub fn reset(self: *Statement) void {
        if (!self.is_running) return;
        switch (self.action) {
            .query => |query| query.reset(),
            .mutation => |mutation| mutation.reset(),
            else => {},
        }
        self.stopReading();
        self.ctx.temp.release(.{});
        self.rows = null;
        self.row_position = 0;
        self.current = &.{};
        self.is_running = false;
    }

    // ---- 結果 ----

    pub fn columnCount(self: *const Statement) usize {
        return self.column_names.len;
    }

    pub fn columnName(self: *const Statement, index: usize) []const u8 {
        return self.column_names[index];
    }

    /// 次に step か reset を呼ぶまで有効
    pub fn column(self: *const Statement, index: usize) Value {
        return if (index < self.current.len) self.current[index] else .null;
    }
};
