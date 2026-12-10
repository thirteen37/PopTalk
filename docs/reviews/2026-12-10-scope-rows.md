# Why v12b's scope-fix rows didn't move d-scope-* (#186)

Analysis only. I read the newest v7h61o and v12b bench JSONs (`-d` and `-model-d`) plus the earlier v7, v11, v7h61
and v12 `-d` runs, `bench/cases.jsonl`, `training/out/{v7h,v12,v12b}` and the v12 writer and teacher files. No model
was loaded and no history was read.

## Summary

The scope-fix rows did transfer. The family total hides it: 15/20 → 15/20 is fix +1 and keep −1. The family mixes
16 "apply the fix" cases with 4 "the cue word is content" cases (`d-scope-keep-*`). The new rows are all fixes. v12
dropped v11's `d-scope-keep` family, so nothing pushes back on the keep side. Of the 16 fix cases, 13 already passed
on v7h61o, and the two left fail on every adapter benched so far. The rows don't cover either of those shapes.

| d-scope-* (3 runs each, deterministic) | v7h61o | v12b |
|---|---|---|
| fix cases (16) | 13 | 14 |
| keep cases (4) | 2 | 1 |
| total | 15 | 15 |

## 1. Which cases fail, and model or guard

The gate and model-only runs give the same output on all 20 cases for both adapters, so no guard decides any of
them. Every failure is 3/3.

| case | v7h61o | v12b | v12b output (failure) |
|---|---|---|---|
| name-keeps-task | fail | fail | `Ask Jonas to print the handouts and Felix to set up the projector.` Fix lands on the first name. |
| adjective | fail | fail | `…a bit too long, I mean too formal for the newsletter.` Correction not applied. |
| keep-not-the | fail | fail | `Let's meet on Tuesday at the library.` "not the" read as a cue. |
| verb | fail | **pass** | v7h61o: `Please email the invoice to accounting.` (fix and tail dropped) |
| keep-no-later | fail | **pass** | v7h61o: `…final count by noon on Thursday.` |
| keep-sorry-new-sentence | pass | **fail** | `…side gate. I should have warned you…` Apology "Sorry" dropped. |
| keep-actually-adverb | pass | **fail** | `I thought the venue was in Lakeside near the old mill.` Read as a fix of Riverton. |

Earlier runs: name-keeps-task and adjective fail on all six adapters benched (v7 ×2, v11, v7h61, v12, v7h61o, v12b).
v11 still had the `d-scope-keep` rows, and it passed all four keep cases.

**Noise floor.** v7h61 and v7h61o train on the same rows with the same seed, in a different order (mlx shuffle vs
`lora_ordered.py` hash order). They differ on 4 of the 16 scope cases both were benched on: month-keeps-rest,
keep-not-the, keep-sorry-new-sentence and keep-actually-adverb. So v12b's two keep losses are within row-order noise.
Every keep case except no-later is order-sensitive, because the data gives the model no keep rows to anchor on.

## 2. What landed in v12b train

Funnel: 610 written (335 near, 260 far, 15 may). The teacher agreed on 281, kept to V12_CAP (90 near, 180 far, 11
may). The pre-pass mismatch filter dropped 0. Then `picked(line, 0.4)` applies to the new rows too, so 107 trained:
**35 near, 65 far, 7 may** (13 more went to valid). 61% of the agreed scope rows were never trained.

How the trained rows compare with the cases that fail:

- **Cues:** no wait 14, sorry 13, wait 13, make that 12, no 11, I mean 10, I meant 10, actually 9, no make that 9,
  or rather 6. Every one is a real correction: **0 rows use a cue word as content.**
- **Distance:** 65 far rows (a whole clause or sentence before the cue, then the fix reaches back) against 35 near. In
  rows with a removed cue, far is 55% of the new rows but 13% of v7's (86 of 683). The far bench cases
  (far-clause-day/-color/-item, name-distant) already passed on v7h61o. The biggest block of rows went to cases with
  no headroom.
- **Length:** trained rows have a median of 20 words (near) and 22 (far), against 15 for the bench cases. That is
  close enough not to explain anything.
- **name-keeps-task** ("Ask A to X and B, I mean C, to Y"): two same-type slots, and the adjacent second one is
  wrong. In both v7h and v12b train, the "and B, cue C" pattern with B replaced turns up once (one unrelated v7
  row); by hand I count about 2 rows of this shape in the new rows (near-21, near-24). Meanwhile 5 far rows teach
  "Ask/Tell NAME … cue NAME → replace the sentence-initial name" (`ask kofi to label the monitor boxes … no yusuf`),
  which is exactly the bench's wrong output. 7 more far rows do the same with roles.
- **adjective** (predicate adjective, "too long, I mean too formal"): about 1 trained row corrects a bare
  predicate adjective (`now hidden I meant now visible`). The other "adjective" rows correct a modifier inside a
  noun phrase (small/big tent, green/blue cart).
- **keep-not-the / -no-later / -sorry / -actually:** there are no rows for these, by construction. v12's design
  dropped v11's `d-scope-keep` family, whose brief listed exactly these four shapes.
- **verb** (fixed in v12b): 5 trained verb-swap rows (`stack the chairs … make that, wipe down the chairs`, `collect,
  I mean, hand out the name tags`). This is the one gap the rows covered, and it moved.

## 3. Conflicts in v7's own rows (4,332 dictation rows in v7h train)

- **Tail dropped after a correction:** 0 of 493 cue rows with at least 4 words after the cue lose their tail. No
  conflict here.
- **"sorry":** 119 removed as a cue and 29 kept. **All 29 kept rows have "Sorry" as the transcript's first word**
  (17 unique sentences), which the `openingCue` guard also restores. Mid-transcript "sorry" is always a cue in
  training. The new rows add 13 more, several after a full sentence (`…bring my insurance card sorry the big
  clinic`).
- **"actually":** 142 removed as a cue, 36 kept (20 unique). 3 kept rows follow a contrast
  (`I thought the trip would be boring. Actually, it was…`). 0 have "it's actually <same-type value>" after an
  earlier value. The new rows add 9 rows where "actually" + a value fixes an earlier same-type value across a clause
  (`renews in march remind me … actually in april`), the same surface as the Riverton/Lakeside case.
- **"I mean":** 104 corrections, 68 drop it as plain filler with nothing corrected (`closes at i mean 10 tonight`), and
  13 keep it (2 templates: "I mean it, …", "I mean, what else…"). Neither of the dropping patterns matches the
  adjective case, which keeps the cue. Read that as a missing shape, not a conflict.
- **"not":** 11 rows keep a "not in" contrast, from 2 templates (`the bug is in X not in the caller`, `works locally
  but not in the container`). 0 have ", not the Y" after a same-type value. 1 row keeps a "no" cue verbatim (`…not
  in the container, no, revert that last change.`), the only real conflict found.

## 4. Other factors

- **Prompt:** the adapters' default `dictationSystem` uses "sorry" and "actually" only as cues ("two PM, sorry, four
  PM", "for two actually make it three") and has no keep exception. The E4B rules say "An apology 'sorry' stays" and
  "Hedges keep both options". On E2B, keeping a cue word can only come from the data. Don't change the prompt for
  this: a prompt change means a retrain.
- **Pre-pass:** no effect. 0 scope rows were dropped for a pre-pass mismatch, and `correctionCues` is only used by
  guards, which don't change any output here. `restoreOpeningCue` only restores a cue at the start of the
  transcript, so it can't save a mid-transcript "Sorry,".

## Recommendations for the next data build

1. **Bring back a slim scope-keep family: about 60 rows, 15 per shape.** The shapes: "Sorry," opening a second
   sentence, "it's actually Y" after an earlier X, "at X, not the Y", and "by X no later than Y". Every row should
   have its cue mid-transcript after at least one full clause, and none of the "two parallel values, no cue" rows
   that cost v11 d-restate-place. *Expected:* keep cases 1/4 → 3–4/4 (v11, which had these rows, scored 4/4), and
   they should stop flipping with row order. Watch d-restate-place and d-num-correction-control-small, which v11
   lost.
2. **Write about 40 "second slot" near rows and about 30 predicate-adjective rows, instead of more far rows.** The
   second-slot rows: two same-type slots (names, roles, objects), the adjacent second one corrected and the first
   kept (`ask A to X and B, I mean C, to Y`). `v12_rule` should require the first slot in `kept`. The adjective rows
   look like `the draft is too long, I mean too formal, for …`. *Expected:* name-keeps-task and adjective, which fail
   on every adapter to date, start passing: fix cases 14/16 → 15–16/16. The far rows' "replace the sentence-initial
   name" habit gets a counterweight.
3. **Cap far at what's trained now (about 65) and train every new row that is kept.** Either take new rows outside
   `picked(…, 0.4)` and keep the 40% for the v7 part only, or write fewer and keep all of them. At present 61% of
   the agreed rows are paid for and never trained. *Expected:* the same row budget lands on the gaps above. Report
   d-scope fix and keep subsets separately, and treat any change of 4 cases or fewer between two single-seed
   adapters as noise.
