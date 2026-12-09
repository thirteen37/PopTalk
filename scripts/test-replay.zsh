#!/usr/bin/env zsh
# Check for replay.zsh: builds replay input from invented history (split across two files, as when synced) and
# counts invented replay outputs for two configs.
set -euo pipefail
cd "${0:A:h}"
dir=$(mktemp -d "${TMPDIR:-/tmp}/replay-test.XXXXXX")
trap 'rm -rf -- $dir' EXIT

# req ID TRANSCRIPT USER-MESSAGE [SELECTION]
req() { jq -nc --arg id $1 --arg t $2 --arg u $3 --arg sel "${4:-}" '{type: "request", id: $id, at: "2026-11-25T10:00:0\($id[-1:])Z", bundleID: "com.example.app\($id)",
  transcript: $t, selection: (if $sel == "" then null else $sel end),
  messages: [{role: "system", content: "sys"}, {role: "user", content: $u}]}' }
long=${(l:3000::o:)${:-}}$'\n'${(l:3500::a:)${:-}}
{
  req 1 'hello there' $'<screen app="Chat" window="Say &quot;hi&quot; &amp; more">\na &lt;b&gt; c\n</screen>\n<vocabulary>Acme, Bo &amp; Co</vocabulary>\n<transcript>hello there</transcript>'
  req 2 'fix this' $'<screen app="Notes" window="N">\n\n</screen>\n<transcript>fix this</transcript>' 'selected'
  req 3 'old format' 'old format'
  print -r -- '{"type":"request","id":"4","at":"2026-11-25T10:00:04Z","transcript":"no model call"}'
  print 'not json'
} > $dir/history.jsonl
{
  req 1 'hello there' $'<screen app="Chat" window="dup">\n\n</screen>\n<transcript>hello there</transcript>'
  req 5 'scratch that buy eggs' $'<screen app="Mail" window="M">\n'$long$'\n</screen>\n<transcript>scratch that buy eggs</transcript>'
} > $dir/history-B.jsonl

zsh ./replay.zsh build $dir/history.jsonl $dir/history-B.jsonl > $dir/all.jsonl
diff =(jq -c '{id, skipped, app, bundleID, window, vocabulary, ax: (.ax | length), ocr: (.ocr | length)}' $dir/all.jsonl) - <<'EOF'
{"id":"1","skipped":null,"app":"Chat","bundleID":"com.example.app1","window":"Say \"hi\" & more","vocabulary":["Acme","Bo & Co"],"ax":7,"ocr":0}
{"id":null,"skipped":true,"app":null,"bundleID":null,"window":null,"vocabulary":null,"ax":0,"ocr":0}
{"id":"5","skipped":null,"app":"Mail","bundleID":"com.example.app5","window":"M","vocabulary":[],"ax":3500,"ocr":3000}
EOF
diff =(jq -r 'select(.id == "1") | .ax' $dir/all.jsonl) =(print 'a <b> c')

jq -c 'select(.skipped | not)' $dir/all.jsonl > $dir/in.jsonl
out() { jq -nc --arg id $1 --arg l $2 --arg o $3 --argjson r $4 --argjson s $5 --arg g "${6:-}" --arg f "${7:-}" \
  '{id: $id, label: $l, output: $o, reply: $r, seconds: $s, rejectedBy: (if $g == "" then null else $g end),
    repaired: ($f | split(",") | map(select(. != "")))}' }
{ out 1 'Dictated (raw)' 'hello there' '"x"' 1 dropsCorrection; out 5 'Dictated (raw)' 'scratch that buy eggs' null 3 } > $dir/a.jsonl
{ out 1 'Dictated (raw)' $'- Hello\n- there' '"x"' 2 dropsContent stripChatter,restoreMarks; out 5 Dictated 'Buy eggs.' '"x"' 4 '' openingCue,opener } > $dir/b.jsonl
diff =(zsh ./replay.zsh counts --subset 'scratch that' $dir/in.jsonl $dir/a.jsonl $dir/b.jsonl | awk '{$1=$1; print}') - <<'EOF'
config set n raw len content correct protect echo notext chatter marks cue opener timeout stray empty diff raw+ raw- mean p50 p90
a.jsonl all 2 1 0 0 1 0 0 0 0 0 0 0 1 0 0 0 0 0 2 1 3
a.jsonl subset 1 0 0 0 0 0 0 0 0 0 0 0 1 0 0 0 0 0 3 3 3
b.jsonl all 2 1 0 1 0 0 0 0 1 1 1 1 0 1 0 2 0 1 3 2 4
b.jsonl subset 1 0 0 0 0 0 0 0 0 0 1 1 0 0 0 1 0 1 4 4 4
EOF

# The fidelity table (#75 step 2): only for outputs with probe scores; timeouts (no reply) don't count.
fo() { jq -nc --arg id $1 --argjson r $2 --arg g "${3:-}" --argjson f $4 --argjson s $5 --arg said "${6:-x}" \
  '{id: $id, label: "Dictated", output: "", reply: $r, seconds: 1, repaired: [], rejectedBy: (if $g == "" then null else $g end),
    user: "<screen app=\"A\" window=\"W\">\n\n</screen>\n<transcript>\($said)</transcript>",
    fidelity: $f, fidelityRejects: (if $f == null then null else $f < 2 end), fidelitySeconds: $s}' }
{ fo 1 '"Hello, there."' '' -3 0.1 'hello there'; fo 5 '"x"' dropsContent 5 0.3; fo 6 '"Sure, hello."' fidelityProbe -1 0.2 'hello'
  fo 7 null '' null null; fo 8 '"x"' echoesContext 0 0.2 } > $dir/c.jsonl
diff =(zsh ./replay.zsh counts $dir/in.jsonl $dir/c.jsonl | sed '1,/^$/d' | awk '{$1=$1; print}') - <<'EOF'
config replies scored probe both probe-only po-same po-new guard-only acted p50ms p90ms
c.jsonl 4 4 3 1 2 1 1 1 1 200 300
EOF
# The fired table (#182): only for outputs with `fired`; how many requests each named rule fired in, per config.
fr() { jq -nc --arg id $1 --arg f $2 '{id: $id, label: "Dictated", output: "", reply: "x", seconds: 1, repaired: [], fired: ($f | split(","))}' }
{ fr 1 cleanup,opener; fr 5 cleanup } > $dir/d.jsonl
{ fr 1 cleanup,length; fr 5 cleanup,opener } > $dir/e.jsonl
diff =(zsh ./replay.zsh counts $dir/in.jsonl $dir/d.jsonl $dir/e.jsonl | sed '1,/^$/d' | awk '{$1=$1; print}') - <<'EOF'
rule d.jsonl e.jsonl
cleanup 2 2
length 0 1
opener 1 1
EOF

# The cue table (#182 step 3): only for outputs with `cues`.
cu() { jq -nc --arg id $1 --arg s "$2" '{id: $id, label: "Dictated", output: "", reply: "x", seconds: 1, repaired: [], cues: (if $s == "" then null else $s end)}' }
{ cu 1 'question:command,line:unclear'; cu 5 'question:mention'; cu 6 '' } > $dir/h.jsonl
diff =(zsh ./replay.zsh counts $dir/in.jsonl $dir/h.jsonl | sed '1,/^$/d' | awk '{$1=$1; print}') - <<'EOF'
config act said command unclear mention
h.jsonl line 1 0 1 0
h.jsonl question 2 1 0 1
EOF

# The history lexicon (#206): build drops the lexicon terms a prompt listed (the trace's count) and keeps at and text.
jq -nc '{type: "request", id: "9", at: "2026-11-25T10:00:09Z", transcript: "ask vel mora", rawTranscript: "ask vel mora", text: "Ask Velmora.",
  trace: [{name: "lexicon", fired: true, note: "1"}],
  messages: [{role: "user", content: "<screen app=\"A\" window=\"W\">\n\n</screen>\n<vocabulary>Acme, Velmora</vocabulary>\n<transcript>ask vel mora</transcript>"}]}' > $dir/history-L.jsonl
diff =(zsh ./replay.zsh build $dir/history-L.jsonl | jq -c '{id, vocabulary, at, text}') - <<'EOF'
{"id":"9","vocabulary":["Acme"],"at":"2026-11-25T10:00:09Z","text":"Ask Velmora."}
EOF
# The lexicon table: only for outputs with `lexicon`. lex+: a listed term in this output (whole word) but not the first config's.
lx() { jq -nc --arg id $1 --arg o $2 --arg l "$3" '{id: $id, label: "Dictated", output: $o, reply: "x", seconds: 1, repaired: []}
  + (if $l == "none" then {} else {lexicon: ($l | split(",") | map(select(. != "")))} end)' }
{ lx 1 'Ask Velmora.' none; lx 5 'Call vel mora.' none; lx 6 'Same.' none } > $dir/l0.jsonl
{ lx 1 'Ask Velmora.' Velmora; lx 5 'Call Velmora.' 'Velmora,C++ Kit'; lx 6 'Same.' '' } > $dir/l1.jsonl
diff =(zsh ./replay.zsh counts $dir/in.jsonl $dir/l0.jsonl $dir/l1.jsonl | sed '1,/^$/d' | awk '{$1=$1; print}') - <<'EOF'
config n given terms diff lex+
l0.jsonl 3 0 0 0 0
l1.jsonl 3 2 3 1 1
EOF

# The edit pass (#182): requests with a selection, with or without a model call, and counts of invented outputs.
{
  req 6 'make it formal' $'<screen app="Notes" window="N &amp; M">\nab\n</screen>\n<vocabulary>Acme</vocabulary>\n<selection>hey</selection>\n<utterance>make it formal</utterance>' 'hey'
  jq -nc '{type: "request", id: "7", at: "2026-11-25T10:00:07Z", transcript: "literally ok", selection: "x"}'
} > $dir/history-C.jsonl
diff =(zsh ./replay.zsh build-edits $dir/history.jsonl $dir/history-C.jsonl | jq -c '{id, transcript, selection, app, window, vocabulary, ax, ocr}') - <<'EOF'
{"id":"2","transcript":"fix this","selection":"selected","app":"","window":"","vocabulary":[],"ax":"","ocr":""}
{"id":"6","transcript":"make it formal","selection":"hey","app":"Notes","window":"N & M","vocabulary":["Acme"],"ax":"ab","ocr":""}
{"id":"7","transcript":"literally ok","selection":"x","app":"","window":"","vocabulary":[],"ax":"","ocr":""}
EOF
eo() { jq -nc --arg id $1 --arg a $2 --arg l $3 --arg o "$4" --arg f "$5" --argjson s $6 \
  '{id: $id, action: $a, label: $l, output: $o, fired: ($f | split(",") | map(select(. != ""))), seconds: $s}' }
{ eo 2 replace Corrected 'fixed' editModel,spliceChange 2; eo 6 replace Edited 'Hello.' editModel 4; eo 7 replace Replaced 'ok' literally 0 } > $dir/f.jsonl
{ eo 2 nothing Nothing '' editModel,doublesSelection 2; eo 6 replace Replaced 'Hello.' editModel,asksToInsert 3; eo 7 error Error '' '' 1 } > $dir/g.jsonl
diff =(zsh ./replay.zsh counts-edits $dir/f.jsonl $dir/g.jsonl | sed '/^$/,$d' | awk '{$1=$1; print}') - <<'EOF'
config n shortcut model replaced corrected edited inserted nothing error override spliced doubled diff mean p50 p90
f.jsonl 3 1 2 1 1 1 0 0 0 0 1 0 0 2 2 4
g.jsonl 3 0 2 1 0 0 0 1 1 1 0 1 2 2 2 3
EOF
# #182 step 5: the fired table counts each reading of the utterance against the edit model's action.
{ eo 2 replace Replaced 'a' editModel,targetShadow:dictation:replace 1; eo 6 replace Edited 'b' editModel,targetShadow:instruction:edit 1
  eo 7 replace Replaced 'c' editModel,targetShadow:dictation:replace 1 } > $dir/t.jsonl
[[ "$(zsh ./replay.zsh counts-edits $dir/t.jsonl | awk '$1 == "targetShadow:dictation:replace" {print $2}')" == 2 ]]
# No option variable may shadow a zsh special (#182: `commands` is the command hash, never empty, so --commands always ran).
! rg -n -- '-[a-z-]+[:+]*=(commands|functions|aliases|options|parameters|path|status|argv|history|jobs)\b' replay.zsh
# --fidelity takes on (the default, like the app), shadow or off; checked before the build.
[[ $(zsh ./replay.zsh --fidelity maybe 2>&1) == "--fidelity takes on, shadow or off" ]]

# The format table (#170): only for outputs with a style; None ("plain") rows don't count.
ff() { jq -nc --arg id $1 --arg st $2 --argjson c $3 --argjson p $4 --argjson s $5 \
  '{id: $id, label: "Dictated", output: "", reply: "x", seconds: 1, repaired: [], format: $st, formatCalled: $c,
    formatPassed: $p, formatSeconds: $s}' }
{ ff 1 chat false null null; ff 5 email true true 1.2; ff 6 email true false 0.8; ff 7 email true null 3.5
  ff 8 prompt false null null; ff 9 plain false null null } > $dir/d.jsonl
diff =(zsh ./replay.zsh counts $dir/in.jsonl $dir/d.jsonl | sed '1,/^$/d' | awk '{$1=$1; print}') - <<'EOF'
config style n called passed rejected error p50ms p90ms
d.jsonl chat 1 0 0 0 0 0 0
d.jsonl email 3 3 1 1 1 1200 3500
d.jsonl prompt 1 0 0 0 0 0 0
EOF
[[ $(zsh ./replay.zsh --format maybe 2>&1) == "--format takes on, off, base or e4b" ]]

# --keep (#210): a new 0700 run folder per run, only the newest 3 kept.
mkdir -p $dir/replays/20200101-00000{1,2,3,4}
run=$(zsh ./replay.zsh keep-dir $dir/replays)
[[ -d $run && $(stat -f %Lp $run) == 700 ]]
kept=($dir/replays/*(/on:t))
[[ "$kept" == "20200101-000003 20200101-000004 ${run:t}" ]]
# replay-diff.zsh: counts by default, ids with tags with --ids, configs by name or position.
print -l off:lexicon current > $run/configs
{ lx 1 'Ask Velmora.' none; lx 5 'Call vel mora.' none; lx 6 'Same.' none } > $run/out-0.jsonl
{ lx 1 'Ask Velmora.' Velmora; lx 5 'Call Velmora.' 'Velmora'; lx 6 'Same!' '' } | jq -c 'if .id == "6" then .label = "Dictated (raw)" | .repaired = ["opener"] else . end' > $run/out-1.jsonl
diff =(zsh ./replay-diff.zsh $run off:lexicon current | awk '{$1=$1; print}') - <<'EOF'
n diff label repaired lex+
3 2 1 1 1
EOF
diff =(zsh ./replay-diff.zsh $run 1 2 --ids | awk '{$1=$1; print}') - <<'EOF'
5 lex+
6 label,+opener
EOF
[[ $(zsh ./replay-diff.zsh $run nope current 2>&1) == "no config nope in $run (configs: off:lexicon, current)" ]]
print "replay: ok"
