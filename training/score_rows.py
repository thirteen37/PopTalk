#!/usr/bin/env -S uv run
"""Screen candidate training rows by the current adapter's loss (#217): rows it already gets right teach little.

score: per-row mean NLL of the assistant turn, the prompt masked exactly as mlx_lm.lora with mask_prompt (its
ChatDataset.process for the tokens and offset, its default_loss for the loss, max_seq_length truncation as in its
batching). --greedy adds an exact-match flag (greedy decode of the prompt == the target, stripped); much slower.
Output is one JSONL line per row, {"i", "loss", "tokens"[, "exact"]}: never any row text. Holds the GPU (forward
passes on E2B, minutes for a few thousand rows; --greedy decodes each target too), so ask before running it.

  uv run --project training python training/score_rows.py score ROWS.jsonl \
      [--model mlx-community/gemma-4-e2b-it-4bit] [--adapter adapters/gemma-4-e2b-poptalk-v7] [--greedy] > scores.jsonl

ROWS: {"messages": [...]} per line, the last an assistant turn (training/out/*/data/train.jsonl, or a set's
rendered.jsonl, which also has each row's "id"). Pass --adapter "" to score the bare base.

select: keep the rows the adapter hasn't learnt, per category; writes the kept ROWS lines (input order) to stdout
and kept/total per category to stderr. A row's category is its items.jsonl entry's baseCat/cat (by "id", --items),
else its own "cat", else "-".

  uv run --project training python training/score_rows.py select ROWS.jsonl scores.jsonl \
      --items training/out/claude6/items.jsonl (--min-loss 0.05 | --keep-frac 0.5) > kept.jsonl

--min-loss drops rows below it; --keep-frac keeps each category's hardest fraction; with both, the threshold first,
then at most that fraction of the category.
"""
import argparse
import json
import math
import sys
from collections import Counter, defaultdict

BASE = "mlx-community/gemma-4-e2b-it-4bit"
ADAPTER = "adapters/gemma-4-e2b-poptalk-v7"


def score_row(model, tokenizer, row, max_seq_length=3072, greedy=False):
    import mlx.core as mx
    from mlx_lm.tuner.datasets import ChatDataset
    from mlx_lm.tuner.trainer import default_loss

    tokens, offset = ChatDataset([], tokenizer, mask_prompt=True).process(row)
    tokens = tokens[:max_seq_length]
    loss, n = default_loss(model, mx.array([tokens]), mx.array([[offset, len(tokens)]]))
    out = {"loss": round(loss.item(), 5), "tokens": int(n.item())}
    if greedy:
        from mlx_lm import generate
        text = generate(model, tokenizer, tokens[:offset], max_tokens=len(tokens) - offset + 16)
        out["exact"] = text.strip() == row["messages"][-1]["content"].strip()
    return out


def select(cats, losses, min_loss=None, keep_frac=None):
    """Indices kept: per category, losses >= min_loss, then the top ceil(keep_frac * category size) by loss."""
    by = defaultdict(list)
    for i, c in enumerate(cats):
        by[c].append(i)
    keep = set()
    for idx in by.values():
        cand = [i for i in idx if min_loss is None or losses[i] >= min_loss]
        if keep_frac is not None:
            cand = sorted(cand, key=lambda i: -losses[i])[: math.ceil(keep_frac * len(idx))]
        keep.update(cand)
    return keep


def jl(path):
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("score")
    s.add_argument("rows")
    s.add_argument("--model", default=BASE)
    s.add_argument("--adapter", default=ADAPTER)
    s.add_argument("--greedy", action="store_true")
    s.add_argument("--max-seq-length", type=int, default=3072)
    p = sub.add_parser("select")
    p.add_argument("rows")
    p.add_argument("scores")
    p.add_argument("--items")
    p.add_argument("--min-loss", type=float)
    p.add_argument("--keep-frac", type=float)
    a = ap.parse_args(argv)

    if a.cmd == "score":
        from mlx_lm import load
        model, tokenizer = load(a.model, adapter_path=a.adapter or None)
        for i, row in enumerate(jl(a.rows)):
            print(json.dumps({"i": i} | score_row(model, tokenizer, row, a.max_seq_length, a.greedy)), flush=True)
        return

    assert a.min_loss is not None or a.keep_frac is not None, "give --min-loss and/or --keep-frac"
    with open(a.rows) as f:
        lines = [line for line in f if line.strip()]
    losses = {s["i"]: s["loss"] for s in jl(a.scores)}
    assert set(losses) == set(range(len(lines))), f"{len(losses)} scores for {len(lines)} rows"
    items = {it["id"]: it.get("baseCat", it["cat"]) for it in jl(a.items)} if a.items else {}
    rows = [json.loads(line) for line in lines]
    cats = [items.get(r.get("id")) or r.get("cat") or "-" for r in rows]
    keep = select(cats, [losses[i] for i in range(len(lines))], a.min_loss, a.keep_frac)
    sys.stdout.writelines(line for i, line in enumerate(lines) if i in keep)
    total, kept = Counter(cats), Counter(cats[i] for i in keep)
    for c in sorted(total):
        print(f"{kept[c]:5d}/{total[c]:<5d} {c}", file=sys.stderr)
    print(f"select: {len(keep)}/{len(lines)} rows kept", file=sys.stderr)


if __name__ == "__main__":
    main()
