#!/usr/bin/env -S uv run --project training
"""Public training rows for the decision heads (#75): tasksource/tasksource-jev-typed-decisions, text only.

Rows are {id, group_id, kind, state, question, options, target, source}; they pass decider_request.validate.
Only license_use == "commercial" is kept (the model may ship; "unspecified" grants nothing, "non-commercial" forbids it).
Rows whose norm_state matches a Decision Index public-suite request state are dropped (train on none of the test).

KNOWN GAP: the Decision Index overlap list was built from a partial rebuild of the public 0.3 suite that SKIPS HLE
(cais/hle is gated and needs an HF login). So the overlap check does not cover HLE. Re-run this script with --kit
pointing at the full rebuild once the owner has logged in to HF (Task 10).

Overlap ceiling: exact match after norm_state on the whole state, or on any long string leaf of a kit state.
Paraphrases and re-rendered states are not caught.
"""
import argparse
import ast
import collections
import gzip
import hashlib
import json
import re
import sys
from pathlib import Path

from decider_request import Question, validate

DS = "tasksource/tasksource-jev-typed-decisions"
OUT = Path(__file__).parent / "out"
KEEP_LICENSE = {"commercial"}
MIN_LEAF = 30  # kit state leaves shorter than this are too generic to match on


def is_english(source: str) -> bool:
    """No per-row language field exists (checked the card, sources.yaml and the schema), so go by source name:
    everything under multilingual/ is dropped except slices whose last path part is en or eng, and so is
    language-identification."""
    if source.startswith("multilingual/"):
        return source.rsplit("/", 1)[-1] in ("en", "eng")
    return source != "language-identification"


def norm_state(s: str) -> str:
    return " ".join(re.sub(r"[^\w\s]", "", s.lower()).split())


def _list(v):
    if isinstance(v, list):
        return v
    try:
        return json.loads(v)
    except ValueError:  # python-repr lists, single-quoted
        return ast.literal_eval(v)


def to_rows(r: dict) -> list[dict]:
    """One tasksource row -> [row], or [] when it fails validate or its target is not a distribution over the options."""
    if not is_english(r["source"]):
        return []
    try:
        opts = [str(o) for o in _list(r["options"])]
        target = [float(t) for t in _list(r["target"])]
        validate(Question(r["kind"], r["question"], opts))
    except (ValueError, SyntaxError, KeyError, TypeError):
        return []
    if r["kind"] == "noul":
        ok = len(target) == 1 and 0 <= target[0] <= 1
    else:
        ok = len(target) == len(opts) and all(t >= 0 for t in target) and abs(sum(target) - 1) < 1e-3
    if not ok or not r["state"].strip():
        return []
    return [{"id": r["id"], "group_id": r["group_id"], "kind": r["kind"], "state": r["state"], "question": r["question"],
             "options": opts, "target": target, "source": r["source"]}]


def drop_overlap(rows: list[dict], index: set[str]) -> tuple[list[dict], int]:
    kept = [r for r in rows if norm_state(r["state"]) not in index]
    return kept, len(rows) - len(kept)


def _leaves(x):
    if isinstance(x, str):
        yield x
    elif isinstance(x, dict):
        for v in x.values():
            yield from _leaves(v)
    elif isinstance(x, list):
        for v in x:
            yield from _leaves(v)


def kit_index(kit: Path) -> tuple[set[str], int]:
    """norm_state keys of every request state in the kit's rebuilt rows files (jsonl or jsonl.gz)."""
    keys, n = set(), 0
    for p in sorted(kit.rglob("*rows*.jsonl*")):
        if p.suffix == ".gz" and p.with_suffix("").exists():
            continue  # the same rows, uncompressed
        with (gzip.open(p, "rt") if p.suffix == ".gz" else p.open()) as f:
            for line in f:
                st = json.loads(line).get("state")
                n += 1
                if isinstance(st, str):
                    keys.add(norm_state(st))
                keys.update(norm_state(s) for s in _leaves(st) if len(s) >= MIN_LEAF)
    keys.discard("")
    return keys, n


def pick(meta: list[tuple], n: int, seed: int, cap_frac: float = 0.03) -> set[str]:
    """meta: (source, kind, id). Stratified by source x kind; per-source cap c is the largest with sum(min(count, c)) <= n
    and c <= cap_frac * n; inside a source the quota is split over kinds in proportion to their counts."""
    by_src = collections.defaultdict(lambda: collections.defaultdict(list))
    for s, k, i in meta:
        by_src[s][k].append(i)
    size = {s: sum(map(len, ks.values())) for s, ks in by_src.items()}
    lo, hi = 1, max(1, int(cap_frac * n))
    while lo < hi:  # largest c <= hi with total <= n
        mid = (lo + hi + 1) // 2
        lo, hi = (mid, hi) if sum(min(v, mid) for v in size.values()) <= n else (lo, mid - 1)
    h = lambda i: hashlib.sha256(f"{seed}|{i}".encode()).hexdigest()
    chosen = set()
    for s, ks in by_src.items():
        q = min(size[s], lo)
        for k, ids in ks.items():
            take = max(1, round(q * len(ids) / size[s])) if q >= len(ks) else 0
            chosen.update(sorted(ids, key=h)[:take])
    return chosen


def build(ds, split: str, n: int, seed: int, index: set[str]):
    lic = collections.Counter()
    meta = []
    for r in ds[split].select_columns(["id", "source", "kind", "license_use"]):
        lic[r["license_use"]] += 1
        if r["license_use"] in KEEP_LICENSE and not is_english(r["source"]):
            lic["(non-English, licensed)"] += 1
        elif r["license_use"] in KEEP_LICENSE:
            meta.append((r["source"], r["kind"], r["id"]))
    want = pick(meta, n, seed)
    rows = []
    for r in ds[split]:
        if r["id"] in want:
            rows += to_rows(r)
    rows, dropped = drop_overlap(rows, index)
    return rows, dropped, lic


def pick_cap(lengths: list[int], q: float = 0.95, ceil: int = 2048, step: int = 256) -> int:
    """Smallest multiple of step covering at least q of lengths, at most ceil."""
    s = sorted(lengths)
    need = s[min(len(s) - 1, int(q * len(s) + 0.999999) - 1)]
    return min(ceil, -(-need // step) * step)


def merge_claude(out: Path) -> dict[str, tuple[int, int]]:
    """Appends claude-{train,dev,test}.jsonl (source poptalk/*, #75 Task 3) to the matching rows-*.jsonl, after
    dropping any poptalk/ rows already there, so a rerun doesn't duplicate. Returns split -> (lines before, after)."""
    res = {}
    for split in ("train", "dev", "test"):
        rows = out / f"rows-{split}.jsonl"
        keep = [l for l in rows.read_text().splitlines() if l.strip() and not json.loads(l)["source"].startswith("poptalk/")]
        new = [l for l in (out / f"claude-{split}.jsonl").read_text().splitlines() if l.strip()]
        rows.write_text("".join(l + "\n" for l in keep + new))
        res[split] = (len(keep), len(keep) + len(new))
    return res


def main():
    if "--merge-claude" in sys.argv:
        out = Path(sys.argv[sys.argv.index("--out") + 1]) if "--out" in sys.argv else OUT / "decider"
        for split, (a, b) in merge_claude(out).items():
            print(f"rows-{split}.jsonl: {a} non-poptalk lines -> {b}")
        return
    from datasets import load_dataset
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=100000)
    ap.add_argument("--n-eval", type=int, default=5000)
    ap.add_argument("--seed", type=int, default=75)
    ap.add_argument("--kit", type=Path, default=OUT / "decision-index/work/artifacts/benchmark-suite")
    ap.add_argument("--out", type=Path, default=OUT / "decider")
    a = ap.parse_args()
    index, nkit = kit_index(a.kit)
    print(f"kit: {nkit} requests, {len(index)} state keys from {a.kit}")
    ds = load_dataset(DS, "default", streaming=True)
    a.out.mkdir(parents=True, exist_ok=True)
    for split, name, n in (("train", "train", a.n), ("validation", "dev", a.n_eval), ("test", "test", a.n_eval)):
        rows, dropped, lic = build(ds, split, n, a.seed, index)
        with (a.out / f"rows-{name}.jsonl").open("w") as f:
            f.writelines(json.dumps(r) + "\n" for r in rows)
        print(f"{name}: {len(rows)} rows, {dropped} dropped as Decision Index overlap")
        print(f"  license_use (all rows of the split): {dict(lic)}; kept {sorted(KEEP_LICENSE)}")
        print(f"  kinds: {dict(collections.Counter(r['kind'] for r in rows))}")
        print(f"  top sources: {collections.Counter(r['source'] for r in rows).most_common(8)}")
    # length measurement -> STATE_CAP_TOKENS
    from decider_request import load_tok
    tok = load_tok("e2b")
    import random
    sample = random.Random(a.seed).sample([json.loads(l)["state"] for l in (a.out / "rows-train.jsonl").open()], 5000)
    lens = [len(tok.encode(s, add_special_tokens=False)) for s in sample]
    s = sorted(lens)
    print("state tokens p50/p90/p95/p99/max:", [s[int(p * (len(s) - 1))] for p in (.5, .9, .95, .99, 1)], "cap:", pick_cap(lens))


if __name__ == "__main__":
    main()
