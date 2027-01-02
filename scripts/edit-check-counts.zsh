#!/usr/bin/env zsh
# Counts-only look at opt-in history for "Ask before an unsure edit" (`EditCheck`): the spoken edits it checked, how many
# were made or held back, and of the held ones how many were accepted (a tap), then undone, or ignored. Never text.
# Usage: edit-check-counts.zsh [--since DATE] [history.jsonl ...]
#   (defaults: this Mac's history plus every Mac's synced file; DATE is UTC, e.g. 2027-01-03)
# fixed: undone, or corrected by a later edit, said again or typed over: a change made that may have been wrong.
# By how sure it was (0-1) the last rows say what another limit would have held back.
set -euo pipefail
zparseopts -D -E -F -- -since:=since || exit 1
files=("$@")
(( $#files )) || files=(
  ~/Library/Application\ Support/Poptalk/history/history.jsonl(N)
  ~/Library/Mobile\ Documents/com~apple~CloudDocs/PopTalk/history/history-*.jsonl(N)
)
(( $#files )) || { print -u2 "No history files found."; exit 1 }
cat -- $files | jq -nrR --arg since "${since[-1]:-}" '
  [inputs | fromjson? | select(type == "object")]
  | (map(select(.type != "request")) | group_by(.id) | map({key: .[0].id, value: map(select(.text == null or .type != "nearestAccepted") | .type)}) | from_entries) as $after
  | [map(select(.type == "request" and .at >= $since)) | unique_by(.id)[]
     | . as $r | ((.trace // [])[] | select(.name == "editCheck")) as $c | ($after[$r.id] // []) as $e
     | {held: $c.fired, sure: ($c.note // "0" | tonumber), accepted: ($e | index("nearestAccepted") != null),
        fixed: ($e | any(. == ("undo", "correction", "redictation", "typedCorrection")))}] as $all
  | ($all | map(select(.held))) as $held | ($all | map(select(.held | not))) as $made
  | def n(f): map(select(f)) | length;
    "checked \($all | length)",
    "made \($made | length), fixed after \($made | n(.fixed))",
    "held \($held | length), accepted \($held | n(.accepted)) (fixed after \($held | n(.accepted and .fixed))), ignored \($held | n(.accepted | not))",
    "made at under 0.37 sure: \($made | n(.sure < 0.37)), fixed after \($made | n(.sure < 0.37 and .fixed))",
    "made at under 0.43 sure: \($made | n(.sure < 0.43)), fixed after \($made | n(.sure < 0.43 and .fixed))"'
