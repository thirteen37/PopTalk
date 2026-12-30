# Option A, choices only when the app gives up: how often the wanted result is offered, per half. Prints counts only.
from policy import *
n=sys.argv[1]; c=conf(CFG["+ sound-alikes"])
m={}
for i in odd: a,b=train([j for j in odd if j!=i],*c); m[i]=ranked(i,a,b,*c)
a,b=train(odd,*c); m.update({i:ranked(i,a,b,*c) for i in even}); o=[]
for ids in(odd,even):
    t=tally(ids,m)[0]; G=[i for i in ids if not K[i]["good"] and app(i) is None]; hit=0;shown=0
    for i in G:
        f=new[i].get("offer"); u=[y for y in m[i][1] if not(f and n_(f) in applied(K[i]["sel"],y[1],y[2]))][:3 if f else 4]
        hit+=bool(f and wok(i,f)) or any(result_ok(K[i],x,y) for _,x,y in u); shown+=bool(u or f)
    o.append(f"A offered {hit} of {len(G)} (shown {shown}); alone old {t['old']} top1 {t['t1']} top4 {t['t4']} of {t['n']}")
T=sorted(sum(r["t"]) for r in F.values() if "t" in r)
print(f"{n:34} odd {o[0]} | EVEN {o[1]} | {T[len(T)//2]*1000:.0f} ms")
if len(sys.argv)>2: print("  old",dict(zip(OF,a.round(2).tolist())),"new",dict(zip(NF+["same"],b.round(2).tolist())))
