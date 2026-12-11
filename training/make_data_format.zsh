#!/usr/bin/env zsh
# Builds training/out/$FMT_SET/data/{train,valid}.jsonl (FMT_SET: format1, the default, or format2, …) and, for
# format1, bench/format-heldout.jsonl for the general formatter adapter (#170; training/format_data.py). Claude writes styles (invented, edited built-ins, shipped built-ins) and the cleaned-up
# texts they format (`claude -p`, one file per call in training/out/$FMT_SET/write/); the teacher, Claude through the
# app's own Pipeline.format (PoptalkDatagen format, batched, replies cached in training/out/claude-cache), formats
# them; code keeps a row only if the reply passed the app's word check and the writer's checks. Every step reruns,
# paying only for calls not made yet. No GPU.
#   FMT_OWN / FMT_EDITED / FMT_SHIPPED / FMT_FOCUS and FMT_H_*: writer calls per kind (format_data.py)
#   FMT_FROM=SET    start from SET's writer files (copied, none overwritten): its rows are taught again from the cache,
#                   so they cost nothing and are scored with today's word check
#   FMT_HELDOUT=keep  leave bench/format-heldout.jsonl as it is: its rows aren't taught, its texts kept out of training
#   format2 (#193):  FMT_SET=format2 FMT_FROM=format1 FMT_HELDOUT=keep FMT_FOCUS=72 zsh training/make_data_format.zsh
#   CC_PERSONAL  comma-separated strings of the person running this (name, handle, emails), on top of git config's:
#                `claude -p` sees their profile; a row with one is dropped, and `scan` fails on any left
#   DRY=N        at most N teacher batch calls, then stop after build
# Run from the repo root, outside the sandbox, after `swift build -c release`. Syncs lora-$FMT_SET.yaml's iters.
set -euo pipefail
fd=(uv run --script training/format_data.py)
dg=${DG:-.build/release/PoptalkDatagen}
export FMT_SET=${FMT_SET:-format1}
out=training/out/$FMT_SET
if [[ -n ${FMT_FROM:-} ]]; then mkdir -p $out/write; cp -n training/out/$FMT_FROM/write/*.json $out/write/ || true; fi
$fd write
$fd teach
$dg format --model claude-cli:${CLAUDE_MODEL:-claude-opus-5-5} --cache training/out/claude-cache --batch 12 \
  ${=DRY:+--max-batches $DRY} < $out/teach.jsonl > $out/teach_out.part 2> >(tee -a $out/teach.log >&2)
mv $out/teach_out.part $out/teach_out.jsonl
$fd build
[[ -z ${DRY:-} ]] || { print "dry run: stopped after build"; exit 0 }
jq -c '{id, style, input, target}' $out/items.jsonl | $dg render-format > $out/rendered.jsonl
$fd split
$fd scan
