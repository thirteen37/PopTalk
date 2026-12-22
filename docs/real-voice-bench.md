# Real-voice speech bench

The speech bench (`s-*` cases in `bench/cases.jsonl`) normally hears macOS text-to-speech voices. You can record your own voice for the same cases (#99). Recordings and their results stay on your Mac: `bench/audio-real/` and `bench/results-real/` are gitignored.

## Record

Run this from the repo root in your own terminal (Terminal, iTerm, Ghostty, …), not from inside an agent sandbox:

```sh
swift build -c release && .build/release/PoptalkBench --record
```

For each case it shows the screen context or vocabulary the case has, then the line to say. Press Enter to start, read the line, and press Enter to stop. Then press Enter to keep the take, `r` to retake, `s` to skip or `q` to quit. Read naturally: hesitations and small rewordings are fine, and they are what the bench is for.

- It records the system default input (System Settings → Sound → Input), not the microphone chosen in PopTalk's settings.
- The first run asks for microphone access for your terminal app. If you denied it before, turn it on in System Settings → Privacy & Security → Microphone and restart the terminal. A take that hears no speech says so.
- The 50 cases take about 20 minutes. Each kept take is written as `bench/audio-real/<case id>.wav` (16 kHz mono) right away, so you can stop at any point and rerun the same command to carry on. Cases already recorded are skipped. `--redo` records them again, and `--filter 's-fix-*'` limits the run to some cases.

## Bench

```sh
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v10 --runs 1 --filter 's-*' --audio-dir bench/audio-real
```

Recognition uses the app's default speech model, Best of v2, v3 and Ultra (`best`, #172: v2 picked among the three as the app does; v2 alone with `--provider raw` or `--hold`); add `--speech-model v2` (or another id from Settings → Models) to compare. Cases with a recording use it and the rest use the synthesized voice. The result JSON records the speech model in `provider.speechModel`, each case's `audio` source (`real`, `file` or `speak`) and the count in `provider.realAudio`, and the speech table prints real and synthetic rows separately. Results go to `bench/results-real/`. `training/bench.zsh <model> --audio-dir bench/audio-real` passes the flag to every set; only the speech set uses it.

Real-voice results and `PoptalkBench --compare` output contain what you said, ad-libs included. Commit or post only counts (WER, term recall, pass counts), never the result files or transcripts.

## Synthetic voices and noise (#226)

`training/tts_bench.py` writes other audio for the same cases, as `bench/audio-<source>/<case id>.wav` (16 kHz mono), so `--audio-dir` takes it like the recordings. Run it from the repo root outside the sandbox; files already there are skipped unless `--redo`, and `--limit N` or `--filter` takes fewer cases.

```sh
training/tts_bench.py kokoro                        # Kokoro-82M, eight US and UK voices, one per case by its id
training/tts_bench.py clone                         # Chatterbox Turbo cloning your voice from bench/audio-real
training/tts_bench.py say                           # the cases' own `say` voices, the current baseline, as files
training/tts_bench.py kokoro --noise cafe --snr 10  # also bench/audio-kokoro-cafe10/
```

`--noise` takes `office`, `cafe`, `living`, `street` or `kitchen` (DEMAND recordings, CC BY 4.0, about 100 MB each), `babble` (six Kokoro voices talking over each other) or `mix` (one of those six per case). It mixes into the source's files at `--snr` dB, generating them first if missing; source `real` adds noise to your recordings. Noise is cached in `training/out/noise/`. The clone uses other cases' takes as its reference, never the case's own, and needs no transcript of them.

Bench a source as the recordings, with its dir:

```sh
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v9 --runs 1 --filter 's-*' --audio-dir bench/audio-kokoro-cafe10
```

Each case from the dir is labelled `real` in the result JSON, whatever made it; `provider.audioDir` names the dir, and the result file is tagged with its name (`-kokoro-cafe10`, `-real`). Results go to `bench/results-real/`. Every `bench/audio-*/` dir is gitignored: the clone and noisy copies of your recordings are your voice, and the same rules apply to them as to the recordings.

## The larger set (#227)

200 more speech cases, written by Claude in the same families (`s2-ctx-*`, `s2-plain-*`, `s2-boost-*`, `s2-vocab-*`, `s2-fmt-*`, `s2-fix-*`, `s2-num-*`, `s2-long-*`), are meant for synthetic audio rather than recording. `--filter 's-*'` still selects only the original 50 (`--record` and `training/bench.zsh` keep to them); `--filter 's2-*'` selects the new 200, and `'s*'` both. Generate their audio with `training/tts_bench.py clone --filter 's2-*'` and pass the same filter to the bench; without audio they fall back to `say`.
