#!/usr/bin/env zsh
# Silero VAD over the history's dictation audio (#166): can it tell silent dictations from speech?
# Writes <history>/asr-cache/vad.json (per id: dur, maxProb, meanProb, speechChunks, speechSec, probs); prints counts only.
# Run outside the sandbox. $POPTALK_HISTORY_DIR overrides the history folder (default ~/Library/Application Support/Poptalk/history).
set -euo pipefail
umask 077
hist=${POPTALK_HISTORY_DIR:-$HOME/Library/Application Support/Poptalk/history}
[[ -r $hist/history.jsonl ]] || { print -u2 "No history at $hist"; exit 1 }
cd "${0:A:h:h}"
mkdir -p .build $hist/asr-cache
chmod 700 $hist/asr-cache
swift build -c release --product PoptalkBench > .build/vad-build.log 2>&1 || { print -u2 "Build failed: .build/vad-build.log"; exit 1 }
list=$hist/asr-cache/vad-list.txt
# Only the audio field leaves jq.
jq -rR --arg h $hist 'fromjson? | select(.type == "request" and .audio != null) | "\($h)/\(.audio)"' $hist/history.jsonl > $list
.build/release/PoptalkBench --vad $list --out $hist/asr-cache/vad.json
