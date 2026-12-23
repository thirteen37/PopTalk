#!/usr/bin/env zsh
# Idle-CPU check (#258): a process's CPU time over a window, as % of one core; exits 1 above the limit.
# Waits first while PopTalk records or processes (wait-idle.zsh), so a dictation doesn't count as idle.
# Usage: idle-cpu.zsh [pid] [seconds] [max %]  (defaults: the running Poptalk, 30, 2)
set -euo pipefail
pid=${1:-$(pgrep -x Poptalk | head -1)} secs=${2:-30} max=${3:-2}
[[ $pid == <-> ]] || { print -u2 "No Poptalk running (pass a pid)"; exit 2 }
"${0:A:h}/wait-idle.zsh"

# ps's cputime, user + system: m:ss.cc, minutes past 59 included (or h:mm:ss.cc).
cpu() {
  local t
  t=$(ps -o time= -p $pid) || { print -u2 "pid $pid exited"; exit 2 }
  t=${t// /}
  local -a p=(${(s.:.)t})
  float s=0
  for x in $p; do s=$(( s * 60 + x )); done
  print $s
}

float a=$(cpu)
sleep $secs
float b=$(cpu)
float pct='(b - a) * 100 / secs'
printf 'pid %d: %.2f s CPU in %d s = %.1f%% of a core (max %s%%)\n' $pid $((b - a)) $secs $pct $max
(( pct <= max ))
