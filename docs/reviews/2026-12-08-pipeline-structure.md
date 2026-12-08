# Pipeline structure

Date: 2026-12-08. Base: main at efe4ed4, plus the five in-flight branches (#170, #173, #176, #178, #181). Scope: the whole pipeline, from audio to inserted text, with the deterministic rules as one part of it. Analysis only: no code changed, no model run, no history read. Figures marked "est." are estimates from existing measurements, not new runs.

## Summary

- The pipeline is 13 stages, 7 model roles on one loaded Gemma (5 live, 1 in flight, 1 stopped) plus 4 speech models, and 38 deterministic rules (9 more in flight). Only 13 rules have a name the bench and replay can use.
- Four things about its **shape** won't scale:
  1. **Intent is decided before anything is heard, by one fact: is there a selection.** `Pipeline.run` branches on it at the top. Without one, every word is dictation; with one, every word is an instruction or a replacement. A meta comment, an aside, or an instruction said while dictating has no home.
  2. **Dictation and edits are two pipelines that share only speech.** The edit path has no prepass, no guards, no probe, no Best-of pick, no formatter, no cursor fit, no replay, and its own second cleanup inside the edit prompt.
  3. **Everything after speech passes a flat string.** A spoken command is executed by rewriting that string, so one command needs up to seven touchpoints, and use versus mention rests on the recognizer's punctuation.
  4. **Each feature added its own model call, fallback, cache rule and result field.** A dictation can make four model calls in a row; `PipelineResult` has 14 fields (15 with #170); history records one of the calls.
- Recommendation: one pipeline with a typed **plan** between hearing and cleaning (segments tagged dictation, command, correction, cancel, aside or instruction, plus a target), a **trace** in place of the ad hoc result fields, and **one alignment check** on the reply. Detection is rules first, then a base-E2B yes/no score only where a candidate exists. No always-on second pass, no tagger LoRA, no change to the cleanup prompt or the v7 adapter.
- Added time: 0 for the structure; est. 15–50 ms on the few dictations with a command candidate; est. 50–150 ms on every dictation only if open-ended meta comments turn out to need a sentence score, which is the owner's call (§5).

## 1. Inventory

### 1.1 Stages, in order

| # | Stage | Code | Model or code | Decides | Time | On failure |
|---|---|---|---|---|---|---|
| A | Gesture | `HotkeyGesture`, `Hotkey` | code | Hold, tap, double tap, tap-then-hold, Shift → dictate, edit selection, edit last insert, raw, cancel, undo | 300 ms tap threshold | – |
| B | Capture, at 300 ms into the hold | `ScreenContext.capture`, `CapturePolicy`, `AppProfiles.resolve`, `TextIO.selectedText` (#178 adds `SecretRedactor`) | code + Vision OCR | App profile (sources, cleanup level, terminal, #170 style); field, nearby text, title, domain, OCR; the selection (may send ⌘C) | During the hold | Empty snapshot |
| C | Hold prefill | `holdPrefill`, `MLXProvider.prefill` | v7 | Prefills the cleanup prompt up to `<transcript>` | During the hold | Wasted on an edit, a short dictation or Shift |
| D | Live preview | `startPreview`, `speculate`, `LivePreview` | Parakeet v2, then the whole pipeline | Every 0.5 s re-transcribes the whole buffer; at a pause runs `Pipeline.run` speculatively | During the hold | Overlay only |
| E | Audio gates | `AudioGate.hasSpeech`, `Transcriber.isSilent` (Silero VAD) | code + small model | Nothing said → stop | < 1 ms per second of audio | Transcribe anyway |
| F | Speech | `Transcriber.transcribeAll`: Parakeet v2, v3, Ultra side by side; CTC 110M boost; `applyBoosts`; `splitFused` | 4 speech models + code | Words, punctuation and casing; screen and saved terms written in | Best-of adds about 0.1 s at the median (0.35 → 0.43–0.48 s whole dictation, #164), accepted | "Transcription failed" |
| G | Best-of pick | `pickHypothesis`, `MLXProvider.hypScores(base: true)` | base E2B, LoRA off | Which recognizer's whole transcript is cleaned (1 nat margin) | Inside F's 0.1 s | Keeps v2's |
| H | Preview reuse | `LivePreview.sameInput`, `reusable` | code | Insert the previewed result without running again (#43, #175) | Saves the whole of I | Runs I |
| I | `Pipeline.run` | `Pipeline.swift` | see 1.2 and 1.3 | **Branches on the selection**: dictation, edit, or (Shift) `asHeard` | Dictation 0.32 s p50, 0.55 s p90 with the probe (guards.md, before Best-of) | Per path |
| J | Apply | `apply`, `replaceRaw`, `editInsert`, `TextIO` | code | App changed → clipboard only. Paste, replace the selection, or replace the last insert. Spacing from `LastInsert` when the cursor is unknown | – | Text left on the clipboard |
| K | After the insert | `showOutcome`, `learn`, `TypingWatch`, `offerCleanup` | code | Undo window; learn screen terms; watch for a typed fix; offer vocabulary; offer "clean up now" | – | – |
| L | Undo | `undo`, `replaceLast`, `takeBack`, `AXUndo`, `Terminal` | code | ⌘Z, terminal backspaces, or select-and-delete over AX | – | Says so, changes nothing |
| M | History | `HistoryStore`, `ModelCallRecorder` | code | One request with **one** model call, then events: undo, correction, redictation, typed fix, offers | – | – |

Baseline: about 0.52 s p50 from release to insert with Best-of on (the team lead's figure; the stage times above are from `docs/guards.md` and the #164 review, measured at different times, so they don't sum exactly). The owner accepted about +0.2 s for Best-of; #164's replay measured about 0.1 s at the median.

What each stage passes on, and what is lost there:

| Stage | Passes on | Dropped at this point |
|---|---|---|
| A Gesture | A mode: dictate, edit last insert, raw | – |
| B Capture | One `ScreenSnapshot` and `ResolvedProfile`, read by six consumers (boost terms, casing, prompt, `echoesContext`, cursor fit, style); the selection as a string | Each consumer trims the snapshot its own way (`Prompts.window`, `cleanupContext`, `ContextSources.apply`), so "what the model saw" had to be rebuilt for the guards (#143) |
| C Hold prefill | A stored KV prefix for the cleanup prompt | Not usable by the Best-of scorer (base weights), so the pick prefills the whole prefix again |
| D Live preview | A speculative `PipelineResult` and the sample count it heard | Hears with v2 only; a Best-of pick of another hearing discards it |
| E–F Speech | `Transcription`: boosted text, raw text, tokens with times and confidences; three of them under Best-of | – |
| G Best-of pick | One string, `heard.text` | Token times, confidences, and where the recognizers disagreed (kept only in history's `candidates`) |
| H Preview reuse | Either the previewed result or a fresh run | – |
| I `Pipeline.run` | `PipelineResult`: an `Outcome` (6 cases, a label string) and 14 feature fields | Which spans were commands, what the model changed, the other model calls |
| J Apply | `LastInsert` (text, field, prefix, terminal stamps, raw transcript, written terms) | – |
| K–M | History request and events; learned terms; vocabulary offers | All model calls but one |

### 1.2 Model roles

| Role | Weights | Prompt | Runs | Time | Fallback |
|---|---|---|---|---|---|
| Best-of scorer (#164) | base E2B, LoRA off | cleanup prompt, transcript scored | Dictations, MLX, when recognizers differ | Part of the 0.1 s | v2's hearing |
| Sound-alike term check (off) | v7 | `termCheck` yes/no | Per shortlisted run | ~12 ms a dictation | Leaves the run |
| Cleanup | v7 LoRA | `dictationSystem` | Every dictation above Verbatim | ~0.2 s | Raw transcript |
| Fidelity probe | v7 | `fidelityCheck` yes/no, own prefix cache | Every used reply, MLX | 47–50 ms p50 | Keeps the reply |
| Edit | v7 | `editSystem`, JSON | Every edit the shortcuts don't answer | Not measured in the docs read; 20 s timeout | "Selection unchanged" |
| Formatter (#170, in flight) | base E2B, LoRA off | `formatSystem` per style | Email and Prompt styles over 25 words | 0.9–1.3 s re-typing (#173 review) | Cleanup output unformatted |
| Decider heads (#75) | base E2B | – | Never: stopped at the transfer gates | – | – |

A dictation can make four model calls in sequence: pick score, cleanup, probe, format. Each was added with its own switch, cache rule and fallback.

### 1.3 Deterministic rules

Kinds: **C** spoken-command execution, **N** transcript normalisation, **T** term matching, **R** reply repair, **S** reply safety reject, **G** gate or budget, **E** edit parsing, **F** insert fitting, **H** context hygiene.

**Dictation path, in run order (main):**

| # | Rule | Stage | Kind | Issue | Does | Failure modes and interactions |
|---|---|---|---|---|---|---|
| 1 | `AudioGate.isSilent` | E | G | #167 | Skips recordings the VAD scores under 0.7 | Independent |
| 2 | `boostTerms` dictionary filter | F | T | #130, #138, #142 | Screen and learned terms made only of dictionary words aren't boosted or recased | Three fixes to one filter. Shares `isCommonWord` with 7 and with #170's Chat rules |
| 3 | `applyBoosts` | F | T | #70, #99, #132, #144, #169 | Re-applies FluidAudio's replacements, only onto the best-matching run | Five fixes. Exists to undo the rescorer's over-application |
| 4 | `splitFused` | F | T | #30 | "Q3OKRs" → "Q3 OKRs" | Undoes a side effect of the fused alias that 3 needs |
| 5 | `pickHypothesis` margin | G | G | #164, #172 | Picks v2, v3 or Ultra's hearing, 1 nat margin | Scores candidates **before** the prepass, so a spoken command is scored as words |
| 6 | `stripHesitations` | I | N | #135 | Drops um, uh, er, erm, hmm | Unnamed, can't be turned off. The skip gate's `cue` re-matches the same sounds on the unstripped text |
| 7 | `recaseTerms` | I | T | #71, #75, #121, #138, #146 | Gives words that equal a term up to case its spelling | Only for `-poptalk` adapters (a model-name check). Unnamed |
| 8 | `soundAlikeTerms` (off) | I | T | #75 | Shortlist by string similarity, then a yes/no model score | Threshold fitted on v6, not refitted for v7. The pattern §3 reuses |
| 9 | `spokenFormatting` | prepass | C | #48, #69 | quote…unquote, open…close paren, new line, new paragraph | Three commands in one named step. "new line" needs punctuation on both sides. The model flattens the break (see 19) |
| 10 | `spokenCancel` | prepass | C | #98, #85 | "scratch that" / "delete that" drops the sentence before it | Needs punctuation. Uses `\n` from 9 as a sentence boundary, so it must run after 9. Covers 2 of the cancel phrasings the rejects know (§2.5) |
| 11 | `spokenNumbers` | prepass | N | #59, #125, #136 | Number words → digits where unambiguous | Backs off on half-phrases, which the model then writes. Numbers are handled twice, by design (standing decision) |
| 12 | `correctedSmall` | prepass | N+C | #106 | "three actually 20" → "3 actually 20" | Must run after 11. Exists because v6 misread the mixed form 11 produces. Cue list frozen "so its output stays as trained". Missing from `docs/guards.md` |
| 13 | Verbatim skips `selfCorrections` | prepass | G | #96 | Verbatim keeps cancels and corrections | A kind-level property written as a set of step names |
| 14 | Skip gate (off) | pre-model | G | #75, #120, #122 | No cue, no command, cased, punctuated, ≤ 40 words, no near-miss term → insert as heard | Carries its own `cue` and `command` regexes: a third and fourth copy of the vocabularies |
| 15 | `cleanupContext` | prompt | H | #116, #143 | ≤ 5 words: no screen text in the prompt | 23 must check the same reduced screen (#143 was that bug) |
| 16 | `replyLimit` / `pastReplyLimit` | generation | G | #100, #118 | Stops generating past 1.5× + 40 characters | Duplicates 24's limit. Must be off when 24 is off (#118 was that bug) |
| 17 | Timeout, `ModelLoading` | generation | G | #3, #31 | Raw fallback | Raw means "after the prepass", so every prepass rule must be safe to insert unmodelled |
| 18 | `stripChatter` | repairs | R | #145 | Drops `<think>`, echoed tags, unescapes entities | Fired 0 of 628 on replay |
| 19 | `restoreMarks` | repairs | R | #75, #77 | Re-curls quotes, puts back a flattened line break, drops a stray list marker | **Repairs the model undoing rule 9.** Finds the break again by regex on the two words around it. Three unrelated sub-rules under one name. Without it, `d-fmt-new-line` and `d-fmt-new-paragraph` go 3/3 → 0/3 |
| 20 | `openingCue` | repairs | R | #105 | Puts back an opening no / sorry / wait / actually | **Undoes a model choice** (v6 read it as a correction). Fired 1 of 628 |
| 21 | `opener` | repairs | R | #171 | Puts back so / and / but / well / okay and 8 interjections | Same job as 20 with a second word list. The interjections need a mark after them |
| 22 | `empty` | rejects | S | – | Blank reply → raw | Never fired on bench or replay |
| 23 | `echoesContext` | rejects | S | #29, #116, #143 | Most reply words unsaid but on screen → raw | Had to learn that a term fix isn't an echo (#143). 0 of 628 on v7 |
| 24 | `length` | rejects | S | #100 | Reply over the limit → raw | 0 of 628 on v7. Order vs 23 matters only for the count's name |
| 25 | `dropsContent` | rejects | S | #47, #102, #137, #148, #150 | ≥ 3 content words and > 40% lost → raw | Five fixes, each teaching it something another rule or the model does: cancels, digits, "instead", list cues, correction cues. Its raw fallback is still wrong for a cancel (`d-cancel-never-mind` fails either way). 3 of 628 |
| 26 | `dropsProtected` | rejects | S | #61 | A quoted or bracketed span or a line break lost → raw | Re-derives "what the prepass made" from marks in the string. 0 of 628 |
| 27 | Fidelity probe | after rejects | S (model) | #75 | The cleanup model's yes/no score under +2.0 → raw | Not deterministic; listed because it sits in the chain. Its prompt says corrected words "may go", so it passed #173's failure. 4 of 628 |
| 28 | `fitToCursor`, `leadingSpace` | insert | F | #140 | Leading space, lowercase after a letter or comma, trailing space | Third rule to set the first word's case, after 20 and 21 (and #170's Chat makes four). All share `lowercasingFirstWord`. J adds a second spacing rule (`LastInsert.space`) when the cursor is unknown |

**Edit path (main): all hard-wired, none named, none countable in the replay:**

| # | Rule | When | Kind | Issue | Does | Failure modes and interactions |
|---|---|---|---|---|---|---|
| 29 | `literally` | before model | E | – | "literally X" replaces the selection with X | Regex at the start only |
| 30 | `spelledWord` | before model | E | #50, #159 | A trailing spelling is the correction | #159: mangled casing it didn't model, now falls through |
| 31 | `replaceWith` | before model | E | #53, #157 | "replace this with X" pastes X | Its exclusions keep growing: a lookahead, then `styleWords` with ten language names |
| 32 | Parse and `unescape` | after model | E | #54, #145 | JSON to action and text | |
| 33 | `asksToInsert` | after model | E | – | An insert the utterance didn't ask for becomes a replace | Keyword list. **Overrides the model's action** |
| 34 | Blank replacement | after model | E | – | Does nothing rather than delete | |
| 35 | `changeParts` + `spliceChange` | after model | E | #155 | "change X to Y": splice Y over X when the reply is just Y or echoes the instruction | Regex for 4 phrasings. Guesses from reply length |
| 36 | `doublesSelection` | after model | E | #163 | Reply = selection + near-copy → nothing | Two 70% thresholds |
| 37 | Insert de-duplication | after model | E | – | Drops the selection repeated in an insert | |
| 38 | Vocabulary offer check | after model | E | – | Offers only a term the edit produced | |

**In flight:**

| Branch | Adds | Kind | Fits the pattern of |
|---|---|---|---|
| #181 `qmark` | `endMark` regex inside `spokenFormatting`: ", question mark." → "?" | C | Rule 9. A fourth command in the same step, and it needs a mark **before** the phrase: "lunch question mark" with no comma stays words. No repair or reject protects the new "?" |
| #173 `selfcorr` | `dropsCorrection` reject: nothing said after the last correction cue survives → raw | S | Rule 25. Makes the failure visible; doesn't fix it |
| #170 `fmt` | A format stage after the rejects: `chatRules` (code), Email and Prompt on base E2B, `formatKeepsWords` | F + S | A new stage with one aligner (`laidOut`) and one statement of what may change. The pattern to copy. Dictations only: edits, tap-then-hold and Shift are non-goals |
| #176 `target` | `changeBySound` before the edit model, `bareCorrection` and a "not found" notice after | E | Rules 30, 31, 35. A fourth pre-model shortcut, with several similarity thresholds |
| #178 `priv` | `SecretRedactor` where the snapshot is built | H | Independent, and at the right place: once, at the source |

## 2. Diagnosis: where the shape is the problem

### 2.1 Intent is fixed by the gesture; "dictation or meta comment" has no home

- `Pipeline.run` opens with `guard let selection … else { dictation }`. Stage A and the selection are the only intent signals, and both are read before a word is heard.
- Without a selection, the only outcomes are "insert text" or "nothing". There is no outcome for "this part was to PopTalk, not for the page". So an aside, a restart, or an instruction ("make that a list") is typed out, and the more faithful the cleanup gets, the more literally.
- With a selection, the edit model picks one of five actions for the **whole** utterance. An utterance that is part instruction and part new text can't be split.
- Commands aimed at the previous dictation were removed (#85); tap-then-hold is the only way back to it.
- The narrow commands that do exist in dictation (rules 9, 10, 12) are bolted onto the prepass as string rewrites, because the pipeline has no place for "a span that isn't dictation".

### 2.2 Two pipelines that share only speech

| | Dictation | Edit |
|---|---|---|
| Best-of pick | yes | no ("edits never run the pick") |
| `stripHesitations` | yes | yes |
| Term casing, prepass (numbers, formatting) | yes | no: a dictated replacement gets none of it |
| Cleanup of dictated text | v7 with `dictationSystem` | the edit prompt's `replace` action: "the utterance, cleaned up". A second, lightly tested cleanup |
| Repairs, rejects, probe | 9 rules + probe | none of them; 7 separate rules |
| Cleanup level, #170 format, `fitToCursor` | yes | no |
| Named steps, `--guards`, replay | 13 named; `scripts/replay.zsh` | none named; the replay reads "dictations (no selection)" only |
| Bench | 126 `d-*` cases in `bench/cases.jsonl`, plus the held-out `h-*` set | 30 `e-*` cases |
| Fallback | raw transcript | "selection unchanged" |

Every improvement to dictation (Best-of, the probe, #170, #171) had to decide whether to be rebuilt for edits, and most weren't. #176's trouble (the misheard word is recognized as the right one) is partly this: edits get one recognizer's string and no access to what the others heard.

### 2.3 After speech, everything is one flat string

- `Transcription` carries token times and confidences; `transcribeAll` carries three hearings. `Request.transcript` keeps one string. Where recognizers disagree, where the speaker paused, how sure the recognizer was: all dropped at stage G. Those are the signals for an edit target (#176), a term fix, and an aside.
- A spoken command is executed by rewriting the string, and the marks it leaves are the only record. What "new line" needs:

| Touchpoint | Where |
|---|---|
| Detect and execute | `spokenFormatting` regex |
| Tell the model to keep the result | `dictationSystem`: "Keep the transcript's quotes, brackets, line breaks and digits as given" |
| Repair when the model doesn't | `restoreMarks` |
| Reject when the repair can't | `dropsProtected` |
| Keep the skip gate away | `SkipGate.command` |
| Teach it | Training rows are rendered through `dictationPrepass`, so every prepass rule is part of the adapter's input contract |
| Prove it | `d-fmt-new-line`: 0/3 model only, 3/3 with `restoreMarks` |

- Use versus mention is decided by punctuation, one regex per phrasing: `spokenFormatting`, `spokenCancel`, `cancelCue`, `opener` and #181 each carry the delimiter test `(^|[.!?,;:\n]) … ([.!?,;:]+|$)`. Two `ponytail:` comments leave unpunctuated transcripts to the model. The default is now three recognizers with three punctuation habits.

### 2.4 Each feature brought its own call, fallback, cache rule and field

- Four model calls can run in a row on one GPU (1.2). Their times add, and nothing owns the total: #170's 0.9–1.3 s would land on top of 0.4–0.5 s.
- **Four stages score the same text separately.** The pick scores each hearing as the cleanup prompt's transcript (base weights). Cleanup then generates from that prompt (v7). The probe asks v7 whether the reply is faithful, from its own prompt and cache. #170's formatter re-types the reply (base weights) and a word check scores that. None sees another's result: the pick's score says nothing to cleanup, and the probe can't use the pick's alternates to tell a misheard word from a dropped one. Switching between base and v7 weights also means the hold's prefill can't be shared with the pick.
- **The preview and the release duplicate work.** During the hold, v2 re-transcribes the whole buffer every 0.5 s and the whole pipeline runs at each pause. Release then transcribes everything again with three recognizers, and reuses the previewed result only when the request matches exactly, or (#175) when nothing was said since. A pick of another hearing throws the preview away. Each new stage (#170's format call, any detector) runs once per pause as well as at release.
- `PipelineResult` has 14 fields, one or two per feature (`rejectedBy`, `repaired`, `skipGateStop`, `fidelityScore`, `recased` …), and #170 adds `format`. There is no common record of "which stage ran, what it did, how long it took".
- History stores one model call per request. The pick's hearings ride in a special `candidates` field, the probe's score isn't stored, and #170 deliberately leaves the format call unwrapped. So the replay can re-run cleanup but can't see the rest.
- The live preview runs the whole of stage I speculatively and release reuses it, which makes every stage promise "same request, same result, no side effects". That promise is kept by three ad hoc switches (`remembers`, `LivePreview.speculative`, a per-run `ModelCallRecorder`) and by `sameInput` comparing `Request` fields. Each new stage or `Request` field must remember all four (#175 was a bug in this reuse).
- Fallbacks are all-or-nothing and per stage: raw transcript, unformatted reply, selection unchanged, v2's hearing. A partly good result can't be kept.

### 2.5 Rule and model do the same job, and the lists disagree

| Job | Rule | Model | What happens |
|---|---|---|---|
| Line breaks, quotes | 9 makes them | flattens or straightens them | 19 puts them back, 26 rejects if it can't |
| Self-corrections | 10, 12 for narrow forms | everything else | 20 undoes a false correction. 25 excuses a real one. #173's reject catches a truncated one. The probe allows either |
| Sentence openers | – | drops them | 20 and 21 put them back from two word lists |
| Numbers | 11 | the phrases 11 backs off from | 25 had to learn digits keep number words (#137) |
| Screen terms | 3, 7, 8 write them | also writes them from `<screen>` | 23 guards the model's route. Real use: cleanup swapping in a screen term is more common in troubled dictations (20% vs 6%, #164 review) |

- Rules 20 and 21, and half of 25's exceptions, are one statement written five times: "the reply may delete a word only if it is a filler, a hesitation, or part of a correction".
- Self-correction and cancel cues live in ten places: `dictationSystem`, `correctionCues`, `correctionCue`, `cancelCue`, `spokenCancel`, `openingCue`, `droppable`, `SkipGate.cue`, `fidelityCheck`, `e4bDictationSystem`. They differ: "delete that" is in one, "instead" in one, and "never mind" is a cancel to the rejects but not to the prepass. Nothing executes it, and 5 of 8 cancel bench cases fail on v7 (#173 review).
- A reject can't fix a command. Raw is right for an answer or an echo; for a cancel or a correction the model got wrong, raw is still wrong.

### 2.6 Rules pile up, unnamed and unretired

- 25 of 38 rules can't be turned off in the bench or counted in the replay.
- Order that matters is only in comments: 9 before 10, 11 before 12, 19 before 26, 15 with 23, 16 with 24, 20 and 21 before 28.
- `openingCue`, `correctedSmall` and `termScoreThreshold` were written or fitted for v6. On v7's replay (628 dictations), 4 of 5 deterministic rejects and 2 of the 3 repairs it had then fired 0 times.
- 106 commits touched the four rule files since 2026-11-19, 33 of them fixes. `docs/guards.md` already misses `correctedSmall`.

### 2.7 What is not broken

- Speech is where most real errors come from, and Best-of already took a quarter of them (#164). Leave stages E–G.
- Capture, insertion and undo (B, J, L) are well contained: three undo mechanisms behind one `undo`, one `LastInsert`. #178 puts hygiene at the source.
- The safety rejects are cheap (2.3 ms for everything on 190 words) and precise (1.00 on the fidelity pairs).
- Volume: 1 clear self-correction in 932 history dictations (#173 review); `restoreMarks` fired 0 of 628. The cost is upkeep and a literal model, so the structure should be cheap.

## 3. Approaches

### P1. Keep both paths; tidy inside them

- **(a) A typed registry:** every rule named (`name`, `stage`, `kind`, `issue`, `after`, `levels`), fixtures per rule, generated docs.
- **(b) Span tags**, inside the dictation path only, and **(c) one alignment check** for the reply (both described under P2).
- Fixes §2.3, 2.5, 2.6. Leaves §2.1, 2.2, 2.4: a meta comment still has no home, and edits stay a separate pipeline.

### P2. One pipeline with a plan between hearing and cleaning (recommended)

```
Hear → Understand → Execute → Clean → Check → Format → Fit → Apply
```

The three rule approaches are parts of it: (a) the registry becomes the trace, (b) span tagging is Understand and Execute, (c) the alignment table is Check.

```swift
struct Heard { var words: [Word]            // text, time, confidence, alternates from the other recognizers
               var tags: [Tag] }
struct Tag { var range: Range<Int>; var kind: Kind; var source: String; var score: Double? }
enum Kind { case dictation, layout(Layout), cancel, correction, aside, instruction }
enum Target { case cursor, selection(String), lastInsert }
struct Plan { var heard: Heard; var target: Target }
struct StageRecord { var name: String; var fired: Bool; var ms: Double; var call: ModelCall? }   // the trace
```

| Stage | What it does | Replaces |
|---|---|---|
| Hear | E–G as today, but keeps words with times, confidences and the other recognizers' alternates | `Request.transcript` as a bare string |
| Understand | Tags spans and sets the target. The selection and tap-then-hold become **inputs** to this, not the branch | The `guard let selection` branch; the prepass regexes; rules 29–31 and #176's shortcut; the skip gate's lists; the ten cue lists |
| Execute | Deterministic, per kind: layout marks, cancels, later corrections. An `instruction` span goes to the edit model with the target | Rules 9, 10, 12; half of the edit path's post-rules |
| Clean | The v7 cleanup call, unchanged, on the `dictation` spans, whatever the target | The edit prompt's `replace` cleanup |
| Check | One word alignment of reply against what was sent, with a table of allowed changes (below), then the probe | Rules 19–26, #173's reject |
| Format, Fit | #170 and `fitToCursor`, for every target | Dictation-only today |
| Apply | J–M as today, with the trace stored in history | 14 result fields; one recorded call |

The command table that Understand reads (one place, replacing §2.5's ten):

| Phrases | Kind | Executor | How cleanup sees it |
|---|---|---|---|
| new line, new paragraph | layout | break | inline `\n`, as today (v7 was trained on it) |
| quote … unquote, open … close paren | layout | wrap | inline marks, as today |
| question mark, period, full stop, exclamation mark/point | layout | end mark | inline mark |
| scratch that, delete that, never mind, forget that/it | cancel | drop back to the sentence start | removed |
| no / make that / I mean / … | correction | none at first: tag only | as said; the model applies it, Check knows about it |
| asides, restarts | aside | drop | removed |
| "make that a list", "change X to Y" | instruction | edit model, on the target | removed from the dictation |

Two ways an executed command reaches the model, per kind:
- **Inline:** the mark stays in the transcript, as today. Byte-identical input for v7.
- **Lift and re-anchor:** the span is removed, cleanup sees plain dictation, and the mark goes back at the same word by alignment (`laidOut` from #170 already aligns words and breaks). A command added this way never touches the adapter's input, so it needs no retrain.

Check's table of allowed changes (today's rules 19–26 as rows):

| Change | Policy |
|---|---|
| Casing, punctuation, whitespace | allow |
| Deleted hesitation or filler; deleted words inside a `correction` or `cancel` tag | allow |
| Number words → digits; 1–3 words → a screen or vocabulary term at similarity ≥ 0.7 | allow |
| Deleted word that is none of the above, at a sentence start | put back (rules 20, 21, without word lists) |
| Deleted words elsewhere, over today's `dropsContent` thresholds; everything after the last `correction` tag deleted | reject → raw |
| Added words found on screen | reject → raw |
| A `layout` tag's mark missing | put back at its word; reject if the word is gone |

How Understand could detect, and what each adds:

| Detector | Decides | Added time | Training | Risk |
|---|---|---|---|---|
| **Rules** (the table + one shared delimiter test) | What today's regexes decide | < 1 ms | None | None: can be made byte-identical to today's prepass |
| **Base-E2B yes/no on candidate spans** (the table proposes; the model scores "said to the dictation tool, or part of what is dictated?" at the first token, as `termScore` and the probe do) | Use versus mention, with or without punctuation | 0 on a dictation with no candidate. Est. 15–50 ms per candidate (term check ~12 ms; probe 47–50 ms with its cached head) | None; a threshold fitted on Claude-written pairs, fit and held-out | Low. The same pattern scored AUC 0.978 (terms) and 0.949 (fidelity) zero-shot |
| **Base-E2B yes/no per sentence** (for asides and instructions, which have no fixed phrase to propose from) | Dictation versus meta comment | Every dictation: est. 50–150 ms for 1–3 sentences. Inside what Best-of was allowed, but it is a guess until measured | None at first; needs Claude-written pairs and, ideally, hand labels (§5) | Medium. A wrong "aside" silently drops words, so it would start in shadow and act only at high scores |
| **Intent score for a selection** ("an instruction about the selected text, or new text for it?") | Whether the edit model is called at all | Est. 15–50 ms; a plain replacement then costs one cleanup call (~0.2 s) instead of a JSON edit generation | None | Low; the edit model's own action is the shadow comparison |
| Tagger LoRA (generates the tagged transcript) | Everything | At least ~0.2 s on **every** dictation, plus an adapter swap | Claude rows, GPU hours, its own bench | Highest: a second fine-tune to keep in step with cleanup |
| #75 decision heads | Yes/no | ~100 ms | Tried | Failed the E2B transfer gates (fidelity AUC 0.817 vs 0.949 zero-shot) |

Self-corrections stay with the model at first: the cue is easy to tag, the replaced span is not (#173 review), and v7 passes 37 of 37 value-swap cases.

### P3. One model does it all, with structured output

- Retrain cleanup to emit text plus commands (as the edit prompt emits JSON), on Claude-written rows with commands, asides and instructions.
- Run time: about today's single call. No second pass.
- It is the standing rule ("contextual judgement belongs to the model, through training data") taken to its end, and the only option that handles open-ended meta comments without a per-sentence score.
- But it changes the one thing the owner said must not regress, needs GPU hours and a new bench for every kind, and v9's level tag (#96) shows how a small prompt change can fail. Not now. P2's tags and pairs become its training rows and bench if it is ever wanted.

### Trade-offs

| | P1 Tidy inside | P2 Plan (rules) | P2 + span score | P2 + sentence score | P3 One model |
|---|---|---|---|---|---|
| Added time | 0 | < 1 ms | 0 median; est. 15–50 ms with a candidate | est. 50–150 ms every dictation | 0 |
| p50 release to insert, against about 0.52 s today | 0.52 s | 0.52 s | 0.52 s; est. 0.54–0.57 s with a candidate | est. 0.57–0.67 s | about 0.52 s |
| Risk to cleanup | None | None if rendered byte-identical | None: input changes only where a command is newly executed | Low in shadow; medium once it drops words | High |
| Training | None | None | Threshold fit | Threshold fit; labels wanted | GPU hours |
| A new command | Regex + fixtures | A table row + fixtures | Same, no punctuation regex | – | Rows + retrain |
| A new "may change" | New rule | A Check row | – | – | Rows + retrain |
| Meta comments | No | Fixed phrases only | Fixed phrases, punctuated or not | Open-ended | Open-ended |
| Edits share dictation's stages | No | Yes | Yes | Yes | Could |
| Bench | Existing, identical outputs | Existing, identical outputs; new `c-*` | + `command_pairs` | + `aside_pairs` | New sets |
| Replay | Diff 0; per-rule counts | Diff 0; edits added | Shadow: disagreements, added ms | Shadow first | Full back to back |

## 4. Recommendation and migration

P2, built in the order below. Each step is replay-diff-0 or shadow-first until a behaviour change is named, and nothing before step 8 needs the GPU for training. `dictationSystem`, the v7 adapter, `spokenNumbers` and stages E–G stay as they are.

| Step | Change | Behaviour | Added time | Gate |
|---|---|---|---|---|
| 0 | Merge #181 and #173 as built. Add the trace: every stage and rule gets a name and a `StageRecord`; history stores every model call; an edit pass in the replay (counts: action, shortcut fired, nothing, error) | None | 0 | `swift test`. Bench d/e/s/h, guards on and `-model`: outputs identical. `scripts/replay.zsh current current`: diff 0. New counts: per-rule fires, and how many real dictations hold a command-table phrase at all |
| 1 | `Heard` with tags and the command table, rules detector. `render(tag(x))` replaces `dictationPrepass`. Words keep their times, confidences and alternates | None | < 1 ms | Property test: `render(tag(x)) == dictationPrepass(x)` on every bench transcript and Claude-written training input. Replay diff 0. `PoptalkDatagen render` unchanged |
| 2 | Check (the alignment table) in **shadow**, next to today's repairs and rejects | None | < 1 ms | Replay: disagreements by class. `--fidelity-pairs`: precision stays 1.00, recall not below 0.26 |
| 2b | Check on; delete rules 19–21, 26 and 25's exception code | Same or fewer raw fallbacks | 0 | Bench both passes: no case lost (`d-fmt-new-line`, `d-fmt-new-paragraph`, `h-d-keep-1`, `d-opener-*`). Replay back to back: raw not up, timeouts and stray markers unchanged |
| 3 | Span score in **shadow** on candidates. `training/command_pairs.jsonl`, Claude-written: each phrase as a command and as a mention, punctuated and not | None | est. 15–50 ms on candidate dictations, in shadow | Held-out precision ≥ the rules', recall above. Replay: disagreements, added ms p50/p90, 0 ms elsewhere |
| 3b | Span score on | Commands work without punctuation | as 3 | New `c-*` bench with mention negatives. d/e/s/h unchanged elsewhere. Replay back to back |
| 4 | New commands by lift and re-anchor, one at a time: end marks with no comma; "never mind" and "forget that" as executed cancels | Per command | 0 | Its `c-*` cases, both passes. The model-only pass must not move, since the model's input is plain dictation. Replay back to back |
| 5 | Selection as a target, in **shadow**: the intent score runs beside the edit model and is compared with its action | None | est. 15–50 ms on edits, in shadow | `e-*` bench: agreement with `modelAction`. Edit replay: disagreement count |
| 5b | A plain replacement over a selection goes through Clean, Check, Format and Fit; instructions still go to the edit model. Rules 29–31 and #176 read the tags | Edits: dictated replacements get numbers, terms, guards and format | Likely less than today for replacements (one ~0.2 s cleanup instead of a JSON edit); measure | `e-*` both ways, back to back. Edit replay: nothing/error counts not up |
| 6 | Sentence score for asides and instructions, in **shadow** only, on Claude-written `aside_pairs` and any hand labels | None | est. 50–150 ms, in shadow | Held-out precision; count of real dictations it would change. The owner sees those counts before 6b |
| 6b | Owner's call: act on high-scoring asides; route an instruction with no selection to the last insert when `canEdit` holds | Meta comments dropped; spoken follow-up edits | est. 50–150 ms every dictation | A `m-*` bench set. Replay back to back, with the changed dictations reviewed privately as the probe's rejects were |
| 7 | One latency budget: Check's probe and the #170 format call are gated by the trace's running total and by length | None intended | Removes time on long dictations | p50 and p90 per stage from the trace, before and after |
| 8 | Owner's go-ahead (GPU). Run `d-selfcorr-*` on v7, then either Claude-written rows in the next retrain or a gated span-pick executor | Corrections | 0 or gated | As the #173 review sets out |

Stop points:
- If step 0 counts command phrases in well under 1% of dictations, steps 3 and 4 buy little. Steps 0–2b still pay for themselves in upkeep.
- If step 3's held-out numbers don't beat the rules, keep the rules detector. Nothing later depends on the score.
- If step 6's shadow counts are near zero, meta comments are rarer than they feel, and a handful of table phrases (step 4) may cover them.
- P3 becomes worth a look only if step 6 shows frequent open-ended meta comments that the sentence score can't separate.

Not recommended: a tagger LoRA or any always-on generated second pass; reviving the #75 heads; folding the formatter into cleanup; changing how numbers are split between rule and model.

## 5. Open questions for the owner

1. **What do the meta comments look like?** Five to ten real examples, sorted by you into: an aside to yourself, a restart, an instruction to PopTalk, a spoken command. This decides the tag kinds and whether step 6 is needed at all.
2. **Should an instruction said while dictating be carried out, or only kept out of the text?** Carrying it out means editing the text just dictated, or the last insert.
3. **When PopTalk isn't sure a span is a command or an aside, which mistake is better:** the words go in (visible, today's behaviour), or they are dropped or applied?
4. **Latency:** est. 15–50 ms on the few dictations with a command phrase is assumed fine. Is est. 50–150 ms on every dictation acceptable for meta comments, on top of Best-of's 0.1 s? And is #170's 0.9–1.3 s on long Email and Prompt dictations inside the budget, or should the budget cap it?
5. **Should commands work without the recognizer's punctuation** ("hi team new paragraph the build")? If not, step 3 can be dropped.
6. **Should a dictated replacement over a selection be treated exactly like a dictation** (numbers, terms, cleanup level, app format, cursor fit)? Step 5b assumes yes.
7. **When cleanup deletes a word it shouldn't, mid-sentence:** put the word back into the model's text, or fall back to raw as today?
8. **Verbatim level:** do layout commands still execute there? Today they do, and cancels and corrections don't. Are asides kept at Verbatim?
9. **Evidence:** history has one clear self-correction in 932 dictations, and bench cases are invented. Would you hand-label command and meta-comment spans on a sample of history, as with `pick_label.py` (#166)?
10. **History format:** storing every model call and the trace per request makes history larger and changes its schema. Acceptable, given it is opt-in and local?
11. **Retrain timing:** is there a next adapter planned that self-correction rows and "never mind" style cancels should be batched into?
