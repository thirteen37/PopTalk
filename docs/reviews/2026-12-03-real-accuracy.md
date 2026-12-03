# Real-use dictation accuracy: where the errors come from, and a hypothesis pick that removes about a quarter of them (#164)

Branch `real-accuracy`. Nothing is merged, pushed or installed. All figures are counts, rates and timings; no history
text was read or written outside the history folder.

## Summary

- Most wrong words in real use are misheard by the speech recognizer, not introduced by Gemma. A better cleanup model
  or a decision head on the cleanup would not reach them.
- No other recognizer that fits beats Parakeet v2 on its own. But v2, v3 and `ultra` make different mistakes.
- The branch adds a **hypothesis pick**: run v3 and ultra alongside v2, and let the cleanup model's own likelihood
  choose which transcript to clean. No training, no new model family, off by default.
- On 631 history dictations replayed from their saved audio, final-text word errors on the clips with a reference fall
  from 155 to 111–116 (25–28% fewer), and from 46 to 25–30 on the dictations that were undone or repeated.
- On the 50 real-voice recordings, final WER goes from 13.3% to 11.0–11.4%. Cases passing stay at 37–38 of 50.
- Cost: about 0.1 s at the median (0.35 s to 0.43–0.48 s), about 100 MB more footprint, 600 MB more disk for ultra.

## Where the errors come from

History, current configuration (v7 on Parakeet v2), 239 dictations:

- 25% draw a trouble signal (undo, re-dictation or a follow-up edit).
- In 23 of 25 re-dictation pairs the recognized words differ, and all 53 differing words were already in Parakeet's
  raw output. The vocabulary boost introduced none.
- The corrected word was on screen in only 4 of 29 cases, so screen terms cannot fix most of them.
- Cleanup swapping in a screen term is more common in troubled dictations (20% against 6%, p = 0.003). That is a
  separate, smaller problem this branch does not address.

Against a silver reference (history clips where Whisper large-v3 and Qwen3-ASR agree, 330 of 645), about 62% of wrong
final words trace to speech (85), 25% to cleanup (34) and 13% to the boost (18). Most are ordinary dictionary words.

## Other recognizers

50 real-voice recordings: Parakeet v2 is at 15.2% WER raw and 11.1% boosted. Whisper large-v3, large-v3-turbo,
Granite Speech and Qwen3-ASR without context do no better. Qwen3-ASR given the screen terms reaches 8.8%, a gap the
sample cannot confirm (−2.3 points, interval −5.5 to +0.8), at 4× the time, about 4 GB, and with runaway output on 17
of 645 history clips. Not worth it.

An oracle choosing between v2 and v3 per clip would cut silver errors from 218 to 128, which is what motivated the pick.

## The hypothesis pick

Each extra recognizer runs concurrently with v2 and goes through the same boost. Each distinct transcript is scored as
the transcript segment of the cleanup prompt, reusing the cached prompt prefix, and the highest total log-probability
wins if it beats v2's by a margin. When all recognizers agree (about half the time) nothing is scored.

A learned span-level picker and a majority vote were both worse offline than this.

### History replayed from audio (631 dictations, v7 cleanup)

Silver clips: 328 (58 trouble-flagged). Errors are final-text word errors against the reference.

| Pick | Scorer | Margin | Errors | Trouble clips | Better / worse clips | No-silver disagreement | Raw fallbacks | p50 / p90 s | Score p50 ms |
|---|---|---|---|---|---|---|---|---|---|
| off | | | 155 | 46 | | 1214 | 7 | 0.35 / 0.57 | |
| v3, ultra | v7 | 0 | 112 | 26 | 40 / 12 | 1130 | 8 | 0.43 / 0.70 | 82 |
| v3, ultra | v7 | 1 | 111 | 27 | 37 / 9 | 1129 | 8 | 0.43 / 0.71 | 82 |
| v3, ultra | base | 0 | 115 | 27 | 39 / 14 | 1112 | 9 | 0.48 / 0.86 | 149 |
| v3, ultra | base | 1 | 114 | 27 | 37 / 12 | 1111 | 9 | 0.46 / 0.82 | 147 |
| v3, ultra | base | 2 | 115 | 29 | 36 / 11 | 1113 | 9 | 0.46 / 0.81 | 142 |
| ultra | base | 0 | 116 | 30 | 34 / 14 | 1112 | 8 | 0.41 / 0.77 | 142 |
| v3 | base | 0 | 112 | 25 | 35 / 9 | 1138 | 8 | 0.41 / 0.75 | 136 |

"Base" scores with the LoRA switched off. Timeouts are 0 everywhere. Pick-off latency varied 0.33–0.39 s between runs,
so differences of a few hundredths of a second are noise.

### Bench sets (v7 cleanup, v3 and ultra)

| | Off | v7, margin 0 | v7, margin 1 | Base, margin 0 |
|---|---|---|---|---|
| Real voice (50): WER into cleanup | 11.1% | 9.2% | 9.2% | 7.3% |
| Real voice: final WER | 13.3% | 11.4% | 11.4% | 11.0% |
| Real voice: term recall | 88.4% | 89.8% | 89.8% | 88.2% |
| Real voice: picks better / worse | | 11 / 5 | 11 / 5 | 13 / 2 |
| Real voice: cases passing | 38 | 37 | 37 | 37 |
| Synthetic (50 ×3): final WER | 9.8% | 10.0% | 10.1% | 8.7% |
| Synthetic: picks better / worse | | 12 / 3 | 9 / 3 | 12 / 0 |
| Synthetic: runs passing | 129 | 126 | 129 | 132 |

The usual gate with the pick off matches v7's known numbers (d 106/113, e 27/30, l 17/27, s 43/50, h 85/88).

### Which configuration

The configurations are within noise of each other on history. The base scorer is better on both bench sets (fewer
picks made worse, and the only one that helps synthetic voices) and costs about 60 ms more per scored dictation on
history-length prompts. v3 alone gets most of the gain of v3 plus ultra.

Suggested starting point: `v3,ultra`, base scorer, margin 1. Base with margin 1 was measured on history only, not on
the bench sets. The app's hidden default currently scores with the loaded model (v7); a scorer setting is the one
piece not yet wired into the app.

## Caveats

- The silver reference covers the easier half of the clips and is weak on rare terms. The no-silver rows only say the
  output moved closer to two other recognizers.
- 50 real-voice clips: the final-WER gain there is suggestive, not established. Passing cases do not rise, because the
  cases mostly fail on things the pick does not touch.
- About a quarter of changed clips get worse. The pick trades 9–14 worse clips for 34–40 better ones.
- Memory was read from process footprint only (about +100 MB); CoreML memory for two more recognizers may not all show
  there.
- On the silver clips the vocabulary boost fixed 0 words and broke 18. The reference is weak on exactly the terms the
  boost targets, so this is a flag to look at, not a verdict.
- `bark3Clean` and `phonon2` never loaded (downloads hung) and were not measured.

## Trying it

Needs an install from this branch. Then:

```
defaults write io.lyx.poptalk hypothesisPick v3,ultra
defaults write io.lyx.poptalk hypothesisPickMargin -float 1
```

and relaunch (read when the speech model loads). `defaults delete io.lyx.poptalk hypothesisPick` turns it off.

Reproduce: `zsh training/pick164.zsh [check gate synth real replay]` and
`zsh scripts/replay-audio.zsh --pick v3,ultra --scorer base --margin 1`.

## Not done

- No fine-tune, new cleanup model or decision head: the measurements say the cleanup stage owns about a quarter of the
  errors, and the speech stage most of the rest.
- Candidates surveyed and left: `docs/reviews/2026-12-03-accuracy-candidates.md` (Gemma hearing the audio directly is
  the larger bet: +610 MB, an mlx-swift-lm change and a retrain).
