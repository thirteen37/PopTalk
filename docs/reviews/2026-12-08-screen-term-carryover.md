# Screen terms carried over from earlier presses: no gain, not built (#179)

Proposal 2 of the Cotypist research (#174, `docs/research/2026-12-08-cotypist-context.md` section 5) asked whether the
screen terms of earlier presses would have caught the words the owner later corrected. Measured on the opt-in history,
offline, no model calls. All figures are counts and rates; no history text or bundle ID was written outside the
history folder.

**Recommendation: close #179 and don't build the carry-over. It adds no corrected word on redictations or typed
corrections, one voice-corrected word at 60 minutes across all apps, and it multiplies the terms that could swap a
correctly heard word by 1.7 to 6.7.**

## Method

`training/carryover.py`, run outside the sandbox (the spell checker behind `isCommonWord` is blocked inside it):

    swift build -c release --product PoptalkBench
    python3 training/carryover.py --bench .build/release/PoptalkBench

- **History:** this Mac's `history.jsonl` and the synced files, as `error_profile.py` (#164) reads them: 1,067 requests,
  946 dictations; 1,035 requests kept a screen block in their prompt.
- **Corrected words** (`error_profile.py`'s definitions, function words left out):
  - redictation: second-take words absent from the first take;
  - typed correction: the user's words absent from the transcript;
  - voice correction: an edit labelled Corrected on the dictation, its words absent from the selection.
- **Screen terms:** the new `PoptalkBench --screen-terms` runs `Pipeline.boostTerms(saved: [])` over the screen stored in
  each prompt: OCR and field text split back as `scripts/replay.zsh` does, the window title as the title. That is
  today's extraction, including the dictionary-word filter (#142). The cursor isn't stored, so it is taken as the end;
  that only changes which terms survive the 60-term cap. A press has 18 terms at the median, 32 at p90.
- **A hit:** the corrected word is a whole term ("kestrel" for `Kestrel`, "fluidaudio" for `FluidAudio`) or a
  non-dictionary word of a phrase term. "Screen text" columns check any word on the screen instead, the #164
  definition.
- **Carry-over:** the union of the terms of every press, dictation or edit, in the same app (or in any app) in the
  5, 15 or 60 minutes before this one, together with the press's own terms.
- **Cost**, on the 769 dictations with no trouble signal and a stored screen:
  - terms the carry-over adds beyond the press's own and its recorded boost list;
  - **could swap:** an added term `applyBoosts` would let replace words of the raw transcript if the CTC rescorer
    proposed it over a span of 1 to 3 words, and the inserted text doesn't contain it. This is an upper bound with no
    acoustics: the press's own terms score 0.20 per dictation on it, while #164 counted 19 real screen-term swaps in
    631 replayed dictations. Read it as relative exposure, not as a swap rate;
  - **recase:** an added term that changes `recaseTerms` of the transcript, and how many of those the inserted text
    doesn't spell that way.

## Where the corrected words appear

| Corrected words | n | Dictionary words | Press: screen text | Press: terms | Same app 5 / 15 / 60 min: terms | Any app 5 / 15 / 60 min: terms |
|---|---|---|---|---|---|---|
| Redictation | 44 | 32 | 9 (20%) | 1 (2%) | 1 / 1 / 1 | 1 / 1 / 1 |
| Redictation, current config | 34 | 24 | 6 (18%) | 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Typed correction | 30 | 22 | 28 (93%) | 0 | 0 / 0 / 0 | 0 / 0 / 0 |
| Voice correction | 19 | 13 | 9 (47%) | 4 (21%) | 4 / 4 / 4 | 4 / 4 / 5 |
| All | 93 | 67 | 46 (49%) | 5 (5%) | 5 / 5 / 5 | 5 / 5 / 6 |
| All, not dictionary words | 26 | 0 | 12 (46%) | 4 (15%) | 4 / 4 / 4 | 4 / 4 / 5 |

- The #164 figure reproduces: 4 of 29 then, **9 of 44** redictation words now (6 of 34 on the current config), on
  screen at the press as text.
- **The carry-over ceiling equals the press-time one.** Over every window and either scope it adds one hit: one
  voice-corrected word, from another app within 60 minutes. On redictations and typed corrections it adds none.
- Earlier screens do hold more of the corrected words as text (redictation 20% at the press, 41% with the same app's
  last hour), but 67 of 93 corrected words are dictionary words. #130 and #142 keep those out of the boost list on
  purpose, because boosted they swapped correctly heard words. A carry-over of terms can't reach them, and a carry-over
  of text would bring back the swaps #142 removed.
- Typed corrections are all from older configs, and 28 of 30 of their words were already on the press's screen, mostly
  the field being typed in.
- The "recorded boost" lists in history (the terms the app used then) hit 26 of 93, mostly typed corrections: those
  presses predate #142, when screen terms still included dictionary words.

## The cost

| Terms boosted | Added terms p50 / p90 (mean) | Dictations where a term could swap a word | Could-swap terms per dictation | Recase changes (not in inserted text) |
|---|---|---|---|---|
| Press terms only (today) | 18 / 31 (18.4) | 132 (17%) | 0.20 | |
| + same app, 5 min | 12 / 43 (16.7) | +79 (10%) | +0.14 | 0 (0) |
| + same app, 15 min | 31 / 87 (37.6) | +150 (20%) | +0.30 | 2 (1) |
| + same app, 60 min | 75 / 211 (93.4) | +257 (33%) | +0.73 | 4 (3) |
| + any app, 5 min | 17 / 57 (22.9) | +103 (13%) | +0.20 | 1 (1) |
| + any app, 15 min | 43 / 116 (53.2) | +211 (27%) | +0.48 | 3 (2) |
| + any app, 60 min | 112 / 281 (134.0) | +335 (44%) | +1.14 | 9 (7) |

Table rows for the carry-over count only the added terms (n = 769 untroubled dictations each). The 10–15 minute TTL
the research proposed (same app, 15 min) would add 31 terms at the median and 87 at p90 to a press that has 18, and
raise the could-swap exposure from 0.20 to 0.50 per dictation, for no corrected word gained. Recasing is a small
cost at any window (at most 1% of dictations).

## Decision

The rule in #179: build the in-memory carry-over only if its ceiling is clearly above the press-time one. It is not:
5 of 93 at the press, 5 to 6 of 93 with any carry-over, and 1 of 44 on redictations either way. Not built; #179 closes.

Aside, not acted on: 12 of 26 non-dictionary corrected words were on screen at the press, but only 4 were extracted
as terms. Lowercase non-dictionary words aren't terms to `TermExtractor`. That gap is at the press, not across
presses, and it is 8 words over the whole history.

## Caveats

- Small samples: 44 redictation words, 26 non-dictionary words. The result is a ceiling: whether the boost would then
  have heard the word is not measured, so the real gain can only be lower.
- The bench can't measure this: bench cases are single presses with no earlier ones. The cost was measured on history
  dictations instead.
- 32 requests kept no screen block in their prompt (short dictations after #116, or screen context off). They have no
  terms here, as a press or as an earlier press; the recorded-boost column includes them.
- "Could swap" ignores acoustics, so it overstates swaps in absolute terms for both today and the carry-over.
