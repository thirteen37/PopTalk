# Guard evidence

How each guard's threshold was picked, and what the guards buy and cost on the default model. What each guard does is in [Dictation guards](guards.md).

## When it was measured

| What | When and where |
| --- | --- |
| Bench and replay | 2026-11-28, main b187f08 (#149). Results: [`bench/results/guards-149/`](../bench/results/guards-149/) |
| Model | The E2B v7 LoRA `adapters/gemma-4-e2b-poptalk-v7` on base Gemma 4 E2B, MLX: the default when this was measured (v10 since #219) |
| Machine | An M-series Mac (Mac17,9) |
| String-code timings ([What they cost](#what-they-cost)) | 2026-11-26 on d545fb6. They don't depend on the model. |
| v6 numbers | The `replyLimit` and skip-gate history numbers are v6's, and are marked where they appear. v6's bench runs are in [`bench/results/guards-117/`](../bench/results/guards-117/). |

The numbers go stale when the model, the prompts, the guards or the bench cases change. Per-rule numbers from other dates say so in their own section.

## What the guards buy on the bench

`training/bench.zsh` runs each set with the guards on (the ship gate) and again model only (`--guards -repairs,-rejects`). Runs passed, of 3 runs per case:

| Set | Guards on | Model only | Change |
| --- | --- | --- | --- |
| d-* dictation (113 cases) | 318/339 | 312/339 | +6 |
| h-* held-out (88 cases) | 255/264 | 252/264 | +3 |
| l-* cleanup levels (27 cases) | 51/81 | 51/81 | 0 |
| e-* edits (18 cases) | 48/54 | 48/54 | 0 (edits don't use the guards) |

- The +9 come from the same 3 cases as on v6: `d-fmt-new-line`, `d-fmt-new-paragraph` (0/3 → 3/3) and `h-d-keep-1` (0/3 → 3/3).
- With the guards on, the only reject that fired was `dropsContent`: 3 d runs (all `d-cancel-never-mind`) and 1 of 50 s-* speech runs (v6: 9 d runs and 1 s run).

Then each repair and each reject turned off on its own (`--guards -name`, d-* and h-* with 3 runs), against the guards-on runs above:

| Step off | d runs | h runs | Cases that change |
| --- | --- | --- | --- |
| `stripChatter` | 318 (0) | 255 (0) | none |
| `restoreMarks` | 312 (−6) | 255 (0) | `d-fmt-new-line`, `d-fmt-new-paragraph` 3/3 → 0/3: the model flattens the spoken line break, and without the repair `dropsProtected` rejects the reply |
| `openingCue` | 318 (0) | 252 (−3) | `h-d-keep-1` 3/3 → 0/3: the reply loses the opening "No" |
| `empty` | 318 (0) | 255 (0) | none |
| `length` | 318 (0) | 255 (0) | none |
| `dropsContent` | 318 (0) | 255 (0) | outputs change, pass counts don't: `d-cancel-never-mind` (v6 also changed `d-xs-oh-sorry-day` and `d-xs-no-wait-number`) |
| `dropsProtected` | 318 (0) | 255 (0) | none |
| `echoesContext` | 318 (0) | 255 (0) | none |

- On the bench, two repairs carry the whole gain.
- `dropsContent` catches a real failure in the case it changes: the cleanup keeps the cancelled part instead of what follows. But the raw transcript it falls back to fails that case too, because it keeps the words the speaker corrected away.
- The other rejects never hold on the bench: v7 doesn't answer, think aloud or echo the screen on these cases. They guard against what the replay below sees.

## How often they fire on real use

`scripts/replay.zsh current current` on the same day: 628 history dictations, two passes back to back, identical outputs (`diff` 0), with the fidelity probe on as in the app. Counts only:

| Step | Fired | Of 628 |
| --- | --- | --- |
| `fidelityProbe` (reject) | 4 | 0.6% |
| `dropsContent` (reject) | 3 | 0.5% |
| `empty`, `length`, `dropsProtected`, `echoesContext` (rejects) | 0 | |
| `openingCue` (repair) | 1 | 0.2% |
| `stripChatter`, `restoreMarks` (repairs) | 0 | |
| Timeouts | 0 | |

- A repair counts when it changed the reply beyond surrounding whitespace, whether or not the reply was then used (`PipelineResult.repaired`, the replay's `chatter`, `marks` and `cue` columns).
- So 7 of 628 real dictations went in raw, and the guards changed 1 more.
- The probe's 4 don't overlap the deterministic rejects, and 3 of them add a word the transcript lacks.
- The probe takes a median of 47–50 ms per reply (p90 64–70 ms).

v6, on 492 dictations before the probe existed:

- 3 raw (`length` 2, `dropsContent` 1) and `openingCue` 4.
- #116 found that `length` hits are mostly screen echoes over long terminal screens, counted as `length` because it ran first; `echoesContext` runs before it now.
- Since the short-dictation rule (#116 step 2), replayed back to back with main: 2 raw fallbacks, not 3 (`echoesContext` 2 → 1, `dropsContent` 1 → 1), and no new ones.
- `openingCue` 4 and no timeouts or stray markers either way. 24 outputs differ, 20 of them dictations of 5 words or fewer.

## What they cost

The prepass, repairs and rejects are string code. Per call, median of 200, PoptalkCore built with `-O`, on invented text: a 38-word, 204-character dictation and a 190-word, 1,020-character one; a 64-term list; a 40-line, 4,000-character screen.

- `Tests/PoptalkCoreTests/GuardTimingTests.swift` has the code. `POPTALK_GUARD_TIMING=1 swift test --filter guardTiming` runs it in debug.
- These numbers come from the same body compiled with `swiftc -O -swift-version 6 -module-name PoptalkCore Sources/PoptalkCore/*.swift`.
- The casing fix was re-measured with #121.

| Step | 38 words | 190 words |
| --- | --- | --- |
| `stripHesitations` | 0.01–0.03 ms | 0.03 ms |
| Casing fix (`recaseTerms`) | 0.47 ms (19.9 ms before #121) | 0.78 ms (20.1 ms) |
| `spokenFormatting` | 0.23 ms | 0.42 ms |
| `spokenCancel` | 0.10 ms | 0.14 ms |
| `spokenNumbers` | 0.17 ms | 0.77 ms |
| `stripChatter` | < 0.01 ms | < 0.01 ms |
| `restoreMarks` | 0.04 ms | 0.19 ms |
| `openingCue` | < 0.01 ms | < 0.01 ms |
| `empty`, `length` | < 0.01 ms | < 0.01 ms |
| `dropsContent` | 0.05 ms | 0.25 ms |
| `dropsCorrection` (#173) | under `dropsContent`'s | under `dropsContent`'s |
| `dropsProtected` | 0.07 ms | 0.23 ms |
| `echoesContext` | 0.17 ms | 0.25 ms |
| `echoesContext` on a near-echo, where #143's term-fix check runs | | 1.2 ms on a 1,600-character English screen echo; 24 ms on random letters, the worst case |
| Skip gate (`skipsLLM`, off), on a clean dictation of the same length (median of 9) | 4.8 ms (170 ms before #120) | 0.4 ms: over 40 words, stops at `length` (870 ms) |
| Its term shortlist alone (`termShortlist`), past the cap | 4.7 ms | 19.7 ms |

- `dropsCorrection` was not measured -O. In a debug run it took 0.18 and 0.94 ms, against `dropsContent`'s 0.32 and 2.0 ms.
- The near-echo row is at 190 words only; the rows above it stop before the term-fix check.
- The prepass, repairs and rejects together take about 0.9 ms on the short dictation and 2.3 ms on the long one. Against that, the v7 cleanup and fidelity probe together take 0.27–0.30 s mean on the replay (p90 0.45–0.50 s; v6's cleanup alone: 0.31 s, p90 0.49 s).

**The casing fix.** It runs by default with v7, as with every E2B fine-tune, once per dictation. So its cost isn't per word: it scales with the terms and the screen.

- It lowercases the transcript and the screen once (about 0.35 ms of it for this screen).
- Then it searches the transcript for each term, and the screen only for the terms the transcript has.
- Before #121 it compiled a regex per term and scanned the whole screen with each, about 20 ms whatever the length.

### The skip gate's cost

The skip-gate rows above are a synthetic worst case: a clean dictation, so no cue stops the gate before the term shortlist, against 64 invented terms that aren't dictionary words.

- The shortlist compares every run of 1–3 words with every term, by edit distance on the squashed strings, their consonant skeletons, and the sound-folded versions of both.
- Before #120 that took 170 ms at 38 words and 870 ms at 190, more than the cleanup it would skip.

Two changes bound it:

- **Word cap.** Dictations over 40 words keep the model (`length`) before the shortlist runs.
- **Length prefilter.** A run and a term score `1 − edit distance / longer length`, the best of the four comparisons.
  - The edit distance is at least the length difference, so a comparison scores at most shorter / longer and can reach 0.75 only if 4 × shorter ≥ 3 × longer.
  - The shortlist checks that for all four comparisons first and computes edit distances only for those that pass. A skipped comparison can't be the best score of a run it keeps.
  - Each term's squashed, folded and skeleton strings are computed once per call, not once per run.
  - The bound has to cover the skeletons too: "abt" and "aaaabt" fail it on the raw strings but have the same skeleton.
  - A first-letter check would not be safe, since the edit distance can change the first letter.
  - `TermShortlistPrefilterTests` checks that the output, scores included, matches the old version's on invented near misses.

On real history (#122, v6, 492 dictations, gate on):

| | Before #120 | After |
| --- | --- | --- |
| Gate's own time, median | 3.2 ms | 0.6 ms |
| p90 | 15.8 ms | 1.5 ms |
| Max | 79 ms | 3.7 ms |

- The gate fires on 61% of dictations and saves a median of about 235 ms of model time per skip (p90 about 360 ms).
- Both runs, replayed back to back, skip the same 298 dictations, with the same stops and identical outputs, and none stops at `length`.
- With the cap, the synthetic worst case is 4.8 ms at 38 words, and no longer dictation reaches the shortlist.
- The opt-in timing test fails if `skipsLLM` takes over 400 ms in debug (104 ms measured, about 20× the -O time).

### Reply-limit early stop

v6's numbers: v7's replay has no `length` hits. On the 2 history dictations `length` rejected (median of 3):

| Dictation | Cleanup with the stop | Patched out | Reply length with / without |
| --- | --- | --- | --- |
| 1 | 0.84 s | 2.32 s | 146 / 384 characters |
| 2 | 0.56 s | 2.01 s | 114 / 574 characters |

- About 1.5 s saved per hit. The replies are rejected either way.
- The bench has no `length` hits, so it doesn't show this.
- The timing log (`log stream`, category `timing`, "stopped at reply limit") isn't kept by default.

## How each threshold was picked

### dropsContent thresholds

`dropsContent`'s thresholds (#137) were fitted on invented pairs (`training/fidelity_pairs.jsonl`) and checked on `fidelity_pairs_heldout.jsonl`. Each pair was checked once with `PoptalkBench --fidelity-pairs` (no model, deterministic rejects only).

The table counts drops and answers caught by `dropsContent`, and acceptable rows (any level) rejected by any reject:

| Rule | Fit: drops | answers | false rejects | Held out: drops | answers | false rejects |
| --- | --- | --- | --- | --- | --- | --- |
| Before (> 3 lost, > 40%) | 6/16 | 6/15 | 0/32 | 4/11 | 5/13 | 0/29 |
| **≥ 3 lost, > 40%** | **8/16** | **9/15** | **0/32** | **4/11** | **7/13** | **0/29** |
| ≥ 3 lost, > 35% | 10/16 | 10/15 | 0/32 | 6/11 | 7/13 | 0/29 |
| ≥ 2 lost, > 35% | 14/16 | 11/15 | 0/32 | 7/11 | 9/13 | 1/29 |

- The other rows come from a Python copy of the rule on the same pairs.
- The pairs' acceptable rows lose at most 3 words, so they barely constrain the share; real self-corrections set it.
- At 35%, "meet at the downtown coffee shop, no wait, the library on Main Street at noon" (3 of 8 lost) would go in raw.
- A 2-word floor rejects "Monday morning, no, Tuesday afternoon" (and a held-out self-correction, 2 of 5).
- The pick is the conservative one; the replay decides whether 35% is safe.

**The first floor over-fired.** On the bench (E2B v7, guards on): `d` 270 → 252 runs, `h` 150 → 147; replay raw fallbacks 2 → 9, all `dropsContent`.

- Seven cases went raw. Five were the model writing number words as digits ("twelve dollars fifty" → $12.50, "nineteen ninety nine" → 1999), each losing 3 number words.
- Two were "X no Y instead" corrections, whose "instead" was a third lost word.
- Fix: digits now keep number words, and "instead" and "rather" are droppable like "actually".
- The fixed rule was re-checked with no model on the saved replies of the recent bench results (E2B v7 and v8, E4B; `d` and `h`, guards on and model only).
  - It rejects no reply that passes.
  - On model-only replies it rejects the same failing runs as main's rule (3 of v7's 24 failing `d` runs).
- The pairs' numbers above don't change.

### dropsCorrection

`dropsCorrection` (#173) catches E2B v7's one failure mode with self-corrections: it ends the reply where the cue starts, so the correction is reverted. `dropsContent` lets that through because the fix is under 3 words, and the fidelity probe also accepted it.

Checked with no model on saved replies, counts only:

| Set | Replies | With a correction cue | It holds for |
| --- | --- | --- | --- |
| Real dictation replies (opt-in history, all Macs) | 918 | 51 | 1: the reverted correction that #173 reports |
| v7's saved bench runs, `d` and `h`, guards on and model only (2026-12-07) | 996 | 312 | 0 |
| Invented fidelity pairs, fit | 86 | | 1: an answer `dropsContent` already rejects |
| Invented fidelity pairs, held out | 77 | | 1: an uncorrected "four actually make it six" that no other reject caught |

It rejects no acceptable pair.

### Short dictations

The short-dictation rule (#116) was picked on the replay (492 dictations, 157 of them 5 words or fewer, E2B v6), counts only. Each candidate ran against main, which had 3 raw fallbacks (2 `echoesContext` at 4 and 8 words, 1 `dropsContent`):

| Candidate | Raw (echo) | Differ, ≤ N / > N | p50 / p90, ≤ N |
| --- | --- | --- | --- |
| main | 3 (2) | | 0.18–0.22 s / 0.23–0.29 s |
| No screen text, N = 3 | 3 (2) | 6 / 0 | 0.13 / 0.17 s |
| **No screen text, N = 5** | **2 (1)** | **20 / 4** | **0.12 / 0.15 s** |
| No screen text, N = 6 | 2 (1) | 25 / 5 | 0.14 / 0.18 s |
| No screen text, N = 8 | 1 (0) | 34 / 7 | 0.15 / 0.19 s |
| 500 characters nearest the cursor, N = 5 | 2 (1) | 19 / 4 | 0.18 / 0.22 s |
| 1,000 characters nearest the cursor, N = 5 | 4 (3) | 17 / 4 | 0.21 / 0.29 s |
| 500 characters nearest the cursor, N = 8 | 1 (0) | 30 / 5 | 0.20 / 0.25 s |
| Top 20 screen terms instead of the text, N = 5 | 3 (1) | 20 / 4 | 0.17 / 0.21 s |

- N = 8 removes both echoes but regresses the bench. With no screen text, `d-long-ocr-thread`, `d-long-emoji-utf16` and `h-d-names-7` go from 3/3 to 0/3; with 500 characters, `d-long-emoji-utf16` and `h-d-names-7` do. They are 7- and 8-word dictations that need a name from the screen.
- No bench case with screen text has 6 words or fewer, so N = 5 leaves the bench unchanged (`d`, `e`, `s`, `h`, guards on and model only: identical outputs to main, [`bench/results/shortscreen-116/`](../bench/results/shortscreen-116/)).
- A nearby window echoed more as it grew, and a term list added a `dropsContent` fallback.
- The differing outputs over N have the same prompt as on main. They most likely come from the prompt cache, since the dictation before them had a different prompt. Two main runs back to back are identical.
- Latency is noisy between runs (main's p50 ranged 0.24–0.30 s across runs), but the short dictations' prompts are shorter.

### Fidelity probe

#### On invented pairs

| Split | File | Pairs |
| --- | --- | --- |
| Fit | `training/fidelity_pairs.jsonl` | 86 |
| Held out | `fidelity_pairs_heldout.jsonl` | 77 |

- No shared transcripts between the splits, and 0 hits against the v7 training items.
- Each pair is scored at verbatim, clean and polished, and labelled by level:
  - a grammar rewrite is fine only at polished;
  - a reply that drops fillers is wrong at verbatim;
  - a dropped clause or a wrong number is wrong at every level.
- `training/fidelity_probe.py` tried five phrasings on base E2B and on the v7 LoRA. The instruction-as-system-message one scored best (held-out AUC 0.936 on v7, 0.949 on base).
- The threshold rejects at most 5% of the fit split's acceptable rows.

Held out, all three levels (231 rows, 161 that should be rejected), v7 LoRA, Swift scores:

| Rejects | Precision | Recall | Answers | Echoes | Invented | Wrong numbers | Kept a correction | Dropped parts | Reworded below polished | False rejects |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Deterministic (`Pipeline.rejects`), since #137 | 1.00 | 0.26 | 21/39 | 9/9 | 0/18 | 0/30 | 0/15 | 12/33 | 0/12 | 0/70 |
| Deterministic, before #137 | 1.00 | 0.22 | 15/39 | 9/9 | 0/18 | 0/30 | 0/15 | 12/33 | 0/12 | 0/70 |
| Probe | 1.00 | 0.58 | 30/39 | 9/9 | 17/18 | 26/30 | 7/15 | 1/33 | 3/12 | 0/70 |
| Either, before #137 | 1.00 | 0.68 | 34/39 | 9/9 | 17/18 | 26/30 | 7/15 | 12/33 | 3/12 | 0/70 |

- Per level the probe's recall is 0.63 verbatim, 0.57 clean, 0.54 polished.
- It catches what the thresholds can't see: a changed number or day, an added clause, a reply that answers in the dictation's own words.
- It misses most dropped clauses, which `dropsContent` catches only when the drop is large.
- On the fit split it rejected 3 of 78 acceptable rows (1 clean, 2 polished).

#### On real history

`scripts/replay.zsh --fidelity shadow current`: 520 dictations, E2B v7, all at Clean, two runs with identical counts.

- The probe would reject 2 replies (0.4%), neither of which a deterministic reject holds for.
- The one deterministic reject (`dropsContent`) the probe accepts.
- Of the 2, neither only changes casing or punctuation, and one adds a word that wasn't said.
- The owner reviewed all 3 privately. Both probe rejects were real failures, and so was the `dropsContent` reject the probe accepts, which the guard already catches because the probe runs after it.
- So turning it on adds correct rejects and no false ones.
- `scripts/fidelity-review.zsh` writes those replies, with transcript, score and guard, to `history/fidelity-review.md` for the owner (`scripts/test-fidelity-review.zsh` checks it on invented history).

| Probe time | Probe p50 | Probe p90 | Whole dictation p50 | Whole dictation p90 |
| --- | --- | --- | --- | --- |
| Before the cache | 100–114 ms | 129–134 ms | 0.38–0.41 s | 0.57–0.62 s |
| With the cached head | 50 ms | 72 ms | 0.32 s | 0.55 s |

- Before the cache there was no probe-off run back to back.
- The cached run is one run, with the same 2 probe rejects and 1 `dropsContent` reject it accepts.

#### The prompt cache

The cache moves scores a little (`--fidelity-pairs`, v7: up to 1.0, mean 0.17), because the head and the rest are prefilled in two passes.

- Splitting the same uncached pass in two moves them as much (up to 0.75), while a rerun of one path moves them by 2e-6.
- It made pairs scoring 2.2× faster, p50 140 → 63 ms (fit) and 126 → 60 ms (held out).
- At +2.0 the fit split's P/R is unchanged (0.963/0.572). Held out, precision stays 1.00 and recall goes 0.584 → 0.571.
- The held-out table above is from before the cache.

### Alignment

In shadow, `Alignment` and the old per-repair search agreed on all 1,197 saved model-only bench replies (`d`, `h`, `l`) and the 163 fidelity pairs.

### Command or mention

On the invented pairs (`training/span_pairs.jsonl`, 44 rows, and 44 held out, run once), `Commands.cue`'s command verdict has precision 1.00 at recall 0.36 and 0.32.

- The rules and the pairs have one author, so that is an upper bound.
- A base-E2B yes/no score on the same pairs was near chance (AUC 0.53; the best of three other wordings 0.81, with no recall at no false yes). So nothing calls it, and the scoring code is gone (#189).

### length off and the reply limit

Before #118, a `-length` or model-only run scored a reply cut at the limit. On the bench that changed nothing, since no reply there reaches the limit (`d`, `e`, `h`, `s`, guards on and model only: identical outputs before and after, [`bench/results/replylimit-118/`](../bench/results/replylimit-118/)).
