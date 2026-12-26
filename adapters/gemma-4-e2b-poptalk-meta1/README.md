# gemma-4-e2b-poptalk-meta1

**An experiment, not used by the app.** A LoRA adapter (rank 16, last 22 layers) for [`mlx-community/gemma-4-e2b-it-4bit`](https://huggingface.co/mlx-community/gemma-4-e2b-it-4bit), trained with `mlx_lm.lora` on 2,574 Claude-written rows for a separate pass over a raw dictation: it finds words said about the text ("colon", "put that in quotes", "new line") and replies with one `as heard => as written` line per change, or `NONE`. Two epochs, 5,148 iterations. Same shape as `gemma-4-e2b-poptalk-v10`. The prompt is `PROMPT` in `training/meta_data.py`; to rebuild it, see there and `training/lora-meta1.yaml`.

Held-out rows right (`training/meta_heldout.jsonl`, `training/meta_pass.py`): mention 48/48, plain 47/48, fragment 16/17, pair 22/24, symbol 36/48, how 13/22, mixed 12/23. It missed the 85% bar set for symbol rows, so it was not replayed on real dictations. The most common miss (about a third) is a dictation with two or more instructions, where it carries out only some, or names a repeated "new line" that the edit form then voids. Rows with no instruction take about 60 to 75 ms.

**License:** this adapter is a derivative of Google's Gemma 4 E2B, which is released under the Apache License 2.0. The adapter is distributed under the same terms. Gemma is a trademark of Google LLC; this project is not affiliated with or endorsed by Google.
