#!/usr/bin/env zsh
# Builds training/out/v11/data/{train,valid}.jsonl for the E2B v11 adapter (#186): v7's items plus Claude-written
# self-corrections whose fix replaces one phrase while the details around it stay (d-scope-fix), and the same cue
# words kept as content (d-scope-keep); gen.py v11 section. Claude writes them through `claude -p` (one file per call
# in training/out/v11/write/, cost in write/usage.jsonl) and a second Claude checks each as the teacher on the default
# prompts (PoptalkDatagen pipeline --prompts default; replies cached in training/out/claude-cache, per-call cost in
# training/out/v11/teach.log). No GPU. Every step reruns, paying only for calls not made yet.
#   V11_FIX=N V11_KEEP=N  writer calls per family (default 36 and 12, 20 rows each)
#   DRY=N                 at most N teacher batch calls (DRY=0: count them only), then build11's counts and stop
# Reuses v6's speech and E4B teacher outputs for v7's items. Run from the repo root, outside the sandbox, after
# training/make_data_v6.zsh's slow steps and `swift build -c release`. Syncs lora-v11.yaml's iters to 40% of the real
# train rows. The items check fails on any phrase shared with a bench or held-out case (#115). build11 fails on the
# runner's own name or email in a row (cc_personal: git config and CC_PERSONAL, never written here).
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
v11=training/out/v11
[[ -s training/out/heard.jsonl && -s training/out/v6/teach_out.jsonl ]] || {
  print -u2 "needs training/out/heard.jsonl and training/out/v6/teach_out.jsonl: run training/make_data_v6.zsh"; exit 1
}
uv run --script training/contamination.py            # self-test
$gen write11                                         # only the calls whose file is missing
$gen teach11
$dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --prompts default --cache training/out/claude-cache \
  ${=DRY:+--max-batches $DRY} < $v11/teach.jsonl > $v11/teach_out.part 2> >(tee -a $v11/teach.log >&2)
mv $v11/teach_out.part $v11/teach_out.jsonl
$gen build11
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build11"; exit 0 }
uv run --script training/contamination.py $v11/items.jsonl > /dev/null
$dg render < $v11/items.jsonl > $v11/rendered.jsonl
$gen split11
n=$(wc -l < $v11/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-v11.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
