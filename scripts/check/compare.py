"""SQLite の .test から取り出した SQL を SQLite と sqbyte で実行し、ブロックごとに比べる。

使い方: compare.py [--update] [テスト名...]

テスト名を省くと names.txt の全てを比べる。違いは tmp/check/report.txt に書き、
known-differences.txt にない違いを表示する。--update は known-differences.txt を
今の結果で置き換える。先に setup.sh を実行しておく。
"""
import concurrent.futures
import functools
import os
import re
import shutil
import subprocess
import sys

from paths import HERE, SQLITE_DIRECTORY, WORK, run_directory

TESTS = os.path.join(SQLITE_DIRECTORY, "test")
RECORD = os.path.join(SQLITE_DIRECTORY, "record")
CORPUS = os.path.join(WORK, "corpus")
REPLAY_PREFIX = os.path.join(WORK, "replay")
REPLAY = os.path.join(REPLAY_PREFIX, "bin", "replay")
REPORT = os.path.join(WORK, "report.txt")
KNOWN = os.path.join(HERE, "known-differences.txt")
UNSUPPORTED = re.compile(r"not supported|not support", re.I)
EXPLAIN = re.compile(r"\bEXPLAIN\s+QUERY\s+PLAN\b", re.I)


def blocks(path):
    result, key = {}, None
    with open(path, errors="replace") as f:
        for line in f:
            if re.match(r"# \d+$", line):
                key = int(line[2:])
                result[key] = []
            elif key is not None:
                result[key].append(line.rstrip("\n"))
    return result


def plan(lines):
    """EXPLAIN QUERY PLAN の行を、木の深さと detail にする。id と notused は SQLite の内部の値なので比べない"""
    depth, result = {}, []
    for line in lines:
        fields = line.split("|", 3)
        if len(fields) < 4 or not all(field.isdigit() for field in fields[:3]):
            result.append(line)
            continue
        depth[fields[0]] = depth.get(fields[1], -1) + 1
        result.append("  " * depth[fields[0]] + fields[3])
    return result


def run(command, output, seconds, directory):
    with open(output, "wb") as f:
        try:
            p = subprocess.run(command, stdout=f, stderr=subprocess.PIPE, timeout=seconds, cwd=directory)
            return p.returncode, p.stderr.decode(errors="replace")
        except subprocess.TimeoutExpired:
            return "timeout", ""


def one(name, run_work):
    base = os.path.join(CORPUS, name)
    # テストが作る DB ファイルは、テストごとのディレクトリーに置く
    work = os.path.join(run_work, name)
    os.mkdir(work)
    if not os.path.exists(base + ".expected"):
        try:
            subprocess.run(["/usr/bin/tclsh", os.path.join(HERE, "extract.tcl"), os.path.join(TESTS, name + ".test"), base + ".sql"], timeout=30, capture_output=True, cwd=work)
        except subprocess.TimeoutExpired:
            pass
        if run([RECORD, base + ".sql"], base + ".expected", 30, work)[0] != 0:
            # 途中までの期待値を残すと、次の実行で正しい期待値として使ってしまう
            os.remove(base + ".expected")
            return name, None
    actual_path = os.path.join(work, "actual")
    code, err = run([REPLAY, base + ".sql"], actual_path, 120, work)
    expected, actual = blocks(base + ".expected"), blocks(actual_path)
    texts = open(base + ".sql", errors="replace").read().split("--==")
    same = diff = tainted = 0
    found = []
    broken = False
    for i, text in enumerate(texts):
        if text.startswith("reset"):
            broken = False
            text = text[5:]
        number = i + 1
        if number not in expected:
            continue
        got = actual.get(number)
        if got is None or (code != 0 and number == max(actual)):
            tainted += 1
            continue
        if any(UNSUPPORTED.search(line) for line in got if line.startswith("Error")):
            broken = True
        if EXPLAIN.search(text):
            got, expected[number] = plan(got), plan(expected[number])
        if got == expected[number]:
            same += 1
        elif broken:
            tainted += 1
        else:
            diff += 1
            found.append((number, text.strip(), expected[number], got))
    return name, (same, diff, tainted, code, err[-1500:], found)


def main():
    arguments = [a for a in sys.argv[1:] if a != "--update"]
    names = arguments or open(os.path.join(HERE, "names.txt")).read().split()
    os.makedirs(CORPUS, exist_ok=True)
    subprocess.run(["zig", "build", "-Doptimize=safe", "-p", REPLAY_PREFIX], cwd=os.path.join(HERE, "replay"), check=True)

    run_work = run_directory()
    total = [0, 0, 0]
    rows = []
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        for name, result in pool.map(functools.partial(one, run_work=run_work), names):
            if result is None:
                continue
            same, diff, tainted, code, err, found = result
            for i, n in enumerate((same, diff, tainted)):
                total[i] += n
            rows.append((name, code, err, found))
    shutil.rmtree(run_work)
    print("same", total[0], "diff", total[1], "after-unsupported", total[2])

    texts = {}
    with open(REPORT, "w") as f:
        for name, code, err, found in rows:
            if code != 0:
                f.write(f"@@ {name} EXIT {code}\n{err}\n")
            for number, text, want, got in found:
                key = f"{name} #{number}"
                texts[key] = f"== {key}\n{text[:600]}\n-- want {want[:6]}\n-- got  {got[:6]}\n"
                f.write(texts[key])
    print("crash:", [(name, code) for name, code, _, _ in rows if code != 0])

    if "--update" in sys.argv:
        with open(KNOWN, "w") as f:
            f.write("".join(key + "\n" for key in sorted(texts)))
        return
    known = set(open(KNOWN).read().splitlines())
    compared = {name for name, _, _, _ in rows}
    new = [key for key in texts if key not in known]
    gone = [key for key in known if key.split(" #")[0] in compared and key not in texts]
    print("known", len(known), "new", len(new), "gone", len(gone))
    for key in new[:20]:
        print(texts[key])
    for key in sorted(gone)[:20]:
        print("gone:", key)
    sys.exit(1 if new else 0)


main()
