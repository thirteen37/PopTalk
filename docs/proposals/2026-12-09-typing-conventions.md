# Writing conventions learned from typing (#199): proposal

Status: proposal, for the owner to approve before any build. The owner's decisions on the issue are fixed: PopTalk learns conventions from everything the user types in any app, not only from fixes to its own dictations; it's a switch in Settings; and its store is separate from history, screen context and `LearnedTerms`, so it can be inspected and wiped on its own.

## Summary

A **writing-conventions learner** reads the user's own keystrokes through the event tap PopTalk already runs (`Hotkey`). It keeps a rolling buffer of at most 32 characters in memory. When a word ends, it matches the buffer against a fixed **catalogue of convention families** (am/pm times, unit spacing, spelling variants, and so on). On a match it does one AX readback near the caret to confirm what the field shows. It stores only **counts per catalogue variant**, such as `time.ampm.compact_lower: 41`. It never stores the matched token, the number in it, or any text around it.

Conventions are applied in two ways:
- **Context-free families** go through a small deterministic **postpass** on dictation output, once evidence is strong. A context-free family is one where the same token is just written another way, such as "6 PM" → "6pm" or "e-mail" → "email".
- **Context-dependent families** are learned and shown, but not applied in v1. These are small numbers in words or digits, date forms and dashes, which by the project's rule are the model's job. They wait for format training rows.

Each family also gets an **"Always …" picker**, so the owner can state a preference without waiting for evidence. The picker works with learning off. The issue's comment proposed exactly that stated preference.

The switch is **off by default**. Learning skips secure input, password fields, password managers, private windows, and (by default) terminals and code editors. Per-app exclusion reuses App profiles (#96).

From history, the payoff is small and the signal there is unusable (see "Measure first"). Of 1,215 inserts, 31 (2.6%) contain a token of a family v1 would rewrite. With the best guess at the user's conventions, about 10 (0.8%) would change. The case for building it is the owner's request and the low cost, not measured error.

## Measure first: what history can tell today

Counts only, no GPU. The data is opt-in history from all Macs, 20 Nov to 9 Dec 2026: 1,256 requests, 1,215 inserts and 12 typed fixes. Each family's variants were matched by regex in PopTalk's inserted text and in the recorded `<screen>` block. Screen lines were deduped, and text PopTalk had inserted earlier was removed. The script is throwaway; the build would add `scripts/convention-counts.zsh` alongside `style-counts.zsh`.

| Family | PopTalk wrote (tokens) | Chat-app screen (2,714 lines) | Terminal screen (24,321 lines) |
|---|---|---|---|
| am/pm time | "6 PM" 2, "6 p.m." 1, "6pm" 0 | "6 PM" 71, "6pm" 58, "6 pm" 3 | "6 PM" 586, "6pm" 19 |
| Unit spacing | "6m" 1 | "6m" 14, "6 m" 3 | "6m" 3,779, "6 m" 994 |
| Small numbers 2–9 | words 40, digits 3 | digits 107, words 12 | digits 2,533, words 759 |
| okay / ok / OK | okay 9 | ok 21, okay 7, OK 2 | OK 79, ok 25, okay 13 |
| email / e-mail | email 6 | email 5 | email 66, e-mail 1 |
| alright / all right | 4 / 2 | none | 2 / 0 |
| US / UK spellings | US 5 | US 3, UK 1 | UK 64, US 43 |
| Thousands separator | none | plain 31, comma 13 | plain 311, comma 177 |

What this says:

1. **Typed fixes carry no convention signal.** 0 of 12 typed fixes change any family's variant. (The issue's earlier pass found the same for times alone.)
2. **Screen text is not evidence of the user's conventions.** In chat apps it mixes the user's messages with everyone else's and with UI timestamps. Adding a second Mac's history flipped the chat-app am/pm majority from "6pm" to "6 PM". Terminal screens are dominated by app UI and agent output: "N:NN PM" timestamps, "5m" durations. This is why the decision to learn from typing is right: nothing PopTalk records today separates the user's writing from other text.
3. **PopTalk rarely writes these tokens.** 66 of 1,215 inserts (5.4%) contain any catalogue token. 44 (3.6%) use a variant other than the chat-screen majority: small numbers as words 35, "okay" 9, am/pm 1. Most of those (small numbers) are context-dependent and stay with the model.
4. **PopTalk is inconsistent with itself.** It wrote "alright" 4 times and "all right" twice. A learned or pinned convention would at least make it consistent.
5. **Most dictations go to terminals** (85% of this Mac's requests). Learning there by default would mostly read shell commands (see Q2), so the evidence has to come from typing elsewhere.

What history can't tell: how much the user types in each family, which is the real evidence. A week of the learner running with the postpass off gives that cheaply (see "Rollout").

## 1. Capture

### Options

| | Event tap (keystrokes) | AX value diffs of the focused field | Mix (recommended) |
|---|---|---|---|
| What it sees | Characters the user typed, in order | The field's text after every change | Keystrokes, confirmed by a readback of the text near the caret |
| Cost | Negligible: the tap already fires on every keyDown; appending a character is O(1) | High: reads the whole field value per change (a long document is tens of KB per keystroke, debounced or not), plus an `AXObserver` re-registered on every focus change | Keystroke cost, plus one `AXStringForRange` of ~40 characters per *matched* token (a few per hour) |
| Autocorrect, text replacements, smart dashes | Misses them (they happen inside the app) | Sees them | Sees them via the readback |
| Pastes, other people's text, app-generated text | Never sees pasted text (⌘V is a shortcut) | Can't tell them from typing: a paste, a collaborator's edit in a shared doc and an app re-render all look like changes | Never learns them: the readback only confirms a token that was typed |
| Terminals, apps with no AX text | Works | Doesn't work | Works, keystroke-only (no readback) |
| Privacy | Sees keystrokes only | Reads whole documents into memory, including others' text | Keystrokes plus ~40 characters near the caret, both in memory only |
| Reliability | Good for short tokens typed in one run; caret moves break the run | Flaky: Electron and Chrome need `AXManualAccessibility`, and some apps send no value notifications (`TypingWatch` already lives with this) | Good: the keystroke run gives "the user typed it", the readback gives "this is what the field shows" |

**Recommendation: the mix.** The tap decides what counts as typing. The readback only confirms or corrects a token that already matched, and runs off the tap callback.

### Rebuilding typed words from keystrokes

This lives in a `TypingLearner` fed by `Hotkey.handle`. The tap's mask gains `leftMouseDown` and `rightMouseDown`, used only to reset the run. The tap stays `.listenOnly`; Accessibility is already granted, and no new permission is needed.

- **Character:** `CGEvent.keyboardGetUnicodeString` gives the layout-aware character, with Shift and ⌥ applied. Key repeats count like any keystroke.
- **Shortcuts:** an event with ⌘ or ⌃ resets the run. ⌘V, ⌘Z and ⌘A change the text in ways the run can't follow.
- **Backspace** (keycode 51) pops one character. **⌥⌫, forward delete, arrows, Home/End, Page Up/Down, Escape**, a mouse down, an app switch or a focus change reset the run.
- **Return and Tab** end the current word, as a space does, then reset the run.
- **Selection:** a typed character with a selection replaces it. The run can't see selections, but the selection only exists after an arrow or mouse action, and both already reset the run.
- **IME and dead keys:** when the current input source isn't ASCII-capable (`TISCopyCurrentKeyboardInputSource`, `kTISPropertyInputSourceIsASCIICapable`), capture pauses. A key that yields no character or a non-ASCII one (a dead key) drops the current word. This is English only, per the project scope.
- **Synthetic keystrokes:** events posted by any process are ignored, which covers text expanders, remote-control apps and PopTalk itself. The tap already skips PopTalk's own pid; this widens the check to any posting process (`eventSourceUnixProcessID` ≠ 0; confirm the field's values for hardware events in the build). PopTalk's dictation arrives by ⌘V paste, so it never enters the run either way. The run is also reset when PopTalk inserts.
- **Word end:** at a space, punctuation, Return or Tab, the last two words of the run (needed for "6 pm") are matched against the catalogue's end-anchored patterns. With no match, nothing happens.
- **On a match**, the token and its family go to an async check, off the tap callback (a slow callback gets the tap disabled). It reads the ~40 characters before the caret (`AXSelectedTextRange` plus `AXStringForRange`). If they still end in a form of that family, that form is the observation; autocorrect, smart dashes and text replacements land here. If they end in something else (the user moved on, or the app rewrote it), the match is dropped. If AX can't read the field (terminals, some Electron apps), the keystroke form counts.

The run never exceeds 32 characters (older ones drop off). It lives only in memory, is never logged, and is cleared on every reset.

### Second source: typed fixes of PopTalk's output

`TypingWatch` already diffs the user's typed fix against the insert (`TypedCorrection.changes`). A change whose old and new words differ only by one family's variant ("6 PM" → "6pm") is the clearest evidence there is: the user rejected PopTalk's form. It counts as a **fix** observation, worth 3 typed ones (see "Thresholds"). It costs a few lines in `watchTyping`'s `done:`. This is the one source that was in the original issue, and it needs nothing new recorded.

## 2. Privacy exclusions

Checked at each keystroke where cheap; the rest are checked at a match, which is rare.

| Exclusion | Check | When |
|---|---|---|
| Secure input (password fields in browsers, Terminal's Secure Keyboard Entry, login and sudo dialogs) | `IsSecureEventInputEnabled()`: true drops the run. The tap mostly gets no keystrokes then anyway. | Every keystroke (a cheap call) |
| Password fields that don't enable secure input | Focused subrole `AXSecureTextField` (`CapturePolicy.isSensitive`) | At a match, before the readback, so no observation is recorded |
| Password managers | `CapturePolicy.passwordManagers` (`isSensitive`) | App switch: pause until the next switch |
| Private browser windows | `CapturePolicy.isPrivateWindow` | At a match |
| Terminals | `Terminal.isTerminal` (built-in list, detection, profile override) | App switch. **Excluded by default**: shell commands ("sleep 5m", "-n 6"), password prompts that don't enable secure input, and line-editor keys the run can't follow. A profile can turn learning on for one. |
| Code editors | A small built-in list (Xcode, VS Code, Zed, JetBrains IDEs, Nova), in `CapturePolicy` | App switch. Excluded by default: "6m" in code is a duration literal, not prose. A profile can turn learning on. |
| Per-app and per-site | App profiles (#96): a new `ContextSource.conventions`, "Learn and use writing conventions". "Don't read this app's screen" leaves it alone, since typing isn't the screen. | App switch, and the domain at a match |
| PopTalk's own inserts | Pasted (never enter the run), posted keystrokes ignored, run reset on insert, readback confirms only typed tokens | Always |
| Typing a password elsewhere | Secure input covers system and browser password fields. For a plain field, the worst case is a password that contains a catalogue form: one variant count goes up by 1, and the password itself is never stored (§3). | Always |

There is no "pause learning" menu item in v1. Since only variant counts are stored, a stray observation is harmless, and the list's per-item delete fixes it. Add the menu item if the owner wants it.

## 3. What gets stored

Only counts per catalogue variant. No matched tokens, no numbers, no neighbouring words. Every key in the file comes from the catalogue in code, so the file can't hold anything the user typed. The settings list shows each variant's example from the catalogue (always "6pm", whatever time was typed).

### File

`~/Library/Application Support/Poptalk/conventions.json`, next to `vocabulary.json`, `learned-terms.json` and `stats.json`. It is not synced and is mode 0600. It's written atomically and debounced (at most once a minute and at quit), since observations arrive while typing.

```json
{
  "version": 1,
  "since": "2026-12-10T09:00:00Z",
  "families": {
    "time.ampm": {
      "pinned": null,
      "variants": {
        "compact_lower": { "typed": 41, "fixed": 1, "weight": 37.2, "days": 12, "last": "2026-12-20" },
        "spaced_caps":   { "typed": 3,  "fixed": 0, "weight": 2.1,  "days": 2,  "last": "2026-12-11" }
      }
    }
  }
}
```

- `typed` and `fixed` are lifetime counts, for display.
- `weight` is the decayed evidence the decision uses: `typed + 3 × fixed`, with a half-life of 90 days, decayed at each update and at read.
- `days` counts the distinct days the variant was seen.
- `pinned` is the owner's "Always …" choice: a variant id, `"off"`, or null for learned.

**Size cap:** set by the catalogue, about 25 families and 80 variants, so under 10 KB. Keys that aren't in the current catalogue are dropped on load. When a family's definition changes, its version bumps and its counts reset. No other cap or pruning is needed.

### Starting catalogue

"Apply" says how v1 uses a family. **Postpass** means a context-free rewrite. **Learn only** means shown in the list, applied later via the formatter (§4).

| Family | Variants (catalogue example) | v1 |
|---|---|---|
| `time.ampm` | 6pm · 6 pm · 6PM · 6 PM · 6 p.m. | Postpass |
| `time.on_the_hour` | 6pm · 6:00pm (style follows `time.ampm`) | Postpass |
| `time.clock` | 6pm · 18:00 | Learn only |
| `unit.space` | 6m · 6 m, for a fixed symbol list: km m cm mm kg g mg l ml GB MB KB TB h min s ms | Postpass |
| `unit.form` | 5 km · 5 kilometers | Learn only |
| `number.thousands` | 10,000 · 10000 (5+ digits, not years) | Postpass, removing commas only (adding them could break IDs) |
| `number.small` | two · 2 (2–9 in prose) | Learn only: house style #59, needs context |
| `percent` | 5% · 5 percent | Learn only (the prepass always writes %) |
| `money.cents` | $5 · $5.00 | Postpass |
| `date.order` | Dec 9 · 9 Dec | Learn only |
| `date.ordinal` | Dec 9 · Dec 9th | Learn only |
| `date.month` | Dec 9 · December 9 | Learn only |
| `spell.email` | email · e-mail | Postpass |
| `spell.okay` | okay · OK · ok | Postpass |
| `spell.alright` | alright · all right | Postpass |
| `spell.wifi` | Wi-Fi · WiFi · wifi | Postpass |
| `spell.compounds` | setup · set-up; login · log-in; online · on-line (one family, one variant each: closed or hyphenated) | Postpass, for nouns only: "set up" and "log in" as verbs are two words and aren't matched |
| `spell.region` | US · UK, evidence pooled across a fixed pair list (color/colour, organize/organise, center/centre, gray/grey, traveled/travelled, about 40 pairs) | Postpass, per pair |
| `spell.toward` | toward · towards | Learn only (the recognizer usually hears which one was said) |
| `case.words` | internet · Internet; web · Web (mid-sentence) | Postpass |
| `abbr.vs` | vs · vs. | Postpass (never to or from "versus", which is a different word) |
| `abbr.eg` | e.g. · eg; i.e. · ie; etc. · etc | Postpass |
| `punct.dash` | — · spaced - · -- | Learn only |
| `punct.range` | 5-10 · 5–10 | Learn only |

Left out: sentence case, a final period, lists and line breaks. That's per-app layout, #177. Proper-noun spelling and casing is vocabulary's job, #87 and #130.

### Adding a family

One entry in `Conventions.catalogue` (PoptalkCore) carries:
- the id and display name;
- the variants, each with an id, its example, and an end-anchored match pattern;
- the family's version;
- for postpass families, a `render(variant, parts)` that writes a matched token in another variant.

Its tests:
- each variant's example matches only that variant;
- the matcher finds it at the end of a run, across a space where the family needs one ("6 pm");
- for postpass families, rendering is a round trip, idempotent, and leaves the skip zones alone (§4).

A family moves from learn-only to postpass only after the replay in §4. It's a code change with no file migration: unknown keys are dropped, a new family starts empty.

### Inspect and wipe

- **Inspect:** the Settings list (§5) shows every family with evidence, its variants' counts, its status and the pin. A "Show File in Finder" button reveals `conventions.json`. It's plain JSON with catalogue keys only, so the owner can read or diff it.
- **Wipe:** "Forget All…" asks for confirmation, then deletes the file. A per-family delete clears that family's counts but keeps its pin.
- Turning learning off asks whether to forget what was learned, as "Remember screen terms" does. Pins are kept either way; they're settings, not learned data.
- Wiping history, learned terms or stats doesn't touch this file, and wiping this file doesn't touch them.

## 4. Applying conventions to dictation output

### Options

- **(a) Deterministic postpass.** It rewrites only exact catalogue tokens to the convention's variant.
  - For: it works with every model, on raw fallbacks too, with "Format for the app" on or off, and at no latency. It's testable, idempotent and cheap to replay.
  - Against: it can only do context-free rewrites. Done for context-dependent families it would be exactly the "new prepass rules" the project avoids (the model decides contextual formatting).
- **(b) Written rules for the per-app formatter** (#170). The learned conventions become lines in the format prompt ("Write times as 6pm.").
  - For: it handles context-dependent families, and own styles can already do this by hand.
  - Against: it only runs with "Format for the app" on. Chat uses code rules only, so it never calls the model. Email and Prompt call the model only above 25 words. The built-in styles say "Write numbers, dates and times as they are in the text". A prompt that changes per user can't be benched as shipped. The format LoRA would need training rows with convention lines in the prompt before it follows them reliably.
- **(c) Mix.**

**Recommendation: (c), postpass now, formatter later.**

**Postpass (v1).** `Pipeline.applyConventions(text, conventions, keep:)` runs as the last step on a dictation's text: after cleanup, its guards and `format`, before `fitToCursor`. It also runs on raw-fallback, Verbatim and skip-gate inserts. These rules apply:
- It rewrites only tokens of postpass families whose decision is a variant (learned or pinned).
- It skips zones: URLs, email addresses, file paths, `code` spans, anything glued to letters ("v6pm", "6mm2"), and any `keep` term (saved vocabulary and screen terms, so "Wi-Fi Direct" spelled from the screen stays).
- It preserves a capital at the start of a sentence ("Okay," → "Ok," when the convention is "ok").
- It's off for Shift-raw inserts (#131: the user asked for the transcript as heard). It's also off for voice edits in v1: they rewrite the user's own text, which already follows their conventions.
- It respects the profile's `ContextSource.conventions` for the target app: off means no rewrites there.
- It marks a trace stage `conventions` with a count of rewrites (no text), so the timing log and history show when it fired.

Because `formatKeepsWords` and `canonical` already treat "7pm" and "7 PM" as one word, the postpass can't trip the format word check. It runs after it anyway.

**Formatter (later, separate issue).** Learn-only families are shown with "learned, not applied". Applying them needs:
- an optional `<conventions>` line in the format prompt, only when "Format for the app" is on;
- format training rows from the Claude teacher that include that line, since the format LoRA must see it in training;
- a format bench run.

Until then, an own style's prompt can state them by hand, as now.

### Thresholds

For each family, with `W` the sum of its variants' decayed weights:
- **Applied** when one variant has weight ≥ 5, was seen on ≥ 3 distinct days, and holds ≥ 80% of `W`. The day rule stops one long chat thread from deciding; the share rule stops a mixed habit from being forced.
- **Mixed** when `W` ≥ 5 but no variant passes. Nothing is rewritten; PopTalk's own output stays. This is how conflicts are handled: a user who types both "6pm" and "6 PM" gets neither forced. The list shows "Mixed: 6pm 55% · 6 PM 45%" and suggests pinning one.
- **Learning** below that, shown as "Learning (3 of 5)".
- **Pinned** always wins: "Always 6pm" applies at once with no evidence, and "Off" never rewrites. A pin is how the owner gets "6pm" on day one, the stated preference from the issue's counts comment.
- **Fixes:** one typed fix toward a variant adds 3, so a fix and two typed uses over 3 days apply it.
- **Decay:** the 90-day half-life lets a changed habit take over within a few weeks of consistent use, with no reset.

Conventions are **global** in v1. Per-app conventions ("6pm" in chat, "6:00 PM" in email) would split evidence that's already thin. #177 learns per-app layout separately. See Q5.

### Bench and replay (per CLAUDE.md)

- **Unit tests** cover each postpass family: rewrites, idempotence, skip zones, keep terms, sentence-start case, and no change with no convention.
- **Bench:** none needed for v1. With no conventions file, the postpass is a no-op, so the d/e/s bench and held-out scores can't move. No prompt or model changes.
- **Replay: needed.** The postpass is a pipeline step, so it's a ship-gate change. `PoptalkBench` gains `--conventions FILE`, passed through by `scripts/replay.zsh`.
  - Run current main and the branch back to back, with a fixture file pinning one variant per postpass family. The fixture is written by Claude: generic, with no history content.
  - Counts only: raw fallbacks, timeouts and stray list markers must match main, plus the number of inserts the postpass changed.
  - Add a check that every changed insert differs from main only in catalogue tokens: a word diff whose hunks all match a family pattern. Report counts, never text.
- **Formatter path (later):** a format bench run plus format training rows and a retrain, which needs the owner's go-ahead for GPU time. Then a replay with `--format on`.

## 5. Settings UI

Settings already has 9 tabs at 580 pt (#202), and a 10th would need about 625 pt. So this goes in the **Context** tab as a section, with the list in a sheet. That follows "Remember screen terms" (toggle in Context) and the style editor (sheet).

```text
┌─ Context ──────────────────────────────────────────────────────────┐
│  …context sources…                                                 │
│                                                                    │
│  Writing conventions                                               │
│    [ ] Learn how I write from my typing                            │
│        Counts how you write times, units and some spellings as     │
│        you type, so dictations match. Keeps counts only, never     │
│        what you typed. Not in password fields, password managers,  │
│        private windows, terminals or code editors.                 │
│    4 applied · 2 learning · 1 mixed              [Conventions…]    │
│                                                                    │
│  …history…                                                         │
└────────────────────────────────────────────────────────────────────┘
```

The sheet is 560 pt wide:

```text
┌─ Writing conventions ──────────────────────────────────────────┐
│  Learned from your typing since 10 Dec 2026. Counts only.      │
│                                                                │
│  Convention      Seen                     Use                  │
│  Times           6pm 41 · 6 PM 3          [Learned: 6pm  ▾] 🗑 │
│  Units           6m 12 · 6 m 1            [Learned: 6m   ▾] 🗑 │
│  email           email 9 · day 2 of 3     [Learning      ▾] 🗑 │
│  OK              ok 6 · okay 5            [Mixed         ▾] 🗑 │
│  Spelling        UK 14                    [Learned: UK   ▾] 🗑 │
│  Small numbers   2 30 · two 8             not applied yet    🗑 │
│                                                                │
│  Excluded: password managers, private windows, terminals and   │
│  code editors; per app in Apps.                                │
│  [Show File in Finder]                          [Forget All…]  │
└────────────────────────────────────────────────────────────────┘
```

- **Toggle:** "Learn how I write from my typing", **off by default**. Turning it on shows a one-time confirmation: it reads keystrokes as you type, keeps counts only, and excludes what's listed above. Turning it off offers to forget what was learned.
- **List:** families with evidence or a pin, newest first. The Use picker offers Learned (the default) / Always \<each variant\> / Off. Learn-only families show "not applied yet" instead of a picker. The trash icon clears that family's counts.
- **Pins work with learning off.** The sheet is always reachable, and with no evidence it lists the postpass families so they can be pinned.
- **Excluded apps:** built-ins are named in the footer. Per-app exclusion is a profile toggle in the Apps tab, "Learn and use writing conventions", so there's no second app list to keep in sync. Excluding a terminal from the built-in default happens there too: the toggle reads on for a terminal only if a profile says so.
- `docs/settings.md`, README and how-it-works get a paragraph each, including the privacy line on keystrokes.

## Rollout

1. Build the learner and store with the postpass behind the toggle. Run it for a week with the owner's toggle on.
2. Run `scripts/convention-counts.zsh` on `conventions.json` (counts only) to see which families have evidence and which read Mixed. That answers what history couldn't.
3. Ship the postpass families that showed up, after the replay. Open the formatter issue only if a learn-only family turns out strong. The likely one is small numbers, which is also where PopTalk differs most (35 inserts).

## Build size

About one branch, roughly 900 lines including tests:

- **PoptalkCore** `Conventions.swift`: the catalogue, the end-anchored matcher, `ConventionStore` (load, decay, decide, pin, forget, 0600 atomic write) and `applyConventions` with its skip zones. About 400 lines, plus about 300 lines of tests.
- **App:**
  - `TypingLearner`: run buffer, resets, exclusions and the async readback, fed from `Hotkey.handle`; the tap mask gains mouse-down.
  - The typed-fix hook in `watchTyping`, the postpass hook in `Pipeline`, and the profile source.
  - About 200 lines.
- **Settings:** the section, the sheet and the profile toggle. About 150 lines.
- **Bench:** `--conventions` for replay, about 20 lines. `scripts/convention-counts.zsh`.

No model or prompt change. The replay is the ship gate (§4).

## Open questions for the owner

1. **Default off?** Recommended: off. Reading keystrokes is a bigger privacy step than anything PopTalk does now, and the measured gain is small. You turn it on for yourself.
2. **Terminals and code editors excluded from learning by default?** Recommended: yes, with a per-app profile to opt one in. Shell commands and password prompts would skew units and numbers. Conventions still apply to dictations in terminals.
3. **v1 applies only context-free families (postpass), and small numbers, dates and dashes stay learn-only until format training rows exist?** Recommended: yes. This keeps contextual formatting with the model.
4. **"Always …" pins, usable with learning off?** Recommended: yes. They give "6pm" today, the stated preference from the issue's counts comment, for the cost of a picker.
5. **Global or per-app conventions?** Recommended: global for v1. Per-app splits thin evidence, and #177 already covers per-app layout.
