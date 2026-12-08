# Self-corrections in dictation (#173): investigation

Base: main at 179110c. Default model E2B v7 LoRA, Clean level. Counts only: no history text here.

## Summary

- **The cleanup model fails; no guard, prepass step or speech stage does.** In the one real dictation with a spoken self-correction, v7 kept the replaced name and dropped the cue and the fix. Its reply passed every reject and the fidelity probe, so it went in as "Dictated", not as a raw fallback. The guards would also have accepted the right reply (unit test below), so the suspect in the issue, a guard rejecting a correct reply, is ruled out.
- **The failure mode is "truncate at the cue":** v7 ends the reply where the cue starts and drops the cue and everything after it. The same mode shows in v7's existing bench results for cancels (`d-cancel-never-mind` and `h-d-cancel-2`, model-only output).
- **Textbook corrections work.** All 37 existing correction cases (name, day, number and place swaps, d/h/s/l sets) pass 3/3 on v7. The gap is narrower: v7's training data has **0 rows** with the double cue "no, make that", the form in the issue.
- **Real corrections are rare.** In 932 unique dictations from opt-in history (all Macs), 40 contain a cue word. 1 is a clear self-correction (failed), 2 are ambiguous (kept as said), and 37 use the cue word as content (all kept correctly, with no false correction).
- **Recommendation:** (1) bench the 24 new `d-selfcorr-*` cases on v7; (2) add a cheap reject for a reply that drops everything after the last cue, so this failure becomes a visible raw fallback instead of a silently wrong name. It costs about 0 ms, fires on 1 of 54 real cue replies (the failure) and on 0 correct ones. (3) Add Claude-written rows for the failing forms to the next adapter retrain. A separate edit stage fixes the failure only if it beats v7 on the new cases. If it does, run it only on dictations with a strong cue, as code plus a short base-model span pick, never on every dictation. See the options below.

## Stage by stage

The issue's dictation went through these stages, at Clean level, with v7, the fidelity probe on and the skip gate off:

| Stage | Verdict | Evidence |
|---|---|---|
| Speech (Parakeet v2) | Not the cause | The cue arrived intact and punctuated (`X, no, make that Y.`). The fix word was misheard as a lowercase common word, not the name. That makes the case harder, but it doesn't explain why the model kept the old name. |
| Hypothesis pick (#164) | Not involved | No alternates were recorded for the dictation. |
| Prepass (`spokenFormatting`, `spokenCancel`, `spokenNumbers`, `correctedSmall`) | Not the cause | All four leave a name correction unchanged (unit test `correctedReplyIsInserted` checks `dictationPrepass(said) == said`). |
| Skip gate | Not involved | Off by default. Its `cue` regex would keep the model anyway (`make that`, `, no`). |
| Cleanup model (v7) | **Fails** | The reply kept the text before the cue and dropped the cue and the fix. |
| Repairs (`stripChatter`, `restoreMarks`, `openingCue`) | Not involved | None applies: no opening cue, no marks. |
| Rejects (`dropsContent` etc.) | Let it through | `dropsContent` counts 1 lost content word (the fix), under its floor of 3. `dropsProtected`, `echoesContext` and `length` don't apply. |
| Fidelity probe | Let it through | The outcome was "Dictated". The probe is told "the words a speaker corrected may go", so dropping the fix reads as allowed. |

The guards are not the problem for correct replies. For five corrections (names, a day, a place, one in the middle of a longer dictation), the prepass leaves the transcript alone and `rejectedBy` accepts the corrected reply (`correctedReplyIsInserted`).

## History counts (opt-in, all Macs, deduped by id)

- Dictations (no selection): 932. Models: v7 392, E4B base 257, v6 114, v2 87, v3 62, none 20.
- Cleanup level: 398 Clean, 534 unset (older lines from before #96). **No Verbatim dictations**, so no correction was kept on purpose.
- With a cue word (no, no wait, make that/it, I mean/meant, actually, sorry, rather, or rather, scratch that, never mind, wait, correction): **40**. By model: v7 16, v2 8, E4B 8, v6 7, v3 1.
- What happened to the 40:

| | Count | Outcome |
|---|---|---|
| Clear self-correction | 1 (v7) | **Reverted**: the replaced name kept, cue and fix dropped. Inserted as "Dictated" (not raw). |
| Ambiguous (a correction aimed at an earlier dictation, or an instruction after "sorry") | 2 (v6, v7) | Kept as said. |
| Cue word used as content ("No, …" answers, "rather than", "actually" as an adverb, "make that a …", "never mind" on its own) | 37 | All kept. **0 false corrections.** 1 raw fallback (E4B base, unrelated to the cue). |

- A v7 replay of current main (the hypothesis-pick replay's pick-off pass, 730 dictations) has 26 dictations with a cue word from this list. The probe rejected 1 of them, for an unrelated hallucinated word. The truncation check below fires on none.
- Cue words by kind, in all 932: rather 11, actually 6, make that/it 5, never mind 3, ", no"/"no," 3, sorry 2, wait 2, correction 2, no wait 0, I mean 0.

## Training data (v7, `training/out/v7/data/train.jsonl`, 10,751 dictation rows)

| Form | Rows |
|---|---|
| "no, make that" / "no make it" (the issue's double cue) | **0** |
| "make that/it" anywhere | 246 |
| ", no, " (punctuated) | 45 |
| "make that/it Y" at the very end | 70 |
| "no wait" | 197 |
| "I mean" | 437 |

Some `d-keep-lead`/mutated rows teach ", no, <imperative clause>" as content to keep (for example "…, no, revert that last change." → "… No, revert that last change."). "make that Y" also reads as an imperative clause, so the training signal for this form conflicts.

## v7 bench results (existing, 2026-12-07 run on main)

- Corrections that replace a value: 37 cases (`d-instead-*`, `d-restate-*`, 11 `d-num-correction-*`, `h-d-correction-*`, `h-d-instead-*`, `h-d-restate-*`, `s-fix-instead/restate/cross-sentence/actually-time`, `l-clean/polished-correction`). **All pass every run.**
- Cancels: 8 cases, **5 fail.** `d-cancel-never-mind` and `s-fix-scratch-runon` are raw fallbacks (`dropsContent`). In model-only output, `d-cancel-never-mind` is truncated at the cue. `h-d-cancel-2` is truncated at the cue and *accepted*. `d-cancel-forget-it` and `s-fix-never-mind` keep the cancelled part. `spokenCancel` covers only a cancel said as its own sentence.
- Of the correction cases, 4 use "make that" or ", no,". Only 1 (`s-fix-instead`) is capitalized and punctuated the way Parakeet writes, and none has the double cue.

## A guard for "truncated at the cue": `dropsCorrection` (built, step 2)

The owner approved step 2. The prototype (correction and cancel cues) fired on the right replies. But on the held-out fidelity pairs it also rejected one acceptable cancel ("… the blue blanket actually forget the blanket" → the sentence without the blanket): the words after "forget the" name what is cancelled. The built rule therefore leaves cancels to `dropsContent`, which already counts only the words after a cancel. It also counts numbers at any length, so "12, no, make that 18" is covered.

Rule (`Pipeline.dropsCorrection`, in `Pipeline.rejects` after `dropsContent`): the reply has none of the content words said after the last correction cue (`Pipeline.correctionCue`). Content words are `dropsContent`'s (3+ letters, not `droppable`) plus any number. It never holds when a spoken cancel ends at or after that cue. A self-correction keeps the final version by definition, so a correct cleanup never drops all of it.

Checked with no model, on the built rule:

| Data | Rows | With a cue | Holds | Of which acceptable |
|---|---|---|---|---|
| History, recorded replies (all models, all Macs) | 918 | 51 | 1 (the failure) | 0 |
| v7 bench `d`, saved runs (guards on and model-only, 2026-12-07) | 678 | 174 | 0 | 0 |
| v7 bench `h`, saved runs (same) | 318 | 138 | 0 | 0 |
| `training/fidelity_pairs.jsonl` | 86 | 24 | 1 (an answer, already `dropsContent`) | 0 |
| `training/fidelity_pairs_heldout.jsonl` | 77 | 19 | 1 (an uncorrected "four actually make it six" no other reject caught) | 0 |

The prototype's two bench catches (`d-cancel-never-mind`, `h-d-cancel-2`) are cancels, so the built rule leaves them alone. `dropsContent` already rejects the first. It turns the failure into a raw fallback (the transcript with the correction unapplied, which the user can see and fix). It doesn't apply the correction. Cost: one regex and a word scan, below `dropsContent`'s (`docs/guards.md`, What they cost).

## New bench cases and test (this branch)

- `bench/cases.jsonl`: 24 `d-selfcorr-*` cases, invented by Claude. 16 corrections (names, numbers, times, days and places, with no / make that / no wait / I mean / sorry / actually / or rather; Parakeet-style punctuated and bare; at the end, mid-sentence, and in a longer dictation) and 8 negatives where the cue is content ("No, I don't think so", "it actually works", "I'd rather walk", "make that a priority", "the answer is no", "no problem", a tag "…, no?", an apology "sorry"). They are in the d set, so `training/bench.zsh` runs them.
- `Tests/PoptalkCoreTests/SelfCorrectionTests.swift`: `correctedReplyIsInserted` passes (prepass and guards accept a correct reply). `revertedCorrectionFallsBackToRaw` (was a `withKnownIssue` test before step 2): a model that truncates at the cue, as v7 did, now gets a raw fallback with `rejectedBy` `dropsCorrection`. `dropsCorrectionHolds`, `dropsCorrectionPasses` and `truncatedCancelIsDropsContent` cover the rule: corrections cut off, corrections applied, cue words used as content, and cancels, which are `dropsContent`'s.
- Not run: the model on the new cases. Background benches (#170–#172) held the GPU for the whole investigation. Commands are below.

## Options for a separate first stage (the owner's staged pipeline)

Would a first "edits" stage fix what we found? Partly. The failure is the cleanup model getting a correction backwards. A stage that applies the correction before cleanup removes the correction from cleanup's input, and cleanup then sees ordinary dictation, which it handles well. Whether that stage gets the correction *right* depends on how it is built:

| Option | Accuracy | Added time | Risk to cleanup |
|---|---|---|---|
| **Code rules** (extend `correctedSmall` #106 from numbers to names, days, times and places: the fix replaces the nearest earlier word of the same kind, or the run anchored on a repeated word such as "at the …") | High precision on narrow forms ("make that/it", "no wait", "I mean" between same-kind words), low recall. Choosing the replaced span by heuristic is the weak point: "12 bagels, no, make that 18" must replace the number, not "bagels". A lowercase misheard fix (as in the real case) has no "kind" to match. | ~0 ms | Low: cleanup sees an in-distribution transcript. A false rewrite would be silent, so keep the cue list narrow (history shows 37 of 40 cue words are content). |
| **Base E2B, own prompt** (#170 approach A: the loaded model with the LoRA layers off). Best as a *span pick*: the model returns only `{"replace": …, "with": …}`, or scores code-enumerated candidates by log-probability as HypPick does. Code applies it and checks it: the output words are the input minus one run that contains the cue, and the words after the last cue survive. | Unknown: bench it on `d-selfcorr-*` and the cancel cases first. LLMs are generally good at this. The checks bound the damage. | #170 measured 0.9–1.3 s for a full re-type. A span pick is shorter (a few output tokens). Gate it on a strong cue so ~1–4% of dictations pay, not all. | Low with the checks. A failed check passes the original transcript to cleanup, as today. |
| **#75 decision head** | Can say "this is a correction" (a gate), but can't pick the span. Only 1 real positive in history, so the data would be all Claude-written. | ~100 ms prefill | None by itself, but it doesn't fix anything alone. **Not recommended** except as the gate for the option above, and even there the regex cue gate is probably enough. |
| **Inside the current stages**: the truncation guard above, plus Claude-teacher rows for "no, make that", end-of-dictation fixes and undelimited cancels in the next retrain | The guard: exact on the cases we have, but it only makes the failure visible. Retrain: likely fixes the form, measured by the bench. | Guard ~0 ms. Retrain: 0 ms at run time, GPU hours to train. | Guard: 0 false fires on 148 real and bench cue replies (it fired 3 times, each on a wrong reply). Retrain: the usual bench and replay gate. The owner says cleanup works well otherwise, so batch these rows with the next retrain rather than retraining for this alone. |

Not recommended: a model stage on *every* dictation. At about 1 s each, it would slow every dictation to fix roughly 0.1% of them (1 real correction in 932).

## Recommendation, in order

1. **Measure.** Run the d set on v7 with the new cases, model-only too (commands below). If `d-selfcorr-*` mostly pass and only the double cue fails, it's a training-data gap. Go to steps 2 and 4.
2. **Ship the truncation guard.** Built: `dropsCorrection`, in `Pipeline.rejects` after `dropsContent`. Its bench and replay run back to back with main. It costs less than `dropsContent` and stops the silently wrong name.
3. **If step 1 shows a wider failure** (several cues or forms), build the gated edit stage: a strong-cue regex, then a base-E2B span pick (or candidate scoring), then the code checks. It runs before cleanup and applies only to Clean and Polished, as `selfCorrections` does today. Bench it against code rules on the same cases before choosing.
4. **Next retrain:** add Claude-teacher rows for "X, no, make that Y.", end-of-dictation fixes, a lowercase misheard fix, and undelimited cancels ("never mind that part", "actually forget that part"), plus negatives where the cue is content.

## Commands (not run here)

From this worktree, with the sandbox off and no other bench running:

```
swift build -c release --product PoptalkBench
# single cases, ship gate and model-only
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v7 --runs 3 --filter 'd-selfcorr-*'
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v7 --runs 3 --filter 'd-selfcorr-*' --guards -repairs,-rejects
# full bench (d/e/l/s/h, both passes)
zsh training/bench.zsh adapters/gemma-4-e2b-poptalk-v7
# replay, counts only; for a guard or stage change run it in this checkout and in main, back to back
zsh scripts/replay.zsh --subset '\b(no|wait|actually|sorry|i mean|i meant|rather|make (that|it)|scratch that|never ?mind)\b' current
```
