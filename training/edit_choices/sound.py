# Sound scores under the boost CTC model, and parsing and comparing what was heard. No history text here.
import json,os,re,sys,time
import numpy as np
from numba import njit
from tokenizers import Tokenizer
import wordfreq
S=os.environ.get("EDIT_CHOICES_DATA") or os.path.join(os.path.dirname(os.path.abspath(__file__)),"../out/edit-choices")
D=os.path.expanduser("~/Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml/")
T=Tokenizer.from_file(D+"tokenizer.json"); V=json.load(open(D+"vocab.json")); P=[V[str(i)] for i in range(len(V))]
@njit
def ctc(lp,ids,blank):
    n=2*len(ids)+1; ext=np.full(n,blank); ext[1::2]=ids
    a=np.full(n,-1e30); a[0]=lp[0,blank]
    if n>1:a[1]=lp[0,ext[1]]
    for t in range(1,lp.shape[0]):
        p=a.copy()
        for s in range(n):
            v=p[s]
            if s>0:v=np.logaddexp(v,p[s-1])
            if s>1 and ext[s]!=blank and ext[s]!=ext[s-2]:v=np.logaddexp(v,p[s-2])
            a[s]=v+lp[t,ext[s]]
    return np.logaddexp(a[-1],a[-2]) if n>1 else a[0]
enc={}
def ids(s):
    if s not in enc: enc[s]=np.array(T.encode(s,add_special_tokens=False).ids or [0],dtype=np.int64)
    return enc[s]
def spoken(w):
    w=re.sub(r"[^\w' /-]","",w).replace("/"," slash ").replace("-"," ").strip(); out={w,w.lower()}
    c=re.sub(r"\W","",w)
    if 2<=len(c)<=5 and c.isalpha() and (c.isupper() or wordfreq.zipf_frequency(c,"en")<3.5): out|={" ".join(c.upper())," ".join(c.lower())}
    return [re.sub(r"\s+"," ",x) for x in out if x.strip()]
def pair(lp,x,y,blank=1024):
    return max(ctc(lp,ids(f"Change {a} to {b}."),blank) if d else ctc(lp,ids(f"Change {a} to {b}"),blank) for a in spoken(x) for b in spoken(y) for d in(0,1)) if spoken(x) and spoken(y) else -1e9
words=lambda s:re.findall(r"[\w'’]+(?:[.\-/][\w'’]+)*",s)
sq=lambda s:re.sub(r"[^a-z0-9]","",s.lower())
CH=re.compile(r"^(?:.*?\b(?:changed?|replaced?|swap(?:ped)?|hinge|inch)\s+(?:the\s+word\s+)?(.+?)\s+(?:to|with|into|for|through)|(.+?)\s+should\s+be)\s+(\S.*)$",re.I|re.S)
def parts(t):
    m=CH.match(t.strip()); return None if not m else ((m[1] or m[2]).strip(" .,?!"),m[3].strip(" .,?!"))
def written(y):  # letters and "capital" to the word they spell
    w=y.replace(","," ").replace("."," ").replace("-"," ").split(); l=[x for x in w if x.lower() not in("capital","all","caps","space")]
    if l and all(len(x)<=2 for x in l) and sum(len(x)==1 for x in l)>=1 and len(l)>=2: j="".join(l); return j.upper() if len(j)<=4 else j.capitalize()
    return y
def fold(s):
    s=re.sub(r"c(?=[eiy])","s",sq(s)).replace("ck","k").replace("c","k").replace("ph","f").replace("x","ks").replace("qu","kw").replace("q","k").replace("z","s"); return s
def skel(s):
    o=""
    for i,c in enumerate(s):
        if i==0 or (c not in "aeiouyhw" and o[-1]!=c): o+=c
    return o
@njit
def lev(a,b):
    r=np.arange(len(b)+1)
    for i in range(len(a)):
        p=r[0]; r[0]=i+1
        for j in range(len(b)):
            q=r[j+1]; r[j+1]=min(q+1,r[j]+1,p+(a[i]!=b[j])); p=q
    return r[-1]
arr=lambda s:np.frombuffer(s.encode("latin1","ignore") or b" ",dtype=np.uint8)
def sim(a,b):
    f,g=fold(a),fold(b)
    if not f or not g: return 0
    r=lambda p,q:1-lev(arr(p),arr(q))/max(len(p),len(q))
    return max(r(f,g),(r(f,g)+r(skel(f),skel(g)))/2)
LEX=[w for w in wordfreq.top_n_list("en",30000) if w.isalpha() and len(w)>1]+["i","a"]
LF=[(w,fold(w)) for w in LEX]
def near(h,k=40):
    f=fold(h); 
    if not f: return []
    n=len(f); out=[]
    for w,g in LF:
        if abs(len(g)-n)>max(1,n*.5): continue
        s=1-lev(arr(f),arr(g))/max(n,len(g))
        if s>=.4: out.append((s,w))
    return [w for _,w in sorted(out,reverse=True)[:150]]
def beam(lp,width=40,blank=1024,top=12):
    B={():(0.0,-1e30)}
    for t in range(lp.shape[0]):
        c=np.argsort(-lp[t])[:top]; N={}
        for pre,(pb,pn) in B.items():
            tot=np.logaddexp(pb,pn)
            for k in c:
                k=int(k); l=float(lp[t,k])
                if k==blank: a,b=N.get(pre,(-1e30,-1e30)); N[pre]=(np.logaddexp(a,tot+l),b)
                elif pre and pre[-1]==k:
                    a,b=N.get(pre,(-1e30,-1e30)); N[pre]=(a,np.logaddexp(b,pn+l))
                    q=pre+(k,); a,b=N.get(q,(-1e30,-1e30)); N[q]=(a,np.logaddexp(b,pb+l))
                else:
                    q=pre+(k,); a,b=N.get(q,(-1e30,-1e30)); N[q]=(a,np.logaddexp(b,tot+l))
        B=dict(sorted(N.items(),key=lambda e:-np.logaddexp(*e[1]))[:width])
    return ["".join(P[i] for i in p).replace("▁"," ").strip() for p in B]
G=None
