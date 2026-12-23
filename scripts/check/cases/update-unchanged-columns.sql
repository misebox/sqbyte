-- UPDATE で、変わらない列を古いレコードのバイト列から写す経路。変わらない列が 5 列以上の表で通る
CREATE TABLE nums(value INTEGER PRIMARY KEY);
WITH RECURSIVE n(value) AS (SELECT 1 UNION ALL SELECT value + 1 FROM n WHERE value < 20) INSERT INTO nums SELECT value FROM n;
CREATE TABLE w(id INTEGER PRIMARY KEY, a INT, b TEXT, c BLOB, d REAL, e TEXT, f INT, g TEXT, h ANY);
INSERT INTO w VALUES (1, 1, 'x', x'0102', 1.5, NULL, 0, 'short', 7);
INSERT INTO w VALUES (2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
INSERT INTO w VALUES (3, 123456789012, 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy', x'', -2.0, 'z', 1, 'h', -5);
INSERT INTO w VALUES (4, 5, 'v', x'ff', 4.0, 'e', 6, 'g', 'text');
-- 型とバイト数が変わる値、NULL、BLOB、REAL
UPDATE w SET b = b || 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
UPDATE w SET a = 70000000000, g = NULL;
UPDATE w SET e = 'new', h = h * 1000000 WHERE id >= 2;
UPDATE w SET c = x'ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100ffeeddccbbaa9988';
UPDATE w SET d = 3, f = 'text in int';
UPDATE w SET d = NULL WHERE id = 1;
UPDATE w SET a = 0, h = 1 WHERE id = 4;
UPDATE w SET h = 2.5, a = '12' WHERE id = 3;
SELECT id, a, b, hex(c), d, e, f, g, h, typeof(a), typeof(d), typeof(f), typeof(h) FROM w ORDER BY id;
-- rowid の別名を変える
UPDATE w SET id = id + 10 WHERE id = 3;
UPDATE w SET id = id, a = a + 1 WHERE id = 1;
SELECT id, a, b FROM w ORDER BY id;
-- 列の追加より前に書かれた行
ALTER TABLE w ADD COLUMN i TEXT DEFAULT 'dflt';
ALTER TABLE w ADD COLUMN j INT DEFAULT 9;
UPDATE w SET a = a + 1;
SELECT id, a, i, j FROM w ORDER BY id;
UPDATE w SET j = 5 WHERE id = 1;
UPDATE w SET i = 'set', a = 3 WHERE id = 2;
SELECT id, a, i, j, typeof(j) FROM w ORDER BY id;
-- RETURNING
UPDATE w SET b = 'r' WHERE id <= 2 RETURNING id, a, b, e, i, j;

-- インデックス、CHECK、トリガー
CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c INT, d TEXT, e INT, f TEXT, g INT CHECK (g >= 0));
CREATE INDEX t_a ON t(a);
CREATE INDEX t_ce ON t(c, e);
CREATE INDEX t_expr ON t(a + c);
CREATE INDEX t_partial ON t(d) WHERE c > 1;
CREATE UNIQUE INDEX t_f ON t(f);
CREATE TABLE log(what TEXT);
CREATE TRIGGER t_before BEFORE UPDATE ON t WHEN NEW.a = 100 BEGIN UPDATE t SET b = 'from trigger', c = 50 WHERE id = NEW.id; END;
CREATE TRIGGER t_after AFTER UPDATE ON t BEGIN INSERT INTO log VALUES (OLD.id || ':' || OLD.a || '>' || NEW.a || ' ' || OLD.b || '>' || NEW.b || ' ' || OLD.c || '>' || NEW.c); END;
INSERT INTO t SELECT value, value % 3, 'b' || value, value, 'd' || value, value * 2, 'f' || value, value FROM nums WHERE value <= 8;
UPDATE t SET a = a + 10;
UPDATE t SET c = c + 1 WHERE id % 2 = 0;
UPDATE t SET a = 100 WHERE id = 3;
UPDATE t SET g = -1 WHERE id = 4;
UPDATE OR IGNORE t SET g = -1 WHERE id = 4;
UPDATE t SET f = 'f1' WHERE id = 2;
UPDATE OR REPLACE t SET f = 'f1' WHERE id = 2;
SELECT * FROM t ORDER BY id;
SELECT * FROM log;
SELECT id FROM t INDEXED BY t_partial WHERE d > '' AND c > 1 ORDER BY id;
SELECT id FROM t WHERE a + c = 18;
-- UPSERT
INSERT INTO t VALUES (1, 0, '', 0, '', 0, 'f1', 0) ON CONFLICT (f) DO UPDATE SET a = excluded.a + 1000;
INSERT INTO t VALUES (5, 0, '', 0, '', 0, 'new', 0) ON CONFLICT (id) DO UPDATE SET b = 'upsert', g = g + 1 RETURNING *;
SELECT * FROM t ORDER BY id;

-- 外部キー
PRAGMA foreign_keys = ON;
CREATE TABLE parent(id INTEGER PRIMARY KEY, k INT UNIQUE, a INT, b TEXT, c INT, d TEXT, e INT);
CREATE TABLE child(id INTEGER PRIMARY KEY, pk INT REFERENCES parent(k) ON UPDATE CASCADE, a INT, b TEXT, c INT, d TEXT, e INT);
INSERT INTO parent SELECT value, value * 10, value, 'b', value, 'd', value FROM nums WHERE value <= 4;
INSERT INTO child SELECT value, value * 10, value, 'b', value, 'd', value FROM nums WHERE value <= 4;
UPDATE parent SET k = k + 1 WHERE id <= 2;
UPDATE child SET a = a * 7;
UPDATE child SET pk = 999 WHERE id = 3;
SELECT * FROM parent ORDER BY id;
SELECT * FROM child ORDER BY id;
PRAGMA foreign_keys = OFF;

-- 生成列 (写さない経路)
CREATE TABLE g(id INTEGER PRIMARY KEY, a INT, b TEXT, c INT, d TEXT, e INT, f TEXT, v INT AS (a * 2), s TEXT AS (b || d) STORED);
INSERT INTO g(id, a, b, c, d, e, f) VALUES (1, 1, 'b', 1, 'd', 1, 'f'), (2, 2, 'bb', 2, 'dd', 2, 'ff');
UPDATE g SET a = a + 1;
UPDATE g SET d = 'x';
SELECT * FROM g ORDER BY id;

-- WITHOUT ROWID と STRICT
CREATE TABLE r(k TEXT PRIMARY KEY, a INT, b TEXT, c INT, d TEXT, e INT, f TEXT) WITHOUT ROWID;
INSERT INTO r VALUES ('k1', 1, 'b', 1, 'd', 1, 'f'), ('k2', 2, 'bb', 2, 'dd', 2, 'ff');
UPDATE r SET a = a + 1;
UPDATE r SET k = 'k3' WHERE k = 'k1';
SELECT * FROM r ORDER BY k;
CREATE TABLE s(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL, d BLOB, e ANY, f INTEGER) STRICT;
INSERT INTO s VALUES (1, 1, 'b', 1.5, x'01', 'any', 2);
UPDATE s SET a = a + 1;
UPDATE s SET c = 2;
UPDATE s SET a = 'oops';
SELECT *, typeof(c) FROM s;

-- REAL の列が 1 つ以上ある表で、整数の値の REAL は整数の形で保存される
CREATE TABLE q(id INTEGER PRIMARY KEY, a REAL, b REAL, c TEXT, d INT, e TEXT, f INT);
INSERT INTO q VALUES (1, 1.0, 2.5, 'c', 1, 'e', 1), (2, 3, NULL, NULL, NULL, NULL, NULL);
UPDATE q SET a = 4;
UPDATE q SET b = 7.0 WHERE id = 2;
UPDATE q SET d = d + 1;
SELECT *, typeof(a), typeof(b) FROM q ORDER BY id;

-- 複数のページにまたがる行
CREATE TABLE big(id INTEGER PRIMARY KEY, a INT, b TEXT, c BLOB, d TEXT, e INT, f TEXT);
INSERT INTO big SELECT value, value, 'b', zeroblob(5000), 'd', value, 'f' FROM nums;
UPDATE big SET a = a + 1, d = hex(zeroblob(3000));
UPDATE big SET e = -e WHERE id % 3 = 0;
SELECT id, a, length(c), length(d), e FROM big WHERE id % 7 = 0 ORDER BY id;
PRAGMA integrity_check;
