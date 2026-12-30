# Reading what the app does with an edit (`--replay-edits` output), and whether it is the wanted result.
from rank import *
L=lambda f:{(d:=json.loads(l))["id"]:d for l in open(f"{S}/{f}")}
new=L("out-new.jsonl"); n_=lambda s:re.sub(r"\s+"," ",(s or "").strip()).lower()
def app(i):
    o=new[i];k=K[i];sel=k["sel"]; t={"insertBefore":o["output"]+sel,"insertAfter":sel+o["output"]}.get(o["action"],o["output"])
    return None if o["action"] in("error","nothing") or n_(t)==n_(sel) and t.strip()==sel.strip() else t
def wok(i,t): 
    k=K[i]; c=low(k["sel"]) in [low(w) for w in k["want"]]; g=(lambda s:re.sub(r"\s+"," ",s.strip())) if c else n_
    return g(t) in [g(w) for w in k["want"]]
