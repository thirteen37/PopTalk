#!/usr/bin/env -S uv run
"""Seed soup: merge N LoRA adapters of one recipe (same base, keys, layers, rank, scale; other seeds) into one (#215).

mlx_lm's LoRALinear adds scale * (x @ A) @ B, A (in, r) and B (r, out), so each module's update is ΔW = scale·A·B.
Seeds start from different random A, so A and B can't be averaged on their own: the soup averages the products.
  --exact   A* = [A1 … AN] (rank axis), B* = [B1; …; BN] / N: rank N·r, ΔW* is exactly the mean ΔW.
  default   the mean ΔW cut back to the config rank by SVD (QR both factors, SVD the N·r core, keep the top r,
            singular values split evenly between A and B): same rank, keys and layers as the inputs, so it keeps
            FastQLoRALinear's speed and stays swappable with the format adapter. Prints each module's relative
            Frobenius truncation error (the energy left out) and the mean/max.
scale is unchanged either way. Runs on the CPU in numpy (float64); writes the inputs' dtype.

  uv run --project training python training/merge_adapters.py OUT DIR1 DIR2 DIR3 [--exact]
"""
import argparse
import json
import sys
from pathlib import Path

import numpy as np
from safetensors.numpy import load_file, save_file

SAME = ("model", "fine_tune_type", "num_layers", "lora_parameters")  # what must match across the inputs


def exact(As, Bs):
    return np.concatenate(As, axis=1), np.concatenate(Bs, axis=0) / len(Bs)


def truncate(A, B, r):
    """Rank-r (A, B) whose product is the best rank-r approximation of A·B, and the relative Frobenius error."""
    qa, ra = np.linalg.qr(A)
    qb, rb = np.linalg.qr(B.T)
    u, s, vt = np.linalg.svd(ra @ rb.T)
    root = np.sqrt(s[:r])
    err = np.sqrt((s[r:] ** 2).sum() / (s**2).sum()) if s.any() else 0.0
    return qa @ (u[:, :r] * root), (root[:, None] * vt[:r]) @ qb.T, float(err)


def merge(configs, weights, keep_rank):
    """(config, weights, {module: error}) for the soup of `weights` (dicts of key -> array). keep_rank: SVD back to
    the config rank; else the exact rank-N·r concat."""
    for c in configs[1:]:
        diff = [k for k in SAME if c.get(k) != configs[0].get(k)]
        assert not diff, f"adapters differ in {diff}"
    assert configs[0].get("fine_tune_type", "lora") == "lora", "only plain LoRA adapters merge (no DoRA, no full)"
    keys = set(weights[0])
    assert all(set(w) == keys for w in weights), "adapters have different keys"
    r, n = configs[0]["lora_parameters"]["rank"], len(weights)
    out, errors = {}, {}
    for mod in sorted(k.removesuffix(".lora_a") for k in keys if k.endswith(".lora_a")):
        As = [w[mod + ".lora_a"].astype(np.float64) for w in weights]
        Bs = [w[mod + ".lora_b"].astype(np.float64) for w in weights]
        A, B = exact(As, Bs)
        if keep_rank:
            A, B, errors[mod] = truncate(A, B, r)
        dtype = weights[0][mod + ".lora_a"].dtype
        out[mod + ".lora_a"], out[mod + ".lora_b"] = A.astype(dtype), B.astype(dtype)
    assert len(out) == len(keys), f"keys besides lora_a/lora_b: {sorted(keys - set(out))[:3]}"
    config = json.loads(json.dumps(configs[0]))
    config["lora_parameters"]["rank"] = r if keep_rank else n * r
    return config, out, errors


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("out")
    ap.add_argument("dirs", nargs="+")
    ap.add_argument("--exact", action="store_true", help="rank N·r concat, no truncation")
    a = ap.parse_args(argv)
    configs = [json.loads((Path(d) / "adapter_config.json").read_text()) for d in a.dirs]
    weights = [load_file(str(Path(d) / "adapters.safetensors")) for d in a.dirs]
    config, out, errors = merge(configs, weights, keep_rank=not a.exact)
    for mod, e in errors.items():
        print(f"{e:.4f}  {mod}")
    if errors:
        e = np.array(list(errors.values()))
        print(f"truncation error over {len(e)} modules: mean {e.mean():.4f}, max {e.max():.4f}", file=sys.stderr)
    o = Path(a.out)
    o.mkdir(parents=True, exist_ok=True)
    save_file(out, str(o / "adapters.safetensors"))
    (o / "adapter_config.json").write_text(json.dumps(config, indent=4) + "\n")
    print(f"merge_adapters: {len(a.dirs)} adapters -> {o} (rank {config['lora_parameters']['rank']})", file=sys.stderr)


if __name__ == "__main__":
    main()
