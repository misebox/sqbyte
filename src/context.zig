const std = @import("std");
const os = @import("os.zig");
const value_module = @import("value.zig");
const Database = @import("database.zig").Database;
const Action = @import("program.zig").Action;
const Parser = @import("parser.zig").Parser;
const Query = @import("select.zig").Query;
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

/// 後に確保したものから順に解放するアリーナ。行ごとの一時値に使う
pub const Temp = struct {
    gpa: Allocator,
    chunks: std.ArrayList([]u8) = .empty,
    current: usize = 0,
    offset: usize = 0,

    pub const Mark = struct { current: usize = 0, offset: usize = 0 };

    const first_chunk_size = 4096;

    pub fn deinit(self: *Temp) void {
        for (self.chunks.items) |chunk| self.gpa.free(chunk);
        self.chunks.deinit(self.gpa);
    }

    /// 確保した量。飛ばしたチャンクの空きも数える
    pub fn usedBytes(self: *const Temp) usize {
        var total = self.offset;
        for (self.chunks.items[0..@min(self.current, self.chunks.items.len)]) |chunk| total += chunk.len;
        return total;
    }

    pub fn mark(self: *const Temp) Mark {
        return .{ .current = self.current, .offset = self.offset };
    }

    pub fn release(self: *Temp, position: Mark) void {
        self.current = position.current;
        self.offset = position.offset;
    }

    /// 全て解放する。確保済みのチャンクは、合計が limit を超えない分だけ残す
    pub fn reset(self: *Temp, limit: usize) void {
        self.release(.{});
        var kept_size: usize = 0;
        var kept_count: usize = 0;
        for (self.chunks.items) |chunk| {
            if (kept_size + chunk.len > limit) break;
            kept_size += chunk.len;
            kept_count += 1;
        }
        for (self.chunks.items[kept_count..]) |chunk| self.gpa.free(chunk);
        self.chunks.shrinkRetainingCapacity(kept_count);
    }

    pub fn allocator(self: *Temp) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Temp = @ptrCast(@alignCast(context));
        if (self.current < self.chunks.items.len) {
            const chunk = self.chunks.items[self.current];
            const address = alignment.forward(@intFromPtr(chunk.ptr) + self.offset);
            const start = address - @intFromPtr(chunk.ptr);
            if (start + len <= chunk.len) {
                self.offset = start + len;
                return chunk.ptr + start;
            }
        }
        return self.allocBeyondChunk(len, alignment);
    }

    /// 現在のチャンクに入らない確保。alloc を短く保つために分けてある
    noinline fn allocBeyondChunk(self: *Temp, len: usize, alignment: std.mem.Alignment) ?[*]u8 {
        while (self.current < self.chunks.items.len) {
            const chunk = self.chunks.items[self.current];
            const address = alignment.forward(@intFromPtr(chunk.ptr) + self.offset);
            const start = address - @intFromPtr(chunk.ptr);
            if (start + len <= chunk.len) {
                self.offset = start + len;
                return chunk.ptr + start;
            }
            self.current += 1;
            self.offset = 0;
        }
        const previous_size = if (self.chunks.items.len == 0) first_chunk_size / 2 else self.chunks.items[self.chunks.items.len - 1].len;
        const size = @max(previous_size * 2, len + alignment.toByteUnits());
        self.chunks.ensureUnusedCapacity(self.gpa, 1) catch return null;
        self.chunks.appendAssumeCapacity(self.gpa.alloc(u8, size) catch return null);
        return self.allocBeyondChunk(len, alignment);
    }

    fn resize(context: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *Temp = @ptrCast(@alignCast(context));
        if (new_len <= memory.len) return true;
        const chunk = self.chunks.items[self.current];
        const end = @intFromPtr(memory.ptr) + memory.len;
        if (end != @intFromPtr(chunk.ptr) + self.offset) return false;
        if (self.offset + new_len - memory.len > chunk.len) return false;
        self.offset += new_len - memory.len;
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, address: usize) ?[*]u8 {
        return if (resize(context, memory, alignment, new_len, address)) memory.ptr else null;
    }

    fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
};

/// 1 つの文を実行している間の状態
pub const Context = struct {
    db: *Database,
    gpa: Allocator,
    temp: Temp,
    parameters: []Value = &.{},
    /// 実行のたびに増える。副問い合わせのキャッシュが今回のものかを判定する
    run: u64 = 0,
    /// この文のために作った問い合わせ。文と一緒に解放する
    queries: std.ArrayList(*Query) = .empty,
    /// 文と同じ寿命の領域
    program_arena: Allocator = undefined,
    /// 外部キーの処理などで動かす文のうち、実行中でないもの
    programs: std.StringHashMapUnmanaged(std.ArrayList(Action)) = .empty,
    trigger_depth: u32 = 0,
    /// 列の名前変更の間だけ、その列を指す名前を集める
    column_mentions: ?*@import("schema.zig").ColumnMentions = null,
    /// ALTER TABLE がビューとトリガーを調べている間か。SQLite は式の中の名前だけを調べ、INSERT の値の数と、書き込む先の列名は調べない
    checks_names_only: bool = false,
    /// いつ計算しても同じ値になるべき式を評価中なら、その場所 (`an index` など)。エラーの文言に使う
    deterministic_in: ?[]const u8 = null,
    /// 文の中でスキーマ名を付けて書かれた名前
    qualified: []const Parser.Qualified = &.{},
    /// RAISE で指定された動作
    raised: ?@import("ast.zig").ConflictAction = null,

    pub fn init(db: *Database) Context {
        const temp = db.spare_temp orelse Temp{ .gpa = db.gpa };
        db.spare_temp = null;
        return .{ .db = db, .gpa = db.gpa, .temp = temp };
    }

    pub fn deinit(self: *Context) void {
        for (self.queries.items) |query| query.deinit();
        self.queries.deinit(self.gpa);
        // 短い文を続けて実行するときのために、最初のチャンクだけの領域は次の文へ渡す
        if (self.db.spare_temp == null and self.temp.chunks.items.len == 1) {
            self.temp.release(.{});
            self.db.spare_temp = self.temp;
        } else self.temp.deinit();
    }

    pub fn fail(self: *Context, comptime format: []const u8, args: anytype) Error {
        return self.db.fail(error.Sql, format, args);
    }

    /// name が文の中で `main.t` のように書かれていれば、書かれたスキーマ名を付ける。なければ default_schema を付ける
    pub fn noSuch(self: *Context, kind: []const u8, name: []const u8, default_schema: []const u8) Error {
        const schema = self.schemaOf(name) orelse default_schema;
        return self.fail("no such {s}: {s}{s}{s}", .{ kind, schema, if (schema.len > 0) "." else "", name });
    }

    /// name に文の中で付けられたスキーマ名
    pub fn schemaOf(self: *const Context, name: []const u8) ?[]const u8 {
        for (self.qualified) |entry| {
            if (entry.name == name.ptr) return entry.schema;
        }
        return null;
    }

    /// name が main 以外のスキーマ名を付けて書かれたか。main 以外のスキーマには何もない
    pub fn isOutsideMain(self: *const Context, name: []const u8) bool {
        const schema = self.schemaOf(name) orelse return false;
        return !Parser.isMain(schema);
    }

    pub fn constraint(self: *Context, comptime format: []const u8, args: anytype) Error {
        return self.db.fail(error.Constraint, format, args);
    }

    pub fn parseFailure(self: *Context, parser: *const Parser, err: Error) Error {
        return if (err == error.Sql) self.fail("{s}", .{parser.error_message}) else err;
    }

    pub fn arena(self: *Context) Allocator {
        return self.temp.allocator();
    }
};
