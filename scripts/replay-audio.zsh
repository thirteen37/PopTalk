#!/usr/bin/env zsh
# The hypothesis pick end to end on real history (#164): replays this Mac's opt-in history dictations from their
# saved audio through recognizers, boost (each request's stored terms), pick and cleanup (screen and vocabulary read
# back from the stored prompt, as scripts/replay.zsh does), pick off then pick on, back to back. Prints counts only.
# Run outside the sandbox, with no other GPU job.
# Usage: scripts/replay-audio.zsh [--model ID] [--pick v3,ultra]... [--margin NATS] [--scorer adapter|base] [--limit N]
#   --pick again for more pick sets, each replayed after pick off and named by its list (v3+ultra+apple); one is "on".
#   The app's silence check (#167) is on; POPTALK_SKIP_SILENT=0 turns it off. Out rows it skipped have vadSkipped true.
# Inputs and outputs are history content: they stay in the history folder's asr-cache/replay-audio/ (mode 700, gone
# when history is wiped) and are never printed. Clips are scored against the Whisper and Qwen hypotheses that
# training/asr_compare.py cached there. `training/hyp_picker.py replay-report` reads them again.
set -euo pipefail
umask 077
zparseopts -D -E -F -- -model:=model -pick+:=pick -margin:=margin -scorer:=scorer -limit:=limit || exit 1
model=${model[-1]:-adapters/gemma-4-e2b-poptalk-v10}
hist=${POPTALK_HISTORY:-$HOME/Library/Application Support/Poptalk/history}  # the override: an invented history, to try this out
[[ -r $hist/history.jsonl ]] || { print -u2 "No history at $hist"; exit 1 }
cd "${0:A:h:h}"
mkdir -p .build
swift build -c release --product PoptalkBench > .build/replay-build.log 2>&1 || { print -u2 "Build failed: .build/replay-build.log"; exit 1 }
dir=$hist/asr-cache/replay-audio
mkdir -p $dir
chmod 700 $hist/asr-cache $dir
scripts/replay.zsh build $hist/history.jsonl | jq -c 'select(.skipped | not) | select(.audio != null)' > $dir/all.jsonl
if (( $#limit )) { head -n $limit[-1] $dir/all.jsonl > $dir/in.jsonl } else { cp $dir/all.jsonl $dir/in.jsonl }
print "dictations with a parsed prompt and an audio name: $(jq -s length $dir/in.jsonl)"
picks=(${pick:#--pick})
(( $#picks )) || picks=(v3,ultra)
names=(off ${picks//,/+})
(( $#picks == 1 )) && names=(off on)
rm -f $dir/out-*.jsonl(N)  # an earlier run's configs: the reports read every out file
for k in {1..$#names}; do
  scripts/wait-idle.zsh
  print "== pick $names[k]"
  flags=(--speech-model v2)  # pick off: the default is Best-of (#172)
  (( k > 1 )) && flags=(--pick $picks[k-1] --pick-margin ${margin[-1]:-0} --pick-scorer ${scorer[-1]:-adapter})
  .build/release/PoptalkBench --replay $dir/in.jsonl $dir/out-$names[k].jsonl --from-audio $hist --cleanup-model $model $flags
done
scripts/replay.zsh counts $dir/in.jsonl $dir/out-${^names}.jsonl
print
python3 training/hyp_picker.py replay-report  # standard library only
