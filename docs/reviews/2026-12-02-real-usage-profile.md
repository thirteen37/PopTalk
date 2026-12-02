# Real use against the training data (#156)

`training/usage_profile.py` over the opt-in history (810 dictations, 66 edits; counts and word shapes only), against the
dictation rows of `training/out/{v7,e4b-clean-claude2}/data/train.jsonl`.

| | Real use | v7 rows | claude2 rows |
|---|---|---|---|
| Terminals running coding agents | 87% | ~30% (Ghostty, Terminal, iTerm2) | ~11% (Terminal) |
| Chat (Slack and similar) | 8% | small | ~27% (Slack, Messages, WhatsApp) |
| Notes, browser, Claude app | 5% | Notes, Docs, Notion, Mail | Mail, Notes, Linear |
| Transcript words, p10 / p50 / p90 | 3 / 8 / 20 | 5 / 10 / 21 | 8 / 15 / 26 |
| Swaps a word to a screen name the speaker didn't say | 3.5% of dictations | 15.7% of rows | 24.5% of rows |
| Takes only a screen word's casing | 5.1% | 5.0% | 11.2% |
| Spoken number words | 9.9% | | |
| Inserts a list | 0.5% | | |
| Names on screen, p50 / p90 | 15 / 26 | 7 / 13 | 7 / 19 |

Words the inserted text gains over the transcript (105 dictations gain any), by shape: 63 lowercase words, 26 proper
nouns that aren't first names (projects, products, tools), 12 code identifiers, 9 with digits, 13 capitalized common
words, 2 acronyms, **2 first names**.

- Real dictations are short instructions and replies typed into coding-agent terminals, with busy screens. People's
  names almost never change; when a word comes from the screen it is a project, product, tool or identifier.
- Both training sets dictate into chat and email far more than real use does, run longer, and swap to screen spellings
  5–7 times as often as real use. claude2's person-name swaps (Siobhan, Aoife, …) teach a case that real use has
  twice in 810 dictations.

## Next data round (claude4)

Claude-written dictation rows shaped like real use, replacing claude2's dictation rows (its edit and level rows stay):
terminal coding-agent screens for most rows, short transcripts, busy screens where nearly everything is kept as said,
screen-term swaps in under a tenth of rows and those mostly identifiers and product or project names, few person
names and none overused.

## Results on E2B (2026-12-02, back to back, one build each)

Cases passing all three runs; replay over 803 history dictations.

| | d | e | l | s | h | edit guard overrides | Replay raw fallbacks |
|---|---|---|---|---|---|---|---|
| v7 | 106 | 27 | 17 | 43 | 85 | 0 | 8 |
| E2B claude2 | 103 | 28 | 19 | 44 | 81 | 0 | 2 |
| E2B claude2, swaps balanced (`balance_swaps.py`) | 101 | 27 | 19 | 44 | 81 | 0 | 5 |
| E2B claude4 | 100 | 25 | 18 | 41 | 76 | 18 | 10 |

- Balancing claude2's swaps by filtering changes nothing that matters: the same name and number cases fail.
- claude4 is worse on every set and on the replay. It isn't a clean test of the real-use shape: it has 3,229 dictation
  rows against claude2's ~11,300, so it trained for 3,128 steps against 6,368, and 59% of its rows are edits. Its edit
  rows are claude2's, yet edits drop 3 cases with 18 guard overrides, which points at the short run and the mix rather
  than at the new rows.

## claude5: claude4's rows on filtered claude2, full length (2026-12-02, back to back)

`training/combine_claude5.py`: claude4's 3,229 real-use dictation rows plus claude2's rows without Irish names and without
screen-name swaps of a name swapped in more than 2 rows (identifiers and acronyms stay). 16,657 rows, swaps in 3.8% of
dictation rows, 6,664 steps, validation loss 0.081, probe cutoff -6.37 (fit 0.97/0.52).

| | d | e | l | s | h | edit guard overrides | Replay raw fallbacks |
|---|---|---|---|---|---|---|---|
| v7 | 106 | 27 | 17 | 43 | 85 | 0 | 8 |
| E2B claude2 | 103 | 28 | 19 | 44 | 81 | 0 | 2 |
| E2B claude5 | 102 | 26 | 19 | 42 | 79 | 18 | 5 |

- Size and run length were not what hurt claude4's edits: claude5 trains at full length on claude2's edit rows (less
  252 with Irish names) and again gets 18 guard overrides, on the same kind of case (replace or change a word inside a
  longer selected passage: 4 cases go 3/3 to 0/3). claude2 without the claude4 dictation rows has 0. The short
  imperative coding-agent dictations are the likely cause; not verified.
- Held-out name cases drop (h-d-names-5, -10, -11) as expected from removing most name swaps: the bench tests
  person-name swaps far more often than real use has them.
- Replay raw fallbacks 5: between claude2 (2) and v7 (8).

## claude6: claude5 plus 696 real-use edit rows (2026-12-03, back to back)

gen.py "claude6" section: Claude-written edit rows in the claude4 settings (85% terminals, busy screens, short spoken
instructions on a selected passage). 17,322 train rows, 6,928 steps, validation loss 0.071, probe cutoff -5.50
(fit 0.97/0.48).

| | d | e | l | s | h | edit guard overrides | Replay raw fallbacks |
|---|---|---|---|---|---|---|---|
| v7 | 106 | 27 | 17 | 43 | 85 | 0 | 8 |
| E2B claude2 | 103 | 28 | 19 | 44 | 81 | 0 | 2 |
| E2B claude6 | 100 | 23 | 18 | 44 | 80 | 21 | 5 |

Edits got worse, and the cause is now measured. On the failing cases (change a word, phrase or day inside a passage)
the model picks `correct` and emits `"text":""`, which the pipeline turns into "nothing". Run directly on claude2's
validation rows, the claude6 adapter gives the right text with a screen and an empty text without one. In the train
set, an empty-text target (the instruction names a word that isn't in the selection) occurs in 79 rows, all with a
blank screen; every real-use change row has a busy screen; no row has a busy screen and an empty target. The model
keys the empty reply on the blank screen. claude4 and claude5 show the same failure, with all-busy-screen dictation rows.

Next: writer rows for the two missing cells (instruction names a word not in the selection, on a busy screen, half
with the word on screen; real-use change rows with no screen text), then retrain.

## claude6 with the two missing cells filled (2026-12-03, back to back)

296 more writer rows: 139 where the instruction names a word that isn't in the selection, on a busy screen (41% with
the word on screen), and 157 real-use changes with no screen text. Train edit rows by screen × target: blank/empty 79,
blank/text 2,994, full/text 2,083, full/empty 133. 17,605 train rows, 7,040 steps, validation loss 0.047, probe cutoff
-7.86 (fit 0.97/0.51).

| | d | e | l | s | h | edit guard overrides | Replay raw fallbacks |
|---|---|---|---|---|---|---|---|
| v7 | 106 | 27 | 17 | 43 | 85 | 0 | 8 |
| E2B claude2 | 103 | 28 | 19 | 44 | 81 | 0 | 2 |
| E2B claude6, rebuilt | 103 | 28 | 18 | 43 | 80 | 3 | 6 |

- The blank-screen empty edits are gone: edits are back to 28/30 (the passage cases pass; e-replace-commas-edit fails,
  the 3 overrides).
- The real-use rows bring no gain over claude2: level with it on the bench within seed noise, and 6 raw fallbacks on
  the replay against its 2 (v7 8). v7 still leads on d and h.
