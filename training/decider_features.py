#!/usr/bin/env -S uv run --project training
"""Hidden-state features for the decision heads (#75, docs/plans/2026-11-29-decision-heads.md 5.2).

hidden_at mirrors mlx_lm's Gemma4TextModel.__call__ (the Task 0 spike's forward, which matched mlx_lm's logits exactly)
and reads decoder outputs (int layers) or the final-norm output ("final") at token positions. It runs only as far as
the deepest layer asked for, so a cache filled with layers=[12] must be read with layers whose deepest is 12 too.

Shards (the decider_train contract): <out>/<base>/<split>-NNN.safetensors with h_<layer> fp16 [markers, H], row int32
(0-based line of rows-<split>.jsonl) and slot int32 (original option index, or -1 for the final readout), plus
index.json {shard: {ids, offsets}}. The final readout is at the final marker ("marker") or at the last prompt token,
after the generation prompt ("last"). --sweep writes every (layer, position) variant to <base>/sweep/<layer>-<position>/;
--sweep-eval fits linear heads on each (80/20 by group) and picks by dev loss. Shards that exist are skipped.

Groups: rows sharing a group_id share a state. Each group's cache boundary is the longest common token prefix of its
full renders (the chat template closes the user turn, so a prefix render is not a token prefix), cut before any marker;
it is prefilled once and copied per question. Option order: Claude-written rows (source poptalk/*, merged into the
rows files) are rendered with one permutation seeded by row id (choice and rank only, never score); --two-orders also writes rev-test shards with choice and rank
options reversed. Prints counts and timings only, never texts.
"""
import argparse
import copy
import hashlib
import itertools
import json
import os
import random
import time
from functools import lru_cache
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx_lm.models.cache import make_prompt_cache
from mlx_lm.utils import load_model
from safetensors.numpy import save_file

from decider_request import MODELS, Question, Request, load_tok, render

OUT = Path(__file__).parent / "out" / "decider"
SHARD_ROWS = 2000
POSITIONS = ("marker", "last")
PERMUTED = ("choice", "rank")  # a score scale's order is its meaning


@lru_cache(maxsize=None)
def load(base: str):
    """(text model, tokenizer). mlx_lm.load trips transformers' config check on the text copy, hence load_model.
    Caps MLX's buffer cache: every prompt length leaves new free buffers, and the uncapped cache reached 35 GB in 50 rows
    and slowed the next rows 15x."""
    mx.set_cache_limit(4 << 30)
    model, _ = load_model(MODELS[base])
    return model.language_model, load_tok(base)


def layer_key(s):
    return int(s) if str(s).isdigit() else s


def hidden_at(model, ids, positions, layers, cache=None) -> dict:
    """{layer: [len(positions), H]} at `positions` (indices into `ids`). With `cache`, `ids` continue its tokens."""
    tm = model.model
    n = len(tm.layers)
    stop = n - 1 if "final" in layers else max(layers)
    x = mx.array(ids)[None]
    emb = tm.embed_tokens(x)
    h = emb * tm.embed_scale
    pli = tm._project_per_layer_inputs(h, tm._get_per_layer_inputs(x, emb))
    c = list(cache or []) + [None] * (n - len(cache or []))
    masks = tm._make_masks(h, c)
    inter = [(None, None)] * n
    idx = mx.array(positions, dtype=mx.int32)
    out = {}
    for i in range(stop + 1):
        kvs, off = inter[tm.previous_kvs[i]]
        h, kvs, off = tm.layers[i](h, masks[i], c[i], per_layer_input=pli[:, :, i, :], shared_kv=kvs, offset=off)
        inter[i] = (kvs, off)
        if i in layers and positions:
            out[i] = h[0, idx]
    if "final" in layers and positions:
        out["final"] = tm.norm(h[0, idx])
    return out


def prefill(model, ids, layers):
    cache = make_prompt_cache(model)
    hidden_at(model, ids, [], layers, cache)
    mx.eval([a for c in cache if c.keys is not None for a in (c.keys, c.values)])
    return cache


def copy_cache(cache):
    """New cache objects over new array handles, so a question's update can't reach the shared prefix."""
    out = []
    for c in cache:
        d = copy.copy(c)
        if c.keys is not None:
            d.keys, d.values = mx.array(c.keys), mx.array(c.values)
        out.append(d)
    return out


def boundary(renders) -> int:
    """Longest common token prefix of a group's (ids, markers) renders, cut before the first marker of any."""
    return min(len(os.path.commonprefix([ids for ids, _ in renders])), *(m[0] for _, m in renders))


def order(row, reverse: bool) -> list[int]:
    """Rendered position -> original option index. Tasksource rows carry their own permutations."""
    perm = list(range(len(row["options"])))
    if row["kind"] in PERMUTED:
        if row["source"].startswith("poptalk/"):
            random.Random(row["id"]).shuffle(perm)
        if reverse:
            perm.reverse()
    return perm


def features(model, tok, group, layers, reverse=False):
    """group: [(row index, row)] sharing a state. Yields (row index, slots, {layer: fp16 [n_opts + 2, H]}): the option
    markers, then the final marker, then the last prompt token."""
    rendered = []
    for r, row in group:
        perm = order(row, reverse)
        q = Question(row["kind"], row["question"], [row["options"][p] for p in perm])
        rendered.append((r, perm, render(tok, Request(row["state"], [q]), 0)))
    n = boundary([x for *_, x in rendered]) if len(group) > 1 else 0
    cache = prefill(model, rendered[0][2][0][:n], layers) if n else None
    for r, perm, (ids, marks) in rendered:
        pos = [p - n for p in (*marks, len(ids) - 1)]
        h = hidden_at(model, ids[n:], pos, layers, copy_cache(cache) if cache else None)
        h = {l: v.astype(mx.float16) for l, v in h.items()}
        mx.eval(h)
        yield r, perm, {l: np.array(v) for l, v in h.items()}


def _write(path: Path, arrays: dict):
    tmp = path.with_suffix(".tmp")
    save_file(arrays, str(tmp))
    tmp.rename(path)


def _index(d: Path, name: str, ids: list, offsets: list):
    p = d / "index.json"
    ix = json.loads(p.read_text()) if p.exists() else {}
    ix[name] = {"ids": ids, "offsets": offsets}
    p.write_text(json.dumps(ix))


def select(rows, limit=None) -> list[list[int]]:
    """Row indices grouped by group_id (first-appearance order); whole groups until `limit` rows."""
    groups = {}
    for i, r in enumerate(rows):
        groups.setdefault(r.get("group_id") or f"row:{i}", []).append(i)
    out, n = [], 0
    for g in groups.values():
        if limit and n >= limit:
            break
        out.append(g)
        n += len(g)
    return out


def extract(model, tok, rows, groups, split, variants, dirs, name="", reverse=False):
    """variants: [(layer, position)]; dirs: {variant: dir}. Writes <name><split>-NNN shards of SHARD_ROWS rows each."""
    layers = sorted({l for l, _ in variants}, key=lambda l: 10**9 if l == "final" else l)
    flat = [i for g in groups for i in g]
    chunks = [flat[k:k + SHARD_ROWS] for k in range(0, len(flat), SHARD_ROWS)]
    for d in dirs.values():
        d.mkdir(parents=True, exist_ok=True)
    t0, done, ran = time.time(), 0, 0
    for k, chunk in enumerate(chunks):
        fname = f"{name}{split}-{k:03d}.safetensors"
        if all((dirs[v] / fname).exists() for v in variants):
            done += len(chunk)
            continue
        acc = {v: ([], [], [], [], []) for v in variants}  # h, row, slot, ids, offsets
        by_group = {}
        for i in chunk:
            by_group.setdefault(rows[i].get("group_id") or f"row:{i}", []).append((i, rows[i]))
        for group in by_group.values():
            for r, perm, h in features(model, tok, group, layers, reverse):
                for l, p in variants:
                    H, R, S, I, O = acc[(l, p)]
                    I.append(rows[r]["id"]), O.append(len(R))
                    H += [h[l][:len(perm)], h[l][len(perm) + POSITIONS.index(p)][None]]
                    R += [r] * (len(perm) + 1)
                    S += [*perm, -1]
                done += 1
                ran += 1
                if done % 1000 == 0:
                    print(f"{name}{split}: {done}/{len(flat)} rows, {ran / (time.time() - t0):.1f} rows/s", flush=True)
        for (l, p), (H, R, S, I, O) in acc.items():
            _write(dirs[(l, p)] / fname, {f"h_{l}": np.concatenate(H).astype(np.float16), "row": np.array(R, np.int32),
                                          "slot": np.array(S, np.int32)})
            _index(dirs[(l, p)], fname, I, O)
    dt = time.time() - t0
    print(f"{name}{split}: {done} rows ({ran} extracted) in {dt:.0f} s, {ran / max(dt, 1e-9):.1f} rows/s", flush=True)


def _read(data: Path, split: str) -> list[dict]:
    return [json.loads(l) for l in (data / f"rows-{split}.jsonl").open()]


def pick_variant(losses: dict) -> tuple:
    """Lowest dev loss; any variant within 0.01 of it at an earlier layer wins (the decision prefill stops there)."""
    best = min(losses.values())
    depth = lambda v: (10**9 if v[0] == "final" else v[0], losses[v])
    return min((v for v, l in losses.items() if l <= best + 0.01), key=depth)


def sweep_eval(data: Path, root: Path, split: str, steps: int) -> tuple:
    from decider_eval import auc
    from decider_train import _items, _loss, fit, load_features
    rows = _read(data, split)
    is_dev = lambda i: int(hashlib.sha256((rows[i].get("group_id") or f"row:{i}").encode()).hexdigest(), 16) % 5 == 0
    losses = {}
    for d in sorted(p for p in root.iterdir() if p.is_dir()):
        ls, pos = d.name.rsplit("-", 1)
        l = layer_key(ls)
        feats = load_features(root, d.name, split, l)
        tr = _items(rows, {i: f for i, f in feats.items() if not is_dev(i)})
        dv = _items(rows, {i: f for i, f in feats.items() if is_dev(i)})
        nh, oh = fit(tr, dv, tr[0]["fin"].shape[0], False, steps)
        loss, per = _loss(nh, oh, dv)
        nl = [i for i in dv if i["kind"] == "noul"]
        a = auc(np.array(nh(mx.array(np.stack([i["fin"] for i in nl])))).tolist(), [i["t"][0] >= 0.5 for i in nl]) if nl else float("nan")
        losses[(l, pos)] = loss.item()
        print(f"{d.name:12} train {len(tr)} dev {len(dv)} loss {loss.item():.4f} | "
              + " ".join(f"{k} {v.item():.4f} (n {n})" for k, (v, n) in per.items()) + f" | noul AUC {a:.4f}", flush=True)
    v = pick_variant(losses)
    print(f"pick: --layer {v[0]} --position {v[1]}")
    return v


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="e2b")
    ap.add_argument("--splits", "--split", default="dev")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--sweep", action="store_true")
    ap.add_argument("--sweep-eval", action="store_true")
    ap.add_argument("--layers", default="12,18,24,final")
    ap.add_argument("--layer", default="12")
    ap.add_argument("--position", choices=POSITIONS, default="marker")
    ap.add_argument("--two-orders", action="store_true")
    ap.add_argument("--steps", type=int, default=2000)
    ap.add_argument("--data", type=Path, default=OUT)
    ap.add_argument("--out", type=Path, default=OUT)
    a = ap.parse_args(argv)
    splits = a.splits.split(",")
    if a.sweep_eval:
        return sweep_eval(a.data, a.out / a.base / "sweep", splits[0], a.steps)
    if a.sweep:
        variants = list(itertools.product(map(layer_key, a.layers.split(",")), POSITIONS))
        dirs = {(l, p): a.out / a.base / "sweep" / f"{l}-{p}" for l, p in variants}
    else:
        variants = [(layer_key(a.layer), a.position)]
        dirs = {variants[0]: a.out / a.base}
    model, tok = load(a.base)
    for s in splits:
        rows = _read(a.data, s)
        groups = select(rows, a.limit)
        print(f"{s}: {sum(map(len, groups))} rows in {len(groups)} groups", flush=True)
        extract(model, tok, rows, groups, s, variants, dirs)
        if a.two_orders and s == "test":
            rev = [[i for i in g if rows[i]["kind"] in PERMUTED] for g in groups]
            extract(model, tok, rows, [g for g in rev if g], s, variants, dirs, name="rev-", reverse=True)


if __name__ == "__main__":
    main()
