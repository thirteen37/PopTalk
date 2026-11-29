#!/usr/bin/env -S uv run --project training
"""Last-token features for the code readout (#75, docs/plans/2026-11-29-decision-heads.md 7).

hidden_last is mlx_lm's own Gemma4TextModel forward (final norm included) read at the last prompt token, after the
generation prompt: the state the LM head turns into the answer token. Its cached path is mlx_lm's cached forward.

Shards (the decider_train contract): <out>/<base>/<split>-NNN.safetensors with h_final fp16 [N, H] and row int32
(0-based line of rows-<split>.jsonl). --two-orders also writes test-rev-NNN, choice and rank rows with their options
reversed (never score). Shards that exist are skipped. readout0.safetensors holds the readout's init (weight [22, H],
the LM head's rows; ids int32 [22]: codes, yes, no). --zero-shot prints that readout's dev metrics, no training.
Prints counts and timings only, never texts.

Groups: rows sharing a group_id share a state. Each group's cache boundary is the longest common token prefix of its
renders (the chat template closes the user turn, so a prefix render is not a token prefix), leaving each question at
least one token; it is prefilled once and copied per question. Option order: Claude-written rows (source poptalk/*,
merged into the rows files) are rendered with one permutation seeded by row id (choice and rank only, never score).
"""
import argparse
import copy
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

from decider_request import MODELS, Question, Request, answer_token_ids, load_tok, render

OUT = Path(__file__).parent / "out" / "decider"
SHARD_ROWS = 2000
PERMUTED = ("choice", "rank")  # a score scale's order is its meaning


@lru_cache(maxsize=None)
def load(base: str):
    """(text model, tokenizer). mlx_lm.load trips transformers' config check on the text copy, hence load_model.
    Caps MLX's buffer cache: every prompt length leaves new free buffers, and the uncapped cache reached 35 GB in 50 rows
    and slowed the next rows 15x."""
    mx.set_cache_limit(4 << 30)
    model, _ = load_model(MODELS[base])
    return model.language_model, load_tok(base)


def hidden_last(model, ids, cache=None) -> mx.array:
    """Final-norm output [H] at the last of `ids`. With `cache`, `ids` continue its tokens."""
    return model.model(mx.array(ids)[None], cache=cache)[0, -1]


def prefill(model, ids):
    cache = make_prompt_cache(model)
    model.model(mx.array(ids)[None], cache=cache)  # lazy: only the K/V the cache needs are computed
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
    """Longest common token prefix of a group's renders, short of the shortest so every question keeps its last token."""
    return min(len(os.path.commonprefix(renders)), min(map(len, renders)) - 1)


def order(row, reverse: bool) -> list[int]:
    """Rendered position -> original option index. Tasksource rows carry their own permutations."""
    perm = list(range(len(row["options"])))
    if row["kind"] in PERMUTED:
        if row["source"].startswith("poptalk/"):
            random.Random(row["id"]).shuffle(perm)
        if reverse:
            perm.reverse()
    return perm


def features(model, tok, group, reverse=False):
    """group: [(row index, row)] sharing a state. Yields (row index, fp16 [H])."""
    rendered = []
    for r, row in group:
        q = Question(row["kind"], row["question"], [row["options"][p] for p in order(row, reverse)])
        rendered.append((r, render(tok, Request(row["state"], [q]), 0)))
    n = boundary([ids for _, ids in rendered]) if len(group) > 1 else 0
    cache = prefill(model, rendered[0][1][:n]) if n else None
    for r, ids in rendered:
        h = hidden_last(model, ids[n:], copy_cache(cache) if cache else None).astype(mx.float16)
        mx.eval(h)
        yield r, np.array(h)


def _write(path: Path, arrays: dict):
    tmp = path.with_suffix(".tmp")
    save_file(arrays, str(tmp))
    tmp.rename(path)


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


def extract(model, tok, rows, groups, out: Path, name: str, reverse=False):
    """Writes <out>/<name>-NNN shards of SHARD_ROWS rows each, skipping those that exist."""
    flat = [i for g in groups for i in g]
    chunks = [flat[k:k + SHARD_ROWS] for k in range(0, len(flat), SHARD_ROWS)]
    out.mkdir(parents=True, exist_ok=True)
    t0, done, ran = time.time(), 0, 0
    for k, chunk in enumerate(chunks):
        path = out / f"{name}-{k:03d}.safetensors"
        if path.exists():
            done += len(chunk)
            continue
        H, R, by_group = [], [], {}
        for i in chunk:
            by_group.setdefault(rows[i].get("group_id") or f"row:{i}", []).append((i, rows[i]))
        for group in by_group.values():
            for r, h in features(model, tok, group, reverse):
                H.append(h), R.append(r)
                done += 1
                ran += 1
                if done % 1000 == 0:
                    print(f"{name}: {done}/{len(flat)} rows, {ran / (time.time() - t0):.1f} rows/s", flush=True)
        _write(path, {"h_final": np.stack(H).astype(np.float16), "row": np.array(R, np.int32)})
    dt = time.time() - t0
    print(f"{name}: {done} rows ({ran} extracted) in {dt:.0f} s, {ran / max(dt, 1e-9):.1f} rows/s", flush=True)


def _read(data: Path, split: str) -> list[dict]:
    return [json.loads(l) for l in (data / f"rows-{split}.jsonl").open()]


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", default="e2b")
    ap.add_argument("--splits", "--split", default="dev")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--two-orders", action="store_true")
    ap.add_argument("--zero-shot", action="store_true")
    ap.add_argument("--data", type=Path, default=OUT)
    ap.add_argument("--out", type=Path, default=OUT)
    a = ap.parse_args(argv)
    init = a.out / a.base / "readout0.safetensors"
    if not (a.zero_shot and init.exists()):  # --zero-shot needs the model only to write a missing init
        model, tok = load(a.base)
    if not init.exists():
        from decider_heads import init_from_lm_head
        ids = answer_token_ids(tok)
        init.parent.mkdir(parents=True, exist_ok=True)
        _write(init, {"weight": np.array(init_from_lm_head(model, ids).weight),
                      "ids": np.array([*ids["codes"], ids["yes"], ids["no"]], np.int32)})
    if a.zero_shot:
        from decider_train import zero_shot
        return zero_shot(a.data, a.out, a.base)
    for s in a.splits.split(","):
        rows = _read(a.data, s)
        groups = select(rows, a.limit)
        print(f"{s}: {sum(map(len, groups))} rows in {len(groups)} groups", flush=True)
        extract(model, tok, rows, groups, a.out / a.base, s)
        if a.two_orders and s == "test":
            rev = [[i for i in g if rows[i]["kind"] in PERMUTED] for g in groups]
            extract(model, tok, rows, [g for g in rev if g], a.out / a.base, f"{s}-rev", reverse=True)


if __name__ == "__main__":
    main()
