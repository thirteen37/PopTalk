#!/usr/bin/env zsh
# Builds training/out/claude4/data/{train,valid}.jsonl (#156): e4b-clean-claude2's edit rows as built, plus new
# Claude-written dictation rows shaped like real use (gen.py "claude4" section; docs/reviews/2026-12-02-real-usage-
# profile.md): coding-agent terminals, short transcripts, busy screens, few swaps to a screen term. Same writer
# (`claude -p`, one file per call in $out/write/, token counts and cost in $out/write/usage.jsonl) and teacher
# (PoptalkDatagen pipeline --prompts default, replies cached in training/out/claude-cache, per-call cost in
# $out/teach.log) as make_data_e4b_clean_claude3.zsh. Every step reruns, paying only for calls not made yet. No GPU.
#   CC4_CALLS=N  writer calls 0..N-1 (15 rows each; default 1); raise it to write more, the made ones are kept
#   CC_EFFORT    the writer's `claude -p --effort` (unset: the CLI's default)
#   DRY=N        at most N teacher batch calls (DRY=0: count them only), then build-cc4's counts and stop
# Run from the repo root, outside the sandbox, after make_data_e4b_clean_claude2.zsh and `swift build -c release`.
# Syncs lora-e2b-claude4.yaml's iters to 40% of the real train rows.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
out=training/out/claude4
[[ -s training/out/e4b-clean-claude2/data/train.jsonl ]] || { print -u2 "needs e4b-clean-claude2: run training/make_data_e4b_clean_claude2.zsh"; exit 1 }
$gen write-cc4
$gen teach-cc4
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part 2> >(tee -a $out/teach.log >&2)
mv $out/teach_out.part $out/teach_out.jsonl
$gen build-cc4
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build-cc4"; exit 0 }
uv run --script training/contamination.py $out/items.jsonl > /dev/null
$dg render < $out/items.jsonl > $out/rendered.jsonl
$gen split-cc4
n=$(wc -l < $out/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-e2b-claude4.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
