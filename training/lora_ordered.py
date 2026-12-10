#!/usr/bin/env -S uv run
"""mlx_lm.lora with rows in hash order instead of a seeded shuffle (#186).

mlx_lm shuffles batches with np.random.permutation, so adding rows reorders every row. Here each batch's place is
sha256(seed, epoch, its rows' text): rows two datasets share keep the same relative order, and new rows slot in
between. Baseline and candidate trained on the same seed are then nearly paired; another seed gives another order.

  uv run --project training python training/lora_ordered.py --config training/lora-v12.yaml   (same flags as mlx_lm.lora)
"""
import functools
import hashlib
import json
import sys

import mlx.core as mx
import mlx_lm
import numpy as np
from mlx_lm import lora
from mlx_lm.tuner import trainer
from mlx_lm.tuner.datasets import CacheDataset

# ponytail: iterate_batches below is mlx_lm 0.32.2's with one line changed; recheck it when mlx_lm moves.
assert mlx_lm.__version__ == "0.32.2", f"lora_ordered.py copies mlx_lm 0.32.2's iterate_batches, found {mlx_lm.__version__}"


def row_text(dataset, i: int) -> str:
    raw = dataset._data if isinstance(dataset, CacheDataset) else dataset
    return json.dumps(raw._data[i], sort_keys=True, ensure_ascii=False)


def iterate_batches(dataset, batch_size, max_seq_length, loop=False, seed=None, comm_group=None):
    if isinstance(dataset, CacheDataset):
        len_fn = lambda idx: dataset.itemlen(idx)
    else:
        len_fn = lambda idx: len(dataset[idx][0])
    idx = sorted(range(len(dataset)), key=len_fn)
    if len(dataset) < batch_size:
        raise ValueError(f"Dataset must have at least batch_size={batch_size} examples but only has {len(dataset)}.")
    offset, step = (comm_group.rank(), comm_group.size()) if comm_group is not None else (0, 1)
    if batch_size % step != 0:
        raise ValueError("The batch size must be divisible by the number of workers")
    batch_idx = [idx[i + offset : i + offset + batch_size : step] for i in range(0, len(idx) - batch_size + 1, batch_size)]
    texts = ["\n".join(row_text(dataset, j) for j in b) for b in batch_idx]
    epoch = 0
    while True:
        # The one change: hash order, not np.random.permutation.
        key = lambda b: hashlib.sha256(f"{seed}:{epoch}:{texts[b]}".encode()).digest()
        for i in sorted(range(len(batch_idx)), key=key):
            batch = [dataset[j] for j in batch_idx[i]]
            if len(batch[0]) == 2:
                batch, offsets = zip(*batch)
            else:
                offsets = [0] * len(batch)
            lengths = [len(x) for x in batch]
            if max(lengths) > max_seq_length:
                print(f"[WARNING] Some sequences are longer than {max_seq_length} tokens; truncating {max(lengths)}.")
            pad_to = 32
            max_length_in_batch = min(1 + pad_to * ((max(lengths) + pad_to - 1) // pad_to), max_seq_length)
            batch_arr = np.zeros((batch_size // step, max_length_in_batch), np.int32)
            for j in range(batch_size // step):
                truncated_length = min(lengths[j], max_seq_length)
                batch_arr[j, :truncated_length] = batch[j][:truncated_length]
                lengths[j] = truncated_length
            yield mx.array(batch_arr), mx.array(list(zip(offsets, lengths)))
        if not loop:
            break
        epoch += 1


def config_seed(argv: list[str]) -> int:
    """The run's seed as mlx_lm.lora resolves it: --seed, else the config's, else its default 0. trainer.train calls
    iterate_batches without one, so it has to be bound here or every run hashes with seed None."""
    import yaml
    if "--seed" in argv:
        return int(argv[argv.index("--seed") + 1])
    cfg = yaml.safe_load(open(argv[argv.index("--config") + 1])) if "--config" in argv else {}
    return int(cfg.get("seed", 0))


if __name__ == "__main__":
    seed = config_seed(sys.argv)
    print(f"lora_ordered: hash order seed {seed}", file=sys.stderr)
    lora.train = functools.partial(trainer.train, iterate_batches=functools.partial(iterate_batches, seed=seed))
    sys.argv[0] = "mlx_lm.lora"
    lora.main()
