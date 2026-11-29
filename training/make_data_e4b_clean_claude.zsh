#!/usr/bin/env zsh
# Builds training/out/e4b-clean-claude/data/{train,valid}.jsonl (#156): every e4b-clean row rewritten by Claude, inputs
# and targets both, in its per-category mix: the template, pool and audio rows, and the template inputs of the
# Claude-taught tone, translate, rephrase and run-on rows (gen.py "E4B Clean, all Claude-written" section). Claude
# writes rows through `claude -p` (write-cc, one file per call in $out/write/, token counts in $out/write/usage.jsonl);
# PoptalkDatagen pipeline --model claude-cli:$CLAUDE_MODEL (default claude-opus-5-5) answers them on E4B's Clean
# prompts, batched, replies cached in training/out/claude-cache; build-cc keeps the replies that agree with the writer.
# Every step reruns, paying only for calls not made yet. A usage or rate limit stops write-cc (no new calls) and the
# teacher (after its two retries) with an error; rerun later to resume from the saved files. No GPU.
#   CC_DRY=1   write only each category's first call, then stop after build-cc's per-category drop table
#   DRY=N      at most N teacher batch calls (DRY=0: count them only)
#   CC_JOBS=N  parallel writer calls (default 6)
# Run from the repo root, outside the sandbox, after training/make_data_e4b_clean.zsh and `swift build -c release`.
# Syncs lora-e4b-clean-claude.yaml's iters to 40% of the real train rows.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
out=training/out/e4b-clean-claude
[[ -s training/out/e4b-clean/items.jsonl ]] || { print -u2 "needs training/out/e4b-clean: run training/make_data_e4b_clean.zsh"; exit 1 }
uv run --script training/contamination.py            # self-test
$gen write-cc
$gen teach-cc
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part
mv $out/teach_out.part $out/teach_out.jsonl
$gen build-cc
[[ -z ${CC_DRY:-} && -z ${DRY:-} ]] || { print "dry run: stopped after build-cc"; exit 0 }
uv run --script training/contamination.py $out/items.jsonl > /dev/null
$dg render < $out/items.jsonl > $out/rendered.jsonl
$gen split-cc
n=$(wc -l < $out/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-e4b-clean-claude.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
