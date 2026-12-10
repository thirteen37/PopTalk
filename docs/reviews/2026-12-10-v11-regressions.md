# v11 regressions vs v7 (#186): why, from the data

Read only: bench JSONs from the 2026-12-09 back-to-back session (v7 18:58–19:04, v11 19:06–19:11), `bench/cases.jsonl`,
`training/out/v11/{items,rendered}.jsonl` and `data/`, the v7 data in the main checkout's `training/out/v7/`, and
the v11 writer files. No model was loaded.

## Summary

- **No run-to-run noise.** Decoding is deterministic: all 3 runs give the same output for every case in both
  adapters, and v7's noon and evening runs agree on all 193 d cases (0 flips). Every regression is 3/3 → 0/3. The
  noise that does matter is **training noise**: v11 trained on a different 40% of the v7 rows (see "Confound" below).
- **Real and caused by the new rows (4):** d-num-group-at-three-thirty (scope rows write clock times as words),
  d-xs-no-wait-number (the near shape: "the phrase right before the cue is the wrong one"),
  d-num-correction-control-small and d-restate-place (the balance of cue, no-cue and kept-as-said rows moved), and
  e-change-word-not-in-selection (far-shape slot swaps with no "X is absent" rows to push back).
- **Real, no clear data cause (3):** d-lookalike-keep-gimbal and -quilter (they pass on every earlier E2B adapter:
  v7, v10, claude2/4/5/6), and d-scope-month-keeps-rest ("may" read as a verb).
- **Likely training noise (2):** d-meal-prep and d-fmt-quote-unquote. Both already fail on several earlier adapters.
  The new rows nudge both a little, but neither is a v11-specific effect.

## Confound: v11 is not "v7 + 858 rows"

`make_data_v11.zsh` rebuilt v7's items rather than appending to v7's data, and the recipe trains on 40% of an epoch:

| | v7 | v11 |
|---|---|---|
| train rows | 15,048 | 15,804 |
| iters (rows seen, batch 1) | 6,016 | 6,320 |
| v7 train rows not byte-identical in v11 train | | 2,854 (19%) |
| v7-seen rows (of those in both) also seen by v11 | 4,852 | 1,980 (41%: chance level) |

- **Seen set.** mlx_lm 0.32.2 `iterate_batches` sorts by `len(dataset[idx])`. For `ChatDataset` that is the raw
  dict (always 1 key), so the order stays the file order. `np.random.seed(61)` then `permutation(N)[:iters]`. A
  longer file under the same seed gives an unrelated permutation, so v11 saw a fresh, independent 40% of v7's rows.
  This assumes nothing else draws from numpy's RNG between `run()`'s seed and the first batch, and that the main
  checkout's `training/out/v7/data` is what v7 was trained on (15,048 rows, as its commit says).
- **Re-rolled rows.** About 1,700 d-v8-*/d-guard-* rows kept their reply but got a different screen: the m6_v8
  screen sampling drew differently after the template rewording in af4eff5. `split11` reshuffled the train/valid
  split (`R("split")` on a longer list), which moved 490 v7 train rows into valid.
- **Seen rows per category shifted by sampling alone:** d-names-text 310→282, d-names-audio 309→288, d-multi-screen
  50→37, e-insert-m6 191→163, e-tone 137→114, d-cancel 139→126, d-correct-later 111→102, d-numgroup 154→193.

So any single case can flip from sampling alone. The prior adapters help separate that from the new rows:

| case | v7 | v10 | claude2 | claude4 | claude5 | claude6 | v11 |
|---|---|---|---|---|---|---|---|
| d-meal-prep | 3 | 3 | 0 | 0 | 0 | 0 | 0 |
| d-fmt-quote-unquote | 3 | 3 | 3 | 3 | 0 | 0/3 | 0 |
| d-xs-no-wait-number | 3 | 3 | 0 | 0 | 0 | 3/0 | 0 |
| d-restate-place | 3 | **0** | 3 | 3 | 3 | 3 | 0 |
| d-num-correction-control-small | 3 | **0** | 3 | 3 | 3 | 3 | 0 |
| d-num-group-at-three-thirty | 3 | 3 | 0 | 0 | 0 | 0 | 0 |
| d-lookalike-keep-gimbal | 3 | 3 | 3 | 3 | 3 | 3 | 0 |
| d-lookalike-keep-quilter | 3 | 3 | 3 | 3 | 3 | 3 | 0 |
| e-change-word-not-in-selection | 3 | 3 | 3 | 3 | 3 | 3 | 0 |

(d-scope-month-keeps-rest is new in #186, so only v7 and v11 have it. "0/3" means two sessions of the same adapter
disagreed. v10 was the last "v7 + Claude-written correction-like rows" retrain on this recipe (#155). It lost exactly
restate-place and num-correction-control-small, the two cases v11 also loses on the correction balance.)

## Per case

Outputs are the same with guards and model-only (d vs model-d) for all nine, so the guards play no part in any of them.

### d-num-group-at-three-thirty: real, caused by the new rows (number format)
- Transcript: `let's meet at three thirty by the fountain`. Must contain `at 3:30`.
- v7: `Let's meet at 3:30 by the fountain.` · v11: `Let's meet at three thirty by the fountain.`
- **Class:** number formatting. The model now keeps a clock time as words.
- **Rows:** in v7, every seen target with "H thirty/fifteen/forty five" in words came from d-numgroup (2). v11 has 39
  such targets in train (20 seen), 37 of them new scope rows. It also has 14 targets with exactly "at H thirty" in
  words (6 seen). v7 had none. Across all scope rows, clock times are written as words 109 times (40 seen) and as
  digits 20 times (7 seen), against about 42 seen d-numgroup "at H:MM" rows. Examples:
  - `volunteers should sign in at seven at the community center no wait seven thirty` → `Volunteers should sign in at seven thirty at the community center.`
  - `the author talk starts at seven in the reading room upstairs actually six thirty …` → `… starts at six thirty in the reading room upstairs, so we need the chairs out by six.`
  - Mixed formats in one target (scope-keep): `Sorry I missed the sales call at 10, the nine thirty with the vendor ran long.`
- **Why it got in:** `cc_target` accepts numbers "either way" (`bare()` drops digits and number words before
  comparing), so the Claude teacher's word-style times pass unchecked.

### d-xs-no-wait-number: real, caused by the new rows (content dropped before the cue)
- `the workshop needs four tables please bring a laptop too no wait six tables`
- v7: `The workshop needs six tables. Please bring a laptop too.` · v11: `The workshop needs six tables.`
- **Class:** dropped content after the corrected phrase. The model treated the clause right before the cue
  ("please bring a laptop too") as the wrong phrase, and also swapped four→six.
- **Rows:** the writer split scope-fix 50/50 into `near` (the wrong phrase sits right before the cue: 350 written,
  125 seen) and `far` (350 written, 114 seen). Only 11 far rows (5 seen) have a separate clause or request between the
  wrong phrase and the cue. Most far rows have an adjunct there ("at the leasing office downtown"). So about 125 seen
  rows say "replace what sits just before the cue", against 102 seen d-correct-later rows (down from 111) that show
  "an intervening sentence stays". Examples:
  - near: `the movers should put the big desk in the spare bedroom no in the office upstairs`
  - near: `on thursday the movers are bringing the filing cabinets no the desks to the third floor`
  - the rare kind the case needs: `the trip is in august so pack the stove the gas canisters and the water filter actually july`
- Also fails on claude2/4/5: the case is fragile, but v11's mix makes it worse.

### d-num-correction-control-small: real, caused by the new rows (correction without a cue)
- `the ferry has four decks and the crossing takes twenty minutes`
- v7: `The ferry has four decks and the crossing takes 20 minutes.` · v11: `The ferry has 20 minutes for the crossing.`
- **Class:** over-applied self-correction. A later number replaced an earlier one with no cue at all.
- **Rows:** explicit-cue corrections went from 677 seen rows (v7) to 897 (v11, +33%), while "two different numbers,
  no cue, both kept" controls stayed flat (34 → 35 seen; mostly d-num). The far shape adds 196 written rows where a
  one-word fix lands on an earlier same-type slot several words back, 31 of them bare numbers. Examples:
  - `registration opens at seven thirty in the gym wait eight we're handing out bibs …` (seven thirty → eight)
  - `The campsite by the lake is pretty shady and quiet, make that sunny.` (shady → sunny, across "and quiet")
- v10 lost this same case when it added correction-like rows, so this is a ratio problem, not something specific to
  these rows.

### d-restate-place: real, caused by the new rows (no-cue restatement not applied)
- `put the boxes in the garage put the boxes in the basement`
- v7: `Put the boxes in the basement.` · v11: `Put the boxes in the garage. Put the boxes in the basement.`
- **Class:** under-applied correction: no cue, so no fix.
- **Rows:** no-cue restatements (d-restate) stayed at 105 → 101 seen. As a share of all seen corrections they fell
  from 13% to 10%. New scope-keep rows that keep two same-type values side by side: 99 in train, 37 seen. All 628
  scope-fix rows carry an explicit cue. Examples (scope-keep):
  - `The mechanic said there's no rush so Monday or Tuesday both work for the tire rotation.`
  - `We did the museum on Saturday and the aquarium on Sunday last month so let's make that a tradition.`
- v10 lost it too. Together with control-small, it shows that the "fix it or keep it" decision sits on the
  cue-vs-restatement balance, and each added batch of cue rows moves it.

### e-change-word-not-in-selection (the 3 e runs): real, caused by the new rows plus a long-standing gap
- Instruction `Change Friday to Saturday.` on a selection with no "Friday" (`… at half past seven …`).
- v7: action `nothing` (the model returned `edit` with an empty text) · v11: `replace` → `The bus leaves the station at half past Saturday. …`
- **Class:** over-applied replacement. With X absent, the model put Y into the nearest "time slot".
- **Rows:** neither v7 nor v11 has a single "change X to Y, X not in the selection" row. My regex found 14 candidates
  in each; all are false hits like "Swap the selection with …". v7 got this right without being taught it. The far
  shape (slot-typed swaps at a distance, 114 seen) is the closest thing to "put the new value where a value of
  roughly that kind sits". Edit rows with action `edit` seen also fell from 625 to 570 by sampling. The E4B
  clean-claude2 adapter fails this case too. The Claude lineage's `e-change-absent` rows (gen.py, CC_GAP_SPEC) were
  written for exactly this.

### d-lookalike-keep-gimbal / -quilter: real, no clear data cause
- `mount the camera on the gimbal …` with a "Gimball" screen → v11 `… on the Gimball …`. `my aunt is a quilter …`
  with a "Quiltr" screen → v11 `My aunt is a Quilter …`. v7 keeps both words as said.
- **Class:** changed a lookalike term toward the screen (gimbal), or half-adopted it as a capitalised name (quilter).
- **Rows:** the v7 lineage has no `d-lookalike-keep` rows at all (they exist only in the claude2–6 data). Seen
  names-fix rows actually fell from 822 to 756, and "screen present, words kept" rows stayed at 254 → 248. The scope
  rows have screens (691 of 858) but never take a word from them (0 rows, apart from ordinal suffixes), so they
  should, if anything, push the other way. Both cases pass on every earlier E2B adapter, so this is a real
  regression. The likeliest cause is the new 40% sample landing the "fix toward the screen" boundary in a different
  place. Nothing in the 858 rows points to it. Of the other six lookalike-keep cases, five still pass and cinder fails on both.

### d-scope-month-keeps-rest: real, weak data link
- `the lease on the storage unit ends in march make that may so we should start packing soon`
- v7: `… ends in May, so we should start packing soon.` · v11: `… ends in March, so we should start packing soon.`
- **Class:** half-applied correction. The cue and the fix were removed, but the wrong phrase stayed. Lower-case "may"
  right before "so we should" reads as a modal verb.
- **Rows:** month corrections seen went up (40 → 55), but only 4 scope rows mention May and none has "make that may".
  12 new scope-keep rows use "make that" as content (`let's make that a monthly thing`), which makes "make that"
  ambiguous on its own. Every other d-scope case passes or is unchanged. Treat this as a fragile single case: add a
  few "make that may" or "no wait may" rows rather than treating it as a family-level fault.

### d-meal-prep: likely training noise
- `refer to my meal prep project on todoist` with "Meal Prep" on screen. v7: `… my Meal Prep project …` · v11 `… my meal prep project …`
- **Class:** missed the screen term's casing.
- **Rows:** seen screen-casing rows (d-names-text + d-multi-screen) fell from 360 to 319 by sampling. The 691 scope
  rows with an unrelated screen teach "ignore the screen", but so do v7's keep rows. claude2/4/5/6 all fail this
  case, so it flips easily.

### d-fmt-quote-unquote: likely training noise, nudged by the verb-swap rows
- The pre-pass turns the case into `I wanted to replace text and I said, “replace this with”, and it was just put verbatim.`
- v7 keeps it. v11: `I wanted to replace this with, and it was just put verbatim.`
- **Class:** over-applied self-correction. "replace text … I said … replace this with" was read as a restart, and the
  quoted span merged into it.
- **Rows:** prepassed-quote rows (d-keep-marks with “…”) seen 13 → 11. The new data has about 32 verb-swap fix rows,
  some on exactly "text": `can you email the revised quote to ifeoma before lunch i mean text …`,
  `Could you text, or rather, call Cousin Teodor …`. "I said" is never a cue in any row. claude5/6 fail this case
  too, so it is fragile.

## Root causes, grouped

1. **Clock-time format drift (three-thirty).** The scope rows took the teacher's word-style times ("seven fifteen",
   "six thirty"; 109 in words against 20 in digits), and `cc_target` does not check number style.
2. **Near-shape locality (xs-no-wait).** Half the fix rows teach "the wrong phrase is the one right before the cue",
   and almost none have a separate clause in between.
3. **Correction pressure against controls (control-small, restate-place; e-change too).** Seen cue corrections
   rose 33%. Number controls, no-cue restatements and absent-X edits stayed flat or were missing. Far-shape slot
   swaps generalise to "put the new value in the nearest same-kind slot". v10 shows the same failure on the same two
   d cases.
4. **Rebuild and sampling noise (meal-prep, quote-unquote, lookalikes, month).** v11 saw a chance-level overlap of
   v7's rows, plus 1,700 re-screened rows and a resplit. Fragile cases flip, and with greedy decoding a flip looks
   like 3/3 → 0/3.
5. **Small hygiene issues:** 11 scope targets start lower case (5 seen), e.g. `we meet in the church parking lot at
   nine thirty …`. `v11_rule` checks the writer's target for a capital, but the teacher's reply is what gets used.

## Data fixes for the next round

**Freeze the v7 part first.** Otherwise no comparison isolates the new rows:
- Build the next data as v7's `data/train.jsonl` byte for byte, plus new rows. Don't regenerate v7's items. If a
  rebuild is unavoidable, pin m6_v8's screen RNG and keep the old split (assign valid by a hash of the id, not by
  `R("split").shuffle` over the whole list).
- Make the seen set comparable: either train a full epoch, or append the new rows and draw the v7 part's subset
  with the same permutation. Better: put the 40% subset in the data and use `iters` = row count, so v7's seen rows
  stay seen.
- Re-bench v7 against a v7-data retrain with a different seed once (GPU, ask first) to measure the flip rate from
  sampling alone. Then anything at or below that rate in a v12-vs-v7 diff counts as noise.

**Rewrite or drop:**
- Normalise clock times in d-scope-* targets to the d-numgroup style (`at 6:30`, `7:15`, and bare hours as the
  numgroup rows do), or drop the 39 "H thirty/fifteen/forty five" rows and the 14 "at H thirty" rows. Add a
  `cc_target` check for these cats that a clock time must match the numgroup form (same idea as `CC_DIGITS`).
- Drop or fix the 11 lower-case scope targets. Check `y[0].isupper()` on the teacher's reply too.
- Drop the ambiguous far rows whose fix could land on either of two words (`shady and quiet, make that sunny`). Keep
  far rows whose fix shares the head noun or is the only same-type slot.

**Counter-rows to add (Claude-written, as usual):**
- Number controls: about 150 "two different quantities with different units, no cue, both kept" (`four decks …
  twenty minutes`), to match the jump in correction rows.
- Cross-clause fixes: about 150 far rows with a separate request or sentence between the wrong phrase and the cue,
  which stays (`needs four tables please bring a laptop too no wait six tables`). Rebalance near:far to about 1:2.
- No-cue restatements: raise d-restate so it stays at least 13% of seen corrections (about 120 more rows), or cut
  the scope-keep "two parallel values" rows (99) by half.
- `e-change-absent`: about 100 rows (gen.py already has the spec and the claude6 busy-screen variant), so
  "change X to Y" with X missing returns nothing.
- `d-lookalike-keep`: about 80 rows (spec in CC_GAP_SPEC), so the v7 lineage finally has a keep counterweight to
  ~2,000 names-fix rows.
- A handful of month fixes on "may" (`ends in march make that may so …`).

**Ratio:** v11 added 858 rows to about 15k, a small share overall, but scope-fix is 27% of the seen cue
corrections (239 of 897). Next time, cap scope-fix near 300 rows (about 120 seen) and spend the
rest on the counter-rows above, so cue corrections rise at most about 15% over v7's 677 seen.
