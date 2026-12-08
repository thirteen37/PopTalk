# Real-use dictation accuracy: where the errors come from, and a hypothesis pick that removes about a quarter of them (#164)

Branch `real-accuracy`. Nothing is merged, pushed or installed. All figures are counts, rates and timings; no history
text was read or written outside the history folder.

## Summary

- Most wrong words in real use are misheard by the speech recognizer, not introduced by Gemma. A better cleanup model
  or a decision head on the cleanup would not reach them.
- No other recognizer that fits beats Parakeet v2 on its own. But v2, v3 and `ultra` make different mistakes.
- The branch adds a **hypothesis pick**: run v3 and ultra alongside v2, and let the cleanup model's own likelihood
  choose which transcript to clean. No training, no new model family. Off by default; a toggle under
  Settings > Models > Advanced turns it on.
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

| | Off | v7, margin 0 | v7, margin 1 | Base, margin 0 | Base, margin 1 |
|---|---|---|---|---|---|
| Real voice (50): WER into cleanup | 11.1% | 9.2% | 9.2% | 7.3% | 7.2% |
| Real voice: final WER | 13.3% | 11.4% | 11.4% | 11.0% | 10.9% |
| Real voice: picks better / worse | | 11 / 5 | 11 / 5 | 13 / 2 | 13 / 1 |
| Real voice: cases passing | 38 | 37 | 37 | 37 | 37 |
| Synthetic (50 ×3): final WER | 9.8% | 10.0% | 10.1% | 8.7% | 8.7% |
| Synthetic: picks better / worse | | 12 / 3 | 9 / 3 | 12 / 0 | 12 / 0 |
| Synthetic: runs passing | 129 | 126 | 129 | 132 | 132 |

The usual gate with the pick off matches v7's known numbers (d 106/113, e 27/30, l 17/27, s 43/50, h 85/88).

### Which configuration

The configurations are within noise of each other on history. The base scorer is better on both bench sets (fewer
picks made worse, and the only one that helps synthetic voices) and costs about 60 ms more per scored dictation on
history-length prompts. v3 alone gets most of the gain of v3 plus ultra.

The app uses v3 and ultra beside v2, the base scorer and a 1-nat margin. That is the best column on both bench sets
and within noise of the best on history.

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

Settings > Models, "Show advanced options", then "Compare speech models (experimental)". It applies after the current
dictation, once v3 and ultra have downloaded. It only runs with the MLX provider.

Reproduce: `zsh training/pick164.zsh [check gate synth real replay]` and
`zsh scripts/replay-audio.zsh --pick v3,ultra --scorer base --margin 1`.

## Cleanup stage: sized, and not worth a retrain

`training/hyp_picker.py cleanup-report` aligns the transcript going into cleanup with the final text on the same
replay (pick on, 328 silver clips, 112 remaining word errors).

- Cleanup's own changes add 14 of the 112 errors and remove 13 that speech had made: net +1.
- Screen-term swaps: 6 on silver, adding 4 errors and removing 5. Across all 631 dictations there are 19 swaps.
  They are three to four times more common on trouble-flagged dictations (6–8% against 2%).
- The largest cleanup class is dropped function words (5 errors, never a fix), then dropped content words (3).
- A guard that reverts a swap when the term does not sound like the heard span loses more fixes than it removes
  errors at every threshold (net +1 to +5 errors).
- Cleanup changes any word beyond case and punctuation in about 12% of dictations.

The stricter alignment gives a lower cleanup share than the earlier 25% estimate, which counted a wrong final word as
cleanup's whenever the right word appeared anywhere in the transcript.

Ten retrains since v7 (v8–v10, claude2–claude6) failed to beat it, three of them aimed at screen-name swaps. With at
most 4 silver errors to win, a retrain for term swaps was not run. The silver reference is weak on rare terms, so
some of the 4 "breaking" swaps may be correct.

## Apple's recognizer as another voice: measured, not adopted

Branch `pick-apple` (not merged) adds SpeechAnalyzer's `SpeechTranscriber` as pick candidate `apple`, through the same
boost (its word time ranges feed the CTC rescorer). No download, no permission prompt from the command line, about
0.07 s a clip.

Alone it is worse than Parakeet: 19.6% boosted WER on the 50 real-voice clips (v2 11.1%), 282 word errors on the
history silver clips (v2 218, v3 185, ultra 153). A perfect picker would gain from it (85 errors over v2, v3, ultra;
59 with apple), but the real picker does not. Base scorer, margin 1, back to back:

| | Off | v3, ultra | v3, ultra, apple | apple |
|---|---|---|---|---|
| History silver: final-text word errors | 155 | 114 | 116 | 132 |
| History silver: clips better / worse | | 37 / 12 | 42 / 17 | 30 / 18 |
| History: latency p50 / p90 s | 0.33 / 0.54 | 0.43 / 0.79 | 0.50 / 0.86 | 0.44 / 0.79 |
| Real voice (50): final WER | 13.3% | 10.9% | 10.4% | 13.0% |
| Real voice: cases passing | 38 | 37 | 36 | 33 |
| Synthetic (50 ×3): final WER | 9.8% | 8.7% | 9.3% | 10.1% |
| Synthetic: runs passing | 129 | 132 | 126 | 123 |
| Synthetic: picks better / worse | | 12 / 0 | 12 / 9 | 0 / 9 |

With apple in the set the picker takes its transcript in 91 of 635 dictations, too often for a recognizer that beats
the best Parakeet on 18 silver clips and loses on 123. Contextual strings had no effect on `SpeechTranscriber` (one
clip checked).

## A trained picker: null result

Branch `pick-model` (not merged, `training/pick_model.py`): logistic regression, ridge, a depth-3 tree, random forest
and gradient boosting scoring whole hypotheses from pick-time features (LM scores and margins, agreement between
recognizers, recognizer identity, screen-term counts). Trained on history silver (165 candidate rows over 132 clips;
294 over 188 with apple), raw hypotheses; tested on the 50 real-voice clips, which training never saw. All
transcript-level and offline.

| Picker | Silver CV errors, v2+v3+ultra | Silver CV, + apple | Real voice WER (boosted), v2+v3+ultra | Real voice, + apple |
|---|---|---|---|---|
| v2 only | 218 | 218 | 11.1% | 11.1% |
| Consensus | 150 | 143 | 10.5% | 9.3% |
| LM argmax, margin 1 (shipped) | 122 | 112 | 7.8% | 10.3% |
| Logistic, 8 features | 127.6 | 109.4 | 7.8% | 9.9% |
| Ridge, 25 features | 128.7 | 101.1 | 9.3% | 10.0% |
| Depth-3 tree | 136.2 | 130.4 | 9.1% | 9.6% |
| Gradient boosting, 8 features | 127.5 | 120.0 | 8.6% | 8.7% |
| Random forest | 125.5 | 114.7 | 7.9% | 10.2% |
| Oracle | 85 | 59 | 6.8% | 6.8% |

- Without apple no model beats the LM pick on either set.
- With apple, ridge wins on silver but not on real voice: it learned to agree with the silver recognizers.
- On real voice the LM pick is within 1 point of the oracle, and apple adds no oracle headroom there.
- The signal is the LM margin and agreement between recognizers; recognizer identity and screen terms add nothing.
- Not tried: recognizer confidences (not in the caches). The offline LM pick scores 7.8% where the app path scored
  7.2%; the gap was not traced.

### With recognizer confidences: still null

Branch `pick-model` (d673115) records Parakeet's per-token softmax confidence, Apple's per-run confidence, real clip
duration and a CTC forward log-likelihood of each hypothesis, and adds them as features.

- Word confidence is informative: AUC for "this word is wrong" is 0.80–0.87 on real voice and 0.91–0.95 on silver.
  v2's real-voice words under 0.5 confidence are wrong 62% of the time; those at 0.99 and up, 3%.
- It is mostly redundant with the LM margin. Alone, the LM margin separates better from worse candidates at AUC
  0.92; the best confidence feature (candidate minus v2 on the differing words) at 0.81.

| Picker (v2, v3, ultra) | Silver CV errors | Real voice WER (boosted) |
|---|---|---|
| LM argmax, margin 1 (shipped) | 122 | 7.8% |
| LM pick only where v2 is unsure | 123.8 | 7.8% |
| LM + CTC score | 138 | 10.9% |
| Logistic, 8 features + confidence | 129.1 | 6.9% |
| Gradient boosting + confidence | 128.8 | 8.1% |
| Random forest + confidence | 122.9 | 8.0% |
| Oracle | 85 | 6.8% |

Nothing beats the LM pick on both sets. Logistic with confidence is 0.9 points better on real voice (2 clips better,
1 worse; interval −2.9 to +0.3) and 7 errors worse on silver. With apple in the set every result on real voice
(8.7–10.5%) stays behind the shipped pick. The CTC score hurts when combined with the LM score; its values look
low even on clean audio, so that conclusion holds for this implementation only.

## Span combinations and more scorer context: null result

Branch `pick-span` (068183a, `hyp_picker.py lm-combo` and `span-report`), 2026-12-05. Two ideas, offline, base scorer:
choose per differing span among the recognizers so the result can mix them, by the whole sentence's log-probability;
and give the scorer more context (up to 3 earlier dictations into the same app and window title within 30 minutes,
60 words; screen text kept for dictations of 5 words or fewer).

| | History silver errors (330 clips) | Real voice, boosted WER | Real voice, raw WER | Synthetic, raw WER |
|---|---|---|---|---|
| Always v2 | 218 | 11.1% | 15.2% | 13.7% |
| Whole transcript, margin 1 | 122 | 7.8% | 12.3% | 12.4% |
| Span combination, margin 1 | 127 | 7.2% | 10.9% | 11.6% |
| Whole + earlier dictations, margin 1 | 122 | | | |
| Span combination + earlier, margin 1 | 127 | | | |
| Oracle, whole transcript | 85 | 6.8% | 10.4% | 11.6% |
| Oracle, span combination | 82 | 6.2% | 9.4% | 11.2% |

- Mixing has little headroom: a perfect span mixer beats a perfect whole-transcript picker by 3 silver errors and one
  real-voice clip.
- The span pick is 5 errors worse on silver and 1 to 2 clips better on each bench; every interval overlaps the whole
  pick's. On history it has fewer words than v2 on 115 of 354 differing clips (total log-probability favours the
  shorter option, and a quarter of spans have an empty one).
- Earlier dictations change nothing (121–122 against 122–123). The screen text usually holds them already.
- Screen text for short dictations: 124/123 without against 123/122 with, on the 47 short clips (16 with silver) whose
  recorded prompt still has the screen. History stores the prompt as sent, so clips after #116 cannot be tested.
- Noise floor: the same whole pick scored from the transcript's start instead of the first differing token moves boosted
  real voice from 7.0% to 7.8% at margin 1 (2 clips).
- Cost: median 2 texts a clip either way; the span pick's p90 is 6 to 9 texts against 3, up to 10 scoring calls.
- The older `report` let the pick take a hypothesis with no words (14 history clips have one); the app drops those.
  Silver errors are 123 either way.

## Hand labels (#166)

From 2026-12-06 the user labelled disagreeing history clips with `training/pick_label.py` (334 usable labels on clips
every recognizer heard, by the last run). Scores below are normalised: digits spelled out and fillers (uh, um, er, ah,
hmm, mm) dropped on both sides, because cleanup handles both. On the labels, v2 has 447 errors, v3 434, ultra 411,
apple 544; the shipped pick 331 and a perfect pick 207. After normalising, apple saves nothing on speech clips; its
apparent wins were empty output on silent clips, number formatting and fillers.

### Trained picker on hand labels: gains in cross-validation, losses on the bench

`pick_model.py report --labels`, the same models and features as above, history cross-validated (5 folds × 10 seeds)
and the 50 real-voice clips held out. Real voice here is mean WER per clip, boosted.

| Picker | Labels CV errors, v2+v3+ultra | 95% vs shipped | Real voice | Labels CV, + apple | Real voice, + apple |
|---|---|---|---|---|---|
| LM argmax, margin 1 (shipped) | 320 | | 7.4% | 321 | 9.1% |
| Logistic, small + confidence | 294.6 | −53.9 to −0.6 | 8.2% | 279.8 | 9.4% |
| Gradient boosting, small + cf + CTC | 307.8 | −35.8 to +10.2 | 7.9% | 292.8 | 8.0% |
| Random forest, all + confidence | 318.2 | −21.4 to +18.1 | 7.4% | 288.4 | 8.4% |
| Oracle | 201 | | 6.3% | 153 | 6.3% |

On raw labels (292 at the time) the best was logistic 312 against 327, interval −38 to +8. Logistic with confidence
is the only result that clears zero on the labels, and it is 0.8 points worse on real voice. With apple every set is
behind the shipped pick on real voice. Not adopted; a forward test (train on these labels, score on dictations
labelled later) is the fair check.

### Forward test: no gain, not adopted

`pick_model.py report --forward 2026-12-07T02:11Z`: the pickers above trained on the 334 labels made up to then (the
cross-validation set), threshold tuned by cross-validation there, and scored on the 135 labels made later on clips
every recognizer heard. Normalised as above; trained rows are the mean of 10 seeds; 95% is a paired bootstrap over
clips of errors saved against the LM argmax in the same candidate set.

| Picker | Errors, v2+v3+ultra | Saved (95%) | Errors, + apple | Saved (95%) |
|---|---|---|---|---|
| LM argmax, margin 1 (shipped) | 70 | | 57 | |
| Logistic, small + confidence | 71.1 | −1.1 (−3.2 to 0) | 72.0 | −15.0 (−31.0 to 0) |
| Gradient boosting, small + cf + CTC | 71.0 | −1.0 (−3.0 to 0) | 70.8 | −13.8 (−30.0 to +1.6) |
| Random forest, all + confidence | 70.2 | −0.2 (−0.6 to 0) | 71.5 | −14.5 (−30.5 to +0.4) |
| Perfect pick | 69 | +1 | 38 | +19 |

The test set has 1,214 reference words, but `pick_label.py` shows the clips where the Parakeets differ first, so
nearly all of those went into the first 334: the Parakeets differ on only 7 of the 135 later clips, and a perfect pick
saves one error there. On those 7 every trained picker is at best level with the shipped pick. With apple, where the
later clips do differ (128), each trained picker is 14–15 errors behind the LM argmax over the same four and level
with the shipped pick (70); the intervals touch zero, so this is no proof they are worse, but nothing points to a gain.
The cross-validated gain does not carry forward, and the real-voice bench was already against it: not adopted. Only
23 labelled dictations were recorded after the cut, too few to score alone, and 28 labelled clips (25 of the later
ones) are not in the offline recognizer caches yet.

### Bark 3 and Phonon 2 as pick voices: not adopted

FluidAudio's `bark-3.0` (from ultra), `bark-3.0-clean` and `phonon-2` (from v3), run through the same boost and base
scorer (`PICK_RECS=… pick_model.py voices`, branch `pick-voices`). Normalised word errors:

| Alone | v2 | v3 | ultra | apple | bark3 | bark3Clean | phonon2 |
|---|---|---|---|---|---|---|---|
| History, 334 labelled clips | 447 | 434 | **411** | 544 | 509 | 503 | 507 |
| Real voice, boosted (50) | 62 | 67 | **61** | 100 | 80 | 80 | 74 |

| Change to v2 + v3 + ultra, LM pick margin 1 | History errors (shipped 331) | 95% saved | Perfect pick (207) | Real voice (48) | 95% saved |
|---|---|---|---|---|---|
| + bark3 | 321 | −16 to +45 | 173 | 50 | −5 to 0 |
| + phonon2 | 321 | −15 to +43 | 176 | 50 | −9 to +3 |
| + bark3Clean | 344 | −46 to +25 | 176 | 50 | −9 to +3 |
| + all three | 350 | −54 to +22 | 158 | 55 | −17 to 0 |
| bark3 for v3 | 313 | −22 to +67 | 192 | 54 | −14 to −1 |
| bark3 for ultra | 339 | −42 to +33 | 208 | 55 | −17 to −1 |
| bark3Clean for ultra | 374 | −83 to −1 | 208 | 55 | −18 to +1 |

Each new model is worse alone than the Parakeet it came from. Added, each raises the perfect-pick ceiling by 31–49
errors on history, but the LM pick does not capture it: history moves within noise and real voice gets worse in every
set. The branch keeps the tooling: the `bark3` recognizer id (not listed in Settings), `PICK_RECS`, a fix to LM
re-scoring for newly added recognizers, and the `voices` report.

### Silence check: shipped (#167)

The labels showed apple's one real edge: it returns nothing on silent clips, where Parakeet hallucinates words.
Silero VAD v6 (FluidAudio `VadManager`, Core ML, 1 MB, about 0.7 ms per second of audio) separates them: the
highest 256 ms-chunk speech probability is 0.24–0.51 on the 12 labelled silent clips and 0.99 or above on all 283
labelled speech clips. A threshold of 0.7 fires on 24 of 717 history recordings and none of the 50 real-voice or 226
synthetic bench recordings.

Replayed from audio (648 dictations, pick on), check on against off: 9 skipped as silent, empty outcomes 4 → 11, raw
fallbacks 9 and timeouts 0 either way, silver errors unchanged (114), disagreement with Whisper and Qwen3-ASR on
no-silver clips 21 words lower. Merged as Settings > Advanced > Features > "Skip silent recordings", on by default;
`PoptalkBench --replay --from-audio` applies it (`--skip-silent off` to compare).

## Not done

- No fine-tune, new cleanup model or decision head: the measurements say the cleanup stage owns about a quarter of the
  errors, and the speech stage most of the rest.
- Candidates surveyed and left: `docs/reviews/2026-12-03-accuracy-candidates.md` (Gemma hearing the audio directly is
  the larger bet: +610 MB, an mlx-swift-lm change and a retrain).
- A fine-tuned recognizer: about 65 minutes of history audio, half of it labelled, is too little, and Parakeet
  training targets CUDA plus a Core ML conversion. Worth revisiting at 2–3 hours of verified audio.
