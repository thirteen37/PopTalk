#!/usr/bin/env -S uv run
"""Drop dictation rows so no screen name is swapped in whenever it shows (#156, docs/reviews/2026-12-02-screen-name-skew.md).

A name is a capitalized screen word that isn't a lowercase dictionary word; a row swaps it in when the target has it
and the transcript doesn't. Each name keeps at most a third of its unswapped screen rows' count in swap rows (so at most
a quarter of the rows that still show it) and at most 1% of all swaps. Filtering only: no row is written or edited.
Usage: balance_swaps.py IN_DIR OUT_DIR   (train.jsonl filtered, valid.jsonl copied)"""
import json, random, re, shutil, sys
from collections import Counter
from pathlib import Path

COMMON = {w.strip() for w in open("/usr/share/dict/words") if w[:1].islower()}
WORD = re.compile(r"[^\W\d_][\w'’-]*")


def swaps(row):
    """(names on screen, names swapped in) for a dictation row; None for edits."""
    user, target = row["messages"][1]["content"], row["messages"][-1]["content"]
    if "<selection>" in user or "<transcript>" not in user:
        return None
    screen = " ".join(re.findall(r"<screen[^>]*>(.*?)</screen>", user, re.S))
    said = {w.lower() for w in WORD.findall(re.search(r"<transcript>(.*?)</transcript>", user, re.S).group(1))}
    names = {w for w in WORD.findall(screen) if len(w) >= 3 and w[0].isupper() and w.lower() not in COMMON}
    return names, {w for w in set(WORD.findall(target)) & names if w.lower() not in said}


def main():
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])
    rows = [json.loads(l) for l in open(src / "train.jsonl")]
    info = [swaps(r) for r in rows]
    shown, swapped = Counter(), Counter()
    for x in info:
        if x:
            shown.update(x[0]); swapped.update(x[1])
    total = sum(swapped.values())
    cap = {n: max(1, min((shown[n] - k) // 3, total // 100)) for n, k in swapped.items()}

    order = list(range(len(rows)))
    random.Random(156).shuffle(order)
    kept, drop = Counter(), set()
    for i in order:
        if info[i] and info[i][1]:
            if all(kept[n] < cap[n] for n in info[i][1]):
                kept.update(info[i][1])
            else:
                drop.add(i)

    dst.mkdir(parents=True, exist_ok=True)
    with open(dst / "train.jsonl", "w") as f:
        for i, r in enumerate(rows):
            if i not in drop:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    shutil.copy(src / "valid.jsonl", dst / "valid.jsonl")

    after = Counter()
    for i, x in enumerate(info):
        if x and i not in drop:
            after.update(x[0])
    worst = max((kept[n] / after[n], n) for n in kept if after[n] >= 8)
    assert worst[0] <= 0.34, worst  # swap rate per showing row, names shown in 8+ kept rows
    top10 = sum(v for _, v in kept.most_common(10))
    print(f"rows {len(rows)} -> {len(rows) - len(drop)} (dropped {len(drop)} swap rows); swaps {total} -> {sum(kept.values())}, "
          f"top-10 share {100 * sum(v for _, v in swapped.most_common(10)) / total:.0f}% -> {100 * top10 / sum(kept.values()):.0f}%, "
          f"worst rate {worst[0]:.2f}")


if __name__ == "__main__":
    main()
