const database = @import("database.zig");

pub const Database = database.Database;
pub const Statement = database.Statement;
pub const Value = database.Value;
pub const Error = database.Error;
/// 読み込んだスキーマ。Database.schema の型
pub const schema = @import("schema.zig");
pub const formatNumber = @import("value.zig").formatNumber;
pub const toInt = @import("value.zig").toInt;
pub const toReal = @import("value.zig").toReal;
/// ファイルのない WASM（freestanding）向けのビルドか
pub const is_wasm = @import("os.zig").is_wasm;
pub const statementEnd = @import("tokenizer.zig").statementEnd;
/// build.zig.zon の .version
pub const version: [:0]const u8 = @import("build_options").version ++ "";

test {
    _ = @import("value.zig");
    _ = @import("record.zig");
    _ = @import("storage_test.zig");
    _ = @import("sql_test.zig");
}
