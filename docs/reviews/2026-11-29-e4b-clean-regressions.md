# E4B Clean: the six 3/3 → 0/3 regressions against v7 (#156)

Runs: v7 `2026-11-29-180*-…-v7-*`, E4B Clean with recasing `2026-11-29-182*-…-e4b-poptalk-clean-*`. Training data:
`training/out/e4b-clean/` in worktree `agent-aa675f3d07f43c8e4`.

## What the six have in common

- **All six come from the model.** In every case the gate output matches the `-model` output (repairs and rejects
  off) character for character. It also matches the earlier run with recasing off (1809xx–1817xx), and every case
  gives the same output in all 3 runs. No guard, repair, recase or prepass step caused any of them, and no guard
  caught any of them either.
- **The training data isn't what changed.** The dictation rows and the correct/edit rows in e4b-clean are the same as
  v7's. Diffing `{id, target}` between `out/v7/items.jsonl` and `out/e4b-clean/items.jsonl` turns up only the
  teacher categories: e-tone, e-translate, e-rephrase and d-teach-runon. None of those touches these six behaviours.
  The LoRA recipe is v7's too. What differs is the base model. E4B brings stronger defaults from standard written
  English: it puts commas inside quotes, fixes homophones, trims redundant words, treats "should be" as a name fix,
  and carries out an instruction even when its target isn't there. The data either covers these behaviours thinly
  or not at all, so it doesn't override them. E2B copies its input more literally, so the same gaps don't show up in
  v7.

| Case | Checks | v7 (gate = model) | E4B Clean (gate = model) | Cause | Data |
|---|---|---|---|---|---|
| d-fmt-quote-unquote | prepass `“…”,` kept, "unquote" gone | `said, “replace this with”, and` | `said, “replace this with,” and` | model: US comma-inside-quote | 0 rows with `”,` or `,”` in targets; case arguably strict |
| d-fmt-new-paragraph-noun | "new paragraph" as plain words, no break, words kept | `Start a new paragraph in the doc for the risks section.` | `Start a new paragraph in the risks section.` | model: drops "the doc for" (rewording) | 0 rows where "new paragraph/line" is a literal phrase (48 rows, all commands) |
| d-lookalike-keep-quilter | common word "quilter" not swapped for screen's "Quiltr" | `quilter` | `Quiltr` | model: near-coin-flip on a lookalike | no deliberate keep-the-common-word rows; d-names-text alone has ~287 swap-toward-screen vs ~15 incidental keeps |
| l-clean-homophone | Clean keeps "weather" (no word fixes) | `find out weather the copier` | `find out whether the copier` | model: fixes the homophone | ~17 homophone-keep rows (who's car, better then), none for weather/whether |
| e-should-be-number-in-passage | "Eight should be nine." swaps one word, rest unchanged | `closes at nine` | `closes at Nine` | model: capitalizes Y | all 63 "should be" rows are spelled-name fixes with a capitalized Y; 0 in-passage word swaps |
| e-change-word-not-in-selection | "Change Friday to Saturday." where there is no Friday: leave it alone or return empty | selection unchanged | the selection, then a second copy that adds "on Saturday" | model: makes something up to satisfy the instruction | 0 "change X to Y" rows, and 0 rows where X is missing |

## Per case

**d-fmt-quote-unquote.** The transcript is "…I said, quote, replace this with, unquote, and it was just put
verbatim." The prepass (`SpokenFormatting`) turns it into `“replace this with”, and`. E4B moves the comma inside the
closing quote, which is the usual American style, so the only thing that fails is the mustContain `“replace this
with”`. The meaning is the same and "unquote" is gone. The prompt says "keep the transcript's quotes … as given", so
E4B is technically wrong, but it's a style choice. No training target puts a comma right after a closing quote, in
either order: the d-keep-marks quote rows never have a comma after "unquote". **The case is borderline strict.**
Either accept `“replace this with,”` as well, or add rows that keep `”,` as given.

**d-fmt-new-paragraph-noun.** "start a new paragraph in the doc for the risks section" comes out as "Start a new
paragraph in the risks section." E4B dropped "the doc for", which breaks the keep-verbatim rule. It's the same kind
of mistake as the replay's dropsContent, not a formatting one. The 48 "new paragraph" rows in the training set all
use it as a command, so none of them teach the phrase as ordinary words. That gap doesn't explain the dropped words,
though: the drop comes from E4B's habit of tightening redundant phrasing. **The case is fair.** The cause is the
model, plus missing rows where the phrase is literal.

**d-lookalike-keep-quilter.** In "my aunt is a quilter…", with the deploy bot's "Quiltr" on screen four times, E4B
writes "Quiltr". Both adapters score 15/16 on the 16 d-lookalike cases: v7 misses keep-cinder, E4B misses
keep-quilter. So this is a swap between two hard cases, not a lost skill. Few rows teach keeping a common word when
the screen shows a lookalike, and the swap-toward-the-screen rows outnumber them roughly 10 to 1. **The case is fair,
but it hangs on a single word.** Count it as noise unless other lookalike cases fail too.

**l-clean-homophone.** At Clean, "find out weather the copier…" has to keep "weather". That is the user's
keep-verbatim rule: Clean doesn't fix grammar or words, and the prompt fixes misheard words only toward terms on
screen or in the vocabulary. E4B writes "whether". The data is thin here: about 17 dictation rows keep a homophone as
heard ("who's car", "better then"), and none involve weather/whether. The training set has 80 "whether" and 20
"weather" in dictation transcripts, all used correctly. **The case is fair.** The cause is the model's prior plus too
few homophone-keep rows.

**e-should-be-number-in-passage.** For "Eight should be nine." E4B returns the passage with only the one word
changed, but writes it as "Nine". Every "should be" edit row in the data, 63 in all (e-correct-spelled and
e-spelled-misheard), corrects a spelled name ("Should be IrisWare, capital I R I S…") whose new value is
capitalized. No row swaps a lowercase common word inside a passage. E4B seems to have learned "should be Y" as "Y is
a name". **The data is the likely cause, and the case is fair.** The v10 e-change-word family covers this ("X should
be Y", with y_written in the selection's style), and v10 E2B passes this case 3/3.

**e-change-word-not-in-selection.** For "Change Friday to Saturday." on "The bus leaves the station at half past
seven. Seats are first come, first served." E4B returns the selection followed by a second copy with "on Saturday"
added. The action is `edit`, and once `replace`. No row in e4b-clean says "change X to Y" at all, and none has an X
that's missing from the selection. **The data is the likely cause, and the case is fair.** One more thing: no guard
caught output that contains the whole selection twice. A guard that rejects a reply which is the selection plus an
added copy would be a cheap fix. That's a separate issue from the adapter.

## For e4b-clean-claude

Its `teach.jsonl` (18,941 rows written by Claude) fills some of these gaps:

- Homophone-keep: 2 rows keep "weather or not" / "weather you need", and none change it.
- Quote then comma: 3 targets have `”,` and 2 have `,”`. Claude isn't consistent about this, so the data won't
  settle it.

It still lacks:

- Rows where "new paragraph" / "new line" is a literal phrase (0).
- In-passage "change X to Y" / "X should be Y" rows (3 matches in all, none of them that family).
- Absent-X rows, where the instruction names something that isn't in the selection.

v10's e-change-word, e-change-misheard and e-change-whole families (721 items in `out/v10/items.jsonl`) aren't in it.

Before training it, consider:

1. Fold in v10's e-change-* rows.
2. Add a small absent-X family ("change X to Y" where X isn't in the selection, and the target is the selection
   unchanged).
3. Add a few dozen literal "new paragraph" / "new line" rows and homophone-keep rows at Clean.
4. Decide the `”,` convention and either loosen d-fmt-quote-unquote or teach it.

Any of these changes the mix. Each needs its own back-to-back bench against v7 and e4b-clean.
