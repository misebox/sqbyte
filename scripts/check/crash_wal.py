"""WAL モードで、キャッシュを小さくして大きなトランザクションを書いている最中に SIGKILL し、復旧できるかを確かめる。
使い方: crash_wal.py <回数> [synchronous]"""
import os, random, shutil, subprocess, sys, time

from paths import SQBYTE, SQLITE, cli, run_directory

ROUNDS = int(sys.argv[1])
SYNCHRONOUS = sys.argv[2] if len(sys.argv) > 2 else "FULL"
CHECK = "PRAGMA integrity_check; SELECT count(*) % 100, min(v) = max(v), count(DISTINCT length(pad)) FROM t;\n"
EXPECTED = "ok\n0|1|1\n"
TRANSACTION = """BEGIN;
UPDATE t SET v = v + 1, pad = pad || 'x';
INSERT INTO t(k, v, pad) SELECT abs(random()) % 1000000, (SELECT max(v) FROM t), (SELECT pad FROM t LIMIT 1) FROM t LIMIT 100;
SAVEPOINT s;
UPDATE t SET v = v + 100;
ROLLBACK TO s;
DELETE FROM t WHERE id IN (SELECT id FROM t ORDER BY k LIMIT 100);
UPDATE t SET pad = substr(pad, 1, 20) WHERE length(pad) > 60;
COMMIT;
"""
WRITER = f"PRAGMA cache_size=10; PRAGMA synchronous={SYNCHRONOUS}; PRAGMA wal_autocheckpoint=200;\n" + TRANSACTION * 400


def run(engine, path, sql):
    return subprocess.run([*cli(engine), path], input=sql, capture_output=True, text=True)


random.seed(11)
directory = run_directory()
path = directory + "/crash.db"
setup = """PRAGMA journal_mode=wal;
CREATE TABLE t(id INTEGER PRIMARY KEY, k INT, v INT, pad TEXT);
CREATE INDEX tk ON t(k);
CREATE INDEX tv ON t(v, k);
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<20000) INSERT INTO t(k, v, pad) SELECT abs(random()) % 1000000, 0, 'padding padding 1234' FROM c;
"""
assert run(SQBYTE, path, setup).stderr == ""
with_log = 0
for i in range(ROUNDS):
    writer = subprocess.Popen([SQBYTE, path], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    writer.stdin.write(WRITER.encode())
    writer.stdin.close()
    time.sleep(0.02 + random.random() * 0.4)
    assert writer.poll() is None, writer.stderr.read()
    writer.kill()
    writer.wait()
    log = path + "-wal"
    with_log += os.path.exists(log) and os.path.getsize(log) > 0
    # 失敗を調べられるように、確かめる前の状態を killed.db に残す
    copy, killed = directory + "/copy.db", directory + "/killed.db"
    for suffix in ("", "-wal", "-shm"):
        for name in (copy, killed):
            if os.path.exists(name + suffix):
                os.remove(name + suffix)
        if os.path.exists(path + suffix):
            shutil.copy(path + suffix, killed + suffix)
    # SQLite には、ログだけを渡して索引を作り直させる
    shutil.copy(path, copy)
    if os.path.exists(log):
        shutil.copy(log, copy + "-wal")
    # 偶数回は、残った索引をそのまま使う。奇数回は消して、ログから作り直す
    if i % 2 == 1 and os.path.exists(path + "-shm"):
        os.remove(path + "-shm")
    a = run(SQBYTE, path, CHECK)
    b = run(SQLITE, copy, CHECK)
    if a.stdout != EXPECTED or b.stdout != EXPECTED:
        print("FAILED round", i, "\nsqbyte:", a.stdout, a.stderr, "\nsqlite:", b.stdout, b.stderr, "\ndir:", directory)
        sys.exit(1)
rows = run(SQBYTE, path, "SELECT count(*), max(v) FROM t;").stdout.strip()
shutil.rmtree(directory)
print("ok rounds", ROUNDS, "with log", with_log, "rows|v", rows)
