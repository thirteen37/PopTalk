#!/usr/bin/env zsh
# Builds training/out/v12/data/{train,valid}.jsonl for the E2B v12 adapter (#186): v7's train rows byte for byte plus
# Claude-written rows (gen.py v12 section, from docs/reviews/2026-12-10-v11-regressions.md): scope fixes (v11's near
# rows, new far rows with a clause between the wrong phrase and the cue, a few May fixes), number controls, no-cue
# restatements, lookalike keeps and "change X to Y" with X absent. Claude writes them through `claude -p` (one file per
# call in training/out/v12/write/, cost in write/usage.jsonl) and a second Claude checks each as the teacher on the
# default prompts (PoptalkDatagen pipeline --prompts default; replies cached in training/out/claude-cache, per-call
# cost in training/out/v12/teach.log). No GPU. Every step reruns, paying only for calls not made yet: with the write
# files and the cache in place, a rerun calls no Claude at all.
#   DRY=N   at most N teacher batch calls (DRY=0: count them only), then build12's counts and stop
# Needs v11's write files and teach.jsonl (make_data_v11.zsh), v7's and v7h's data, and `swift build -c release`.
# Run from the repo root, outside the sandbox. The personal scan takes the name and email from git config plus
# CC_PERSONAL (comma-separated: your handles, other email domains); never written here. Syncs lora-v12.yaml's iters
# (one pass over the selected rows), decay steps (iters/4) and steps_per_eval (iters/2).
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
v12=training/out/v12
uv run --script training/contamination.py            # self-test
$gen write12                                         # only the calls whose file is missing
$gen teach12
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $v12/teach.jsonl > $v12/teach_out.part 2> >(tee -a $v12/teach.log >&2)
mv $v12/teach_out.part $v12/teach_out.jsonl
$gen build12
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build12"; exit 0 }
uv run --script training/contamination.py $v12/items.jsonl > /dev/null
$dg render < $v12/items.jsonl > $v12/rendered.jsonl
$gen split12
n=$(wc -l < $v12/data/train.jsonl | tr -d ' ')
sed -i '' -E "s/^iters: [0-9]+/iters: $n/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$((n / 4))/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((n / 2))/" training/lora-v12.yaml
print "train $n rows -> $n iters ($((n / 4)) optimizer steps)"
