"""ランダムなウィンドウ関数の問い合わせを SQLite と比べる: fuzz_window.py SEED 件数 表示数 [-e]"""
import random
import re
import shutil
import subprocess
import sys

from paths import SQBYTE, SQLITE, cli, run_directory

S = run_directory() + "/"
seed, n, show = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
r = random.Random(seed)
V = ["1", "2", "3", "4", "5", "10", "-3", "null", "null", "2.5", "7.25", "'a'", "'B'", "'b'", "'x'", "'12'", "x'61'", "0"]
setup = "create table t(id integer primary key,a,b,c text collate nocase,d int);"
for i in range(r.choice([12, 25, 40])):
    setup += f"insert into t values({i+1},{r.choice(V)},{r.choice('123')},{r.choice(V)},{r.choice(['1','2','3','5','8','null'])});"
setup += "create table u(x,y);insert into u values(1,2),(2,3),(3,null);"
E = ["a", "b", "c", "d", "id", "a+1", "b*2", "-d", "upper(c)", "id%3", "coalesce(a,0)"]


def order_term(one):
    e = r.choice(["a", "b", "d", "id", "c"] if one else ["a", "b", "c", "d", "id", "id%4", "-d"])
    return e + r.choice(["", "", " desc", " asc nulls last", " desc nulls first"] + ([] if one else [" collate nocase"]))


def order(one):
    return ",".join(order_term(one) for _ in range(1 if one else r.choice([1, 1, 2, 2, 3])))


def bound(k, u):
    return r.choice(["0", "1", "2", "3", "1+1"] + (["1.5", "0.5"] if u == "range" else [])) + " " + k


def frame():
    if r.random() < .35:
        return "", False
    u = r.choice(["rows", "range", "groups"])
    if r.random() < .2:
        f = u + " " + r.choice(["unbounded preceding", "current row", bound("preceding", u)])
    else:
        s = r.choice(["unbounded preceding", "current row", bound("preceding", u), bound("following", u)])
        f = f"{u} between {s} and " + r.choice(["unbounded following", "current row", bound("preceding", u), bound("following", u)])
    f += r.choice([""] * 5 + [" exclude no others", " exclude current row", " exclude group", " exclude ties"])
    return f, u == "range" and any(c.isdigit() for c in f)


UNIQUE = False
LAST = False


def win():
    global LAST
    f, one = frame()
    p = r.choice(["", "", "partition by b ", "partition by id%2,b ", "partition by c "])
    o = "" if (not UNIQUE and not one and r.random() < .15) else "order by " + order(one) + ("" if one or (not UNIQUE and r.random() < .4) else ",id")
    LAST = o.endswith("id")
    return f"({p}{o} {f})"


def func():
    e, e2 = r.choice(E), r.choice(E)
    f = r.choice(["row_number()", "rank()", "dense_rank()", "percent_rank()", "cume_dist()", f"ntile({r.randint(1,6)})",
                  f"lag({e})", f"lag({e},2)", f"lead({e},d,'z')", f"lead({e})", f"first_value({e})", f"last_value({e})",
                  f"nth_value({e},{r.randint(1,4)})"] + ["A"] * 9)
    if f == "A":
        f = r.choice([f"sum({e})", f"count({e})", "count(*)", f"total({e})", f"avg({e})", f"min({e})", f"max({e})", f"min({e})",
                      f"max({e})", f"group_concat({e})", f"group_concat({e},{e2})", "json_group_array(d)"])
        if r.random() < .2:
            f += f" filter (where {r.choice(['d>2','b=1','a is null','id%2'])})"
    return f


def query():
    k = r.random()
    named = " window w as " + win() if k < .2 else ""

    def w():
        return "w" if named and r.random() < .6 else win()
    if k > .9:
        g = r.choice(["sum(d)", "count(*)", "max(id)", "b"])
        o = r.choice(["b", "count(*),b", "sum(d),b"])
        return f"select b,{r.choice(['sum','max','count'])}({g}) over (order by {o}),rank() over (order by b desc),sum(d) from t group by b" + r.choice(["", " having count(*)>2"])
    global UNIQUE
    k2 = r.random()
    count = r.choice([1, 1, 2, 3])
    UNIQUE = count > 1 or k2 < .3 or bool(named)
    if named:
        named = " window w as " + win()
    named_unique = LAST

    def column():
        window = w()
        while True:
            f = func()
            unique = named_unique if window == "w" else LAST
            if not UNIQUE or unique or not re.match("row_n|ntile|la|lead|first|nth|group|json|min|max", f):
                return f"{f} over {window}"
    cols = [column() for _ in range(count)]
    cols = [c if r.random() < .85 else f"coalesce({c},0)||'_'||id" for c in cols]
    s = "select id,a," + ",".join(cols) + " from t" + r.choice(["", "", "", " where b<3", " join u on x=b", " left join u on x=d"]) + named
    k = k2
    if k < .3:
        s += " order by " + r.choice(["id", "3,id", "a,id desc", column() + ",id"])
    if k < .1:
        s += " limit 5 offset 2"
    elif k > .93:
        s = f"select * from ({s}) where id%3=1"
    elif k > .88:
        s = f"select id,(select {func().replace('id','x').replace('a','y')} over (order by x,y) from (select x,y,y c,x d,t.b b,x id,y a from u) where x<=t.b limit 1) from t order by id" if False else f"select id,(select sum(x) over (order by x) from u where x<=t.b order by x desc limit 1) from t order by id"
    return s


Q = [query() for _ in range(n)]
with open(S + "wz.sql", "w") as out:
    out.write(setup + "\n" + "\n".join(f"select '#{i}';{x};" for i, x in enumerate(Q)))


def run(program):
    x = subprocess.run([*cli(program), ":memory:"], stdin=open(S + "wz.sql", "rb"), capture_output=True)
    d = {}
    for b in ("\n" + x.stdout.decode(errors="replace")).split("\n#")[1:]:
        h, _, rows = b.partition("\n")
        d[int(h)] = rows
    return d, x


def norm(s):
    out = []
    for f in s.replace("\n", "|\n|").split("|"):
        try:
            out.append("%.10g" % float(f) if "." in f or "e" in f else f)
        except ValueError:
            out.append(f)
    return out


(a, xa), (b, xb) = run(SQLITE), run(SQBYTE)
bad = [i for i in range(n) if norm(a.get(i, "")) != norm(b.get(i, "?"))]
print(seed, "bad", len(bad), "exit", xb.returncode, "nonempty", sum(1 for x in a.values() if x), "errors", xa.stderr.count(b"rror"), xb.stderr.count(b"rror"))
for i in bad[:show]:
    print("--", Q[i])
    print(" want", repr(a.get(i))[:400])
    print(" got ", repr(b.get(i))[:400])
if "-e" in sys.argv:
    print(xb.stderr.decode()[:1500])
    print(xa.stderr.decode()[:600])
shutil.rmtree(S)
