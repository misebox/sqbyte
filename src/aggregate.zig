const std = @import("std");
const build_options = @import("build_options");
const ast = @import("ast.zig");
const json = @import("json.zig");
const os = @import("os.zig");
const eval = @import("eval.zig");
const value_module = @import("value.zig");
const Context = @import("context.zig").Context;
const rowmap = @import("rowmap.zig");
const Allocator = std.mem.Allocator;
const Error = os.Error;
const Value = value_module.Value;

pub const Kind = enum {
    count,
    sum,
    total,
    avg,
    min,
    max,
    group_concat,
    json_group_array,
    json_group_object,

    pub inline fn returnsJson(self: Kind) bool {
        return build_options.json and (self == .json_group_array or self == .json_group_object);
    }
};

const Names = std.StaticStringMapWithEql(Kind, std.static_string_map.eqlAsciiIgnoreCase);
const base_names = .{
    .{ "count", .count },               .{ "sum", .sum },               .{ "total", .total }, .{ "avg", .avg }, .{ "min", .min }, .{ "max", .max },
    .{ "group_concat", .group_concat }, .{ "string_agg", .group_concat },
};
const json_names = .{ .{ "json_group_array", .json_group_array }, .{ "json_group_object", .json_group_object } };
const names: Names = .initComptime(if (build_options.json) base_names ++ json_names else base_names);

/// min(a, b) のように引数が複数ならスカラー関数
pub fn kindOf(call: *const ast.Call) ?Kind {
    const kind = names.get(call.name) orelse return null;
    const is_scalar = (kind == .min or kind == .max) and call.args.len != 1;
    return if (is_scalar) null else kind;
}

pub fn acceptsArguments(kind: Kind, call: *const ast.Call) bool {
    return switch (kind) {
        .count => call.args.len <= 1,
        .group_concat => call.args.len == 1 or call.args.len == 2,
        .json_group_object => call.args.len == 2,
        else => call.args.len == 1,
    };
}

pub const State = struct {
    count: i64 = 0,
    int_sum: i64 = 0,
    real_sum: f64 = 0,
    /// Kahan-Babuska-Neumaier 法の補正項
    correction: f64 = 0,
    is_real: bool = false,
    has_overflow: bool = false,
    best: Value = .null,
    text: std.ArrayList(u8) = .empty,
    seen: ?rowmap.RowMap = null,

    /// min / max の値が更新されたら true
    pub fn step(self: *State, ctx: *Context, arena: Allocator, kind: Kind, call: *const ast.Call) Error!bool {
        if (call.filter) |filter| if (!try eval.isTrue(ctx, filter)) return false;
        if (call.args.len == 0) {
            self.count += 1;
            return false;
        }
        const value = try eval.eval(ctx, call.args[0]);
        if (value == .null and kind != .json_group_array) return false;
        if (call.is_distinct) {
            if (self.seen == null) self.seen = .init(&.{});
            self.seen.?.context.collations = @as(*const [1]value_module.Collation, &call.collation);
            const entry = try self.seen.?.getOrPut(arena, &.{value});
            if (entry.found_existing) return false;
            entry.key_ptr.* = try rowmap.dupeRow(arena, &.{value});
        }
        switch (kind) {
            .count => {},
            .sum, .total, .avg => {
                // 数値に見えない文字列や BLOB があれば、合計は実数になる
                const number = value_module.applyNumericToText(value);
                self.add(if (number == .int) number else .{ .real = value_module.toReal(number) });
            },
            .min, .max => {
                const wanted: std.math.Order = if (kind == .min) .lt else .gt;
                if (self.count > 0 and value_module.compare(value, self.best, call.collation) != wanted) return false;
                self.best = try value.dupe(arena);
                self.count += 1;
                return true;
            },
            .group_concat => {
                if (self.count > 0) {
                    const separator = if (call.args.len == 2) try value_module.toText(try eval.eval(ctx, call.args[1]), ctx.arena()) else ",";
                    try self.text.appendSlice(arena, separator);
                }
                try self.text.appendSlice(arena, try value_module.toText(value, ctx.arena()));
            },
            .json_group_array => if (build_options.json) try json.appendArrayItem(arena, &self.text, value),
            .json_group_object => if (build_options.json) try json.appendMember(arena, &self.text, try value_module.toText(value, ctx.arena()), try eval.eval(ctx, call.args[1])),
        }
        self.count += 1;
        return false;
    }

    fn add(self: *State, number: Value) void {
        if (number == .int and !self.is_real) {
            const result = @addWithOverflow(self.int_sum, number.int);
            if (result[1] == 0) {
                self.int_sum = result[0];
                return;
            }
            self.has_overflow = true;
        }
        if (!self.is_real) {
            self.is_real = true;
            self.real_sum = @floatFromInt(self.int_sum);
        }
        if (number == .real) self.has_overflow = false;
        const term = value_module.toReal(number);
        const sum = self.real_sum + term;
        if (std.math.isFinite(sum)) {
            self.correction += if (@abs(self.real_sum) > @abs(term)) (self.real_sum - sum) + term else (term - sum) + self.real_sum;
        }
        self.real_sum = sum;
    }

    fn realSum(self: *const State) f64 {
        if (!self.is_real) return @floatFromInt(self.int_sum);
        return if (std.math.isFinite(self.real_sum)) self.real_sum + self.correction else self.real_sum;
    }

    pub fn finish(self: *const State, ctx: *Context, kind: Kind) Error!Value {
        return switch (kind) {
            .count => .{ .int = self.count },
            .json_group_array, .json_group_object => {
                if (!build_options.json) unreachable;
                var text = self.text;
                return .{ .text = try if (kind == .json_group_array) json.finishArray(ctx.arena(), &text) else json.finishObject(ctx.arena(), &text) };
            },
            .total => .fromReal(self.realSum()),
            .sum => {
                if (self.count == 0) return .null;
                if (self.has_overflow) return ctx.fail("integer overflow", .{});
                return if (self.is_real) .fromReal(self.realSum()) else .{ .int = self.int_sum };
            },
            .avg => if (self.count == 0) .null else .fromReal(self.realSum() / @as(f64, @floatFromInt(self.count))),
            .min, .max => self.best,
            .group_concat => if (self.count == 0) .null else .{ .text = self.text.items },
        };
    }
};
