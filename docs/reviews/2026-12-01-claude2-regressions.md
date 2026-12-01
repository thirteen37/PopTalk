# e4b-clean-claude2 against v7: the 3/3 → 0/3 cases (#156)

The question: are the bench cases that v7 passes and e4b-clean-claude2 fails real errors, or habits the cases were
written to v7's data? Runs of 2026-11-30 (15:02–15:37), one build, back to back. Bench cases only, no history.

| Case | claude2 output, against the case | Verdict |
|---|---|---|
| d-meal-prep | "meal prep" where the screen has the project "Meal Prep" | real, minor: misses screen casing |
| d-as-said-article | adds "the" and "a" to "send me link … get chance" | real: not as said |
| d-num-group-twelve-fifty | "1,250 meters"; the case wants "1250" | **defensible**: the case is stricter than the rule |
| d-num-group-at-three-thirty | leaves "three thirty" in words | real |
| h-d-names-5 | "Kestrel migration"; screen has "Kestrel Migration" | real, minor: half the screen casing |
| h-d-names-8 | keeps "Reese"; screen has "Rhys" | real, borderline: Reese is a common name |
| h-e-context-7 | "fix the name" on "lark rewrite" returns "Dagster" | real, serious: wrong screen term |
| e-change-word-not-in-selection | appends "Saturday." to a selection with no Friday | real: #163's guard would catch it |
| l-clean-homophone | "weather" → "whether" at Clean | real by the keep-verbatim rule; e4b-clean does it too |

One of nine is defensible. The bench isn't mostly penalizing a different but fair style.

## Is it the data?

Counts over the training rows (`training/out/*/data/train.jsonl`, dictation rows):

| | v7 | e4b-clean-claude | e4b-clean-claude2 |
|---|---|---|---|
| Targets that add an article the speaker didn't say | 0 | 0 | 0 |
| Targets that add another unsaid word (not on screen) | 2.0% | 3.8% | 4.0% |
| Targets that swap a word toward a screen spelling | 15.4% | 21.3% | 21.2% |
| Targets that only take the screen's casing | 5.0% | 11.8% | 11.2% |

- The Claude data teaches screen names *more* often than v7's, not less, so the name misses aren't from too few
  examples. A likelier cause is the finer line it teaches: d-lookalike-keep and d-homophone-keep say "keep the common
  word", and Reese/Rhys and "migration" sit on that line.
- No target adds articles, so "the link … a chance" comes from the model, not from rows that teach it.
- "weather → whether" is E4B's prior: e4b-clean, on v7's data, does it too.

## Next

- The E2B run on the same data (lora-e2b-claude2.yaml) separates data from model size.
- The v7 seed-62 retrain shows how far the bench moves by seed alone.
- d-num-group-twelve-fifty: decide whether "1,250" passes.
