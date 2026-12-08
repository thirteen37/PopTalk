# Format for the app: a separate formatting step after cleanup

Status: design, approach approved by the owner (A, then B if needed); not built. Base: main at 179110c. Issue: #170.

## Update 2026-12-08: editable styles, tone

After A's first bench (chat 10/10, email 8/12, prompt 8/11; failures in `docs/reviews/2026-12-08-format-a-failures.md`), the owner changed the requirements:
- Each style's prompt is editable in Settings (with Reset to Default), and the owner can add styles of their own and assign them to apps. No training, so no style-specific LoRA (B is off the table for styles).
- "Tone" is in scope, and means only punctuation and capitalization conventions and how numbers and dates are written ("December"/"Dec", "6"/"six", "3rd"/"third", "7 pm"/"7pm"). Never word choice: the word check stays strict about words and reads spellings of one number, ordinal, month, weekday or time as one word.
- Built-in prompts now carry two or three worked examples each and state the conventions (lists only for three or more parallel items, never an added greeting or sign-off, a capital after a greeting line).
- An edited or own style calls the model on every dictation; shipped Chat stays code-only, shipped Email and Prompt keep the 25-word threshold.
- The format model can be base E4B (bench `--format-model base-e4b`, Settings → Advanced).

The sections below are the original design; where they disagree with this update, the update wins.

## 1. Intent

The owner writes differently depending on where the text goes: short and casual in instant messaging, laid out with paragraphs and lists in email, and in prompts to Claude Code and other coding agents. Today every dictation comes out in one style, the cleanup model's, and the only way to get line breaks, paragraphs or lists is to say them ("new line", "new paragraph", "bullet …"). For a recent email, dictating punctuation and line breaks was painful.

The aim: **speak naturally and have the text land laid out the way the owner would have typed it in that app.** Spoken formatting commands keep working, but they are never needed.

This must be **a separate step, not part of the cleanup model.** Cleanup is already hard to get right (v9's level tag failed, #96), so the cleanup prompt, the v7 adapter and its guards stay exactly as they are. The formatter takes cleanup's output and may only change its layout.

## 2. Goals, non-goals, anti-goals

Goals:
- Four styles, picked per app: **None** (as cleanup produced it), **Chat**, **Email**, **Prompt**.
  - **Chat:** lowercase first letter and no final period. Question and exclamation marks stay, and so does punctuation inside the message.
  - **Email:** greeting and sign-off (when said) on their own lines, paragraph breaks at topic shifts, enumerated items as a list.
  - **Prompt:** normal casing and punctuation, paragraph breaks at topic shifts in long dictations, enumerated items as a markdown list (`- ` or `1. `).
- **Words never change.** The formatter may change only casing, punctuation, whitespace (line and paragraph breaks) and list markers. A code check enforces it (§5.3). If the check fails, the cleanup output goes in unchanged.
- **Sensible defaults with no setup**, editable per app and per website in Settings → Apps.

Non-goals (v1):
- Changing tone, formality or wording. Polished cleanup (#96) is a separate thing.
- Backticks or other markdown for code names in prompts. The owner was unsure about it; revisit after using v1.
- Learning each app's style from the owner's own typed text (the "implicit style" idea in #96).
- Formatting edits of a selection, tap-then-hold edits, or Shift-raw dictations.
- Providers other than MLX: LM Studio and Apple get the Chat rules (code) only.

Anti-goals (a failure even if it technically works):
- Any added, dropped or reordered word.
- A greeting or sign-off that wasn't said.
- Lists or line breaks in a one-line chat message.
- Removing a line break or list the owner asked for out loud.
- A short dictation that feels slower than today.
- Any change to the cleanup prompt or adapter, or to cleanup's bench numbers.

## 3. Approaches

- **A. Base E2B with a formatting prompt (chosen first).** A second call on the model that's already loaded, with the LoRA layers off, using one prompt per style. No training, no extra memory: `MLXProvider.hypScores(base: true)` already runs the adapter model with its LoRA layers off. Risks: base E2B rewords (the check catches it, but then nothing is formatted), and the model re-types the text, adding time roughly in proportion to its length.
- **B. A separate formatting LoRA on the same E2B base (only if A falls short).** Rows are written by the Claude teacher (`PoptalkDatagen`, #133): unformatted cleanup-style input plus style to formatted target. The word check filters rows exactly. About 50 MB resident and swapped in like #156's two-adapter check (`MLXProvider.activateAdapter`). It adds the same time as A, plus a training run.
- **C. Gap labelling (in reserve).** One prefill predicts a label for each gap between words (none, comma, period, line break, paragraph, list item) using the #75 decision-head setup. It can't change words and adds about 100 ms instead of seconds, but it's the most custom work. Reach for it only if A or B's added time bothers the owner.

**The owner's decision: A first, then B only if needed.** Before B starts, the owner sees A's issues (§7) and decides.

## 4. Decided by the owner

- A separate step after cleanup; cleanup is untouched.
- Styles differ by app: Chat for instant messaging, Prompt for Claude Code, Email for email.
- **Every terminal gets Prompt style.** The owner dictates in terminals only to Claude Code and other coding agents, never to a shell, so there's no shell detection. Terminals are already detected (`Terminal.isTerminal`, #152), and PopTalk pastes, so line breaks go in as a bracketed paste, not as Return presses.
- Spoken formatting commands stay as they are (code prepass, #48).
- Approach A, then B if needed, with A's failures shown to the owner before B.

## 5. Design

### 5.1 Where it runs

In `Pipeline.run`'s dictation branch, after the reply passes `rejectedBy` and before `fit` (`fitToCursor`):

```
transcript → prepass → cleanup model → repairs → rejects ─┬─ reject → raw transcript (unformatted)
                                                          └─ pass   → format(style) → word check ─┬─ pass → fit → insert
                                                                                                  └─ fail → cleanup output → fit → insert
```

- Runs only on a cleanup reply that was used. Raw fallbacks, Verbatim and skip-gate inserts (no model reply) get only the code rules: Chat's casing and period. *(My call: the formatter's model input is always text the cleanup model produced, so A and B see one kind of input.)*
- Never on edits, tap-then-hold edits, Shift-raw or the "clean up now" offer's replacement. *(My call for the last one: same as a fresh dictation would be fine too; skipped to keep v1 small.)*
- Short dictations skip the model: Email and Prompt call it only above a word threshold (start at 25 words, tune on the bench). Below it there's nothing to lay out.

### 5.2 Styles and how each runs

| Style | Code rules | Model call |
|---|---|---|
| None | none | no |
| Chat | lowercase the first word if it's a dictionary word and not "I", a vocabulary term or a screen term; drop one final `.` (not `?`, `!`, `…`) | no |
| Email | none | yes, above the threshold |
| Prompt | none | yes, above the threshold |

- The prompt for each style is new text in `Prompts.swift`, separate from the cleanup prompts, so v7's prompt stays byte-identical. The formatter prompt gets only the text and the style, with no screen context, which keeps it short and avoids screen echoes.
- Timeout: like cleanup, a base plus a per-word allowance; on timeout or error, the cleanup output goes in unformatted.
- Line breaks already in the cleanup output (from "new line" and "new paragraph", or a spoken list the cleanup turned into one) must survive.

### 5.3 The word check

Pass only if all of these hold:
1. The sequence of words (letters and digits, lowercased, after removing list markers at line starts: `-`, `*`, `•`, `1.`, `1)`) is identical in input and output.
2. Every line break in the input is still there (the output has at least as many breaks at the same word positions).
3. In Chat style, the output has no line breaks the input didn't have.

It's a pure function in `PoptalkCore` with unit tests, and it's also the row filter for B.

### 5.4 Which style an app gets

- `AppProfile` gets `format: FormatStyle?`, where nil means automatic. Like `cleanup`, it's optional, so saved profiles still decode. The Apps edit sheet gets a picker: "Automatic (‹resolved›)", None, Chat, Email, Prompt.
- Automatic defaults, resolved in `AppProfiles.resolve` into `ResolvedProfile.format`:
  - **Prompt:** any terminal (`Terminal.isTerminal`, profiles included), the Claude desktop app.
  - **Chat:** Slack, Messages, WhatsApp, Discord, Telegram, Signal.
  - **Email:** Mail, Outlook, and the domains mail.google.com, outlook.live.com and outlook.office.com.
  - **None:** everything else.
  The exact bundle IDs go in one list in `PoptalkCore`, like `Terminal.bundleIDs`.
- A global switch in Settings, "Format for the app", **off by default** until the owner has used it and the bench and replay look right. *(My call: it changes every dictation in mapped apps, so it ships dark.)*

### 5.5 Live preview, history, logs

- Live preview: the speculative run at a pause includes the format step, so release reuses it as today. The overlay shows the formatted text.
- History (opt-in): records the resolved style, the format call's messages and reply, and whether the word check rejected it, alongside the cleanup call.
- Timing log: style (enum), format time in ms, word-check pass or fail. No text.
- Undo removes the whole formatted insert, as today. In terminals, a multi-line insert already can't be undone with backspaces (`TerminalStamp`); that's unchanged.

## 6. Bench and ship gates

- **New format cases**, written by Claude (an agent or `claude -p` Opus, never Gemma or templates): cleanup-style input, a style, and the expected output. Cover each style, plus negatives: one-line chat, short emails, text with spoken breaks already in it, enumerations that aren't lists ("I need eggs, milk and bread" stays a sentence in Chat).
- **Scoring**, per case: word check pass, and layout match (line break and list positions against the expected output; exact match isn't required for paragraph breaks, so the builder picks a tolerance and states it). Chat cases are exact. Report pass counts per style, plus added time (p50, p90) by length.
- **Cleanup bench unchanged:** d/e/s/h with the formatter on and off must be identical, since it runs after cleanup and None is the default for bench apps.
- **Replay** (CLAUDE.md, counts only): back to back with main. Counts are raw fallbacks, timeouts, stray list markers, word-check rejects, and added time.

## 7. Gate before B

After A's bench, the owner sees **A's failures before anything about B starts**: each failing format case with its input, expected output and A's output (bench cases are invented, so they can be shown), grouped by kind (reworded, missed break, extra break, wrong list, timeout), plus the counts and added time. The owner decides: ship A, tune A's prompts, go to B, or consider C. B's training run needs the owner's go-ahead anyway (GPU hours).

## 8. Left to the builder

- Prompt wording per style, and the few-shot examples in it.
- The word threshold for calling the model, and timeout constants.
- Format case file layout and the layout-match tolerance.
- Exact bundle IDs and domains for the defaults.
- How the dictionary-word test for Chat's lowercase rule is done (reuse `TypingWatch.isWord` or `Pipeline.isDictionaryPhrase` if they fit).
- Comment on #170 with progress; a comment on #96 linking it.
