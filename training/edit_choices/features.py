# Features of every old-word span and new-word candidate of each edit -> f2.json. DROP=a,b leaves parts out (README.md).
from sound import *
import sound as ac
L=lambda f:{(d:=json.loads(l))["id"]:d for l in open(f"{S}/{f}")}
low=lambda s:re.sub(r"\s+"," ",s.strip()).lower()
def spanpos(sel):
    m=list(re.finditer(r"[\w'’]+(?:[.\-/][\w'’]+)*|[^\w\s.,?!;:\"()]+",sel)); return [(m[i].start(),m[j].end(),j-i+1) for i in range(len(m)) for j in range(i,min(i+3,len(m)))]
def applied(sel,x,y):  # results of changing x to y: each place, and all of them
    ps=[(a,b) for a,b,_ in spanpos(sel) if sel[a:b]==x]; out=[sel[:a]+y+sel[b:] for a,b in ps]
    if len(ps)>1:
        s=sel
        for a,b in reversed(ps): s=s[:a]+y+s[b:]
        out.append(s)
    return [low(o) for o in out]
def truex(sel,want):  # smallest spans that hold the whole difference
    best=[];n=9
    for a,b,k in spanpos(sel):
        for w in want:
            lw=w.strip(); s=sel
            if len(lw)>=a+len(s)-b and low(lw).startswith(low(s[:a])) and low(lw).endswith(low(s[b:])) and lw[a:len(lw)-(len(s)-b)].strip():
                if k<n: best,n=[],k
                if k==n: best.append((s[a:b],lw[a:len(lw)-(len(s)-b)].strip()))
    return list(dict.fromkeys(best))
DROP=set(filter(None,os.environ.get("DROP","").split(",")))
VAR=["plain","slow","fast","silence"]; ENG=["v2","v3","ultra"]
def work(i):
    if ac.G is None:
        ac.G=dict(K=json.load(open(S+"/key.json")),H=L("heard.jsonl"),P=L("perturb.jsonl"),A=L("all.jsonl"),E=L("e.jsonl"),M=L("lpv/tile.jsonl")); pair(np.zeros((3,1025)),"a","b"); sim("ab","ac")
    G=ac.G; k=G["K"][i]; sel=k["sel"]; m=G["M"][i]
    tile="raw" if "tile" in DROP else "tile"
    lp=np.fromfile(f"{S}/lpv/{tile}/{i}.f32",np.float32).reshape(-1,1025).astype(np.float64)
    if m["copies"]>1 and tile=="tile": j=m["copies"]//2; lp=lp[j*m["period"]:(j+1)*m["period"]]
    t0=time.time()
    main=[p for p in map(parts,G["H"][i]["texts"]) if p]; extra=[p for v,t in zip(VAR,G["P"][i]["texts"]) if v not in DROP for e,p in zip(ENG,map(parts,t)) if p and "x"+e not in DROP]
    r=dict(id=i,truth=truex(sel,k["want"]),change=len(main)+len(extra)>0)
    if not r["change"]: return r
    bm=[] if "beam" in DROP else [p for p in map(parts,beam(lp)) if p]
    hx=[p[0] for p in main+extra]; ys=[written(p[1]) for p in main+extra]; hmain=[written(p[1]) for p in main]
    sp=list(dict.fromkeys(sel[a:b] for a,b,_ in spanpos(sel)))
    ss={x:[sim(x,h) for h in hx] for x in sp}; pick=sorted(sp,key=lambda x:-max(ss[x])-np.mean(ss[x]))[:30]
    top=list(dict.fromkeys(ys))[:4]; cx={x:0. if "ctc" in DROP else max(pair(lp,x,y) for y in top) for x in pick}; mc=max(cx.values())
    r["old"]=[dict(x=x,exact=np.mean([sq(x)==sq(h) for h in hx]),smax=max(ss[x]),smean=float(np.mean(ss[x])),ctc=max(-3,(cx[x]-mc)/10),words=len(x.split())-1) for x in pick]
    t1=time.time(); src={}
    def add(ws,n):
        for w in ws:
            w=(w or "").strip(" .,?!\"'")
            if w: src.setdefault(w,[]); n in src[w] or src[w].append(n)
    add(hmain,"hear"); add([written(p[1]) for p in extra]+[written(p[1]) for p in bm],"alt")
    base=list(dict.fromkeys(ys)); pool=set() if "ctx" in DROP else (set() if "vocab" in DROP else set(G["E"][i].get("boost") or [])|set(G["A"][i]["vocabulary"]))|(set() if "screen" in DROP else set(words(G["A"][i]["ax"][-4000:]+" "+G["A"][i]["ocr"][:3000])))|(set() if "sel" in DROP else set(words(sel)))
    S2=lambda w:max(sim(w,b) for b in base)
    add(sorted([w for w in pool if len(w)>1 and S2(w)>=.6],key=lambda w:(-S2(w),w))[:40],"ctx")
    add([] if "lex" in DROP else sorted({w for b in base[:4] if " " not in b for w in near(b)},key=lambda w:(-S2(w),w))[:60],"lex")
    bx=max(cx,key=cx.get); bh=max(set(hx),key=hx.count); cy={y:0. if "ctc" in DROP else max(pair(lp,bx,y),pair(lp,bh,y)) for y in src}; mc=max(cy.values())
    r["new"]=[dict(y=y,src=s,share=np.mean([sq(y)==sq(h) for h in ys]),main=np.mean([sq(y)==sq(h) for h in hmain]) if hmain else 0,smax=S2(y),smean=float(np.mean([sim(y,b) for b in ys])),ctc=max(-3,(cy[y]-mc)/10),freq=wordfreq.zipf_frequency(y,"en")/8,ctx=float("ctx" in s)) for y,s in src.items()]
    r["t"]=[t1-t0,time.time()-t1]; return r
if __name__=="__main__":
    from multiprocessing import Pool
    K=json.load(open(S+"/key.json"))
    with Pool(2) as p: out=p.map(work,list(K),chunksize=3)
    json.dump(out,open(os.environ.get("F2",S+"/f2.json"),"w"),default=float)
    for g in(0,1):
        R=[r for r in out if K[r["id"]]["good"]==g]; print("good" if g else "fail",len(R),"change",sum(r["change"] for r in R),"one-span truth",sum(bool(r["truth"]) for r in R))
        ok=lambda r,ys:any(sq(y)==sq(t) for _,t in r["truth"] for y in ys)
        for s in("hear","alt","ctx","lex"): print("  wanted in",s,sum(ok(r,[n["y"] for n in r.get("new",[]) if s in n["src"]]) for r in R))
        print("  any",sum(ok(r,[n["y"] for n in r.get("new",[])]) for r in R),"pool",np.mean([len(r["new"]) for r in R if "new" in r]))
    q=sorted(sum(r["t"]) for r in out if "t" in r); print("s p50 p90",q[len(q)//2],q[int(.9*len(q))])
