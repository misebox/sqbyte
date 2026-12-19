"""ランダムな JSON とパスで、関数の結果を SQLite と比べる: fuzz_json.py SEED 件数 表示数"""
import json,random,subprocess,sys
from paths import SQBYTE, SQLITE, WORK
S=WORK+"/"
seed,n=int(sys.argv[1]),int(sys.argv[2]); r=random.Random(seed)
K=["a","b","c","a b","x.y","é","k\"q","a\\b","","\n","A1","_u"]
def val(d):
    k=r.random()
    if d>0 and k<.3: return [val(d-1) for _ in range(r.randint(0,3))]
    if d>0 and k<.65: return {r.choice(K):val(d-1) for _ in range(r.randint(0,4))}
    return r.choice([None,True,False,0,-5,12345678901,1.5,-0.25,1e30,"","s","[1]","q\"'\\","é😀","\t\n/","null"])
def text(v): 
    t=json.dumps(v,ensure_ascii=r.random()<.5,indent=r.choice([None,None,1]))
    return t
def path():
    p="$"
    for _ in range(r.choice([0,1,1,2,2,3])):
        k=r.random()
        if k<.35: p+="["+r.choice(["0","1","2","#","#-1","#-2","9"])+"]"
        elif k<.8: p+="."+r.choice(["a","b","c","A1","_u"])
        else: p+='."'+r.choice(["a b","x.y","é",'k\\"q',"a\\\\b","","a"])+'"'
    if r.random()<.04: p=r.choice(["a","$.","$[","$[x]","$a","","$.a[","$[#-]","$[#x]",'$."a'])
    return p
def q(s): return "'"+s.replace("'","''")+"'"
def sqlv():
    return r.choice(["1","null","2.5","'t'","'[1]'","json('[1,{}]')","json_object('z',1)","json_extract('{\"p\":[1]}','$.p')","''"])
out=[]
for i in range(n):
    d=q(text(val(3))); p,p2=q(path()),q(path())
    f=r.choice(["json({d})","json_extract({d},{p})","json_extract({d},{p},{p2})","{d}->{p}","{d}->>{p}","json_set({d},{p},{v})","json_insert({d},{p},{v},{p2},{v2})","json_replace({d},{p},{v})","json_remove({d},{p},{p2})","json_remove({d},{p})","json_type({d},{p})","json_array_length({d},{p})","json_patch({d},{d2})","json_pretty({d})","json_array_insert({d},{p},{v})","json_array({v},json({d}),{d})","json_object('k',json_extract({d},{p}),'j',{v})","json_valid({d})","{d}->>{k}","json_quote(json_extract({d},{p}))"])
    e=f.replace("{d}",d).replace("{p}",p).replace("{p2}",p2).replace("{v}",sqlv()).replace("{v2}",sqlv()).replace("{d2}",q(text(val(3)))).replace("{k}",r.choice(["0","1","-1","'a'","'a b'","'[0]'","'x.y'"]))
    if r.random()<.15:
        t=r.choice(["json_tree","json_each"]); c="key,value,type,atom,fullkey,path"
        out.append(f"select '#{i}';select {c} from {t}({d}"+(f",{p}" if r.random()<.5 else "")+");")
    else: out.append(f"select '#{i}';select {e},typeof({e});")
open(S+"jz.sql","w").write("\n".join(x.replace("\n"," ") for x in out))
def run(p):
    x=subprocess.run([p,":memory:"],stdin=open(S+"jz.sql","rb"),capture_output=True); o=x.stdout.decode(errors="replace")
    d={}
    for b in ("\n"+o).split("\n#")[1:]:
        h,_,rows=b.partition("\n"); d[int(h)]=rows
    return d,x.returncode
(a,_),(b,c)=run(SQLITE),run(SQBYTE)
bad=[i for i in range(n) if a.get(i)!=b.get(i)]
print(seed,"bad",len(bad),"exit",c,"nonempty",sum(1 for x in a.values() if x))
for i in bad[:int(sys.argv[3])]: print(out[i][:500]); print(" want",repr(a.get(i))[:300]); print(" got ",repr(b.get(i))[:300])
