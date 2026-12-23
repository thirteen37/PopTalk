#!/usr/bin/env zsh
# Check for idle-cpu.zsh: a sleeping process passes, a spinning one fails.
set -uo pipefail
cd "${0:A:h}"
sleep 30 & idle=$!
yes > /dev/null & busy=$!
trap 'kill $idle $busy 2>/dev/null' EXIT
fail=0
./idle-cpu.zsh $idle 2 2 || { print -u2 "FAIL: idle process flagged"; fail=1 }
./idle-cpu.zsh $busy 2 2 && { print -u2 "FAIL: spinning process passed"; fail=1 }
(( fail == 0 )) && print "idle-cpu: ok"
exit $fail
