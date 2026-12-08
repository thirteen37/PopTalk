#!/usr/bin/env zsh
# #164: the hypothesis pick's full evaluation, one GPU job after another. From the repo root (or the worktree), outside
# the sandbox, with PopTalk idle:  zsh training/pick164.zsh [step ...]   (steps: check gate synth real replay; default all)
# PICKS='off v3,ultra v3,ultra,apple apple' compares those pick sets instead (base scorer, margin 1) in synth, real and replay.
# Prints counts, rates and timings only. Real-voice logs and results go to the main checkout's gitignored
# bench/results-real/, the history replay's files to the history folder's asr-cache/replay-audio/ (see
# scripts/replay-audio.zsh); neither is printed.
set -euo pipefail
cd "${0:A:h:h}"
m=adapters/gemma-4-e2b-poptalk-v7
main=${${:-$PWD}%/.claude/worktrees/*}  # the main checkout holds the real-voice recordings
b=(.build/release/PoptalkBench --provider mlx --cleanup-model $m --filter 's-*')
steps=(${@:-check gate synth real replay})
swift build -c release > .build/pick164-build.log 2>&1 || { print -u2 "Build failed: .build/pick164-build.log"; exit 1 }
# The table's numeric lines only: per-case lines and failure details quote what was heard.
numbers() {
  rg -x -e 'speech .*pass \d+/\d+ +boost fixed \d+ broken \d+ lost [\d-]+ precision [\d.%\s-]+' -e ' +raw +boosted +final' \
    -e '(WER|recall) +[\d.%\s-]+' -e 'median +asr [\d.]+s +rescore [\d.]+s +llm [\d.]+s' \
    -e 'pick +\d+ runs: candidates differ in \d+, pick changed the transcript in \d+( \((apple|ultra|v\d|, |\d| )+\))?, WER better \d+ worse \d+' \
    -e ' +WER boosted [\d.]+% -> picked [\d.]+% +recall [\d.]+% -> [\d.]+%' -e ' +ms: score [p\d\s-]+\(runs scored\), extra asr [p\d\s-]+, all asr [p\d\s-]+' $1 || true
}
# Pick off against a pick run, per run: final outputs that differ, and final WER better or worse (numbers only).
paired() {
  jq -nr --slurpfile a $1 --slurpfile b $2 '[$a[0].cases[] | .id as $i | .runs | to_entries[] | {k: "\($i)#\(.key)", v: .value}] as $x
    | ($b[0].cases | map(.id as $i | .runs | to_entries[] | {key: "\($i)#\(.key)", value: .value}) | from_entries) as $y
    | [$x[] | select($y[.k] != null) | {o: (.v.output != $y[.k].output), d: ($y[.k].speech.werFinal - .v.speech.werFinal),
                                          p: ((.v.failures == []) | not), q: (($y[.k].failures == []) | not)}] as $r
    | "paired runs \($r | length): final output differs \($r | map(select(.o)) | length), final WER better \($r | map(select(.d < 0)) | length) worse \($r | map(select(.d > 0)) | length), newly failing \($r | map(select(.q and (.p | not))) | length) newly passing \($r | map(select(.p and (.q | not))) | length)"'
}
for step in $steps; do
  scripts/wait-idle.zsh
  print "\n==== $step"
  case $step in
    check)  # ~30 s: cached-prefix scores equal uncached ones on invented text
      .build/release/PoptalkBench --pick-selfcheck --cleanup-model $m ;;
    gate)  # ~15 min: the usual bench with the pick off, d/e/l/h x3 and s x1, both passes; writes bench/results/
      zsh training/bench.zsh $m --speech-model v2 | rg -v '^[✓✗]' ;;
    synth)  # ~2 min each: the synthetic-voice speech set x3; writes bench/results/ (the pick runs end in -pick)
      typeset -A f=()
      for cfg in ${=PICKS:-off base bm1}; do
        case $cfg in off) x=(--speech-model v2) ;; on) x=(--pick v3,ultra) ;; base) x=(--pick v3,ultra --pick-scorer base) ;; bm1) x=(--pick v3,ultra --pick-scorer base --pick-margin 1) ;;
          *) x=(--pick $cfg --pick-scorer base --pick-margin 1) ;; esac
        print "== synthetic voice, pick $cfg"
        $b --runs 3 $x > .build/pick164-synth-$cfg.log
        numbers .build/pick164-synth-$cfg.log
        f[$cfg]=$(sed -n 's/^wrote //p' .build/pick164-synth-$cfg.log)
        [[ $cfg == off ]] || paired $f[off] $f[$cfg]
      done ;;
    real)  # ~1 min each: the 50 real-voice recordings x1; writes $main/bench/results-real/
      out=$main/bench/results-real
      mkdir -p $out
      typeset -A f=()
      for cfg in ${=PICKS:-off base bm1}; do
        case $cfg in off) x=(--speech-model v2) ;; on) x=(--pick v3,ultra) ;; base) x=(--pick v3,ultra --pick-scorer base) ;; bm1) x=(--pick v3,ultra --pick-scorer base --pick-margin 1) ;;
          *) x=(--pick $cfg --pick-scorer base --pick-margin 1) ;; esac
        print "== real voice, pick $cfg"
        ( umask 077; $b --runs 1 --audio-dir $main/bench/audio-real --out $out $x > $out/pick164-$cfg.log )
        numbers $out/pick164-$cfg.log
        f[$cfg]=$(sed -n 's/^wrote //p' $out/pick164-$cfg.log)
        print "result file: $f[$cfg]"
        [[ $cfg == off ]] || paired $f[off] $f[$cfg]
      done ;;
    replay)  # ~15 min: ~650 history dictations from their audio, pick off then on; writes the history folder's asr-cache/replay-audio/
      x=(--pick v3,ultra)
      if (( ${+PICKS} )) { x=(--scorer base --margin 1); for cfg in ${${=PICKS}:#off}; x+=(--pick $cfg) }
      zsh scripts/replay-audio.zsh --model $m $x ;;
    *) print -u2 "unknown step $step"; exit 1 ;;
  esac
done
