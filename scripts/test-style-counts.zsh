#!/usr/bin/env zsh
# Check for style-counts.zsh: runs it on invented history (split across two files, as when synced) and diffs counts.
set -euo pipefail
cd "${0:A:h}"
dir=$(mktemp -d "${TMPDIR:-/tmp}/style-counts.XXXXXX")
trap 'rm -rf -- $dir' EXIT

req() { print -r -- '{"type":"request","id":"'$1'","at":"'$2'","app":"'$3'","bundleID":"'$4'","action":"'$5'","text":'$6${7:+',"selection":'$7}'}' }
ev() { print -r -- '{"type":"'$1'","id":"'$2'","at":"'$3'"'${4:+',"by":"'$4'"'}${5:+',"text":'$5}'}' }
reqf() { local f=$1; shift; req "$@" | sed 's/}$/,"format":"'$f'"}/' }    # a request the #170 format step ran on
u() { print 00000000-0000-0000-0000-00000000000$1 }

{
  req $(u 1) 2026-11-25T10:00:00Z Chat com.example.chat insert '"Hello there"'
  ev typedCorrection $(u 1) 2026-11-25T10:00:05Z '' '"hello there"'                    # case, case1
  req $(u 2) 2026-11-25T10:01:00Z Chat com.example.chat insert '"See you soon."'
  req $(u 3) 2026-11-25T10:01:10Z Chat com.example.chat insert '"See you soon"'
  ev redictation $(u 2) 2026-11-25T10:01:10Z $(u 3)                                   # period
  req $(u 4) 2026-11-25T10:02:00Z Term com.example.terminal insert '"- run the build"'
  ev typedCorrection $(u 4) 2026-11-25T10:02:05Z '' '"run the build"'                 # list
  req $(u 5) 2026-11-25T10:03:00Z Notes com.example.notes insert '"the meeting is on monday"'
  req $(u 6) 2026-11-25T10:03:20Z Notes com.example.notes replace '"MONDAY"' '"monday"'
  ev correction $(u 5) 2026-11-25T10:03:20Z $(u 6)                                    # case
  ev undo $(u 5) 2026-11-25T10:03:30Z                                                 # not counted
  print 'not json'
} > $dir/history.jsonl
{
  req $(u 1) 2026-11-25T10:00:00Z Chat com.example.chat insert '"Hello there"'        # synced copy: deduped
  ev typedCorrection $(u 1) 2026-11-25T10:00:05Z '' '"hello there"'
  req $(u 7) 2026-11-25T10:04:00Z Notes com.example.notes insert '"we should get started now"'
  ev typedCorrection $(u 7) 2026-11-25T10:04:09Z '' '"we should begin now"'           # reword
  req $(u 8) 2026-11-25T10:05:00Z Notes com.example.notes insert '"buy milk"'
  ev typedCorrection $(u 8) 2026-11-25T10:05:09Z '' '"call the bank tomorrow"'        # other
  req $(u 9) 2026-11-20T09:00:00Z Mail com.example.mail insert '"thanks"'              # before --since
  ev typedCorrection $(u 9) 2026-11-20T09:00:09Z '' '"see you later"'
  # Before the first request with a format: the style comes from the current settings (Slack: Chat).
  req $(u a) 2026-11-25T11:00:00Z Slack com.tinyspeck.slackmacgap insert '"Thanks."'
  ev typedCorrection $(u a) 2026-11-25T11:00:05Z '' '"thanks"'                        # case1, period; with Chat
  # From the first request with a format on: the request's own (absent: None).
  reqf chat $(u b) 2026-11-26T10:00:00Z Chat com.example.chat insert '"see you soon."'
  ev typedCorrection $(u b) 2026-11-26T10:00:05Z '' '"see you soon"'                  # period; with Chat
  reqf chat $(u c) 2026-11-26T10:01:00Z Chat com.example.chat insert '"ok sounds good"'
  ev typedCorrection $(u c) 2026-11-26T10:01:05Z '' '"Ok sounds good"'                # case1; against Chat
  req $(u d) 2026-11-26T10:02:00Z Notes com.example.notes insert '"First line. Second line."'
  ev typedCorrection $(u d) 2026-11-26T10:02:05Z '' '"First line.\n\nSecond line."'  # breaks; against None
  reqf prompt $(u e) 2026-11-26T10:03:00Z Code com.example.code insert '"Please:\n- add a test\n- fix the bug\n- update docs"'
  ev typedCorrection $(u e) 2026-11-26T10:03:05Z '' '"Please:\nadd a test\nfix the bug\nupdate docs"'  # list; against Prompt
} > $dir/history-B.jsonl

counts() { zsh ./style-counts.zsh "$@" | sed -n '2,/^all/p' | awk '{$1=$1; print}' }
diff =(counts --since 2026-11-24 $dir/*.jsonl) - <<'EOF'
com.example.chat 5 4 2 2 2 0 0 0 0
com.example.notes 5 4 1 0 0 0 1 1 1
com.example.code 1 1 0 0 0 1 0 0 0
com.example.terminal 1 1 0 0 0 1 0 0 0
com.tinyspeck.slackmacgap 1 1 1 1 1 0 0 0 0
all 13 11 4 3 3 2 1 1 1
EOF
diff =(counts $dir/*.jsonl | rg '^(all|com.example.mail) ') - <<'EOF'
com.example.mail 1 1 0 0 0 0 0 0 1
all 14 12 4 3 3 2 1 1 2
EOF
# Layout fixes by the style in force: inserts, layout-only fixes, those against the style, then each kind's fixes and
# how many of them went against it ("!"). Last, the same by where the style came from.
layout() { zsh ./style-counts.zsh "$@" | sed -n '/^style /,$p' | sed 1d | awk '{$1=$1; print}' }
diff =(layout --since 2026-11-24 $dir/*.jsonl) - <<'EOF'
plain com.example.notes 4 1 1 0 0 0 0 0 0 1 1
plain com.example.chat 3 2 2 1 1 1 1 0 0 0 0
plain com.example.terminal 1 1 0 0 0 0 0 1 0 0 0
plain all 8 4 3 1 1 1 1 1 0 1 1
chat com.example.chat 2 2 1 1 1 1 0 0 0 0 0
chat com.tinyspeck.slackmacgap 1 1 0 1 0 1 0 0 0 0 0
chat all 3 3 1 2 1 2 0 0 0 0 0
prompt com.example.code 1 1 1 0 0 0 0 1 1 0 0
prompt all 1 1 1 0 0 0 0 1 1 0 0
all all 12 8 5 3 2 3 1 2 1 1 1
source record 4 4 3 1 1 1 0 1 1 1 1
source current 8 4 2 2 1 2 1 1 0 0 0
EOF
print "style-counts: ok"
