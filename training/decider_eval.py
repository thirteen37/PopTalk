#!/usr/bin/env -S uv run
"""Gate evaluation for the decision heads (#75, docs/plans/2026-11-29-decision-heads.md 5.6).

Pure parts (ece, kendall_tau, auc, transfer_requests, gate_table) are tested on the CPU. report() and golden_scores()
take an injected scorer `score_fn(request, qi) -> list[float]`: calibrated probabilities, except temperature-scaled
logits for rank. build_scorer() is the real one (decider_features.hidden_last + the exported code readout). Prints
counts and metrics only, never pair texts.
"""
import argparse
import ast
import json
import math
from pathlib import Path

from decider_request import Question, Request

HERE = Path(__file__).parent
KINDS = ("noul", "choice", "score", "rank")
LEVELS = ("verbatim", "clean", "polished")


def _allows() -> dict:
    """fidelity_probe.py runs on import, so read its ALLOWS literal instead."""
    for n in ast.parse((HERE / "fidelity_probe.py").read_text()).body:
        if isinstance(n, ast.Assign) and n.targets[0].id == "ALLOWS":
            return ast.literal_eval(n.value)
    raise RuntimeError("ALLOWS not found")


def ece(probs, labels, bins: int = 15) -> float:
    """Expected calibration error of binary probabilities (equal-width bins)."""
    tot = [[0, 0.0, 0.0] for _ in range(bins)]
    for p, y in zip(probs, labels):
        b = tot[min(int(p * bins), bins - 1)]
        b[0] += 1; b[1] += p; b[2] += y
    return sum(abs(s - y) for n, s, y in tot if n) / len(probs)


def kendall_tau(a, b) -> float:
    """Tau-a over pairs; ties count as neither."""
    c = d = 0
    for i in range(len(a)):
        for j in range(i + 1, len(a)):
            s = (a[i] - a[j]) * (b[i] - b[j])
            c += s > 0; d += s < 0
    return (c - d) / (len(a) * (len(a) - 1) / 2)


def auc(scores, labels) -> float:
    pos = [s for s, y in zip(scores, labels) if y]
    neg = [s for s, y in zip(scores, labels) if not y]
    return sum((p > n) + 0.5 * (p == n) for p in pos for n in neg) / (len(pos) * len(neg))


def _pairs(path):
    """(request, label) per transfer row: term rows give one, fidelity rows one per level (yes = level in ok)."""
    allows, out = _allows(), []
    for line in Path(path).read_text().splitlines():
        r = json.loads(line)
        if "heard" in r:
            q = Question("noul", f"Is the heard text `{r['heard']}` the term `{r['term']}`?", [])
            out.append((Request(f"<said>{r['heard']}</said>", [q]), int(r["match"])))
        else:
            for lv in LEVELS:
                q = Question("noul", f"Is the cleaned text faithful at this level? At this level {allows[lv]}.", [])
                out.append((Request(f"<said>{r['transcript']}</said>\n<cleaned>{r['reply']}</cleaned>", [q]), int(lv in r["ok"])))
    return out


def transfer_requests(pairs_path) -> list[Request]:
    return [r for r, _ in _pairs(pairs_path)]


def transfer_labels(pairs_path) -> list[int]:
    return [y for _, y in _pairs(pairs_path)]


def gate_table(ece_by_kind: dict, term, fid) -> list[tuple]:
    """Rows (gate, value, bar, passed). `term` and `fid` are (probabilities, labels)."""
    rows = [(f"ECE {k}", v, "<= 0.05", v <= 0.05) for k, v in ece_by_kind.items()]
    tp, tl = term
    tp_n = sum(p >= 0.5 and y for p, y in zip(tp, tl))
    prec = tp_n / max(1, sum(p >= 0.5 for p in tp))
    rec = tp_n / max(1, sum(tl))
    a, f = auc(tp, tl), auc(*fid)
    rows += [("term AUC", a, ">= 0.978", a >= 0.978), ("term precision@0.5", prec, ">= 0.90", prec >= 0.90),
             ("term recall@0.5", rec, ">= 0.75", rec >= 0.75), ("fidelity AUC", f, ">= 0.949", f >= 0.949)]
    return rows


def _noul_probs(score_fn, reqs):
    return [score_fn(r, 0)[0] for r in reqs]


def report(score_fn, term_path, fid_path, calib: dict) -> list[tuple]:
    """Print the 5.6 gate table. `calib` maps kind -> (probs, labels) on the tasksource test split."""
    term = (_noul_probs(score_fn, transfer_requests(term_path)), transfer_labels(term_path))
    fid = (_noul_probs(score_fn, transfer_requests(fid_path)), transfer_labels(fid_path))
    rows = gate_table({k: ece(*v) for k, v in calib.items()}, term, fid)
    rows += [(f"ECE {k}", None, "<= 0.05", "n/a") for k in KINDS if k not in calib]
    for name, v, bar, ok in rows:
        val = "calibration: not evaluated" if v is None else f"{v:7.3f}"
        print(f"{name:24} {val}  {bar:9} {ok if ok == 'n/a' else 'PASS' if ok else 'FAIL'}")
    return rows


def golden_scores(score_fn, golden_path, out_path, header=None) -> int:
    """One line per golden line: {qi, probabilities, expected? (score), order? (rank)}, both computed here. score_fn gives
    probabilities, or temperature-scaled raw scores for rank (softmaxed here). `header`, if given, is written first
    (the heads the scores came from). Returns the golden line count."""
    n = 0
    with open(out_path, "w") as out:
        if header:
            out.write(json.dumps(header) + "\n")
        for line in Path(golden_path).read_text().splitlines():
            g = json.loads(line)
            req = Request(g["request"]["state"], [Question(**q) for q in g["request"]["questions"]])
            kind, p = req.questions[g["qi"]].kind, score_fn(req, g["qi"])
            row = {"qi": g["qi"]}
            if kind == "rank":  # scorer returns raw scores
                m = max(p)
                e = [math.exp(x - m) for x in p]
                row["order"] = sorted(range(len(p)), key=lambda i: (-e[i], i))
                p = [x / sum(e) for x in e]
            elif kind == "score":
                row["expected"] = sum((i + 1) * x for i, x in enumerate(p))
            row["probabilities"] = p
            out.write(json.dumps(row) + "\n"); n += 1
    return n


def _rendered(row):
    """The row as the Python path renders it: options (and the target) in decider_features.order's permutation."""
    from decider_features import order  # imports mlx, so not at the top
    perm = order(row, False)
    r = dict(row, options=[row["options"][i] for i in perm])
    if row["kind"] != "noul":
        r["target"] = [row["target"][i] for i in perm]
    return r


def to_swift(split, out_path, data=HERE / "out" / "decider") -> int:
    """Write rows-<split> in rendered order, the file for `PoptalkBench --decide`. Returns the row count."""
    rows = [_rendered(json.loads(l)) for l in (Path(data) / f"rows-{split}.jsonl").read_text().splitlines()]
    Path(out_path).write_text("".join(json.dumps(r) + "\n" for r in rows))
    return len(rows)


def swift_metrics(split, swift_path, data=HERE / "out" / "decider") -> dict:
    """Drift gate (Ruling 18): {kind: {n, ece, auc (noul)}} from `--decide`'s output on to_swift's file, matched by id.
    ECE: noul p(yes) against target >= 0.5; the others top-class probability against whether it is the target's top."""
    rows = {r["id"]: r for r in map(json.loads, (Path(data) / f"rows-{split}.jsonl").read_text().splitlines())}
    by = {k: ([], []) for k in KINDS}
    ns = {k: 0 for k in KINDS}
    for line in Path(swift_path).read_text().splitlines():
        o = json.loads(line)
        r = _rendered(rows[o["id"]])
        p, k = o["probabilities"], r["kind"]
        if k == "noul":
            by[k][0].append(p[0]); by[k][1].append(int(r["target"][0] >= 0.5))
        else:
            top = max(range(len(p)), key=p.__getitem__)
            by[k][0].append(p[top]); by[k][1].append(int(top == max(range(len(p)), key=r["target"].__getitem__)))
        ns[k] += 1
    out = {}
    for k, (ps, ys) in by.items():
        if ps:
            out[k] = {"n": ns[k], "ece": ece(ps, ys)}
            if k == "noul" and 0 < sum(ys) < len(ys):
                out[k]["auc"] = auc(ps, ys)
    return out


def build_scorer(base: str, heads=None):
    """score_fn over the exported readout (adapters/decider-<base>-v2 unless `heads` names a dir), read as in training:
    the last-token final state, rounded through fp16 like the shards, a shared state's prefix cached."""
    import mlx.core as mx
    from decider_features import boundary, copy_cache, hidden_last, load, prefill
    from decider_heads import NO, YES, load_heads
    from decider_request import render
    ro, c = load_heads(heads or HERE.parent / "adapters" / f"decider-{base}-v2")
    model, tok = load(base)
    T = c["temperature"]

    def score(req, qi):
        """As decider_features.features: a request with several questions is prefilled to their renders' common
        prefix, then the question's rest runs on a copy (re-prefilled per call; the same numbers as once)."""
        q, ids = req.questions[qi], render(tok, req, qi)
        n = boundary([render(tok, req, i) for i in range(len(req.questions))]) if len(req.questions) > 1 else 0
        cache = copy_cache(prefill(model, ids[:n])) if n else None
        h = hidden_last(model, ids[n:], cache).astype(mx.float16).astype(mx.float32)
        l = ro(h[None])[0]
        if q.kind == "noul":
            return [mx.sigmoid((l[YES] - l[NO]) / T["noul"]).item()]
        s = l[:len(q.options)] / T[q.kind]
        return (s if q.kind == "rank" else mx.softmax(s)).tolist()
    return score


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="e2b")
    ap.add_argument("--report", action="store_true")
    ap.add_argument("--golden", action="store_true")
    ap.add_argument("--split", default="dev")
    ap.add_argument("--to-swift", type=Path, help="write rows-<split> in rendered order for PoptalkBench --decide, then exit")
    ap.add_argument("--from-swift", type=Path, help="PoptalkBench --decide's output on that file: print per-kind ECE and noul AUC, then exit")
    ap.add_argument("--heads", type=Path, help="heads dir (default adapters/decider-<base>-v2)")
    a = ap.parse_args()
    if a.to_swift:
        raise SystemExit(print(to_swift(a.split, a.to_swift), "rows"))
    if a.from_swift:
        for k, d in swift_metrics(a.split, a.from_swift).items():
            print(k, *(f"{m}={v:.4f}" if isinstance(v, float) else f"{m}={v}" for m, v in d.items()))
        raise SystemExit
    heads = (a.heads or HERE.parent / "adapters" / f"decider-{a.base}-v2").resolve()
    fn = build_scorer(a.base, heads)
    if a.golden:  # the header names the heads, repo-relative: PoptalkMLXTests loads the same ones
        header = {"heads": str(heads.relative_to(HERE.parent.resolve()))}
        print(golden_scores(fn, HERE / "decider_golden.jsonl", HERE / "decider_golden_scores.jsonl", header), "lines")
    if a.report:
        report(fn, HERE / "term_pairs_heldout.jsonl", HERE / "fidelity_pairs_heldout.jsonl", {})  # calib: tasksource test split, Task 4
