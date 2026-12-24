const std = @import("std");
const schema = @import("schema.zig");
const value_module = @import("value.zig");
const select_module = @import("select.zig");
const eval = @import("eval.zig");
const functions = @import("functions.zig");
const Value = value_module.Value;
const Affinity = value_module.Affinity;
const Collation = value_module.Collation;

pub const UnaryOp = enum { negate, plus, bit_not, not, is_null, not_null };

pub const BinaryOp = enum {
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    is,
    is_not,
    @"and",
    @"or",
    add,
    subtract,
    multiply,
    divide,
    remainder,
    concat,
    bit_and,
    bit_or,
    shift_left,
    shift_right,

    pub fn isComparison(op: BinaryOp) bool {
        return @intFromEnum(op) <= @intFromEnum(BinaryOp.is_not);
    }
    /// 左右を入れ替えても同じ意味になる演算子
    pub fn mirrored(op: BinaryOp) BinaryOp {
        return switch (op) {
            .less => .greater,
            .less_equal => .greater_equal,
            .greater => .less,
            .greater_equal => .less_equal,
            else => op,
        };
    }
};

/// 比較の前に両辺へ行う変換
pub const Comparison = struct {
    conversion: enum { none, to_number, to_text } = .none,
    collation: Collation = .binary,
};

pub const Expr = union(enum) {
    literal: Value,
    parameter: u16,
    name: struct { table: ?[]const u8, column: []const u8, is_quoted: bool },
    /// 名前解決後の列
    column: struct { source: *select_module.Source, index: u16 },
    /// 集約後の行から参照する値
    group_value: struct {
        value: *Value,
        affinity: ?Affinity = null,
        collation: ?eval.CollationUse = null,
        is_json: bool = false,
        /// 列ではなく、集約関数かウィンドウ関数の結果か
        is_computed: bool = false,
    },
    unary: struct { op: UnaryOp, operand: *Expr },
    binary: struct { op: BinaryOp, left: *Expr, right: *Expr, comparison: Comparison = .{} },
    in_list: struct { operand: *Expr, list: []*Expr, is_negated: bool, comparison: Comparison = .{} },
    /// comparisons は副問い合わせの列ごと
    in_select: struct { operand: *Expr, subquery: *Subquery, is_negated: bool, comparisons: []const Comparison = &.{} },
    exists: *Subquery,
    scalar_select: *Subquery,
    case: struct { operand: ?*Expr, branches: []Branch, otherwise: ?*Expr },
    cast: struct { operand: *Expr, affinity: Affinity },
    collate: struct { operand: *Expr, collation: Collation },
    call: Call,
    row: []*Expr,
    raise: struct { action: ConflictAction, message: ?*Expr },
};

pub const Branch = struct { when: *Expr, then: *Expr, comparison: Comparison = .{} };

/// 名前解決の前の式が、同じ形か。副問い合わせを含む式は、同じとみなさない
pub fn isSameExpr(a: *const Expr, b: *const Expr) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .literal => |x| std.meta.activeTag(x) == std.meta.activeTag(b.literal) and value_module.compare(x, b.literal, .binary) == .eq,
        .name => |x| std.ascii.eqlIgnoreCase(x.column, b.name.column),
        .unary => |x| x.op == b.unary.op and isSameExpr(x.operand, b.unary.operand),
        .binary => |x| x.op == b.binary.op and isSameExpr(x.left, b.binary.left) and isSameExpr(x.right, b.binary.right),
        .in_list => |x| x.is_negated == b.in_list.is_negated and isSameExpr(x.operand, b.in_list.operand) and isSameList(x.list, b.in_list.list),
        .cast => |x| x.affinity == b.cast.affinity and isSameExpr(x.operand, b.cast.operand),
        .collate => |x| x.collation == b.collate.collation and isSameExpr(x.operand, b.collate.operand),
        .call => |x| std.ascii.eqlIgnoreCase(x.name, b.call.name) and x.is_star == b.call.is_star and isSameList(x.args, b.call.args),
        else => false,
    };
}

fn isSameList(a: []const *Expr, b: []const *Expr) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!isSameExpr(x, y)) return false;
    return true;
}

pub const Call = struct {
    name: []const u8,
    args: []*Expr,
    is_star: bool = false,
    is_distinct: bool = false,
    /// DISTINCT で比べる式。引数を JSON を返す式に包んだときの、包む前の式
    distinct_by: ?*Expr = null,
    /// 集約に引数を渡す順序
    order_by: []OrderTerm = &.{},
    /// DISTINCT の引数と同じ式だけで並べるか
    orders_by_argument: bool = false,
    filter: ?*Expr = null,
    over: ?*const Window = null,
    function: ?*const functions.Function = null,
    collation: Collation = .binary,
    /// RIGHT / FULL JOIN の USING で、左右の列を 1 つにまとめた coalesce か
    is_merged_column: bool = false,
};

/// OVER の括弧の中、または WINDOW 句の定義
pub const Window = struct {
    name: []const u8 = "",
    /// 元にする名前付きウィンドウ
    base: ?[]const u8 = null,
    /// OVER w のように、base をそのまま使うか
    is_reference: bool = false,
    partition: []*Expr = &.{},
    order_by: []OrderTerm = &.{},
    frame: ?Frame = null,
};

pub const Frame = struct {
    unit: enum { rows, range, groups } = .range,
    start: Bound = .unbounded,
    end: Bound = .current_row,
    exclusion: enum { none, current_row, group, ties } = .none,

    pub const Bound = union(enum) { unbounded, current_row, preceding: *Expr, following: *Expr };
};

pub const Subquery = struct {
    select: *Select,
    query: ?*select_module.Query = null,
    /// 直接囲む SELECT の表のうち、中から参照しているもの
    outer_mask: u64 = 0,
    cache: select_module.SubqueryCache = .{},
};

pub const ConflictAction = enum { abort, rollback, fail, ignore, replace };

pub const ResultColumn = struct {
    expr: *Expr,
    alias: ?[]const u8 = null,
    text: []const u8 = "",
    first_parameter: u16 = 0,
    star: enum { none, all, table } = .none,
    star_table: []const u8 = "",
    is_hidden: bool = false,
};

pub const JoinKind = enum {
    inner,
    cross,
    left,
    right,
    full,

    /// 相手のない左側の行も返すか
    pub fn keepsLeft(self: JoinKind) bool {
        return self == .left or self == .full;
    }

    /// 相手のない右側の行も返すか
    pub fn keepsRight(self: JoinKind) bool {
        return self == .right or self == .full;
    }

    pub fn isOuter(self: JoinKind) bool {
        return self.keepsLeft() or self.keepsRight();
    }
};

pub const FromItem = struct {
    name: []const u8 = "",
    /// main.t のように書かれていれば、CTE ではなく表を指す
    is_qualified: bool = false,
    /// select が、括弧で囲んだ結合を表すか
    is_group: bool = false,
    /// json_each(...) のような、行を返す関数の引数
    args: ?[]*Expr = null,
    select: ?*Select = null,
    alias: ?[]const u8 = null,
    /// INDEXED BY の名前。存在を確かめるだけで、実行計画には使わない
    indexed_by: ?[]const u8 = null,
    join: JoinKind = .inner,
    is_natural: bool = false,
    on: ?*Expr = null,
    using: []const []const u8 = &.{},
};

pub const CompoundOp = enum { none, union_all, @"union", intersect, except };

pub const SelectCore = struct {
    /// 直前の core との結合方法
    op: CompoundOp = .none,
    /// 括弧で囲んだ結合を表すか
    is_group: bool = false,
    is_distinct: bool = false,
    columns: []ResultColumn = &.{},
    from: []FromItem = &.{},
    where: ?*Expr = null,
    group_by: []*Expr = &.{},
    having: ?*Expr = null,
    windows: []const Window = &.{},
    values: []const []*Expr = &.{},
};

pub const OrderTerm = struct {
    expr: *Expr,
    text: []const u8 = "",
    is_descending: bool = false,
    nulls: enum { default, first, last } = .default,

    pub fn nullsComeFirst(term: OrderTerm) bool {
        return switch (term.nulls) {
            .default => !term.is_descending,
            .first => true,
            .last => false,
        };
    }
};

pub const Select = struct {
    with: ?*With = null,
    cores: []SelectCore,
    order_by: []OrderTerm = &.{},
    limit: ?*Expr = null,
    offset: ?*Expr = null,
};

pub const With = struct {
    tables: []CommonTable,
};

/// 参照のたびに text を解析し直すので、同じ CTE を何度参照しても AST を共有しない
pub const CommonTable = struct {
    name: []const u8,
    columns: []const []const u8,
    text: []const u8,
    first_parameter: u16,
};

pub const Assignment = struct { columns: []const []const u8, expr: *Expr };

pub const Upsert = struct {
    target: []OrderTerm,
    target_where: ?*Expr,
    /// target が指す一意インデックス。束縛のときに決まる
    target_index: ?*const schema.Index = null,
    /// target が rowid を指すか
    targets_rowid: bool = false,
    /// null なら DO NOTHING
    assignments: ?[]Assignment,
    where: ?*Expr,
};

pub const Insert = struct {
    with: ?*With = null,
    table: []const u8,
    alias: ?[]const u8 = null,
    columns: []const []const u8,
    /// null なら DEFAULT VALUES
    select: ?*Select,
    on_conflict: ?ConflictAction,
    upserts: []Upsert,
    returning: []ResultColumn,
};

pub const Update = struct {
    with: ?*With = null,
    table: []const u8,
    alias: ?[]const u8 = null,
    indexed_by: ?[]const u8 = null,
    assignments: []Assignment,
    from: []FromItem,
    where: ?*Expr,
    on_conflict: ?ConflictAction,
    returning: []ResultColumn,
};

pub const Delete = struct {
    with: ?*With = null,
    table: []const u8,
    alias: ?[]const u8 = null,
    indexed_by: ?[]const u8 = null,
    where: ?*Expr,
    returning: []ResultColumn,
};

pub const ForeignKeyAction = enum { no_action, restrict, set_null, set_default, cascade };

pub const ForeignKey = struct {
    columns: []const []const u8,
    parent: []const u8,
    parent_columns: []const []const u8,
    on_delete: ForeignKeyAction = .no_action,
    on_update: ForeignKeyAction = .no_action,
    is_deferred: bool = false,
};

pub const KeyColumn = struct {
    name: []const u8,
    collation: ?Collation = null,
    is_descending: bool = false,
};

pub const ColumnDef = struct {
    name: []const u8,
    type_name: []const u8 = "",
    collation: Collation = .binary,
    is_not_null: bool = false,
    not_null_conflict: ?ConflictAction = null,
    default_text: ?[]const u8 = null,
    generated: ?Generated = null,
    /// 解析した SQL の中での範囲
    start: u32 = 0,
    end: u32 = 0,
};

pub const Generated = struct { text: []const u8, is_stored: bool };

pub const UniqueConstraint = struct {
    columns: []KeyColumn,
    is_primary: bool,
    is_column_constraint: bool = false,
    conflict: ?ConflictAction = null,
};

pub const CheckConstraint = struct {
    name: []const u8,
    text: []const u8,
    is_named: bool = false,
    /// 列制約として書いた列。表制約なら null
    column: ?[]const u8 = null,
};

pub const CreateTable = struct {
    name: []const u8,
    if_not_exists: bool,
    columns: []ColumnDef,
    uniques: []UniqueConstraint,
    checks: []CheckConstraint,
    foreign_keys: []ForeignKey,
    is_autoincrement: bool,
    is_without_rowid: bool,
    is_strict: bool,
    as_select: ?*Select,
    as_select_text: []const u8 = "",
    /// 最後の列定義が終わる位置。表制約はこの後に続く
    columns_end: u32 = 0,
    text: []const u8,
};

pub const CreateIndex = struct {
    name: []const u8,
    table: []const u8,
    if_not_exists: bool,
    is_unique: bool,
    columns: []IndexedExpr,
    where_text: ?[]const u8,
    text: []const u8,
};

pub const IndexedExpr = struct {
    /// 単純な列ならその名前。式なら null
    name: ?[]const u8,
    text: []const u8,
    collation: ?Collation,
    is_descending: bool,
};

pub const CreateView = struct {
    name: []const u8,
    if_not_exists: bool,
    columns: []const []const u8,
    select_text: []const u8,
    text: []const u8,
};

pub const TriggerEvent = enum { insert, update, delete };
pub const TriggerTiming = enum { before, after, instead_of };

pub const CreateTrigger = struct {
    name: []const u8,
    if_not_exists: bool,
    timing: TriggerTiming,
    event: TriggerEvent,
    update_columns: []const []const u8,
    table: []const u8,
    when: ?*Expr,
    when_text: ?[]const u8 = null,
    body: []Statement,
    /// BEGIN と END の間
    body_text: []const u8 = "",
    text: []const u8,
};

pub const ObjectKind = enum { table, index, view, trigger };

pub const Alter = struct {
    table: []const u8,
    action: union(enum) {
        rename_table: []const u8,
        rename_column: struct { from: []const u8, to: []const u8 },
        add_column: struct { definition: ColumnDef, text: []const u8, has_key: bool, checks: usize },
        drop_column: []const u8,
        drop_constraint: []const u8,
        drop_not_null: []const u8,
        /// text は NOT NULL と、それに続く ON CONFLICT 句
        set_not_null: struct { column: []const u8, text: []const u8 },
        /// text は書かれたままの制約、condition は CHECK の括弧の中
        add_check: struct { name: ?[]const u8, text: []const u8, condition: []const u8 },
    },
};

pub const Statement = union(enum) {
    empty,
    select: *Select,
    insert: Insert,
    update: Update,
    delete: Delete,
    create_table: CreateTable,
    create_index: CreateIndex,
    create_view: CreateView,
    create_trigger: CreateTrigger,
    drop: struct { kind: ObjectKind, name: []const u8, if_exists: bool },
    alter: Alter,
    begin: enum { deferred, immediate },
    commit,
    rollback: ?[]const u8,
    savepoint: []const u8,
    release: []const u8,
    pragma: struct { name: []const u8, argument: ?[]const u8 },
    vacuum,
    /// 対象の名前。null なら全体
    reindex: ?[]const u8,
    analyze: ?[]const u8,
    /// EXPLAIN QUERY PLAN の対象の文
    explain: *Statement,
};
