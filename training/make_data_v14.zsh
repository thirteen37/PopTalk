#!/usr/bin/env zsh
# Builds training/out/v14/data/{train,valid}.jsonl for the E2B v10 adapters (#219): v13's train rows byte for byte plus
# every kept new row (gen.py v14 section), edits over a passage written as matched pairs: "change X to Y" with X
# present / absent, "cut X" with X present / absent, and "change X to Y" with X a loose mishearing of a word in the
# passage / with nothing that sounds like it. The new rows alone go to training/out/v14/new.jsonl, for the loss screen
# (score_rows.py). Claude writes them through `claude -p` (one file per call in training/out/v14/write/, cost in
# write/usage.jsonl) and a second Claude checks each as the teacher on the default prompts (PoptalkDatagen pipeline
# --prompts default; replies cached in training/out/claude-cache, per-call cost in training/out/v14/teach.log). No GPU.
# Every step reruns, paying only for calls not made yet.
#   DRY=0   count the writer calls and the teacher batch calls only, then build14's counts and stop
#   DRY=N   at most N teacher batch calls, then build14's counts and stop
# Needs v13's data (make_data_v13.zsh) and `swift build -c release`. Run from the repo root, outside the sandbox. The
# personal scan takes the name and email from git config plus CC_PERSONAL (comma-separated: your handles, other email
# domains); never written here. Syncs iters (one pass over the rows), decay steps (iters/4) and steps_per_eval
# (iters/2) in lora-v14-l22.yaml.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
v14=training/out/v14
mkdir -p $v14
uv run --script training/contamination.py            # self-test
$gen write14                                         # only the calls whose file is missing; DRY=0: none
$gen teach14
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $v14/teach.jsonl > $v14/teach_out.part 2> >(tee -a $v14/teach.log >&2)
mv $v14/teach_out.part $v14/teach_out.jsonl
$gen build14
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build14"; exit 0 }
uv run --script training/contamination.py $v14/items.jsonl > /dev/null
$dg render < $v14/items.jsonl > $v14/rendered.jsonl
$gen split14
n=$(wc -l < $v14/data/train.jsonl | tr -d ' ')
sed -i '' -E "s/^iters: [0-9]+/iters: $n/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$((n / 4))/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((n / 2))/" \
  training/lora-v14-l22.yaml
print "train $n rows -> $n iters ($((n / 4)) optimizer steps); new rows in $v14/new.jsonl"
