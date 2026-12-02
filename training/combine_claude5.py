#!/usr/bin/env -S uv run
"""claude5 (#156): claude4's real-use dictation rows on top of claude2's dictation rows, at claude2's size.

From claude2 (training/out/e4b-clean-claude2) it drops every row with an Irish name, and every dictation row that swaps
in a screen name unless each such name is a code identifier or acronym, or is swapped in at most 2 rows of the whole set
(docs/reviews/2026-12-02-screen-name-skew.md: the skew is a few names swapped whenever shown). Filtering only.
Usage: combine_claude5.py   (writes training/out/claude5/data)"""
import json, re
from collections import Counter
from pathlib import Path

from balance_swaps import swaps

IRISH = re.compile(r"\b(Siobh[aá]n|Aoife|Saoirse|Niamh|Eilidh|Ciar[aá]n|Ois[ií]n|Tadhg|Caoimhe|R[oó]is[ií]n|Gr[aá]inne|"
                   r"Sin[eé]ad|P[aá]draig|M[aá]ire|Aisling|Eoin|Cillian|Fionn|Orla|Dearbhla|Maeve|Deirdre|Cathal|Ruair[ií]|"
                   r"Seamus|Se[aá]n|Declan|Bríd|Clodagh|Fiadh|Darragh|Donnacha|Meadhbh|Ailbhe|Sorcha|Úna|Conor|Colm|Liam|"
                   r"Nuala|Fergus|Brigid|Aodh|Eimear|Emer|Finn|Lorcan|Cian|Tiernan|Daithí|Micheál)\b")
out = Path("training/out/claude5/data")


def codey(w):
    return bool(re.search(r"\d|_|[a-z][A-Z]", w)) or (len(w) >= 2 and w.isupper())


def load(name, split):
    return [json.loads(l) for l in open(f"training/out/{name}/data/{split}.jsonl")]


def text(r):
    return r["messages"][1]["content"] + r["messages"][-1]["content"]


swapped = Counter()
for r in load("e4b-clean-claude2", "train"):
    x = swaps(r)
    if x:
        swapped.update(x[1])


def keep(r):
    x = swaps(r)
    return not IRISH.search(text(r)) and (not x or all(codey(w) or swapped[w] <= 2 for w in x[1]))


out.mkdir(parents=True, exist_ok=True)
for split in ["train", "valid"]:
    seen, rows = set(), []
    for r in load("claude4", split) + load("e4b-clean-claude2", split):
        k = json.dumps(r, sort_keys=True)
        if k not in seen and keep(r):
            seen.add(k); rows.append(r)
    with open(out / f"{split}.jsonl", "w") as f:
        f.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)
    info = [swaps(r) for r in rows]
    d = sum(x is not None for x in info)
    s = sum(bool(x and x[1]) for x in info)
    assert not any(IRISH.search(text(r)) for r in rows)
    print(f"{split}: rows {len(rows)}, dictation {d}, edits {len(rows) - d}, swap rows {s} ({100 * s / max(d, 1):.1f}% of dictation)")
