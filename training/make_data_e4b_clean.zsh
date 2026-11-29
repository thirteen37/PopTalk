#!/usr/bin/env zsh
# Builds training/out/e4b-clean/data/{train,valid}.jsonl for the E4B Clean adapter (#156), one adapter per cleanup
# level: build7's items, Clean only, with v7's teacher inputs (tone, translate and rephrase edits, d-teach-runon)
# answered by Claude instead of E4B (gen.py "E4B, an adapter per cleanup level" section). The teacher is
# PoptalkDatagen pipeline --model claude-cli:$CLAUDE_MODEL (default claude-opus-5-5): `claude -p` in batches on E4B's
# Clean prompts, no GPU, replies cached in training/out/claude-cache (a rerun is free). DRY=N stops after N batch
# calls; DRY=0 only counts the calls still to make. Each step is skipped when its output exists. build-e4b-clean and
# split-e4b-clean fail on any Verbatim or Polished row. Run from the repo root, outside the sandbox, after
# training/make_data_v6.zsh's slow steps and `swift build -c release`. Syncs lora-e4b-clean.yaml's iters to 40% of the
# real train rows. The items check fails on any phrase shared with a bench or held-out case (#115); ALLOW_PHRASES=1
# lets it pass.
set -euo pipefail
gen=(uv run --script training/gen.py)
dg=${DG:-.build/release/PoptalkDatagen}
out=training/out/e4b-clean
[[ -s training/out/heard.jsonl && -s training/out/v6/teach.jsonl ]] || {
  print -u2 "needs training/out/heard.jsonl and training/out/v6/teach.jsonl: run training/make_data_v6.zsh"; exit 1
}
uv run --script training/contamination.py            # self-test
[[ -s $out/teach.jsonl ]] || $gen teach-e4b-clean
[[ -s $out/teach_out.jsonl ]] || {
  $dg pipeline --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --cache training/out/claude-cache \
    ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part
  [[ -z ${DRY:-} ]] || { print "dry run: $out/teach_out.part"; exit 0 }
  mv $out/teach_out.part $out/teach_out.jsonl
}
$gen build-e4b-clean
uv run --script training/contamination.py $out/items.jsonl ${ALLOW_PHRASES:+--allow-phrases} > /dev/null
$dg render < $out/items.jsonl > $out/rendered.jsonl
$gen split-e4b-clean
n=$(wc -l < $out/data/train.jsonl); s=$((n * 2 / 5 / 4))
sed -i '' -E "s/^iters: [0-9]+/iters: $((s * 4))/; s/(arguments: \[1\.0e-4, )[0-9]+/\1$s/; s/^steps_per_eval: [0-9]+/steps_per_eval: $((s * 2))/" training/lora-e4b-clean.yaml
print "train $n rows -> $((s * 4)) iters ($s optimizer steps)"
