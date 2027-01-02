# Dictation guards

The cleanup model can get a dictation wrong: it can answer instead of cleaning, keep only the last sentence, drop a quote, or copy the screen. The guards are the string code around the model that fixes or catches those replies.

This page says what each guard does and the order they run in. How each threshold was picked, and what the guards cost and buy on the default model, is in [Guard evidence](guards-evidence.md). The rest of the pipeline is in [How PopTalk works](how-it-works.md).

The guards are in `Sources/PoptalkCore/Pipeline.swift` (#108).

## Sequence

From the transcript Parakeet returns to the text that goes in, for a dictation (no selection):

```mermaid
flowchart TD
    T["Transcript"] --> H["stripHesitations"]
    H -- empty --> N1(["Nothing"])
    H --> S{"Selection?"}
    S -- yes --> E(["Edit path: no repairs or rejects"])
    S -- no --> R["Casing fix and sound-alike terms<br/>E2B fine-tunes, setting on"]
    R --> P["Prepass: spokenFormatting, spokenMarks, spokenCancel,<br/>spokenNumbers, correctedUnit"]
    P -- all cancelled --> N2(["Nothing"])
    P --> I["Spoken instructions, a model pass<br/>(not for Verbatim)"]
    I --> G{"Verbatim, or skip gate on<br/>and skipsLLM holds?"}
    G -- yes --> K["As heard: skippedLLM"]
    G -- no --> M["Cleanup model, replyLimit = maxCleanupLength<br/>timeout 4 s + 20 ms/word<br/>5 words or fewer: no screen text"]
    M -- ModelLoading --> L["Raw: model loading, degraded"]
    M -- timeout or error --> O["Raw, no rejectedBy"]
    M -- reply --> F["Repairs: stripChatter, restoreMarks, openingCue, opener,<br/>restoreSpoken"]
    F --> J{"First reject that holds:<br/>empty, echoesContext, length,<br/>dropsContent, dropsCorrection, dropsProtected,<br/>swapsScreenTerm"}
    J -- one holds --> X["Raw: rejectedBy = its name"]
    J -- none --> FP{"Fidelity probe on,<br/>score below +2.0?"}
    FP -- yes --> X
    FP -- no --> C["The cleaned reply"]
    C --> Fm["Format for the app, if on:<br/>model call within the time budget"]
    K --> Fc["Format for the app, if on:<br/>code rules only"]
    L --> Fc
    O --> Fc
    X --> Fc
    Fm --> Fit(["fitToCursor, insert"])
    Fc --> Fit
```

1. `stripHesitations`. If nothing is left: **nothing** is inserted.
2. With a selection, the [edit path](#edits) runs instead; the rest of this list is dictation only.
3. The [casing fix and, if on, sound-alike terms](#before-the-prepass).
4. The [prepass](#prepass), in order: `spokenFormatting`, `spokenMarks`, `spokenCancel`, `spokenNumbers`, `correctedUnit`. If everything was cancelled: **nothing**. Then, except for Verbatim, the [spoken-instruction pass](how-it-works.md#spoken-instructions) (`spokenInstructions`), a model call for what the prepass has no rule for.
5. Verbatim (#96), or the [skip gate](#skip-gate) if on and `skipsLLM` holds: the pre-passed transcript goes in, **skipped LLM**.
6. The cleanup model, with [`replyLimit`](#reply-limit) set and the [timeout](#timeout-and-time-budget).
   - A dictation of 5 words or fewer gets [no screen text](#short-dictations-get-no-screen-text) in its prompt (#116).
   - Model still loading: **raw, model loading** ([degraded](#model-loading)).
   - Timeout or error: **raw on timeout**.
7. The [repairs](#repairs), in order: `stripChatter`, `restoreMarks`, `openingCue`, `opener`, `restoreSpoken`.
8. The [rejects](#rejects), in order: `empty`, `echoesContext`, `length`, `dropsContent`, `dropsCorrection`, `dropsProtected`, `swapsScreenTerm`. The first that holds: **raw on reject**, with `rejectedBy`.
9. The [fidelity probe](#fidelity-probe), if on and no reject held: below its threshold, **raw on reject** with `rejectedBy` "fidelityProbe".
10. [Format for the app](how-it-works.md#format-for-the-app) (#170), if on. Only a used cleanup reply can get the format model, within the [time budget](#timeout-and-time-budget). Raw, Verbatim and skipped dictations get the code rules only.
11. The text is fitted to the cursor (`fitToCursor`) and goes in: the **cleaned** reply if nothing rejected it, else the raw transcript.

Every insert gets a leading space when the cursor follows a non-space that isn't an opening bracket or quote. A raw fallback always inserts the transcript after step 4, so spoken formatting, cancels and numbers survive it.

## Architecture

Pipeline keeps three named, ordered lists. Each step has a name, so the bench and the replay can [turn it off](#turning-guards-off) and report which one fired.

| List | Runs on | Does |
| --- | --- | --- |
| `Pipeline.prepass` | The transcript, before the model sees it | Rewrites it. Its output is also what a raw fallback inserts, so spoken formatting survives a rejected reply. |
| `Pipeline.repairs` | The model's reply | Rewrite it. Every repair runs, in order, on every reply. |
| `Pipeline.rejects` | The repaired reply | Test it. The first one that holds turns the dictation into a raw fallback, and the ones after it don't run. |

- A raw fallback inserts the pre-passed transcript instead of the reply (label "Dictated (raw)"). `PipelineResult.rejectedBy` is the reject's name.
- `Pipeline.guardNames` is the three lists in order.
- `PipelineResult.repaired` names the repairs that changed a reply beyond surrounding whitespace (#117), for the replay's counts.

## Before the prepass

Two steps shape the transcript before the guards see it. Both are in [Matching names and terms](matching-terms.md).

| Step | Does | When |
| --- | --- | --- |
| `stripHesitations` | Drops um, uh, er, erm and hmm. An empty result inserts nothing. | Every path |
| Casing fix (`recaseTerms`, #75, #71) | Gives words that match a saved, learned or screen term up to case its spelling | E2B fine-tunes, with "Fix screen-term casing before cleanup" on |
| Sound-alike check (`soundAlikeTerms`) | Can write a term the model confirms | Experimental, off |
| History lexicon (`lexicon`, #206) | Lists up to 5 names you've used before in the prompt's vocabulary, only ones close to something said. The trace notes how many. | Usage history on |

## Prepass

The prepass carries out spoken commands and numbers in code, before the model sees the transcript. Its steps run in this order:

| Step | Catches | Writes | From |
| --- | --- | --- | --- |
| `spokenFormatting` | "quote … unquote", "open paren … close paren", "new line", "new paragraph" | “…”, (…), `\n` and `\n\n` | #48 |
| `spokenMarks` | "question mark", "exclamation mark" / "point", "period", "full stop", and a "new line" / "new paragraph" `spokenFormatting` left | ? ! . on the word before, or the break | #181, #182 |
| `spokenCancel` | "scratch that" / "delete that" as its own unit | Drops the sentence before it and the command | #98 |
| `spokenNumbers` | Number words | Digits, where they're unambiguous: "twenty five percent" → 25%, "three thirty pm" → 3:30 PM, "one hundred and five" → 105 | #59 |
| `correctedUnit` | A number and a unit corrected to another unit of the same kind ("6 days, no, months", "20 seconds, I mean minutes") | The number with the second unit: "6 months" | #182 |

- **`spokenFormatting`.** A lone "quote", "quote and unquote", or a "new line" that isn't its own punctuated unit ("draw a new line") stay words.
- **`spokenMarks`.** Only where `Commands.cue` reads a command ([Command or mention](#command-or-mention)). It drops the marks around the phrase and capitalizes the next letter. "period" and "full stop" also need a pause before them.
  - Unclear phrases and mentions stay words. Cancels are never executed from a cue.
- **`spokenCancel`.** With no sentence before it in this dictation, it stays literal. If everything is cancelled, nothing is inserted.
- **`spokenNumbers`.** Zero to nine stay words in prose, a corrected one too ("three actually 20"): the model resolves the correction (#190).
- **`correctedUnit`.** Cues: "no" with a pause after it, "no wait", "I mean(t)", "sorry", "make that". A second number, a unit of another kind, "actually" and "rather" are left to the model.
- **Verbatim** (#96) skips the steps that apply a self-correction or cancel: `spokenCancel` and `correctedUnit` (`Pipeline.selfCorrections`).

## Repairs

The repairs put back what the model dropped or changed by mistake, and strip what it added. Every repair runs, in order, on every reply.

| Step | Catches | Does | From |
| --- | --- | --- | --- |
| `stripChatter` | `<think>…</think>` blocks, echoed `<transcript>` tags, and `&amp;`, `&lt;`, `&gt;`, `&quot;` copied from the escaped prompt ("R&amp;D") | Removes the blocks and tags, trims the reply, and unescapes the entities | chatter guard, 42dfd60 (no issue); #145 |
| `restoreMarks` | Marks the prepass made that the model changed or added | Puts them back as the prepass wrote them | #75, #77 |
| `openingCue` | An opening "no", "sorry", "wait" or "actually" the model dropped | Puts the cue back as "No, " | #105 |
| `opener` | Openers starting the transcript that the model dropped: "so", "and", "but", "well", "okay", an interjection before , . ! ? ("Oops,", "Great.", "By the way,"), or a first-word "like" with no pause after it | Puts them back as said, capitalized | #171, #208 |
| `restoreSpoken` | A [screen swap](#screen-swaps) the reply made in one word for 1–3 spoken words | Puts the spoken words back in its place, capitalized if the term was | #190 |

- **`stripChatter`.** It unescapes `&amp;` last, so "&amp;lt;" stays "&lt;" (#145).
- **`restoreMarks`.**
  - Curly quotes the model straightened go back, with a `,` or `.` it moved inside put back outside.
  - A line break the model flattened goes back between the same two words, if the reply has them next to each other.
  - A list marker the model put on a lone item goes, unless the transcript is a list.
- **`openingCue`.** E2B v6 reads the cue as a self-correction with nothing before it.
  - It lowercases the next word, unless that word is "I", an acronym or a name.
  - Not after a spoken cancel (the `dropsContent` cues).
- **`opener`.** E2B v7 drops "So" before a question, and an opener with the waffle after it ("And, um, I mean, the vet …").
  - It lowercases the next word as `openingCue` does (not after a . ! ?).
  - Only when the reply starts with no opener of its own but with a word said after them, or letters spelled after them joined ("like G P S" → "GPS"), so a misheard name ("and I" for a name) stays.
  - "Like" only as the first word with no mark or um/uh after it ("like the blue one", #208): "Like, …" and "so like …" are filler.
  - Not after a spoken cancel.
- Repairs see the screen the model saw, as the rejects do ([What a reject sees](#what-a-reject-sees)). Only `restoreSpoken` reads it.

### Screen swaps

The cleanup model can write an on-screen name in place of a spoken one that sounds nothing like it: "the larkspur summary" said under a window titled "Quillon" comes out "the Quillon summary". The fidelity probe can't tell that from a good term fix (a misheard tool name written as the on-screen name it sounds like), so it is a rule (`screenSwaps` in `Check.swift`, #190).

- **What counts.** A reply word of 3+ characters, with a letter and not a number, that wasn't said, and that the screen the model saw has as a `TermExtractor` term (capitalized, camelCase, all caps, digits) or as a word that isn't a dictionary word ("lazygit").
- **What it replaced.** The said words between the reply words on either side of it that `Alignment` pairs with the transcript. None: the term was added, not swapped, and it isn't one.
- **Sounds like.** The term must score 0.5 by `soundSimilarity` (spelling or consonant skeleton, with `soundFold`) against a run of 1–3 of those words joined, digits read as words. Fixes score 0.57–1: "pop top" → "Poptalk" 0.57, "cotypers" → "Cotypist" 0.63, "wool tree" → "worktree" and "SIFTAS" → "Siftr" 0.75, "Shift for" → "Siftr" 0.8, "E for B" → "E4B" and "lazy gateway" → "lazygit" 1 on skeletons. Unrelated names score 0–0.25.
- **Restore or reject.** When the term is the only new reply word there and it replaced 1–3 words, `restoreSpoken` puts them back. Otherwise (more words rewritten around it, or more than 3 replaced) `swapsScreenTerm` rejects the reply to raw.
- It never fires with no screen, or on a casing change, a term that was said (a self-correction to it included), or a digit.
- Saved vocabulary isn't on the screen, so a vocabulary term the model wrote for its alias isn't checked.
- Ceiling: it compares spellings, not sounds. A swap to a name spelled much like the spoken one passes.

### Alignment

`Alignment` (`Check.swift`) pairs the reply's words with the words of the transcript the model was sent, once (#182). Three repairs read it:

| Repair | Uses it to |
| --- | --- |
| `restoreMarks` | Put a flattened line break back between the two words it was said between, when the reply keeps them next to each other |
| `openingCue` | Put the cue back when the reply's first word isn't it |
| `opener` | Put the openers back when the reply's first word is aligned to a word said after them |

Before, each searched the reply for words its own way. The alignment differs from the search only where the reply's first word just looks like a later word: "the way, the spare keys …" for "By the way, the spare keys …" got "By the way" twice and is now left alone. The shadow check is in [the evidence](guards-evidence.md#alignment).

## Rejects

A reject catches a reply that is wrong in a way no repair can fix. The first that holds sends the pre-passed transcript in raw instead.

| Step | Holds when | From |
| --- | --- | --- |
| `empty` | Nothing is left after the repairs. | the first pipeline, abf4563 (no issue) |
| `echoesContext` | The model copied `<screen>`: at least 3 of the reply's words, and more than half of them, weren't said but are on the screen the model saw. | #29; before `length` since #116; #143 |
| `length` | The reply is longer than `maxCleanupLength`: 1.5 × the transcript's characters + 40. A reply that long is the model answering, not cleaning. | chatter guard, 42dfd60 (no issue); early stop #100 |
| `dropsContent` | The reply lost at least 3 content words and more than 40% of them: the model kept only part of the dictation. | #47, #102, #137, #148 |
| `dropsCorrection` | The reply has none of the content words said after the last correction cue: the model cut the dictation off at the cue. | #173 |
| `dropsProtected` | A ( … ), “ … ” or " … " span from the transcript isn't in the reply in order, or the reply has fewer line breaks than the transcript. | #61 |
| `swapsScreenTerm` | A [screen swap](#screen-swaps) is left that `restoreSpoken` couldn't undo. | #190 |

**`echoesContext`**

- A word at least 0.7 `similarity` to a run of 1–3 said words, joined, doesn't count: it is a misheard term the model fixed ("core vanta" → "Korvanta").
- For a short dictation the screen is only the window title and domain, all its prompt had (#143).

**`dropsContent`** ([how the thresholds were picked](guards-evidence.md#dropscontent-thresholds))

- A self-correction loses 1–3 words, so 2 never count, and a 3-word one needs 8 content words in all to pass.
- Number words count as kept when the reply has a digit (the model writes "nineteen ninety nine" as 1999).
- Correction markers ("actually", "instead", "rather", "sorry", "wait") don't count.
- After a spoken cancel ("scratch that", "never mind", "forget that"), only the words after the last cue count.
- "Forget that/it/the" is a cue only as its own unit: at the start, after a mark, or after "actually", "wait" or "no" ("Actually, forget the umbrella"). "I always forget the door code" is dictation (#148).

**`dropsCorrection`** ([how it was checked](guards-evidence.md#dropscorrection))

- Cues: "no", "actually", "wait", "sorry", "I mean", "make that/it", "I meant", "rather", "correction".
- It catches the model keeping what the speaker corrected away: "Send an email to Tom, no, make that Mike" → "Send an email to Tom."
- Content words are those `dropsContent` counts (3+ letters, not fillers), plus numbers of any length ("12, no, make that 18").
- Nothing after the cue, or only short and filler words: it never holds.
- A spoken cancel at or after the cue is left to `dropsContent`, since the words after "forget the" or "never mind that" can name what is cancelled.
- It catches only a reply cut off at the cue. One that swaps back mid-sentence and keeps the rest passes.
- A reject falls back to the raw transcript, so a reverted correction goes in with the correction said but not applied, instead of silently wrong.

### What a reject sees

`ReplyCheck` is what a reject sees besides the reply and the transcript:

| Field | Holds |
| --- | --- |
| Limit | `maxCleanupLength` |
| Screen | The screen the model saw: window title and domain, then the trimmed screen text. For a [short dictation](#short-dictations-get-no-screen-text), whose prompt left the screen text out, the title and domain only (#143). |
| Level | The cleanup level the model was sent (#96): Clean unless the model was trained for levels |

- Before #143 the screen was the whole trimmed screen, so `echoesContext` could reject a short reply for words its prompt never had.
- No guard reads the level yet. Polished fixes grammar, so `dropsContent` and the fidelity checks will need to allow for that rewording once a level-trained model is benched.

### Reject order

The order matters for the `rejectedBy` count, not for what is inserted: any reject means a raw fallback.

- `echoesContext` runs before `length` (#116), so a long screen echo is counted as an echo. Before #116 it ran last, and most real `length` hits were screen echoes over long terminal screens.
- It also runs before `dropsContent` and `dropsProtected`, so an echo that also drops content is counted as an echo.
- No reject assumes an earlier one passed.
- The `replyLimit` early stop still cuts a long reply at the limit. The cut reply is still counted as an echo when most of its words are screen words that weren't said.
- The move costs `echoesContext` (0.25 ms or less, see [What they cost](guards-evidence.md#what-they-cost)) only on replies `length` used to stop first; every used reply ran it already.

## Around the cleanup call

### Short dictations get no screen text

A dictation of at most `Pipeline.shortDictationWords` (5) words after the prepass gets an empty `<screen>` in its prompt (`Pipeline.cleanupContext`, #116). Over long terminal screens, E2B v6 copied the screen instead of cleaning so short a dictation. [How 5 was picked](guards-evidence.md#short-dictations).

- The app, window title, domain and `<vocabulary>` stay; the screen text doesn't.
- The casing fix, boost terms and learned terms still use the whole screen. Since #143 `echoesContext` checks only what the prompt had.
- The tag structure the fine-tune was trained on is unchanged, since a dictation with no screen context already gets an empty `<screen>`.
- Edits keep the screen.
- `PoptalkDatagen render` builds training prompts with the same `Pipeline.dictationMessages`, so fine-tune data for short dictations has no screen text either (#124).
- The trace records it as `shortScreen`.

### Reply limit

MLX stops a cleanup reply as soon as `length` is certain to reject it (`maxCleanupLength` and `replyLimit`, #100). That reply would be rejected anyway, so stopping early only saves time ([how much](guards-evidence.md#reply-limit-early-stop)).

- During a dictation cleanup, `Pipeline.replyLimit` (a task-local) holds `maxCleanupLength`.
- `MLXProvider` checks `pastReplyLimit` as the reply streams, with a 20-character margin for what the repairs can still remove.
- An open `<think>` never stops, since it may still be stripped.
- Edits have no limit: they can legitimately grow.
- Nor does a cleanup with `length` off (#118), so a `-length` or model-only run scores the whole reply.
- Since #119 the provider waits for the stopped generation to finish its step before it returns (a replay whose last dictation stopped early used to crash at exit).

### Skip gate

The skip gate (`skipsLLM`, #75, experimental, off) lets a clean dictation go in as heard, without the model (label "Dictated", `skippedLLM`). Setting: "Skip cleanup for clean dictations"; `POPTALK_SKIP_LLM=1` forces it on.

Its checks run in this order, cheapest first. `skipGateStop` names the first that keeps the model:

| Stop | Keeps the model when the dictation has |
| --- | --- |
| `casing` | No Parakeet sentence casing |
| `punctuation` | No closing punctuation |
| `cue` | A filler or correction cue |
| `command` | A spoken command left after the prepass |
| `length` | Over 40 words |
| `term` | A near-miss of a term (the term shortlist) |

- The 40-word cap (#120) bounds the term shortlist, the only costly check. On real history every dictation over 40 words had already stopped at a cue (#122).
- The shortlist skips pairs of a run and a term that can't reach 0.75 by length alone, and computes each term's strings once per call. Its output is unchanged ([the skip gate's cost](guards-evidence.md#the-skip-gates-cost)).

## After the rejects

### Fidelity probe

After the deterministic rejects, the loaded cleanup model is asked whether the reply is a faithful cleanup of what was said (`fidelityProbe`, #75 step 2, on by default). Below the threshold, the reply goes in raw. [How it was picked](guards-evidence.md#fidelity-probe).

| | |
| --- | --- |
| Question | Is the repaired reply a faithful cleanup of the pre-passed transcript at the press's level? |
| Prompt | `Pipeline.fidelityCheck`: a system message listing what a cleanup must not do, then the level's allowance, `<said>` and `<cleaned>` |
| Score | log P(yes) − log P(no) at the first reply token, from one prefill, no generation (`MLXProvider.yesNoScore`, shared with the sound-alike term check) |
| Threshold | `Pipeline.fidelityProbeThreshold`, +2.0. Below it: raw, `rejectedBy` "fidelityProbe". Other adapters have their own (`fidelityProbeThresholds`). |
| Time | About 0.1 s ([measured](guards-evidence.md#on-real-history)) |
| Turn off | `defaults write io.lyx.poptalk fidelityProbe -bool false`. No Settings UI. |

- A deterministic reject keeps its name. The probe still scores that reply, so the replay can count the overlap.
- A failed score keeps the reply.
- The system message and level text (~100 tokens) come from a prompt-prefix cache (#42). It is the probe's own, per load, so the probe's prompts never crowd the dictation's. It stores a head of 64+ tokens once a second check repeats it.
- On by default since the owner reviewed its rejects on real history.
- PoptalkBench's bench cases never run it (they set no score). `--replay` (`scripts/replay.zsh`) follows the app: on unless `--fidelity off`.
- `PoptalkBench --replay --fidelity shadow` (`scripts/replay.zsh --fidelity shadow`) scores every reply without acting and counts the overlap. `--fidelity-pairs` scores the [invented pairs](guards-evidence.md#on-invented-pairs).

### Timeout and time budget

A dictation's model calls have a deadline. Past it, the raw transcript goes in.

| Limit | Value | Then |
| --- | --- | --- |
| Cleanup timeout (#3) | 4 s plus 20 ms per word | A timeout, or any other model error, inserts the pre-passed transcript as a raw fallback with no `rejectedBy`. |
| Time budget (#182 step 7) | 4 s plus 50 ms per word, from the cleanup call on: cleanup's allowance plus the format call's 30 ms per word | Shared by the dictation's model calls |
| Format call (#170) | Its own timeout (3 s plus 30 ms per word), or what is left of the budget, whichever is less | |
| `formatFloor` | 1 s | With less left, the format call is skipped and the cleaned text goes in unformatted. The trace's `format` record has the note `budget`. |
| Fidelity probe | Not gated | It takes about 0.1 s and is a safety check. |

### Model loading

If the model isn't loaded yet, the provider throws `ModelLoading` and the pre-passed transcript goes in labelled "Dictated (raw) · model loading" (#31, #39).

- The result is `degraded`, so the overlay offers **clean up now** once the model is ready.
- Live preview doesn't reuse it.

## Edits

Edits (a selection, or tap-then-hold on the last insert) don't go through the repairs or the rejects. They have their own checks in `Pipeline.run`, in this order. How they show is in [Editing by voice](how-it-works.md#editing-by-voice).

| Step | Does | From |
| --- | --- | --- |
| `editPick` | Before the edit is read: whose hearing to use (`EditPick`), and how the new words of "change X to Y" are written (`EditCase.swift`), going by what all the recognizers heard. A dictionary word loses its capital when one of them wrote it small ("Snack" for "snack", not "Sunday"), unless the vocabulary has it, or the text or the screen has it mid-sentence. A short run of letters goes in as capitals ("Pdf" → "PDF") when the old one has them in the text, or one of them wrote or spelled the new one so. With one hearing the capitals stay as heard. | |
| `literally` | An instruction starting "literally" replaces the selection with the rest, in code | |
| `editSteps` | The [edit-steps pass](how-it-works.md#edit-steps): the model says which words an edit means ("change the third red to blue" → `change \| 3 \| red \| blue`), code finds and changes them. Used when the reply says which one, or has two or more steps; NONE, a step without a place, or a reply that doesn't fit the text leaves the edit to the rows below. A number beyond the last place says how many there are. Not asked, to save the wait, when no word that was said is in the text twice and they come from one place in it, or when `replaceWith` or `changeAsSpelled` applies, or `changeAsSaid` with 3 words or fewer to put in | |
| `changeAsSpelled` | "change X to Y" with X in the text once and Y spelled after the word ("Jinja, J I N J A", "file F I L E"), spelled with "space" between words ("K A I space L E E" → "Kai Lee"), or with how to write it ("in caps", "one word", "with a capital F"): X becomes those words, in code. The spelling wins; it is cased as the word said when they spell the same, else each word capitalized. "one word" drops spaces, caps uppercases, "with a capital F" lowercases all but the first F ("Fairprice"). Two letters heard as one token next to a single letter count as two ("Fi L E"), X said again before its spelling lets the spelling win ("change ginger to Ginger, J I N J A" → "Jinja"), and "or caps" right after a letter is "all caps". Other words that don't spell about the same as the letters, other instructions, a bare spelling, or X there more or less than once: as before. | #234 |
| `spelledWord` | A trailing spelling replaces the selection with that word, in code. The word is all the letters, unless the first few sound like the rest (a name heard as letters: "R J A J A Y" is "Ajay"). "change X to <spelling>" over a passage with X in it swaps only X, as `spliceChange` does. Over a passage without X as said, or with no X named ("it's Priya, P R I Y A" over 4+ words), only the run that sounds like X or the spelled word is swapped, and with no clear run nothing changes ("Couldn't find which word to change"). "Replace this with A J A Y" still replaces it all. Words spelled with "space" between go in whole ("J O O space C H I A T" → "Joo Chiat"), and so does a spelling unlike anything said when X isn't in the text. A homophone of the word it replaces, spelled without a capital asked for, keeps that word's lowercase ("no" to "K N O W"). | #50, #159, #211 |
| `replaceWith` | "replace this with" replaces the selection with what follows, in code. Here and for new text the edit model puts in the selection's place, the first letter takes the selection's case, a final period stays only if the selection had one, and the spaces around it are kept (`matchingCase`, `matchingEndMark`, `matchingEdges`) | #53, #157, #230 |
| `spokenInstructions` | The [spoken-instruction pass](how-it-works.md#spoken-instructions) on the text `replaceWith` puts in, or on the Y of "change X to Y" alone ("slash" → "/", "docs slash api" → "docs/api"). "Literally" first keeps the words. | |
| `changeToMarks` | "change X to Y" with Y written as marks only and X there once, as said or as the mark it names ("change dash to slash" over "red-blue"), in code | |
| `changeBySound` | "change X to Y" with X not in the text: the run that sounds like X, in code. A run split into a different number of words than X may differ more in length, may start with X, and scores with b/d/g/v as p/t/k/f when it joins X's words. "the" and "where it says" before X are dropped. A run opening with "the", "a" or "an" that X lacks ("the Zorvex") is no target, and X there as said (even X = Y) leaves the edit to the model. The run must lead every other spot by 0.2, or by 0.1 over a dictionary word when the run has no dictionary word in it (a name the recognizer spelled its own way). `spliceChange` doesn't look by sound again: it sees the same X and the same scores, so a change this misses stays "Couldn't find". Y said lowercase takes the run's name capitals: word by word when the word counts match ("by Dalvena" → "by Dalvenna"), or a one-word Y when every word of the run is capitalized; otherwise Y as said. A spelled Y goes in as the word ("K A F K A" → "Kafka"). A capital that only opens a sentence counts for none, and Y with capitals of its own is kept. | #176, #218, #220 |
| `homophone` | "change sync to sync" with "sync" in the text once: the recognizer writes both words alike, so the other spelling is wanted. The edit model isn't asked; `nearest` offers the commonest homophone ("sink"). | |
| `removeByStep` | The edit-steps model read the edit as one removal ("take out, rain or shine, please" → `remove \| ? \| rain or shine`), and those words were said in one run and are in the text once: code takes them out, with the marks around them tidied (one of a pair of commas, a comma after an opening word, the capital of what then opens the sentence). Otherwise the edit model reads it. | |
| `editModel` | The model's reply must parse as an edit. Its text is unescaped as in `stripChatter`. | #54, #145 |
| `asksToInsert` | An insert the instruction didn't ask for becomes a replace | |
| `blankReplacement` | A blank replacement does nothing | |
| `spliceChange` | Puts a "change X to Y" reply into the selection: every whole-word X replaced, the rest kept. A short reply that repeats the words next to X ("on Thursday", X's whole clause) goes in without them. A change that names no word there, or changes nothing, says so. A Y spelled out ("to K A F K A") goes in place of X as the word, cased as `spelledWord` cases it ("Kafka"), whatever the reply did. | #155, #176, #188, #222 |
| `doublesSelection` | A reply that is the selection plus a near-copy of it does nothing | #163 |
| `echoesInstruction` | A reply that is the instruction word for word ("Remove roughly" over a passage) does nothing. Only when `readsAsInstruction` holds for the utterance (it opens with an edit verb, names a change, spells a word or ends in "please"), the selection lacks its first word and either has another of 4+ letters or is what the verb acts on ("Rewrite this as a haiku"), or the instruction is up to 5 words opening with "change", "replace" or "swap" (a "change X to Y" whose "to" wasn't heard), so other new text that opens with an edit verb still goes in. | #188 |
| `keepsSpelling` | A change that ends in 3+ spelled letters: a model reply without the last half of them (at least 3) changes nothing, and says "Couldn't find which word to change". So does a reply that types the "capital" or "all caps" of a change that said to write capitals | |
| `rewritesRest` | A reply to "change X to Y" that changes more of the text than X (for each X there, over as many words as X or Y has, plus one unless both are one word) is turned down: "Couldn't find which word to change", with the nearest change offered. Not when X or Y is about style ("tone", "formal"), or nothing in the text sounds like X, which then describes something ("the ending", "passive") | |
| `bareReplace` | A bare correction (one or two words, or "it should be …") that the model answered as a `replace` made mostly of the utterance's own words: goes in place of the run that sounds like it, as `bareCorrection` does (0.95, 0.2 lead). With no such run, the model's replace stands. | #185 |
| `partSaidAgain` | All of the text would be replaced by only what was said ("raft" over "Print it with a draft underneath."), and a run there sounds like it (0.75): that one change is offered instead ("Change “draft” to “raft”?"). New text that sounds like nothing there still replaces it. | |
| `insertDedupe` | An insert that repeats the selection has it removed | |
| `nearest` | After any "Couldn't find which word to change": the run of 1–3 words closest to X, offered and never applied by itself. It needs 0.5 by sound and 0.4 by spelling, at most twice the length, and a lead of 0.05 (the two added) over every other spot. A run with more words than X needs 0.6 by spelling. X in the text once as said is offered as it is; "the X" to a Y with its own determiner ("this draft") takes the article along. A run with Y in it is never offered, as the change would delete its neighbour. Homophones come first (`Homophones`, from the CMU Pronouncing Dictionary): a word said as X is offered even when spelled far from it ("write" for "right"), and "change write to right" over "right" offers "write". No offer when X is there more than once, or Y is an instruction ("uppercase"). | |
| `offer` | After an edit that gave up on "change X to Y" and has no `nearest`: the likeliest change, offered the same way and never applied by itself. The old word is the run of the text that sounds most like any recognizer's X; the new one is a Y one of them heard, or a word on screen or in the vocabulary that sounds like it. A selection said again instead of an instruction, in at least 4 words, offers the hearing that differs from it. No model; the weights come from past edits (`training/edit_choices`) | |
| `others` | The next best changes, at most two, in the order of `offer`, each with a new word not offered yet: after an offer, and after a change that was made while the recognizers heard different new words. A tap puts the next one in place of the change just made. | |
| `editCheck` | A change of the selection the base model isn't sure was asked for, going also by how many recognizers heard the new words and how much changed: the text stays and the change is offered ("Not sure about this one"). See [asking before an unsure edit](how-it-works.md#asking-before-an-unsure-edit). Not for a rewrite ("more formal"), a raw or remembered result, or when the model fails. The trace notes how sure it was (0–1) | |

- A failed or timed-out edit (20 s) leaves the selection unchanged and says so.
- No [screen swap](#screen-swaps) check: an edit's reply is meant to differ from what was said. A bare phrase dictated over a selection (`replace`) could still have a spoken name swapped for a screen term (#190).

## Names and trace

Every stage and rule from audio to inserted text has one name in `Pipeline.rules` (`Trace.swift`, #182), with its stage, kind and issues.

| Group | Names |
| --- | --- |
| Hearing | `silence`, `boostFilter`, `applyBoosts`, `splitFused`, `bestOfPick`, `editPick` |
| The guards | The prepass, repairs and rejects above (`Pipeline.guardNames`) |
| The steps around them | `stripHesitations`, `recaseTerms`, `soundAlikeTerms`, `spokenInstructions`, `lexicon`, `verbatim`, `skipGate`, `shortScreen`, `cleanup`, `fidelityProbe`, `format`, `fitToCursor` |
| The edit rules | `literally`, `editSteps`, `changeAsSpelled`, `spelledWord`, `replaceWith`, `changeToMarks`, `changeBySound`, `homophone`, `removeByStep`, `editModel`, `asksToInsert`, `blankReplacement`, `spliceChange`, `doublesSelection`, `echoesInstruction`, `keepsSpelling`, `rewritesRest`, `bareReplace`, `partSaidAgain`, `insertDedupe`, `nearest`, `offer`, `others`, `editCheck` |
| Records and tags | `commandCue`, `commandTags` |

- `PipelineResult.trace` lists the ones a request reached, in order: name, whether it changed or decided anything, seconds for the timed ones, and a short code such as `failed`. It holds no text.
- The opt-in history stores it per request (after a `bestOfPick` record when the pick ran).
- Replay outputs carry the fired names.

### Spoken commands

The spoken commands and cues are one table, `Commands.table` (`Commands.swift`): layout phrases, cancels and correction cues. Each is marked with whether the prepass executes it today.

- `Pipeline.understand` runs the prepass and tags the commands in its output (`Heard.tags`): the marks an executed command left, and the phrases still there as words, which are candidates ("draw a new line").
- The text it returns is the prepass's own, so the cleanup model's input doesn't move.
- The trace counts the tags per kind under `commandTags`.

### Command or mention

`Commands.cue` reads the words around a table phrase, with no model, and calls it a command, a mention or unclear (#182 step 3). [How well it does](guards-evidence.md#command-or-mention).

| Verdict | When |
| --- | --- |
| Mention | The phrase opens the dictation, follows "to", an auxiliary, a negation or a subject pronoun, or follows a determiner (one word further back for layout phrases: "a big question mark") |
| Command | Not a mention, and it ends the dictation, has a pause beside it or a capitalized word other than "I" follows |
| Unclear | Otherwise |

- The trace's `commandCue` keeps the verdict per layout phrase said, and the replay prints a table of them.
- `PoptalkBench --span-pairs FILE [--misses]` prints its precision and recall on invented pairs, and with `--misses` the rows it got wrong.

### Cancels left to the model

"never mind", "forget that" and "forget it" stay words in the prepass, and the cleanup model decides, as before (#182 step 4). Said to the reader ("Never mind, I found it") they are the message, and code that took one for a command would delete a sentence.

`commandCue` has a verdict for cancel phrases too.

## Tools

### Turning guards off

`DictationFeatures.guardsOff` is a set of step names that `Pipeline.run` skips. The app never sets it; only `PoptalkBench --guards` does:

```sh
.build/release/PoptalkBench --provider mlx --cleanup-model adapters/gemma-4-e2b-poptalk-v10 --filter 'd-*' --guards -length
```

- `--guards` takes a comma-separated list of `-name`, where a name is any of `Pipeline.guardNames` or a whole list: `-prepass`, `-repairs`, `-rejects`.
- It works in bench mode and in `--replay` (`scripts/replay.zsh --guards`).
- Result files get a `-guards` suffix, or `-model` when every repair and reject is off.
- `training/bench.zsh` runs the model-only pass with `--guards -repairs,-rejects`. It keeps the prepass, which shapes what the model is asked.
- Turning `length` off also turns off the [`replyLimit` early stop](#reply-limit) (#118). [What that changed](guards-evidence.md#length-off-and-the-reply-limit).

### Replay

`scripts/replay.zsh` prints a table of how many dictations each rule fired in. It has two more modes, both counts only:

```sh
scripts/replay.zsh --edits current      # history edits through the edit path again: outcomes, shortcuts, overrides
scripts/replay.zsh --commands           # no model: dictations that say a command-table phrase, per kind and phrase
```

## Known issues

- #116: dictations of 6 words or more over long screens can still echo the screen: v6 did on 1 of 492 replayed dictations (8 words). They count as `echoesContext` and go in raw.
  - A wider no-screen rule costs bench cases that need a name from the screen.
  - v7 (#123), retrained with #116's short terminal-sidebar items, had no `echoesContext` reject on the 520-dictation replay (v6: 1) or on #149's 628-dictation one, so the rule stays as is.
