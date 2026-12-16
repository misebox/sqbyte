const std = @import("std");
const value_module = @import("value.zig");
const Allocator = std.mem.Allocator;
const Collation = value_module.Collation;
const Value = value_module.Value;

const RowContext = struct {
    collations: []const Collation,

    fn collationAt(self: RowContext, index: usize) Collation {
        return if (index < self.collations.len) self.collations[index] else .binary;
    }

    pub fn hash(self: RowContext, row: []const Value) u64 {
        var result: u64 = 0;
        for (row, 0..) |value, i| result = value_module.hash(result, value, self.collationAt(i));
        return result;
    }

    pub fn eql(self: RowContext, a: []const Value, b: []const Value) bool {
        for (a, b, 0..) |x, y, i| {
            if (value_module.compare(x, y, self.collationAt(i)) != .eq) return false;
        }
        return true;
    }
};

/// 行の値をキーとするハッシュ表。NULL 同士は等しいとみなす
pub const RowMap = struct {
    entries: Entries = .empty,
    context: RowContext,

    const Entries = std.HashMapUnmanaged([]const Value, u32, RowContext, std.hash_map.default_max_load_percentage);

    pub fn init(collations: []const Collation) RowMap {
        return .{ .context = .{ .collations = collations } };
    }

    pub fn getOrPut(self: *RowMap, allocator: Allocator, row: []const Value) Allocator.Error!Entries.GetOrPutResult {
        return self.entries.getOrPutContext(allocator, row, self.context);
    }

    /// 初めての行なら複製して登録し、true を返す
    pub fn insert(self: *RowMap, arena: Allocator, row: []const Value) Allocator.Error!bool {
        const entry = try self.getOrPut(arena, row);
        if (entry.found_existing) return false;
        entry.key_ptr.* = try dupeRow(arena, row);
        return true;
    }

    pub fn get(self: *const RowMap, row: []const Value) ?u32 {
        return self.entries.getContext(row, self.context);
    }
};

pub fn dupeRow(arena: Allocator, row: []const Value) Allocator.Error![]Value {
    const copy = try arena.alloc(Value, row.len);
    for (row, copy) |value, *target| target.* = try value.dupe(arena);
    return copy;
}
