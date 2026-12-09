#!/usr/bin/env zsh
# What changed between two configs of a replay kept with `scripts/replay.zsh --keep` (#210). Counts only by default;
# `--ids` lists the dictations that differ, by id, for an agent to read in context. Never prints text.
# Usage: scripts/replay-diff.zsh RUN-DIR A B [--ids]
#   A, B: config names as replay.zsh printed them (`off:lexicon`, `current`, a prompt file's name) or 1-based positions.
# Counts, over dictations in both: n, diff (output differs), label (the label changed, e.g. raw ↔ cleaned), repaired
#   (the set of repairs that changed the reply differs), lex+ (a lexicon term B's prompt listed is in B's output, as a
#   whole word as spelled, and not in A's: #206's possible false swap).
# --ids: one line per dictation whose output or label differs: its id, then tags: lex+, label, and +NAME / -NAME for
#   each repair B made that A didn't, or the reverse.
set -euo pipefail
zparseopts -D -E -F -- -ids=ids || exit 1
(( $# == 3 )) || { print -u2 "usage: replay-diff.zsh RUN-DIR A B [--ids]"; exit 1 }
run=$1
[[ -r $run/configs ]] || { print -u2 "no configs in $run: not a --keep run"; exit 1 }
names=(${(f)"$(<$run/configs)"})
out() {
  integer k
  if [[ $1 == <-> ]]; then k=$1; else k=${names[(ie)$1]}; fi
  (( k >= 1 && k <= $#names )) || { print -u2 "no config $1 in $run (configs: ${(j:, :)names})"; exit 1 }
  print -r -- $run/out-$((k - 1)).jsonl
}
a=$(out $2)
b=$(out $3)
jq -nr --slurpfile a $a --slurpfile b $b --argjson ids $#ids '
  def esc: gsub("(?<c>[\\\\.^$|?*+()\\[\\]{}/-])"; "\\\(.c)");
  def has($t): test("(?<![\\p{L}\\p{N}])" + ($t | esc) + "(?![\\p{L}\\p{N}])");
  ($a | map({key: .id, value: .}) | from_entries) as $A
  | [$b[] | select($A[.id] != null) | . as $r | $A[.id] as $o | (.repaired // []) as $rb | ($o.repaired // []) as $ra
     | {id, diff: (.output != $o.output), label: (.label != $o.label), repaired: (($rb | sort) != ($ra | sort)),
        tags: ($rb - $ra | map("+" + .)) + ($ra - $rb | map("-" + .)),
        lex: any(.lexicon // [] | .[]; . as $t | ($r.output | has($t)) and ($o.output | has($t) | not))}] as $x
  | if $ids == 0 then
      (["n", "diff", "label", "repaired", "lex+"] | @tsv),
      ([($x | length), ($x | map(select(.diff)) | length), ($x | map(select(.label)) | length),
        ($x | map(select(.repaired)) | length), ($x | map(select(.lex)) | length)] | @tsv)
    else
      $x[] | select(.diff or .label)
      | [.id, ([if .lex then "lex+" else empty end, if .label then "label" else empty end] + .tags | join(","))] | @tsv
    end' | column -t -s $'\t'
