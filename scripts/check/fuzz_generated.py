"""生成列 (と WITHOUT ROWID) の乱数比較: fuzz_generated.py SEED 件数 表示数 [--without-rowid]"""
import os, random, shutil, subprocess, sys

from paths import SQBYTE as OWN, SQLITE as REF, cli, run_directory

WITHOUT = '--without-rowid' in sys.argv

def run(binary, path, sql):
    p = subprocess.run([*cli(binary), path], input=sql, capture_output=True, text=True, timeout=60)
    return p.stdout, p.returncode, p.stderr

def literal(r):
    return r.choice(['NULL', '0', '1', '2', '3', '-5', '2.5', '7.0', "'a'", "'b'", "'12'", "x'61'", "'A'", '100', '1e3'])

def schema(r):
    base = ['a', 'b', 'c'][:r.randint(2, 3)]
    columns, known = [], list(base)
    for name in base:
        kind = r.choice(['', ' INT', ' TEXT', ' REAL', ' NUMERIC', ' BLOB'])
        extra = r.choice(['', '', '', ' DEFAULT 5', " COLLATE NOCASE", ' NOT NULL DEFAULT 9'])
        columns.append(name + kind + extra)
    for name in ['g', 'h', 'i'][:r.randint(0 if WITHOUT else 1, 3)]:
        x, y = r.choice(known), r.choice(known)
        expr = r.choice([f'{x}+{y}', f'{x}||{y}', f'typeof({x})', f'coalesce({x},{y})', f'{x}', f'abs({x})', f'{x}<{y}', f'CAST({x} AS TEXT)', f'length({x})'])
        kind = r.choice(['', ' INT', ' TEXT', ' REAL'])
        columns.append(f"{name}{kind} {r.choice(['AS', 'GENERATED ALWAYS AS'])} ({expr}) {r.choice(['', 'STORED', 'VIRTUAL', 'VIRTUAL'])}" + r.choice(['', '', '', ' NOT NULL', f" CHECK({name} IS NOT 'zz')"]))
        known.append(name)
    r.shuffle(columns)
    tail = ''
    if WITHOUT:
        key = r.sample(base, r.randint(1, len(base)))
        columns.append('PRIMARY KEY(' + ','.join(k + r.choice(['', '', ' DESC', ' COLLATE NOCASE']) for k in key) + ')' + r.choice(['', '', ' ON CONFLICT REPLACE']))
        tail = ' WITHOUT ROWID'
    if r.random() < 0.3:
        columns.append('UNIQUE(' + ','.join(r.sample(known, r.randint(1, 2))) + ')')
    return base, known, f"CREATE TABLE t({', '.join(columns)}){tail};"

def case(seed):
    r = random.Random(seed)
    base, known, create = schema(r)
    sql = [create]
    def where():
        c = r.choice(known)
        return r.choice([f"{c} = {literal(r)}", f"{c} > {literal(r)}", f"{c} IN ({literal(r)}, {literal(r)})", f"{c} IS NULL", f"{c} BETWEEN {literal(r)} AND {literal(r)}",
                         f"{c} = {literal(r)} AND {r.choice(known)} < {literal(r)}"])
    def insert():
        verb = r.choice(['INSERT', 'INSERT', 'REPLACE', 'INSERT OR IGNORE'])
        rows = ', '.join('(' + ', '.join(literal(r) for _ in base) + ')' for _ in range(r.randint(1, 4)))
        return f"{verb} INTO t({', '.join(base)}) VALUES {rows}"
    def index(n):
        parts = ', '.join(r.choice(known) + r.choice(['', '', ' DESC', ' COLLATE NOCASE']) for _ in range(r.randint(1, 2)))
        return f"CREATE {r.choice(['', '', '', 'UNIQUE '])}INDEX i{n} ON t({parts})" + r.choice(['', '', f" WHERE {r.choice(known)} IS NOT NULL"]) + ';'
    everything = ', '.join(f'quote({c})' for c in known)
    for n in range(r.randint(0, 2)):
        sql.append(index(n))
    if r.random() < 0.3:
        timing = r.choice(['BEFORE', 'AFTER'])
        sql.append('CREATE TABLE log(x, y);')
        sql.append(f"CREATE TRIGGER tr {timing} {r.choice(['INSERT', 'UPDATE', 'DELETE'])} ON t BEGIN INSERT INTO log VALUES('{timing}', (SELECT count(*) FROM t)); END;")
    for n in range(r.randint(4, 14)):
        k = r.random()
        if k < 0.45:
            sql.append(insert() + r.choice(['', '', f' RETURNING {everything}']) + ';')
        elif k < 0.6:
            target = ', '.join(f'{c} = {r.choice([literal(r), r.choice(known)])}' for c in r.sample(base, r.randint(1, 2)))
            # 複数行の更新は処理順で結果が変わるので、一意制約に当たらない限り比べられる
            sql.append(f"UPDATE {''}t SET {target} WHERE {where()};")
        elif k < 0.68:
            sql.append(f'DELETE FROM t WHERE {where()};')
        elif k < 0.72:
            sql.append(index(10 + n))
        elif k < 0.75:
            sql.append(f"ALTER TABLE t ADD COLUMN n{n} AS ({r.choice(known)} || 'z');")
        elif k < 0.77:
            sql.append('VACUUM;')
        elif k < 0.80:
            sql.append(insert() + f" ON CONFLICT DO UPDATE SET {r.choice(base)} = excluded.{r.choice(known)};")
        elif k < 0.9:
            sql.append(f'SELECT {everything} FROM t WHERE {where()} ORDER BY {everything};')
        else:
            x, y = r.choice(known), r.choice(known)
            sql.append(f"SELECT quote(p.{x}), quote(q.{y}) FROM t p {r.choice(['JOIN', 'LEFT JOIN', 'FULL JOIN'])} t q ON p.{x} = q.{y} ORDER BY 1, 2;")
    sql.append(f'SELECT {everything} FROM t ORDER BY {everything};')
    if 'CREATE TABLE log' in ' '.join(sql):
        sql.append('SELECT count(*) FROM log;')
    sql.append('PRAGMA integrity_check;')
    return '\n'.join(sql)

def normalize(text):
    return ['Error' if 'rror' in line else line for line in text.splitlines()]

def main():
    seed, count, shown = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    directory = run_directory()
    different = 0
    for n in range(count):
        sql = case(seed * 1000000 + n)
        paths = [f'{directory}/{name}.db' for name in ('ref', 'own')]
        for path in paths:
            for suffix in ('', '-journal', '-wal', '-shm'):
                if os.path.exists(path + suffix): os.unlink(path + suffix)
        results = []
        for binary, path in zip((REF, OWN), paths):
            results.append(run(binary, path, sql))
        problems = []
        if results[1][1] < 0: problems.append('crash ' + results[1][2][:1500])
        if normalize(results[0][0]) != normalize(results[1][0]): problems.append('output')
        # 互いの DB ファイルを相手が読めるか
        check = 'PRAGMA integrity_check;'
        a, b = run(REF, paths[1], check), run(OWN, paths[0], check)
        if a[0].strip() != 'ok': problems.append('reference says: ' + a[0] + a[2])
        if b[0].strip() != 'ok': problems.append('own says: ' + b[0] + b[2])
        if problems:
            different += 1
            if different <= shown:
                print('=====', seed * 1000000 + n, problems)
                print(sql)
                print('-- ref'); print(results[0][0] + results[0][2])
                print('-- own'); print(results[1][0] + results[1][2])
    shutil.rmtree(directory)
    print(f'seed {seed}: {different}/{count} different')

main()
