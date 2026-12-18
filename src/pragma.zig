const std = @import("std");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const auto_vacuum = @import("auto_vacuum.zig");
const os = @import("os.zig");
const pager_module = @import("pager.zig");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const Binder = @import("binder.zig").Binder;
const Context = @import("context.zig").Context;
const Pager = pager_module.Pager;
const Parameters = @import("parser.zig").Parameters;
const TableWriter = @import("writer.zig").TableWriter;
const CheckpointMode = @import("wal.zig").CheckpointMode;
const foreign_key = @import("foreign_key.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

const Kind = enum {
    application_id,
    auto_vacuum,
    busy_timeout,
    cache_size,
    database_list,
    defer_foreign_keys,
    encoding,
    foreign_key_check,
    foreign_key_list,
    foreign_keys,
    freelist_count,
    incremental_vacuum,
    index_info,
    index_list,
    integrity_check,
    journal_mode,
    page_count,
    page_size,
    quick_check,
    recursive_triggers,
    schema_version,
    synchronous,
    table_info,
    table_list,
    table_xinfo,
    user_version,
    wal_autocheckpoint,
    wal_checkpoint,
};

fn kindOf(name: []const u8) ?Kind {
    for (std.enums.values(Kind)) |kind| if (std.ascii.eqlIgnoreCase(@tagName(kind), name)) return kind;
    return null;
}

/// 知らない PRAGMA と、設定するだけの PRAGMA は行を返さない
pub fn columnNames(name: []const u8, has_argument: bool) []const []const u8 {
    const kind = kindOf(name) orelse return &.{};
    return switch (kind) {
        .table_info => &.{ "cid", "name", "type", "notnull", "dflt_value", "pk" },
        .table_xinfo => &.{ "cid", "name", "type", "notnull", "dflt_value", "pk", "hidden" },
        .table_list => &.{ "schema", "name", "type", "ncol", "wr", "strict" },
        .index_list => &.{ "seq", "name", "unique", "origin", "partial" },
        .index_info => &.{ "seqno", "cid", "name" },
        .foreign_key_check => &.{ "table", "rowid", "parent", "fkid" },
        .foreign_key_list => &.{ "id", "seq", "table", "from", "to", "on_update", "on_delete", "match" },
        .database_list => &.{ "seq", "name", "file" },
        .busy_timeout => &.{"timeout"},
        .integrity_check => &.{"integrity_check"},
        .quick_check => &.{"quick_check"},
        .journal_mode => &.{"journal_mode"},
        .encoding => if (has_argument) &.{} else &.{"encoding"},
        .application_id => if (has_argument) &.{} else &.{"application_id"},
        .auto_vacuum => if (has_argument) &.{} else &.{"auto_vacuum"},
        .incremental_vacuum => &.{},
        .cache_size => if (has_argument) &.{} else &.{"cache_size"},
        .defer_foreign_keys => if (has_argument) &.{} else &.{"defer_foreign_keys"},
        .foreign_keys => if (has_argument) &.{} else &.{"foreign_keys"},
        .freelist_count => &.{"freelist_count"},
        .page_count => &.{"page_count"},
        .page_size => if (has_argument) &.{} else &.{"page_size"},
        .recursive_triggers => if (has_argument) &.{} else &.{"recursive_triggers"},
        .schema_version => &.{"schema_version"},
        .synchronous => if (has_argument) &.{} else &.{"synchronous"},
        .user_version => if (has_argument) &.{} else &.{"user_version"},
        .wal_autocheckpoint => &.{"wal_autocheckpoint"},
        .wal_checkpoint => &.{ "busy", "log", "checkpointed" },
    };
}

/// 読み取りを始めずに実行する PRAGMA か。WAL の操作は、必要なロックを自分で取る
pub fn isSetting(name: []const u8) bool {
    return switch (kindOf(name) orelse return true) {
        .busy_timeout, .synchronous, .foreign_keys, .defer_foreign_keys, .recursive_triggers => true,
        .journal_mode, .wal_autocheckpoint, .wal_checkpoint => true,
        else => false,
    };
}

pub fn isWrite(name: []const u8, has_argument: bool) bool {
    const kind = kindOf(name) orelse return false;
    return kind == .incremental_vacuum or has_argument and (kind == .user_version or kind == .application_id);
}

/// ポインタマップのある DB だけは、VACUUM を待たずに full と incremental を切り替えられる
pub fn changesAutoVacuum(pager: *Pager, name: []const u8, has_argument: bool) Error!bool {
    return kindOf(name) == .auto_vacuum and has_argument and try pager.hasPointerMap();
}

fn toAutoVacuum(text: []const u8) pager_module.AutoVacuum {
    for (std.enums.values(pager_module.AutoVacuum), [_][]const u8{ "0", "1", "2" }) |mode, number| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(mode)) or std.mem.eql(u8, text, number)) return mode;
    }
    return .none;
}

fn toFlag(text: []const u8) bool {
    for ([_][]const u8{ "on", "yes", "true" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    return (std.fmt.parseInt(i64, text, 10) catch 0) != 0;
}

fn toSynchronous(text: []const u8) pager_module.Synchronous {
    for ([_][]const u8{ "off", "no", "false", "0" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return .off;
    for ([_][]const u8{ "normal", "on", "yes", "true", "1" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return .normal;
    return .full;
}

fn isJournalMode(text: []const u8) bool {
    for ([_][]const u8{ "wal", "delete", "truncate", "persist", "memory", "off" }) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    return false;
}

fn flag(value: bool) Value {
    return .{ .int = @intFromBool(value) };
}

/// pragma_table_info のように、表として読める PRAGMA の名前か。スキーマを読むだけのものに限る
pub fn isTableFunction(name: []const u8) bool {
    return switch (kindOf(name) orelse return false) {
        .table_info, .table_xinfo, .table_list, .index_list, .index_info, .foreign_key_list, .database_list => true,
        else => false,
    };
}

/// 行は次の文の実行まで有効
pub fn run(ctx: *Context, name: []const u8, argument: ?[]const u8) Error![]const []const Value {
    return runInto(ctx, ctx.arena(), name, argument);
}

/// 行を arena に置く
pub fn runInto(ctx: *Context, arena: Allocator, name: []const u8, argument: ?[]const u8) Error![]const []const Value {
    var report: Report = .{ .ctx = ctx, .arena = arena };
    const kind = kindOf(name) orelse return &.{};
    const db = ctx.db;
    const pager = &db.pager;
    const number: i64 = if (argument) |text| std.fmt.parseInt(i64, text, 10) catch 0 else 0;
    const is_set = argument != null;
    switch (kind) {
        .application_id, .user_version => {
            const field: pager_module.HeaderField = if (kind == .user_version) .user_version else .application_id;
            if (is_set) {
                try pager.setHeaderField(field, @bitCast(@as(i32, @truncate(number))));
            } else try report.addInt(@as(i32, @bitCast(try pager.headerField(field))));
        },
        .auto_vacuum => if (argument) |text| {
            const mode = toAutoVacuum(text);
            pager.requested_auto_vacuum = mode;
            if (mode != .none and try pager.hasPointerMap()) try pager.setHeaderField(.is_incremental, @intFromBool(mode == .incremental));
        } else {
            const mode = if (pager.page_count == 0) pager.requested_auto_vacuum orelse .none else try pager.autoVacuum();
            try report.addInt(@intFromEnum(mode));
        },
        .incremental_vacuum => try auto_vacuum.compactPartly(pager, if (number > 0) @intCast(number) else null),
        .schema_version => try report.addInt(try pager.headerField(.schema_cookie)),
        .freelist_count => try report.addInt(try pager.headerField(.freelist_count)),
        .page_count => try report.addInt(pager.page_count),
        .page_size => if (is_set) {
            const is_valid = number >= 512 and number <= 65536 and std.math.isPowerOfTwo(@as(u64, @intCast(number)));
            if (is_valid and pager.page_count == 0) pager.setPageSize(@intCast(number));
        } else try report.addInt(pager.page_size),
        .busy_timeout => {
            if (is_set) pager.busy_timeout_ms = std.math.lossyCast(u32, number);
            try report.addInt(pager.busy_timeout_ms);
        },
        .cache_size => if (is_set) {
            // 負の値は KiB 単位
            const pages = if (number < 0) @divTrunc((0 -| number) *| 1024, pager.page_size) else number;
            pager.cache_limit = @max(10, std.math.lossyCast(u32, pages));
        } else try report.addInt(pager.cache_limit),
        .synchronous => if (is_set) {
            pager.synchronous = toSynchronous(argument.?);
        } else try report.addInt(@intFromEnum(pager.synchronous)),
        .foreign_keys => if (!is_set) {
            try report.addInt(@intFromBool(db.enforces_foreign_keys));
        } else if (!db.in_transaction) {
            // 有効かどうかで更新処理の計画が変わるので、準備済みの文を作り直させる
            db.enforces_foreign_keys = toFlag(argument.?);
            db.schema.is_stale = true;
        },
        .recursive_triggers => if (is_set) {
            // 文が読み込むトリガーが変わるので、準備済みの文を作り直させる
            db.recursive_triggers = toFlag(argument.?);
            db.schema.is_stale = true;
        } else try report.addInt(@intFromBool(db.recursive_triggers)),
        .defer_foreign_keys => if (is_set) {
            db.defers_foreign_keys = toFlag(argument.?);
        } else try report.addInt(@intFromBool(db.defers_foreign_keys)),
        .encoding => if (!is_set) try report.add(&.{.{ .text = "UTF-8" }}),
        .journal_mode => {
            if (argument) |text| if (isJournalMode(text)) try db.setWal(std.ascii.eqlIgnoreCase(text, "wal"));
            const mode = if (pager.file == null) "memory" else if (try pager.usesWal()) "wal" else "delete";
            try report.add(&.{.{ .text = mode }});
        },
        .wal_autocheckpoint => {
            if (is_set) pager.auto_checkpoint = std.math.lossyCast(u32, number);
            try report.addInt(pager.auto_checkpoint);
        },
        .wal_checkpoint => {
            const mode = std.meta.stringToEnum(CheckpointMode, try std.ascii.allocLowerString(report.arena, argument orelse "passive"));
            const result = try db.checkpoint(mode orelse .passive);
            try report.add(&.{ flag(result.is_busy), .{ .int = result.log_frames }, .{ .int = result.backfilled_frames } });
        },
        .database_list => try report.add(&.{ .{ .int = 0 }, .{ .text = "main" }, .{ .text = if (pager.file == null) "" else pager.path } }),
        .table_list => try report.tableList(argument),
        .table_info, .table_xinfo => if (argument) |table| try report.tableInfo(table, kind == .table_xinfo),
        .index_list => if (argument) |table| try report.indexList(table),
        .index_info => if (argument) |index| try report.indexInfo(index),
        .foreign_key_check => if (argument) |table| {
            try report.checkForeignKeys(db.schema.findTable(table) orelse return ctx.fail("no such table: {s}", .{table}));
        } else for (db.schema.tables.items) |table| try report.checkForeignKeys(table),
        .foreign_key_list => if (argument) |table| try report.foreignKeys(table),
        .integrity_check, .quick_check => try report.checkIntegrity(),
    }
    return report.rows.items;
}

const Report = struct {
    ctx: *Context,
    arena: Allocator,
    rows: std.ArrayList([]const Value) = .empty,

    fn add(self: *Report, row: []const Value) Error!void {
        try self.rows.append(self.arena, try self.arena.dupe(Value, row));
    }

    fn addInt(self: *Report, number: i64) Error!void {
        try self.add(&.{.{ .int = number }});
    }

    fn tableList(self: *Report, wanted: ?[]const u8) Error!void {
        for (self.ctx.db.schema.tables.items) |table| {
            const name = if (table.root == schema.schema_root) "sqlite_schema" else table.name;
            if (wanted) |only| if (!std.ascii.eqlIgnoreCase(only, name)) continue;
            try self.add(&.{ .{ .text = "main" }, .{ .text = name }, .{ .text = "table" }, .{ .int = @intCast(table.columns.len) }, flag(table.clustered != null), flag(table.is_strict) });
        }
        for (self.ctx.db.schema.views.items) |view| {
            if (wanted) |only| if (!std.ascii.eqlIgnoreCase(only, view.name)) continue;
            var parameters: Parameters = .{};
            var binder: Binder = .{ .ctx = self.ctx, .arena = self.ctx.program_arena, .schema = self.ctx.db.schema, .parameters = &parameters };
            const column_count = (try binder.compileView(view)).columns.len;
            try self.add(&.{ .{ .text = "main" }, .{ .text = view.name }, .{ .text = "view" }, .{ .int = @intCast(column_count) }, flag(false), flag(false) });
        }
        // 一時データベースは持たないが、SQLite と同じ行を返す
        if (wanted == null) try self.add(&.{ .{ .text = "temp" }, .{ .text = "sqlite_temp_schema" }, .{ .text = "table" }, .{ .int = 5 }, flag(false), flag(false) });
    }

    /// 生成列は table_xinfo だけに現れる
    fn tableInfo(self: *Report, name: []const u8, is_extended: bool) Error!void {
        const width: usize = if (is_extended) 7 else 6;
        if (self.ctx.db.schema.findView(name)) |view| return self.viewInfo(view, width);
        const table = self.ctx.db.schema.findTable(name) orelse return;
        var number: i64 = 0;
        for (table.columns) |column| {
            if (column.generated != null and !is_extended) continue;
            defer number += 1;
            const key_position = for (table.primary_key, 1..) |key, position| {
                if (std.ascii.eqlIgnoreCase(key.name, column.name)) break position;
            } else 0;
            const row = [_]Value{
                .{ .int = number },
                .{ .text = column.name },
                .{ .text = column.type_name },
                flag(column.is_not_null),
                if (column.default_text) |text| .{ .text = text } else .null,
                .{ .int = @intCast(key_position) },
                .{ .int = if (column.generated) |generated| if (generated.is_stored) 3 else 2 else 0 },
            };
            try self.add(row[0..width]);
        }
    }

    fn viewInfo(self: *Report, view: *schema.View, width: usize) Error!void {
        var parameters: Parameters = .{};
        var binder: Binder = .{ .ctx = self.ctx, .arena = self.ctx.program_arena, .schema = self.ctx.db.schema, .parameters = &parameters };
        const query = try binder.compileView(view);
        for (query.columns, 0..) |column, i| {
            const row = [_]Value{ .{ .int = @intCast(i) }, .{ .text = column.name }, .{ .text = column.type_name }, flag(false), .null, flag(false), flag(false) };
            try self.add(row[0..width]);
        }
    }

    fn indexList(self: *Report, name: []const u8) Error!void {
        const table = self.ctx.db.schema.findTable(name) orelse return;
        var i = table.indexes.len;
        while (i > 0) {
            i -= 1;
            const index = table.indexes[i];
            const origin = if (!index.is_implicit) "c" else if (index.isClustered() or isPrimaryKey(table, index)) "pk" else "u";
            try self.add(&.{
                .{ .int = @intCast(table.indexes.len - 1 - i) },
                .{ .text = index.name },
                flag(index.is_unique),
                .{ .text = origin },
                flag(index.where_text != null),
            });
        }
    }

    fn isPrimaryKey(table: *const schema.Table, index: *const schema.Index) bool {
        if (table.primary_key.len != index.columns.len) return false;
        for (table.primary_key, index.columns) |key, column| {
            if (table.findColumn(key.name) != column.column) return false;
        }
        return true;
    }

    fn indexInfo(self: *Report, name: []const u8) Error!void {
        const index = self.ctx.db.schema.findIndex(name) orelse return;
        for (index.columns, 0..) |column, i| {
            const position: i64 = if (column.column) |known| (if (known == schema.rowid_column) -1 else known) else -2;
            const column_name: Value = if (position >= 0) .{ .text = index.table.columns[@intCast(position)].name } else .null;
            try self.add(&.{ .{ .int = @intCast(i) }, .{ .int = position }, column_name });
        }
    }

    fn actionName(action: ast.ForeignKeyAction) []const u8 {
        return switch (action) {
            .no_action => "NO ACTION",
            .restrict => "RESTRICT",
            .set_null => "SET NULL",
            .set_default => "SET DEFAULT",
            .cascade => "CASCADE",
        };
    }

    fn foreignKeys(self: *Report, name: []const u8) Error!void {
        const table = self.ctx.db.schema.findTable(name) orelse return;
        var i = table.foreign_keys.len;
        while (i > 0) {
            i -= 1;
            const key = table.foreign_keys[i];
            for (key.columns, 0..) |column, position| {
                try self.add(&.{
                    .{ .int = @intCast(table.foreign_keys.len - 1 - i) },
                    .{ .int = @intCast(position) },
                    .{ .text = key.parent },
                    .{ .text = column },
                    if (position < key.parent_columns.len) .{ .text = key.parent_columns[position] } else .null,
                    .{ .text = actionName(key.on_update) },
                    .{ .text = actionName(key.on_delete) },
                    .{ .text = "NONE" },
                });
            }
        }
    }

    // ---- 整合性の検査 ----

    fn problem(self: *Report, comptime format: []const u8, args: anytype) Error!void {
        // 行の一時領域は検査の途中で解放されるので、文の領域に置く
        const text = try std.fmt.allocPrint(self.ctx.program_arena, format, args);
        const row = try self.ctx.program_arena.dupe(Value, &.{.{ .text = text }});
        try self.rows.append(self.ctx.program_arena, row);
    }

    /// 各行のインデックスの項目があり、インデックスに余分な項目がないことを確かめる
    fn checkIntegrity(self: *Report) Error!void {
        for (self.ctx.db.schema.tables.items) |table| {
            self.checkTable(table) catch |err| switch (err) {
                error.Corrupt => try self.problem("malformed page in table {s}", .{table.name}),
                else => return err,
            };
        }
        if (self.rows.items.len == 0) try self.problem("ok", .{});
    }

    fn openTable(self: *Report, table: *const schema.Table) Error!*TableWriter {
        var parameters: Parameters = .{};
        var binder: Binder = .{ .ctx = self.ctx, .arena = self.ctx.program_arena, .schema = self.ctx.db.schema, .parameters = &parameters };
        return TableWriter.init(&binder, table, &.{});
    }

    /// 親の行がない子の行を報告する
    fn checkForeignKeys(self: *Report, table: *const schema.Table) Error!void {
        const keys = table.foreign_keys;
        if (keys.len == 0) return;
        const writer = try self.openTable(table);
        defer writer.reset();
        const mark = self.ctx.temp.mark();
        var is_present = try writer.cursor.first();
        while (is_present) : (is_present = try writer.cursor.next()) {
            defer self.ctx.temp.release(mark);
            const row = try writer.currentRow();
            for (0..keys.len) |id| {
                const key = &keys[keys.len - 1 - id];
                if (!try foreign_key.isOrphan(self.ctx, table, key, row)) continue;
                const rowid: Value = if (table.clustered == null) .{ .int = row.rowid } else .null;
                const found = [_]Value{ .{ .text = table.name }, rowid, .{ .text = key.parent }, .{ .int = @intCast(id) } };
                try self.rows.append(self.ctx.program_arena, try self.ctx.program_arena.dupe(Value, &found));
            }
        }
    }

    fn checkTable(self: *Report, table: *const schema.Table) Error!void {
        const writer = try self.openTable(table);
        defer writer.reset();
        const expected = try self.ctx.program_arena.alloc(u64, table.indexes.len);
        @memset(expected, 0);
        const mark = self.ctx.temp.mark();
        var number: usize = 0;
        var previous: ?i64 = null;
        var is_present = try writer.cursor.first();
        while (is_present) : (is_present = try writer.cursor.next()) {
            defer self.ctx.temp.release(mark);
            number += 1;
            const row = try writer.currentRow();
            if (table.clustered == null) {
                if (previous) |known| if (known >= row.rowid) try self.problem("rowid {d} out of order in {s}", .{ row.rowid, table.name });
                previous = row.rowid;
            }
            for (table.columns, row.values, 0..) |column, value, i| {
                if (column.is_not_null and value == .null and i != table.rowid_alias) try self.problem("NULL value in {s}.{s}", .{ table.name, column.name });
            }
            for (writer.indexes, expected) |*index, *count| {
                const key = try index.keyOf(writer, row) orelse continue;
                count.* += 1;
                if (!try index.contains(key)) try self.problem("row {d} missing from index {s}", .{ number, index.index.name });
            }
        }
        for (table.indexes, expected) |index, count| {
            if (index.isClustered()) continue;
            if (try btree.countEntries(&self.ctx.db.pager, index.root, 0) != count) try self.problem("wrong # of entries in index {s}", .{index.name});
        }
    }
};
