"""DB ファイルの一部を壊して開き、異常終了や無限ループにならないかを確かめる。
使い方: corrupt.py <回数> [乱数の種] [auto_vacuum]
安全性の検査が入ったビルド (zig build -Doptimize=safe) で実行する"""
import collections, random, shutil, subprocess, sys

from paths import SQBYTE as ENGINE, SQLITE, cli, run_directory

S = run_directory()
SEED = S + "/seed.db"
SQL = """PRAGMA integrity_check; SELECT count(*), sum(a), max(length(b)) FROM t; SELECT * FROM t WHERE a=5; SELECT * FROM t ORDER BY b LIMIT 3;
UPDATE t SET b = b || 'y' WHERE id % 3 = 0; DELETE FROM t WHERE id % 4 = 0; INSERT INTO t(a,b) SELECT a, zeroblob(3000) FROM t LIMIT 20; DROP INDEX tb; VACUUM; DROP TABLE t;"""
BUILD = f"PRAGMA auto_vacuum={sys.argv[3] if len(sys.argv) > 3 else 0};" + """PRAGMA page_size=1024; CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b); CREATE INDEX ta ON t(a); CREATE INDEX tb ON t(b);
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<300) INSERT INTO t SELECT n, n%17, substr(hex(zeroblob(n*7)), 1, n*6) || n FROM c; DELETE FROM t WHERE id BETWEEN 50 AND 90;"""
subprocess.run([*cli(SQLITE), SEED, BUILD], check=True)
original = open(SEED, "rb").read()
random.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
results = collections.Counter()
for i in range(int(sys.argv[1])):
    data = bytearray(original)
    mode = random.randrange(4)
    if mode == 3:
        data = data[: random.randrange(len(data))]
    else:
        for _ in range(random.choice([1, 3, 20])):
            page = random.randrange(len(data) // 1024) * 1024
            # ページの先頭 (ヘッダーとセルの位置) を多めに壊す
            offset = page + random.randrange(40 if mode else 1024)
            data[offset] = random.choice([0, 1, 0x7F, 0x80, 0xFF, random.randrange(256)])
    path = S + "/broken.db"
    with open(path, "wb") as f:
        f.write(data)
    try:
        r = subprocess.run([ENGINE, path, SQL], capture_output=True, timeout=20)
        results[r.returncode] += 1
        if r.returncode not in (0, 1):
            with open(f"{S}/crash-{i}.db", "wb") as f:
                f.write(data)
            if results["kept"] < 4:
                print(i, r.returncode, "\n".join(l for l in r.stderr.decode(errors="replace").splitlines() if "src/" in l or "cli/" in l or "panic" in l)[:900])
            results["kept"] += 1
    except subprocess.TimeoutExpired:
        results["timeout"] += 1
        with open(f"{S}/hang-{i}.db", "wb") as f:
            f.write(data)
        print(i, "timeout")
print(dict(results))
if results["kept"] or results["timeout"]:
    print("crash-*.db and hang-*.db are kept in", S)
else:
    shutil.rmtree(S)
