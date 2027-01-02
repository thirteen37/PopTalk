# Settings

Every PopTalk setting, tab by tab. Tuning details and experimental features are on the Advanced tab. How each feature works is in [How PopTalk works](how-it-works.md).

## General

| Setting | Default | What it does |
| --- | --- | --- |
| Trigger key | Right ⌥ | The key every gesture runs from ([the hotkey](how-it-works.md#the-hotkey)): right ⌥, left ⌥, right ⌘, right ⌃, right ⇧ or Fn/Globe. Below it, one line per gesture: the keys, then what they do (hold, tap then hold, double-tap, tap, ⇧, hands-free). With right ⇧, raw is left ⇧. With Fn it warns while System Settings › Keyboard › "Press 🌐 key to" isn't Do Nothing, since each tap would also run that. |
| Input device | System default | The microphone PopTalk records from. Also in the menu bar's Input submenu. A chosen mic that isn't connected falls back to the system default. |
| Live cleanup preview | On | Cleans up what you've said at each pause while you hold the key ([live preview](how-it-works.md#live-preview)). It uses the GPU at each pause. |
| Play sounds | On | Quiet macOS system sounds: Tink when recording starts (after the longest tap, so taps stay silent), Pop when the result is in, Basso on an error or when nothing was heard ([sounds](how-it-works.md#sounds)). |
| Lower other audio while recording | Off | Turns the system output volume down to a quarter while you talk (after the longest tap, so taps leave it alone) and back when the recording stops, unless you changed it meanwhile ([lowering other audio](how-it-works.md#lowering-other-audio)). Lowers, doesn't pause, and lowers a call too. |
| Reset overlay position | | Forgets where you [dragged the overlay](how-it-works.md#position-and-status-icons). |
| Launch at login | | |

The installed version is in the menu bar's "About PopTalk", with the copyright and third-party licenses.

## Context

| Setting | Default | What it does |
| --- | --- | --- |
| Context sources | | Which [screen context](how-it-works.md#screen-context) sources are read: focused field text, nearby text, screen text (OCR), app and window title with the web domain, and boosting recognition with words on screen. A source off here stays off in every app. |
| Remember screen terms that fix dictations | Off | [Learned screen terms](matching-terms.md#learned-screen-terms). Stored on this Mac only, never synced. Turning it off offers to forget them. |
| Learn how I write from my typing | Off | [Writing conventions](how-it-works.md#writing-conventions): learns from what you type how you write times, units, spellings and some words, and writes dictations that way. Counts only, in `conventions.json` on this Mac, never synced. Asks before turning on; turning it off forgets what was learned and keeps your pins. **Conventions…** lists the rules and words with what was learned, a pin for each (Automatic, Never change, or a form), a forget button per row, Forget All (deletes the file), Show File in Finder, and your rules file (Open Rules File, Reload Rules; rules that fail their checks are listed with why). |

## Models

| Setting | Default | Options | What it does |
| --- | --- | --- | --- |
| Speech model | Best of v2, v3 and Ultra | Parakeet TDT v2, v3, Ultra, Bark 3.0 Clean, Phonon-2 | See [speech recognition](how-it-works.md#speech-recognition). |
| Cleanup level | Clean | Verbatim, Clean, Polished | See [cleanup level](how-it-works.md#cleanup-level). Greyed out unless the cleanup model was trained for levels. Each app profile can set its own. |
| Format for the app | Off | | See [format for the app](how-it-works.md#format-for-the-app). |
| Edit Styles… | | | Edits a style's prompt (Reset to Default puts the shipped one back) or adds a style. |
| Load status | | | Shows whether each model has loaded. |

## Advanced

| Setting | Default | Range or options | What it does |
| --- | --- | --- | --- |
| Undo window | 5 s | 2–15 s | How long the overlay stays up after an insert, for undo and offers. |
| Longest tap | 300 ms | 150–500 ms | A press shorter than this is a tap, not a recording. A longer tap also delays the recording bubble. |
| Double-tap speed | 400 ms | 250–800 ms | How soon the second tap must follow the first. |
| MLX model, per role | | Cleanup and edit; a custom Hugging Face id or local folder | See [language model](how-it-works.md#language-model). |
| Format model | The format fine-tune | The format fine-tune, the cleanup model's base, Gemma 4 E4B | See [when the format model runs](how-it-works.md#when-the-format-model-runs). |
| Skip silent recordings | On | | See [silence check](how-it-works.md#silence-check). |
| Fix screen-term casing before cleanup | On | | Shown only for an E2B fine-tune adapter. See [casing fix](matching-terms.md#casing-fix-before-cleanup). |
| Match sound-alike terms (experimental) | Off | | Shown under the casing fix, with it on. See [sound-alike terms](matching-terms.md#sound-alike-terms-experimental). |
| Show speech model details | Off | | Shown with Best of and MLX. When the recognizers heard different words, the outcome adds a row per place they differ, marks the one picked, and stays up 1.5 times as long (#172). |
| Ask before an unsure edit | On | | Shows a spoken edit PopTalk isn't sure about for a tap, instead of making it. See [asking before an unsure edit](how-it-works.md#asking-before-an-unsure-edit). |
| Skip cleanup for clean dictations (experimental) | Off | | Inserts a dictation with no fillers or corrections as heard, without the model. See [skip-cleanup gate](how-it-works.md#skip-cleanup-gate-experimental). |
| Always show key hints | Off | | Keeps the "⇧ hold for raw" keycap in the recording footer past its three uses (#223). |

## Apps

A profile for an app, a website, or an app and a website changes these for that press. The most specific profile wins: app and website, then app, then website.

| Setting | What it does |
| --- | --- |
| Context sources | Turns sources off for that press. A source off in Context stays off everywhere. |
| Cleanup level | The app's or website's own [cleanup level](how-it-works.md#cleanup-level). |
| Format | The app's [format style](how-it-works.md#format-for-the-app), in place of the automatic one. |
| Terminal | Automatic (what PopTalk detects), On or Off. See [terminals](how-it-works.md#terminals). |
| Learn and use writing conventions | On. Off: nothing typed in that app is learned from, and its dictations aren't rewritten, pins included. |
| Learn writing conventions from typing here | Code editors only (app profiles): off by default, since what's typed there is mostly code. Terminals are never learned from. |

## Permissions

Shows the live status of each permission.

## Setup

Not a Settings tab: a window of its own (#243), shown at launch until you finish or skip it once, and any time from the menu bar's "Setup…". An install from before it counts as set up. Its four steps:

| Step | What it does |
| --- | --- |
| Permissions | Microphone, Accessibility and Screen Recording (optional), each with its live status and a button to its System Settings pane. Input Monitoring shows too when the hotkey still doesn't work with Accessibility granted. |
| Models | The speech and language models' download and load status. They start downloading at launch, whether or not the window is open. |
| Microphone | The input device (the same setting as General) and a live level meter. The mic runs only while this step shows. |
| Try it | A practice field and a checklist that ticks as you dictate, undo, edit a selection by voice, edit the last insert (tap, then hold) and dictate raw (⇧) in it. PopTalk writes to this field directly rather than over Accessibility, and reads none of its own windows as screen context. |

## Vocabulary

Two panes, Terms and Snippets. Terms are your saved terms. Add, edit (double-click or the pencil) or delete them, each with optional "heard as" forms the recognizer should map to it.

- PopTalk offers to remember a correction; it never saves one silently.
- Imports from FluidVoice.
- Each term shows its Uses (how many times PopTalk wrote it, since Stats were last reset) and when it was Last used. A use counts when the inserted text spells the term more often than the speech recognizer heard it, and is taken back if you undo the dictation or type or say over the term.
- Below, "Learned from screen" lists [remembered screen terms](matching-terms.md#learned-screen-terms), up to 200, newest first: move one to your vocabulary, delete it, or forget all.
- Snippets, the tab's second pane: [spoken shortcuts](how-it-works.md#snippets). Each has a trigger and a text (several lines allowed); add, edit (double-click or the pencil) or delete them. An empty trigger, or one another snippet has (ignoring case and punctuation), shows a warning and can't be saved. Stored in `snippets.json` next to `vocabulary.json`, on this Mac only.

## Rewrites

The saved instructions the menu bar's Rewrite Selection runs ([rewrites](how-it-works.md#saved-rewrites)), five to start: "Make it more formal", "Make it shorter", "Turn into bullet points", "Fix grammar and spelling", "Translate to English". Edit one in place, drag to reorder, delete, add, or restore the defaults. Saved as you type. Stored on this Mac only, not synced. The menu bar's "Edit Rewrites…" opens this tab (#252).

## Stats

How PopTalk has been doing on this Mac, as counts only (#202). Counted whether or not usage history is on; on first launch of the version that added it, it starts from this Mac's history, if any.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/settings-stats-dark.png">
  <img src="images/settings-stats-light.png" width="640" alt="The Stats tab, with sample numbers: five figures across the top, a bar chart of words a day, and Corrections and Vocabulary side by side.">
</picture>

| Figure | What it counts |
| --- | --- |
| Words dictated | Words in what dictations inserted, with the average per day you dictated. |
| Dictations | Inserts with nothing selected, with the average words in each. |
| Active days | Days with a dictation, of the days since the start date. |
| Kept as dictated | Dictations that nobody undid, fixed by voice, said again or fixed by typing while PopTalk was watching. |
| Words changed | Words changed afterwards by typing or by a voice correction, per 100 words dictated. Undone and redictated takes aren't counted here. Not a word error rate. |
| Usage history | Words or dictations a day, over 7 days, 30 days or all, with a scale on the left; point at a day to see its date and count. |
| Corrections | Dictations fixed, and how: undone, fixed by voice, said again, fixed by typing. One dictation can be in two rows. Below, voice edits of text PopTalk didn't just insert. |
| Vocabulary | Saved terms used at least once; vocabulary offers accepted of those shown, and how many accepted terms were used since; screen terms learned and later reused. |

PopTalk sees a fix made soon after a dictation in the same field. Later fixes, ⌘Z pressed by hand, and fixes in terminals aren't counted, so the kept rate reads high; an undo to reword counts as a fix, so it can also read low.

**Reset Stats…** asks first, then starts every count again from zero today. History, vocabulary and learned terms stay, and each term keeps its last-used date. Counts are per day in `stats.json` next to `vocabulary.json`: integers, dates and saved-term keys, never dictated or screen text. They stay on this Mac.

## Sync

| Setting | Default | What it does |
| --- | --- | --- |
| Usage history | Off | Opt-in local history, for training better models. Audio is optional. One button wipes it, on this Mac or, with history sync on, on all of them. |

Below it, iCloud Drive sync. Each toggle is off by default, and turning one off offers to delete this Mac's synced copy.

| What | Folder | How |
| --- | --- | --- |
| Saved vocabulary | `PopTalk/vocabulary`, one file per Mac | Each file holds the latest change per term, and the newest change wins, so a delete on one Mac sticks. |
| Usage history, when it's on | `PopTalk/history`, audio excluded | Merges your Macs' history. |

PopTalk doesn't encrypt these files itself. They're end-to-end encrypted only with Advanced Data Protection on (System Settings › Apple Account › iCloud); without it, Apple holds the keys. On this Mac, FileVault protects them against a stolen disk, but other apps running as you can read them (#201).

## Menu bar

Not settings, but in the same place:

| Item | What it does |
| --- | --- |
| Don't Read the Screen in ‹app› | Turns the screen sources off for the frontmost app ([Apps](#apps)). |
| Paste Last Result (⌃⌘V) | Pastes the last result again where the cursor is, through the same paste as a dictation, which puts your clipboard back after. ⌃⌘V works from any app. |
| Input | The connected microphones, the one recording checked; the same setting as General → Input device. "No sound from ‹mic›" points here ([mic problems](how-it-works.md#mic-problems)). |
| Rewrite Selection | Runs a saved instruction on the selection in the app the menu opened over, as if you'd held right ⌥ over it and said it ([rewrites](how-it-works.md#saved-rewrites)). "Edit Rewrites…" opens Settings → Rewrites. |
| Recent | The last 10 results, dictations and edits, newest first. Clicking one copies it, marked so clipboard managers don't record it. Kept in memory only, with history on or off, and cleared when PopTalk quits. Results that went into a password field or manager, or while secure input was on, are left out. |

## For A/B runs

| Environment variable | Effect |
| --- | --- |
| `POPTALK_PLE_MMAP=0` | Keeps the per-layer embeddings in memory. |
| `POPTALK_LORA_SPLITK=0` | Runs LoRA layers as mlx-swift-lm's `QLoRALinear`, without #192's split-K decode step (also the `mlxLoRASplitK` default). |
| `POPTALK_PROMPT_CACHE=0` | Turns off the prompt cache. |
| `POPTALK_SKIP_LLM=1` | Forces the skip-cleanup gate on (`0` off). |

Speech-bench options for the [matching steps](matching-terms.md): `--boost on|off`, `--cbw`, `--min-similarity`, `--recase-terms on|off`, `--sound-alike on`. Real-voice runs are in [Real-voice speech bench](real-voice-bench.md).
