# PopTalk

Dictation for macOS that uses what's on your screen, and what it has learned from past dictations, to get names and terms right. It runs entirely on your Mac.

<!-- Demo GIF: dictate a sentence with a name that's visible on screen, then select a misheard word and fix it by spelling it aloud. -->

Hold right ⌥ (or [another key](#choosing-the-key)), talk, let go. PopTalk types what you said at the cursor, with fillers and false starts removed. A word you open with ("So", "And", "But", "Well", "Okay", or a short interjection like "Oops," or "By the way,") stays: if the cleanup drops it with the waffle after it, PopTalk puts it back. If text is selected, what you say is treated as an instruction about the selection instead.

## Why PopTalk

- Context changes what the speech recogniser hears. While you hold the key, PopTalk collects terms from the focused field, the text near it, the window title and the web domain, with OCR as a fallback when an app hides its text. Those terms and your vocabulary are used to boost recognition (CTC vocabulary boosting on Parakeet) and to fix the casing of matching words. A local language model (a PopTalk fine-tune of Gemma 4 E2B) then cleans up the text with the same context. Cloud dictation services can steer recognition like this on their servers. Other local apps tend to give screen context only to a cleanup model after recognition, or use it to set the tone per app.
- You can fix a mistake by speaking or typing. Select a misheard word and say *"it's Todoist, capital T-O-D-O-I-S-T"*. If you correct it by typing instead, PopTalk offers to add the term to your vocabulary. There's also an opt-in setting to remember screen terms that fixed a dictation, so later dictations get them right when they're no longer on screen. With usage history on, names and terms you've dictated or typed before help too: when a dictation has something that sounds like one, the language model gets its spelling.
- It edits selected text by voice: "make this more formal", "turn this into bullet points", "translate to Japanese". One model decides whether you're correcting a word, replacing the selection, editing it, or inserting text before or after it.
- A double tap of right ⌥ undoes any result, terminals included (there it deletes the dictated text with backspaces).
- It's free and MIT licensed, with no account. Audio, text and screen content stay on your Mac.

## Accuracy

PopTalk's speech benchmark, with the default speech model, Best of v2, v3 and Ultra (Parakeet TDT v2, v3 and Ultra each hear the dictation and the language model picks the likeliest transcript), and the default language model (PopTalk's Gemma 4 E2B v10 fine-tune):

| Stage | Word error rate, real voice | Word error rate, synthetic | Terms right, real voice | Terms right, synthetic |
| --- | --- | --- | --- | --- |
| Parakeet v2 alone | 15.2% | 13.7% | 58% | 73% |
| With context boosting | 11.1% | 7.5% | 73% | 93% |
| Best of v2, v3 and Ultra | 6.9% | 6.7% | 78% | 93% |
| After cleanup with context | 10.0% | 8.4% | 91% | 99.5% |
| Dictations fully right | 37 of 50 | 46 of 50 | | |
| *For comparison, v2 alone after cleanup* | *12.1%* | *9.9%* | *89%* | *99.5%* |
| *v2 alone, dictations fully right* | *37 of 50* | *45 of 50* | | |

The pick costs time: on 730 dictations from history replayed from their saved audio, the median time to hear, pick and clean up a dictation went from 0.31 s to 0.52 s (about +0.2 s), and the 90th percentile from 0.53 s to 0.99 s. It also takes about 100 MB more memory and 600 MB more disk. On that replay, final-text word errors against a reference fell from 155 to 114. A single speech model can be chosen in Settings → Models.

These are 50 invented dictations, most of them using screen context or vocabulary terms. They cover names, spoken formatting, numbers, self-corrections and a few long dictations. "Real voice" is one person reading them naturally, not word for word. "Synthetic" is macOS text-to-speech voices, averaged over 3 runs. Terms right counts screen and vocabulary terms with any casing. The Best of row is the transcript the language model picked, before cleanup. Cleanup can raise word error rate over the transcript it gets: it removes fillers, resolves self-corrections and rewords, and the reference text doesn't always match those choices. Treat the numbers as an indication: one speaker, 50 cases. Synthetic results: [`bench/results/readme-237/best-mlx/`](bench/results/readme-237/best-mlx/), and v2 alone in [`bench/results/readme-237/v2-mlx/`](bench/results/readme-237/v2-mlx/). The real-voice recordings and results stay local (see [real-voice bench](docs/real-voice-bench.md)).

## Install

1. Download the DMG from [GitHub Releases](https://github.com/thirteen37/Poptalk/releases). It's notarized by Apple.
2. Open it and drag PopTalk to Applications, then launch it from there.
3. A setup window walks you through the rest: grant Microphone, Accessibility (to read and insert text) and Screen Recording (only used for the OCR fallback), watch the models download, check your microphone's level, and try each gesture in a practice field, which ticks them off as you go. Skip it if you like; it's in the menu bar as "Setup…". The menu-bar icon shows any permission still missing.

Models download on first use. The default language model's base, Gemma 4 E2B, is about 3.3 GB; PopTalk strips it to a 2.5 GB text-only copy in `~/Library/Application Support/Poptalk/models` (excluded from Time Machine: it can always be rebuilt) and deletes the download. A model already in your Hugging Face cache is copied from there instead.

### Build from source

You need a Swift 6 toolchain (Xcode or the command line tools), Xcode's Metal toolchain for MLX (`xcodebuild -downloadComponent MetalToolchain`), and a code-signing certificate so macOS keeps the app's permissions between builds. A free Apple Development certificate works; `scripts/install.zsh` explains the one-time setup.

```sh
git clone https://github.com/thirteen37/Poptalk.git
cd Poptalk
scripts/install.zsh        # builds, signs, installs to /Applications and launches
```

## Using it

Everything runs from one key, right ⌥ unless you pick another (below).

| Right ⌥ | Does |
| --- | --- |
| Hold | Dictate, or edit the selection |
| Tap | Accept the showing offer, or cancel a recording |
| Double tap | Undo |
| Tap, then hold | Edit the last insert |
| Hold with ⌘ | Say it again: replace the selection or the last insert |
| Hold, then Space | Hands-free: keeps recording after you let go; tap to finish, Esc to cancel |

- To dictate, hold right ⌥, talk and release. A tap shorter than 300 ms, or pressing another key while ⌥ is down (other than Space, below), cancels. The tap length and the double-tap speed (0.4 s) are in Settings → Advanced. While you hold the key, the overlay shows the live text: at each pause, the cleaned-up version so far, with earlier sentences in grey and the one you're saying in full. After you release, it shows what was inserted (up to 8 lines; a longer text keeps its start and end). A recording with no voice in it (a voice-activity check, Settings → Advanced → "Skip silent recordings") inserts nothing, instead of words the recogniser made up, and says "Didn't hear any speech". If the mic sent no sound at all (muted, lid closed, the wrong input), the overlay says "No sound from ‹mic›"; switch mics from the menu bar's Input submenu. Three stray taps in a row show "Hold to talk".
- For a long dictation, press Space while you hold right ⌥ and let go: recording stays on, hands-free. The overlay says "Hands-free" with how to finish. Tap right ⌥ to finish (it inserts as a release would, cleanup and all), or press Esc to cancel; while hands-free, Esc is the one key PopTalk catches. Other keys don't cancel. The Space never reaches the app. With text selected, what you say is an edit, as with a hold. A hands-free recording stops itself at 10 minutes and inserts, with a warning and a sound 30 s before. The live preview slows down as the recording grows (every 2 s at 2 minutes, every 10 s at 10).
- PopTalk plays a quiet sound when recording starts (after the 300 ms, so a tap stays silent), when the result is in, and on an error or when nothing was heard. Settings → General → "Play sounds" turns them off.
- Settings → General → "Lower other audio while recording" (off by default) turns the system volume down to a quarter while you talk, and back when you stop, unless you changed it meanwhile.
- Hold Shift too, at any point before you release, to insert exactly what speech recognition heard, with no cleanup or formatting; over a selection it replaces it. The overlay says "Raw — no cleanup" while you hold, from the moment Shift goes down, and labels the result "Raw". Until your third raw dictation, recording shows a "⇧ hold for raw" reminder.
- Hold Command too (either one, at any point before you release) to say it again: over a selection, or on a tap, then hold, over the last insert, what you say is dictated as usual and replaces that text, instead of being read as an instruction. The overlay says "Saying it again" while you hold. With nothing selected it's a plain dictation. Add Shift to put it in as heard. Until your third re-say, a hold over a selection or the last insert shows a "⌘ say it again" reminder.
- The ⇧ and ⌘ reminders go after three uses each; Settings → Advanced → "Always show key hints" keeps them.
- To edit, select text, hold right ⌥ and say what to do with it. In a terminal, only a selection on the line you're typing is edited (by arrow keys); a highlight elsewhere, such as in the scrollback, is ignored and you dictate as usual ([Terminals](docs/how-it-works.md#terminals)). The overlay shows the change in place, removed words struck through in red and new ones in blue; a rewrite shows the old text above the new. To fix a misheard word, say "change X to Y", or just the right word; if X is heard as the right word too ("change sync to sync" over "sink"), PopTalk finds the word that sounds like it. When no single word clearly does, it changes nothing and the overlay says "Couldn't find which word to change", with what it heard and how to try again.
- To edit what PopTalk just inserted, tap right ⌥, then press it again and hold: say the replacement, or what to change ("make that shorter"). It works while the text is as PopTalk left it (in a terminal: nothing typed since); otherwise the overlay says "Nothing to edit". If you pause and keep holding, release applies the edit the preview showed; if the model's answer is turned down, the overlay says "No change — say it another way", with what it heard and how to try again.
- Double-tap right ⌥ while the overlay is showing (5 s by default) to undo. When it offers something (a word for your vocabulary, a cleanup), a single tap accepts it, once the 0.4 s a second tap could take has passed. PopTalk doesn't catch Esc or Return (except Esc while hands-free), so they otherwise reach the app. In terminals (Terminal, iTerm2, Ghostty and apps built on it such as Herdr, and others; to change whether an app counts, Settings → Apps: add a profile for the app and set Terminal) this works only if you haven't typed since and the dictation has no line break.
- To run a saved instruction without saying it, select text and pick one from the menu bar's Rewrite Selection ("Make it more formal", "Make it shorter", "Turn into bullet points", "Fix grammar and spelling", "Translate to English"). It runs as if you'd said it over the selection, with the same overlay diff and undo. Edit the list in Settings → Rewrites.
- To get back something PopTalk inserted, press ⌃⌘V to paste the last result again where the cursor is (also "Paste Last Result" in the menu bar), or pick one of the last 10 results from the menu bar's Recent list to copy it. The list is kept in memory only, never saved, history on or off, and is gone when PopTalk quits. Results that went into a password field or manager, or while secure input was on, are left out.
- You can also correct the inserted text by typing. About 2 s after you stop, if you replaced a misheard name or term, the overlay offers to add it to your vocabulary; tap right ⌥ to accept.
- Settings → Vocabulary lists your terms, each with optional "heard as" forms and how often PopTalk wrote it. PopTalk never adds one without asking.
- Snippets (Settings → Vocabulary → Snippets) are spoken shortcuts: say only a trigger such as "office address" and PopTalk inserts its saved text, line breaks included, as is and without the cleanup model. The overlay labels it "Snippet". Hold Shift to dictate the words instead. See [snippets](docs/how-it-works.md#snippets).
- Settings → Stats shows how it's going on this Mac: words and dictations, a chart of words a day, how many dictations you kept as dictated, words changed afterwards per 100, how you fixed the rest, and how your vocabulary is used. Counts only, no text; kept whether or not history is on. See [Stats](docs/settings.md#stats).
- "New line", "new paragraph", "quote … unquote" and "open paren … close paren" are applied as formatting. A spoken "question mark", "exclamation mark" or "period" becomes the mark where it reads as a command ("lunch, question mark" → "lunch?"; "put a question mark after it" stays). Spoken numbers become digits where that's unambiguous.
- Settings → Context → "Learn how I write from my typing" (off by default) learns from what you type whether you write "6pm" or "6 PM", "6m" or "6 meters", US or UK spelling, "ok" or "okay", and words you spell differently from PopTalk, and writes dictations your way. You can pin a form or add your own rules. Counts only, on this Mac; never in terminals, code editors, password fields or private windows. See [writing conventions](docs/how-it-works.md#writing-conventions).
- Format for the app (Settings → Models, off for now) lays out each dictation in the style of the app it goes into: chat apps get a lowercase start and no final period, email its greeting, paragraphs, lists and sign-off on their own lines, and terminals and Claude paragraphs and lists. Each style is a prompt you can edit ("Edit Styles…", with Reset to Default), and you can add your own and pick it for an app in Settings → Apps. A style may change casing, punctuation, line breaks, lists, and how numbers, dates and times are written ("Dec" or "December", "6" or "six", "3rd" or "third", "7pm" or "7 pm"), never a word: a code check puts the unformatted text in when the model changes one. The format model is PopTalk's own format fine-tune of Gemma 4 E2B, trained to follow any style prompt, edited and added ones included: on 93 held-out cases in styles it never saw it laid out 78 right (format2, #193; format1 74), against 55 for base Gemma 4 E4B and 31 for base E2B. It shares the cleanup model's memory (about 70 MB more) and takes about 0.66 s for a 26–50-word dictation. Base E2B and E4B can be picked in Settings → Advanced.

### Choosing the key

Settings → General → "Trigger key" picks the key: right ⌥ (the default), left ⌥, right ⌘, right ⌃, right ⇧ or Fn/Globe. Every gesture moves with it, and the overlay, Settings and the menu name the key you picked. A tap of the key reaches the app as a lone modifier press, which apps ignore; Fn is the exception (below).

- With right ⇧, hold left ⇧ for a raw dictation; with right ⌘, hold left ⌘ to say it again.
- With Fn, a tap also runs what System Settings › Keyboard › "Press 🌐 key to" is set to (the emoji picker, the input source, Dictation), which PopTalk doesn't stop. Settings warns you until that's set to Do Nothing.
- With left ⌥, typing ⌥ characters with it (⌥E and the like) still works: another key while the trigger is down cancels the dictation and reaches the app.

### The overlay

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-live-dark.png">
  <img src="docs/images/overlay-live-light.png" width="672" alt="Live preview of a long dictation: the top fades, settled sentences are grey, words the cleanup changed are underlined, and the newest words are in full.">
</picture>

Live preview of a long dictation: the top fades, settled sentences are grey, words the cleanup changed are underlined, and the newest words are in full.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-edit-dark.png">
  <img src="docs/images/overlay-edit-light.png" width="590" alt="An edit in place: the removed word struck through in red, the new one in blue, the instruction quoted on top.">
</picture>

An edit in place: the removed word struck through in red, the new one in blue, the instruction quoted on top.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-rewrite-dark.png">
  <img src="docs/images/overlay-rewrite-light.png" width="660" alt="A rewrite keeps less than half the words, so the old text sits above the new as Before and After.">
</picture>

A rewrite keeps less than half the words, so the old text sits above the new as Before and After.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-details-dark.png">
  <img src="docs/images/overlay-details-light.png" width="658" alt="With &quot;Show speech model details&quot; on: a row for each place the recognizers heard differently, those words dotted in the result.">
</picture>

With "Show speech model details" on: a row for each place the recognizers heard differently, those words dotted in the result.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-offer-dark.png">
  <img src="docs/images/overlay-offer-light.png" width="573" alt="A dictation that offers a word for your vocabulary: tap right ⌥ to add it, double-tap to undo.">
</picture>

A dictation that offers a word for your vocabulary: tap right ⌥ to add it, double-tap to undo.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overlay-compact-dark.png">
  <img src="docs/images/overlay-compact-light.png" width="232" alt="After 1.5 s the card shrinks to a pill: the icon, the label, one hint and the same countdown bar.">
</picture>

After 1.5 s (3 s for an edit's diff or the speech models' differing hearings), the card shrinks to a pill for the rest of the undo window: the icon, the label, one hint and the same countdown bar. Taps and double taps work the same.

The images are drawn from the overlay's own layout with invented text; `scripts/overlay-shots.zsh` renders them again.

The full details, including the overlay and the safety net when cleanup drops content or undoes a spoken self-correction, are in [How PopTalk works](docs/how-it-works.md); every setting is in [Settings](docs/settings.md).

## Limits

- Needs an Apple Silicon Mac with macOS 14 or later. It's macOS only.
- English first. The default speech model, Best of v2, v3 and Ultra, is English only: it starts from Parakeet TDT v2. Parakeet TDT v3 and Parakeet Ultra on their own (in Settings → Models) recognise 25 European languages, but the cleanup prompts and the benchmarks are English.
- Uses about 1.6 GB of memory with the default models (about 3 GB with Gemma 4 E4B).
- PopTalk runs Gemma in-process through MLX; its prompts, guards and fine-tunes are tuned for it, so it offers no other language-model provider.
- Context comes from what apps expose through Accessibility, plus OCR. Fixing by typing only works in apps whose text fields PopTalk can read, and not in terminals.

## Privacy

PopTalk reads the focused field, nearby text, the window title, the web domain and, when an app hides its text, an OCR crop around the field. It never reads password fields, password managers (1Password, Bitwarden, Apple Passwords, LastPass, Dashlane, Keeper, RoboForm, NordPass, KeePassXC and others) or private browser windows, Safari's included. Before screen text is used, secret-shaped strings in it (API keys and tokens, JWTs, private keys, `password=` pairs, passwords in URLs, signed-URL signatures, secret `export` lines, IBANs) are replaced with `[redacted]`, so they never reach the model, the history or the vocabulary boost. Each source can be turned off in Settings → Context, or for one app or website in Settings → Apps (also from the menu bar: "Don't Read the Screen in ‹app›"). A source turned off is never read, except the window title: PopTalk always reads it to spot a private window and to find the window for OCR. With the window title off, it's dropped before the prompt and never logged. The menu bar's Recent results are held in memory only and never written anywhere; copying one, like a result left on the clipboard when it can't be pasted, marks it so clipboard managers don't record it. Remembered screen terms are opt-in and stay on this Mac. Names you've used before are read from the usage history into memory and never stored anywhere else. Learning your writing conventions is opt-in too: it watches the keys you type in other apps, keeps only counts of the forms it recognizes (on this Mac), and never logs or stores the text. Stats (Settings → Stats) are counts per day and saved-term keys, never text, and stay on this Mac. Usage history is off by default; if you turn it on (Settings → Sync), it's stored locally (audio optional), can be wiped with one button, and can optionally sync between your Macs through iCloud Drive, without audio. Saved vocabulary can sync the same way, on its own. Both sync toggles are in Settings → Sync too. PopTalk doesn't encrypt the history itself: FileVault protects it on a stolen disk, Advanced Data Protection makes its iCloud copy end-to-end encrypted, and other apps running as you can read the local files. Apart from that sync and model downloads, nothing leaves the Mac.

## Development

```sh
swift build
swift test                                   # PoptalkCore and PoptalkMLX tests (Swift Testing)
swift build -c release && zsh training/bench.zsh mlx-community/gemma-4-e4b-it-4bit   # benchmark: dictation, edits, speech, held-out set; then model only, guards off
```

The targets are `PoptalkCore` (prompts, pipeline, policies; pure and tested), `PoptalkSpeech` (speech recognition and boosting), `PoptalkMLX` (in-process models), `Poptalk` (the menu-bar app), and `PoptalkBench` and `PoptalkDatagen` (benchmark and training-data tools). `bench/` holds the benchmark cases and committed results; compare runs with `PoptalkBench --compare a.json b.json`. `training/` has the synthetic data generation and LoRA training (`mlx_lm.lora`, run with `uv`; see `training/make_data.zsh` and `training/lora.yaml`), and `training/gepa_prompts.py` tunes prompts for models without a fine-tune. The pipeline, diagrams and A/B environment variables are in [How PopTalk works](docs/how-it-works.md); the code checks around the cleanup model are in [Dictation guards](docs/guards.md), with their bench and replay numbers in [Guard evidence](docs/guards-evidence.md).

## License

MIT, see [LICENSE](LICENSE). Language and speech models are downloaded at runtime under their own licenses. The third-party software and models PopTalk uses, with their copyright notices and licenses, are in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt), which the menu bar's "About PopTalk" also shows, along with the installed version.
