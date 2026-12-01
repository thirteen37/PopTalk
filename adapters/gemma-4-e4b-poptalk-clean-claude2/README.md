# gemma-4-e4b-poptalk-clean-claude2

A LoRA adapter (rank 16, last 16 layers) for [`mlx-community/gemma-4-e4b-it-4bit`](https://huggingface.co/mlx-community/gemma-4-e4b-it-4bit), trained with `mlx_lm.lora` on about 16,600 PopTalk requests (dictation cleanup and voice edits) written and checked by Claude on PopTalk's default prompts (#156, 6,368 iterations). It's the E4B option in Settings; the E2B v7 fine-tune stays the default. PopTalk applies it as LoRA layers on the base model at load, unfused: fusing it into the 4-bit weights rounds most of it away. To rebuild it, see `training/` (`make_data_e4b_clean_claude2.zsh`, `lora-e4b-clean-claude2.yaml`).

**License:** this adapter is a derivative of Google's Gemma 4 E4B, which is released under the Apache License 2.0. The adapter is distributed under the same terms. Gemma is a trademark of Google LLC; this project is not affiliated with or endorsed by Google.
