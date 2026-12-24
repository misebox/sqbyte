//! JSON API の中身。DB を読み、結果を JSON で書く
const std = @import("std");
const sqbyte = @import("sqbyte");
const json = @import("json.zig");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Database = sqbyte.Database;
const Statement = sqbyte.Statement;
const Value = sqbyte.Value;

pub const block_size = 200;

/// セルの数（行数 × 列数）がこれ以下の表は、開くときに全行を送る。
/// 超える表は、block_size 行ごとのキーだけを送り、画面は見えている範囲のブロックを読む。SQL の結果もこの数で打ち切る。
/// 根拠（Apple Silicon、ReleaseFast、4 列と 61 列の表）: 全行を読んで JSON で受け取るまでの時間と、
/// bun の JSON.parse の時間は、どちらもセルの数にほぼ比例した。
/// - 4 列: 50,000 セルで 5.2 ms + 1.5 ms、100,000 セルで 9.2 ms + 3.2 ms、200,000 セルで 18.3 ms + 6.4 ms
/// - 61 列: 50,000 セルで 3.3 ms + 2.2 ms、100,000 セルで 5.1 ms + 4.3 ms、200,000 セルで 9.8 ms + 9.9 ms
/// 全行の表は、セルごとに DOM の要素を作るので、時間の大半は描画にかかる。描画の時間はブラウザーで測っていないため、
/// 読み込みと解析が 10 ms 以内に収まる 50,000 セルを上限にする。
/// 大きい表で開くときに読むのはキーだけで、1,000,000 行の表は 43 ms で開けた。
pub const full_load_cell_limit = 50_000;

pub const Failure = error{ NotFound, BadRequest, InvalidFilter };

pub const Column = struct {
    name: []const u8,
    declared_type: []const u8,
    /// 主キーの中での位置。主キーでなければ 0
    primary_key: i64,
    is_generated: bool,
};

pub const Relation = struct {
    is_view: bool,
    is_without_rowid: bool,
    columns: []const Column,
    /// 行を見分けるキーの列。SQL にそのまま書ける形。行を見分けられなければ空
    key_columns: []const []const u8,
    /// 編集できない理由。編集できれば null
    read_only_reason: ?[]const u8,

    pub fn findColumn(self: Relation, name: []const u8) ?Column {
        for (self.columns) |column| {
            if (std.ascii.eqlIgnoreCase(column.name, name)) return column;
        }
        return null;
    }

    /// rowid の別名になる列（rowid の表の、型が INTEGER の 1 列だけの主キー）
    pub fn isRowidAlias(self: Relation, column: Column) bool {
        if (self.is_without_rowid or column.primary_key != 1 or !std.ascii.eqlIgnoreCase(column.declared_type, "INTEGER")) return false;
        for (self.columns) |other| {
            if (other.primary_key > 1) return false;
        }
        return true;
    }
};

/// 表の並べ方と絞り込み
pub const View = struct {
    /// 並べ替える列。null なら行のキーの順
    sort: ?[]const u8 = null,
    is_descending: bool = false,
    /// WHERE に書く式。null なら絞り込まない
    filter: ?[]const u8 = null,
};

pub fn quoteIdentifier(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    try quoted.append(arena, '"');
    for (name) |byte| {
        if (byte == '"') try quoted.append(arena, '"');
        try quoted.append(arena, byte);
    }
    try quoted.append(arena, '"');
    return quoted.items;
}

pub fn prepare(db: *Database, sql: []const u8, parameters: []const Value) !*Statement {
    const statement = try db.prepare(sql);
    errdefer statement.deinit();
    for (parameters, 1..) |value, index| try statement.bindValue(index, value);
    return statement;
}

pub fn textOf(value: Value) []const u8 {
    return switch (value) {
        .text => |text| text,
        else => "",
    };
}

/// main スキーマの表とビューと、その列の名前（SQL エディターの補完に使う）。sqlite_ で始まる内部の表は除く
pub fn writeTableList(arena: Allocator, w: *Writer, db: *Database) !void {
    const Entry = struct { name: []const u8, type: []const u8, is_without_rowid: bool };
    var entries: std.ArrayList(Entry) = .empty;
    {
        const statement = try db.prepare("PRAGMA table_list");
        defer statement.deinit();
        while (try statement.step()) {
            const name = textOf(statement.column(1));
            if (!std.mem.eql(u8, textOf(statement.column(0)), "main") or std.ascii.startsWithIgnoreCase(name, "sqlite_")) continue;
            try entries.append(arena, .{
                .name = try arena.dupe(u8, name),
                .type = try arena.dupe(u8, textOf(statement.column(2))),
                .is_without_rowid = sqbyte.toInt(statement.column(4)) != 0,
            });
        }
    }
    try w.writeByte('[');
    for (entries.items, 0..) |entry, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try json.writeString(w, entry.name);
        try w.writeAll(",\"type\":");
        try json.writeString(w, entry.type);
        try w.print(",\"withoutRowid\":{},\"columns\":[", .{entry.is_without_rowid});
        for (try readColumns(arena, db, entry.name), 0..) |column, j| {
            if (j > 0) try w.writeByte(',');
            try json.writeString(w, column.name);
        }
        try w.writeAll("]}");
    }
    try w.writeByte(']');
}

pub fn findRelation(arena: Allocator, db: *Database, name: []const u8) !Relation {
    const kind: struct { type: []const u8, is_without_rowid: bool } = blk: {
        const statement = try db.prepare("PRAGMA table_list");
        defer statement.deinit();
        while (try statement.step()) {
            if (!std.mem.eql(u8, textOf(statement.column(0)), "main") or !std.mem.eql(u8, textOf(statement.column(1)), name)) continue;
            break :blk .{ .type = try arena.dupe(u8, textOf(statement.column(2))), .is_without_rowid = sqbyte.toInt(statement.column(4)) != 0 };
        }
        return error.NotFound;
    };
    const columns = try readColumns(arena, db, name);
    var relation: Relation = .{
        .is_view = std.mem.eql(u8, kind.type, "view"),
        .is_without_rowid = kind.is_without_rowid,
        .columns = columns,
        .key_columns = &.{},
        .read_only_reason = null,
    };
    if (relation.is_view) {
        relation.read_only_reason = "Views cannot be edited.";
    } else if (!std.mem.eql(u8, kind.type, "table")) {
        relation.read_only_reason = "Only tables can be edited.";
    } else if (kind.is_without_rowid) {
        relation.key_columns = try primaryKeyColumns(arena, columns);
    } else if (rowidName(relation)) |rowid| {
        relation.key_columns = try arena.dupe([]const u8, &.{rowid});
    } else {
        relation.read_only_reason = "Columns named rowid, _rowid_ and oid hide the rowid, so rows cannot be identified.";
    }
    if (relation.read_only_reason == null and catalog.isInternal(name)) relation.read_only_reason = "Internal tables cannot be edited.";
    return relation;
}

fn readColumns(arena: Allocator, db: *Database, name: []const u8) ![]const Column {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA table_xinfo(", try quoteIdentifier(arena, name), ")" }));
    defer statement.deinit();
    var columns: std.ArrayList(Column) = .empty;
    while (try statement.step()) {
        const hidden = sqbyte.toInt(statement.column(6));
        // hidden が 1 の列（仮想表の隠れた列）は SELECT * に出ない
        if (hidden == 1) continue;
        try columns.append(arena, .{
            .name = try arena.dupe(u8, textOf(statement.column(1))),
            .declared_type = try arena.dupe(u8, textOf(statement.column(2))),
            .primary_key = sqbyte.toInt(statement.column(5)),
            .is_generated = hidden != 0,
        });
    }
    return columns.items;
}

/// 列の名前に隠されていない rowid の名前
fn rowidName(relation: Relation) ?[]const u8 {
    for ([_][]const u8{ "rowid", "_rowid_", "oid" }) |candidate| {
        if (relation.findColumn(candidate) == null) return candidate;
    }
    return null;
}

/// 主キーの列を、主キーの順に引用符付きで返す
fn primaryKeyColumns(arena: Allocator, columns: []const Column) ![]const []const u8 {
    const names = try primaryKeyNames(arena, columns);
    const quoted = try arena.alloc([]const u8, names.len);
    for (names, quoted) |name, *out| out.* = try quoteIdentifier(arena, name);
    return quoted;
}

/// 主キーの列の名前を、主キーの順に返す
fn primaryKeyNames(arena: Allocator, columns: []const Column) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var position: i64 = 1;
    outer: while (true) : (position += 1) {
        for (columns) |column| {
            if (column.primary_key != position) continue;
            try names.append(arena, column.name);
            continue :outer;
        }
        return names.items;
    }
}

/// キーの列が column = ? の形で一致する条件
pub fn keyCondition(arena: Allocator, key_columns: []const []const u8) ![]const u8 {
    var condition: std.ArrayList(u8) = .empty;
    for (key_columns, 0..) |column, i| {
        if (i > 0) try condition.appendSlice(arena, " AND ");
        try condition.appendSlice(arena, column);
        try condition.appendSlice(arena, " = ?");
    }
    return condition.items;
}

/// first 番目からの列の名前
fn writeColumnNames(w: *Writer, statement: *const Statement, first: usize) !void {
    try w.writeByte('[');
    for (first..statement.columnCount()) |i| {
        if (i > first) try w.writeByte(',');
        try json.writeString(w, statement.columnName(i));
    }
    try w.writeByte(']');
}

fn writeRow(w: *Writer, statement: *const Statement, first: usize, end: usize, comptime writeValue: fn (*Writer, Value) Writer.Error!void) !void {
    try w.writeByte('[');
    for (first..end) |i| {
        if (i > first) try w.writeByte(',');
        try writeValue(w, statement.column(i));
    }
    try w.writeByte(']');
}

/// 最大 max_rows 行を書き、それより多くの行があれば true を返す。
/// 先頭の key_count 列は行のキーで、rows には書かず keys に書く
fn writeRows(w: *Writer, keys: ?*Writer, statement: *Statement, key_count: usize, max_rows: usize) !bool {
    try w.writeByte('[');
    if (keys) |kw| try kw.writeByte('[');
    var count: usize = 0;
    const is_truncated = while (try statement.step()) : (count += 1) {
        if (count == max_rows) break true;
        if (count > 0) try w.writeByte(',');
        try writeRow(w, statement, key_count, statement.columnCount(), json.writeCell);
        if (keys) |kw| {
            if (count > 0) try kw.writeByte(',');
            try writeRow(kw, statement, 0, key_count, json.writeKey);
        }
    } else false;
    try w.writeByte(']');
    if (keys) |kw| try kw.writeByte(']');
    return is_truncated;
}

/// 並べる列（並べ替える列と行のキー）を、向きを付けて並べたもの
fn orderColumns(arena: Allocator, relation: Relation, view: View) ![]const []const u8 {
    var columns: std.ArrayList([]const u8) = .empty;
    if (view.sort) |sort| {
        const column = relation.findColumn(sort) orelse return error.BadRequest;
        try columns.append(arena, try quoteIdentifier(arena, column.name));
    }
    try columns.appendSlice(arena, relation.key_columns);
    return columns.items;
}

fn orderClause(arena: Allocator, columns: []const []const u8, is_descending: bool) ![]const u8 {
    if (columns.len == 0) return "";
    const separator = if (is_descending) " DESC, " else ", ";
    return std.mem.concat(arena, u8, &.{ " ORDER BY ", try std.mem.join(arena, separator, columns), if (is_descending) " DESC" else "" });
}

/// 絞り込みの式は改行で囲む。式の中の -- のコメントで、閉じる括弧を消さないため
fn filterClause(arena: Allocator, view: View, connective: []const u8) ![]const u8 {
    const filter = view.filter orelse return "";
    return std.mem.concat(arena, u8, &.{ connective, "(\n", filter, "\n)" });
}

/// 絞り込みの式が、読むだけの 1 つの式であることを確かめてから準備する
fn prepareView(db: *Database, sql: []const u8, parameters: []const Value) !*Statement {
    const statement = try prepare(db, sql, parameters);
    errdefer statement.deinit();
    if (std.mem.trim(u8, statement.tail, " \t\r\n;").len > 0 or !statement.isReadOnly()) return error.InvalidFilter;
    return statement;
}

fn rowLimit(column_count: usize) usize {
    return @max(1, full_load_cell_limit / @max(1, column_count));
}

/// 列、制約、インデックス、トリガー、外部キー、CREATE 文
pub fn writeStructure(arena: Allocator, w: *Writer, db: *Database, name: []const u8) !void {
    const relation = try findRelation(arena, db, name);
    const loaded = try catalog.retain(db);
    defer loaded.release();
    const table = if (relation.is_view) null else loaded.findTable(name);
    try w.writeAll("{\"name\":");
    try json.writeString(w, name);
    try w.print(",\"type\":\"{s}\",\"internal\":{},\"withoutRowid\":{},\"sql\":", .{ if (relation.is_view) "view" else "table", catalog.isInternal(name), relation.is_without_rowid });
    try catalog.writeStoredSql(w, db, name);
    try w.writeAll(",\"columns\":[");
    {
        const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA table_xinfo(", try quoteIdentifier(arena, name), ")" }));
        defer statement.deinit();
        var count: usize = 0;
        while (try statement.step()) : (count += 1) {
            if (count > 0) try w.writeByte(',');
            const column_name = textOf(statement.column(1));
            try w.writeAll("{\"name\":");
            try json.writeString(w, column_name);
            try w.writeAll(",\"type\":");
            try json.writeString(w, textOf(statement.column(2)));
            try w.print(",\"notNull\":{},\"default\":", .{sqbyte.toInt(statement.column(3)) != 0});
            try json.writeCell(w, statement.column(4));
            try w.print(",\"primaryKey\":{d},\"hidden\":{d}", .{ sqbyte.toInt(statement.column(5)), sqbyte.toInt(statement.column(6)) });
            try catalog.writeColumnDetails(w, table, column_name);
            try w.writeByte('}');
        }
    }
    try w.writeByte(']');
    try catalog.writeTableDetails(w, db, loaded, name);
    try w.writeAll(",\"foreignKeys\":[");
    var count: usize = 0;
    if (!relation.is_view) try writeForeignKeys(arena, w, db, loaded, name, null, &count);
    try w.writeAll("],\"referencedBy\":[");
    count = 0;
    if (!relation.is_view) for (try tableNames(arena, db)) |child| try writeForeignKeys(arena, w, db, loaded, child, name, &count);
    try w.writeAll("],\"readOnlyReason\":");
    if (relation.read_only_reason) |reason| try json.writeString(w, reason) else try w.writeAll("null");
    try w.writeByte('}');
}

/// child の表の外部キーを書く。parent が null でなければ、その表を参照するものだけを、参照する表の名前を付けて書く。
/// foreign_key_list は複数列のキーを列ごとの行で返すので、id ごとにまとめる。参照する列を省いたキーは、参照される表の主キーの列を書く
fn writeForeignKeys(arena: Allocator, w: *Writer, db: *Database, loaded: *const sqbyte.schema.Schema, child: []const u8, parent: ?[]const u8, count: *usize) !void {
    const statement = try db.prepare(try std.mem.concat(arena, u8, &.{ "PRAGMA foreign_key_list(", try quoteIdentifier(arena, child), ")" }));
    defer statement.deinit();
    var from: Writer.Allocating = .init(arena);
    var to: Writer.Allocating = .init(arena);
    var current: ?i64 = null;
    var parent_keys: []const []const u8 = &.{};
    while (try statement.step()) {
        const target = textOf(statement.column(2));
        if (parent) |name| if (!std.ascii.eqlIgnoreCase(target, name)) continue;
        const id = sqbyte.toInt(statement.column(0));
        if (current != id) {
            if (current != null) try endForeignKey(w, &from, &to);
            try w.writeAll(if (count.* == 0) "{\"table\":" else ",{\"table\":");
            count.* += 1;
            try json.writeString(w, if (parent == null) target else child);
            try w.writeAll(",\"onUpdate\":");
            try json.writeString(w, textOf(statement.column(5)));
            try w.writeAll(",\"onDelete\":");
            try json.writeString(w, textOf(statement.column(6)));
            try w.print(",\"deferred\":{}", .{catalog.isDeferred(loaded, child, id)});
            current = id;
            parent_keys = if (statement.column(4) == .null) try primaryKeyNames(arena, try readColumns(arena, db, target)) else &.{};
        } else {
            try from.writer.writeByte(',');
            try to.writer.writeByte(',');
        }
        try json.writeCell(&from.writer, statement.column(3));
        const position: usize = @intCast(@max(0, sqbyte.toInt(statement.column(1))));
        if (statement.column(4) == .null and position < parent_keys.len)
            try json.writeString(&to.writer, parent_keys[position])
        else
            try json.writeCell(&to.writer, statement.column(4));
    }
    if (current != null) try endForeignKey(w, &from, &to);
}

fn endForeignKey(w: *Writer, from: *Writer.Allocating, to: *Writer.Allocating) !void {
    try w.print(",\"from\":[{s}],\"to\":[{s}]}}", .{ from.written(), to.written() });
    from.clearRetainingCapacity();
    to.clearRetainingCapacity();
}

/// main スキーマの、表の名前
fn tableNames(arena: Allocator, db: *Database) ![]const []const u8 {
    const statement = try db.prepare("PRAGMA table_list");
    defer statement.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        const name = textOf(statement.column(1));
        if (!std.mem.eql(u8, textOf(statement.column(0)), "main") or !std.mem.eql(u8, textOf(statement.column(2)), "table")) continue;
        if (std.ascii.startsWithIgnoreCase(name, "sqlite_")) continue;
        try names.append(arena, try arena.dupe(u8, name));
    }
    return names.items;
}

/// 表を開く。小さい表は全行と行のキーを、大きい表は block_size 行ごとの先頭の、並べる列の値を書く。
/// 行を見分けられない表とビューは、先頭から full_load_cell_limit セルまでを書く
pub fn writeOpen(arena: Allocator, w: *Writer, db: *Database, name: []const u8, view: View) !void {
    const relation = try findRelation(arena, db, name);
    const quoted = try quoteIdentifier(arena, name);
    const order = try orderColumns(arena, relation, view);
    const order_by = try orderClause(arena, order, view.is_descending);
    const where = try filterClause(arena, view, " WHERE ");
    if (relation.key_columns.len == 0) {
        const statement = try prepareView(db, try std.mem.concat(arena, u8, &.{ "SELECT * FROM ", quoted, where, order_by }), &.{});
        defer statement.deinit();
        try w.writeAll("{\"mode\":\"all\",\"columns\":");
        try writeColumnNames(w, statement, 0);
        try w.writeAll(",\"rows\":");
        const is_truncated = try writeRows(w, null, statement, 0, rowLimit(statement.columnCount()));
        try w.print(",\"rowKeys\":null,\"truncated\":{}}}", .{is_truncated});
        return;
    }
    var key_index: Writer.Allocating = .init(arena);
    var row_count: usize = 0;
    {
        const statement = try prepareView(db, try std.mem.concat(arena, u8, &.{ "SELECT ", try std.mem.join(arena, ", ", order), " FROM ", quoted, where, order_by }), &.{});
        defer statement.deinit();
        while (try statement.step()) : (row_count += 1) {
            if (row_count % block_size != 0) continue;
            if (row_count > 0) try key_index.writer.writeByte(',');
            try writeRow(&key_index.writer, statement, 0, statement.columnCount(), json.writeKey);
        }
    }
    const key_count = relation.key_columns.len;
    const keys = try std.mem.join(arena, ", ", relation.key_columns);
    const statement = try prepareView(db, try std.mem.concat(arena, u8, &.{ "SELECT ", keys, ", * FROM ", quoted, where, order_by }), &.{});
    defer statement.deinit();
    const is_small = row_count * (statement.columnCount() - key_count) <= full_load_cell_limit;
    try w.print("{{\"mode\":\"{s}\",\"rowCount\":{d},\"blockSize\":{d},\"columns\":", .{ if (is_small) "all" else "blocks", row_count, block_size });
    try writeColumnNames(w, statement, key_count);
    if (is_small) {
        var row_keys: Writer.Allocating = .init(arena);
        try w.writeAll(",\"rows\":");
        _ = try writeRows(w, &row_keys.writer, statement, key_count, row_count);
        try w.print(",\"rowKeys\":{s},\"truncated\":false}}", .{row_keys.written()});
    } else {
        try w.print(",\"keys\":[{s}]}}", .{key_index.written()});
    }
}

/// key（writeOpen が書いた、並べる列の値の 1 つ）以降の block_size 行と、その行のキー
pub fn writeBlock(arena: Allocator, w: *Writer, db: *Database, name: []const u8, key_text: []const u8, view: View) !void {
    const relation = try findRelation(arena, db, name);
    if (relation.key_columns.len == 0) return error.BadRequest;
    const order = try orderColumns(arena, relation, view);
    const key = json.parseKey(arena, key_text) catch return error.BadRequest;
    if (key.len != order.len) return error.BadRequest;
    var parameters: std.ArrayList(Value) = .empty;
    const sort = if (view.sort == null) null else order[0];
    const condition = try blockCondition(arena, relation.key_columns, sort, view.is_descending, key, &parameters);
    const where = if (view.filter == null)
        try std.mem.concat(arena, u8, &.{ " WHERE ", condition })
    else
        try std.mem.concat(arena, u8, &.{ try filterClause(arena, view, " WHERE "), " AND (", condition, ")" });
    const sql = try std.fmt.allocPrint(arena, "SELECT {s}, * FROM {s}{s}{s} LIMIT {d}", .{
        try std.mem.join(arena, ", ", relation.key_columns),
        try quoteIdentifier(arena, name),
        where,
        try orderClause(arena, order, view.is_descending),
        block_size,
    });
    const statement = try prepareView(db, sql, parameters.items);
    defer statement.deinit();
    var row_keys: Writer.Allocating = .init(arena);
    try w.writeAll("{\"rows\":");
    _ = try writeRows(w, &row_keys.writer, statement, relation.key_columns.len, block_size);
    try w.print(",\"rowKeys\":{s}}}", .{row_keys.written()});
}

/// 並べる列の値が key 以降の行の条件。1 列のキーは括弧を付けない。rowid の範囲で読めるようにするため。
/// 並べ替える列は NULL を含みうる。NULL は昇順で先頭、降順で末尾に来て、比べると NULL になるので、IS NULL で分ける
fn blockCondition(arena: Allocator, key_columns: []const []const u8, sort: ?[]const u8, is_descending: bool, key: []const Value, parameters: *std.ArrayList(Value)) ![]const u8 {
    const operator = if (is_descending) " <= " else " >= ";
    const row_key = if (sort == null) key else key[1..];
    const placeholders = try arena.alloc([]const u8, row_key.len);
    @memset(placeholders, "?");
    const identity = if (key_columns.len == 1)
        try std.mem.concat(arena, u8, &.{ key_columns[0], operator, "?" })
    else
        try std.mem.concat(arena, u8, &.{ "(", try std.mem.join(arena, ", ", key_columns), ")", operator, "(", try std.mem.join(arena, ", ", placeholders), ")" });
    const column = sort orelse {
        try parameters.appendSlice(arena, row_key);
        return identity;
    };
    if (key[0] == .null) {
        try parameters.appendSlice(arena, row_key);
        if (is_descending) return std.mem.concat(arena, u8, &.{ column, " IS NULL AND ", identity });
        return std.mem.concat(arena, u8, &.{ "(", column, " IS NULL AND ", identity, ") OR ", column, " IS NOT NULL" });
    }
    try parameters.appendSlice(arena, &.{ key[0], key[0] });
    try parameters.appendSlice(arena, row_key);
    if (is_descending) return std.mem.concat(arena, u8, &.{ column, " < ? OR ", column, " IS NULL OR (", column, " = ? AND ", identity, ")" });
    return std.mem.concat(arena, u8, &.{ column, " > ? OR (", column, " = ? AND ", identity, ")" });
}

/// キーの行の、列の BLOB か文字列のバイト。画面で画像を出すため
pub fn writeValueBytes(arena: Allocator, w: *Writer, db: *Database, name: []const u8, key_text: []const u8, column_name: []const u8) !void {
    const relation = try findRelation(arena, db, name);
    const column = relation.findColumn(column_name) orelse return error.BadRequest;
    const key = json.parseKey(arena, key_text) catch return error.BadRequest;
    if (relation.key_columns.len == 0 or key.len != relation.key_columns.len) return error.BadRequest;
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT ", try quoteIdentifier(arena, column.name), " FROM ", try quoteIdentifier(arena, name), " WHERE ", try keyCondition(arena, relation.key_columns) });
    const statement = try prepare(db, sql, key);
    defer statement.deinit();
    if (!try statement.step()) return error.NotFound;
    switch (statement.column(0)) {
        .blob, .text => |bytes| try w.writeAll(bytes),
        else => return error.NotFound,
    }
}

/// SQL の文を順に実行する。失敗した文で止め、その文とメッセージを書く。
/// 解析で失敗したときは、送られた SQL の中の、失敗したバイト位置（offset）も書く
pub fn writeSql(arena: Allocator, io: std.Io, w: *Writer, db: *Database, sql: []const u8, is_read_only: bool) !void {
    try w.writeAll("{\"results\":[");
    var rest = sql;
    var count: usize = 0;
    const failure: ?struct { sql: []const u8, message: []const u8, offset: ?usize = null } = while (std.mem.trim(u8, rest, " \t\r\n").len > 0) : (count += 1) {
        const text = std.mem.trim(u8, rest[0 .. sqbyte.statementEnd(rest) orelse rest.len], " \t\r\n;");
        const started = std.Io.Clock.awake.now(io);
        const statement = db.prepare(rest) catch |err| break .{
            .sql = text,
            .message = try arena.dupe(u8, db.errorMessage(err)),
            .offset = if (db.error_offset) |offset| sql.len - rest.len + offset else null,
        };
        defer statement.deinit();
        rest = statement.tail;
        if (is_read_only and !statement.isReadOnly()) break .{ .sql = text, .message = "the server is read-only" };
        const total_changes = db.total_changes;
        // 途中で失敗した文の結果は書かない
        var result: Writer.Allocating = .init(arena);
        const rw = &result.writer;
        try rw.writeAll("{\"sql\":");
        try json.writeString(rw, text);
        try rw.writeAll(",\"columns\":");
        try writeColumnNames(rw, statement, 0);
        try rw.writeAll(",\"rows\":");
        const is_truncated = writeRows(rw, null, statement, 0, rowLimit(statement.columnCount())) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => |known| return known,
            else => |known| break .{ .sql = text, .message = try arena.dupe(u8, db.errorMessage(known)) },
        };
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
        try rw.print(",\"truncated\":{},\"changes\":", .{is_truncated});
        if (statement.isReadOnly()) try rw.writeAll("null") else try rw.print("{d}", .{db.total_changes - total_changes});
        try rw.print(",\"elapsedMs\":{d:.3}}}", .{@as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_ms});
        if (count > 0) try w.writeByte(',');
        try w.writeAll(result.written());
    } else null;
    try w.writeAll("],\"error\":");
    if (failure) |known| {
        try w.writeAll("{\"sql\":");
        try json.writeString(w, known.sql);
        try w.writeAll(",\"message\":");
        try json.writeString(w, known.message);
        if (known.offset) |offset| try w.print(",\"offset\":{d}}}", .{offset}) else try w.writeAll(",\"offset\":null}");
    } else try w.writeAll("null");
    try w.writeByte('}');
}

const testing = std.testing;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    db: *Database,
    output: Writer.Allocating,

    fn init(sql: []const u8) !Fixture {
        const db = try Database.open(testing.allocator, ":memory:", .{});
        errdefer db.close();
        try db.exec(sql);
        return .{ .arena_state = .init(testing.allocator), .db = db, .output = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.db.close();
        self.arena_state.deinit();
    }

    fn take(self: *Fixture) []const u8 {
        const text = self.arena_state.allocator().dupe(u8, self.output.written()) catch unreachable;
        self.output.clearRetainingCapacity();
        return text;
    }
};

test "識別子を引用符で囲む" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("\"a\"\"b\"", try quoteIdentifier(arena_state.allocator(), "a\"b"));
}

test "表の一覧と構造" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x');
        \\CREATE TABLE "c""1"(a, b, pid REFERENCES p(id) ON DELETE CASCADE, PRIMARY KEY(b, a)) WITHOUT ROWID;
        \\CREATE INDEX ci ON "c""1"(pid);
        \\CREATE VIEW v AS SELECT * FROM p;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeTableList(arena, w, fixture.db);
    try testing.expectEqualStrings(
        \\[{"name":"p","type":"table","withoutRowid":false,"columns":["id","name"]},{"name":"c\"1","type":"table","withoutRowid":true,"columns":["a","b","pid"]},{"name":"v","type":"view","withoutRowid":false,"columns":["id","name"]}]
    , fixture.take());
    try writeStructure(arena, w, fixture.db, "c\"1");
    try testing.expectEqualStrings(
        \\{"name":"c\"1","type":"table","internal":false,"withoutRowid":true,"sql":"CREATE TABLE \"c\"\"1\"(a, b, pid REFERENCES p(id) ON DELETE CASCADE, PRIMARY KEY(b, a)) WITHOUT ROWID","columns":[{"name":"a","type":"","notNull":true,"default":null,"primaryKey":2,"hidden":0,"collation":null,"generated":null,"unique":false,"checks":[]},{"name":"b","type":"","notNull":true,"default":null,"primaryKey":1,"hidden":0,"collation":null,"generated":null,"unique":false,"checks":[]},{"name":"pid","type":"","notNull":false,"default":null,"primaryKey":0,"hidden":0,"collation":null,"generated":null,"unique":false,"checks":[]}],"strict":false,"autoincrement":false,"constraints":[{"kind":"PRIMARY KEY","name":null,"columns":[{"name":"b","expression":null,"collation":null,"descending":false},{"name":"a","expression":null,"collation":null,"descending":false}],"expression":null}],"indexes":[{"name":"sqlite_autoindex_c\"1_1","table":"c\"1","unique":true,"origin":"pk","where":null,"columns":[{"name":"b","expression":null,"collation":"BINARY","descending":false},{"name":"a","expression":null,"collation":"BINARY","descending":false}],"sql":null},{"name":"ci","table":"c\"1","unique":false,"origin":"c","where":null,"columns":[{"name":"pid","expression":null,"collation":"BINARY","descending":false}],"sql":"CREATE INDEX ci ON \"c\"\"1\"(pid)"}],"triggers":[],"foreignKeys":[{"table":"p","onUpdate":"NO ACTION","onDelete":"CASCADE","deferred":false,"from":["pid"],"to":["id"]}],"referencedBy":[],"readOnlyReason":null}
    , fixture.take());
    try testing.expectError(error.NotFound, writeStructure(arena, w, fixture.db, "missing"));
}

test "参照する外部キーと、参照する列を省いた外部キー" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE p(a, b, PRIMARY KEY(b, a));
        \\CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES p);
        \\CREATE TABLE d(z REFERENCES p(a));
        \\CREATE VIEW v AS SELECT * FROM p;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeStructure(arena, w, fixture.db, "p");
    try testing.expect(std.mem.endsWith(u8, fixture.take(),
        \\"foreignKeys":[],"referencedBy":[{"table":"c","onUpdate":"NO ACTION","onDelete":"NO ACTION","deferred":false,"from":["x","y"],"to":["b","a"]},{"table":"d","onUpdate":"NO ACTION","onDelete":"NO ACTION","deferred":false,"from":["z"],"to":["a"]}],"readOnlyReason":null}
    ));
    try writeStructure(arena, w, fixture.db, "v");
    try testing.expect(std.mem.endsWith(u8, fixture.take(),
        \\"foreignKeys":[],"referencedBy":[],"readOnlyReason":"Views cannot be edited."}
    ));
}

test "小さい表は全行を、大きい表はキーとブロックで読む" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE small(a, b);
        \\INSERT INTO small VALUES(1, 'x'), (2.5, NULL);
        \\CREATE TABLE big(k TEXT PRIMARY KEY, v) WITHOUT ROWID;
        \\WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 100001)
        \\INSERT INTO big SELECT printf('k%06d', x), x FROM s;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeOpen(arena, w, fixture.db, "small", .{});
    try testing.expectEqualStrings(
        \\{"mode":"all","rowCount":2,"blockSize":200,"columns":["a","b"],"rows":[[1,"x"],[{"real":"2.5"},null]],"rowKeys":[[1],[2]],"truncated":false}
    , fixture.take());

    try writeOpen(arena, w, fixture.db, "big", .{});
    const opened = fixture.take();
    try testing.expect(std.mem.startsWith(u8, opened,
        \\{"mode":"blocks","rowCount":100001,"blockSize":200,"columns":["k","v"],"keys":[["k000001"],["k000201"],
    ));
    try testing.expect(std.mem.endsWith(u8, opened,
        \\["k099801"],["k100001"]]}
    ));

    try writeBlock(arena, w, fixture.db, "big", "[\"k099801\"]", .{});
    const block = fixture.take();
    try testing.expect(std.mem.startsWith(u8, block, "{\"rows\":[[\"k099801\",99801],"));
    try testing.expect(std.mem.indexOf(u8, block, ",[\"k100000\",100000]],\"rowKeys\":[[\"k099801\"],") != null);
    try testing.expectError(error.BadRequest, writeBlock(arena, w, fixture.db, "big", "[1,2]", .{}));
}

test "並べ替えと絞り込み。NULL を含む列で並べ替えても、ブロックは続けて読める" {
    var fixture: Fixture = try .init(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, s);
        \\WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 60000)
        \\INSERT INTO t SELECT x, CASE WHEN x % 3 = 0 THEN NULL ELSE x % 7 END FROM n;
    );
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeOpen(arena, w, fixture.db, "t", .{ .filter = "id <= 5", .sort = "S", .is_descending = true });
    try testing.expectEqualStrings(
        \\{"mode":"all","rowCount":5,"blockSize":200,"columns":["id","s"],"rows":[[5,5],[4,4],[2,2],[1,1],[3,null]],"rowKeys":[[5],[4],[2],[1],[3]],"truncated":false}
    , fixture.take());
    try testing.expectError(error.InvalidFilter, writeOpen(arena, w, fixture.db, "t", .{ .filter = "1); DELETE FROM t; SELECT (1" }));
    try testing.expectError(error.BadRequest, writeOpen(arena, w, fixture.db, "t", .{ .sort = "nope" }));

    // ブロックを順に読んで、ORDER BY の結果と同じ行になることを確かめる
    for ([_]bool{ false, true }) |is_descending| {
        const view: View = .{ .sort = "s", .is_descending = is_descending, .filter = "id % 2 = 0" };
        try writeOpen(arena, w, fixture.db, "t", view);
        var opened = try std.json.parseFromSlice(std.json.Value, testing.allocator, fixture.take(), .{});
        defer opened.deinit();
        try testing.expectEqual(30000, opened.value.object.get("rowCount").?.integer);
        const expected = try queryIds(arena, fixture.db, if (is_descending)
            "SELECT id FROM t WHERE id % 2 = 0 ORDER BY s DESC, rowid DESC"
        else
            "SELECT id FROM t WHERE id % 2 = 0 ORDER BY s, rowid");
        var position: usize = 0;
        for (opened.value.object.get("keys").?.array.items) |key| {
            var key_text: Writer.Allocating = .init(arena);
            try std.json.Stringify.value(key, .{}, &key_text.writer);
            try writeBlock(arena, w, fixture.db, "t", key_text.written(), view);
            var block = try std.json.parseFromSlice(std.json.Value, testing.allocator, fixture.take(), .{});
            defer block.deinit();
            for (block.value.object.get("rowKeys").?.array.items) |row_key| {
                try testing.expectEqual(expected[position], row_key.array.items[0].integer);
                position += 1;
            }
        }
        try testing.expectEqual(expected.len, position);
    }
}

fn queryIds(arena: Allocator, db: *Database, sql: []const u8) ![]const i64 {
    const statement = try db.prepare(sql);
    defer statement.deinit();
    var ids: std.ArrayList(i64) = .empty;
    while (try statement.step()) try ids.append(arena, sqbyte.toInt(statement.column(0)));
    return ids.items;
}

test "SQL を実行し、結果、変わった行数、エラーを書く" {
    var fixture: Fixture = try .init("CREATE TABLE t(a)");
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const w = &fixture.output.writer;
    try writeSql(arena, testing.io, w, fixture.db, "INSERT INTO t VALUES(1), (2); SELECT a FROM t; SELECT nope; SELECT 3", false);
    const text = fixture.take();
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const results = parsed.value.object.get("results").?.array.items;
    try testing.expectEqual(2, results.len);
    try testing.expectEqual(2, results[0].object.get("changes").?.integer);
    try testing.expect(results[1].object.get("changes").? == .null);
    try testing.expectEqual(2, results[1].object.get("rows").?.array.items.len);
    const failure = parsed.value.object.get("error").?.object;
    try testing.expectEqualStrings("SELECT nope", failure.get("sql").?.string);
    try testing.expectEqualStrings("no such column: nope", failure.get("message").?.string);
    try testing.expect(failure.get("offset").? == .null);

    try writeSql(arena, testing.io, w, fixture.db, "SELECT 1; DELETE FROM t", true);
    const read_only = fixture.take();
    try testing.expect(std.mem.endsWith(u8, read_only, "\"error\":{\"sql\":\"DELETE FROM t\",\"message\":\"the server is read-only\",\"offset\":null}}"));

    // 位置は、送った SQL の先頭から数える
    try writeSql(arena, testing.io, w, fixture.db, "SELECT 1;\n  SELECT * FORM t", false);
    try testing.expect(std.mem.endsWith(u8, fixture.take(), "\"message\":\"near \\\"FORM\\\": syntax error\",\"offset\":21}}"));
}
