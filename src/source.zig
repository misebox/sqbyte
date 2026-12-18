const std = @import("std");
const build_options = @import("build_options");
const ast = @import("ast.zig");
const btree = @import("btree.zig");
const eval = @import("eval.zig");
const json = @import("json.zig");
const os = @import("os.zig");
const pragma = @import("pragma.zig");
const record = @import("record.zig");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const context = @import("context.zig");
const Query = @import("select.zig").Query;
const Context = context.Context;
const Error = os.Error;
const Expr = ast.Expr;
const Value = value_module.Value;

const rowid_column = schema.rowid_column;

pub const ColumnInfo = struct {
    name: []const u8,
    affinity: ?value_module.Affinity,
    collation: value_module.Collation = .binary,
    /// 結果の列で、式が照合順序を持つか。列の参照と COLLATE は持ち、それ以外の式は持たない
    has_collation: bool = false,
    type_name: []const u8 = "",
    /// USING / NATURAL で左側の列にまとめられた列
    is_hidden: bool = false,
    is_used: bool = false,
    /// 括弧で囲んだ結合の列なら、元の表の名前
    table: []const u8 = "",
    /// 値が必ず JSON の文字列か NULL になる列
    is_json: bool = false,
    /// RIGHT / FULL JOIN の USING で、この列にまとめられた列。この列が NULL ならその値になる
    merged: std.ArrayList(struct { source: *Source, index: u16 }) = .empty,
};

// ---- アクセス経路 ----

pub const Bound = struct { expr: *const Expr, is_inclusive: bool, comparison: ast.Comparison };

/// 等値条件。list か subquery があれば、複数の候補を順に調べる
pub const Equality = struct {
    expr: ?*const Expr = null,
    list: []const *Expr = &.{},
    subquery: ?*ast.Subquery = null,
    matches_null: bool = false,
    /// ハッシュ結合で、自分の側の値を求める式
    own: *const Expr,
    comparison: ast.Comparison,

    pub fn isMultiple(self: Equality) bool {
        return self.expr == null;
    }
};

/// OR の 1 つの項が含む等値条件。index が null なら rowid と比べ、あればその先頭の列と比べる
pub const Branch = struct { index: ?*const schema.Index, expr: *const Expr, comparison: ast.Comparison };

pub const Path = struct {
    kind: enum { full, rowid_equal, rowid_union, rowid_range, index, hash } = .full,
    index: ?*const schema.Index = null,
    equalities: []const Equality = &.{},
    /// rowid_union で、rowid を集める項
    branches: []const Branch = &.{},
    lower: ?Bound = null,
    upper: ?Bound = null,
    is_reverse: bool = false,
    skips_null: bool = false,
    /// 範囲の両端が文字列のとき、同じバイト列の BLOB の範囲も続けて走査する。GLOB / LIKE の前方一致に使う
    also_blobs: bool = false,
};

// ---- 行の復号 ----

/// 列の位置は、要求された列まで必要な分だけ調べる
const RowDecoder = struct {
    fields: []Field = &.{},
    parsed: usize = 0,
    cell: btree.Cell = undefined,
    bytes: []const u8 = &.{},
    full: std.ArrayList(u8) = .empty,
    /// 0 なら、まだヘッダーを読んでいない
    header_position: usize = 0,
    header_end: usize = 0,
    body_position: usize = 0,

    const Field = struct { serial_type: u64, offset: usize, end: usize };

    inline fn load(self: *RowDecoder, cursor: *const btree.Cursor) Error!void {
        self.parsed = 0;
        self.header_position = 0;
        try cursor.readCell(&self.cell);
    }

    fn readHeader(self: *RowDecoder, ctx: *Context) Error!void {
        const payload = &self.cell.payload;
        self.bytes = payload.local;
        const header = record.readVarint(self.bytes) orelse return error.Corrupt;
        if (header.value > payload.total) return error.Corrupt;
        self.header_position = header.len;
        self.header_end = @intCast(header.value);
        self.body_position = self.header_end;
        if (self.header_end > self.bytes.len) try self.assemble(ctx);
    }

    noinline fn assemble(self: *RowDecoder, ctx: *Context) Error!void {
        try self.full.resize(ctx.gpa, self.cell.payload.total);
        try btree.readPayload(&ctx.db.pager, self.cell.payload, self.full.items);
        self.bytes = self.full.items;
    }

    /// index 番目までの列の位置を調べる。レコードがそこまでなければ false。
    /// 位置は self に書き戻すまでローカル変数に置く。fields への書き込みのたびに self を読み直さずに済む
    inline fn parseThrough(self: *RowDecoder, index: usize) Error!bool {
        const header = self.bytes[0..self.header_end];
        const fields = self.fields;
        var parsed = self.parsed;
        var header_position = self.header_position;
        var body_position = self.body_position;
        const is_found = while (parsed <= index) : (parsed += 1) {
            if (header_position >= header.len or parsed >= fields.len) break false;
            const serial_type = record.readVarint(header[header_position..]) orelse return error.Corrupt;
            header_position += serial_type.len;
            const offset = body_position;
            body_position +|= record.serialSize(serial_type.value);
            fields[parsed] = .{ .serial_type = serial_type.value, .offset = offset, .end = body_position };
        } else true;
        self.parsed = parsed;
        self.header_position = header_position;
        self.body_position = body_position;
        return is_found;
    }

    /// レコードに含まれない列なら false
    fn column(self: *RowDecoder, ctx: *Context, index: usize, result: *Value) Error!bool {
        if (self.header_position == 0) try self.readHeader(ctx);
        if (self.parsed <= index and !try self.parseThrough(index)) return false;
        const field = self.fields[index];
        if (field.end > self.bytes.len) {
            if (field.end > self.cell.payload.total) return error.Corrupt;
            try self.assemble(ctx);
        }
        result.* = @call(.always_inline, record.decode, .{ field.serial_type, self.bytes[field.offset..field.end] });
        return true;
    }
};

// ---- テーブルの走査 ----

const no_position = 0xffff;

pub const TableScan = struct {
    table: *const schema.Table,
    path: Path = .{},
    cursor: btree.Cursor,
    index_cursor: btree.Cursor = undefined,
    row: RowDecoder = .{},
    index_row: RowDecoder = .{},
    /// 保存されていない列の値を求める式。参照されない列は null
    computed: []?*Expr,
    identities: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// テーブルの列がインデックスの何番目にあるか
    index_positions: []u16 = &.{},
    is_row_loaded: bool = false,
    is_started: bool = false,
    is_exhausted: bool = false,
    /// also_blobs の走査で、BLOB の範囲を読んでいるか
    reads_blobs: bool = false,
    reads_blobs_first: bool = false,
    /// null なら、インデックスの行から必要になったときに読む
    known_rowid: ?i64 = 0,
    /// 等値条件の値。範囲条件の値のために 1 つ余分に持つ
    key: []Value = &.{},
    /// 複数候補の等値条件が何番目か
    multiple: ?usize = null,
    candidates: []const Value = &.{},
    next_candidate: usize = 0,
    start: ?Edge = null,
    stop: ?Edge = null,
    hash: HashIndex = .{},

    const Edge = struct { value: Value, is_inclusive: bool };

    pub fn usePath(self: *TableScan, arena: std.mem.Allocator, pager: *@import("pager.zig").Pager, path: Path) Error!void {
        self.path = path;
        if (path.kind == .full) if (self.table.clustered) |index| {
            self.path.kind = .index;
            self.path.index = index;
        };
        self.key = try arena.alloc(Value, path.equalities.len + 1);
        for (path.equalities, 0..) |equality, i| {
            if (equality.isMultiple()) self.multiple = i;
        }
        if (path.kind == .rowid_union) self.multiple = 0;
        const index = self.path.index orelse return;
        self.index_cursor = .init(pager, index.root, .index, index.key_parts);
        self.index_row.fields = try arena.alloc(RowDecoder.Field, index.fields.len);
        self.index_positions = try arena.alloc(u16, self.table.columns.len);
        @memset(self.index_positions, no_position);
        for (index.fields, 0..) |field, i| {
            if (field) |position| if (position != rowid_column) {
                self.index_positions[position] = @intCast(i);
            };
        }
    }

    fn reset(self: *TableScan) void {
        self.cursor.reset();
        if (self.path.index != null) self.index_cursor.reset();
    }

    fn park(self: *TableScan) void {
        self.cursor.park();
        if (self.path.index != null) self.index_cursor.park();
    }

    fn open(self: *TableScan, source: *Source) Error!void {
        const ctx = source.ctx;
        self.is_started = false;
        self.is_exhausted = false;
        self.next_candidate = 0;
        if (self.path.kind == .hash) return self.hash.open(source, self.path);
        for (self.path.equalities, 0..) |equality, i| {
            if (i == self.multiple) {
                self.candidates = try collectCandidates(ctx, equality);
            } else {
                self.key[i] = try evalKey(ctx, equality.expr.?, equality.comparison);
                if (self.key[i] == .null and !equality.matches_null) self.is_exhausted = true;
            }
        }
        if (self.path.kind == .rowid_union) self.candidates = try self.collectRowids(ctx);
        if (self.multiple != null and self.candidates.len == 0) self.is_exhausted = true;
        if (!self.is_exhausted) try self.computeEdges(ctx);
    }

    /// 項ごとに一致する行の rowid を集め、重複を除く。SQLite と同じく、項の順、項の中ではインデックスの順に返す
    fn collectRowids(self: *TableScan, ctx: *Context) Error![]const Value {
        const arena = ctx.arena();
        var rowids: std.ArrayList(Value) = .empty;
        for (self.path.branches) |branch| {
            const key = [1]Value{try evalKey(ctx, branch.expr, branch.comparison)};
            if (key[0] == .null) continue;
            const index = branch.index orelse {
                if (rowidEqualTo(key[0])) |rowid| try rowids.append(arena, .{ .int = rowid });
                continue;
            };
            var cursor: btree.Cursor = .init(self.cursor.pager, index.root, .index, index.key_parts);
            defer cursor.reset();
            var entry: RowDecoder = .{ .fields = try arena.alloc(RowDecoder.Field, index.fields.len) };
            var is_present = try cursor.seekKeyForward(&key, .before_equal);
            while (is_present) : (is_present = try cursor.next()) {
                try entry.load(&cursor);
                if (try cursor.compareCurrentTo(&entry.cell.payload, &key) != .eq) break;
                var rowid: Value = undefined;
                if (!try entry.column(ctx, index.columns.len, &rowid) or rowid != .int) return error.Corrupt;
                try rowids.append(arena, rowid);
            }
        }
        if (self.path.branches.len == 1) return rowids.items;
        var seen: std.AutoHashMapUnmanaged(i64, void) = .empty;
        try seen.ensureTotalCapacity(arena, @intCast(rowids.items.len));
        var count: usize = 0;
        for (rowids.items) |rowid| {
            if (seen.getOrPutAssumeCapacity(rowid.int).found_existing) continue;
            rowids.items[count] = rowid;
            count += 1;
        }
        return rowids.items[0..count];
    }

    fn computeEdges(self: *TableScan, ctx: *Context) Error!void {
        self.start = null;
        self.stop = null;
        if (self.path.lower == null and self.path.upper == null and !self.path.skips_null) return;
        var lower = try evalBound(ctx, self.path.lower) orelse .none;
        var upper = try evalBound(ctx, self.path.upper) orelse .none;
        if (lower == .never or upper == .never) {
            self.is_exhausted = true;
            return;
        }
        if (self.path.kind != .index) {
            self.start = lower.edge();
            self.stop = upper.edge();
            if (self.path.is_reverse) std.mem.swap(?Edge, &self.start, &self.stop);
            return;
        }
        // NULL は範囲条件に一致しない
        const excludes_null = self.path.skips_null or upper == .at;
        if (lower == .none and excludes_null) lower = .{ .at = .{ .value = .null, .is_inclusive = false } };
        const position = self.path.equalities.len;
        const index = self.path.index.?;
        const is_descending = position < index.columns.len and index.columns[position].is_descending;
        if (is_descending) std.mem.swap(EvaluatedBound, &lower, &upper);
        // BLOB は文字列より後に並ぶ。走査が値の降順に進むなら、BLOB の範囲を先に読む
        self.reads_blobs_first = self.path.also_blobs and is_descending != self.path.is_reverse;
        self.reads_blobs = self.reads_blobs_first;
        self.start = lower.edge();
        self.stop = upper.edge();
        if (self.path.is_reverse) std.mem.swap(?Edge, &self.start, &self.stop);
    }

    const EvaluatedBound = union(enum) {
        none,
        /// 比較相手が NULL で、どの行にも一致しない
        never,
        at: Edge,

        fn edge(self: EvaluatedBound) ?Edge {
            return if (self == .at) self.at else null;
        }
    };

    fn evalBound(ctx: *Context, bound: ?Bound) Error!?EvaluatedBound {
        const known = bound orelse return null;
        const value = try evalKey(ctx, known.expr, known.comparison);
        return if (value == .null) .never else .{ .at = .{ .value = value, .is_inclusive = known.is_inclusive } };
    }

    fn advance(self: *TableScan, source: *Source) Error!bool {
        self.is_row_loaded = false;
        switch (self.path.kind) {
            .full, .rowid_range => return self.advanceByRowid(),
            .rowid_equal, .rowid_union => return self.advanceToRowid(),
            .index => return self.advanceByIndex(),
            .hash => {
                while (self.hash.next()) |entry| {
                    self.known_rowid = entry;
                    if (try self.seekRow(source.ctx)) return true;
                }
                return false;
            },
        }
    }

    fn advanceByRowid(self: *TableScan) Error!bool {
        const is_reverse = self.path.is_reverse;
        if (self.is_exhausted) return false;
        const is_present = if (self.is_started)
            if (is_reverse) try self.cursor.previous() else try self.cursor.next()
        else first: {
            self.is_started = true;
            const start = self.start orelse break :first if (is_reverse) try self.cursor.last() else try self.cursor.first();
            const rowid = rowidEdge(start, !is_reverse) orelse break :first false;
            break :first if (is_reverse) try self.cursor.seekRowidBackward(rowid) else try self.cursor.seekRowidForward(rowid);
        };
        if (!is_present) return false;
        try self.row.load(&self.cursor);
        self.is_row_loaded = true;
        const rowid = self.row.cell.rowid;
        self.known_rowid = rowid;
        const stop = self.stop orelse return true;
        const limit = rowidEdge(stop, is_reverse) orelse return false;
        return if (is_reverse) rowid >= limit else rowid <= limit;
    }

    /// 境界の値を、範囲に含まれる端の rowid に直す。範囲が空なら null
    fn rowidEdge(edge: Edge, is_lower: bool) ?i64 {
        const value = value_module.applyNumericToText(edge.value);
        switch (value) {
            .int => |int| {
                if (edge.is_inclusive) return int;
                return (if (is_lower) std.math.add(i64, int, 1) else std.math.sub(i64, int, 1)) catch null;
            },
            .real => |real| {
                if (is_lower) {
                    if (real >= 9223372036854775808.0) return null;
                    if (real < -9223372036854775808.0) return std.math.minInt(i64);
                    const ceiling: i64 = @intFromFloat(@ceil(real));
                    return if (!edge.is_inclusive and @ceil(real) == real) ceiling +| 1 else ceiling;
                }
                if (real < -9223372036854775808.0) return null;
                if (real >= 9223372036854775808.0) return std.math.maxInt(i64);
                const floor: i64 = @intFromFloat(@floor(real));
                return if (!edge.is_inclusive and @floor(real) == real) floor -| 1 else floor;
            },
            // 文字列と BLOB は全ての数値より大きい
            else => return if (is_lower) null else std.math.maxInt(i64),
        }
    }

    fn rowidEqualTo(key: Value) ?i64 {
        return switch (value_module.applyNumericToText(key)) {
            .int => |int| int,
            .real => |real| value_module.exactInt(real),
            else => null,
        };
    }

    fn advanceToRowid(self: *TableScan) Error!bool {
        while (!self.is_exhausted) {
            if (self.multiple != null) {
                if (self.next_candidate == self.candidates.len) break;
                self.key[0] = self.candidates[self.next_candidate];
                self.next_candidate += 1;
            } else self.is_exhausted = true;
            const rowid = rowidEqualTo(self.key[0]) orelse continue;
            if (!try self.cursor.seekRowid(rowid)) continue;
            self.known_rowid = rowid;
            return true;
        }
        return false;
    }

    fn advanceByIndex(self: *TableScan) Error!bool {
        while (!self.is_exhausted) {
            const is_present = if (self.is_started)
                if (self.path.is_reverse) try self.index_cursor.previous() else try self.index_cursor.next()
            else first: {
                if (self.multiple) |position| self.key[position] = self.candidates[self.next_candidate];
                self.is_started = true;
                break :first try self.seekIndexStart();
            };
            if (is_present) {
                try self.index_row.load(&self.index_cursor);
                self.known_rowid = null;
                if (try self.isWithinRange()) return true;
            }
            if (self.path.also_blobs) {
                self.reads_blobs = !self.reads_blobs;
                if (self.reads_blobs != self.reads_blobs_first) {
                    self.is_started = false;
                    continue;
                }
            }
            self.next_candidate += 1;
            if (self.multiple == null or self.next_candidate >= self.candidates.len) break;
            self.is_started = false;
        }
        self.is_exhausted = true;
        return false;
    }

    fn seekIndexStart(self: *TableScan) Error!bool {
        const prefix = self.key[0..self.path.equalities.len];
        const is_reverse = self.path.is_reverse;
        const edge = self.start orelse {
            if (prefix.len == 0) return if (is_reverse) self.index_cursor.last() else self.index_cursor.first();
            return if (is_reverse) self.index_cursor.seekKeyBackward(prefix, .after_equal) else self.index_cursor.seekKeyForward(prefix, .before_equal);
        };
        self.key[prefix.len] = self.edgeValue(edge);
        return if (is_reverse)
            self.index_cursor.seekKeyBackward(self.key, if (edge.is_inclusive) .after_equal else .before_equal)
        else
            self.index_cursor.seekKeyForward(self.key, if (edge.is_inclusive) .before_equal else .after_equal);
    }

    fn edgeValue(self: *const TableScan, edge: Edge) Value {
        return if (self.reads_blobs and edge.value == .text) .{ .blob = edge.value.text } else edge.value;
    }

    fn isWithinRange(self: *TableScan) Error!bool {
        const prefix = self.key[0..self.path.equalities.len];
        const payload = &self.index_row.cell.payload;
        const edge = self.stop orelse return prefix.len == 0 or try self.index_cursor.compareCurrentTo(payload, prefix) == .eq;
        self.key[prefix.len] = self.edgeValue(edge);
        const order = try self.index_cursor.compareCurrentTo(payload, self.key);
        if (order == .eq) return edge.is_inclusive;
        const is_before_stop = order == if (self.path.is_reverse) std.math.Order.gt else .lt;
        if (!is_before_stop or prefix.len == 0) return is_before_stop;
        return try self.index_cursor.compareCurrentTo(payload, prefix) == .eq;
    }

    fn currentRowid(self: *TableScan, ctx: *Context) Error!i64 {
        if (self.known_rowid) |known| return known;
        var value: Value = undefined;
        if (!try self.index_row.column(ctx, self.path.index.?.columns.len, &value) or value != .int) return error.Corrupt;
        self.known_rowid = value.int;
        return value.int;
    }

    /// インデックスかハッシュ表で見つけた行へ移動する
    fn seekRow(self: *TableScan, ctx: *Context) Error!bool {
        if (self.table.clustered == null) return self.cursor.seekRowid(try self.currentRowid(ctx));
        var key: std.ArrayList(Value) = .empty;
        const arena = ctx.arena();
        if (self.path.kind == .hash) {
            try record.decodeAll(arena, self.identities.keys()[@intCast(self.known_rowid.?)], &key);
        } else for (self.path.index.?.identity) |position| {
            if (!try self.index_row.column(ctx, position, try key.addOne(arena))) return error.Corrupt;
        }
        return try self.cursor.seekKeyForward(key.items, .before_equal) and try self.cursor.matchesKey(key.items);
    }

    /// 現在の行の番号。WITHOUT ROWID の表では、現れた順に主キーへ番号を付ける
    fn currentId(self: *TableScan, ctx: *Context) Error!i64 {
        if (self.table.clustered == null) return self.currentRowid(ctx);
        const key = try ctx.arena().alloc(Value, self.table.identity.len);
        for (self.table.identity, key) |item, *value| try self.column(ctx, item.column.?, value);
        var bytes: std.ArrayList(u8) = .empty;
        try record.encode(ctx.arena(), &bytes, key);
        const slot = try self.identities.getOrPut(ctx.gpa, bytes.items);
        if (!slot.found_existing) slot.key_ptr.* = try ctx.gpa.dupe(u8, bytes.items);
        return @intCast(slot.index);
    }

    fn deinit(self: *TableScan, gpa: std.mem.Allocator) void {
        self.reset();
        self.row.full.deinit(gpa);
        self.index_row.full.deinit(gpa);
        self.hash.deinit();
        for (self.identities.keys()) |key| gpa.free(key);
        self.identities.deinit(gpa);
    }

    fn loadRow(self: *TableScan) Error!void {
        try self.row.load(&self.cursor);
        self.is_row_loaded = true;
    }

    fn column(self: *TableScan, ctx: *Context, index: u16, result: *Value) Error!void {
        if (index == rowid_column or index == self.table.rowid_alias) {
            result.* = .{ .int = try self.currentRowid(ctx) };
            return;
        }
        const definition = &self.table.columns[index];
        const is_indexed = self.path.kind == .index and self.index_positions[index] != no_position and !self.is_row_loaded;
        if (!is_indexed) if (self.computed[index]) |expr| {
            result.* = try value_module.applyAffinity(try eval.eval(ctx, expr), definition.affinity, ctx.arena());
            return;
        };
        if (!is_indexed and !self.is_row_loaded) {
            if (self.path.kind == .index and !try self.seekRow(ctx)) return error.Corrupt;
            try self.loadRow();
        }
        const is_stored = if (is_indexed)
            try self.index_row.column(ctx, self.index_positions[index], result)
        else
            try self.row.column(ctx, definition.storage.?, result);
        if (!is_stored) {
            result.* = definition.missing_value;
        } else if (definition.affinity == .real and result.* == .int) {
            // REAL 列の整数値は、ファイル上では整数として保存されている
            const int = result.int;
            result.* = .{ .real = @floatFromInt(int) };
        }
    }
};

fn evalKey(ctx: *Context, expr: *const Expr, comparison: ast.Comparison) Error!Value {
    const value = try eval.eval(ctx, expr);
    if (value == .int and comparison.conversion != .to_text) return value;
    return (try eval.convert(ctx, value, comparison)).dupe(ctx.arena());
}

/// IN の候補を昇順に並べ、NULL と重複を除く
fn collectCandidates(ctx: *Context, equality: Equality) Error![]const Value {
    var values: std.ArrayList(Value) = .empty;
    const arena = ctx.arena();
    if (equality.subquery) |subquery| {
        for (try subquery.query.?.columnValues(subquery)) |value| {
            if (value != .null) try values.append(arena, try eval.convert(ctx, value, equality.comparison));
        }
    } else {
        try values.ensureTotalCapacity(arena, equality.list.len);
        for (equality.list) |item| {
            const value = try evalKey(ctx, item, equality.comparison);
            if (value != .null) values.appendAssumeCapacity(value);
        }
    }
    const collation = equality.comparison.collation;
    std.mem.sortUnstable(Value, values.items, collation, struct {
        fn lessThan(order: value_module.Collation, a: Value, b: Value) bool {
            return value_module.compare(a, b, order) == .lt;
        }
    }.lessThan);
    var count: usize = 0;
    for (values.items) |value| {
        if (count > 0 and value_module.compare(values.items[count - 1], value, collation) == .eq) continue;
        values.items[count] = value;
        count += 1;
    }
    return values.items[0..count];
}

// ---- ハッシュ結合 ----

/// 結合相手を探すための一時的なハッシュ表。値は rowid または行番号。
/// 行ごとのメモリーを小さくするため、キーの値は持たない。キーのハッシュ値が等しい行を全て返すので、
/// 結合の条件は、返した行に対して呼び出し側が評価し直す
const HashIndex = struct {
    gpa: ?std.mem.Allocator = null,
    run: u64 = 0,
    entries: []Entry = &.{},
    /// ハッシュ値の下位のビットごとの、最初の entry の位置。長さは 2 の累乗
    heads: []u32 = &.{},
    position: u32 = end,
    wanted_hash: u32 = 0,

    const end = std.math.maxInt(u32);
    const Entry = struct { id: i64, hash: u32, next: u32 };

    fn deinit(self: *HashIndex) void {
        const gpa = self.gpa orelse return;
        gpa.free(self.entries);
        gpa.free(self.heads);
        self.* = .{};
    }

    fn open(self: *HashIndex, source: *Source, path: Path) Error!void {
        const ctx = source.ctx;
        if (self.run != ctx.run) try self.build(source, path);
        self.position = end;
        var hash: u64 = 0;
        for (path.equalities) |equality| {
            const value = try evalKey(ctx, equality.expr.?, equality.comparison);
            if (value == .null) return;
            hash = value_module.hash(hash, value, equality.comparison.collation);
        }
        self.wanted_hash = fold(hash);
        self.position = self.heads[self.wanted_hash & (self.heads.len - 1)];
    }

    fn next(self: *HashIndex) ?i64 {
        while (self.position != end) {
            const entry = self.entries[self.position];
            self.position = entry.next;
            if (entry.hash == self.wanted_hash) return entry.id;
        }
        return null;
    }

    fn fold(hash: u64) u32 {
        return @truncate(hash ^ (hash >> 32));
    }

    fn build(self: *HashIndex, source: *Source, path: Path) Error!void {
        const ctx = source.ctx;
        const gpa = ctx.gpa;
        self.deinit();
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(gpa);

        const mark = ctx.temp.mark();
        try source.rewindFully();
        rows: while (try source.advanceFully()) {
            defer ctx.temp.release(mark);
            var hash: u64 = 0;
            for (path.equalities) |equality| {
                const value = try eval.convert(ctx, try eval.eval(ctx, equality.own), equality.comparison);
                if (value == .null) continue :rows;
                hash = value_module.hash(hash, value, equality.comparison.collation);
            }
            try entries.append(gpa, .{ .id = try source.currentId(), .hash = fold(hash), .next = end });
        }
        const heads = try gpa.alloc(u32, std.math.ceilPowerOfTwoAssert(usize, @max(entries.items.len, 1)));
        errdefer gpa.free(heads);
        @memset(heads, end);
        self.entries = try entries.toOwnedSlice(gpa);
        self.heads = heads;
        self.gpa = gpa;
        // 同じハッシュ値の行を現れた順に返すため、後ろの行から連結の先頭に入れる
        var position = self.entries.len;
        while (position > 0) {
            position -= 1;
            const entry = &self.entries[position];
            const head = &heads[entry.hash & (heads.len - 1)];
            entry.next = head.*;
            head.* = @intCast(position);
        }
        self.run = ctx.run;
    }
};

// ---- 行を返す関数 ----

/// 開くたびに引数を評価し、全ての行を作る
pub const TableFunction = struct {
    args: []*Expr,
    is_recursive: bool = false,
    /// pragma_table_info なら "table_info"。null なら json_each / json_tree
    pragma_name: ?[]const u8 = null,
    storage: std.heap.ArenaAllocator,

    fn run(self: *TableFunction, ctx: *Context) Error![]const []const Value {
        _ = self.storage.reset(.retain_capacity);
        if (self.pragma_name) |name| {
            const arena = self.storage.allocator();
            const argument: Value = if (self.args.len > 0) try eval.eval(ctx, self.args[0]) else .null;
            // 引数が要る PRAGMA に NULL を渡したら、引数なしと同じく行を返さない
            return pragma.runInto(ctx, arena, name, if (argument == .null) null else try value_module.toText(argument, arena));
        }
        if (!build_options.json) unreachable;
        var builder: json.RowBuilder = .{ .ctx = ctx, .arena = self.storage.allocator(), .is_recursive = self.is_recursive };
        try builder.build(try eval.evalRow(ctx, self.args));
        return builder.rows.items;
    }
};

// ---- 副問い合わせの行 ----

pub const RowsScan = struct {
    query: ?*Query = null,
    function: ?*TableFunction = null,
    /// 最も外側なら、行を溜めずに 1 行ずつ取り出す
    is_streaming: bool = false,
    path: Path = .{},
    /// 再帰 CTE が自分自身を参照するときの行
    shared: ?*const []const []const Value = null,
    rows: []const []const Value = &.{},
    position: usize = 0,
    current: []const Value = &.{},
    hash: HashIndex = .{},

    fn open(self: *RowsScan, source: *Source) Error!void {
        self.position = 0;
        if (self.is_streaming) return self.query.?.open();
        if (self.path.kind == .hash) return self.hash.open(source, self.path);
        try self.loadRows(source.ctx);
    }

    fn loadRows(self: *RowsScan, ctx: *Context) Error!void {
        self.position = 0;
        self.rows = if (self.shared) |shared| shared.* else if (self.function) |function| try function.run(ctx) else try self.query.?.materialize();
    }

    fn advance(self: *RowsScan) Error!bool {
        if (self.is_streaming) {
            const query = self.query.?;
            if (!try query.next()) return false;
            self.current = query.row;
            return true;
        }
        if (self.path.kind == .hash) {
            self.position = @intCast(self.hash.next() orelse return false);
            return self.advanceRow();
        }
        return self.advanceRow();
    }

    fn advanceRow(self: *RowsScan) bool {
        if (self.position == self.rows.len) return false;
        self.current = self.rows[self.position];
        self.position += 1;
        return true;
    }
};

/// NEW / OLD / excluded や、検査中の行
pub const SingleRow = struct {
    values: []const Value = &.{},
    rowid: i64 = 0,
    rowid_alias: ?usize = null,
    table: ?*const schema.Table = null,

    pub fn show(self: *SingleRow, rowid: i64, values: []const Value) void {
        self.rowid = rowid;
        self.values = values;
    }
};

// ---- FROM 句の要素 ----

pub const Source = struct {
    ctx: *Context,
    alias: []const u8,
    columns: []ColumnInfo,
    scan: union(enum) { table: TableScan, rows: RowsScan, row: SingleRow },
    has_rowid: bool = false,
    /// 先に位置が決まっていなければならない表のビット集合
    dependencies: u64 = 0,
    /// 括弧で囲んだ結合か。列は元の表の名前で参照される
    is_group: bool = false,
    /// LEFT / FULL JOIN の右側か
    is_left: bool = false,
    is_null_row: bool = false,
    has_match: bool = false,
    /// RIGHT / FULL JOIN の右側か。相手のなかった行を最後に返す
    keeps_unmatched: bool = false,
    is_reading_unmatched: bool = false,
    /// 相手のあった行
    matched: std.AutoHashMapUnmanaged(i64, void) = .empty,
    /// 外部結合の ON 条件
    on_terms: []const *Expr = &.{},
    where_terms: []const *Expr = &.{},
    mark: context.Temp.Mark = .{},

    pub fn deinit(self: *Source) void {
        self.matched.deinit(self.ctx.gpa);
        switch (self.scan) {
            .table => |*scan| scan.deinit(self.ctx.gpa),
            .rows => |*rows| {
                rows.hash.deinit();
                if (rows.function) |function| function.storage.deinit();
            },
            .row => {},
        }
    }

    pub fn reset(self: *Source) void {
        switch (self.scan) {
            .table => |*scan| scan.reset(),
            .rows => |*rows| if (rows.query) |query| query.reset(),
            .row => {},
        }
    }

    /// reset と同じだが、表とインデックスの根のページは持ち続ける。文の終わりに reset を呼ぶこと
    pub fn park(self: *Source) void {
        switch (self.scan) {
            .table => |*scan| scan.park(),
            else => self.reset(),
        }
    }

    pub fn columnAffinity(self: *const Source, index: u16) ?value_module.Affinity {
        return if (index == rowid_column) .integer else self.columns[index].affinity;
    }

    pub fn columnCollation(self: *const Source, index: u16) value_module.Collation {
        return if (index == rowid_column) .binary else self.columns[index].collation;
    }

    pub fn column(self: *Source, index: u16, result: *Value) Error!void {
        if (self.is_null_row) {
            result.* = .null;
            return;
        }
        switch (self.scan) {
            .table => |*scan| return scan.column(self.ctx, index, result),
            .rows => |*rows| result.* = rows.current[index],
            .row => |*row| result.* = if (index == rowid_column or index == row.rowid_alias) .{ .int = row.rowid } else row.values[index],
        }
    }

    pub fn open(self: *Source) Error!void {
        self.is_null_row = false;
        self.has_match = false;
        self.is_reading_unmatched = false;
        switch (self.scan) {
            .table => |*scan| try scan.open(self),
            .rows => |*rows| try rows.open(self),
            .row => {},
        }
        self.mark = self.ctx.temp.mark();
    }

    pub fn openUnmatched(self: *Source) Error!void {
        self.is_null_row = false;
        self.is_reading_unmatched = true;
        try self.rewindFully();
        self.mark = self.ctx.temp.mark();
    }

    /// ON と WHERE の条件を満たす次の行へ進む。LEFT JOIN で相手がなければ、全列 NULL の行を 1 度だけ返す
    pub fn advance(self: *Source) Error!bool {
        if (self.is_reading_unmatched) return self.advanceUnmatched();
        while (!self.is_null_row) {
            self.ctx.temp.release(self.mark);
            const is_present = switch (self.scan) {
                .table => |*scan| try scan.advance(self),
                .rows => |*rows| try rows.advance(),
                .row => false,
            };
            if (is_present) {
                if (!try self.allTrue(self.on_terms)) continue;
                self.has_match = true;
                if (self.keeps_unmatched) try self.matched.put(self.ctx.gpa, try self.currentId(), {});
            } else {
                if (!self.is_left or self.has_match) return false;
                self.is_null_row = true;
            }
            if (try self.allTrue(self.where_terms)) return true;
        }
        return false;
    }

    fn advanceUnmatched(self: *Source) Error!bool {
        while (try self.advanceFully()) {
            self.ctx.temp.release(self.mark);
            if (self.scan == .table) try self.scan.table.loadRow();
            if (self.matched.contains(try self.currentId())) continue;
            if (try self.allTrue(self.where_terms)) return true;
        }
        return false;
    }

    fn allTrue(self: *Source, terms: []const *Expr) Error!bool {
        for (terms) |term| if (!try eval.isTrue(self.ctx, term)) return false;
        return true;
    }

    fn rewindFully(self: *Source) Error!void {
        switch (self.scan) {
            .table => |*scan| scan.cursor.reset(),
            .rows => |*rows| try rows.loadRows(self.ctx),
            .row => {},
        }
    }

    fn advanceFully(self: *Source) Error!bool {
        switch (self.scan) {
            .table => |*scan| {
                const is_present = if (scan.cursor.state == .unpositioned) try scan.cursor.first() else try scan.cursor.next();
                if (!is_present) return false;
                scan.is_row_loaded = false;
                if (scan.table.clustered == null) scan.known_rowid = try scan.cursor.rowidOfCurrent();
                return true;
            },
            .rows => |*rows| return rows.advanceRow(),
            .row => return false,
        }
    }

    fn currentId(self: *Source) Error!i64 {
        return switch (self.scan) {
            .table => |*scan| try scan.currentId(self.ctx),
            .rows => |rows| @intCast(rows.position - 1),
            .row => 0,
        };
    }
};
