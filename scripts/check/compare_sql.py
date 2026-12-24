"""SQL ファイルを SQLite と sqbyte の CLI で実行し、出力を比べる。

使い方: compare_sql.py [SQL ファイル...]

ファイルを省くと cases/ の全てを比べる。メモリー上の DB とファイルの DB の両方で
実行し、ファイルの DB は SQLite の integrity_check も確かめる。エラーは前置きを
そろえて比べる。
"""
import difflib
import glob
import os
import re
import shutil
import subprocess
import sys

from paths import HERE, SQBYTE, SQLITE, run_directory

PREFIX = re.compile(r"^(Parse error|Runtime error|Error) near line \d+: ")


def clean(output):
    lines = []
    for line in output.splitlines():
        if "error here" in line or line.startswith("  "):
            continue
        lines.append(PREFIX.sub("Error: ", line))
    return lines


def run(program, database, sql):
    # SQLite の CLI は制御文字を ^@ のように書き換える。sqbyte と同じく、そのまま出させる
    options = ["-escape", "off"] if program == SQLITE else []
    result = subprocess.run([program, *options, database], input=sql, capture_output=True, timeout=600)
    return clean((result.stdout + result.stderr).decode(errors="replace"))


def fresh(directory, name):
    path = os.path.join(directory, name)
    for suffix in ("", "-journal", "-wal", "-shm"):
        if os.path.exists(path + suffix):
            os.remove(path + suffix)
    return path


def differences(path, directory):
    sql = open(path, "rb").read()
    found = []
    files = (fresh(directory, "sqlite.db"), fresh(directory, "sqbyte.db"))
    for kind, databases in (("memory", (":memory:", ":memory:")), ("file", files)):
        want, got = run(SQLITE, databases[0], sql), run(SQBYTE, databases[1], sql)
        if want != got:
            found.append(kind + "\n" + "\n".join(list(difflib.unified_diff(want, got, "sqlite", "sqbyte", lineterm=""))[:40]))
        if kind == "file" and run(SQLITE, databases[1], b"PRAGMA integrity_check;") != ["ok"]:
            found.append("integrity_check of the sqbyte file failed")
    return found


def main():
    paths = sys.argv[1:] or sorted(glob.glob(os.path.join(HERE, "cases", "*.sql")))
    directory = run_directory()
    failed = 0
    for path in paths:
        found = differences(path, directory)
        failed += bool(found)
        print("different" if found else "same     ", os.path.relpath(path))
        for text in found:
            print(text)
    shutil.rmtree(directory)
    sys.exit(1 if failed else 0)


main()
