"""キャッシュを小さくして大きなトランザクションを書いている最中に SIGKILL し、ジャーナルから復旧できるかを確かめる。
使い方: crash_journal.py <回数> [synchronous]"""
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
WRITER = f"PRAGMA cache_size=10; PRAGMA synchronous={SYNCHRONOUS};\n" + TRANSACTION * 400


def run(engine, path, sql):
    return subprocess.run([*cli(engine), path], input=sql, capture_output=True, text=True)


random.seed(7)
directory = run_directory()
path = directory + "/crash.db"
setup = """CREATE TABLE t(id INTEGER PRIMARY KEY, k INT, v INT, pad TEXT);
CREATE INDEX tk ON t(k);
CREATE INDEX tv ON t(v, k);
WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<20000) INSERT INTO t(k, v, pad) SELECT abs(random()) % 1000000, 0, 'padding padding 1234' FROM c;
"""
assert run(SQBYTE, path, setup).stderr == ""
hot = 0
spilled = 0
for i in range(ROUNDS):
    writer = subprocess.Popen([SQBYTE, path], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    writer.stdin.write(WRITER.encode())
    writer.stdin.close()
    time.sleep(0.02 + random.random() * 0.4)
    assert writer.poll() is None, writer.stderr.read()
    writer.kill()
    writer.wait()
    journal = path + "-journal"
    has_journal = os.path.exists(journal) and os.path.getsize(journal) > 0
    hot += has_journal
    # 区画が 2 つ以上あれば、コミットの前に書き出している
    if has_journal:
        with open(journal, "rb") as f:
            data = f.read()
        spilled += data.count(bytes([0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])) > 1
    copy = directory + "/copy.db"
    shutil.copy(path, copy)
    if has_journal:
        shutil.copy(journal, copy + "-journal")
    elif os.path.exists(copy + "-journal"):
        os.remove(copy + "-journal")
    a = run(SQBYTE, path, CHECK)
    b = run(SQLITE, copy, CHECK)
    if a.stdout != EXPECTED or b.stdout != EXPECTED:
        print("FAILED round", i, "journal", has_journal, "\nsqbyte:", a.stdout, a.stderr, "\nsqlite:", b.stdout, b.stderr, "\ndir:", directory)
        sys.exit(1)
rows = run(SQBYTE, path, "SELECT count(*), max(v) FROM t;").stdout.strip()
shutil.rmtree(directory)
print("ok rounds", ROUNDS, "with journal", hot, "with spill", spilled, "rows|v", rows)
