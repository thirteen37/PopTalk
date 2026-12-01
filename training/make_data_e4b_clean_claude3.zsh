#!/usr/bin/env zsh
# Builds training/out/e4b-clean-claude3/data/{train,valid}.jsonl (#156): e4b-clean-claude2's train and valid as built,
# plus Claude-written screen-name rows taught by contrast (gen.py "e4b-clean-claude3" section): d-name-contrast pairs
# (one transcript over a screen that swaps the name and one that keeps it) and e-name-pick edits. Same writer
# (write-cc3: `claude -p`, one file per call in $out/write/, token counts in $out/write/usage.jsonl) and teacher
# (PoptalkDatagen pipeline --prompts default, replies cached in training/out/claude-cache, per-call cost in
# $out/teach.log) as make_data_e4b_clean_claude2.zsh. Every step reruns, paying only for calls not made yet. No GPU.
#   DRY=N   at most N teacher batch calls (DRY=0: count them only), then build-cc3's table and stop
# Run from the repo root, outside the sandbox, after make_data_e4b_clean_claude2.zsh and `swift build -c release`.
# Syncs lora-e4b-clean-claude3.yaml's iters to 40% of the real train rows.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
out=training/out/e4b-clean-claude3
[[ -s training/out/e4b-clean-claude2/data/train.jsonl ]] || { print -u2 "needs e4b-clean-claude2: run training/make_data_e4b_clean_claude2.zsh"; exit 1 }
$gen write-cc3
$gen teach-cc3
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part 2> >(tee -a $out/teach.log >&2)
mv $out/teach_out.part $out/teach_out.jsonl
$gen build-cc3
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build-cc3"; exit 0 }
uv run --script training/contamination.py $out/items.jsonl > /dev/null
$dg render < $out/items.jsonl > $out/rendered.jsonl
$gen split-cc3
n=$(wc -l < $out/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-e4b-clean-claude3.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
