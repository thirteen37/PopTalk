# Writing conventions learned from typing (#199): proposal

Status: proposal, revision 2. The owner's decisions on the issue are fixed:
- PopTalk learns conventions from everything the user types in any app, not only from fixes to its own dictations.
- It's a switch in Settings.
- Its store is separate from history, screen context and `LearnedTerms`, so it can be inspected and wiped on its own.

Revision 2 adds the owner's review decisions:
- Conventions are data: a rule engine with regex forms and write templates, built-in and user rule files.
- Settings may be for power users.
- Open-ended word matching learns casing, compounds and spellings for any word.
- Unit words ("6 meters" → "6m") are a postpass.
- Fine grammar (the Oxford comma, the final period) is learned per app and applied through the per-app formatter.

## Summary

- **Capture.** A writing-conventions learner reads the user's own keystrokes through the event tap PopTalk already runs (`Hotkey`). It keeps a rolling buffer of at most 64 characters, in memory only. When a word or a message ends, it matches the buffer against the **rules**. On a match it does one AX readback near the caret to confirm what the field shows.
- **Rules are data.** Each rule has forms. Each form has a `match` regex with named groups, a `write` template and an example. Built-in rules ship in a bundled rules file; the user's own rules go in a second file in the same format. At load, every rule must pass checks on its examples, or it is disabled and flagged in Settings. There are two kinds of rule:
  - **Rewrite** rules are context-free: times, units, thousands, cents, percent, date forms, a few spellings. They are global, and a deterministic **postpass** applies them to dictation output once evidence is strong.
  - **Style** rules cover fine grammar that depends on where the user writes: Oxford comma, final period, the case of a message's first letter, small numbers, dashes. They are learned **per app**, falling back to the app's group (chat, email, prompt, other). They are applied as plain-language lines passed to the per-app formatter (#170), which needs format training rows first.
- **Open-ended word pairs.** Words PopTalk writes are compared with the forms the user types, normalized (lowercase, no hyphens, dots or spaces). That learns "email" over "e-mail", "GitHub" over "Github", or "setup" over "set up", for any word, with no list. Only the differing pairs are stored, with counts, and the postpass applies them.
- **Storage.** Counts only, in `conventions.json`: per rule form, per word pair, and per app for style rules. No sentences, no matched numbers.
- **Pins.** Every rule, word pair and per-app style rule can be pinned. A pin works with learning off.
- **Default and exclusions.** The switch is **off by default**. Learning skips secure input, password fields, password managers, private windows, terminals, and (by default) code editors. Terminals are always excluded in v1 (owner's decision): besides passwords they hold API keys and tokens, and a window title can't reliably say what's running. Per-app exclusion reuses App profiles (#96).
- **#177 (per-app layout)** is subsumed: its learning becomes #199's style rules, in the same store.

From history, the payoff of the rewrite rules alone is small, and history itself is no evidence of the user's conventions (see "Measure first"). Of 1,215 inserts, 31 (2.6%) contain a token a v1 rewrite rule covers. With the best guess at the user's conventions, about 10 (0.8%) would change. The style rules and word pairs can't be estimated from history at all.

## Measure first: what history can tell today

Counts only, no GPU. The data is opt-in history from all Macs, 20 Nov to 9 Dec 2026: 1,256 requests, 1,215 inserts and 12 typed fixes. Each convention's forms were matched by regex in PopTalk's inserted text and in the recorded `<screen>` block. Screen lines were deduped, and text PopTalk had inserted earlier was removed. The script is throwaway; the build would add `scripts/convention-counts.zsh` alongside `style-counts.zsh`.

| Convention | PopTalk wrote (tokens) | Chat-app screen (2,714 lines) | Terminal screen (24,321 lines) |
|---|---|---|---|
| am/pm time | "6 PM" 2, "6 p.m." 1, "6pm" 0 | "6 PM" 71, "6pm" 58, "6 pm" 3 | "6 PM" 586, "6pm" 19 |
| Unit spacing | "6m" 1 | "6m" 14, "6 m" 3 | "6m" 3,779, "6 m" 994 |
| Unit word or symbol | words 4, symbols 1 | words 29, symbols 5 | symbols 1,774, words 166 |
| Small numbers 2–9 | words 40, digits 3 | digits 107, words 12 | digits 2,533, words 759 |
| okay / ok / OK | okay 9 | ok 21, okay 7, OK 2 | OK 79, ok 25, okay 13 |
| email / e-mail | email 6 | email 5 | email 66, e-mail 1 |
| alright / all right | 4 / 2 | none | 2 / 0 |
| US / UK spellings | US 5 | US 3, UK 1 | UK 64, US 43 |
| Thousands separator | none | plain 31, comma 13 | plain 311, comma 177 |

What this says:

1. **Typed fixes carry no convention signal.** 0 of 12 typed fixes change any convention's form. (The issue's earlier pass found the same for times alone.)
2. **Screen text is not evidence of the user's conventions.** In chat apps it mixes the user's messages with everyone else's and with UI timestamps. Adding a second Mac's history flipped the chat-app am/pm majority from "6pm" to "6 PM". Terminal screens are dominated by app UI and agent output. This is why learning from typing is right: nothing PopTalk records today separates the user's writing from other text.
3. **PopTalk rarely writes rewrite-rule tokens.** 66 of 1,215 inserts (5.4%) contain any of these tokens. 44 (3.6%) use a form other than the chat-screen majority:
   - small numbers as words: 35 (now a per-app style rule);
   - "okay": 9;
   - am/pm: 1.
4. **PopTalk is inconsistent with itself.** It wrote "alright" 4 times and "all right" twice. A learned or pinned convention would at least make it consistent.
5. **Most dictations go to terminals** (85% of this Mac's requests). Terminals are excluded from learning by default (Q2), so the evidence has to come from typing elsewhere.
6. **No history estimate is possible for the other two parts.**
   - Style rules: the final period and the Oxford comma in the user's own writing per app aren't in history.
   - Word pairs: the user's typed spellings aren't in history either.

A week of the learner running with the postpass off measures all three cheaply (see "Rollout").

## 1. Capture

### Options

| | Event tap (keystrokes) | AX value diffs of the focused field | Mix (recommended) |
|---|---|---|---|
| What it sees | Characters the user typed, in order | The field's text after every change | Keystrokes, confirmed by a readback of the text near the caret |
| Cost | Negligible: the tap already fires on every keyDown, and appending a character is O(1) | High: it reads the whole field value per change (a long document is tens of KB per keystroke, debounced or not), and it re-registers an `AXObserver` on every focus change | Keystroke cost, plus one `AXStringForRange` of about 64 characters per *matched* token |
| Autocorrect, text replacements, smart dashes | Misses them (they happen inside the app) | Sees them | Sees them, via the readback |
| Pastes, other people's text, app-generated text | Never sees pasted text (⌘V is a shortcut) | Can't tell them from typing: a paste, a collaborator's edit and an app re-render all look like changes | Never learns them: the readback only confirms a token that was typed |
| Terminals, apps with no AX text | Works | Doesn't work | Works, from keystrokes alone (no readback) |
| Privacy | Keystrokes only | Reads whole documents into memory, other people's text included | Keystrokes plus about 64 characters near the caret, both in memory only |
| Reliability | Good for short tokens typed in one run; moving the caret breaks the run | Flaky: Electron and Chrome need `AXManualAccessibility`, and some apps send no value notifications (`TypingWatch` already lives with this) | Good: the keystroke run says "the user typed it", the readback says "this is what the field shows" |

**Recommendation: the mix.** The tap decides what counts as typing. The readback only confirms or corrects a token that already matched, and it runs off the tap callback.

### Rebuilding typed text from keystrokes

A `TypingLearner`, fed by `Hotkey.handle`, rebuilds the text. The tap's mask gains `leftMouseDown` and `rightMouseDown`, used only to reset the run. The tap stays `.listenOnly`; Accessibility is already granted, so no new permission is needed.

- **Characters:** `CGEvent.keyboardGetUnicodeString` gives the layout-aware character, with Shift and ⌥ applied. Key repeats count as keystrokes.
- **Shortcuts:** an event with ⌘ or ⌃ resets the run. ⌘V, ⌘Z and ⌘A change the text in ways the run can't follow.
- **Deletion and movement:** Backspace (keycode 51) pops one character. ⌥⌫, forward delete, arrows, Home/End, Page Up/Down, Escape, a mouse down, an app switch or a focus change reset the run.
- **Return:** goes into the run as `\n`. The style rules use it to find a message's or paragraph's end (§3). The run then keeps only that `\n`, so the next run starts "at a message start". **Tab** ends the word and resets the run.
- **Selection:** a typed character with a selection replaces it. The run can't see selections, but a selection only exists after an arrow or mouse action, and both already reset the run.
- **IME and dead keys:** capture pauses while the input source isn't ASCII-capable (`TISCopyCurrentKeyboardInputSource`, `kTISPropertyInputSourceIsASCIICapable`). A key that yields no character, or a non-ASCII one, drops the current word. English only, per the project scope.
- **Synthetic keystrokes:** events posted by any process are ignored. That covers text expanders, remote-control apps and PopTalk itself. The tap already skips PopTalk's own pid; this widens the check to any posting process (`eventSourceUnixProcessID` ≠ 0; the build must confirm this field's value for hardware events). PopTalk's dictation arrives by a ⌘V paste, so it never enters the run, and the run is also reset when PopTalk inserts.
- **When to match:** at a word end (space, punctuation, Return), the rules' end-anchored `match` patterns run against the run. So does the word-pair check (§4). With no match, nothing happens.
- **On a match:** the token goes to an async check, off the tap callback (a slow callback gets the tap disabled). The check reads up to 64 characters before the caret (`AXSelectedTextRange` plus `AXStringForRange`).
  - If the field still ends in a form of the same rule, that form is the observation. Autocorrect, smart dashes and text replacements land here.
  - If it ends in something else (the user moved on, or the app rewrote it), the observation is dropped.
  - If AX can't read the field (terminals, some Electron apps), the keystroke form counts.

The run never exceeds 64 characters; the oldest characters drop off. It lives only in memory, is never logged, and is cleared on every reset.

### Second source: typed fixes of PopTalk's output

`TypingWatch` already diffs the user's typed fix against the insert (`TypedCorrection.changes`). A change whose old and new words differ only by one rule's form ("6 PM" → "6pm") counts as a **fix** observation. So does a change that differs only by a word pair's normalized key ("Github" → "GitHub"). A fix is worth 3 typed observations (§5). It costs a few lines in `watchTyping`'s `done:`.

## 2. Privacy exclusions

These are checked at each keystroke where that's cheap; the rest are checked at a match, which is rare.

| Exclusion | Check | When |
|---|---|---|
| Secure input (browser password fields, Terminal's Secure Keyboard Entry, login and sudo dialogs) | `IsSecureEventInputEnabled()` true drops the run. The tap mostly gets no keystrokes then anyway. | Every keystroke (a cheap call) |
| Password fields that don't enable secure input | The focused element's subrole is `AXSecureTextField` (`CapturePolicy.isSensitive`) | At a match, before the readback: nothing is recorded |
| Password managers | `CapturePolicy.passwordManagers` (`isSensitive`) | App switch: pause until the next one |
| Private browser windows | `CapturePolicy.isPrivateWindow` | At a match |
| Terminals | `Terminal.isTerminal`: built-in list, detection, profile override | App switch. **Always excluded in v1, no profile opt-in** (owner, 2026-12-09: terminals also hold API keys and tokens, and the window title can't reliably tell an AI prompt from a shell). Shell commands ("sleep 5m", "-n 6"), password prompts that don't enable secure input, and line-editor keys the run can't follow would all skew the counts. |
| Code editors | A small built-in list in `CapturePolicy`: Xcode, VS Code, Zed, JetBrains IDEs, Nova | App switch. Excluded by default: "6m" in code is a duration literal, not prose. A profile can turn learning on. |
| Per app and per site | App profiles (#96) get a new `ContextSource.conventions`, "Learn and use writing conventions". "Don't read this app's screen" leaves it alone, since typing isn't the screen. | App switch, and the domain at a match |
| PopTalk's own inserts | They're pasted, so they never enter the run; posted keystrokes are ignored; the run resets on insert; the readback confirms only typed tokens | Always |
| Typing a password elsewhere | Secure input covers system and browser password fields. In a plain field, the worst case is a password containing a rule's form: one count goes up by 1, and the password itself is never stored (§5). A word pair needs PopTalk to have written the same word recently (§4). | Always |

## 3. The rule engine

Every convention is data. The engine is code: it matches, renders, checks and applies rules. It knows nothing about times or units.

### Rule format

Rules are a JSON array. A rule:

```json
{
  "id": "time.ampm",
  "name": "Times",
  "kind": "rewrite",
  "version": 1,
  "forms": [
    { "id": "compact_lower", "example": "6:30pm",
      "match": "(?<h>\\d{1,2})(?::(?<m>\\d{2}))?(?<ap>[ap])m",
      "write": "{h}{m?:}{ap|lower}m" },
    { "id": "spaced_caps", "example": "6:30 PM",
      "match": "(?<h>\\d{1,2})(?::(?<m>\\d{2}))? (?<ap>[AP])M",
      "write": "{h}{m?:} {ap|upper}M" },
    { "id": "dotted", "example": "6:30 p.m.",
      "match": "(?<h>\\d{1,2})(?::(?<m>\\d{2}))? (?<ap>[ap])\\.m\\.",
      "write": "{h}{m?:} {ap|lower}.m." }
  ]
}
```

Fields:
- `id`: a stable key.
- `name`: shown in Settings.
- `kind`: `rewrite` or `style`.
- `version`: bump it when the forms change; that rule's counts reset.
- `pool` (optional): rules with the same pool share evidence by form id (see below).
- `enabled` (optional): `false` disables the rule. A user rule with a built-in's `id` replaces that built-in.

Each form has:
- `id`;
- `example`, required;
- `match`, a regex with named groups. The engine adds the token boundaries itself: no letter or digit may touch either side of a match.
- `write`, a template. It's optional: a form without `write` is counted but never written. For example, a thousands rule that can remove commas but must never add them to an ID.
- for style rules only, `instruction`: the plain-language line given to the formatter (§6).

**Pools** share evidence across rules that are the same habit with different words. For example:
- `unit.length` holds `unit.meter`, `unit.kilogram`, … with forms `compact`, `spaced` and `word`;
- `spell.region` holds `spell.color`, `spell.organize`, … with forms `us` and `uk`.

Typing "6kg" then counts towards writing "6 meters" as "6m". Pooled rules show as one row in Settings.

### Templates

A template is literal text with placeholders. It never runs code.
- `{g}`: the named group's text, or nothing if the group didn't match.
- `{g?text}`: `text` followed by the group's value, or nothing if the group didn't match. So `{m?:}` gives ":30" or nothing.
- `{g|filter|filter}`: filters, applied in order, from a fixed set:
  - `upper` and `lower`;
  - `nocommas` and `commas` (thousands separators on digits);
  - `ordinal` ("9" → "9th");
  - `s` ("s" unless the group is "1", for "1 meter" / "6 meters").
- `{{` and `}}` are literal braces.

The engine never invents a group's text: a group the forms can't all capture must be optional (`?`) in every template.

### Load checks

The checks run when the app starts, and when the user reloads a rules file. For each rule:
1. **Each example matches only its own form.** It must match its own `match` as a whole token, and no other form of the same rule.
2. **Rendering round-trips.** Parse each example with its form, render it in every form that has a `write`, and parse the result with that form. The groups must come back the same.
3. **Rendering is idempotent.** Each example rendered in its own form gives itself back (when the form has a `write`), and rendering twice gives what rendering once does.
4. **Engine checks:**
   - every regex compiles;
   - every template only uses groups and filters that exist;
   - the forms of a rule match no other rule's example (so two rules can't fight over a token);
   - each regex stays under 5 ms on a 2 KB stress string, which guards against a backtracking user regex.

A failing rule is **disabled** and shown in Settings with a warning icon and the first failing check, such as "example '6 pm' also matches form spaced_caps". The other rules still load. A failing built-in is a test failure: a unit test runs the same checks on the bundled file.

### Skip zones and other engine rules

These hold for every rule and every word pair; no rule can turn them off.
- **Text never rewritten:** URLs, email addresses, file paths, `code` spans, any token glued to letters or digits ("v6pm", "6mm2"), and any `keep` term (saved vocabulary and screen terms, so "Wi-Fi Direct" spelled from the screen stays).
- **No postpass** on Shift-raw inserts (#131: the user asked for the transcript as heard), or on voice edits in v1 (they rewrite the user's own text, which already follows their conventions).
- **The app's profile:** if `ContextSource.conventions` is off for the target app, nothing is rewritten there.
- **Sentence starts:** a token that starts a sentence keeps a capital first letter after rendering ("Okay," → "Ok," when the convention is "ok").
- **Order:** user rules run first, then built-ins, then word pairs. A span one rule rewrote is locked against the rest.

### Built-in rules (v1)

**Rewrite** rules are global and applied by the postpass.

| Rule or pool | Forms (examples) | Notes |
|---|---|---|
| `time.ampm` | 6pm · 6 pm · 6PM · 6 PM · 6 p.m. | Minutes ride along via `{m?:}`. "6:00" → "6" needs a filter that drops zeros: later. |
| `unit.length` (pool: meter, kilometer, centimeter, millimeter, kilogram, gram, milligram, liter, milliliter) | 6m · 6 m · 6 meters | **The owner's example**: "6 meters" → "6m", "5 kilograms" → "5kg". `word` writes `{n} meter{n\|s}`. A typed "6m" counts for this pool even when it meant minutes; accepted. |
| `unit.data` (pool: KB, MB, GB, TB) | 5GB · 5 GB · 5 gigabytes | Its own pool: people space "5 GB" and "6m" differently. |
| `unit.time` (pool: hour, minute, second, millisecond) | 5min · 5 min · 5 minutes | Its own pool, so "6m" (meters) evidence doesn't push "5 minutes" → "5min" in prose. |
| `number.thousands` | 10,000 · 10000 | The comma form has no `write`: commas are removed, never added. |
| `money.cents` | $5 · $5.00 | |
| `percent` | 5% · 5 percent | The prepass always writes %; this lets a "percent" writer have the word back. |
| `date.ordinal` | Dec 9 · Dec 9th | Uses `ordinal`. |
| `date.order` | Dec 9 · 9 Dec | |
| `spell.okay` | okay · OK · ok | Not caught by word pairs: "okay" and "ok" normalize differently. |
| `spell.alright` | alright · all right | Same. |
| `spell.region` (pool of about 40 pairs: color/colour, organize/organise, center/centre, gray/grey, traveled/travelled, …) | us · uk | Evidence pools across all pairs. |

Spellings that differ only by case, hyphens, dots or spaces (email/e-mail, Wi-Fi/wifi, setup/set-up, login/log-in, e.g./eg, vs/vs., internet/Internet) need no rule: word pairs (§4) learn them for any word.

**Style** rules are learned per app and applied by the formatter (§6). Their forms have `match` and `instruction`, and no `write`.

| Rule | Forms (examples): instruction |
|---|---|
| `punct.oxford_comma` | "tea, milk, and eggs": "Put a comma before the and/or that ends a list of three or more." · "tea, milk and eggs": "No comma before the and/or that ends a list." |
| `punct.final_period` | "see you then.⏎": "End the message with a period." · "see you then⏎": "Leave out the period at the end of the message; keep ? and !." (⏎ is the `\n` from Return.) |
| `case.message_start` | "⏎Sounds good": "Start with a capital letter." · "⏎sounds good": "Start with a lowercase letter unless the first word is I or a name." |
| `number.small` | "2 people": "Write numbers under ten as digits." · "two people": "Write numbers under ten as words." |
| `punct.dash` | "late — sorry": "Use an em dash for a break in a sentence." · "late - sorry": "Use a spaced hyphen for a break in a sentence." |

`number.small` moved here from the rewrite list: whether to write "two" or "2" depends on context and on the medium, so it's the model's job (project rule) and per app (owner decision).

### User rules

The user's rules live in `~/Library/Application Support/Poptalk/convention-rules.json`, next to `conventions.json`, in the same format. "Open Rules File" in Settings creates it with one disabled example rule, and "Reload Rules" re-runs the load checks.
- **Rewrite** user rules apply with **no replay** (owner decision). The load checks and the engine's skip zones are their guard.
- **Style** user rules reach the formatter too, but the format model was never trained on their instruction. Settings marks them "untrained": they work as far as the model follows a new instruction.

### Adding a rule, or a new rule kind

- **A new rewrite or style rule** is data only. For a user rule, that's an edit to the file. For a built-in rule, it's an edit to the bundled file, and the unit test re-runs the load checks.
  - A built-in rewrite rule also needs the replay before it ships (§6).
  - A built-in style rule also needs format training rows for its instructions, and a format bench run (§6).
- **A new kind** is code. Examples: a layout kind for line breaks and lists (#177's remainder), or a kind keyed by something other than app. It needs:
  - when to evaluate (word end, Return, a typed fix);
  - how it applies (postpass, formatter, or something new);
  - its own load checks;
  - for a formatter kind, training rows.

  The rule format gains the kind name; nothing else in the files changes.

## 4. Open-ended word pairs

The aim is to learn casing, compounds and spellings for any word, without listing the words first.

- **What PopTalk wrote, in memory only.** Every dictation PopTalk inserts adds its words, and adjacent word pairs, to a bounded in-memory index: normalized key → the form PopTalk wrote. The key is lowercased with hyphens, dots and spaces stripped, so "set up", "set-up" and "setup" are all `setup`. The index keeps the last 2,000 distinct keys and is lost at quit. Dictation text is never persisted outside history (project rule). With history on, the index is seeded at launch from history's recent inserts, in memory.
- **What the user typed.** At each typed word end, the word, and the last two words joined, are normalized and looked up. A hit whose typed form differs from PopTalk's form records a pair: key, PopTalk's form, the user's form +1. Once a key is stored, typing PopTalk's own form counts too (+1 to PopTalk's form), so conflicts and thresholds work as for rules.
- **What is ignored:**
  - a case-only difference when either occurrence starts a sentence or is all caps;
  - words of 1 letter, and tokens with digits (those are the rules' domain);
  - keys any rule form matches (the rule wins);
  - anything typed in excluded apps.
- **Typed fixes.** A fix that changes a word only by its normalized key ("Github" → "GitHub") is a fix observation, worth 3.
- **What's stored.** Only keys where the user's typed form differed from PopTalk's at least once: the key, each form with its counts, and a pin. That is single words or word pairs PopTalk itself wrote, with no context. They sit in the same file as everything else (§5).
- **How they apply.** The postpass replaces PopTalk's form of the word with the user's form, under the same thresholds as rules (§6), after the rules and inside the same skip zones. Pairs are global.

Overlap with vocabulary: a saved term is a `keep` term, so word pairs never rewrite it. A pair that keeps showing up for a name ("Github" → "GitHub") can be moved to Vocabulary from Settings, as learned screen terms can (#87).

## 5. Storage

### File

`~/Library/Application Support/Poptalk/conventions.json` sits next to `vocabulary.json`, `learned-terms.json` and `stats.json`.
- It is not synced, and its mode is 0600.
- Writes are atomic and debounced: at most once a minute, and at quit.

```json
{
  "version": 2,
  "since": "2026-12-10T09:00:00Z",
  "rules": {
    "time.ampm": { "pinned": null, "forms": {
      "compact_lower": { "typed": 41, "fixed": 1, "weight": 37.2, "days": 12, "last": "2026-12-20" },
      "spaced_caps":   { "typed": 3,  "fixed": 0, "weight": 2.1,  "days": 2,  "last": "2026-12-11" } } },
    "unit.length": { "pinned": "compact", "forms": { } }
  },
  "words": {
    "email": { "pinned": null, "wrote": "e-mail", "forms": {
      "email":  { "typed": 9, "fixed": 0, "weight": 8.7, "days": 5, "last": "2026-12-19" },
      "e-mail": { "typed": 0, "fixed": 0, "weight": 0,   "days": 0, "last": null } } }
  },
  "apps": {
    "com.example.chat": { "punct.final_period": { "pinned": null, "forms": { } } },
    "com.example.browser|mail.example.com": { "punct.oxford_comma": { "pinned": null, "forms": { } } }
  }
}
```

- **Rule keys:** pooled rules are stored under the pool's id.
- **Per-form counts:**
  - `typed` and `fixed` are lifetime counts, for display.
  - `weight` is the evidence the decision uses: `typed + 3 × fixed`, decayed with a 90-day half-life at each update and at read.
  - `days` counts the distinct days the form was seen.
- **Pins:** `pinned` holds a form id, `"off"` (never rewrite), or null (follow the evidence).
- **`apps`** holds style-rule evidence only, keyed by bundle ID. For a browser, the key is bundle ID plus host, as App profiles match. Group evidence is the sum over a group's apps, computed at read and not stored.

**Size caps:**
- Rules are bounded by the rule files, and keys of unknown or disabled rules are dropped on load.
- Words: at most 500 keys, least recently seen dropped first, and a key unseen for 180 days goes.
- Apps: at most 100 keys, least recently seen dropped first.

The file stays under about 200 KB.

### Inspect and wipe

- **Inspect** in Settings (§7). "Show File in Finder" reveals the file: plain JSON whose keys are rule ids, normalized words and bundle IDs.
- **Wipe:**
  - "Forget All…" asks first, then deletes `conventions.json`. The user's rules file is a setting and is kept.
  - Each row's delete clears that rule's, word's or app rule's counts, and keeps its pin.
- Turning learning off offers to forget what was learned, as "Remember screen terms" does. Pins are kept.
- Wiping history, learned terms or stats doesn't touch this file, and wiping this file doesn't touch them.

## 6. Applying conventions

### Rewrite rules and word pairs: the postpass

`Pipeline.applyConventions(text, conventions, keep:)` is the last step on a dictation's text: after cleanup, its guards and `format`, before `fitToCursor`.
- It also runs on raw-fallback, Verbatim and skip-gate inserts, so it works with any model and with "Format for the app" off.
- It marks a trace stage, `conventions`, with a count of rewrites and no text.
- It can't trip the format word check: `formatKeepsWords` and `canonical` already treat "7pm" and "7 PM" as one word, and it runs after that check anyway. Unit words are the exception: "meters" → "m" changes a word, but nothing checks after the postpass.

This was option (a), extended to data-driven rules. It stays within the project's rule that contextual formatting is the model's job: every rewrite rule must pass the round-trip check, so it can only re-spell a token, never interpret context.

### Style rules: the per-app formatter

Style rules can't be regex rewrites: where the Oxford comma goes, or whether a message ends, takes reading the text. They go to the format step (#170) as plain-language lines, through the own-style path:

1. **Resolve the conventions for the target.** For the target app (bundle ID, or bundle ID plus host), each style rule's decision is:
   - the app's evidence if it passes the thresholds;
   - else its **group's** (chat, email, prompt, other, as `AppFormat.automatic` groups apps);
   - else none.

   **No global fallback**: these differ by medium by definition (owner: the final period and fine grammar are for formal media), so a global majority would push one medium's habit onto another. Global totals are shown in Settings for information only.
2. **Call the model only when a rule is broken.** Each resolved rule's *other* forms are matched against the dictation's text. If none matches, the text already follows the convention, or the rule doesn't apply (no list, so no Oxford comma), and the formatter isn't called for it. That keeps the model call off most dictations. An edited or own style has `minWords` 0, so it would otherwise call the model every time.
3. **Append to the style.** The `instruction` lines of the broken rules are added after the app's style prompt, under "Conventions here:". With style None, they make a minimal own style: `formatRules` plus those lines.
4. **Override Chat's code rules.** Learned rules beat `chatRules`: if `punct.final_period` or `case.message_start` resolves for a chat app, that step of `chatRules` is skipped and the rule applies instead.
5. **Check the reply.** It still passes `formatKeepsWords`, as now, and falls back to the unformatted text if not. It is also re-checked against the instructed form's `match`; the change is kept only if the broken form is gone.

Style rules apply only with "Format for the app" on (Q4). With it off, they are learned and shown, not applied.

### Format training rows needed

The format fine-tune (#170) has only seen the built-in style prompts. Before style rules ship:

- **Rows.** About 150 rows per instruction form, roughly 1,500 for the five v1 style rules. Each row:
  - **Prompt:** a built-in or own style prompt, plus a "Conventions here:" block of 1 to 3 instruction lines. Sides are sampled evenly, so the model learns both directions: comma and no comma, period and no period.
  - **Input:** cleanup-style text written by the Claude teacher (`PoptalkDatagen`, project rule), with lists, message ends and small numbers present where the sampled rule needs them.
  - **Target:** the teacher's formatted text.
- **Code checks** drop a row unless:
  - it passes `formatKeepsWords`;
  - the instructed form's `match` hits where the rule applies, and the opposite form's doesn't (the style rules' own regexes are the checker);
  - it passes the usual personal-data scan (the claude-p profile leak).
- **Control rows:** about 20% of the mix has no conventions block, so default behaviour holds.
- **Bench:** format bench cases with conventions, as `FormatCase` with `prompt` set, written by Claude; a per-rule pass rate in the bench table.
- **Retrain:** retrain the format adapter. That's GPU time, so ask the owner first. Then a replay with `--format on`, back to back with main.

### Thresholds (rules, word pairs and per-app style alike)

For each rule (or pool), word key, or app × style rule, with `W` the sum of its forms' decayed weights:
- **Applied** when one form has weight ≥ 5, was seen on ≥ 3 distinct days, and holds ≥ 80% of `W`. The day rule stops one long thread from deciding; the share rule stops a mixed habit from being forced.
- **Mixed** when `W` ≥ 5 but no form passes. Nothing is applied. This is how conflicts are handled: a user who types both "6pm" and "6 PM" gets neither forced. Settings shows "Mixed: 6pm 55% · 6 PM 45%".
- **Learning** below that.
- **Pinned** always wins: "Always 6pm" applies at once, with no evidence, and "Off" never applies.
- **Fixes:** a typed fix adds 3, so one fix and two typed uses over 3 days apply a convention.
- **Decay:** the 90-day half-life lets a changed habit take over within weeks, with no reset.

### Per-app or global

- **Style rules: per app**, with the group fallback above (owner decision).
- **Rewrite rules and word pairs: global in v1.**
  - Time, unit and spelling habits are personal more than per medium, and the measured evidence is thin. Splitting it per app would keep most rules in "Learning" forever.
  - The upgrade path is cheap. The store already keys evidence per app for style rules, so a rule could later declare `"scope": "app"` and use the same resolution (app → group → none). The cost is that rewrite evidence collected before then is global only.

### Bench and replay (per CLAUDE.md)

- **Unit tests:**
  - the engine: templates, filters, the load checks with failing fixtures, skip zones, sentence-start case, idempotence;
  - every bundled rule passing the load checks;
  - word-pair normalization and lookup;
  - style-rule resolution (app → group → none) and the check for a broken rule.
- **Bench:** none for the postpass. With no conventions file it does nothing, so the d/e/s bench and held-out scores can't move. Style rules need the format bench above.
- **Replay for the postpass: needed**, as a ship-gate change. `PoptalkBench` gains `--conventions FILE`, which `scripts/replay.zsh` passes through.
  - Run current main and the branch back to back, with a fixture that pins one form per built-in rewrite rule plus a few word pairs. The fixture is written by Claude: generic, with no history content.
  - Counts only: raw fallbacks, timeouts and stray list markers must match main, plus the number of inserts changed.
  - A check that every changed insert differs from main only in tokens some rule form or pair matches.
  - A new or changed **built-in** rewrite rule re-runs this replay. **User** rules don't (owner decision).

## 7. Relation to #177 (per-app layout)

#177 proposes learning each app's layout (first-letter case, final period, line breaks, lists) from the focused field's text at each press and from typed fixes. Its risk is that in chat apps the field and nearby text include other people's messages.

**Decision: #199 subsumes #177.**
- #199's style rules already cover #177's first-letter case and final period, learned from the user's own typing. That removes #177's main risk, copying other people's style.
- They use the same storage (the `apps` section) and the same apply path (the formatter).
- The rest of #177, line breaks, paragraphs and list markers, can become style rules later. Return versus Shift-Return counts and a "- " at a line start are detectable in the run. If those need a new evaluation point, they are a new rule kind (§3).
- When #199's style rules ship, #177 should close as a duplicate, with a pointer here. Until then it stays open (Q5).

## 8. Settings UI (power users)

Settings has 9 tabs at 580 pt (#202); a 10th would need about 625 pt. So this goes in the **Context** tab as a section, with the lists in a sheet. That follows "Remember screen terms" (a toggle in Context) and the style editor (a sheet).

```text
┌─ Context ──────────────────────────────────────────────────────────┐
│  …context sources…                                                 │
│                                                                    │
│  Writing conventions                                               │
│    [ ] Learn how I write from my typing                            │
│        Counts how you write times, units, spellings and            │
│        punctuation as you type, so dictations match. Counts only.  │
│        Not in password fields, password managers, private         │
│        windows, terminals or code editors.                         │
│    9 applied · 4 learning · 1 mixed · ⚠ 1 rule off  [Conventions…] │
│                                                                    │
│  …history…                                                         │
└────────────────────────────────────────────────────────────────────┘
```

The sheet is 560 pt wide, with a segmented picker for its three lists:

```text
┌─ Writing conventions ─────────────────────────────────────────────┐
│  [ Rules | Words | Per app ]          Learned since 10 Dec 2026  │
│                                                                   │
│  Rule             Seen                    Use                     │
│  Times            6pm 41 · 6 PM 3         [Learned: 6pm   ▾] 🗑   │
│  Units            6m 12 · 6 meters 1      [Learned: 6m    ▾] 🗑   │
│  OK               ok 6 · okay 5           [Mixed          ▾] 🗑   │
│  ⚠ My rule        off: example matches 2 forms              🗑   │
│                                                                   │
│  [Open Rules File]  [Reload Rules]  [Show File in Finder]         │
│                                                   [Forget All…]   │
└───────────────────────────────────────────────────────────────────┘
```

- **Rules:** one row per rule or pool. Use is Learned (the default) / Always \<form\> / Off; the trash clears counts. A disabled rule shows ⚠ and its first failing check. A user rule is marked "yours". An untrained style rule is marked "untrained".
- **Words:** "e-mail → email · 9", with a Use picker (Learned / Always yours / Off: keep PopTalk's), a trash, and "Move to Vocabulary".
- **Per app:** grouped by app, then the group rows (Chat, Email, Prompt, Other). Each style rule shows its forms' counts, its status, and where the decision comes from ("from Chat" when the app has too little evidence). It has a pin and a trash. A footer line notes when "Format for the app" is off: "Learned, applied only with Format for the app on."
- **Toggle:** "Learn how I write from my typing", **off by default**. Turning it on shows a one-time confirmation: it reads keystrokes as you type, keeps counts only, and excludes what's listed. Turning it off offers to forget what was learned.
- **Pins work with learning off.** The sheet is always reachable.
- **Editing rules** happens in the JSON file (the owner accepted power-user settings). There's no regex editor in the UI and no simple "X as Y" form.
- **Per-app exclusion** is the Apps tab's profile toggle, "Learn and use writing conventions". Built-in exclusions are named in the footer.
- **Docs:** `docs/settings.md`, README and how-it-works get a paragraph each, including the privacy line on keystrokes.

## Rollout

1. **Branch 1:** the learner, the store, the rule engine with the bundled rewrite rules and word pairs, the postpass, and Settings. Style rules are learned and shown, not applied. Run the replay, then ship.
2. **Observe:** a week with the owner's toggle on and no pins. `scripts/convention-counts.zsh` reads `conventions.json`, counts only, to show which rules, pairs and per-app style rules have evidence. That answers what history couldn't.
3. **Branch 2:** style rules through the formatter. This needs format training rows, the format bench, a retrain (with the owner's go-ahead for GPU) and a replay with `--format on`. Then close #177.

## Build size

- **Branch 1:** about 1,400 lines including tests.
  - PoptalkCore: the engine (`ConventionRules`: parsing, templates, filters, load checks, skip zones), the bundled rules, `ConventionStore` (decay, decide, pins, caps, 0600 atomic write), the word-pair index and lookup, and `applyConventions`. About 650 lines, plus about 450 lines of tests.
  - App: `TypingLearner` (the run, resets, exclusions, async readback), the typed-fix hook, the postpass hook and the profile source. About 250 lines.
  - Settings: the section, the sheet with three lists, the rules-file buttons, and the profile toggle. About 250 lines.
  - Bench: `--conventions` for replay; `scripts/convention-counts.zsh`.
- **Branch 2:** about 300 lines.
  - Style-rule resolution, the broken-rule check, prompt assembly and the `chatRules` override.
  - Datagen for the convention rows.
  - Format bench cases.
  - Plus the retrain.

## Open questions for the owner

1. **Default off?** Recommended: off. Reading keystrokes is a bigger privacy step than anything PopTalk does now. You turn it on for yourself.
2. **Terminals: decided, always excluded in v1.** Code editors excluded by default? Recommended: yes, with a per-app profile to opt one in. Terminal prompts, where most dictation goes, get no per-app style evidence: the Prompt group learns from the Claude app and other prompt boxes instead.
3. **Style-rule fallback: app, then group, then nothing?** Recommended: yes, with no global fallback. You said these conventions depend on the medium, so a global majority would carry chat habits into email.
4. **Apply style rules only with "Format for the app" on?** Recommended: yes. That's the switch that allows the format model call, and it stays off until the format path is benched. With it off, style rules are learned and shown.
5. **Close #177 into #199 when the style rules ship?** Recommended: yes. #199 learns the same per-app layout from your own typing instead of from screen text, with line breaks and lists added later as style rules.
