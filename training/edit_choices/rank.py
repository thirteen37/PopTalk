# Weights (a softmax over the candidates of one edit, L2) and the ranking of (old word, new word) pairs.
import json,os,sys,re
import numpy as np
from features import applied,low,sq,S
K=json.load(open(S+"/key.json")); F={r["id"]:r for r in json.load(open(os.environ.get("F2",S+"/f2.json")))}
OF=["exact","smax","smean","ctc","words"]; NF=["share","main","smax","smean","ctc","freq","ctx"]
def result_ok(k,x,y):
    if low(k["sel"]) in [low(w) for w in k["want"]]:
        s=k["sel"]; w=[re.sub(r"\s+"," ",a.strip()) for a in k["want"]]
        return any(re.sub(r"\s+"," ",(s[:a.start()]+y+s[a.end():]).strip()) in w for a in re.finditer(re.escape(x),s))
    return any(o in [low(w) for w in k["want"]] for o in applied(k["sel"],x,y))
def fit(groups,n,l2=.5,it=3000,lr=.05):
    w=np.zeros(n)
    for _ in range(it):
        g=-l2*w
        for X,t in groups:
            p=X@w; p=np.exp(p-p.max()); p/=p.sum(); q=p*t; q/=q.sum(); g+=(q-p)@X
        w+=lr*g/max(1,len(groups))
    return w
def oldX(r,keep=OF): return np.array([[o[f] if f in keep else 0 for f in OF] for o in r["old"]],float)
def ncand(r,srcs): return [n for n in r["new"] if set(n["src"])&srcs]
def newX(r,c,x,keep): return np.array([[n[f] if f in keep else 0 for f in NF]+[float(sq(n["y"])==sq(x))] for n in c],float)
def train(ids,srcs,ko,kn):
    go=[];gn=[]
    for i in ids:
        r=F[i];k=K[i]
        if not r["change"]: continue
        tx={sq(x) for x,_ in r["truth"]}; t=np.array([sq(o["x"]) in tx for o in r["old"]],float)
        if t.any() and not t.all(): go.append((oldX(r,ko),t))
        c=ncand(r,srcs)
        for x in dict.fromkeys(x for x,_ in r["truth"]):
            cc=[n for n in c if n["y"]!=x]; t=np.array([result_ok(k,x,n["y"]) for n in cc],float)
            if len(cc) and t.any() and not t.all(): gn.append((newX(r,cc,x,kn),t))
    return fit(go,len(OF)),fit(gn,len(NF)+1)
def ranked(i,wo,wn,srcs,ko,kn,nx=4):
    r=F[i]
    if not r["change"]: return [],[]
    ls=lambda v:v-np.logaddexp.reduce(v)
    so=ls(oldX(r,ko)@wo); od=np.argsort(-so); out=[]
    for j in od[:nx]:
        x=r["old"][j]["x"]; c=[n for n in ncand(r,srcs) if n["y"]!=x]
        if c: out+=[(so[j]+s,x,n["y"]) for s,n in zip(ls(newX(r,c,x,kn)@wn),c)]
    out.sort(reverse=True); seen=set(); u=[]
    for s,x,y in out:
        if (sq(x),sq(y)) not in seen: seen.add((sq(x),sq(y))); u.append((s,x,y))
    return [r["old"][j]["x"] for j in od],u
odd=[i for i,k in K.items() if k["n"]%2]; even=[i for i,k in K.items() if not k["n"]%2]
CFG={"+ sound-alikes":({"hear","alt","ctx","lex"},["ctx"],[])}
BASE=["share","main","smax","smean","ctc","freq"]
def conf(c):
    srcs,a,o=c; kn=[b for b in BASE+a if not("-ctc" in a and b=="ctc")]; ko=[b for b in OF+o if not("-ctc" in a and b=="ctc")]; return srcs,ko,kn
def tally(ids,m):
    R=[]
    for g in(0,1):
        G=[i for i in ids if K[i]["good"]==g]; h=dict(n=len(G),old=0,t1=0,t3=0,t4=0)
        for i in G:
            od,u=m[i]; tx={sq(x) for x,_ in F[i]["truth"]}; h["old"]+=bool(od) and sq(od[0]) in tx
            ok=[result_ok(K[i],x,y) for _,x,y in u[:4]]; h["t1"]+=any(ok[:1]); h["t3"]+=any(ok[:3]); h["t4"]+=any(ok)
        R.append(h)
    return R
