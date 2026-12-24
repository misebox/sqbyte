"""ランダムな外部結合の結果を SQLite と比べる: fuzz_join.py SEED 件数"""
import random, shutil, subprocess, sys
from paths import SQBYTE, SQLITE, cli, run_directory
S=run_directory()+"/"
seed,n=int(sys.argv[1]),int(sys.argv[2]); r=random.Random(seed)
out=["create table t1(a,b);create table t2(a,c);create table t3(a integer primary key,d);create table t4(b,c,d);create table t5(a collate nocase,e);",
"create index i1 on t1(a);create index i2 on t2(c,a);create index i4 on t4(b,d);"]
cols={1:"ab",2:"ac",3:"ad",4:"bcd",5:"ae"}
for t in cols:
    for i in range(7):
        out.append(f"insert or ignore into t{t} values("+",".join(r.choice(["1","2","3","4","5","null"]) if not(t==5) else r.choice(["1","2","'x'","'X'","null"]) for _ in cols[t])+");")
def cond(ts):
    def col():
        t=r.choice(ts); return f"t{t}.{r.choice(cols[t])}"
    k=r.random()
    if k<.5: return f"{col()}={col()}"
    if k<.65: return f"{col()}{r.choice(['<','>','>=','<>'])}{r.randint(1,4)}"
    if k<.75: return f"{col()} is null"
    if k<.82: return f"{col()} in (1,2,{col()})"
    if k<.86: return r.choice(["0","1"])
    if k<.92: return f"exists(select 1 from t1 z where z.a={col()})"
    return f"({cond(ts)} or {cond(ts)})"
for i in range(n):
    ts=r.sample(list(cols),r.randint(2,4)); f=f"t{ts[0]}"; used=[ts[0]]; using=False
    for t in ts[1:]:
        used.append(t); j=r.choice(["join","left join","right join","full join","right join","full join"])
        k=r.random(); common=[c for c in cols[t] if any(c in cols[u] for u in used[:-1])]
        if common and k<.25:
            f+=f" {j} t{t} using({r.choice(common)})"; using=True
        elif k<.3: f+=f" natural {j} t{t}"; using=True
        else: f+=f" {j} t{t} on "+" and ".join(cond(used) for _ in range(r.randint(1,2)))
    sel="*" if r.random()<.6 else ",".join(f"t{t}.{c}" for t in ts for c in cols[t])
    w="" if r.random()<.4 else " where "+" and ".join(cond(ts) for _ in range(r.randint(1,2)))
    w2=r.choice([" order by "+",".join(str(x+1) for x in range(3))," limit 100",""])
    out.append(f"select '#{i}'; select * from (select {sel} from {f}{w});" if r.random()<.2 else f"select '#{i}'; select {sel} from {f}{w};")
open(S+"jf.sql","w").write("\n".join(out))
def run(p):
    o=subprocess.run([*cli(p),":memory:"],stdin=open(S+"jf.sql"),capture_output=True,text=True).stdout
    d={}
    for b in o.split("#")[1:]:
        h,*rows=b.split("\n"); d[int(h)]=sorted(x for x in rows if x)
    return d
a,b=run(SQLITE),run(SQBYTE)
bad=[i for i in range(n) if a.get(i)!=b.get(i)]
setup=[l for l in out if not l.startswith("select")]
def fails(i):
    q=[l for l in out if l.startswith(f"select '#{i}';")]
    e=subprocess.run([*cli(SQLITE),":memory:"],input="\n".join(setup+q),capture_output=True,text=True).stderr
    return "mbiguous" in e
bad=[i for i in bad if a.get(i) or not fails(i)]
print(seed,"bad",len(bad),"rows",sum(map(len,a.values())))
for i in bad[:3]:
    print([l for l in out if l.startswith(f"select '#{i}';")][0]); print(" want",a.get(i)[:6] if a.get(i) is not None else None,"\n got ",b.get(i)[:6] if b.get(i) is not None else None)
shutil.rmtree(S)
