const std = @import("std");
const ast = @import("ast.zig");
const os = @import("os.zig");
const functions = @import("functions.zig");
const value_module = @import("value.zig");
const Context = @import("context.zig").Context;
const Error = os.Error;
const Expr = ast.Expr;
const Value = value_module.Value;

pub inline fn eval(ctx: *Context, expr: *const Expr) Error!Value {
    var value: Value = undefined;
    try evalInto(ctx, expr, &value);
    return value;
}

/// 式の節ごとに再帰するので、スタックとコピーを小さく保つ。
/// 大きな処理は noinline の関数に分け、結果は Error!Value で返さずに result へ直接書く
pub fn evalInto(ctx: *Context, expr: *const Expr, result: *Value) Error!void {
    switch (expr.*) {
        .literal => |*literal| result.* = literal.*,
        .column => |column| return column.source.column(column.index, result),
        .group_value => |*group| result.* = group.value.*,
        .parameter => |index| result.* = if (index <= ctx.parameters.len) ctx.parameters[index - 1] else .null,
        .unary => |unary| {
            var operand: Value = undefined;
            try evalInto(ctx, unary.operand, &operand);
            result.* = evalUnary(unary.op, operand);
        },
        .binary => |*binary| {
            if (binary.op == .@"and" or binary.op == .@"or") {
                result.* = try evalLogical(ctx, binary);
                return;
            }
            if (binary.op.isComparison() and binary.left.* == .row) {
                result.* = try evalRowComparison(ctx, binary);
                return;
            }
            var left: Value = undefined;
            var right: Value = undefined;
            try evalInto(ctx, binary.left, &left);
            // 右辺は定数のことが多い
            if (binary.right.* == .literal) right = binary.right.literal else try evalInto(ctx, binary.right, &right);
            if (left == .int and right == .int) {
                if (intOperation(binary, left.int, right.int)) |int| {
                    result.* = .{ .int = int };
                    return;
                }
            }
            if (isNumber(&left) and isNumber(&right)) {
                if (numberOperation(binary, &left, &right)) |value| {
                    result.* = value;
                    return;
                }
            }
            result.* = try evalOperands(ctx, binary, &left, &right);
        },
        .call => |*call| result.* = try evalCall(ctx, call),
        else => result.* = try evalOther(ctx, expr),
    }
}

/// よく使う整数の演算。ここで計算できなければ null
inline fn intOperation(binary: anytype, a: i64, b: i64) ?i64 {
    const sum = switch (binary.op) {
        .add => @addWithOverflow(a, b),
        .subtract => @subWithOverflow(a, b),
        .multiply => @mulWithOverflow(a, b),
        // 0 での除算と、あふれる minInt / -1 は一般の経路に任せる
        .divide => return if (b == 0 or b == -1) null else @divTrunc(a, b),
        .remainder => return if (b == 0 or b == -1) null else @rem(a, b),
        .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => {
            if (binary.comparison.conversion == .to_text) return null;
            return @intFromBool(satisfies(binary.op, std.math.order(a, b)));
        },
        else => return null,
    };
    return if (sum[1] == 0) sum[0] else null;
}

/// 数値どうしの演算と比較。ここで計算できなければ null。
/// evalInto に展開すると、数値を扱わない式でも evalInto の呼び出しが遅くなる
noinline fn numberOperation(binary: anytype, left: *const Value, right: *const Value) ?Value {
    switch (binary.op) {
        .add, .subtract, .multiply => {
            if (left.* == .int and right.* == .int) return arithmetic(binary.op, left.*, right.*);
            const a = realOf(left);
            const b = realOf(right);
            return .fromReal(switch (binary.op) {
                .add => a + b,
                .subtract => a - b,
                else => a * b,
            });
        },
        .divide, .remainder => return arithmetic(binary.op, left.*, right.*),
        .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => {
            if (binary.comparison.conversion == .to_text) return null;
            const order = if (left.* == .real and right.* == .real)
                std.math.order(left.real, right.real)
            else
                value_module.compare(left.*, right.*, .binary);
            return .fromBool(satisfies(binary.op, order));
        },
        else => return null,
    }
}

inline fn realOf(number: *const Value) f64 {
    return if (number.* == .int) @floatFromInt(number.int) else number.real;
}

noinline fn evalOther(ctx: *Context, expr: *const Expr) Error!Value {
    switch (expr.*) {
        .literal, .column, .group_value, .parameter, .unary, .binary, .call => unreachable,
        .in_list => |*in| return evalInList(ctx, in),
        .in_select => |*in| {
            const operand = if (in.operand.* == .row) try evalRow(ctx, in.operand.row) else one: {
                const single = try ctx.arena().alloc(Value, 1);
                single[0] = try eval(ctx, in.operand);
                break :one single;
            };
            const found = try in.subquery.query.?.contains(in.subquery, operand, in.comparisons) orelse return .null;
            return .fromBool(found != in.is_negated);
        },
        .exists => |subquery| return .fromBool(try subquery.query.?.exists(subquery)),
        .scalar_select => |subquery| return subquery.query.?.scalar(subquery),
        .case => |case| {
            const operand = if (case.operand) |operand| try eval(ctx, operand) else null;
            for (case.branches) |branch| {
                const when = try eval(ctx, branch.when);
                const is_match = if (operand) |value| compareWith(ctx, .equal, value, when, branch.comparison) else value_module.toBool(when);
                if ((try is_match) orelse false) return eval(ctx, branch.then);
            }
            return if (case.otherwise) |otherwise| eval(ctx, otherwise) else .null;
        },
        .cast => |cast| return value_module.cast(try eval(ctx, cast.operand), cast.affinity, ctx.arena()),
        .collate => |collate| return eval(ctx, collate.operand),
        .raise => |raise| {
            ctx.raised = raise.action;
            if (raise.action == .ignore) return error.Ignore;
            const message = try value_module.toText(try eval(ctx, raise.message.?), ctx.arena());
            return ctx.constraint("{s}", .{message});
        },
        .row => return ctx.fail("row value misused", .{}),
        .name => |name| return ctx.fail("no such column: {s}", .{name.column}),
    }
}

pub fn evalRow(ctx: *Context, exprs: []const *Expr) Error![]Value {
    const values = try ctx.arena().alloc(Value, exprs.len);
    for (exprs, values) |expr, *value| value.* = try eval(ctx, expr);
    return values;
}

pub fn isTrue(ctx: *Context, expr: *const Expr) Error!bool {
    var value: Value = undefined;
    try evalInto(ctx, expr, &value);
    return if (value == .int) value.int != 0 else value_module.toBool(value) orelse false;
}

fn isNumber(value: *const Value) bool {
    return value.* == .int or value.* == .real;
}

noinline fn evalUnary(op: ast.UnaryOp, operand: Value) Value {
    return switch (op) {
        .plus => operand,
        .is_null => .fromBool(operand == .null),
        .not_null => .fromBool(operand != .null),
        .not => if (value_module.toBool(operand)) |condition| .fromBool(!condition) else .null,
        .bit_not => if (operand == .null) .null else .{ .int = ~value_module.toInt(operand) },
        .negate => switch (value_module.toNumber(operand)) {
            .int => |int| if (int == std.math.minInt(i64)) .{ .real = 9223372036854775808.0 } else .{ .int = -int },
            .real => |real| .{ .real = -real },
            else => .null,
        },
    };
}

noinline fn evalLogical(ctx: *Context, binary: anytype) Error!Value {
    // 片方で結果が決まる値。AND は偽、OR は真
    const decisive = binary.op == .@"or";
    const left = value_module.toBool(try eval(ctx, binary.left));
    if (left) |known| if (known == decisive) return .fromBool(decisive);
    const right = value_module.toBool(try eval(ctx, binary.right));
    if (right) |known| if (known == decisive) return .fromBool(decisive);
    return if (left == null or right == null) .null else .fromBool(!decisive);
}

noinline fn evalOperands(ctx: *Context, binary: anytype, left_operand: *const Value, right_operand: *const Value) Error!Value {
    const left = left_operand.*;
    const right = right_operand.*;
    if (binary.op.isComparison()) {
        return if (try compareWith(ctx, binary.op, left, right, binary.comparison)) |result| .fromBool(result) else .null;
    }
    if (left == .null or right == .null) return .null;
    return switch (binary.op) {
        .concat => concat(ctx, left, right),
        .bit_and => .{ .int = value_module.toInt(left) & value_module.toInt(right) },
        .bit_or => .{ .int = value_module.toInt(left) | value_module.toInt(right) },
        .shift_left => .{ .int = shift(value_module.toInt(left), value_module.toInt(right)) },
        .shift_right => .{ .int = shift(value_module.toInt(left), 0 -| value_module.toInt(right)) },
        else => arithmetic(binary.op, value_module.toNumber(left), value_module.toNumber(right)),
    };
}

fn concat(ctx: *Context, left: Value, right: Value) Error!Value {
    const arena = ctx.arena();
    const parts = [_][]const u8{ try value_module.toText(left, arena), try value_module.toText(right, arena) };
    return .{ .text = try std.mem.concat(arena, u8, &parts) };
}

fn shift(value: i64, amount: i64) i64 {
    if (amount <= -64) return if (value < 0) -1 else 0;
    if (amount >= 64) return 0;
    if (amount < 0) return value >> @intCast(-amount);
    return @bitCast(@as(u64, @bitCast(value)) << @intCast(amount));
}

pub fn arithmetic(op: ast.BinaryOp, left: Value, right: Value) Value {
    if (left == .int and right == .int) {
        const a = left.int;
        const b = right.int;
        const exact: ?i64 = switch (op) {
            .add => std.math.add(i64, a, b) catch null,
            .subtract => std.math.sub(i64, a, b) catch null,
            .multiply => std.math.mul(i64, a, b) catch null,
            .divide => if (b == 0) return .null else std.math.divTrunc(i64, a, b) catch null,
            else => return remainder(a, b),
        };
        if (exact) |int| return .{ .int = int };
    }
    if (op == .remainder) {
        const result = remainder(value_module.toInt(left), value_module.toInt(right));
        return if (result == .null) .null else .{ .real = @floatFromInt(result.int) };
    }
    const a = value_module.toReal(left);
    const b = value_module.toReal(right);
    return switch (op) {
        .add => .fromReal(a + b),
        .subtract => .fromReal(a - b),
        .multiply => .fromReal(a * b),
        else => if (b == 0) .null else .fromReal(a / b),
    };
}

fn remainder(a: i64, b: i64) Value {
    if (b == 0) return .null;
    return .{ .int = if (b == -1) 0 else @rem(a, b) };
}

/// 片方が NULL なら null を返す (IS / IS NOT を除く)
fn compareWith(ctx: *Context, op: ast.BinaryOp, left: Value, right: Value, comparison: ast.Comparison) Error!?bool {
    if (left == .null or right == .null) {
        return switch (op) {
            .is => left == .null and right == .null,
            .is_not => !(left == .null and right == .null),
            else => null,
        };
    }
    const order = value_module.compare(
        try convert(ctx, left, comparison),
        try convert(ctx, right, comparison),
        comparison.collation,
    );
    return satisfies(op, order);
}

fn satisfies(op: ast.BinaryOp, order: std.math.Order) bool {
    return switch (op) {
        .equal, .is => order == .eq,
        .not_equal, .is_not => order != .eq,
        .less => order == .lt,
        .less_equal => order != .gt,
        .greater => order == .gt,
        else => order != .lt,
    };
}

pub fn convert(ctx: *Context, value: Value, comparison: ast.Comparison) Error!Value {
    return switch (comparison.conversion) {
        .none => value,
        .to_number => value_module.applyNumericToText(value),
        .to_text => value_module.applyAffinity(value, .text, ctx.arena()),
    };
}

noinline fn evalRowComparison(ctx: *Context, binary: anytype) Error!Value {
    const left = try evalRow(ctx, binary.left.row);
    const right = switch (binary.right.*) {
        .row => |items| try evalRow(ctx, items),
        .scalar_select => |subquery| try subquery.query.?.firstRow(subquery),
        else => return ctx.fail("row value misused", .{}),
    };
    if (left.len != right.len) return ctx.fail("row value misused", .{});
    const is_ordering = switch (binary.op) {
        .less, .less_equal, .greater, .greater_equal => true,
        else => false,
    };
    var has_null = false;
    for (left, right, 0..) |a, b, i| {
        const comparison = switch (binary.right.*) {
            .row => |items| comparisonOf(affinityOf(binary.left.row[i]), affinityOf(items[i]), collationOf(binary.left.row[i]), collationOf(items[i])),
            else => comparisonWithColumn(binary.left.row[i], binary.right.scalar_select.query.?.columns[i]),
        };
        const is_equal = try compareWith(ctx, if (binary.op == .is or binary.op == .is_not) .is else .equal, a, b, comparison);
        if (is_equal orelse false) continue;
        if (!is_ordering) {
            if (is_equal == null) {
                has_null = true;
                continue;
            }
            return .fromBool(binary.op == .not_equal or binary.op == .is_not);
        }
        const is_last = i + 1 == left.len;
        const strict: ast.BinaryOp = if (is_last) binary.op else switch (binary.op) {
            .less_equal => .less,
            .greater_equal => .greater,
            else => binary.op,
        };
        return if (try compareWith(ctx, strict, a, b, comparison)) |result| .fromBool(result) else .null;
    }
    if (has_null) return .null;
    return .fromBool(switch (binary.op) {
        .equal, .is, .less_equal, .greater_equal => true,
        else => false,
    });
}

fn evalInList(ctx: *Context, in: anytype) Error!Value {
    if (in.list.len == 0) return .fromBool(in.is_negated);
    if (in.operand.* == .row) return ctx.fail("row value misused", .{});
    const operand = try eval(ctx, in.operand);
    if (operand == .null) return .null;
    var has_null = false;
    for (in.list) |item| {
        const result = try compareWith(ctx, .equal, operand, try eval(ctx, item), in.comparison) orelse {
            has_null = true;
            continue;
        };
        if (result) return .fromBool(!in.is_negated);
    }
    return if (has_null) .null else .fromBool(in.is_negated);
}

noinline fn evalCall(ctx: *Context, call: *const ast.Call) Error!Value {
    const function = call.function.?;
    switch (function.form) {
        .coalesce => {
            for (call.args) |arg| {
                const value = try eval(ctx, arg);
                if (value != .null) return value;
            }
            return .null;
        },
        .iif => {
            var i: usize = 0;
            while (i + 1 < call.args.len) : (i += 2) {
                if (try isTrue(ctx, call.args[i])) return eval(ctx, call.args[i + 1]);
            }
            return if (i < call.args.len) eval(ctx, call.args[i]) else .null;
        },
        .scalar => {},
    }
    var buffer: [4]Value = undefined;
    const args = if (call.args.len <= buffer.len) buffer[0..call.args.len] else try ctx.arena().alloc(Value, call.args.len);
    for (call.args, args) |arg, *value| value.* = try eval(ctx, arg);
    return function.run(.{ .ctx = ctx, .collation = call.collation, .name = function.name }, args);
}

// ---- 型と照合順序の判定 ----

pub fn affinityOf(expr: *const Expr) ?value_module.Affinity {
    return switch (expr.*) {
        .column => |column| column.source.columnAffinity(column.index),
        .group_value => |group| group.affinity,
        .cast => |cast| cast.affinity,
        .collate => |collate| affinityOf(collate.operand),
        .scalar_select => |subquery| if (subquery.query) |query| query.columns[0].affinity else null,
        .call => |call| if (call.is_merged_column) affinityOf(call.args[0]) else null,
        else => null,
    };
}

pub const CollationUse = struct { collation: value_module.Collation, is_explicit: bool };

pub fn collationOf(expr: *const Expr) ?CollationUse {
    return switch (expr.*) {
        .column => |column| .{ .collation = column.source.columnCollation(column.index), .is_explicit = false },
        .group_value => |group| group.collation,
        .collate => |collate| .{ .collation = collate.collation, .is_explicit = true },
        .cast => |cast| collationOf(cast.operand),
        .unary => |unary| if (unary.op == .plus) collationOf(unary.operand) else explicitOnly(collationOf(unary.operand)),
        .binary => |binary| explicitOnly(collationOf(binary.left)) orelse explicitOnly(collationOf(binary.right)),
        .call => |call| if (call.is_merged_column) collationOf(call.args[0]) else explicitCollationOf(call.args),
        .case => |case| {
            if (case.operand) |operand| if (explicitOnly(collationOf(operand))) |found| return found;
            for (case.branches) |branch| {
                if (explicitOnly(collationOf(branch.when)) orelse explicitOnly(collationOf(branch.then))) |found| return found;
            }
            return if (case.otherwise) |otherwise| explicitOnly(collationOf(otherwise)) else null;
        },
        else => null,
    };
}

/// 関数の引数のうち、最初に COLLATE が付いたもの
pub fn explicitCollationOf(args: []const *Expr) ?CollationUse {
    for (args) |arg| if (explicitOnly(collationOf(arg))) |found| return found;
    return null;
}

fn explicitOnly(use: ?CollationUse) ?CollationUse {
    const known = use orelse return null;
    return if (known.is_explicit) known else null;
}

/// 副問い合わせの結果の列と比べるときの変換と照合順序
pub fn comparisonWithColumn(left: *const Expr, column: anytype) ast.Comparison {
    return comparisonOf(affinityOf(left), column.affinity, collationOf(left), .{ .collation = column.collation, .is_explicit = false });
}

pub fn comparisonOf(
    left_affinity: ?value_module.Affinity,
    right_affinity: ?value_module.Affinity,
    left_collation: ?CollationUse,
    right_collation: ?CollationUse,
) ast.Comparison {
    var comparison: ast.Comparison = .{};
    if (left_affinity != null and right_affinity != null) {
        if (left_affinity.?.isNumeric() or right_affinity.?.isNumeric()) comparison.conversion = .to_number;
    } else if (left_affinity orelse right_affinity) |affinity| {
        if (affinity.isNumeric()) comparison.conversion = .to_number;
        if (affinity == .text) comparison.conversion = .to_text;
    }
    const chosen = explicitOnly(left_collation) orelse explicitOnly(right_collation) orelse left_collation orelse right_collation;
    if (chosen) |use| comparison.collation = use.collation;
    return comparison;
}
