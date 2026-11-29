#!/usr/bin/env -S uv run --project training
"""Train, calibrate and export the code readout on cached last-token features (#75, plan 7).

Reads rows-{train,dev}.jsonl from out/decider and, from out/decider/<base> (written by decider_features), the shards
<split>-NNN.safetensors (h_final fp16 [N, H], row int32: 0-based line of rows-<split>.jsonl) and readout0.safetensors
(weight [22, H]: the LM head's rows; ids int32 [22]: codes, yes, no). Rows lacking features are skipped. Targets follow
the rendered option order (decider_features.order). Kinds are mixed per batch (256 rows); AdamW 3e-4 with no weight
decay (the L2 pull lam * ||R - R0||^2 replaces it), lam picked by dev loss from --lams; early stopping on dev loss
(patience 10 evals); one temperature per kind fit on dev. Early stopping and the lam pick compare calibrated dev
losses (T refit per candidate), since the zero-shot readout is overconfident at T = 1. The rank temperature is fit on the top-1 softmax, an
approximation of the Plackett-Luce NLL. Reports print the baselines (uniform; noul base rate, choice per-(source, K)
position prior, score per-scale prior), the zero-shot step-0 readout and the trained one. Counts and metrics only.
"""
import argparse
import json
import shutil
import tempfile
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np
from mlx.utils import tree_map
from safetensors.numpy import load_file, save_file

from decider_eval import auc
from decider_features import order
from decider_heads import KINDS, LOSS, NEG, NO, YES, CodeReadout, export, fit_temperature, noul_loss

OUT = Path(__file__).parent / "out" / "decider"
ROOT = Path(__file__).parent.parent / "adapters"
ID_FIELDS = ("id", "group_id", "example_id")


def check_disjoint(train: list[dict], other: list[dict]):
    """Fail loudly when a dev/test row shares id, group_id or example_id with a train row (whichever the rows carry)."""
    for f in ID_FIELDS:
        shared = {r[f] for r in train if f in r} & {r[f] for r in other if f in r}
        if shared:
            raise ValueError(f"{len(shared)} {f} values shared between train and dev/test, e.g. {sorted(shared)[:3]}")


def load_features(root: Path, base: str, split: str) -> dict[int, np.ndarray]:
    """{row index: h_final float32 [H]}. `split` "test" doesn't read the test-rev shards; "test-rev" reads only them."""
    out = {}
    for p in sorted((Path(root) / base).glob(f"{split}-[0-9]*.safetensors")):
        w = load_file(str(p))
        out |= dict(zip(w["row"].tolist(), w["h_final"].astype(np.float32)))
    return out


def load_init(root: Path, base: str):
    w = load_file(str(Path(root) / base / "readout0.safetensors"))
    ids = w["ids"].tolist()
    return w["weight"], {"codes": ids[:20], "yes": ids[YES], "no": ids[NO]}


def _target(row, reverse=False) -> np.ndarray:
    t = np.array(row["target"], np.float32)
    return t if row["kind"] == "noul" else t[order(row, reverse)]


def _key(row):
    """Prior key: choice by (source, K), score by (source, scale)."""
    k = row["kind"]
    return (row["source"], len(row["options"])) if k == "choice" else (row["source"], tuple(row["options"])) if k == "score" else None


def _items(rows, feats, reverse=False):
    return [{"kind": r["kind"], "h": feats[i], "t": _target(r, reverse), "key": _key(r)} for i, r in enumerate(rows) if i in feats]


def _pad(ts):
    K = max(len(t) for t in ts)
    t, m = np.zeros((len(ts), K), np.float32), np.zeros((len(ts), K), bool)
    for b, x in enumerate(ts):
        t[b, :len(x)], m[b, :len(x)] = x, True
    return mx.array(t), mx.array(m)


def _kind_loss(k, L, ts):
    """L: readout logits [B, 22] of one kind's rows; ts: their targets."""
    if k == "noul":
        return noul_loss(L[:, YES] - L[:, NO], mx.array(np.array([t[0] for t in ts], np.float32)))
    t, m = _pad(ts)
    return LOSS[k](L[:, :t.shape[1]], t, m)


def _loss(ro, items, T=None):
    """Mean data loss per row over a mixed batch; also {kind: (loss, n)}. With T ({kind: temperature}) each kind's
    logits are divided by its T first (a noul's z / T)."""
    L = ro(mx.array(np.stack([i["h"] for i in items])))
    total, per = 0.0, {}
    for k in KINDS:
        idx = [j for j, i in enumerate(items) if i["kind"] == k]
        if idx:
            l = _kind_loss(k, L[mx.array(idx)] / (T[k] if T else 1.0), [items[j]["t"] for j in idx])
            total, per[k] = total + l * len(idx), (l, len(idx))
    return total / len(items), per


def dev_loss(ro, dev) -> float:
    """The model-selection loss: dev loss after calibrating on dev. At T = 1 the zero-shot readout is overconfident,
    which would push selection away from R0 for its scale alone, not its ranking."""
    return _loss(ro, dev, calibrate(ro, dev, warn=False))[0].item()


def fit(train, dev, R0, lam, steps=2000, bs=256, lr=3e-4, eval_every=100, patience=10, seed=0) -> CodeReadout:
    """Items are {kind, h [H], t [K]}. Returns the readout at the best calibrated dev loss (dev_loss), step 0 (the
    zero-shot readout) included, so training never ends worse on dev than the init (last if no dev)."""
    rng = np.random.default_rng(seed)
    ro = CodeReadout(R0)
    opt = optim.AdamW(learning_rate=lr, weight_decay=0.0)
    step = nn.value_and_grad(ro, lambda m, items: _loss(m, items)[0] + lam * m.drift())
    best, best_w, bad = (dev_loss(ro, dev), tree_map(lambda a: a, ro.parameters()), 0) if dev else (0, None, 0)
    for s in range(1, steps + 1):
        _, g = step(ro, [train[j] for j in rng.integers(0, len(train), min(bs, len(train)))])
        opt.update(ro, g)
        mx.eval(ro.parameters(), opt.state)
        if dev and s % eval_every == 0:
            d = dev_loss(ro, dev)
            if d < best:
                best, bad, best_w = d, 0, tree_map(lambda a: a, ro.parameters())
            else:
                bad += 1
                if bad >= patience:
                    break
    if best_w is not None:
        ro.update(best_w)
    return ro


def calibrate(ro, dev, warn=True) -> dict:
    T = {k: 1.0 for k in KINDS}
    for k in KINDS:
        sub = [i for i in dev if i["kind"] == k]
        if not sub:
            continue
        L = np.array(ro(mx.array(np.stack([i["h"] for i in sub]))), np.float64)
        if k == "noul":
            z = L[:, YES] - L[:, NO]
            T[k] = fit_temperature(np.stack([np.zeros_like(z), z], 1), np.array([[1 - i["t"][0], i["t"][0]] for i in sub]), warn)
        else:  # pads at NEG carry no mass, so one fit covers every K
            t, m = (np.array(a) for a in _pad([i["t"] for i in sub]))
            T[k] = fit_temperature(np.where(m, L[:, :t.shape[1]], NEG), t, warn)
    return T


def priors(rows) -> dict:
    """{"noul": train base rate, key: mean rendered-order target with one uniform pseudo-row} from train rows (targets
    only, no features). The pseudo-row keeps a key seen once from a near one-hot prior."""
    acc = {}
    for r in rows:
        acc.setdefault("noul" if r["kind"] == "noul" else _key(r), []).append(_target(r))
    return {k: np.mean(v, 0) if k == "noul" else (np.sum(v, 0) + 1 / len(v[0])) / (len(v) + 1)
            for k, v in acc.items() if k is not None}


def _prior_logits(items, P):
    """Readout-shaped [N, 22] logits that reproduce each baseline's probabilities through the losses."""
    L = np.zeros((len(items), 22), np.float32)
    for j, i in enumerate(items):
        if i["kind"] == "noul":
            p = float(np.clip(P["noul"][0], 1e-6, 1 - 1e-6))
            L[j, YES] = np.log(p / (1 - p))
        elif i["key"] in P:
            L[j, :len(i["t"])] = np.log(P[i["key"]])
    return L


def metrics(L, items) -> dict:
    """{kind: (n, loss, accuracy or noul AUC)}; L [N, 22] readout logits. Accuracy: argmax against the target's."""
    L, out = mx.array(L), {}
    for k in KINDS:
        idx = [j for j, i in enumerate(items) if i["kind"] == k]
        if not idx:
            continue
        sub, ts = L[mx.array(idx)], [items[j]["t"] for j in idx]
        loss = _kind_loss(k, sub, ts).item()
        s = np.array(sub)
        if k == "noul":
            ys = [t[0] >= 0.5 for t in ts]
            q = auc((s[:, YES] - s[:, NO]).tolist(), ys) if 0 < sum(ys) < len(ys) else float("nan")
        else:
            q = float(np.mean([np.argmax(r[:len(t)]) == np.argmax(t) for r, t in zip(s, ts)]))
        out[k] = (len(idx), loss, q)
    return out


def report(name, L, items):
    m = metrics(L, items)
    print(f"{name:8} " + " | ".join(f"{k} n {n} loss {l:.4f} {'auc' if k == 'noul' else 'acc'} {q:.3f}"
                                    for k, (n, l, q) in m.items()), flush=True)
    return m


def _logits(ro, items):
    return np.array(ro(mx.array(np.stack([i["h"] for i in items]))))


def _baselines(P, dev, R0):
    report("uniform", np.zeros((len(dev), 22), np.float32), dev)
    report("prior", _prior_logits(dev, P), dev)
    report("step0", _logits(CodeReadout(R0), dev), dev)


def _rows(data: Path, splits):
    return {s: [json.loads(l) for l in (Path(data) / f"rows-{s}.jsonl").open()] for s in splits}


def zero_shot(data: Path, feats: Path, base: str):
    """The init readout's dev metrics per kind, beside the baselines; no training."""
    rows = _rows(data, ("train", "dev"))
    R0, _ = load_init(feats, base)
    _baselines(priors(rows["train"]), _items(rows["dev"], load_features(feats, base, "dev")), R0)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="e2b")
    ap.add_argument("--steps", type=int, default=2000)
    ap.add_argument("--lams", default="0,1e-3,1e-2,1e-1,1")
    ap.add_argument("--data", type=Path, default=OUT)
    ap.add_argument("--out", type=Path, default=ROOT)
    ap.add_argument("--cpu", action=argparse.BooleanOptionalAction, default=True)  # the readout is tiny
    # The zero-shot readout (readout0, bias 0, T = 1) as fp16 v2 heads in this dir, no training: PoptalkMLXTests'
    # committed parity fixture (Tests/PoptalkMLXTests/Fixtures/decider-e2b-v2-zeroshot).
    ap.add_argument("--export-zero-shot", type=Path)
    a = ap.parse_args(argv)
    if a.cpu:
        mx.set_default_device(mx.cpu)
    if a.export_zero_shot:
        R0, ids = load_init(a.data, a.base)
        with tempfile.TemporaryDirectory() as t:
            d, out = export(Path(t), CodeReadout(R0), a.base, ids, dict.fromkeys(KINDS, 1.0), 0.0), a.export_zero_shot
            out.mkdir(parents=True, exist_ok=True)
            w = load_file(str(d / "heads.safetensors"))
            save_file({k: v.astype(np.float16) for k, v in w.items()}, str(out / "heads.safetensors"))
            shutil.copy(d / "config.json", out)
        print("wrote", out)
        return
    rows = _rows(a.data, ("train", "dev", "test"))
    for s in ("dev", "test"):
        check_disjoint(rows["train"], rows[s])
    it = {s: _items(rows[s], load_features(a.data, a.base, s)) for s in ("train", "dev")}
    R0, ids = load_init(a.data, a.base)
    print(f"train {len(it['train'])} dev {len(it['dev'])} items", flush=True)
    _baselines(priors(rows["train"]), it["dev"], R0)
    # ponytail: lam by calibrated dev loss on the same dev set that stops early and fits T; hold out a slice if dev overfits
    fits = {}
    for lam in map(float, a.lams.split(",")):
        ro = fit(it["train"], it["dev"], R0, lam, a.steps)
        fits[lam] = (dev_loss(ro, it["dev"]), ro)
        print(f"lam {lam:g}: calibrated dev loss {fits[lam][0]:.4f}, ||R - R0||^2 {ro.drift().item():.4g}", flush=True)
    lam = min(fits, key=lambda k: fits[k][0])
    ro = fits[lam][1]
    report("trained", _logits(ro, it["dev"]), it["dev"])
    T = calibrate(ro, it["dev"])
    print(f"lam {lam:g} T {T}")
    print("wrote", export(a.out, ro, a.base, ids, T, lam))


if __name__ == "__main__":
    main()
