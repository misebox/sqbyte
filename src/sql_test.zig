const std = @import("std");
const database = @import("database.zig");
const Database = database.Database;
const testing = std.testing;

/// 結果の行を、列は `|`、行は改行で区切った文字列にする
fn render(db: *Database, sql: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    var rest = sql;
    while (rest.len > 0) {
        const statement = db.prepare(rest) catch |err| {
            try writer.print("error: {s}", .{db.errorMessage(err)});
            return output.toOwnedSlice();
        };
        defer statement.deinit();
        rest = statement.tail;
        while (statement.step() catch |err| {
            try writer.print("error: {s}", .{db.errorMessage(err)});
            return output.toOwnedSlice();
        }) {
            if (writer.end > 0) try writer.writeByte('\n');
            for (0..statement.columnCount()) |i| {
                if (i > 0) try writer.writeByte('|');
                switch (statement.column(i)) {
                    .null => try writer.writeAll("NULL"),
                    .int => |int| try writer.print("{d}", .{int}),
                    .real => |real| try writer.print("{d}", .{real}),
                    .text, .blob => |bytes| try writer.writeAll(bytes),
                }
            }
        }
    }
    return output.toOwnedSlice();
}

fn expectSql(db: *Database, sql: []const u8, expected: []const u8) !void {
    const actual = try render(db, sql);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "作成・追加・検索・更新・削除" {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try expectSql(db,
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, score REAL);
        \\INSERT INTO t(name, score) VALUES('a', 1.5), ('b', 2), ('c', NULL);
        \\SELECT * FROM t;
    , "1|a|1.5\n2|b|2\n3|c|NULL");
    try expectSql(db, "UPDATE t SET score = score * 2 WHERE id < 3; SELECT score FROM t ORDER BY id DESC", "NULL\n4\n3");
    try expectSql(db, "DELETE FROM t WHERE name = 'b'; SELECT count(*), sum(score) FROM t", "2|3");
    try expectSql(db, "PRAGMA integrity_check", "ok");
}

test "解析の失敗は、SQL の中の位置を残す" {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    const cases = [_]struct { sql: []const u8, offset: ?usize }{
        .{ .sql = "SELECT 1 FROM WHERE", .offset = 14 },
        .{ .sql = "  SELECT (1", .offset = 11 },
        .{ .sql = "SELECT 'a' || x'zz'", .offset = 14 },
        .{ .sql = "SELECT nope", .offset = null },
    };
    for (cases) |case| {
        try testing.expectError(error.Sql, db.prepare(case.sql));
        try testing.expectEqual(case.offset, db.error_offset);
    }
    const statement = try db.prepare("SELECT 1");
    statement.deinit();
    try testing.expectEqual(null, db.error_offset);
}

/// 新しいメモリ上の DB で SQL を実行する
fn expectFresh(sql: []const u8, expected: []const u8) !void {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try expectSql(db, sql, expected);
}

test "結合" {
    const setup =
        \\CREATE TABLE a(x INTEGER PRIMARY KEY, n); INSERT INTO a VALUES(1, 'p'), (2, 'q'), (3, NULL);
        \\CREATE TABLE b(y, n); INSERT INTO b VALUES(1, 'p'), (1, 'r'), (9, 'q');
    ;
    try expectFresh(setup ++ "SELECT x, b.n FROM a JOIN b ON y = x ORDER BY b.n", "1|p\n1|r");
    try expectFresh(setup ++ "SELECT x, y FROM a LEFT JOIN b ON y = x AND b.n = 'r' ORDER BY x", "1|1\n2|NULL\n3|NULL");
    try expectFresh(setup ++ "SELECT n, x, y FROM a NATURAL JOIN b ORDER BY n", "p|1|1\nq|2|9");
    try expectFresh(setup ++ "SELECT count(*) FROM a, b, a AS c WHERE c.x = a.x AND b.y = c.x", "2");
    try expectFresh(setup ++ "SELECT n, x, y FROM a FULL JOIN b USING(n) ORDER BY n, x", "NULL|3|NULL\np|1|1\nq|2|9\nr|NULL|1");
    try expectFresh(setup ++ "SELECT x, y, b.n FROM a RIGHT JOIN b ON y = x WHERE y > 1 OR b.n = 'r' ORDER BY y", "1|1|r\nNULL|9|q");
    try expectFresh(setup ++ "CREATE INDEX i ON b(y); SELECT a.x, y, c.x FROM a FULL JOIN b ON y = a.x RIGHT JOIN a c ON c.x = y + 1 ORDER BY c.x", "NULL|NULL|1\n1|1|2\n1|1|2\nNULL|NULL|3");
    try expectFresh(setup ++ "CREATE INDEX i ON b(y); SELECT x, b.n FROM a JOIN b ON x = y WHERE x < 3 AND y > 0 ORDER BY b.n", "1|p\n1|r");
    try expectFresh(setup ++ "SELECT c.x, b.n FROM a c LEFT JOIN (a JOIN b ON y = x) ON a.x = c.x ORDER BY c.x, b.n", "1|p\n1|r\n2|NULL\n3|NULL");
}

test "集約と並べ替え" {
    const setup = "CREATE TABLE t(g, v); INSERT INTO t VALUES('a', 1), ('a', 3), ('b', NULL), ('b', 5), ('c', 'x');";
    try expectFresh(setup ++ "SELECT g, count(v), sum(v), avg(v), max(v) FROM t GROUP BY g ORDER BY g", "a|2|4|2|3\nb|1|5|5|5\nc|1|0|0|x");
    try expectFresh(setup ++ "SELECT g FROM t GROUP BY g HAVING count(v) > 1", "a");
    try expectFresh("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 999) SELECT abs(random()) % 3 AS r FROM n GROUP BY r HAVING r > 0", "1\n2");
    try expectFresh(setup ++ "SELECT group_concat(v, '-'), count(DISTINCT g) FROM t WHERE v > 0", "1-3-5-x|3");
    try expectFresh(setup ++ "SELECT DISTINCT g FROM t ORDER BY g DESC LIMIT 1 OFFSET 1", "b");
    try expectFresh(setup ++ "SELECT v FROM t ORDER BY v DESC NULLS FIRST LIMIT 3", "NULL\nx\n5");
}

test "副問い合わせ・複合 SELECT・CTE" {
    const setup = "CREATE TABLE t(a, b); INSERT INTO t VALUES(1, 10), (2, 20), (3, 30);";
    try expectFresh(setup ++ "SELECT a, (SELECT sum(b) FROM t AS i WHERE i.a <= t.a) FROM t", "1|10\n2|30\n3|60");
    try expectFresh(setup ++ "SELECT a FROM t WHERE (a, b) IN (SELECT a, b FROM t WHERE b > 10) AND EXISTS(SELECT 1)", "2\n3");
    try expectFresh(setup ++ "SELECT 4 NOT IN (SELECT a FROM t UNION ALL SELECT NULL)", "NULL");
    // 相関副問い合わせが読む表を、同じ文が書き換える
    try expectFresh(
        \\CREATE TABLE k(id INTEGER PRIMARY KEY, a); CREATE INDEX ka ON k(a);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500) INSERT INTO k SELECT i, i % 7 FROM n;
        \\DELETE FROM k WHERE EXISTS (SELECT 1 FROM k y WHERE y.id = k.id + 1 AND y.a > 3);
        \\UPDATE k SET a = (SELECT count(*) FROM k y WHERE y.a = k.a);
        \\SELECT count(*), sum(a) FROM k; PRAGMA integrity_check;
    , "287|10399\nok");
    try expectFresh("SELECT 2 UNION SELECT 1 UNION SELECT 2 ORDER BY 1; SELECT 1 INTERSECT SELECT 2; SELECT 1 EXCEPT SELECT 2", "1\n2\n1");
    try expectFresh(
        \\WITH RECURSIVE f(n, x, y) AS (SELECT 1, 0, 1 UNION ALL SELECT n + 1, y, x + y FROM f WHERE n < 50)
        \\SELECT max(x) FROM f
    , "7778742049");
}

test "式と型変換" {
    try expectFresh("SELECT 7 / 2, 7 % -3, 7.0 / 2, 1 / 0, '3' + 4, typeof(9223372036854775807 + 1)", "3|1|3.5|NULL|7|real");
    try expectFresh("SELECT NULL AND 0, NULL OR 1, NULL IS NULL, 2 IS TRUE, 'a' || 1 || NULL", "0|1|1|1|NULL");
    try expectFresh("SELECT 'ABC' LIKE 'a_c', 'abc' GLOB 'a[a-c]*', '50%' LIKE '50\\%' ESCAPE '\\', CASE 2 WHEN 1 THEN 'x' ELSE 'y' END", "1|1|1|y");
    try expectFresh("SELECT substr('héllo', -4, 2), instr('abc', 'c'), round(2.567, 2), typeof(x'00'), printf('%05.1f|%s', 3.14159, 'z')", "él|3|2.57|blob|003.1|z");
    try expectFresh("SELECT date('2024-01-31', '+1 month'), strftime('%Y-%j', '2024-12-31'), unixepoch('1970-01-02')", "2024-03-02|2024-366|86400");
    try expectFresh("CREATE TABLE t(i INT, r REAL, s TEXT, n); INSERT INTO t VALUES('12', 3, 4, 5.0); SELECT typeof(i), typeof(r), typeof(s), typeof(n), i = '12' FROM t", "integer|real|text|real|1");
    // STRICT 表の ANY 列は値を変えない。STRICT でない表の ANY は NUMERIC
    const strict_any = "CREATE TABLE s(a ANY, b ANY DEFAULT '7') STRICT; INSERT INTO s(a) VALUES('1'), (' 2 '); INSERT INTO s(a) SELECT '-0.0';";
    try expectFresh(strict_any ++ "UPDATE s SET a = '1.0' WHERE a = '1'; SELECT typeof(a), a, typeof(b), a = 1 FROM s", "text|1.0|text|0\ntext| 2 |text|0\ntext|-0.0|text|0");
    try expectFresh("CREATE TABLE n(a ANY); INSERT INTO n VALUES('1.0'), (' 2 '); SELECT typeof(a), a FROM n", "integer|1\ninteger|2");
}

test "ウィンドウ関数" {
    const setup = "CREATE TABLE t(id INTEGER PRIMARY KEY, g, v); INSERT INTO t VALUES(1,'a',10),(2,'a',20),(3,'a',20),(4,'b',5),(5,'b',NULL);";
    try expectFresh(setup ++ "SELECT id, row_number() OVER w, rank() OVER w, dense_rank() OVER w, percent_rank() OVER w, cume_dist() OVER w, ntile(2) OVER w FROM t WHERE g = 'a' WINDOW w AS (ORDER BY v)", "1|1|1|1|0|0.3333333333333333|1\n2|2|2|2|0.5|1|1\n3|3|2|2|0.5|1|2");
    try expectFresh(setup ++ "SELECT id, lag(v) OVER w, lead(id, 2, 'z') OVER w, first_value(id) OVER w, last_value(id) OVER w, nth_value(id, 2) OVER w FROM t WINDOW w AS (PARTITION BY g ORDER BY id)", "1|NULL|3|1|1|NULL\n2|10|z|1|2|2\n3|20|z|1|3|2\n4|NULL|z|4|4|NULL\n5|5|z|4|5|5");
    // 範囲の始まりが動く場合と動かない場合
    try expectFresh(setup ++
        \\SELECT id, sum(v) OVER (ORDER BY v), sum(v) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING), max(v) OVER (ORDER BY id ROWS 1 PRECEDING),
        \\  count(*) OVER (ORDER BY v RANGE BETWEEN 5 PRECEDING AND 10 FOLLOWING), group_concat(id, '') OVER (ORDER BY id GROUPS BETWEEN CURRENT ROW AND 2 FOLLOWING EXCLUDE CURRENT ROW)
        \\FROM t ORDER BY id;
    , "1|15|30|10|4|23\n2|55|50|20|2|34\n3|55|45|20|2|45\n4|5|25|20|2|5\n5|NULL|5|5|1|NULL");
    try expectFresh(setup ++ "SELECT g, sum(v), sum(sum(v)) OVER (ORDER BY g) + 1 AS s FROM t GROUP BY g HAVING count(*) > 1 ORDER BY s DESC", "b|5|56\na|50|51");
    try expectFresh(setup ++ "SELECT sum(v) FILTER (WHERE id > 1) OVER (w ORDER BY id) FROM t WINDOW w AS (PARTITION BY g)", "NULL\n20\n40\n5\n5");
    try expectFresh(setup ++ "SELECT id FROM t WHERE row_number() OVER () = 1", "error: misuse of window function row_number()");
    try expectFresh(setup ++ "SELECT sum(v) OVER (ROWS -1 PRECEDING) FROM t", "error: frame starting offset must be a non-negative integer");
}

test "JSON" {
    if (!@import("build_options").json) return error.SkipZigTest;
    try expectFresh(
        \\SELECT json(' {"a" : [1, 2.50, "\u00e9"]} '), json_valid('[1,]'), json_type('{"a":[]}', '$.a'), json_array_length('[1,[2]]');
        \\SELECT json_extract('{"a":[1,{"b c":"x\n"}]}', '$.a[#-1]."b c"') || '.', '{"a":{"b":1}}' -> 'a', '[5,6]' ->> -1, '{}' -> 'a';
        \\SELECT json_set('{"a":1}', '$.a', 'x', '$.b.c[0]', json('[]')), json_insert('[1]', '$[0]', 2, '$[#]', 3), json_remove('[1,2,3]', '$[2]', '$[0]');
        \\SELECT json_patch('{"a":1,"b":{"c":2}}', '{"a":null,"b":{"d":3}}'), json_array(1, NULL, 'q"', json_extract('{"a":[1]}', '$.a'), '[1]');
    ,
        \\{"a":[1,2.50,"\u00e9"]}|0|array|2
        \\x
        \\.|{"b":1}|6|NULL
        \\{"a":"x","b":{"c":[[]]}}|[1,3]|[2]
        \\{"b":{"c":2,"d":3}}|[1,null,"q\"",[1],"[1]"]
    );
    const setup = \\CREATE TABLE t(id, j); INSERT INTO t VALUES(1, '{"tags":["x",["y"]]}'), (2, '{}');
    ;
    try expectFresh(setup ++ "SELECT t.id, key, value, type FROM t LEFT JOIN json_each(j, '$.tags') ORDER BY t.id, key", "1|0|x|text\n1|1|[\"y\"]|array\n2|NULL|NULL|NULL");
    try expectFresh(setup ++ "SELECT fullkey, atom FROM t, json_tree(j) WHERE atom NOT NULL", "$.tags[0]|x\n$.tags[1][0]|y");
    try expectFresh(setup ++ "SELECT json_group_object(id, (SELECT json_group_array(value) FROM json_each(j, '$.tags'))) FROM t", "{\"1\":[\"x\",[\"y\"]],\"2\":[]}");
    try expectFresh("SELECT json_set('{}', 'a', 1)", "error: bad JSON path: 'a'");
}

test "JSON5 の入力" {
    if (!@import("build_options").json) return error.SkipZigTest;
    try expectFresh(
        \\SELECT json('{a:1, $b_2 : ''x"\''y'', /* c */ "d":[+1,.5,-2.,0x1F,-Infinity,NaN,], // e
        \\}'), json('"\x41\v\0' || char(92, 10) || 'z"');
        \\SELECT json_valid('{a:1}'), json_valid('{a:1}', 2), json_valid('{a:1,,}', 2), '{a:0xff}' ->> 'a', json_set('{a:1}', '$.a', 2);
    ,
        \\{"a":1,"$b_2":"x\"'y","d":[1,0.5,-2.0,31,-9e999,null]}|"\u0041\u000b\u0000z"
        \\0|1|0|255|{"a":2}
    );
    for ([_][]const u8{ "[,]", "[1,,]", "{1:2}", "01", "+", ".", "0x", "[1 /* ]", "''x", "{a b:1}" }) |text| {
        const sql = try std.fmt.allocPrint(std.testing.allocator, "SELECT json('{s}')", .{text});
        defer std.testing.allocator.free(sql);
        try expectFresh(sql, "error: malformed JSON");
    }
}

test "制約と UPSERT" {
    const setup = "CREATE TABLE t(id INTEGER PRIMARY KEY, k TEXT UNIQUE COLLATE NOCASE, n INT NOT NULL DEFAULT 7 CHECK(n > 0)); INSERT INTO t(k) VALUES('a');";
    try expectFresh(setup ++ "INSERT INTO t(k) VALUES('b'), ('A')", "error: UNIQUE constraint failed: t.k");
    try expectFresh(setup ++ "INSERT INTO t(k, n) VALUES('b', NULL)", "error: NOT NULL constraint failed: t.n");
    try expectFresh(setup ++ "INSERT INTO t(k, n) VALUES('b', 0)", "error: CHECK constraint failed: n > 0");
    try expectFresh(setup ++ "INSERT OR REPLACE INTO t(k, n) VALUES('A', 1); INSERT OR IGNORE INTO t(k) VALUES('a'); SELECT * FROM t", "2|A|1");
    try expectFresh(setup ++ "INSERT INTO t(k, n) VALUES('A', 5) ON CONFLICT(k) DO UPDATE SET n = n + excluded.n RETURNING id, n", "1|12");
    try expectFresh(setup ++ "CREATE UNIQUE INDEX p ON t(n) WHERE id > 1; INSERT INTO t(n) VALUES(7); INSERT INTO t(n) VALUES(7)", "error: UNIQUE constraint failed: t.n");
}

test "rowid の別名がある表の INSERT は、rowid の名前の列にも値を入れる" {
    const setup = "CREATE TABLE k(id INTEGER PRIMARY KEY, v);";
    try expectFresh(setup ++ "INSERT INTO k(rowid, v) VALUES(5, 1); INSERT INTO k(oid, v) SELECT '6', 2; SELECT id, rowid, v FROM k", "5|5|1\n6|6|2");
    try expectFresh(setup ++ "INSERT INTO k(rowid, v) VALUES('x', 1)", "error: datatype mismatch");
    // 両方を書いたら、後に書いたほうを使う
    try expectFresh(setup ++ "INSERT INTO k(id, _rowid_, v) VALUES(1, 2, 0), (NULL, 3, 0); INSERT INTO k(rowid, id, v) VALUES(8, 9, 0); SELECT id FROM k", "2\n3\n9");
    try expectFresh(setup ++ "INSERT INTO k VALUES(5, 1); INSERT INTO k(rowid, v) VALUES(5, 2) ON CONFLICT DO UPDATE SET v = excluded.rowid * 10 + excluded.v; SELECT * FROM k", "5|52");
}

test "ビュー・トリガー・外部キー" {
    try expectFresh(
        \\CREATE TABLE t(a); CREATE TABLE log(text); CREATE VIEW v AS SELECT a * 2 AS d FROM t;
        \\CREATE TRIGGER added AFTER INSERT ON t WHEN new.a > 1 BEGIN INSERT INTO log VALUES('+' || new.a); END;
        \\CREATE TRIGGER through INSTEAD OF INSERT ON v BEGIN INSERT INTO t VALUES(new.d / 2); END;
        \\INSERT INTO t VALUES(1), (2); INSERT INTO v VALUES(10); SELECT sum(d) FROM v; SELECT * FROM log;
    , "16\n+2\n+5");
    const setup =
        \\CREATE TABLE p(id INTEGER PRIMARY KEY); INSERT INTO p VALUES(1), (2);
        \\CREATE TABLE c(p REFERENCES p ON DELETE CASCADE ON UPDATE SET NULL); INSERT INTO c VALUES(1), (2);
    ;
    try expectFresh(setup ++ "DELETE FROM p WHERE id = 1; UPDATE p SET id = 5; SELECT * FROM c", "NULL");
    try expectFresh(setup ++ "INSERT INTO c VALUES(9)", "error: FOREIGN KEY constraint failed");
    try expectFresh(setup ++ "PRAGMA foreign_keys = OFF; INSERT INTO c VALUES(9); PRAGMA foreign_key_check", "c|3|p|0");
    try expectFresh(setup ++ "CREATE TRIGGER r AFTER DELETE ON p BEGIN SELECT RAISE(ABORT, 'fired'); END; DROP TABLE p; SELECT count(*) FROM c", "0");
    try expectFresh(setup ++ "ALTER TABLE c ADD COLUMN q REFERENCES p DEFAULT 9", "error: Cannot add a REFERENCES column with non-NULL default value");
}

test "ALTER TABLE と AUTOINCREMENT" {
    try expectFresh(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY AUTOINCREMENT, a, b); CREATE INDEX i ON t(a);
        \\INSERT INTO t(a) VALUES('x'), ('y'); DELETE FROM t WHERE id = 2; INSERT INTO t(a) VALUES('z');
        \\ALTER TABLE t ADD COLUMN c DEFAULT 4; ALTER TABLE t RENAME COLUMN a TO w; ALTER TABLE t DROP COLUMN b; ALTER TABLE t RENAME TO u;
        \\SELECT * FROM u WHERE w > 'x'; SELECT sql FROM sqlite_master WHERE name = 'i'; PRAGMA integrity_check;
    , "3|z|4\nCREATE INDEX i ON \"u\"(w)\nok");
}

test "列の名前変更はビューとトリガーの本体を書き換える" {
    const setup = "CREATE TABLE t(a, b); CREATE TABLE u(a, x); CREATE VIEW v AS SELECT t.\"a\", u.a AS ua FROM t, u WHERE t.a = u.a ORDER BY t.a;" ++
        "CREATE TRIGGER r AFTER UPDATE OF a ON t WHEN new.a > old.a BEGIN UPDATE u SET a = new.a WHERE a = old.a; INSERT INTO t(a) SELECT a FROM u; END;";
    try expectFresh(setup ++ "ALTER TABLE t RENAME a TO z; SELECT sql FROM sqlite_schema WHERE name IN ('v', 'r') ORDER BY name",
        \\CREATE TRIGGER r AFTER UPDATE OF z ON t WHEN new.z > old.z BEGIN UPDATE u SET a = new.z WHERE a = old.z; INSERT INTO t(z) SELECT a FROM u; END
        \\CREATE VIEW v AS SELECT t."z", u.a AS ua FROM t, u WHERE t.z = u.a ORDER BY t.z
    );
    try expectFresh(setup ++ "CREATE VIEW w AS SELECT * FROM t JOIN u USING(a); ALTER TABLE t RENAME a TO z", "error: cannot rename a because it appears in a USING clause of VIEW w");
    try expectFresh(setup ++ "CREATE VIEW w AS SELECT a FROM (SELECT a FROM t); ALTER TABLE t RENAME a TO z", "error: error in view w after rename: no such column: a");
}

test "BEFORE トリガーが対象の行を変えても、インデックスが合う" {
    const setup = "CREATE TABLE t(a INTEGER PRIMARY KEY, f, d); CREATE INDEX ti ON t(d); INSERT INTO t VALUES(1, 2, 3);";
    try expectFresh(setup ++ "CREATE TRIGGER r BEFORE DELETE ON t BEGIN UPDATE t SET d = d + 10 WHERE a = old.a; END;" ++
        "DELETE FROM t RETURNING d; SELECT count(*) FROM t WHERE d > 0; PRAGMA integrity_check", "3\n0\nok");
    try expectFresh(setup ++ "CREATE TRIGGER r BEFORE UPDATE ON t BEGIN UPDATE t SET d = d + 100, f = 'y' WHERE a = old.a; END;" ++
        "UPDATE t SET f = 'z'; UPDATE t SET d = 7; SELECT * FROM t WHERE d = 7; PRAGMA integrity_check", "1|y|7\nok");
}

test "ALTER TABLE で制約を追加・削除する" {
    const setup = "PRAGMA foreign_keys = OFF; CREATE TABLE t(a, b CONSTRAINT c1 CHECK(b > 0) NOT NULL, c CONSTRAINT u UNIQUE, CONSTRAINT f FOREIGN KEY(a) REFERENCES p(x)); INSERT INTO t VALUES(1, 2, NULL);";
    try expectFresh(setup ++ "ALTER TABLE t DROP CONSTRAINT c1; ALTER TABLE t DROP CONSTRAINT f; ALTER TABLE t ALTER b DROP NOT NULL; SELECT sql FROM sqlite_schema WHERE name = 't'", "CREATE TABLE t(a, b, c CONSTRAINT u UNIQUE)");
    const added = "ALTER TABLE t ADD CONSTRAINT c2 CHECK (a < 5); ALTER TABLE t ALTER COLUMN a SET NOT NULL ON CONFLICT IGNORE;";
    try expectFresh(setup ++ added ++ "SELECT sql FROM sqlite_schema WHERE name = 't'", "CREATE TABLE t(a NOT NULL ON CONFLICT IGNORE, b CONSTRAINT c1 CHECK(b > 0) NOT NULL, c CONSTRAINT u UNIQUE, CONSTRAINT f FOREIGN KEY(a) REFERENCES p(x), CONSTRAINT c2 CHECK (a < 5))");
    try expectFresh(setup ++ added ++ "INSERT INTO t VALUES(NULL, 1, 1); INSERT INTO t VALUES(9, 1, 1)", "error: CHECK constraint failed: c2");
    try expectFresh(setup ++ "ALTER TABLE t DROP CONSTRAINT u", "error: constraint may not be dropped: u");
    try expectFresh(setup ++ "ALTER TABLE t DROP CONSTRAINT nosuch", "error: no such constraint: nosuch");
    try expectFresh(setup ++ "ALTER TABLE t ADD CONSTRAINT c1 CHECK (a > 0)", "error: constraint c1 already exists");
    try expectFresh(setup ++ "ALTER TABLE t ADD CHECK (a > 1)", "error: constraint failed");
    try expectFresh(setup ++ "ALTER TABLE t ALTER c SET NOT NULL", "error: constraint failed");
}

test "recursive_triggers で再帰と、REPLACE の DELETE トリガーが動く" {
    const counter = "CREATE TABLE n(x); CREATE TRIGGER nt AFTER INSERT ON n WHEN new.x > 0 BEGIN INSERT INTO n VALUES(new.x - 1); END;";
    try expectFresh(counter ++ "INSERT INTO n VALUES(5); SELECT count(*) FROM n", "2");
    try expectFresh("PRAGMA recursive_triggers = ON;" ++ counter ++ "INSERT INTO n VALUES(5); SELECT count(*) FROM n", "6");
    const replaced = "CREATE TABLE r(a INTEGER PRIMARY KEY, b UNIQUE); CREATE TABLE log(m); CREATE TRIGGER rd AFTER DELETE ON r BEGIN INSERT INTO log VALUES(old.a); END;" ++
        "INSERT INTO r VALUES(1, 'x'), (2, 'y'); REPLACE INTO r VALUES(1, 'y'); SELECT changes(), count(*) FROM r, log";
    try expectFresh(replaced, "1|0");
    try expectFresh("PRAGMA recursive_triggers = ON;" ++ replaced, "1|2");
    try expectFresh("PRAGMA recursive_triggers = ON; CREATE TABLE t(a INTEGER PRIMARY KEY, b UNIQUE); CREATE TRIGGER td AFTER DELETE ON t BEGIN INSERT INTO t VALUES(old.a, 'kept'); END;" ++
        "INSERT INTO t VALUES(1, 'x'); REPLACE INTO t VALUES(1, 'new')", "error: UNIQUE constraint failed: t.a");
    const touching = "PRAGMA recursive_triggers = ON; CREATE TABLE t(a INTEGER PRIMARY KEY, u UNIQUE, b); CREATE INDEX tb ON t(b); INSERT INTO t VALUES(4, 1, 12), (9, 2, 13);" ++
        "CREATE TRIGGER td DELETE ON t BEGIN UPDATE t SET b = a * 2; END;";
    try expectFresh(touching ++ "UPDATE OR REPLACE t SET a = 4 WHERE a = 9; SELECT * FROM t; PRAGMA integrity_check", "4|2|13\nok");
    try expectFresh(touching ++ "UPDATE OR REPLACE t SET u = 1 WHERE a = 9", "error: constraint failed");
}

test "トリガーの本体では RETURNING と WITH で始まる書き込みを拒否する" {
    const setup = "CREATE TABLE t(a); CREATE TABLE u(a);";
    try expectFresh(setup ++ "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO u VALUES(new.a) RETURNING a; END", "error: cannot use RETURNING in a trigger");
    try expectFresh(setup ++ "CREATE TRIGGER r AFTER INSERT ON t BEGIN DELETE FROM u RETURNING a; END", "error: near \"RETURNING\": syntax error");
    try expectFresh(setup ++ "CREATE TRIGGER r AFTER INSERT ON t BEGIN WITH w AS (SELECT 1) INSERT INTO u SELECT * FROM w; END", "error: near \"INSERT\": syntax error");
    try expectFresh(setup ++ "CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO u WITH w AS (SELECT new.a) SELECT * FROM w; END; INSERT INTO t VALUES(5); SELECT * FROM u", "5");
}

test "書き込む先の列がないトリガーがあっても ALTER できる" {
    const setup = "CREATE TABLE t(a); CREATE TABLE u(x); CREATE TABLE v(e);" ++
        "CREATE TRIGGER r1 INSERT ON t BEGIN UPDATE u SET nosuch = 1; END; CREATE TRIGGER r2 INSERT ON t BEGIN INSERT INTO u(nosuch) VALUES(1); END;";
    try expectFresh(setup ++ "ALTER TABLE u RENAME TO w; ALTER TABLE v RENAME e TO f; SELECT sql FROM sqlite_schema WHERE name = 'r2'", "CREATE TRIGGER r2 INSERT ON t BEGIN INSERT INTO \"w\"(nosuch) VALUES(1); END");
    try expectFresh(setup ++ "CREATE TRIGGER r3 INSERT ON t BEGIN UPDATE u SET x = nosuch; END; ALTER TABLE v RENAME TO w", "error: error in trigger r3: no such column: nosuch");
}

test "エラーの文言を SQLite に合わせる" {
    const dated = "CREATE TABLE d(x, y CHECK(date(x) > '2000'));";
    try expectFresh(dated ++ "INSERT INTO d VALUES('now', 1)", "error: non-deterministic use of date() in a CHECK constraint");
    try expectFresh(dated ++ "INSERT INTO d VALUES('2017-07-20', 1); CREATE INDEX di ON d(datetime(x, 'localtime'))","error: non-deterministic use of datetime() in an index");
    try expectFresh("CREATE TABLE g(x, y AS (date(x))); INSERT INTO g VALUES('now')", "error: non-deterministic use of date() in a generated column");
    const strict = "CREATE TABLE s(a TEXT, b INT) STRICT; INSERT INTO s VALUES('x', 1);";
    try expectFresh(strict ++ "ALTER TABLE s ADD COLUMN e INT DEFAULT 'abc'", "error: type mismatch on DEFAULT");
    try expectFresh(strict ++ "ALTER TABLE s ADD COLUMN g INT AS (a)", "error: constraint failed");
    try expectFresh(strict ++ "ALTER TABLE s ADD COLUMN c INT CHECK(c IS NOT NULL)", "error: CHECK constraint failed");
    try expectFresh(strict ++ "ALTER TABLE s ADD COLUMN n INT NOT NULL AS (nullif(b, 1))", "error: NOT NULL constraint failed");
    try expectFresh("CREATE TABLE p(a, b); SELECT count(*) FROM p WHERE count(*) > 0", "error: misuse of aggregate: count()");
    try expectFresh("CREATE TABLE p(a, b); SELECT a FROM p ORDER BY max(max(a))", "error: misuse of aggregate function max()");
    try expectFresh("SELECT * FROM Main.nosuch", "error: no such table: Main.nosuch");
    try expectFresh("DROP INDEX main.nosuch", "error: no such index: main.nosuch");
    // main 以外のスキーマには何もない
    const outside = "CREATE TABLE p(a); INSERT INTO p VALUES(1);";
    try expectFresh(outside ++ "SELECT * FROM temp.p", "error: no such table: temp.p");
    try expectFresh(outside ++ "DROP TABLE xx.p", "error: no such table: xx.p");
    try expectFresh(outside ++ "DROP TABLE IF EXISTS temp.p; SELECT main.p.a FROM main.p", "1");
    try expectFresh(outside ++ "SELECT temp.p.a FROM p", "error: no such column: temp.p.a");
    try expectFresh(outside ++ "CREATE TABLE xx.q(a)", "error: unknown database xx");
    try expectFresh(outside ++ "CREATE VIEW v AS SELECT * FROM temp.p", "error: view v cannot reference objects in database temp");
    try expectFresh(outside ++ "ANALYZE main.nosuch", "error: no such table: main.nosuch");
    try expectFresh(outside ++ "REINDEX nosuch", "error: unable to identify the object to be reindexed");
    try expectFresh(outside ++ "REINDEX p; REINDEX nocase; ANALYZE main; SELECT a FROM p", "1");
    // 起動しないトリガーの本体のエラーも、入れ子のトリガーを含めて知らせる
    const fired = "CREATE TABLE p(a); CREATE TABLE q(a); CREATE TRIGGER t1 AFTER DELETE ON p BEGIN INSERT INTO q VALUES(1); END;" ++
        "CREATE TRIGGER t2 AFTER INSERT ON q BEGIN DELETE FROM nosuch; END;";
    try expectFresh(fired ++ "DELETE FROM p", "error: no such table: main.nosuch");
    try expectFresh(fired ++ "CREATE TRIGGER t3 AFTER INSERT ON p BEGIN DELETE FROM main.q; END",
        "error: qualified table names are not allowed on INSERT, UPDATE, and DELETE statements within triggers");
    try expectFresh("CREATE TABLE p(a, b); SELECT a FROM p AS t ON b USING(a)", "error: near \"USING\": syntax error");
    try expectFresh("SELECT 1_.4", "error: unrecognized token: \"1_.4\"");
    try expectFresh("WITH i(x) AS (SELECT 1, 2 UNION ALL SELECT 1) SELECT * FROM i", "error: table i has 2 values for 1 columns");
}

test "同じイベントのトリガーは、後から作ったものから実行する" {
    try expectFresh("CREATE TABLE t(a); CREATE TABLE log(x);" ++
        "CREATE TRIGGER a1 AFTER INSERT ON t BEGIN INSERT INTO log VALUES('a1'); END;" ++
        "CREATE TRIGGER b1 BEFORE INSERT ON t BEGIN INSERT INTO log VALUES('b1'); END;" ++
        "CREATE TRIGGER a2 AFTER INSERT ON t BEGIN INSERT INTO log VALUES('a2'); END;" ++
        "INSERT INTO t VALUES(1); SELECT group_concat(x, ' ') FROM (SELECT x FROM log ORDER BY rowid)", "b1 a2 a1");
}

test "定義が同じ表の間の INSERT ... SELECT * はレコードを写す" {
    const source = "CREATE TABLE s(a INT, b TEXT DEFAULT 'd', c REAL); INSERT INTO s VALUES('1', 2, 3), (NULL, zeroblob(5000), '4.5'); ALTER TABLE s ADD COLUMN e DEFAULT 'added';";
    const shown = "SELECT rowid, a, typeof(b), length(b), c, e FROM t";
    try expectFresh(source ++ "CREATE TABLE t(a INT, b TEXT DEFAULT 'd', c REAL, e DEFAULT 'added'); INSERT INTO t SELECT * FROM s; INSERT INTO t SELECT * FROM s;" ++
        "SELECT changes(), last_insert_rowid(); " ++ shown ++ " WHERE rowid > 2", "2|4\n3|1|text|1|3|added\n4|NULL|blob|5000|4.5|added");
    // DEFAULT が違えば、列の少ない古いレコードを写せない
    try expectFresh(source ++ "CREATE TABLE t(a INT, b TEXT DEFAULT 'd', c REAL, e DEFAULT 'other'); INSERT INTO t SELECT * FROM s; " ++ shown ++ " WHERE rowid = 1", "1|1|text|1|3|added");
    const keyed = "CREATE TABLE p(id INTEGER PRIMARY KEY, v); INSERT INTO p VALUES(5, 'five'), (-3, 'neg'); CREATE TABLE q(id INTEGER PRIMARY KEY, v);";
    try expectFresh(keyed ++ "INSERT INTO q SELECT * FROM p; SELECT * FROM q", "-3|neg\n5|five");
    try expectFresh(keyed ++ "INSERT INTO q SELECT * FROM p; INSERT INTO q SELECT * FROM p", "error: UNIQUE constraint failed: q.id");
    // 生成列と CHECK の式が同じなら、生成列の分だけ列が多い SELECT * も写す
    const generated = "CREATE TABLE g(id INTEGER PRIMARY KEY, a CHECK(a > 0), b AS (a + 1), c AS ('X' || a) STORED); INSERT INTO g VALUES(1, 10), (2, 20);";
    const same = "CREATE TABLE h(id INTEGER PRIMARY KEY, a CHECK(A>0), b AS (A+1), c AS ('X'||a) STORED); INSERT INTO h VALUES(2, 5);";
    try expectFresh(generated ++ "CREATE TABLE h(id INTEGER PRIMARY KEY, a CHECK(A>0), b AS (A+1), c AS ('X'||a) STORED);" ++
        "INSERT INTO h SELECT * FROM g; SELECT * FROM h", "1|10|11|X10\n2|20|21|X20");
    try expectFresh(generated ++ same ++ "DELETE FROM g WHERE id = 2; INSERT INTO h SELECT * FROM g; SELECT * FROM h", "1|10|11|X10\n2|5|6|X5");
    try expectFresh(generated ++ same ++ "INSERT INTO h SELECT * FROM g", "error: UNIQUE constraint failed: h.id");
    try expectFresh(generated ++ same ++ "INSERT OR REPLACE INTO h SELECT * FROM g", "error: table h has 2 columns but 4 values were supplied");
    try expectFresh(generated ++ "CREATE TABLE h(id INTEGER PRIMARY KEY, a CHECK(a > 0), b AS (a + 1), c AS ('x' || a) STORED);" ++
        "INSERT INTO h SELECT * FROM g", "error: table h has 2 columns but 4 values were supplied");
}

test "WHERE のない UPDATE は、ページが分かれても全ての行を 1 度ずつ書き換える" {
    const setup = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT UNIQUE);" ++
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO t SELECT i * 3, i % 97, 'name' || i FROM n;";
    try expectFresh(setup ++ "UPDATE t SET b = b || hex(zeroblob(id % 700)), a = a + 1; SELECT count(*), sum(a), changes() FROM t; PRAGMA integrity_check", "2000|96950|2000\nok");
    try expectFresh(setup ++ "UPDATE t SET b = 'same'", "error: UNIQUE constraint failed: t.b");
    try expectFresh("CREATE TABLE u(a); INSERT INTO u VALUES(1), (2), (3); UPDATE u SET a = (SELECT max(a) FROM u) + 1; SELECT group_concat(a) FROM u", "4,4,4");
}

test "スキーマを読む PRAGMA を表として読む" {
    const setup = "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT NOT NULL) STRICT; CREATE TABLE u(c); CREATE VIEW v AS SELECT a, b FROM t;";
    try expectFresh(setup ++ "SELECT name, ncol, strict FROM pragma_table_list WHERE schema = 'main' AND name <> 'sqlite_schema' ORDER BY name", "t|2|1\nu|1|0\nv|2|0");
    try expectFresh(setup ++ "SELECT strict FROM pragma_table_list('t'); SELECT count(*) FROM pragma_table_info('nosuch')", "1\n0");
    try expectFresh(setup ++ "SELECT m.name, i.name FROM sqlite_schema AS m, pragma_table_info(m.name) AS i WHERE m.type = 'table' ORDER BY 1, i.cid", "t|a\nt|b\nu|c");
    try expectFresh(setup ++ "SELECT * FROM pragma_page_size", "error: no such table: pragma_page_size");
    try expectFresh(setup ++ "CREATE TABLE pragma_table_list(z); INSERT INTO pragma_table_list VALUES(42); SELECT * FROM pragma_table_list", "42");
}

test "列制約の DEFERRABLE は直前の外部キーに付く" {
    const setup = "PRAGMA foreign_keys = ON; CREATE TABLE p(x PRIMARY KEY); CREATE TABLE c(a REFERENCES p, b NOT NULL DEFERRABLE INITIALLY DEFERRED); CREATE TABLE d(a REFERENCES p DEFERRABLE INITIALLY DEFERRED NOT DEFERRABLE);";
    try expectFresh(setup ++ "BEGIN; INSERT INTO c VALUES(1, 2); SELECT 'deferred'", "deferred");
    try expectFresh(setup ++ "BEGIN; INSERT INTO d VALUES(1)", "error: FOREIGN KEY constraint failed");
    try expectFresh(setup ++ "CREATE TABLE e(a, UNIQUE(a) DEFERRABLE)", "error: near \"DEFERRABLE\": syntax error");
}

test "複合 SELECT は、最初に照合順序を持つ SELECT の照合順序で並べる" {
    const setup = "CREATE TABLE t(a TEXT, n TEXT COLLATE NOCASE); INSERT INTO t VALUES('a','x'),('B','X'),('b','y');";
    try expectFresh(setup ++ "SELECT a||'' FROM t UNION ALL SELECT n FROM t ORDER BY 1", "a\nB\nb\nx\nX\ny");
    try expectFresh(setup ++ "SELECT a FROM t UNION ALL SELECT n FROM t ORDER BY 1", "B\nX\na\nb\nx\ny");
    try expectFresh(setup ++ "SELECT a||'' FROM t UNION SELECT n FROM t", "a\nB\nx\ny");
    try expectFresh(setup ++ "SELECT count(*) FROM (SELECT a||'' AS v FROM t UNION ALL SELECT n FROM t) WHERE v = 'X'", "1");
}

test "UNION ALL だけでない複合 SELECT は、全ての列の順に返す" {
    try expectFresh("SELECT 2 UNION SELECT 3 UNION ALL SELECT 1", "1\n2\n3");
    try expectFresh("SELECT 5 UNION ALL SELECT 2 UNION SELECT 3 UNION ALL SELECT 2 LIMIT 3", "2\n2\n3");
    try expectFresh("SELECT 3 EXCEPT SELECT 2 UNION ALL SELECT 1", "1\n3");
    try expectFresh("SELECT 3 UNION ALL SELECT 2 UNION ALL SELECT 1", "3\n2\n1");
}

test "UPSERT の対象が指す一意制約" {
    const setup = "CREATE TABLE t(x, y TEXT COLLATE NOCASE, z); CREATE UNIQUE INDEX t1 ON t('x' || x); CREATE UNIQUE INDEX t2 ON t(y) WHERE x = 'p'; CREATE UNIQUE INDEX t3 ON t(z, lower(y)); INSERT INTO t VALUES('p', 'one', 10);";
    const mismatch = "error: ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint";
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'two', 11) ON CONFLICT (('X' || x)) DO NOTHING", mismatch);
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'two', 11) ON CONFLICT ('x' || X) DO UPDATE SET z = 20; SELECT z FROM t", "20");
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'ONE', 11) ON CONFLICT (y) DO NOTHING", mismatch);
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'ONE', 11) ON CONFLICT (y) WHERE x = 'p' COLLATE binary DO NOTHING", mismatch);
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'ONE', 11) ON CONFLICT (y COLLATE binary) WHERE x = 'p' DO NOTHING", mismatch);
    try expectFresh(setup ++ "INSERT INTO t VALUES('p', 'ONE', 11) ON CONFLICT (y) WHERE X = 'p' DO UPDATE SET z = 30; SELECT z FROM t", "30");
    try expectFresh(setup ++ "INSERT INTO t VALUES('q', 'ONE', 10) ON CONFLICT (lower(y), z) DO UPDATE SET z = 40; SELECT z FROM t", "40");
    try expectFresh(setup ++ "INSERT INTO t VALUES('q', 'ONE', 10) ON CONFLICT (z, z) DO NOTHING", mismatch);
    try expectFresh(setup ++ "INSERT INTO t VALUES('q', 'ONE', 10) ON CONFLICT (nosuch) DO NOTHING", "error: no such column: nosuch");
    try expectFresh(setup ++ "INSERT INTO t VALUES('q', 'ONE', 10) ON CONFLICT (z, lower(y)) WHERE nosuch = 1 DO NOTHING", "error: no such column: nosuch");
    try expectFresh("CREATE TABLE k(p INTEGER PRIMARY KEY, q UNIQUE, r); INSERT INTO k VALUES(1, 'q', 0); INSERT INTO k VALUES(5, 'q', 0) ON CONFLICT(q) DO UPDATE SET r = rowid + excluded.rowid; SELECT r FROM k", "6");
    try expectFresh("CREATE TABLE excluded(a UNIQUE, c DEFAULT 0); INSERT INTO excluded(a) VALUES(1),(1),(1) ON CONFLICT(a) DO UPDATE SET c = excluded.c + 1; SELECT c FROM excluded", "2");
}

test "CTE の定義の検査" {
    const setup = "CREATE TABLE t(a); INSERT INTO t VALUES(7); CREATE TABLE tree(i, p); INSERT INTO tree VALUES(1,NULL),(2,1),(4,2);";
    try expectFresh(setup ++ "WITH t AS (SELECT a FROM (SELECT * FROM t)) SELECT * FROM t", "error: circular reference: t");
    try expectFresh(setup ++ "WITH u AS (SELECT * FROM v), v AS (SELECT * FROM u) SELECT * FROM v", "error: circular reference: v");
    try expectFresh(setup ++ "WITH t AS (SELECT * FROM main.t) SELECT * FROM t; WITH u AS (SELECT * FROM t), t AS (SELECT 5 AS a) SELECT * FROM u", "7\n5");
    try expectFresh(setup ++ "WITH u(x) AS (VALUES(2) UNION ALL SELECT i FROM tree, u WHERE p = x AND p IN (SELECT x FROM u)) SELECT x FROM u", "error: multiple recursive references: u");
    try expectFresh(setup ++ "WITH u(x) AS (VALUES(2) UNION ALL SELECT i FROM tree, u, u AS u2 WHERE p = u.x) SELECT x FROM u", "error: multiple references to recursive table: u");
    try expectFresh(setup ++ "WITH u(x) AS (VALUES(1) UNION SELECT count(*) FROM u) SELECT * FROM u", "error: recursive aggregate queries not supported");
    try expectFresh(setup ++ "WITH u(x,y) AS (SELECT 1, 2 AS b UNION ALL SELECT x+1, y*2 AS c FROM u WHERE x<5 ORDER BY c DESC LIMIT 3) SELECT * FROM u", "1|2\n2|4\n3|8");
    try expectFresh(setup ++ "WITH u(x) AS (SELECT 1 AS b UNION ALL SELECT x+1 FROM u WHERE x<5 ORDER BY x) SELECT * FROM u", "error: 1st ORDER BY term does not match any column in the result set");
}

test "集約の引数を ORDER BY の順に渡す" {
    const setup = "CREATE TABLE t(g, a, b, c TEXT COLLATE NOCASE); INSERT INTO t VALUES(1,'x',3,'b'),(1,'y',1,'A'),(1,'z',2,'a'),(2,'p',NULL,'C'),(2,'q',5,'c'),(2,'p',4,NULL),(1,'x',0,'B');";
    try expectFresh(setup ++ "SELECT g, group_concat(a ORDER BY b DESC), string_agg(a, '-' ORDER BY b NULLS LAST) FROM t GROUP BY g", "1|x,z,y,x|x-y-z-x\n2|q,p,p|p-q-p");
    try expectFresh(setup ++ "SELECT group_concat(a ORDER BY c, b DESC) FILTER (WHERE g = 1), sum(b ORDER BY a), min(a ORDER BY b) FROM t", "z,y,x,x|15|p");
    try expectFresh(setup ++ "SELECT group_concat(DISTINCT a ORDER BY b), group_concat(DISTINCT c ORDER BY c), count(ORDER BY nosuch) FROM t", "p,y,z,x,q|a,B,c|7");
    try expectFresh(setup ++ "SELECT group_concat(a ORDER BY b) FROM t WHERE 0", "NULL");
    try expectFresh(setup ++ "SELECT min(DISTINCT a ORDER BY a), max(DISTINCT a ORDER BY a) FROM t", "p|z");
    try expectFresh(setup ++ "SELECT abs(b ORDER BY a) FROM t", "error: ORDER BY may not be used with non-aggregate abs()");
    try expectFresh(setup ++ "SELECT group_concat(a ORDER BY b) OVER () FROM t", "error: ORDER BY may not be used with non-aggregate group_concat()");
    try expectFresh(setup ++ "SELECT group_concat(a ORDER BY count(*)) FROM t", "error: misuse of aggregate function count()");
}

test "json_group_array の DISTINCT は JSON にする前の値を比べる" {
    if (!@import("build_options").json) return error.SkipZigTest;
    const setup = "CREATE TABLE n(v); INSERT INTO n VALUES(1),(1.0),('1'),(2),(2.0),(NULL),(1);";
    try expectFresh(setup ++ "SELECT json_group_array(DISTINCT v), json_group_array(DISTINCT v ORDER BY v) FROM n", "[1,\"1\",2,null]|[null,1,2.0,\"1\"]");
}

test "SQLite が拒否する定義と問い合わせ" {
    const setup = "CREATE TABLE t(a, b); CREATE TABLE u(a, c); CREATE INDEX i ON t(a); CREATE VIEW v AS SELECT * FROM t;";
    try expectFresh(setup ++ "WITH q AS (SELECT 1), Q AS (SELECT 2) SELECT * FROM q", "error: duplicate WITH table name: Q");
    try expectFresh(setup ++ "SELECT * FROM t INNER OUTER JOIN u", "error: unknown join type: INNER OUTER");
    try expectFresh(setup ++ "SELECT * FROM t LEFT BOGUS JOIN u", "error: unknown join type: LEFT BOGUS");
    try expectFresh(setup ++ "SELECT * FROM t OUTER JOIN u", "error: unknown join type: OUTER");
    try expectFresh(setup ++ "INSERT INTO t VALUES(1, 2); SELECT count(*) FROM t NATURAL LEFT OUTER JOIN u", "1");
    try expectFresh(setup ++ "SELECT * FROM t INDEXED BY i WHERE a = 1; SELECT * FROM t INDEXED BY j", "error: no such index: j");
    try expectFresh(setup ++ "SELECT * FROM v INDEXED BY i", "error: no such index: i");
    try expectFresh(setup ++ "DELETE FROM t INDEXED BY j", "error: no such index: j");
    try expectFresh(setup ++ "CREATE TABLE c(x, y, FOREIGN KEY(x, y) REFERENCES t(a))", "error: number of columns in foreign key does not match the number of columns in the referenced table");
    try expectFresh(setup ++ "CREATE TABLE c(x REFERENCES t(a, b))", "error: foreign key on x should reference only one column of table t");
    try expectFresh(setup ++ "CREATE TABLE c(x, FOREIGN KEY(z) REFERENCES t(a))", "error: unknown column \"z\" in foreign key definition");
    try expectFresh(setup ++ "CREATE TABLE sqlite_master(x)", "error: object name reserved for internal use: sqlite_master");
    try expectFresh(setup ++ "CREATE INDEX j ON t(b DESC NULLS LAST)", "error: unsupported use of NULLS LAST");
    try expectFresh(setup ++ "CREATE TABLE s(x INT) STRICT; ALTER TABLE s ADD COLUMN y VARCHAR", "error: error in table s after add column: unknown datatype for s.y: \"VARCHAR\"");
    try expectFresh(setup ++ "ALTER TABLE t DROP COLUMN a", "error: error in index i after drop column: no such column: a");
    try expectFresh(setup ++ "CREATE TABLE c(x, y, FOREIGN KEY(y) REFERENCES t(a)); ALTER TABLE c DROP COLUMN y", "error: error in table c after drop column: unknown column \"y\" in foreign key definition");
    try expectFresh(setup ++ "CREATE TABLE c(x, y REFERENCES t(a)); ALTER TABLE c DROP COLUMN y; SELECT sql FROM sqlite_schema WHERE name = 'c'", "CREATE TABLE c(x)");
}

test "表の名前を変えると、ほかの定義の中の参照も変わる" {
    const setup =
        \\CREATE TABLE t(a PRIMARY KEY, b, CHECK(t.a != t.b)); CREATE TABLE c(x REFERENCES t(a)); CREATE TABLE log(n);
        \\CREATE VIEW v AS SELECT t.b, z.a FROM t, main.t AS z WHERE t.a IN (SELECT a FROM t);
        \\CREATE TRIGGER r AFTER INSERT ON t BEGIN INSERT INTO log SELECT count(*) FROM t; UPDATE t SET b = t.b + 1 WHERE a = new.a; END;
        \\ALTER TABLE t RENAME TO "new t";
    ;
    try expectFresh(setup ++ "INSERT INTO \"new t\" VALUES(1, 5); INSERT INTO c VALUES(1); SELECT * FROM v; SELECT n FROM log", "6|1\n1");
    try expectFresh(setup ++ "SELECT sql FROM sqlite_schema WHERE type IN ('table', 'view') AND name <> 'log'",
        \\CREATE TABLE "new t"(a PRIMARY KEY, b, CHECK("new t".a != "new t".b))
        \\CREATE TABLE c(x REFERENCES "new t"(a))
        \\CREATE VIEW v AS SELECT "new t".b, z.a FROM "new t", main."new t" AS z WHERE "new t".a IN (SELECT a FROM "new t")
    );
    // CTE と別名は、同じ名前の表を隠す
    try expectFresh(
        \\CREATE TABLE t(a); CREATE TABLE u(a);
        \\CREATE VIEW v AS WITH t AS (SELECT 1 AS a) SELECT a FROM t; CREATE VIEW w AS SELECT t.a FROM u AS t;
        \\ALTER TABLE t RENAME TO t2; SELECT sql FROM sqlite_schema WHERE type = 'view'
    , "CREATE VIEW v AS WITH t AS (SELECT 1 AS a) SELECT a FROM t\nCREATE VIEW w AS SELECT t.a FROM u AS t");
}

test "トランザクション" {
    const setup = "CREATE TABLE t(a UNIQUE); INSERT INTO t VALUES(1);";
    try expectFresh(setup ++ "BEGIN; INSERT INTO t VALUES(2); ROLLBACK; SELECT count(*) FROM t", "1");
    try expectFresh(setup ++ "BEGIN; INSERT INTO t VALUES(2); SAVEPOINT s; DELETE FROM t; ROLLBACK TO s; INSERT INTO t VALUES(3); COMMIT; SELECT sum(a) FROM t", "6");
}

test "インデックスを使っても使わなくても結果は同じ" {
    const setup =
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, c);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000)
        \\INSERT INTO t SELECT i, i * 7 % 100, 'k' || (i % 13), i FROM n;
    ;
    const queries =
        \\SELECT count(*), sum(id) FROM t WHERE a = 5 AND b > 'k3'; SELECT count(*) FROM t WHERE a BETWEEN 10 AND 20;
        \\SELECT count(*) FROM t WHERE a IN (1, 2, 2, NULL); SELECT id FROM t ORDER BY a DESC, b DESC, id LIMIT 1;
        \\SELECT count(*) FROM t x JOIN t y ON y.a = x.id; UPDATE t SET a = a + 1 WHERE a > 50; SELECT sum(a) FROM t; PRAGMA integrity_check;
    ;
    const expected = "13|19195\n330\n60\n1257\n2970\n149970\nok";
    try expectFresh(setup ++ queries, expected);
    try expectFresh(setup ++ "CREATE INDEX i ON t(a, b DESC);" ++ queries, expected);
}

fn temporaryPath(directory: *testing.TmpDir, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/test.db", .{directory.sub_path});
}

test "ファイルの VACUUM と auto_vacuum" {
    const fill =
        \\CREATE TABLE keep(a UNIQUE, b);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO gone SELECT i, zeroblob(6000) FROM n;
        \\INSERT INTO keep SELECT a, zeroblob(5000) FROM gone WHERE a <= 20;
    ;
    for ([_][]const u8{ "full", "incremental", "none" }) |mode| {
        var directory = testing.tmpDir(.{});
        defer directory.cleanup();
        var buffer: [128]u8 = undefined;
        const path = try temporaryPath(&directory, &buffer);
        {
            const db = try Database.open(testing.allocator, path, .{});
            defer db.close();
            var setup: [64]u8 = undefined;
            try db.exec(try std.fmt.bufPrint(&setup, "PRAGMA auto_vacuum = {s};", .{mode}));
            try db.exec("CREATE TABLE gone(a, b);" ++ fill ++ "DROP TABLE gone;");
            if (!std.mem.eql(u8, mode, "full")) try db.exec("PRAGMA incremental_vacuum;");
            if (std.mem.eql(u8, mode, "none")) try db.exec("VACUUM;");
            try testing.expect(db.pager.page_count < 60);
        }
        const db = try Database.open(testing.allocator, path, .{});
        defer db.close();
        try expectSql(db, "SELECT count(*), sum(length(b)) FROM keep; PRAGMA integrity_check; PRAGMA freelist_count", "20|100000\nok\n0");
    }
}

test "キャッシュに収まらないトランザクションを、途中で書き出しても取り消せる" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try temporaryPath(&directory, &buffer);
    const db = try Database.open(testing.allocator, path, .{});
    defer db.close();
    try db.exec(
        \\PRAGMA cache_size = 10; CREATE TABLE t(id INTEGER PRIMARY KEY, a, b); CREATE INDEX ta ON t(a);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) INSERT INTO t SELECT i, i * 7 % 3001, zeroblob(200) FROM n;
    );
    const before = "3000|4501500|600000";
    const sums = "SELECT count(*), sum(a), sum(length(b)) FROM t;";
    try expectSql(db, "BEGIN; UPDATE t SET a = a + 1, b = zeroblob(300);" ++ sums, "3000|4504500|900000");
    try testing.expect(db.pager.spilled_page_count != 0);
    try expectSql(db, "ROLLBACK;" ++ sums ++ "PRAGMA integrity_check", before ++ "\nok");
    try expectSql(db,
        \\BEGIN; DELETE FROM t WHERE id % 2 = 0; SAVEPOINT s; UPDATE t SET b = zeroblob(500); INSERT INTO t SELECT id + 5000, a, b FROM t;
        \\ROLLBACK TO s; UPDATE t SET a = 1 WHERE id < 100; COMMIT;
    ++ sums ++ "PRAGMA integrity_check", "1500|2231051|300000\nok");
    // セーブポイントの元の内容は、メモリーの上限を超えると一時ファイルに置く
    try testing.expect(db.pager.statement_file != null);
    const reopened = try Database.open(testing.allocator, path, .{});
    defer reopened.close();
    try expectSql(reopened, sums ++ "PRAGMA integrity_check", "1500|2231051|300000\nok");

    // WAL では、途中で書き出したフレームを他の接続が読まない
    try expectSql(db, "PRAGMA journal_mode = wal; BEGIN; UPDATE t SET a = 0, b = zeroblob(400);" ++ sums, "wal\n1500|0|600000");
    try testing.expect(db.pager.spilled_page_count != 0);
    try expectSql(reopened, sums, "1500|2231051|300000");
    try expectSql(db, "ROLLBACK;" ++ sums, "1500|2231051|300000");
    try expectSql(db, "BEGIN; UPDATE t SET a = 2, b = zeroblob(400); COMMIT;" ++ sums, "1500|3000|600000");
    try expectSql(reopened, sums ++ "PRAGMA integrity_check", "1500|3000|600000\nok");

    // 変更したページを全て書き出した後でも、コミットのフレームを書く
    var sum: u32 = 3000;
    var commits_after_full_spill: u32 = 0;
    var limit: u32 = 200;
    while (limit <= 3000) : (limit += 200) {
        var sql_buffer: [128]u8 = undefined;
        var expected_buffer: [64]u8 = undefined;
        sum += limit / 2;
        const expected = try std.fmt.bufPrint(&expected_buffer, "1500|{d}|600000", .{sum});
        try expectSql(db, try std.fmt.bufPrint(&sql_buffer, "BEGIN; UPDATE t SET a = a + 1 WHERE id < {d}; " ++ sums, .{limit}), expected);
        if (db.pager.dirty_pages.items.len == 0 and db.pager.spilled_page_count != 0) commits_after_full_spill += 1;
        try expectSql(db, "COMMIT;" ++ sums, expected);
        try expectSql(reopened, sums, expected);
    }
    try testing.expect(commits_after_full_spill != 0);
    try expectSql(reopened, "PRAGMA integrity_check", "ok");
}

test "メモリーに収まらない並べ替えは、一時ファイルを使っても同じ順になる" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var buffer: [128]u8 = undefined;
    const db = try Database.open(testing.allocator, try temporaryPath(&directory, &buffer), .{});
    defer db.close();
    try db.exec(
        \\PRAGMA cache_size = 10; CREATE TABLE t(a, b);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO t SELECT i * 7 % 13, 'row' || i FROM n;
    );
    // キーが等しい行は、表の順のまま返る
    try expectSql(db,
        \\SELECT sum(id * pos) FROM (SELECT id, row_number() OVER () AS pos FROM (SELECT rowid AS id FROM t ORDER BY a DESC, length(b)));
        \\SELECT b FROM t ORDER BY a, b DESC LIMIT 3 OFFSET 2000;
    , "32065697110\nrow4599\nrow4586\nrow4573");

    // グループがメモリーに収まらないと、新しいキーの行を一時ファイルに出してから集約する
    try db.exec(
        \\CREATE TABLE g(id INTEGER PRIMARY KEY, a, b); CREATE TABLE u(k INTEGER PRIMARY KEY, label);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 6000) INSERT INTO g SELECT i, i * 7 % 2003, 'row' || i FROM n;
        \\INSERT INTO u SELECT id, 'u' || id FROM g WHERE id % 3 = 0 AND id < 2000;
    );
    try expectSql(db,
        \\SELECT count(*), sum(n), sum(length(ids)), sum(first = 'row' || low) FROM (SELECT a, count(*) AS n, group_concat(id) AS ids, b AS first, min(id) AS low FROM g GROUP BY a);
        \\SELECT a, count(*), group_concat(id), max(b), count(u.k), max(u.label) FROM g LEFT JOIN u ON u.k = g.a GROUP BY a ORDER BY a LIMIT 3 OFFSET 1000;
    , "2003|6000|26890|2003\n1000|3|429,2432,4435|row4435|0|NULL\n1001|3|143,2146,4149|row4149|0|NULL\n1002|3|1860,3863,5866|row5866|3|u1002");
    // DISTINCT は現れた順に返す。UNION は、等しい行のうち最も右の SELECT の行を返す
    try expectSql(db,
        \\SELECT sum(x * pos) FROM (SELECT x, row_number() OVER () AS pos FROM (SELECT DISTINCT rowid * 7 % 2003 AS x FROM t));
        \\SELECT DISTINCT a + 0, b || '' FROM t ORDER BY length(b) DESC, b LIMIT 2 OFFSET 3000;
        \\SELECT count(*), sum(x) FROM (SELECT rowid AS x FROM t UNION SELECT a FROM t UNION SELECT rowid + 0.0 FROM t);
        \\SELECT typeof(x), x FROM (SELECT rowid AS x FROM t UNION SELECT rowid + 0.0 FROM t) LIMIT 1;
    , "2101243144\n11|row4000\n5|row4001\n5001|12502500\nreal|1");
    // ウィンドウ関数は、ウィンドウごとに並べ替えた行を一時ファイルから読む
    try expectSql(db,
        \\SELECT sum(id * r), sum(id * k), sum(s) FROM (SELECT id, row_number() OVER (PARTITION BY a ORDER BY b DESC) AS r, rank() OVER (ORDER BY a) AS k, sum(id) OVER (PARTITION BY id % 7 ORDER BY id ROWS 2 PRECEDING) AS s FROM g);
        \\SELECT id, row_number() OVER (PARTITION BY a ORDER BY b DESC), lag(id) OVER (ORDER BY a, id) FROM g LIMIT 2 OFFSET 4000;
    , "32186315|54769160418|53883112\n1335|3|5627\n5055|1|3052");
    try expectSql(db,
        \\CREATE INDEX gb ON g(b DESC, a); CREATE UNIQUE INDEX gab ON g(a, b);
        \\SELECT id FROM g ORDER BY b DESC, a LIMIT 2 OFFSET 3000; PRAGMA integrity_check;
    , "3699\n3698\nok");
    try expectSql(db, "CREATE UNIQUE INDEX ga ON g(a)", "error: UNIQUE constraint failed: g.a");
    // 同じ表から読む INSERT は、読んだ行を一時ファイルに置いてから書く
    try expectSql(db, "INSERT INTO g SELECT id + 10000, a, b || 'x' FROM g; SELECT count(*), sum(id) FROM g; PRAGMA integrity_check", "12000|96006000\nok");
}

test "WAL では読み取り中も別の接続が書き込める" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try temporaryPath(&directory, &buffer);
    const writer = try Database.open(testing.allocator, path, .{});
    defer writer.close();
    const reader = try Database.open(testing.allocator, path, .{});
    defer reader.close();

    try expectSql(writer, "PRAGMA journal_mode = wal; CREATE TABLE t(a UNIQUE, b); INSERT INTO t VALUES(1, 'x')", "wal");
    try expectSql(reader, "BEGIN; SELECT * FROM t", "1|x");
    try writer.exec(
        \\PRAGMA wal_autocheckpoint = 0;
        \\WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO t SELECT i, zeroblob(4000) FROM n;
    );
    try expectSql(reader, "SELECT * FROM t", "1|x");
    // 古い内容を見たままの接続は書き込めず、チェックポイントも最後までは進まない
    try expectSql(reader, "DELETE FROM t", "error: database is locked");
    const partial = try writer.checkpoint(.full);
    try testing.expect(partial.is_busy and partial.backfilled_frames < partial.log_frames);
    try expectSql(reader, "COMMIT; SELECT count(*), sum(length(b)) FROM t; PRAGMA integrity_check", "5000|19996001\nok");

    try expectSql(writer, "PRAGMA wal_checkpoint(truncate); DELETE FROM t WHERE a > 3; VACUUM", "0|0|0");
    try expectSql(reader, "SELECT a, length(b) FROM t", "1|1\n2|4000\n3|4000");
    try expectSql(reader, "PRAGMA journal_mode = delete", "error: database is locked");
}

test "UPSERT で更新すると、UPDATE トリガーが起動する" {
    try expectFresh(
        \\CREATE TABLE t(a UNIQUE, b); CREATE TABLE log(x);
        \\CREATE TRIGGER i BEFORE INSERT ON t BEGIN INSERT INTO log VALUES('insert'); END;
        \\CREATE TRIGGER j AFTER INSERT ON t BEGIN INSERT INTO log VALUES('inserted'); END;
        \\CREATE TRIGGER u AFTER UPDATE OF b ON t BEGIN INSERT INTO log VALUES(old.b || new.b); END;
        \\INSERT INTO t VALUES(1, 2), (1, 3) ON CONFLICT DO UPDATE SET b = excluded.b;
        \\SELECT * FROM log;
    , "insert\ninserted\ninsert\n23");
}

test "UPSERT の更新は、制約の ON CONFLICT に従わない" {
    try expectFresh(
        \\CREATE TABLE t(a UNIQUE ON CONFLICT REPLACE); INSERT INTO t VALUES(1), (2);
        \\INSERT INTO t VALUES(1) ON CONFLICT DO UPDATE SET a = 2;
    , "error: UNIQUE constraint failed: t.a");
}

test "WITHOUT ROWID" {
    const setup =
        \\CREATE TABLE t(a, b TEXT COLLATE NOCASE, c, d AS (c * 2), PRIMARY KEY(b DESC, a)) WITHOUT ROWID; CREATE INDEX i ON t(c);
        \\INSERT INTO t VALUES(1, 'x', 5), (2, 'X', 4), (1, 'y', 3);
    ;
    try expectFresh(setup ++ "SELECT * FROM t; SELECT a FROM t WHERE c = 4; SELECT last_insert_rowid()", "1|y|3|6\n1|x|5|10\n2|X|4|8\n2\n0");
    try expectFresh(setup ++
        \\UPDATE t SET a = a + 1 WHERE b = 'y'; UPDATE t SET b = 'Y' WHERE c = 3; DELETE FROM t WHERE c = 5;
        \\INSERT INTO t VALUES(2, 'x', 9) ON CONFLICT(a, b) DO UPDATE SET c = excluded.c; REPLACE INTO t VALUES(2, 'y', 8), (0, 'z', 7);
        \\ALTER TABLE t ADD COLUMN e DEFAULT 1; ALTER TABLE t DROP COLUMN d; VACUUM; REINDEX;
        \\SELECT * FROM t; SELECT c FROM t ORDER BY c; PRAGMA integrity_check;
    , "0|z|7|1\n2|y|8|1\n2|X|9|1\n7\n8\n9\nok");
    try expectFresh(setup ++ "SELECT p.a, q.a FROM t p FULL JOIN (SELECT 3 AS a) q ON p.a = q.a AND p.c > 3 ORDER BY p.b, p.a", "NULL|3\n1|NULL\n2|NULL\n1|NULL");
    try expectFresh(setup ++ "INSERT INTO t VALUES(1, 'X', 0)", "error: UNIQUE constraint failed: t.b, t.a");
    try expectFresh(setup ++ "INSERT INTO t VALUES(NULL, 'X', 0)", "error: NOT NULL constraint failed: t.a");
    try expectFresh(setup ++ "SELECT rowid FROM t", "error: no such column: rowid");
    try expectFresh("CREATE TABLE t(a) WITHOUT ROWID", "error: PRIMARY KEY missing on table t");
}

test "生成列" {
    const setup =
        \\CREATE TABLE t(w INT GENERATED ALWAYS AS (m * 5), m AS (a * 2) STORED, a INT, x TEXT AS (typeof(c)) CHECK(x <> 'blob'), c NOT NULL);
        \\INSERT INTO t VALUES(1, 5.5), (3, 'abc');
    ;
    try expectFresh(setup ++ "SELECT * FROM t; PRAGMA table_info(t)", "10|2|1|real|5.5\n30|6|3|text|abc\n0|a|INT|0|NULL|0\n1|c||1|NULL|0");
    try expectFresh(setup ++
        \\CREATE INDEX i ON t(w); CREATE INDEX p ON t(x) WHERE w > 20;
        \\UPDATE t SET a = a + 100 WHERE w = 10 RETURNING m, w;
        \\INSERT INTO t(a, c) VALUES(2, 1) ON CONFLICT DO NOTHING;
        \\SELECT a, w FROM t WHERE w > 10 ORDER BY w; PRAGMA integrity_check;
    , "202|1010\n2|20\n3|30\n101|1010\nok");
    try expectFresh(setup ++ "INSERT INTO t(a, c) VALUES(1, x'00')", "error: CHECK constraint failed: x <> 'blob'");
    try expectFresh(setup ++ "INSERT INTO t(w, c) VALUES(1, 2)", "error: cannot INSERT into generated column \"w\"");
    try expectFresh(setup ++ "UPDATE t SET w = 1", "error: cannot UPDATE generated column \"w\"");
    try expectFresh(setup ++
        \\ALTER TABLE t ADD COLUMN z AS (a || c) NOT NULL; ALTER TABLE t DROP COLUMN x; ALTER TABLE t RENAME COLUMN a TO b;
        \\SELECT * FROM t; PRAGMA integrity_check;
    , "10|2|1|5.5|15.5\n30|6|3|abc|3abc\nok");
    try expectFresh("CREATE TABLE t(a, b AS (c), c AS (a + b))", "error: generated column loop on \"c\"");
    try expectFresh("CREATE TABLE t(a, b AS (random()))", "error: non-deterministic functions prohibited in table definitions");
}

test "縮めた後でもセーブポイントまで戻せる" {
    try expectFresh(
        \\PRAGMA auto_vacuum = incremental; CREATE TABLE t(a UNIQUE, b);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO t SELECT i, zeroblob(3000) FROM n;
        \\BEGIN; SAVEPOINT s; DELETE FROM t WHERE a % 2; PRAGMA incremental_vacuum; CREATE TABLE z AS SELECT * FROM t; ROLLBACK TO s; COMMIT;
        \\SELECT count(*), sum(length(b)) FROM t; PRAGMA integrity_check;
    , "200|600000\nok");
}

test "昇順の挿入で増えたインデックスも、削除して縮められる" {
    try expectFresh(
        \\PRAGMA auto_vacuum = full; CREATE TABLE t(k PRIMARY KEY, v) WITHOUT ROWID; CREATE INDEX i ON t(v);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300) INSERT INTO t SELECT printf('%04d', i) || hex(zeroblob(600)), i FROM n;
        \\PRAGMA integrity_check; DELETE FROM t WHERE v BETWEEN 50 AND 280; UPDATE t SET v = v + 1000;
        \\SELECT count(*), sum(v) FROM t; PRAGMA integrity_check;
    , "ok\n69|76035\nok");
}

test "GLOB と LIKE の前方一致は、インデックスの文字列と BLOB の範囲を読む" {
    try expectFresh(
        \\CREATE TABLE t(b TEXT, n TEXT COLLATE NOCASE); CREATE INDEX tb ON t(b); CREATE INDEX tn ON t(n);
        \\INSERT INTO t VALUES('ab1', 'AB1'), (x'616232', x'416232'), ('ac', 'ac'), ('Ab3', 'aB3'), (NULL, NULL);
        \\SELECT typeof(b), b FROM t WHERE b GLOB 'ab*' ORDER BY b DESC;
        \\SELECT typeof(n), n FROM t WHERE n LIKE 'ab%' ORDER BY n;
    , "blob|ab2\ntext|ab1\ntext|AB1\ntext|aB3\nblob|Ab2");
}

test "OR の項ごとにインデックスを引き、項の順に重複なく返す" {
    try expectFresh(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b);
        \\INSERT INTO t VALUES(1, 5, 'x'), (2, 6, 'y'), (3, 7, 'x'), (4, 5, 'y'), (5, NULL, NULL);
        \\SELECT id FROM t WHERE b = 'y' OR a = 5 OR id = 3;
    , "2\n4\n1\n3");
}

test "副問い合わせの列は、UNION の式が REAL の列と数値だけなら実数で返す" {
    try expectFresh(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, c REAL); INSERT INTO t VALUES(1, 0.5), (4, 2.0);
        \\SELECT group_concat(typeof(x)) FROM (SELECT c AS x FROM t UNION SELECT id FROM t);
        \\SELECT group_concat(typeof(x)) FROM (SELECT id + 0 AS x FROM t EXCEPT SELECT c FROM t);
        \\SELECT group_concat(typeof(x)) FROM (SELECT c AS x FROM t WHERE 0 UNION ALL SELECT id FROM t UNION ALL SELECT 'a');
        \\SELECT typeof((SELECT c FROM t WHERE 0 UNION SELECT id FROM t));
    , "real,real,real,real\nreal,real\ninteger,integer,text\ninteger");
}

test "UNION は、全ての SELECT がインデックスの順に読めるなら、並べ替えずに併合する" {
    // 等しい行は、最も右の SELECT の行を返す
    try expectFresh(
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b TEXT COLLATE NOCASE); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b);
        \\INSERT INTO t VALUES(1, 3.0, 'x'), (2, 'k', 'X'), (3, NULL, 'y'), (5, 2, NULL), (9, 9, 'Z');
        \\SELECT group_concat(typeof(a) || ':' || ifnull(a, '')) FROM (SELECT a FROM t UNION SELECT id FROM t);
        \\SELECT group_concat(typeof(a)) FROM (SELECT id AS a FROM t UNION SELECT a FROM t);
        \\SELECT group_concat(a) FROM (SELECT a FROM t WHERE a > 2 UNION SELECT id FROM t ORDER BY 1 DESC LIMIT 3 OFFSET 1);
        \\SELECT group_concat(ifnull(b, '-')) FROM (SELECT b FROM t UNION SELECT b FROM t WHERE id > 1);
    , "null:,integer:1,integer:2,integer:3,integer:5,integer:9,text:k\nnull,integer,integer,real,integer,integer,text\n9,5,3\n-,X,y,Z");
}

test "バイト列への保存と読み込み" {
    const source = try Database.open(testing.allocator, ":memory:", .{});
    defer source.close();
    try source.exec("CREATE TABLE t(a); INSERT INTO t VALUES(1), ('é')");
    const bytes = try source.serialize(testing.allocator);
    defer testing.allocator.free(bytes);
    const copy = try Database.open(testing.allocator, ":memory:", .{});
    defer copy.close();
    try copy.deserialize(bytes);
    try expectSql(copy, "INSERT INTO t VALUES(3); SELECT * FROM t", "1\né\n3");
    try testing.expectError(error.NotADatabase, copy.deserialize(bytes[0..100]));
}

test "書かない文だけが読み取り専用になる" {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try db.exec("CREATE TABLE t(a)");
    const cases = [_]struct { sql: []const u8, is_read_only: bool }{
        .{ .sql = "SELECT * FROM t", .is_read_only = true },
        .{ .sql = "PRAGMA table_info(t)", .is_read_only = true },
        .{ .sql = "INSERT INTO t VALUES(1)", .is_read_only = false },
        .{ .sql = "EXPLAIN QUERY PLAN DELETE FROM t", .is_read_only = true },
        .{ .sql = "CREATE TABLE u(b)", .is_read_only = false },
        .{ .sql = "PRAGMA user_version = 1", .is_read_only = false },
        .{ .sql = "BEGIN", .is_read_only = false },
    };
    for (cases) |case| {
        const statement = try db.prepare(case.sql);
        defer statement.deinit();
        try testing.expectEqual(case.is_read_only, statement.isReadOnly());
    }
}

test "EXPLAIN QUERY PLAN は、選んだ計画を SQLite と同じ形の行で返し、文を実行しない" {
    const db = try Database.open(testing.allocator, ":memory:", .{});
    defer db.close();
    try db.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b, c); CREATE INDEX tb ON t(b); CREATE TABLE u(x, y); INSERT INTO t VALUES(1, 2, 3)");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT * FROM t", "1|0|0|SCAN t");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT * FROM t WHERE b = 1", "1|0|0|SEARCH t USING INDEX tb (b=?)");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT b FROM t WHERE b > 1", "1|0|0|SEARCH t USING COVERING INDEX tb (b>?)");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT * FROM t WHERE a = 1", "1|0|0|SEARCH t USING INTEGER PRIMARY KEY (rowid=?)");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT * FROM u, t WHERE t.a = u.x", "1|0|0|SCAN u\n2|0|0|SEARCH t USING INTEGER PRIMARY KEY (rowid=?)");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT * FROM t ORDER BY c", "1|0|0|SCAN t\n2|0|0|USE TEMP B-TREE FOR ORDER BY");
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT (SELECT y FROM u WHERE x = a) FROM t",
        \\1|0|0|SCAN t
        \\2|0|0|CORRELATED SCALAR SUBQUERY 1
        \\3|2|0|SCAN u
    );
    try expectSql(db, "EXPLAIN QUERY PLAN SELECT a FROM t UNION ALL SELECT x FROM u",
        \\1|0|0|COMPOUND QUERY
        \\2|1|0|LEFT-MOST SUBQUERY
        \\3|2|0|SCAN t
        \\4|1|0|UNION ALL
        \\5|4|0|SCAN u
    );
    try expectSql(db, "EXPLAIN QUERY PLAN DELETE FROM t WHERE a = 1; SELECT count(*) FROM t", "1|0|0|SEARCH t USING INTEGER PRIMARY KEY (rowid=?)\n1");
    try expectSql(db, "EXPLAIN SELECT 1", "error: EXPLAIN without QUERY PLAN is not supported");
}
