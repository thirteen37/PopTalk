# Seed noise, and the claude2 data on E2B (#156)

Runs of 2026-12-01 (13:58–14:26), one release build, back to back. Bench: cases passing all three runs, ship gate /
model-only. Replay: 803 history dictations, counts only.

| | d | e | l | s | h | dictation p50 / p90 |
|---|---|---|---|---|---|---|
| v7 (seed 61) | 106 / 104 | 27 | 17 | 43 | 85 / 84 | 0.19 / 0.28 s |
| v7, seed 62 | 105 / 103 | 27 | 18 | 44 | 86 / 86 | 0.19 / 0.29 s |
| E2B, claude2 data | 103 / 101 | 28 | 19 | 44 | 81 / 81 | 0.19 / 0.29 s |
| E4B, claude2 data | 108 / 107 | 28 | 19 | 46 | 82 / 82 | 0.32 / 0.47 s |

v7 matches its 2026-11-30 run case for case, so a bench run is repeatable; differences below are the model. E4B claude2
gains one d case from the twelve-fifty change and one s case from the regenerated speech cases (both apply to all four).

| Replay | Raw fallbacks | Probe only | Guard only | Content drops | p50 / p90 |
|---|---|---|---|---|---|
| v7 | 8 | 5 | 3 | 3 | 0.25 / 0.46 s |
| v7, seed 62 | 25 | 22 | 3 | 3 | 0.24 / 0.45 s |
| E2B, claude2 | 2 | 1 | 1 | 1 | 0.24 / 0.46 s |
| E4B, claude2 | 1 | 1 | 0 | 0 | 0.40 / 0.71 s |

## Seed noise

- Bench: a second seed moves each set by 1–3 cases (d −1, l +1, s +1, h +1), with 3–5 cases flipping 3/3 ↔ 0/3 per set
  (d: cue-code, near-list down, three-groups up; e: two flips). A difference of 1–2 cases on one set is noise.
- Replay: seed 62's guard-only count equals v7's (3), but the fidelity probe rejects 22 replies, against 5. The seed-62
  adapter has no fitted threshold, so it gets v7's 2.0. The probe's score scale shifts per training run, not just per
  base or dataset: every new adapter needs its own fpr5 before its replay count means anything.

## The claude2 data on E2B

Against v7 (beyond seed noise where marked):

- Better: replay fallbacks 8 → 2 (guard-only 3 → 1, content drops 3 → 1); levels +2 (fillers at Clean and Polished);
  edits +1; speech final WER 10.3% → 8.1%.
- Worse: h −4 (names-8, names-9, correction-3, e-shorter-0), d −3 (meal-prep, no-wait-number, at-three-thirty,
  at-one-twenty; as-said-agreement up). Both are past the seed range.
- Speed is the same as v7.

The name and number misses persist on E2B: d-meal-prep (screen casing), d-num-group-at-three-thirty (left in words) and
h-d-names-8 (Reese, not Rhys) fail on both E2B and E4B claude2 and pass on v7. They come from the data, not the model
size. That is what the claude3 contrastive pairs target (swap to the screen spelling against keep as said, and names
from the screen in edits).

E4B over E2B on the same data: d +5, h +1, s +2, the same e and l, and one fewer replay fallback, at about 1.7× the
latency.
