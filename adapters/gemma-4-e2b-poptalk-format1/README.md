# gemma-4-e2b-poptalk-format1

A LoRA adapter (rank 16, last 16 layers) for [`mlx-community/gemma-4-e2b-it-4bit`](https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit), trained with `mlx_lm.lora` on 3,528 synthetic PopTalk format requests (#170): a cleaned-up dictation laid out in a style given as a prompt (built-in, edited or invented styles), with Claude-written targets that keep every word. One epoch, 3,528 iterations. It has the same shape as `gemma-4-e2b-poptalk-v7`, so PopTalk swaps its weights in for v7's for each format call, unfused: fusing it into the 4-bit weights rounds most of it away. To rebuild it, see `training/` (`make_data_format.zsh`, `lora-format1.yaml`).

**License:** this adapter is a derivative of Google's Gemma 4 E2B, which is released under the Apache License 2.0. The adapter is distributed under the same terms. Gemma is a trademark of Google LLC; this project is not affiliated with or endorsed by Google.
