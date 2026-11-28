#!/usr/bin/env zsh
# Builds training/out/v10/data/{train,valid}.jsonl for the E2B v10 adapter (#155): v7's items, byte for byte, plus
# change-one-word edits over a passage and whole-selection contrast rows (gen.py v10 section). Claude writes them, inputs
# and targets, through `claude -p` (#133): no GPU. write10 makes one call per file in training/out/v10/write/ and the
# teacher (PoptalkDatagen pipeline --model claude-cli:$CLAUDE_MODEL, default claude-opus-5-5, E4B's edit prompt) caches
# its replies in training/out/claude-cache, so a rerun is free; each step is skipped when its output exists. Reuses v6's
# speech and E4B teacher outputs for v7's items. Run from the repo root, outside the sandbox, after
# training/make_data_v6.zsh's slow steps and `swift build -c release`. Syncs lora-v10.yaml's iters to 40% of the real
# train rows. The items check fails on any phrase shared with a bench or held-out case (#115); ALLOW_PHRASES=1 lets it pass.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
v10=training/out/v10
[[ -s training/out/heard.jsonl && -s training/out/v6/teach_out.jsonl ]] || {
  print -u2 "needs training/out/heard.jsonl and training/out/v6/teach_out.jsonl: run training/make_data_v6.zsh"; exit 1
}
uv run --script training/contamination.py            # self-test
$gen write10                                         # only the calls whose file is missing
[[ -s $v10/teach.jsonl ]] || $gen teach10
[[ -s $v10/teach_out.jsonl ]] || {
  $dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --cache training/out/claude-cache < $v10/teach.jsonl > $v10/teach_out.part
  mv $v10/teach_out.part $v10/teach_out.jsonl
}
$gen build10
uv run --script training/contamination.py $v10/items.jsonl ${ALLOW_PHRASES:+--allow-phrases} > /dev/null
$dg render < $v10/items.jsonl > $v10/rendered.jsonl
$gen split10
n=$(wc -l < $v10/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-v10.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
