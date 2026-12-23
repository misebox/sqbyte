#!/usr/bin/env python3
"""sqbyte と SQLite の性能を、起動・速度・メモリー・プランナーの 4 つで比べる。

使い方: scripts/perf.py --sqlite <sqlite3 の CLI> [--sqbyte <sqbyte の CLI>] [--runs N] [語...]

先に `zig build -Doptimize=fast` を実行する。ほかの `zig build` は zig-out/bin/sqbyte をデバッグビルドで置き換える。
語を付けると、名前にその語を含む項目だけを実行する。
どの項目も同じ SQL を両方の CLI で別のプロセスとして実行し、最短の時間と最大のメモリーを比べる。
"""
import argparse
import os
import shutil
import subprocess
import sys
import time

ROWS = 300000
SEQUENCE = "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<{})"
# 両方に同じキャッシュを指定する。既定値は sqbyte が 8 MB、SQLite が 2 MB で異なる
PRELUDE = "PRAGMA cache_size=-8000;\n"
BIG_SETUP = f"""
PRAGMA synchronous=OFF;
BEGIN;
CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL, d INT);
{SEQUENCE.format(ROWS)} INSERT INTO t SELECT n, (n*7919)%300007, 'name' || ((n*31)%50000), n*0.5, n%100 FROM c;
CREATE INDEX ta ON t(a);
CREATE INDEX tb ON t(b);
CREATE INDEX tdc ON t(d, c);
CREATE TABLE g(k INTEGER PRIMARY KEY, label TEXT);
{SEQUENCE.format(1000)} INSERT INTO g SELECT n, 'g' || n FROM c;
COMMIT;
"""
SMALL_SETUP = "CREATE TABLE s(id INTEGER PRIMARY KEY, v TEXT); INSERT INTO s VALUES(1, 'one'), (2, 'two');"
WIDE_SETUP = "BEGIN;\n" + "".join(
    f"CREATE TABLE w{i}(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL); CREATE INDEX w{i}a ON w{i}(a); CREATE INDEX w{i}b ON w{i}(b);\n"
    for i in range(300)
) + "INSERT INTO w7 VALUES(1, 2, 'three', 4.0);\nCOMMIT;\n"
# 20 列の表。整数の列と短い文字列の列を交互に置く
COLUMNS_SETUP = f"""
PRAGMA synchronous=OFF;
CREATE TABLE u(id INTEGER PRIMARY KEY, {", ".join(f"c{i} {'INT' if i % 2 else 'TEXT'}" for i in range(1, 20))});
{SEQUENCE.format(ROWS)} INSERT INTO u SELECT n, {", ".join(f"n*{i}%100000" if i % 2 else f"'v' || (n*{i}%9973)" for i in range(1, 20))} FROM c;
"""


def repeated(template, count, step=7919):
    return "".join(template.format(i * step % ROWS + 1) + "\n" for i in range(count))


# (種類, 名前, DB, SQL)。DB は big / small / wide / columns / memory
CASES = [
    ("起動", "メモリー上の DB で 1 文", "memory", "SELECT 1;"),
    ("起動", "小さい DB を開いて 1 行読む", "small", "SELECT v FROM s WHERE id = 2;"),
    ("起動", "大きい DB を開いて 1 行読む", "big", "SELECT b FROM t WHERE id = 150000;"),
    ("起動", "表が 300 ある DB を開いて 1 行読む", "wide", "SELECT b FROM w7 WHERE id = 1;"),

    ("速度", "1 文ずつの挿入 10 万件", "big", "CREATE TABLE s(x INT, y INT, z TEXT); CREATE INDEX sy ON s(y);\nBEGIN;\n"
        + "".join(f"INSERT INTO s VALUES({i}, {i * 7919 % 100003}, 'text{i}');\n" for i in range(100000)) + "COMMIT;"),
    ("速度", "INSERT ... SELECT 30 万行", "big", "CREATE TABLE s AS SELECT * FROM t;"),
    ("速度", "CREATE INDEX 30 万行", "big", "CREATE INDEX tc ON t(c, b);"),
    ("速度", "rowid の点検索 5 万文", "big", repeated("SELECT b FROM t WHERE id={};", 50000)),
    ("速度", "条件付きの全件走査", "big", "SELECT count(*) FROM t WHERE c*2 > 1000 AND b LIKE '%99%';" * 3),
    ("速度", "集約", "big", "SELECT sum(a), avg(c), min(b), max(b) FROM t;" * 5),
    ("速度", "GROUP BY 1000 グループ", "big", "SELECT a%1000, count(*), sum(c) FROM t GROUP BY a%1000;" * 2),
    ("速度", "rowid による結合", "big", "SELECT count(*), sum(length(g.label)) FROM t JOIN g ON g.k = t.a%1000+1;" * 2),
    ("速度", "インデックスによる結合", "big", "SELECT count(*) FROM t x JOIN t y ON y.a = x.id WHERE x.id < 200000;"),
    ("速度", "インデックスのない結合", "big", "SELECT count(*) FROM t JOIN (SELECT n FROM (" + SEQUENCE.format(50000) + " SELECT n FROM c)) q ON q.n = t.c;"),
    ("速度", "相関副問い合わせ", "big", "SELECT sum((SELECT count(*) FROM t y WHERE y.a = x.id)) FROM t x WHERE x.id < 100000;"),
    ("速度", "再帰 CTE 100 万行", "big", SEQUENCE.format(1000000) + " SELECT sum(n) FROM c;"),
    ("速度", "UPDATE 30 万行", "big", "UPDATE t SET c = c + 1;"),
    ("速度", "インデックスの列の UPDATE 10 万行", "big", "UPDATE t SET a = a + 1 WHERE id <= 100000;"),
    ("速度", "20 列の表の 1 列の UPDATE 30 万行", "columns", "UPDATE u SET c9 = c9 + 1;"),
    ("速度", "DELETE 15 万行", "big", "DELETE FROM t WHERE id % 2 = 0;"),

    ("メモリー", "ORDER BY 30 万行", "big", "SELECT count(*) FROM (SELECT b FROM t ORDER BY c*-1 LIMIT 300000);"),
    ("メモリー", "DISTINCT 30 万行", "big", "SELECT count(*) FROM (SELECT DISTINCT c FROM t);"),
    ("メモリー", "UNION 30 万行", "big", "SELECT count(*) FROM (SELECT a FROM t UNION SELECT id FROM t);"),
    ("メモリー", "GROUP BY 30 万グループ", "big", "SELECT count(*) FROM (SELECT a, count(*), sum(c) FROM t GROUP BY a);"),
    ("メモリー", "ウィンドウ関数 30 万行", "big", "SELECT sum(r) FROM (SELECT row_number() OVER (PARTITION BY d ORDER BY c) AS r FROM t);"),
    ("メモリー", "トランザクションの中の UPDATE 30 万行", "big", "BEGIN; UPDATE t SET b = b || 'x'; COMMIT;"),
    ("メモリー", "同じ表への INSERT ... SELECT 30 万行", "big", "INSERT INTO t SELECT id + 1000000, a, b, c, d FROM t;"),
    ("メモリー", "WAL での UPDATE 30 万行", "big", "PRAGMA journal_mode=wal; UPDATE t SET b = b || 'x';"),
    ("メモリー", "結果 30 万行の出力", "big", "SELECT id, b FROM t;"),

    # インデックスを使えば速く、使えなければ全件走査になる問い合わせ
    ("プランナー", "インデックスの列の等値", "big", repeated("SELECT count(*) FROM t WHERE a = {};", 2000)),
    ("プランナー", "インデックスの列の範囲", "big", repeated("SELECT count(*) FROM t WHERE a BETWEEN {0} AND {0} + 20;", 2000)),
    ("プランナー", "文字列の等値", "big", repeated("SELECT count(*) FROM t WHERE b = 'name{}';", 2000, 31)),
    ("プランナー", "IN の一覧", "big", repeated("SELECT count(*) FROM t WHERE a IN ({0}, {0} + 5, {0} + 9);", 2000)),
    ("プランナー", "OR で 2 つのインデックス", "big", repeated("SELECT count(*) FROM t WHERE a = {0} OR b = 'name{0}';", 50)),
    ("プランナー", "複合インデックスの先頭と範囲", "big", repeated("SELECT count(*) FROM t WHERE d = {0} % 100 AND c BETWEEN {0} AND {0} + 50;", 2000)),
    ("プランナー", "ORDER BY をインデックスの順で返す", "big", repeated("SELECT id FROM t WHERE a > {} ORDER BY a LIMIT 5;", 2000)),
    ("プランナー", "等値と ORDER BY を複合インデックスで", "big", repeated("SELECT id FROM t WHERE d = {} % 100 ORDER BY c DESC LIMIT 5;", 2000)),
    ("プランナー", "min と max", "big", "SELECT min(a) FROM t; SELECT max(a) FROM t; SELECT max(b) FROM t;\n" * 500),
    ("プランナー", "rowid の範囲", "big", repeated("SELECT sum(a) FROM t WHERE id BETWEEN {0} AND {0} + 30;", 2000)),
    ("プランナー", "GLOB の前方一致", "big", repeated("SELECT count(*) FROM t WHERE b GLOB 'name{}*';", 30, 31)),
    ("プランナー", "IN の副問い合わせ", "big", repeated("SELECT count(*) FROM t WHERE a IN (SELECT k FROM g WHERE k BETWEEN {0} % 900 AND {0} % 900 + 3);", 1000)),
    ("プランナー", "小さい表から始める結合", "big", repeated("SELECT count(*) FROM t JOIN g ON t.a = g.k WHERE g.k = {} % 1000 + 1;", 1000)),
    ("プランナー", "結合の順序を入れ替える", "big", repeated("SELECT count(*) FROM t, g WHERE g.label = 'g' || ({} % 1000 + 1) AND t.a = g.k;", 30)),
    ("プランナー", "インデックスだけで答える count", "big", repeated("SELECT count(*) FROM t WHERE a < {} % 3000;", 300)),
    ("プランナー", "EXISTS の相関副問い合わせ", "big", repeated("SELECT count(*) FROM g WHERE EXISTS (SELECT 1 FROM t WHERE t.a = g.k + {} % 5);", 100)),
    ("プランナー", "GROUP BY をインデックスの順で", "big", "SELECT count(*) FROM (SELECT d, count(*) FROM t GROUP BY d);\n" * 20),
    ("プランナー", "IS NULL", "big", "SELECT count(*) FROM t WHERE a IS NULL;\n" * 2000),
]


def measure(engine, database, work, sql):
    """(秒, 最大メモリーの MB, 標準出力, 標準エラー)。入出力はファイルにつなぐ。パイプだと、読み書きの順序で止まる"""
    paths = {name: os.path.join(work, name + ".txt") for name in ("input", "output", "errors")}
    with open(paths["input"], "w") as file:
        file.write(sql)
    with open(paths["input"]) as stdin, open(paths["output"], "w") as stdout, open(paths["errors"], "w") as stderr:
        started = time.perf_counter()
        process = subprocess.Popen([engine, database], stdin=stdin, stdout=stdout, stderr=stderr)
        _, _, usage = os.wait4(process.pid, 0)
        seconds = time.perf_counter() - started
        process.returncode = 0
    # ru_maxrss の単位は、macOS がバイト、Linux がキロバイト
    megabytes = usage.ru_maxrss / (1e6 if sys.platform == "darwin" else 1e3)
    with open(paths["output"], "rb") as output, open(paths["errors"], "rb") as errors:
        return seconds, megabytes, output.read(), errors.read()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sqlite", required=True, help="比べる sqlite3 の CLI")
    parser.add_argument("--sqbyte", default="zig-out/bin/sqbyte", help="zig build -Doptimize=fast で作った CLI")
    parser.add_argument("--runs", type=int, default=3, help="項目ごとの実行回数。最短の時間を使う")
    parser.add_argument("words", nargs="*")
    options = parser.parse_args()
    engines = {"sqbyte": options.sqbyte, "sqlite": options.sqlite}

    # sqlite3 は "." で始まる引数をコマンドとして読むので、絶対パスにする
    work = os.path.abspath(os.path.join(".zig-cache", "perf"))
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)
    sources = {"big": BIG_SETUP, "small": SMALL_SETUP, "wide": WIDE_SETUP, "columns": COLUMNS_SETUP}
    for name, setup in sources.items():
        subprocess.run([options.sqlite, os.path.join(work, name + ".db")], input=setup, text=True, check=True, capture_output=True)

    print(f"| 種類 | 項目 | sqbyte | SQLite | 時間の比 | sqbyte | SQLite | メモリーの比 | |")
    print("| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |")
    worse = []
    for kind, name, database, sql in CASES:
        if options.words and not any(word in kind + " " + name for word in options.words):
            continue
        seconds, megabytes, outputs = {}, {}, {}
        failure = ""
        for label, engine in engines.items():
            seconds[label] = float("inf")
            megabytes[label] = 0.0
            for _ in range(options.runs):
                target = ":memory:"
                if database != "memory":
                    target = os.path.join(work, "run.db")
                    for suffix in ("", "-journal", "-wal", "-shm"):
                        if os.path.exists(target + suffix):
                            os.remove(target + suffix)
                    shutil.copy(os.path.join(work, database + ".db"), target)
                elapsed, memory, output, errors = measure(engine, target, work, PRELUDE + sql)
                seconds[label] = min(seconds[label], elapsed)
                megabytes[label] = max(megabytes[label], memory)
                outputs[label] = output
                if errors:
                    failure = f"{label} のエラー: {errors.decode(errors='replace').splitlines()[0]}"
        if not failure and outputs["sqbyte"] != outputs["sqlite"]:
            failure = "結果が違う"
        time_ratio = seconds["sqbyte"] / seconds["sqlite"]
        memory_ratio = megabytes["sqbyte"] / megabytes["sqlite"]
        # プランナーの項目は、インデックスを使えないと桁が変わる。小さい差は実行の速さの差なので数えない
        time_limit = 3.0 if kind == "プランナー" else 1.5
        is_slow = time_ratio > time_limit and seconds["sqbyte"] - seconds["sqlite"] > 0.02
        is_large = memory_ratio > 1.5 and megabytes["sqbyte"] - megabytes["sqlite"] > 4
        marks = [mark for mark, is_set in (("遅い", is_slow), ("メモリーが多い", is_large), (failure, bool(failure))) if is_set]
        if marks:
            worse.append(f"{kind}: {name} ({', '.join(marks)})")
        print(f"| {kind} | {name} | {seconds['sqbyte'] * 1000:.1f} ms | {seconds['sqlite'] * 1000:.1f} ms | {time_ratio:.2f} |"
              f" {megabytes['sqbyte']:.1f} MB | {megabytes['sqlite']:.1f} MB | {memory_ratio:.2f} | {', '.join(marks)} |", flush=True)

    print()
    print(f"SQLite より劣る項目: {len(worse)}")
    for line in worse:
        print(f"- {line}")


if __name__ == "__main__":
    main()
