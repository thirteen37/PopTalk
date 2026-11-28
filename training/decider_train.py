#!/usr/bin/env -S uv run --project training
"""Train, calibrate and export the decision heads on cached Gemma features (#75).

Reads rows-{train,dev}.jsonl from out/decider and the shards of out/decider/<base> (written by the feature task):
<split>-NNN.safetensors holds h_<layer> fp16 [markers, H], row int32 (row = 0-based line of rows-<split>.jsonl) and
slot int32 (option index, or -1 for the final marker). Rows lacking features are skipped. Kinds are mixed per batch
(256 rows); AdamW 1e-3; early stopping on dev loss; temperatures are fit on dev per kind. The rank temperature is fit on
the top-1 softmax of the scores, an approximation of the Plackett-Luce NLL.
"""
import argparse
import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
import numpy as np
from mlx.utils import tree_map
from safetensors.numpy import load_file

from decider_heads import KINDS, LOSS, NoulHead, OptionHead, export, fit_temperature, noul_loss

OUT = Path(__file__).parent / "out" / "decider"
ROOT = Path(__file__).parent.parent / "adapters"
ID_FIELDS = ("id", "group_id", "example_id")


def check_disjoint(train: list[dict], other: list[dict]):
    """Fail loudly when a dev/test row shares id, group_id or example_id with a train row (whichever the rows carry)."""
    for f in ID_FIELDS:
        shared = {r[f] for r in train if f in r} & {r[f] for r in other if f in r}
        if shared:
            raise ValueError(f"{len(shared)} {f} values shared between train and dev/test, e.g. {sorted(shared)[:3]}")


def load_features(root: Path, base: str, split: str, layer) -> dict[int, tuple[np.ndarray, np.ndarray]]:
    """{row index: (options [n, H] float32, final [H] float32)}; rows with a missing slot or final are dropped."""
    parts: dict[int, dict[int, np.ndarray]] = {}
    for p in sorted((Path(root) / base).glob(f"{split}-*.safetensors")):
        w = load_file(str(p))
        for r, s, h in zip(w["row"].tolist(), w["slot"].tolist(), w[f"h_{layer}"].astype(np.float32)):
            parts.setdefault(r, {})[s] = h
    out = {}
    for r, d in parts.items():
        n = max(d) + 1  # a noul row has only the final marker: n == 0
        if -1 in d and all(i in d for i in range(n)):
            out[r] = (np.stack([d[i] for i in range(n)]) if n else np.zeros((0, d[-1].shape[0]), np.float32), d[-1])
    return out


def _batch(items):
    """items of one kind -> (opts [B,K,H], final [B,H], target [B,K], mask [B,K]) padded to the longest."""
    K, H = max(len(i["t"]) for i in items), items[0]["fin"].shape[0]
    o, t, m = np.zeros((len(items), K, H), np.float32), np.zeros((len(items), K), np.float32), np.zeros((len(items), K), bool)
    for b, i in enumerate(items):
        n = len(i["t"])
        o[b, :n] = i["opts"]
        t[b, :n], m[b, :n] = i["t"], True
    return mx.array(o), mx.array(np.stack([i["fin"] for i in items])), mx.array(t), mx.array(m)


def _loss(nh, oh, items):
    """Mean loss per row over a mixed batch; also {kind: (sum, n)} for reporting."""
    total, per = 0.0, {}
    for k in KINDS:
        sub = [i for i in items if i["kind"] == k]
        if not sub:
            continue
        o, f, t, m = _batch(sub) if k != "noul" else (None, mx.array(np.stack([i["fin"] for i in sub])),
                                                      mx.array(np.array([i["t"][0] for i in sub], np.float32)), None)
        l = noul_loss(nh(f), t) if k == "noul" else LOSS[k](oh(o, f), t, m)
        total = total + l * len(sub)
        per[k] = (l, len(sub))
    return total / len(items), per


def fit(train, dev, H, mlp=False, steps=2000, bs=256, lr=1e-3, eval_every=100, patience=5, seed=0):
    """Items are {kind, opts [n,H], fin [H], t [n]}. Returns (NoulHead, OptionHead) at the best dev loss (last if no dev)."""
    mx.random.seed(seed)
    rng = np.random.default_rng(seed)
    nh, oh = NoulHead(H), OptionHead(H, mlp)
    model = nn.Module()  # container: train both heads together
    model.nh, model.oh = nh, oh
    opt = optim.AdamW(learning_rate=lr)
    step = nn.value_and_grad(model, lambda md, items: _loss(md.nh, md.oh, items)[0])
    best, best_w, bad = float("inf"), None, 0
    for s in range(1, steps + 1):
        batch = [train[j] for j in rng.integers(0, len(train), min(bs, len(train)))]
        loss, g = step(model, batch)
        opt.update(model, g)
        mx.eval(model.parameters(), opt.state)
        if dev and s % eval_every == 0:
            d = _loss(nh, oh, dev)[0].item()
            if d < best:
                best, bad, best_w = d, 0, tree_map(lambda a: a, model.parameters())
            else:
                bad += 1
                if bad >= patience:
                    break
    if best_w is not None:
        model.update(best_w)
    return nh, oh


def train_heads(X, fin, y, H, mlp=False, steps=200):
    """Option head only, hard labels y over X [N,K,H] (the synthetic-test entry point); returns head(opts, final) -> [B,K]."""
    items = [{"kind": "choice", "opts": X[i], "fin": fin[i], "t": np.eye(X.shape[1], dtype=np.float32)[y[i]]} for i in range(len(y))]
    return fit(items, None, H, mlp, steps)[1]


def _items(rows, feats):
    out = []
    for i, r in enumerate(rows):
        if i in feats:
            o, f = feats[i]
            if r["kind"] == "noul" or len(o) == len(r["target"]):
                out.append({"kind": r["kind"], "opts": o, "fin": f, "t": np.array(r["target"], np.float32)})
    return out


def calibrate(nh, oh, dev) -> dict:
    T = {k: 1.0 for k in KINDS}
    for k in KINDS:
        sub = [i for i in dev if i["kind"] == k]
        if not sub:
            continue
        if k == "noul":
            z = np.array(nh(mx.array(np.stack([i["fin"] for i in sub]))))
            T[k] = fit_temperature(np.stack([np.zeros_like(z), z], 1), np.array([[1 - i["t"][0], i["t"][0]] for i in sub]))
        else:  # one row at a time: K varies, so no padding in the fit
            Ks = {len(i["t"]) for i in sub}
            sc, tg = [], []
            for K in Ks:
                g = [i for i in sub if len(i["t"]) == K]
                sc.append(np.array(oh(mx.array(np.stack([i["opts"] for i in g])), mx.array(np.stack([i["fin"] for i in g])))))
                tg.append(np.stack([i["t"] for i in g]))
            # ponytail: one T per kind from a per-K fit average; refit per K if calibration differs a lot by option count
            T[k] = float(np.mean([fit_temperature(a, b) for a, b in zip(sc, tg)]))
    return T


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="e2b")
    ap.add_argument("--head", choices=["linear", "mlp"], default="linear")
    ap.add_argument("--layer", default="final")
    ap.add_argument("--position", choices=["marker", "last"], default="marker")  # where the features' slot -1 was read
    ap.add_argument("--steps", type=int, default=2000)
    ap.add_argument("--data", type=Path, default=OUT)
    ap.add_argument("--out", type=Path, default=ROOT)
    # ponytail: the owner forbids GPU use for now, so CPU is the default; pass --no-cpu once GPU use is allowed
    ap.add_argument("--cpu", action=argparse.BooleanOptionalAction, default=True)
    a = ap.parse_args(argv)
    if a.cpu:
        mx.set_default_device(mx.cpu)
    layer = int(a.layer) if a.layer.isdigit() else a.layer
    rows = {s: [json.loads(l) for l in (a.data / f"rows-{s}.jsonl").open()] for s in ("train", "dev", "test")}
    for s in ("dev", "test"):
        check_disjoint(rows["train"], rows[s])
    it = {s: _items(rows[s], load_features(a.data, a.base, s, layer)) for s in ("train", "dev")}
    H = it["train"][0]["fin"].shape[0]
    nh, oh = fit(it["train"], it["dev"], H, a.head == "mlp", a.steps)
    T = calibrate(nh, oh, it["dev"])
    _, per = _loss(nh, oh, it["dev"])
    print({k: round(l.item(), 4) for k, (l, n) in per.items()}, "T", T)
    print("wrote", export(a.out, nh, oh, a.base, layer, T, a.position))


if __name__ == "__main__":
    main()
