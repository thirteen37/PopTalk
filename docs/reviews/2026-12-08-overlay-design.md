# Overlay redesign (#184)

Design canvas: https://claude.ai/artifact/9qtU3uEnXeB78TSmger9QL (private to the owner). It has four boards at 1× macOS points: long dictations, speech model details, edits and edit errors, and the small states in light and dark. All sample text is invented.

This is a design proposal only. No Swift code has changed.

## 1. What the overlay shows today

### Frame and constraints

- One `NSPanel` (`DragPanel`): `.nonactivatingPanel` and `.borderless`, level `.statusBar`, on all Spaces and over full-screen apps (`Sources/Poptalk/Overlay.swift:22-28`). It never becomes key and never activates PopTalk (`Overlay.swift:645-647`), so the target app keeps focus. It takes left-drag to move and right-click to reset (`Overlay.swift:654-668`). It has no tooltips (`Overlay.swift:634`) and catches no keys. Right ⌥ taps reach it through `Hotkey` (`AppDelegate.swift:85-86`).
- Glass (`NSGlassEffectView`, regular) on macOS 26 and later, otherwise the `.hudWindow` material with a hairline border (`Overlay.swift:32-46`, `770-784`). Corner radius 16 (`Overlay.swift:392`).
- Placement: bottom centre, 50 pt up, of the screen under the mouse. It moves above the focused field if it would cover it, or to the top of the screen. A dragged anchor is remembered per display (`Sources/PoptalkCore/OverlayPlacement.swift:12-23`, `Overlay.swift:72-75`, `308-323`).
- Size comes from the content, laid out with frames (`Capsule.view`, `Overlay.swift:401-576`):
  - Minimum 160 × 48, maximum width 640 (`Overlay.swift:393`, `517-518`).
  - Glyph tile 28 × 28 at (10, 10). The body starts at x 48 and is at most 578 wide (`Overlay.swift:395`).
  - Each text block is capped at `maxLines = 4` (`Overlay.swift:598`).
- Type is the system font throughout:
  - main text 13 pt medium, and the action verb 13 pt semibold in the tint (`Overlay.swift:440-443`);
  - heard and candidate lines 11.5 pt in secondary grey (`Overlay.swift:419`, `431`);
  - footer 11 pt, keycaps 10.5 pt semibold (`Overlay.swift:483`, `619`);
  - line spacing 1.5 (`Overlay.swift:580`).
- Long text is handled in one of two ways. Live text keeps its tail, with the top faded over 14 pt (`TailText`, `Overlay.swift:737-768`). Everything else is cut in the middle to fit 4 lines (`OutcomeText.fit` and `middle`, `Sources/PoptalkCore/OutcomeText.swift:22-43`).
- A show after the first one cross-fades in 0.18 s, and the panel animates to the new size anchored at its bottom centre (`Overlay.swift:324-348`). Reduce Motion stops the level bars, the spinner, the glint and the drain bar.

### States

| State | Shows | Size | Trigger | Stays |
|---|---|---|---|---|
| Listening | red mic tile, "Listening…" in grey, footer: an optional note, the "⇧ hold for raw" keycap, the status strip | 1 line, about 48–70 tall | hold past the tap threshold, `showRecording` (`AppDelegate.swift:293`, `Overlay.swift:90-97`, `235-238`) | until the first partial or release |
| Live preview, raw | red level-bar tile, the transcript's tail | up to 4 lines, top fades | each partial, `showPreview` (`AppDelegate.swift:825`, `Overlay.swift:105-110`, `232-234`) | while held |
| Live preview, cleaned (#43) | raw tail at 11.5 pt with the words the cleanup dropped struck through, then the cleaned tail at 13 pt with changed words underlined in the accent colour and a one-time glint | up to 4 + 4 lines plus the footer, about 180 tall | each pause's speculative run (`Overlay.swift:214-241`; `LivePreview.shown`, `Sources/PoptalkCore/LivePreview.swift:91-111`) | while held; turns grey when stale |
| Live edit preview | the same, with a verb: "Correct →", "Replace →", "Edit →", "Insert before →" or "No change", then the new text with only the added words underlined. Removed words are never shown, and with nothing kept there are no marks at all (`LivePreview.swift:92-97`) | up to 4 lines | hold over a selection, or a tap-then-hold (footer note "Editing the last insert", `AppDelegate.swift:293`) | while held |
| Raw cue (#131) | footer note "Raw — no cleanup" in place of the keycap | as above | Shift seen (`Overlay.swift:99-102`) | while held |
| Working | spinner tile, the final transcript in grey (4 lines, tail), "Working…" label | up to 4 lines | release (`AppDelegate.swift:363`, `421`; `Overlay.swift:112-115`, `255-261`) | until the outcome |
| Dictated | blue check tile; heard line (11.5 pt, middle-cut to 4 lines, hidden when equal to the result); result (13 pt, middle-cut to 4 lines); footer: label ("Dictated", "Dictated (raw)", "… · saved “X”"), keycaps, status strip; drain bar | up to about 4 + 4 lines plus the footer | `showOutcome` (`AppDelegate.swift:974`, `Overlay.swift:174-188`, `283-304`) | the undo window, 5 s by default (2–15, `OutcomeKeys.swift:6-12`); hidden on typing |
| Edit outcome | indigo pencil tile; heard line = the spoken instruction; main = verb + new text ("Corrected Let's meet…"). The old text is not shown | up to 4 + 4 lines | tap-then-hold edit (`AppDelegate.swift:552-580`) or `apply` with a selection (`AppDelegate.swift:955-956`) | the undo window |
| Cleaned up | teal undo-arrow tile, "Cleaned up" | 1 line | accepting the clean-up offer (`AppDelegate.swift:546`, `Overlay.swift:297-298`) | the undo window |
| Speech model details (#164, #172) | in the outcome, one line per distinct hearing in place of the heard line: "✓ v3, Ultra  …" and "v2  …", each `max(1, 4 / count)` lines and middle-cut | 4 lines more than the plain outcome | Settings → Advanced → "Show speech model details" (`HypPick.Key.details`, `Settings.swift:100`, `305`; `AppDelegate.swift:962-963`; `Overlay.swift:288-292`, `429-437`) | 1.5 × the undo window (`Overlay.swift:167-169`) |
| Vocabulary offer | in the outcome footer: "right ⌥ tap to add “X” to vocabulary" | adds a keycap | the pipeline offers a term (`Overlay.swift:301`) | the undo window; a tap shows "Added “X”" for 1.5 s |
| Typed-fix offer (#86) | green tile, "Heard “alias”", "Typed X", keycap | 2 lines | about 2 s after the user stops typing a correction (`AppDelegate.swift:865`, `Overlay.swift:138-142`, `276-279`) | max(undo window, 6 s); stays up while typing |
| Clean-up offer | green sparkle tile, "Model ready", "tap to clean up now" | 1 line | a raw insert while the model loaded, once it is ready (`AppDelegate.swift:518`, `Overlay.swift:121-126`, `271-274`) | max(undo window, 6 s); hidden on typing |
| Undo or accept confirmation | check tile, "Undone" or "Added “X”" | 1 line | double tap or tap (`Overlay.swift:145-156`, `182`, `185`) | 1 s or 1.5 s |
| No change | grey notice tile, "No change — say it another way" | 1 line | an edit whose reply the pipeline rejected (`AppDelegate.swift:584-590`) | 2 s |
| Couldn't find which word to change | orange warning tile, the message in orange | 1 line | #176's sound match finds no single target (`Pipeline.notFound`, through `.error` and `showError`). This is only on the unmerged branch `worktree-agent-af1e432f50079a302` (commit 6bcc4dd), not on main yet | 3 s |
| Other errors | orange: "Microphone unavailable", "Transcription failed", "Couldn't edit the last dictation", "App changed — result copied to clipboard", "Speech model still loading…", "Couldn't save vocabulary" (`AppDelegate.swift:268`, `357`, `418`, `583`, `909`, `866`) | 1–4 lines | as named | 3 s |
| Notices | grey: "Nothing to edit", "Speech model: X", the no-speech-model message (`AppDelegate.swift:138`, `266`, `280`) | 1 line | as named | 2 s |
| Terminal | the same outcome. When undo isn't safe (typed since, or a line break), `undoable` is false and the undo keycap is simply missing, with no word of why (`AppDelegate.swift:657-659`). Undo itself uses backspaces (#79) | as the outcome | frontmost app is a terminal | the undo window |

## 2. Problems and alternatives

### Long dictations (board 1)

Today a long dictation appears twice, as heard and as inserted. Each copy is cut in the middle to 4 lines, so neither can be read through, and the copy that matters least comes first. While holding, two tails scroll separately.

- **A. One text, taller cap, settled text dims (recommended).**
  - The outcome shows only the inserted text, at 14 pt on a 20 pt line, up to 8 lines. The heard copy moves to speech model details.
  - While holding, earlier sentences turn secondary grey and the sentence being spoken stays full contrast. It is still one block with a tail and a fade.
  - Past 8 lines, the outcome shows the first 3 and last 4 lines with a faded "···" line between them, instead of a cut mid-word.
  - Trade-off: up to about 200 pt tall, about the height of today's 4 + 4 lines. Removed fillers are no longer visible, only counted.
- **B. Wider sheet, 860 pt.** Fewer lines, but about 120 characters a line is hard to read, and it covers more of the screen's bottom edge and the field it should avoid.
- **C. Collapse older text.** The smallest panel, but you can't check the middle of what you said, and expanding it would need the mouse.

### Speech model details (board 2)

Today three hearings share the 4-line cap. Each is cut in the middle, and the cut hides the words that differ, which is the `ponytail:` ceiling already noted at `Overlay.swift:428`.

- **A. Full hearings in a section below a hairline**, with differing words highlighted. Complete, but it adds about 3 × the text's length.
- **B. Only the differences, with context (recommended).**
  - One row per place the recognizers disagree: 2 words before, each variant with who heard it (picked first, in blue), and 1 word after.
  - The disputed words in the result get a dotted underline. The footer says "picked v3 of 3".
  - It grows one line per disagreement, not per recognizer, and never hides the differing word. Past 4 rows it shows "+N more". History keeps the full hearings.
- **C. A footer chip, hearings shown on hover.** Smallest, but dictating keeps the hands on the keyboard, and hover would also have to pause the undo timer.

### Edits (board 3)

Today an edit shows the verb and the new text, and nothing of what it replaced. The live preview underlines added words but never shows removed ones.

- **A. Inline: removed runs struck through on red, added runs on blue (recommended when at least half the words are kept).**
  - The quoted instruction stays on top. The verb moves to the footer with a count ("Corrected · 1 word").
  - When the text is over the cap, unchanged sentences fold to "···", so a one-word fix in a long last insert shows only its sentence.
  - The live preview uses the same marks behind "Correct →".
  - Strike and colour together carry the meaning, so it does not depend on colour alone.
- **B. Before and after, stacked (recommended for rewrites).** The old text is small and grey with a "Before" label, capped at 3 lines. The new text has the full cap ("Edited · 38 → 15 words"). For a one-word fix it works but repeats the sentence. Board 3 also shows why inline fails on a rewrite.
- **Rule for choosing between A and B:** the one `LivePreview.shown` already applies (`kept`, `LivePreview.swift:94-96`).
- **Edit errors.** "No change" and "Couldn't find which word to change" both mean an edit that did nothing, so both get:
  - the orange tile and 4 s on screen;
  - the instruction as heard, in quotes, which is the usual cause;
  - a footer "The selection is as it was";
  - a retry keycap ("hold" or "tap-then-hold", whichever started it).

  Saying why a word couldn't be found ("no single word sounds like “sink”") needs `changeBySound` to report no match versus a tie. It doesn't do that today.

### Small states (board 4)

These are recording, live text, working, dictated with undo and a vocabulary offer, the clean-up offer, the typed-fix offer, the confirmations, the terminal case, notices and errors. All are drawn in one language in light and dark mode:

- text at 14 pt;
- the verb or status in the footer;
- the quoted instruction or heard text on top;
- keycaps on the right;
- the drain bar for the undo window;
- today's tile colours.

One change: when a terminal outcome has no safe undo, the footer says why ("No undo in a terminal for text with a line break") instead of silently dropping the keycap.

## 3. What implementing the recommendation would change

All of this is in `Sources/Poptalk/Overlay.swift`, plus small helpers in PoptalkCore with tests. Rough size: 250–400 lines changed, about half of it new tested logic in PoptalkCore.

1. **Type and cap** (small):
   - `maxLines` 4 → 8;
   - main text 13 → 14 pt on a 20 pt line;
   - `previewLimit` and `OutcomeText.limit` raised to match (about 900 characters);
   - the drain bar and footer are unchanged.
2. **Outcome without the heard line** (small): `outcomeHUD` stops setting `heard` for dictations. The heard text goes to the details section. Fillers become a count in the label ("· 2 fillers removed"), which needs `WordDiff.changes(heard, result).removed.count`.
3. **Settled text dims while holding** (small or medium):
   - `recordingHUD` merges the raw and cleaned blocks into one. The text before the last sentence boundary of the cleaned text gets `secondaryLabelColor`.
   - The stale state keeps its grey.
   - The struck raw line goes away. The underline marks and the glint stay.
4. **Sentence-aware fold** (medium, PoptalkCore): `OutcomeText.fold(text, keep: ranges, fits:)`. It keeps the sentences containing changed ranges, or the first and last lines when nothing changed, and joins the rest with "···". It replaces `fit`'s mid-word cut for outcomes. It is pure and testable.
5. **Inline edit diff** (medium):
   - `LivePreview.Shown` and the edit outcome carry removed runs as well as added ones. `WordDiff.changes` already returns both.
   - Build one attributed string: old words with a strikethrough on a red fill, new words on a blue fill.
   - Use the `kept` rule to pick inline or before/after.
   - The tap-then-hold edit path and `apply` already have the selection (`last.text`, `raw.request.selection`), so `showOutcome` needs a `before:` argument.
   - Coloured backgrounds need an `NSAttributedString` `.backgroundColor` with rounded corners. Plain `.backgroundColor` draws square fills, which is acceptable for a first cut. Rounding needs a custom `NSLayoutManager` draw, or skip it.
6. **Speech model difference rows** (medium, PoptalkCore): `HypPick.differences(groups, contextBefore: 2, after: 1) -> [DiffRow]`, built by aligning each group's words with the picked one using `WordDiff`. It is pure and testable. In `Capsule.view`, a hairline and one row each replace the `candidates` lines (`Overlay.swift:429-437`). The disputed words in the result get `.underlineStyle: .patternDot`.
7. **Edit errors** (small):
   - `showError` and `showNotice` gain an optional `heard:` and footer.
   - `nothing(_:)` (`AppDelegate.swift:589`) and the `.error` path pass the transcript.
   - The "no change" duration goes from 2 s to 4 s.
   - The #176 branch would need to land first.
8. **Terminal undo note** (small): when `undoable` is false in a terminal, `showOutcome` passes a note instead of no keycap.

## 4. Open questions for the owner

1. Is it OK to drop the heard copy from the dictation outcome (A), and keep it only under speech model details and in history? It is the biggest space saving.
2. What cap: 8 lines (about 200 pt tall) or 6? How much of the screen bottom may the overlay take while you're looking at the field above it?
3. Edit diff colours: red and blue, as drawn, or the more usual red and green? Red and blue is easier for colour-blind users, and the strike carries the meaning either way.
4. For a tap-then-hold fix in a long last insert, is showing only the changed sentence ("··· … ···") enough, or do you want the whole text?
5. Speech model details B drops the full hearings from the overlay. Is that fine given that history keeps them, or do you want A's full lines when there are three or fewer differences?
6. Should a failed edit offer the retry keycap, or is the quoted instruction enough?
7. Should any of this get a setting (for example, an overlay size of Compact or Roomy), or should it ship as the single new default?
