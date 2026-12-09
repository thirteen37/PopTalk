#!/usr/bin/env -S uv run
"""Picks the training rows a run sees by a hash of each row's text, not by shuffle-and-cut (#186).

A row is in when sha256(SALT + its line) falls below FRAC, so the pick doesn't depend on where the row sits or how
many rows the file has: adding rows never changes which old rows are in, and raising FRAC only adds rows. Train one
full pass over the output (iters = its row count); the mlx_lm seed then only sets the order.

  training/select_rows.py --frac 0.4 train.jsonl > picked.jsonl
"""
import argparse
import hashlib
import sys

SALT = b"poptalk-rows-1:"  # changing it rerolls every pick


def picked(line: str, frac: float) -> bool:
    h = hashlib.sha256(SALT + line.rstrip("\n").encode()).digest()
    return int.from_bytes(h[:8], "big") < frac * 2**64


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--frac", type=float, required=True)
    ap.add_argument("file")
    a = ap.parse_args()
    n = kept = 0
    with open(a.file) as f:
        for line in f:
            n += 1
            if picked(line, a.frac):
                kept += 1
                sys.stdout.write(line)
    print(f"select_rows: {kept}/{n} rows", file=sys.stderr)
