#!/usr/bin/env zsh
# scripts/edit-check-counts.zsh on invented history: the counts, and no text in the output.
set -euo pipefail
f=$(mktemp); trap 'rm -f -- $f' EXIT
r() { print -r -- '{"type":"request","id":"'$1'","at":"2027-01-03T00:00:00Z","text":"SECRET","trace":[{"name":"editCheck","fired":'$2',"note":"'$3'"}]}' }
e() { print -r -- '{"type":"'$2'","id":"'$1'","at":"2027-01-03T00:00:01Z"'${3:-}'}' }
{ r a true 0.10; e a nearestAccepted; r b true 0.20; r c true 0.30; e c nearestAccepted; e c undo
  r d false 0.35; e d undo; r e false 0.90; e e nearestAccepted ',"text":"SECRET"'
  print '{"type":"request","id":"f","at":"2027-01-03T00:00:00Z","trace":[]}'; r a true 0.10 } > $f
out=$("${0:A:h}/edit-check-counts.zsh" $f)
want='checked 5
made 2, fixed after 1
held 3, accepted 2 (fixed after 1), ignored 1
made at under 0.37 sure: 1, fixed after 1
made at under 0.43 sure: 1, fixed after 1'
[[ $out == $want ]] || { print -u2 "got:\n$out"; exit 1 }
[[ $("${0:A:h}/edit-check-counts.zsh" --since 2027-02-01 $f | head -1) == "checked 0" ]] || exit 1
print ok
