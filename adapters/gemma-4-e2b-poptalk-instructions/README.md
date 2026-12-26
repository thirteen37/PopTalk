# gemma-4-e2b-poptalk-instructions

A LoRA adapter (rank 16, last 22 layers) for [`mlx-community/gemma-4-e2b-it-4bit`](https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit), trained with `mlx_lm.lora` on synthetic dictations written by Claude (inputs and targets) to find the words said about the text ("colon", "put that in quotes") and reply with how they are written, or NONE. Trained with [`training/lora-meta2.yaml`](../../training/lora-meta2.yaml); data by [`training/meta_data.py`](../../training/meta_data.py). PopTalk swaps it in on the cleanup model for that call ([how it works](../../docs/how-it-works.md#spoken-instructions)).

Load it as an adapter; do not fuse it into the 4-bit base, since requantizing rounds most of it away.

**License:** this adapter is a derivative of Google's Gemma 4 E2B, which is released under the Apache License 2.0. The adapter is distributed under the same terms. Gemma is a trademark of Google LLC; this project is not affiliated with or endorsed by Google.
