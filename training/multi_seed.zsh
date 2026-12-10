#!/usr/bin/env zsh
# Trains one LoRA config on several seeds and benches each adapter (#214), one GPU job at a time, under caffeinate -is.
# It holds the GPU for hours (per seed: the training, then training/bench.zsh): ask first. From the repo root:
#   zsh training/multi_seed.zsh CONFIG SEED...
#   zsh training/multi_seed.zsh training/lora-e2b-claude6.yaml 1 2 3
#   NAME=e2b-c6-l22 BENCH_FLAGS="--margin" zsh training/multi_seed.zsh training/lora-e2b-c6-l22.yaml 1 2 3
# NAME: the adapters' name (default: CONFIG's file name without lora- and .yaml). Per seed S:
#   1. uv run --project training python training/lora_ordered.py --config CONFIG --seed S
#        --adapter-path training/out/adapters-NAME-sS   (S sets both the hash order and the LoRA init)
#   2. adapter_config.json and adapters.safetensors copied to adapters/NAME-sS/
#   3. training/bench.zsh adapters/NAME-sS $BENCH_FLAGS, with BENCH_RUNS runs per case (default 1 here: a case passes
#      3/3 or 0/3, so seeds carry the variance, not repeats); its output to training/out/multi-seed-NAME-sS.bench.log.
# Status lines go to training/out/multi-seed-NAME.log. A seed whose training or bench fails is logged and skipped.
# Then compare two recipes set by set (d, e, l, h and their -model files), file i of each side a seed pair:
#   .build/release/PoptalkBench --compare bench/results/*-adapters_A-s{1,2,3}-d.json -- bench/results/*-adapters_B-s{1,2,3}-d.json
set -euo pipefail
[[ -n ${MULTI_SEED_AWAKE:-} ]] || { export MULTI_SEED_AWAKE=1; exec caffeinate -is zsh $0 "$@" }
(( $# >= 2 )) || { print -u2 "usage: zsh training/multi_seed.zsh CONFIG SEED..."; exit 1 }
config=$1; shift
name=${NAME:-${${config:t:r}#lora-}}
export BENCH_RUNS=${BENCH_RUNS:-1}
mkdir -p training/out
log=training/out/multi-seed-$name.log
note() { print "$(date '+%F %T') $name $*" | tee -a $log }

note "start: config $config, seeds $*, bench runs $BENCH_RUNS, flags ${BENCH_FLAGS:-none}"
swift build -c release --product PoptalkBench
for s in "$@"; do
  out=training/out/adapters-$name-s$s dir=adapters/$name-s$s
  note "seed $s: training to $out"
  if ! uv run --project training python training/lora_ordered.py --config $config --seed $s --adapter-path $out; then
    note "seed $s: training FAILED, skipped"; continue
  fi
  mkdir -p $dir
  cp $out/{adapter_config.json,adapters.safetensors} $dir/
  note "seed $s: benching $dir"
  if zsh training/bench.zsh $dir ${=BENCH_FLAGS:-} > training/out/multi-seed-$name-s$s.bench.log 2>&1; then
    note "seed $s: done; $(rg -c '^wrote ' training/out/multi-seed-$name-s$s.bench.log) result files"
  else
    note "seed $s: bench FAILED, see training/out/multi-seed-$name-s$s.bench.log"
  fi
done
note "end"
