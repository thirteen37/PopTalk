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
