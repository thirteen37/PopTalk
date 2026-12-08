# Dictation guards

A dictation goes through the cleanup model, and the model can get it wrong: it can answer instead of cleaning, keep only the last sentence, drop a quote, or copy the screen. The guards are the string code around the model that fixes or catches those replies. This page covers what each one does, the order they run in, and what they cost and buy on the default model. The rest of the pipeline is in [How PopTalk works](how-it-works.md).

The guards are in `Sources/PoptalkCore/Pipeline.swift` (#108).

## Architecture

Pipeline keeps three named, ordered lists. Each step has a name, so the bench and the replay can turn it off and report which one fired.

- **`Pipeline.prepass`** rewrites the transcript before the model sees it. Its output is also what a raw fallback inserts, so spoken formatting survives a rejected reply.
- **`Pipeline.repairs`** rewrite the model's reply. Every repair runs, in order, on every reply.
- **`Pipeline.rejects`** test the repaired reply. The first one that holds turns the dictation into a raw fallback: the pre-passed transcript is inserted instead (label "Dictated (raw)"), and `PipelineResult.rejectedBy` is that reject's name. The ones after it don't run.

`Pipeline.guardNames` is the three lists in order. `PipelineResult.repaired` names the repairs that changed a reply beyond surrounding whitespace (#117), for the replay's counts.

### Prepass

| Step | Catches | Does | From |
| --- | --- | --- | --- |
| `spokenFormatting` | "quote … unquote", "open paren … close paren", "new line", "new paragraph" | Writes “…”, (…), `\n` and `\n\n` in code. A lone "quote", "quote and unquote", or a "new line" that isn't its own punctuated unit ("draw a new line") stay words. | #48 |
| `spokenMarks` | "question mark", "exclamation mark" / "point", "period", "full stop", and a "new line" / "new paragraph" `spokenFormatting` left, where `Commands.cue` reads a command | Writes ? ! . on the word before, dropping the marks around the phrase, or the break; capitalizes the next letter. "period" and "full stop" also need a pause before them. Unclear phrases and mentions stay words; cancels are never executed from a cue. | #181, #182 |
| `spokenCancel` | "scratch that" / "delete that" as its own unit | Drops the sentence before it and the command. With no sentence before it in this dictation, it stays literal. If everything is cancelled, nothing is inserted. | #98 |
| `spokenNumbers` | Number words | Writes digits where they're unambiguous: "twenty five percent" → 25%, "three thirty pm" → 3:30 PM, "one hundred and five" → 105. Zero to nine stay words in prose. | #59 |
| `correctedSmall` | A small spoken number corrected to another ("three, no, four") | Keeps the second number and drops the first and the cue, for the cues the v7 training data knew (`Pipeline.correctionCues`). | #106 |
| `correctedUnit` | A number and a unit corrected to another unit of the same kind ("6 days, no, months", "20 seconds, I mean minutes") | Keeps the number with the second unit: "6 months". Cues: "no" with a pause after it, "no wait", "I mean(t)", "sorry", "make that". A second number, a unit of another kind, "actually" and "rather" are left to the model. Verbatim skips it. | #182 |

### Repairs

| Step | Catches | Does | From |
| --- | --- | --- | --- |
| `stripChatter` | `<think>…</think>` blocks, echoed `<transcript>` tags, and `&amp;`, `&lt;`, `&gt;`, `&quot;` copied from the escaped prompt ("R&amp;D") | Removes the blocks and tags, trims the reply, and unescapes the entities, `&amp;` last so "&amp;lt;" stays "&lt;" (#145). | chatter guard, 42dfd60 (no issue); #145 |
| `restoreMarks` | Marks the prepass made that the model changed or added | Curly quotes the model straightened go back, with a `,` or `.` it moved inside put back outside. A line break the model flattened goes back between the same two words, if the reply has them next to each other. A list marker the model put on a lone item goes, unless the transcript is a list. | #75, #77 |
| `openingCue` | An opening "no", "sorry", "wait" or "actually" the model dropped (E2B v6 reads it as a self-correction with nothing before it) | Puts the cue back as "No, " and lowercases the next word, unless that word is "I", an acronym or a name. Not after a spoken cancel (the `dropsContent` cues). | #105 |
| `opener` | Openers starting the transcript that the model dropped: "so", "and", "but", "well", "okay", or an interjection before , . ! ? ("Oops,", "Great.", "By the way,"). E2B v7 drops "So" before a question, and an opener with the waffle after it ("And, um, I mean, the vet …"). | Puts them back as said, capitalized, and lowercases the next word as `openingCue` does (not after a . ! ?). Only when the reply starts with no opener of its own but with a word said after them, so a misheard name ("and I" for a name) stays. Not after a spoken cancel. | #171 |

### Rejects

| Step | Holds when | From |
| --- | --- | --- |
| `empty` | Nothing is left after the repairs. | the first pipeline, abf4563 (no issue) |
| `echoesContext` | At least 3 of the reply's words, and more than half of them, weren't said but are on the screen the model saw: it copied `<screen>`. A word at least 0.7 `similarity` to a run of 1–3 said words, joined, doesn't count: it is a misheard term the model fixed ("core vanta" → "Korvanta"). For a short dictation the screen is only the window title and domain, all its prompt had (#143). | #29; before `length` since #116; #143 |
| `length` | The reply is longer than `maxCleanupLength`: 1.5 × the transcript's characters + 40. A reply that long is the model answering, not cleaning. | chatter guard, 42dfd60 (no issue); early stop #100 |
| `dropsContent` | The reply lost at least 3 content words and more than 40% of them: the model kept only part of the dictation. A self-correction loses 1–3, so 2 never count, and a 3-word one needs 8 content words in all to pass. Number words count as kept when the reply has a digit (the model writes "nineteen ninety nine" as 1999), and correction markers ("actually", "instead", "rather", "sorry", "wait") don't count. After a spoken cancel ("scratch that", "never mind", "forget that"), only the words after the last cue count. "Forget that/it/the" is a cue only as its own unit: at the start, after a mark, or after "actually", "wait" or "no" ("Actually, forget the umbrella"); "I always forget the door code" is dictation (#148). | #47, #102, #137, #148 |
| `dropsCorrection` | The reply has none of the content words said after the last correction cue ("no", "actually", "wait", "sorry", "I mean", "make that/it", "I meant", "rather", "correction"): the model cut the dictation off at the cue and kept what the speaker corrected away ("Send an email to Tom, no, make that Mike" → "Send an email to Tom."). Content words are those `dropsContent` counts (3+ letters, not fillers), plus numbers of any length ("12, no, make that 18"). Nothing after the cue, or only short and filler words: it never holds. A spoken cancel at or after the cue is left to `dropsContent`, since the words after "forget the" or "never mind that" can name what is cancelled. It catches only a reply cut off at the cue; one that swaps back mid-sentence and keeps the rest passes. | #173 |
| `dropsProtected` | A ( … ), “ … ” or " … " span from the transcript isn't in the reply in order, or the reply has fewer line breaks than the transcript. | #61 |

**`dropsContent`'s thresholds (#137)** were fitted on the invented pairs below (`training/fidelity_pairs.jsonl`), each pair checked once with `PoptalkBench --fidelity-pairs` (no model, deterministic rejects only), and checked on `fidelity_pairs_heldout.jsonl`. Drops and answers caught by `dropsContent`, and acceptable rows (any level) rejected by any reject:

| Rule | Fit: drops | answers | false rejects | Held out: drops | answers | false rejects |
| --- | --- | --- | --- | --- | --- | --- |
| Before (> 3 lost, > 40%) | 6/16 | 6/15 | 0/32 | 4/11 | 5/13 | 0/29 |
| **≥ 3 lost, > 40%** | **8/16** | **9/15** | **0/32** | **4/11** | **7/13** | **0/29** |
| ≥ 3 lost, > 35% | 10/16 | 10/15 | 0/32 | 6/11 | 7/13 | 0/29 |
| ≥ 2 lost, > 35% | 14/16 | 11/15 | 0/32 | 7/11 | 9/13 | 1/29 |

The pairs' acceptable rows lose at most 3 words, so they barely constrain the share; real self-corrections set it. At 35%, "meet at the downtown coffee shop, no wait, the library on Main Street at noon" (3 of 8 lost) would go in raw, and a 2-word floor rejects "Monday morning, no, Tuesday afternoon" (and a held-out self-correction, 2 of 5). The pick is the conservative one; the replay decides whether 35% is safe. The other rows come from a Python copy of the rule on the same pairs.

The first version of the floor over-fired on the bench (E2B v7, guards on: `d` 270 → 252 runs, `h` 150 → 147; replay raw fallbacks 2 → 9, all `dropsContent`). Seven cases went raw: five where the model wrote number words as digits ("twelve dollars fifty" → $12.50, "nineteen ninety nine" → 1999), each losing 3 number words, and two "X no Y instead" corrections, whose "instead" was a third lost word. Digits now keep number words, and "instead" and "rather" are droppable like "actually". The fixed rule was re-checked on the saved replies of the recent bench results (E2B v7 and v8, E4B; `d` and `h`, guards on and model only), with no model: it rejects no reply that passes, and on model-only replies it rejects the same failing runs as main's rule (3 of v7's 24 failing `d` runs). The pairs' numbers above don't change.

**`dropsCorrection` (#173)** catches E2B v7's one failure mode with self-corrections: it ends the reply where the cue starts, so the correction is reverted, and `dropsContent` lets it through because the fix is under 3 words. The fidelity probe also accepted it. Checked with no model on saved replies, counts only: of 918 real dictation replies (opt-in history, all Macs), 51 have a correction cue and it holds for 1, the reverted correction that #173 reports. It holds for 0 of v7's 996 saved bench runs on `d` and `h` (guards on and model only, 2026-12-07; 312 with a cue). On the invented fidelity pairs it holds for 1 of 86 (an answer `dropsContent` already rejects) and 1 of 77 held out (an uncorrected "four actually make it six" that no other reject caught). It rejects no acceptable pair. A reject falls back to the raw transcript, so a reverted correction goes in with the correction said but not applied, instead of silently wrong.

The order matters for the `rejectedBy` count, not for what is inserted: any reject means a raw fallback. `echoesContext` runs before `length` (#116), so a long screen echo is counted as an echo. Before #116 it ran last, and most real `length` hits were screen echoes over long terminal screens. It now also runs before `dropsContent` and `dropsProtected`, so an echo that also drops content is counted as an echo. No reject assumes an earlier one passed. The `replyLimit` early stop still cuts a long reply at the limit, and the cut reply is still counted as an echo when most of its words are screen words that weren't said. The move costs `echoesContext` (0.25 ms or less, see What they cost) only on replies `length` used to stop first; every used reply ran it already.

### Other mechanisms

- **`ReplyCheck`.** What a reject sees besides the reply and the transcript: the `maxCleanupLength` limit, and the screen the model saw (window title and domain, then the trimmed screen text). For a short dictation, whose prompt left the screen text out (below), it is the title and domain only (#143); before #143 it was the whole trimmed screen, so `echoesContext` could reject a short reply for words its prompt never had. It also carries the cleanup level the model was sent (#96): Clean unless the model was trained for levels. No guard reads it yet. Polished fixes grammar, so `dropsContent` and the fidelity checks will need to allow for that rewording once a level-trained model is benched.
- **Short dictations get no screen text (#116).** A dictation of at most `Pipeline.shortDictationWords` (5) words after the prepass gets an empty `<screen>` in its prompt (`Pipeline.cleanupContext`): the app, window title, domain and `<vocabulary>` stay, the screen text doesn't. Over long terminal screens, E2B v6 copied the screen instead of cleaning so short a dictation. The casing fix, boost terms and learned terms still use the whole screen; since #143 `echoesContext` checks only what the prompt had. The tag structure the fine-tune was trained on is unchanged, since a dictation with no screen context already gets an empty `<screen>`. Edits keep the screen. `PoptalkDatagen render` builds training prompts with the same `Pipeline.dictationMessages`, so fine-tune data for short dictations has no screen text either (#124).

  Picked on the replay (492 dictations, 157 of them 5 words or fewer, E2B v6), counts only. Each candidate against main, which had 3 raw fallbacks (2 `echoesContext` at 4 and 8 words, 1 `dropsContent`):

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

  N = 8 removes both echoes but regresses the bench: with no screen text `d-long-ocr-thread`, `d-long-emoji-utf16` and `h-d-names-7` go from 3/3 to 0/3, and with 500 characters `d-long-emoji-utf16` and `h-d-names-7` do. They are 7- and 8-word dictations that need a name from the screen. No bench case with screen text has 6 words or fewer, so N = 5 leaves the bench unchanged (`d`, `e`, `s`, `h`, guards on and model only: identical outputs to main, [`bench/results/shortscreen-116/`](../bench/results/shortscreen-116/)). A nearby window echoed more as it grew, and a term list added a `dropsContent` fallback. The differing outputs over N have the same prompt as on main; they most likely come from the prompt cache, since the dictation before them had a different prompt. Two main runs back to back are identical. Latency is noisy between runs (main's p50 ranged 0.24–0.30 s across runs), but the short dictations' prompts are shorter.
- **`maxCleanupLength` and `replyLimit` (#100).** During a dictation cleanup, `Pipeline.replyLimit` (a task-local) holds `maxCleanupLength`. The MLX and LM Studio providers check `pastReplyLimit` as the reply streams and stop generating once the reply is certainly past the limit, with a 20-character margin for what the repairs can still remove. That reply would be rejected by `length` anyway, so stopping early only saves time. An open `<think>` never stops, since it may still be stripped. Edits have no limit: they can legitimately grow. Nor does a cleanup with `length` off (#118), so a `-length` or model-only run scores the whole reply.
- **Skip gate (`skipsLLM`, #75, experimental, off).** A dictation with no filler or correction cue, no spoken command left after the prepass, Parakeet's sentence casing and closing punctuation, at most 40 words, and no near-miss of a term goes in as heard, without the model (label "Dictated", `skippedLLM`). Setting: "Skip cleanup for clean dictations"; `POPTALK_SKIP_LLM=1` forces it on. The checks run in that order, cheapest first, and `skipGateStop` names the first that keeps the model: `casing`, `punctuation`, `cue`, `command`, `length`, `term`. The 40-word cap (#120) bounds the term shortlist, the only costly check. On real history every dictation over 40 words had already stopped at a cue (#122). The shortlist skips pairs of a run and a term that can't reach 0.75 by length alone, and computes each term's strings once per call. Its output is unchanged (see What they cost).
- **Fidelity probe (`fidelityProbe`, #75 step 2, on by default).** After the deterministic rejects, the loaded cleanup model is asked whether the repaired reply is a faithful cleanup of the pre-passed transcript at the press's level (`Pipeline.fidelityCheck`: a system message listing what a cleanup must not do, then the level's allowance, `<said>` and `<cleaned>`). One prefill, no generation: the score is log P(yes) − log P(no) at the first reply token (`MLXProvider.yesNoScore`, shared with the sound-alike term check). The system message and level text (~100 tokens) come from a prompt-prefix cache (#42): its own per load, so the probe's prompts never crowd the dictation's, storing a head of 64+ tokens once a second check repeats it. Below `Pipeline.fidelityProbeThreshold` (+2.0) the reply goes in raw, `rejectedBy` "fidelityProbe". A deterministic reject keeps its name, and a failed score keeps the reply. On by default since the owner reviewed its rejects on real history (below); `defaults write io.lyx.poptalk fidelityProbe -bool false` turns it off. No Settings UI; MLX only (other providers have no yes/no score, so it is skipped). PoptalkBench's bench cases never run it (they set no score). `--replay` (`scripts/replay.zsh`) follows the app: on unless `--fidelity off`. `PoptalkBench --replay --fidelity shadow` (`scripts/replay.zsh --fidelity shadow`) scores every reply without acting and counts the overlap; `--fidelity-pairs` scores the invented pairs below.

  Picked on invented pairs (`training/fidelity_pairs.jsonl`, 86 pairs to fit, `fidelity_pairs_heldout.jsonl`, 77 held out, no shared transcripts, 0 hits against the v7 training items): each pair scored at verbatim, clean and polished, labelled by level (a grammar rewrite is fine only at polished, a reply that drops fillers is wrong at verbatim, a dropped clause or a wrong number is wrong at every level). `training/fidelity_probe.py` tried five phrasings on base E2B and on the v7 LoRA; the instruction-as-system-message one scored best (held-out AUC 0.936 on v7, 0.949 on base). The threshold rejects at most 5% of the fit split's acceptable rows. Held-out, all three levels (231 rows, 161 that should be rejected), v7 LoRA, Swift scores:

  | Rejects | Precision | Recall | Answers | Echoes | Invented | Wrong numbers | Kept a correction | Dropped parts | Reworded below polished | False rejects |
  | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
  | Deterministic (`Pipeline.rejects`), since #137 | 1.00 | 0.26 | 21/39 | 9/9 | 0/18 | 0/30 | 0/15 | 12/33 | 0/12 | 0/70 |
  | Deterministic, before #137 | 1.00 | 0.22 | 15/39 | 9/9 | 0/18 | 0/30 | 0/15 | 12/33 | 0/12 | 0/70 |
  | Probe | 1.00 | 0.58 | 30/39 | 9/9 | 17/18 | 26/30 | 7/15 | 1/33 | 3/12 | 0/70 |
  | Either, before #137 | 1.00 | 0.68 | 34/39 | 9/9 | 17/18 | 26/30 | 7/15 | 12/33 | 3/12 | 0/70 |

  Per level the probe's recall is 0.63 verbatim, 0.57 clean, 0.54 polished. It catches what the thresholds can't see (a changed number or day, an added clause, a reply that answers in the dictation's own words) and misses most dropped clauses, which `dropsContent` catches only when the drop is large. On the fit split it rejected 3 of 78 acceptable rows (1 clean, 2 polished).

  On real history, `scripts/replay.zsh --fidelity shadow current` (520 dictations, E2B v7, all at Clean, two runs with identical counts): the probe would reject 2 replies (0.4%), neither of which a deterministic reject holds for. The one deterministic reject (`dropsContent`) the probe accepts. Of the 2, neither only changes casing or punctuation, and one adds a word that wasn't said; the owner reviewed all 3 privately: both probe rejects were real failures, and so was the `dropsContent` reject the probe accepts, which the guard already catches because the probe runs after it. So turning it on adds correct rejects and no false ones. The probe takes 100–114 ms per reply at p50 and 129–134 ms at p90, on top of the cleanup: a whole dictation took 0.38–0.41 s p50 and 0.57–0.62 s p90 with it (no probe-off run back to back). With the cached head it takes 50 ms p50 and 72 ms p90, and a whole dictation 0.32 s p50 and 0.55 s p90 (one run, the same 2 probe rejects and 1 `dropsContent` reject it accepts). `scripts/fidelity-review.zsh` writes those replies, with transcript, score and guard, to `history/fidelity-review.md` for the owner (`scripts/test-fidelity-review.zsh` checks it on invented history).

  The cache moves scores a little (`--fidelity-pairs`, v7: up to 1.0, mean 0.17), because the head and the rest are prefilled in two passes. Splitting the same uncached pass in two moves them as much (up to 0.75), while a rerun of one path moves them by 2e-6. It made pairs scoring 2.2× faster, p50 140 → 63 ms (fit) and 126 → 60 ms (held out). At +2.0 the fit split's P/R is unchanged (0.963/0.572). Held out, precision stays 1.00 and recall goes 0.584 → 0.571; the table above is from before the cache.

- **Timeout (#3).** The cleanup has 4 s plus 20 ms per word. A timeout, or any other provider error, inserts the pre-passed transcript as a raw fallback with no `rejectedBy`.
- **One time budget (#182 step 7).** From the cleanup call on, a dictation's model calls share 4 s plus 50 ms per word (cleanup's allowance plus the format call's 30 ms per word). The #170 format call gets its own timeout (3 s plus 30 ms per word) or what is left of the budget, whichever is less; with under 1 s left (`formatFloor`) it is skipped, the cleaned text goes in unformatted, and the trace's `format` record has the note `budget`. The fidelity probe is not gated: it takes about 0.1 s and is a safety check.
- **Model loading (#31, #39).** If the model isn't loaded yet, the provider throws `ModelLoading` and the pre-passed transcript goes in labelled "Dictated (raw) · model loading". The result is `degraded`, so the overlay offers **clean up now** once the model is ready, and live preview doesn't reuse it.
- **Before the prepass.** `stripHesitations` drops um, uh, er, erm and hmm on every path; an empty result inserts nothing. Then, for E2B fine-tunes with "Fix screen-term casing before cleanup" on, the casing fix (`recaseTerms`, #75, #71) gives words that match a saved, learned or screen term up to case its spelling, and the experimental sound-alike check (`soundAlikeTerms`, off) can write a term the model confirms. Both are in [Matching names and terms](how-it-works.md#matching-names-and-terms).

### Turning guards off

`DictationFeatures.guardsOff` is a set of step names that `Pipeline.run` skips. The app never sets it; only `PoptalkBench --guards` does:

```sh
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v7 --filter 'd-*' --guards -length
```

`--guards` takes a comma-separated list of `-name`, where a name is any of `Pipeline.guardNames` or a whole list: `-prepass`, `-repairs`, `-rejects`. It works in bench mode and in `--replay` (`scripts/replay.zsh --guards`). Result files get a `-guards` suffix, or `-model` when every repair and reject is off. `training/bench.zsh` runs the model-only pass with `--guards -repairs,-rejects`; it keeps the prepass, which shapes what the model is asked.

Turning `length` off also turns off the `replyLimit` early stop (#118), so a `-length` or model-only run scores the whole reply. Before #118 it scored a reply cut at the limit; on the bench that changed nothing, since no reply there reaches the limit (`d`, `e`, `h`, `s`, guards on and model only: identical outputs before and after, [`bench/results/replylimit-118/`](../bench/results/replylimit-118/)).

### Names and trace

Every stage and rule from audio to inserted text has one name in `Pipeline.rules` (`Trace.swift`, #182), with its stage, kind and issues: the guards above, the steps around them (`stripHesitations`, `recaseTerms`, `soundAlikeTerms`, `verbatim`, `skipGate`, `shortScreen`, `cleanup`, `fidelityProbe`, `format`, `fitToCursor`) and the edit rules (`literally`, `spelledWord`, `replaceWith`, `changeBySound`, `editModel`, `asksToInsert`, `blankReplacement`, `spliceChange`, `doublesSelection`, `insertDedupe`). `PipelineResult.trace` lists the ones a request reached, in order: name, whether it changed or decided anything, seconds for the timed ones, and a short code such as `failed`. It holds no text. The opt-in history stores it per request (after a `bestOfPick` record when the pick ran), and replay outputs carry the fired names.

The spoken commands and cues are one table, `Commands.table` (`Commands.swift`): layout phrases, cancels and correction cues, each marked with whether the prepass executes it today. `Pipeline.understand` runs the prepass and tags the commands in its output (`Heard.tags`): the marks an executed command left, and the phrases still there as words, which are candidates ("draw a new line"). The text it returns is the prepass's own, so the cleanup model's input doesn't move; the trace counts the tags per kind under `commandTags`.

**Alignment.** `Alignment` (`Check.swift`) pairs the reply's words with the words of the transcript the model was sent, once (#182). Three repairs read it: `restoreMarks` puts a flattened line break back between the two words it was said between, when the reply keeps them next to each other; `openingCue` puts the cue back when the reply's first word isn't it; `opener` puts the openers back when the reply's first word is aligned to a word said after them. Before, each searched the reply for words its own way. The alignment differs from the search only where the reply's first word just looks like a later word: "the way, the spare keys …" for "By the way, the spare keys …" got "By the way" twice and is now left alone. In shadow the two agreed on all 1,197 saved model-only bench replies (`d`, `h`, `l`) and the 163 fidelity pairs.

**Command or mention (#182 step 3).** `Commands.cue` reads the words around a table phrase, with no model: a mention when the phrase opens the dictation, follows "to", an auxiliary, a negation or a subject pronoun, or follows a determiner (one word further back for layout phrases: "a big question mark"); a command when, besides, it ends the dictation, has a pause beside it or a capitalized word other than "I" follows; otherwise unclear. On the invented pairs (`training/span_pairs.jsonl`, 44 rows, and 44 held out, run once) the command verdict has precision 1.00 at recall 0.36 and 0.32; the rules and the pairs have one author, so that is an upper bound. `PoptalkBench --span-pairs FILE --misses` prints it. The trace's `commandCue` keeps the verdict per layout phrase said, and the replay prints a table of them. A base-E2B yes/no score on the same pairs was near chance (AUC 0.53; the best of three other wordings 0.81, with no recall at no false yes), so nothing calls it at run time; `PoptalkBench --span-pairs --score` still can.

**Cancels left to the model (#182 step 4, shadow).** "never mind", "forget that" and "forget it" stay words in the prepass: said to the reader ("Never mind, I found it") they are the message, and code that took one for a command would delete a sentence. The cleanup model decides, as before. Two records show how that goes on real use: `commandCue` now has a verdict for cancel phrases too, and `cancelShadow` says whether the reply kept or dropped a cancel phrase the prepass left (`cancelShadow:kept` / `cancelShadow:dropped` in the replay's fired table).

**The selection as a target (#182 step 5, shadow).** Words said over a selection are either its new text or an instruction about it; today only the edit model tells them apart. `Pipeline.editIntent` reads the utterance without the model: `instruction` when it opens with an edit verb ("make this …", "can you fix …"), names a change ("X should be Y"), spells a word or ends in "please"; `dictation` when it has none of those and four words or more; `unclear` when shorter (a new title or a bare correction). After the edit model answers, the trace records `targetShadow` with the reading and the model's action (`dictation:replace`, `instruction:edit`, ...), and `scripts/replay.zsh --edits` counts each pair. Nothing acts on it yet. Step 5b would send a `dictation` reading through the dictation stages instead of the edit model, so the count that matters is `dictation:` with any action but `replace`: an instruction that would be pasted over the selection.

`scripts/replay.zsh` prints a table of how many dictations each rule fired in, and has two more modes, both counts only:

```sh
scripts/replay.zsh --edits current      # history edits through the edit path again: outcomes, shortcuts, overrides
scripts/replay.zsh --commands           # no model: dictations that say a command-table phrase, per kind and phrase
```

### Edits

Edits (a selection, or tap-then-hold on the last insert) don't go through the repairs or the rejects. They have their own checks in `Pipeline.run`: "literally", a trailing spelling and "replace this with" are handled in code; the model's reply must parse as an edit, and its text is unescaped as in `stripChatter` (#145); an insert the instruction didn't ask for becomes a replace; a blank replacement does nothing; and an insert that repeats the selection has it removed. A failed or timed-out edit leaves the selection unchanged and says so.

## Sequence

From the transcript Parakeet returns to the text that goes in, for a dictation (no selection):

```mermaid
flowchart TD
    T[Transcript] --> H[stripHesitations]
    H -->|empty| N1([Nothing])
    H --> S{Selection?}
    S -->|yes| E([Edit path: no repairs or rejects])
    S -->|no| R[Casing fix and sound-alike terms<br/>E2B fine-tunes, setting on]
    R --> P[Prepass: spokenFormatting, spokenCancel, spokenNumbers]
    P -->|all cancelled| N2([Nothing])
    P --> G{Skip gate on and skipsLLM?}
    G -->|yes| K([Insert as heard: skippedLLM])
    G -->|no| M[Cleanup model, replyLimit = maxCleanupLength<br/>timeout 4 s + 20 ms/word]
    M -->|ModelLoading| L([Raw: model loading, degraded])
    M -->|timeout or error| O([Raw, no rejectedBy])
    M -->|reply| F[Repairs: stripChatter, restoreMarks, openingCue, opener]
    F --> J{First reject that holds:<br/>empty, echoesContext, length,<br/>dropsContent, dropsCorrection, dropsProtected}
    J -->|one holds| X([Raw: rejectedBy = its name])
    J -->|none| C([Insert the cleaned reply])
```

1. `stripHesitations`. If nothing is left: **nothing** is inserted.
2. With a selection, the edit path runs instead; the rest of this list is dictation only.
3. The casing fix and, if on, sound-alike terms.
4. The prepass, in order: `spokenFormatting`, `spokenCancel`, `spokenNumbers`. If everything was cancelled: **nothing**.
5. The skip gate, if on. If `skipsLLM` holds: the pre-passed transcript goes in, **skipped LLM**.
6. The cleanup model, with `replyLimit` set and the timeout. A dictation of 5 words or fewer gets no screen text in its prompt (#116). Model still loading: **raw, model loading** (degraded). Timeout or error: **raw on timeout**.
7. The repairs, in order: `stripChatter`, `restoreMarks`, `openingCue`, `opener`.
8. The rejects, in order: `empty`, `echoesContext`, `length`, `dropsContent`, `dropsCorrection`, `dropsProtected`. The first that holds: **raw on reject**, with `rejectedBy`.
9. Otherwise: the **cleaned** reply goes in.

Every insert gets a leading space when the cursor follows a non-space that isn't an opening bracket or quote. A raw fallback always inserts the transcript after step 4, so spoken formatting, cancels and numbers survive it.

## Performance

The bench and replay numbers were measured 2026-11-28 on main b187f08 (#149) with the default model, the E2B v7 LoRA `adapters/gemma-4-e2b-poptalk-v7` on base Gemma 4 E2B, MLX, an M-series Mac (Mac17,9). Results: [`bench/results/guards-149/`](../bench/results/guards-149/). The string-code timings (What they cost) come from 2026-11-26 on d545fb6 and don't depend on the model. The `replyLimit` and skip-gate history numbers are v6's and are marked where they appear; v6's bench runs are in [`bench/results/guards-117/`](../bench/results/guards-117/). The numbers go stale when the model, the prompts, the guards or the bench cases change.

### What the guards buy on the bench

`training/bench.zsh` runs each set with the guards on (the ship gate) and again model only (`--guards -repairs,-rejects`). Runs passed, of 3 runs per case:

| Set | Guards on | Model only | Change |
| --- | --- | --- | --- |
| d-* dictation (113 cases) | 318/339 | 312/339 | +6 |
| h-* held-out (88 cases) | 255/264 | 252/264 | +3 |
| l-* cleanup levels (27 cases) | 51/81 | 51/81 | 0 |
| e-* edits (18 cases) | 48/54 | 48/54 | 0 (edits don't use the guards) |

The +9 come from the same 3 cases as on v6: `d-fmt-new-line`, `d-fmt-new-paragraph` (0/3 → 3/3) and `h-d-keep-1` (0/3 → 3/3). With the guards on, the only reject that fired was `dropsContent`: 3 d runs (all `d-cancel-never-mind`) and 1 of 50 s-* speech runs (v6: 9 d runs and 1 s run).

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

On the bench, two repairs carry the whole gain. `dropsContent` catches a real failure in the case it changes (the cleanup keeps the cancelled part instead of what follows), but the raw transcript it falls back to fails that case too, because it keeps the words the speaker corrected away. The other rejects never hold on the bench: v7 doesn't answer, think aloud or echo the screen on these cases. They guard against what the replay below sees.

### How often they fire on real use

`scripts/replay.zsh current current` on the same day: 628 history dictations, two passes back to back, identical outputs (`diff` 0), with the fidelity probe on as in the app. Counts only:

| Step | Fired | Of 628 |
| --- | --- | --- |
| `fidelityProbe` (reject) | 4 | 0.6% |
| `dropsContent` (reject) | 3 | 0.5% |
| `empty`, `length`, `dropsProtected`, `echoesContext` (rejects) | 0 | |
| `openingCue` (repair) | 1 | 0.2% |
| `stripChatter`, `restoreMarks` (repairs) | 0 | |
| Timeouts | 0 | |

A repair counts when it changed the reply beyond surrounding whitespace, whether or not the reply was then used (`PipelineResult.repaired`, the replay's `chatter`, `marks` and `cue` columns). So 7 of 628 real dictations went in raw, and the guards changed 1 more. The probe's 4 don't overlap the deterministic rejects, and 3 of them add a word the transcript lacks. The probe takes a median of 47–50 ms per reply (p90 64–70 ms). v6, on 492 dictations before the probe existed: 3 raw (`length` 2, `dropsContent` 1) and `openingCue` 4. The rest of this paragraph is v6's. #116 found that `length` hits are mostly screen echoes over long terminal screens, counted as `length` because it ran first; `echoesContext` runs before it now. Since the short-dictation rule (#116 step 2), replayed back to back with main: 2 raw fallbacks, not 3 (`echoesContext` 2 → 1, `dropsContent` 1 → 1), no new ones, `openingCue` 4 and no timeouts or stray markers either way; 24 outputs differ, 20 of them dictations of 5 words or fewer.

### What they cost

The prepass, repairs and rejects are string code. Per call, median of 200, PoptalkCore built with `-O`, on invented text (a 38-word, 204-character dictation and a 190-word, 1,020-character one; a 64-term list; a 40-line, 4,000-character screen). `Tests/PoptalkCoreTests/GuardTimingTests.swift` has the code: `POPTALK_GUARD_TIMING=1 swift test --filter guardTiming` runs it in debug, and these numbers come from the same body compiled with `swiftc -O -swift-version 6 -module-name PoptalkCore Sources/PoptalkCore/*.swift`. The casing fix was re-measured with #121.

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
| `dropsCorrection` (#173; not measured -O: in a debug run it took 0.18 and 0.94 ms against `dropsContent`'s 0.32 and 2.0 ms) | under `dropsContent`'s | under `dropsContent`'s |
| `dropsProtected` | 0.07 ms | 0.23 ms |
| `echoesContext` | 0.17 ms | 0.25 ms |
| `echoesContext` on a near-echo, where #143's term-fix check runs (190 words; the rows above stop before it) | | 1.2 ms on a 1,600-character English screen echo; 24 ms on random letters, the worst case |
| Skip gate (`skipsLLM`, off), on a clean dictation of the same length (median of 9) | 4.8 ms (170 ms before #120) | 0.4 ms: over 40 words, stops at `length` (870 ms) |
| Its term shortlist alone (`termShortlist`), past the cap | 4.7 ms | 19.7 ms |

The prepass, repairs and rejects together take about 0.9 ms on the short dictation and 2.3 ms on the long one, against 0.27–0.30 s mean for the v7 cleanup and fidelity probe together on the replay (p90 0.45–0.50 s; v6's cleanup alone: 0.31 s, p90 0.49 s). The casing fix runs by default with v7, as with every E2B fine-tune, once per dictation, so its cost isn't per word: it scales with the terms and the screen. It lowercases the transcript and the screen once (about 0.35 ms of it for this screen), then searches the transcript for each term, and the screen only for the terms the transcript has. Before #121 it compiled a regex per term and scanned the whole screen with each, about 20 ms whatever the length.

**The skip gate's cost.** The rows above are a synthetic worst case: a clean dictation, so no cue stops the gate before the term shortlist, against 64 invented terms that aren't dictionary words. The shortlist compares every run of 1–3 words with every term, by edit distance on the squashed strings, their consonant skeletons, and the sound-folded versions of both. Before #120 that took 170 ms at 38 words and 870 ms at 190, more than the cleanup it would skip. Two changes bound it:

- **Word cap.** Dictations over 40 words keep the model (`length`) before the shortlist runs.
- **Length prefilter.** A run and a term score `1 − edit distance / longer length`, the best of the four comparisons. The edit distance is at least the length difference, so a comparison scores at most shorter / longer and can reach 0.75 only if 4 × shorter ≥ 3 × longer. The shortlist checks that for all four comparisons first and computes edit distances only for those that pass. A skipped comparison can't be the best score of a run it keeps. Each term's squashed, folded and skeleton strings are computed once per call, not once per run. The bound has to cover the skeletons too: "abt" and "aaaabt" fail it on the raw strings but have the same skeleton. A first-letter check would not be safe, since the edit distance can change the first letter. `TermShortlistPrefilterTests` checks that the output, scores included, matches the old version's on invented near misses.

On real history (#122, v6, 492 dictations, gate on) the gate fires on 61% of dictations and saves a median of about 235 ms of model time per skip (p90 about 360 ms). Its own time, replayed back to back before and after #120, drops from a median of 3.2 ms to 0.6 ms (p90 15.8 to 1.5 ms, max 79 to 3.7 ms). Both runs skip the same 298 dictations, with the same stops and identical outputs, and none stops at `length`. With the cap, the synthetic worst case is 4.8 ms at 38 words, and no longer dictation reaches the shortlist. The opt-in timing test fails if `skipsLLM` takes over 400 ms in debug (104 ms measured, about 20× the -O time).

The `replyLimit` early stop (v6; v7's replay has no `length` hits): on the 2 history dictations `length` rejected, the cleanup takes 0.84 s and 0.56 s with it (median of 3) and 2.32 s and 2.01 s with it patched out, about 1.5 s saved per hit. Without it the replies run on to 384 and 574 characters instead of being cut at 146 and 114, and are rejected either way. The bench has no `length` hits, so it doesn't show this, and the timing log (`log stream`, category `timing`, "stopped at reply limit") isn't kept by default. Since #119 the provider waits for the stopped generation to finish its step before it returns (a replay whose last dictation stopped early used to crash at exit).

### Known issues

- #116: dictations of 6 words or more over long screens can still echo the screen: v6 did on 1 of 492 replayed dictations (8 words). They count as `echoesContext` and go in raw. A wider no-screen rule costs bench cases that need a name from the screen. v7 (#123), retrained with #116's short terminal-sidebar items, had no `echoesContext` reject on the 520-dictation replay (v6: 1) or on #149's 628-dictation one, so the rule stays as is.
