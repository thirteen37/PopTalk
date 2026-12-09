# Settings

Every PopTalk setting, tab by tab. Tuning details and experimental features are on the Advanced tab. How each feature works is in [How PopTalk works](how-it-works.md).

## General

| Setting | Default | What it does |
| --- | --- | --- |
| Input device | | The microphone PopTalk records from. |
| Live cleanup preview | On | Cleans up what you've said at each pause while you hold the key ([live preview](how-it-works.md#live-preview)). It uses the GPU at each pause. |
| Reset overlay position | | Forgets where you [dragged the overlay](how-it-works.md#position-and-status-icons). |
| Launch at login | | |
| Version | | Shows the installed version. |

## Context

| Setting | Default | What it does |
| --- | --- | --- |
| Context sources | | Which [screen context](how-it-works.md#screen-context) sources are read: focused field text, nearby text, screen text (OCR), app and window title with the web domain, and boosting recognition with words on screen. A source off here stays off in every app. |
| Remember screen terms that fix dictations | Off | [Learned screen terms](matching-terms.md#learned-screen-terms). Stored on this Mac only, never synced. Turning it off offers to forget them. |
| Usage history | Off | Opt-in local history, for training better models. Audio is optional. One button wipes it, on this Mac or, with history sync on, on all of them. |

## Models

| Setting | Default | Options | What it does |
| --- | --- | --- | --- |
| Speech model | Best of v2, v3 and Ultra (MLX only) | Parakeet TDT v2, v3, Ultra, Bark 3.0 Clean, Phonon-2 | See [speech recognition](how-it-works.md#speech-recognition). |
| Provider | MLX | MLX, LM Studio (with its server and models), Apple | See [language model](how-it-works.md#language-model). |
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
| Skip cleanup for clean dictations (experimental) | Off | | Inserts a dictation with no fillers or corrections as heard, without the model. See [skip-cleanup gate](how-it-works.md#skip-cleanup-gate-experimental). |

## Apps

A profile for an app, a website, or an app and a website changes these for that press. The most specific profile wins: app and website, then app, then website.

| Setting | What it does |
| --- | --- |
| Context sources | Turns sources off for that press. A source off in Context stays off everywhere. |
| Cleanup level | The app's or website's own [cleanup level](how-it-works.md#cleanup-level). |
| Format | The app's [format style](how-it-works.md#format-for-the-app), in place of the automatic one. |
| Terminal | Automatic (what PopTalk detects), On or Off. See [terminals](how-it-works.md#terminals). |

## Permissions

Shows the live status of each permission.

## Vocabulary

Your saved terms. Add, edit (double-click or the pencil) or delete them, each with optional "heard as" forms the recognizer should map to it.

- PopTalk offers to remember a correction; it never saves one silently.
- Imports from FluidVoice.
- Below, "Learned from screen" lists [remembered screen terms](matching-terms.md#learned-screen-terms), up to 200, newest first: move one to your vocabulary, delete it, or forget all.

## Sync

iCloud Drive sync. Each toggle is off by default, and turning one off offers to delete this Mac's synced copy.

| What | Folder | How |
| --- | --- | --- |
| Saved vocabulary | `PopTalk/vocabulary`, one file per Mac | Each file holds the latest change per term, and the newest change wins, so a delete on one Mac sticks. |
| Usage history, when it's on | `PopTalk/history`, audio excluded | Merges your Macs' history. |

PopTalk doesn't encrypt these files itself. They're end-to-end encrypted only with Advanced Data Protection on (System Settings › Apple Account › iCloud); without it, Apple holds the keys. On this Mac, FileVault protects them against a stolen disk, but other apps running as you can read them (#201).

## For A/B runs

| Environment variable | Effect |
| --- | --- |
| `POPTALK_PLE_MMAP=0` | Keeps the per-layer embeddings in memory. |
| `POPTALK_LORA_SPLITK=0` | Runs LoRA layers as mlx-swift-lm's `QLoRALinear`, without #192's split-K decode step (also the `mlxLoRASplitK` default). |
| `POPTALK_PROMPT_CACHE=0` | Turns off the prompt cache. |
| `POPTALK_SKIP_LLM=1` | Forces the skip-cleanup gate on (`0` off). |

Speech-bench options for the [matching steps](matching-terms.md): `--boost on|off`, `--cbw`, `--min-similarity`, `--recase-terms on|off`, `--sound-alike on`. Real-voice runs are in [Real-voice speech bench](real-voice-bench.md).
