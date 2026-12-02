#!/usr/bin/env zsh
# Builds training/out/claude6/data/{train,valid}.jsonl (#156): claude5's rows as built, plus new Claude-written edit
# rows shaped like real use (gen.py "claude6" section; docs/reviews/2026-12-02-real-usage-profile.md): a selection the
# user typed in a coding-agent terminal, a chat or a note, over a busy screen, and a short spoken instruction, mostly
# a change to one span of a longer passage. Same writer (`claude -p`, one file per call in $out/write/, token counts
# and cost in $out/write/usage.jsonl) and teacher (PoptalkDatagen pipeline --prompts default, replies cached in
# training/out/claude-cache, per-call cost in $out/teach.log) as make_data_claude4.zsh. Every step reruns, paying only
# for calls not made yet. No GPU.
#   CC6_CALLS=N  writer calls 0..N-1 (12 rows each; default 1); raise it to write more, the made ones are kept
#   CC6A_CALLS=N the same for the second round's e-real-absent calls (X not in the selection, busy screen; default 0)
#   CC6B_CALLS=N the same for its screenless one-span calls (default 0)
#   CC_PERSONAL  comma-separated strings of the person running this (name, handle, emails), on top of git config's:
#                `claude -p` sees their profile; a written row with one is dropped and build-cc6 fails on any left
#   CC_EFFORT    the writer's `claude -p --effort` (unset: the CLI's default)
#   DRY=N        at most N teacher batch calls (DRY=0: count them only), then build-cc6's counts and stop
# Run from the repo root, outside the sandbox, after training/out/claude5/data exists (combine_claude5.py) and
# `swift build -c release`. Syncs lora-e2b-claude6.yaml's iters to 40% of the real train rows.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
out=training/out/claude6
[[ -s training/out/claude5/data/train.jsonl ]] || { print -u2 "needs claude5: run training/combine_claude5.py"; exit 1 }
$gen write-cc6
$gen teach-cc6
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part 2> >(tee -a $out/teach.log >&2)
mv $out/teach_out.part $out/teach_out.jsonl
$gen build-cc6
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build-cc6"; exit 0 }
uv run --script training/contamination.py $out/items.jsonl > /dev/null
$dg render < $out/items.jsonl > $out/rendered.jsonl
$gen split-cc6
n=$(wc -l < $out/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-e2b-claude6.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
