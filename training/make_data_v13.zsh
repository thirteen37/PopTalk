#!/usr/bin/env zsh
# Builds training/out/v13/data/{train,valid}.jsonl for the E2B v13 adapters (#186): v7h's train rows byte for byte plus
# every kept new row (gen.py v13 section, docs/reviews/2026-12-10-scope-rows.md): v12's restatements, number controls,
# lookalike keeps and scope fixes (far rows without a person slot, capped), from v12's teach rows and cached teacher
# replies; and Claude-written scope keeps, second-slot fixes, predicate-adjective fixes and matched "change X to Y"
# pairs (X in the passage / X swapped out). Claude writes them through `claude -p` (one file per call in
# training/out/v13/write/, cost in write/usage.jsonl) and a second Claude checks each as the teacher on the default
# prompts (PoptalkDatagen pipeline --prompts default; replies cached in training/out/claude-cache, per-call cost in
# training/out/v13/teach.log). No GPU. Every step reruns, paying only for calls not made yet.
#   DRY=0   count the writer calls and the teacher batch calls only, then build13's counts and stop
#   DRY=N   at most N teacher batch calls, then build13's counts and stop
# Needs v12's write files and teach.jsonl (make_data_v12.zsh), v7's and v7h's data, and `swift build -c release`.
# Run from the repo root, outside the sandbox. The personal scan takes the name and email from git config plus
# CC_PERSONAL (comma-separated: your handles, other email domains); never written here. Syncs iters (one pass over the
# rows), decay steps (iters/4) and steps_per_eval (iters/2) in lora-v13.yaml and lora-v13-l22.yaml.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
v13=training/out/v13
mkdir -p $v13
uv run --script training/contamination.py            # self-test
$gen write13                                         # only the calls whose file is missing; DRY=0: none
$gen teach13
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $v13/teach.jsonl > $v13/teach_out.part 2> >(tee -a $v13/teach.log >&2)
mv $v13/teach_out.part $v13/teach_out.jsonl
$gen build13
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build13"; exit 0 }
uv run --script training/contamination.py $v13/items.jsonl > /dev/null
$dg render < $v13/items.jsonl > $v13/rendered.jsonl
$gen split13
n=$(wc -l < $v13/data/train.jsonl | tr -d ' ')
for c in training/lora-v13.yaml training/lora-v13-l22.yaml; do
  sed -i '' -E "s/^iters: [0-9]+/iters: $n/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$((n / 4))/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((n / 2))/" $c
done
print "train $n rows -> $n iters ($((n / 4)) optimizer steps)"
