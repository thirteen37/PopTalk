# How Cotypist gathers context, second pass (#174)

Follow-up to #19 (Nov 19), which led to #24–#28: skip password fields, password managers and private windows; an
asymmetric context window; cursor-ranked boost terms; field-focused OCR and nearby AX text; and exposing
Chromium/Electron AX trees. This pass asks whether Cotypist records the screen continuously and keeps a per-app text
cache, and what PopTalk should take from that.

Evidence comes from Cotypist 2026.5.3 (build 85) installed on a dev Mac: the bundle, its data folders, a running
process, and Apple's unified log for that process. Public pages are cited at the end. Each finding is marked:

- **[C] confirmed:** seen directly on the installed app (bundle, files, process, log) or stated in Cotypist's own
  docs or UI strings.
- **[I] inferred:** a likely reading of that evidence that was not seen directly.

Cotypist's database is encrypted, so its rows were not read. Only file sizes, times, key names and log counts were
looked at. No screen text, typed text or app names from the test Mac are in this doc.

## Summary

- **Screen capture is near-continuous while you type, but OCR isn't.** While typing, Cotypist grabbed a window image
  about every 100 ms (10 Hz) for 30 s or more at a stretch: 295 grabs in 90 s, about 1,000 in 15 min [C]. Vision text
  recognition ran only 14 times in about 10 min, each time on a whole window scaled to about 2,000 px wide [C]. The
  frequent grabs most likely serve the "improve suggestion appearance" setting (matching the inline suggestion to the
  text around it), not context [I].
- **There is no rolling cache of every app's screen text. There is a store of what you type.** With "Record your
  writing" on (off by default), each field session is saved: text before and after the cursor, the selection, the
  app, the web domain, typing and environment context, and the OCR text from the screen [C]. It goes into an encrypted
  SQLite database and syncs end to end encrypted through the user's iCloud when sync is on [C]. It feeds
  personalization: a derived profile and a typing history that biases word choice [C]. It is not used to fill in
  context for apps you aren't typing in [I].
- **Live context is read per completion, from the focused field outward:** AX focused-field text, window title,
  placeholder, OS user name, optional clipboard, and the OCR text [C]. Capture is driven by AX notifications (focus,
  selection, window changes) and a keyboard event tap [C].
- **Cost:** about 0.4% of one core averaged over 29 h and 3–4% while typing. 590–660 MB footprint with a 5.2 GB
  Gemma 4 E4B GGUF memory-mapped. The database is about 29 MB plus WAL after roughly 8.5 months [C].
- **For PopTalk:** #164 caps what more screen text can do. Only 4 of 29 corrected words were on screen, and screen
  terms already add about as many errors as they fix. So the best things to take are cheap privacy hardening, plus an
  offline replay that measures, before any code, whether terms carried over from recent presses would help.
  Continuous capture and an on-disk cache are not worth it for PopTalk.

## 1. What Cotypist captures, when, how and how often

### Permissions and build

- Accessibility (required), Screen Recording (optional, "recommended"), clipboard (optional, off by default, a Pro
  feature) [C: UI strings, privacy page]. The Info.plist has no usage-description strings, which macOS doesn't require
  for these permissions [C].
- Hardened runtime with no App Sandbox entitlement. Entitlements: CloudKit (container `iCloud.app.cotypist.Cotypist`),
  push, Apple Events automation, and a keychain access group [C].
- Linked: ScreenCaptureKit, Vision, NaturalLanguage, Metal/MetalKit/Accelerate (an embedded llama.cpp: GGUF, KV
  cache and Gemma/Qwen chat templates in the binary), GRDB (SQLite), CloudKit, CryptoKit, Sparkle and Sentry [C]. No
  CoreML link. The ANE bundles in its cache are most likely Vision's OCR models [I].
- No model ships in the bundle (43 MB). The chosen model downloads to the app-data folder, a 5.2 GB
  `gemma-4-E4B-Q5_C.gguf` on the test Mac [C]. Third-party write-ups name Qwen 2.5 1.5B and Gemma 4 E2B in earlier
  versions.

### Triggers

- **AX notifications:** the binary names `AXFocusedUIElementChanged`, `AXFocusedWindowChanged`, `AXSelectedTextChanged`,
  `AXUIElementDestroyed`, `AXApplicationDeactivated`, `AXApplicationHidden` and `AXWindowMiniaturized`, with
  `AXObserver` [C]. It reacts to focus, caret and window changes rather than polling [I].
- **Keyboard:** a `CGEventTap` [C], to see keystrokes and the accept shortcut (Tab) [I].
- Like PopTalk, it detects Electron and Chromium Embedded Framework apps [C: strings], most likely to turn on their AX
  trees [I].

### What goes into a completion

- The focused field's text before and after the cursor and the selection, through Accessibility [C].
- The window title, the field's placeholder, the OS user name and the web domain [C: field names in the binary and
  the sync page].
- Clipboard, if enabled. It skips concealed and transient pasteboard types (`org.nspasteboard.ConcealedType`,
  `TransientType`) [C: strings].
- **OCR text** from a Screen Recording capture, run on-device with `VNRecognizeTextRequest` [C].
- User-written custom instructions and the personalization profile [C].

### How often (measured on the running app)

| Window | Window-image grabs | Vision OCR calls | CPU used |
|---|---|---|---|
| 90 s stream while working | 295 | 0 | 3.6 s (4% of a core) |
| 6 min between two samples | | | 11.8 s (3.3%) |
| last 15 min | 1,043 | 14 | |
| about 80 min of retained info logs | about 4,600, up to about 1,670 per 10 min | | |
| process lifetime, 29 h | | | 413 s (0.4%) |

- **Window grabs** are logged as `SLSWindowListCreateImageProxying` (the CGWindowList image path, proxied through
  the screen-recording daemon). In active stretches they come every 100 ms, each followed 20–30 ms later by a reorder
  of one of Cotypist's own windows [C]. Cotypist's setting says "Uses screenshots to improve how suggestions integrate
  with their surroundings. This may occasionally cause a purple Screen Recording notice", so these grabs are most
  likely the appearance feature tracking what sits under the inline suggestion [I]. They were not followed by OCR [C].
- **OCR** ran about once a minute while typing (14 runs in about 10 min). Each ran on a full-window image about
  2,000 px wide with a whole-image ROI, and each came with a clipboard read in the same second [C]. That points to one
  context capture per completion session (a new field, or a pause and resume), reused for the keystrokes that follow,
  rather than OCR per keystroke [I].
- Password-manager windows are left out of its screenshots [C: privacy page]. The binary carries about 25
  password-manager bundle IDs, plus IDEs and terminals with their own defaults [C].

## 2. What Cotypist keeps

Data folder `~/Library/Application Support/app.cotypist.Cotypist`, 4.9 GB, almost all of it the model [C]:

| File | Size | What it is |
|---|---|---|
| `cotypist.db` (+ `-wal`, `-shm`) | 28.8 MB + 4 MB WAL | Encrypted SQLite: no SQLite header, key in the Keychain [C]. Recorded inputs and sync state [C: schema strings]. |
| `cotypist-pre-sync-<date>.db` | 11.2 MB | Encrypted copy taken before the first sync merge. The docs say it's kept for 30 days [C]. |
| `completionCache.dat` | about 20 KB | Encrypted, rewritten every 1–2 min while typing [C]. Most likely recent completions or prompt state [I]. |
| `completionStats.json` | 62 KB | Per-day aggregate counts only (completions, characters, words), 178 days [C]. |
| `Models/` | 5.2 GB | GGUF model [C]. |

Cache folder `~/Library/Caches/app.cotypist.Cotypist`, 78 MB: tokenizer caches (8 MB and 4 MB), a Sparkle update
image, an NSURLCache database, and compiled Vision/ANE bundles [C]. There's no text cache there [C].

**The schema**, from SQL and migration strings in the binary [C]. Table `user_inputs` has the columns
`textUpToCursor`, `selectedText`, `textAfterCursor`, `textLanguage`, `appBundleIdentifier`, `domain`, `typingContext`,
`environmentContext`, `environmentContextDescription`, `screenshotText`, `screenshotData`, `textFieldProperties`,
`appProperties`, `createdAt`, `updatedAt` and `originDeviceID`. It is indexed on app + updatedAt, domain + updatedAt and
typingContext + updatedAt. The sync tables are `sync_dirty`, `sync_state`, `sync_tombstones`, `sync_recycle_bin` (with
app and domain), `sync_keys` and `sync_kv`. There's also an app-override table. Log strings mention persisting
"text field snapshots" and a "warm-start" of recent snapshots at launch [C]. So recent field context is also reloaded
from disk [I].

- **Retention:** no automatic expiry is documented. Deletion is manual, for everything or per app or domain [C]. A
  defaults key records a daily index rebuild or vacuum of the recorded "corpus" (it equals today's day number) [C],
  most likely the source of the personalization profile [I].
- **Growth:** the WAL grew 107 KB in 6 min of work [C]. The docs say each input is a few KB and a year on two Macs is
  usually under 100 MB [C]. On the test Mac, with recording and sync both on (both off by default), the database went
  from 11.2 MB to 28.8 MB in the 18 days after sync was turned on. Sync bookkeeping (encrypted envelopes per record)
  accounts for much of that [I].
- **Screenshots:** the docs say screenshots are discarded and "only the recognized text is ever stored" [C]. The
  schema still has a `screenshotData` column. It couldn't be checked because the database is encrypted. It may be
  legacy or a debug path [I].
- **Retrieval:** recorded inputs feed a "derived personalization profile" and a typing history that "slightly favor[s]
  the words and phrases you prefer", with a strength slider [C]. The indexes on app, domain and typingContext suggest
  the history is looked up per app or domain [I]. There's no sign that one app's screen text feeds another app's
  completion [I].

## 3. Costs

- **CPU:** 0.4% of a core averaged over 29 h, and 3–4% while typing (OCR, 10 Hz grabs, LLM decode) [C]. Release
  2026.5.1 cut CPU and energy "especially while it sits idle" [C].
- **Memory:** a 590–660 MB footprint. RSS is about 4 GB because the 5.2 GB model is file-mapped [C]. The site says
  1–2.5 GB while active [C].
- **Disk:** the model, plus tens of MB of database [C].
- **Battery:** opt-in modes for running on battery (completions on request only, a lighter model, shorter
  completions) [C]. No figures are published.
- **UX:** the appearance grabs can show the purple screen-recording indicator [C: setting text].

## 4. Privacy model

- Screenshots are processed in real time and never stored or sent; the screen text recognized in them is stored with
  recorded inputs [C].
- Recording is off by default and can be turned off per app or per domain from the menu bar [C]. Since 2026.5.3 it no
  longer records in private browser windows [C: release notes]. How it detects them, including Safari, isn't
  documented [I].
- Password fields are blocked by macOS. A length check catches revealed passwords [C]. Password managers are ignored
  and left out of screenshots [C]. A redaction pass removes secret-shaped strings before storage: API keys (AWS,
  Stripe, OpenAI, GitHub, Google, Slack), JWTs, PEM private keys, `password=`-style pairs, credentials in URLs, signed
  URL `sig=` values, `export VAR=` lines and IBANs [C: regex list in the binary; the homepage says "Passwords and API
  keys are removed before storage"].
- **What leaves the Mac:** no text goes to Cotypist [C: docs]. Anonymous usage counts go to BigQuery and crash reports
  to Sentry, both opt-out. License validation sends a license key, email, computer name and a Mac identifier [C:
  privacy policy]. With sync on, recorded inputs and their screen text go end to end encrypted to the user's own iCloud
  [C].

### The owner's suspicion, answered

- *"Records the screen constantly":* **partly.** Window grabs run at about 10 Hz while you type [C], but OCR runs
  about once a minute [C], and nothing indicates capture while no text field is active [I: the quiet stretches in the
  log line up with pauses].
- *"A detailed cache of every app's text":* **no rolling screen cache. It is a store of what you type.** Each field
  session is kept with its OCR'd surroundings when recording is on, per app and domain, encrypted, with no expiry
  [C]. Its job is personalization, not pre-press context [I].

## 5. What PopTalk should take from it

PopTalk today reads context once per press. `ScreenContext.capture` starts after the tap threshold, in parallel with
recording, and reads the AX focused field, a 200 ms nearby-AX walk, the window title and domain, and OCR of a band
around the field only when AX gives little. It holds all of that in memory for the one request, keeps it out of
password fields, password managers and private windows, and lets the user turn sources off per app. Only the opt-in
history persists the prompt (screen context included), and `LearnedTerms` keeps screen terms that fixed a dictation.

Two facts from #164 (`docs/reviews/2026-12-03-real-accuracy.md`) bound any gain from more screen text:

- About 62% of wrong final words come from speech recognition. The corrected word was on screen at the press in only
  **4 of 29** cases.
- Screen terms already cut both ways. Cleanup swapping in a screen term is more common in troubled dictations (20%
  against 6%), and on the replay, screen-term swaps added 4 errors and removed 5. More screen text means more boost
  candidates and more false swaps.

So "capture more, earlier" can't do much for accuracy unless the missing words show up somewhere PopTalk doesn't look
today. That is cheap to measure first.

### Ranked proposals (expected gain against cost and privacy risk)

1. **Privacy hardening to Cotypist's level.** Gain: privacy, with no accuracy cost. Cost: S. Risk: low.
   - Redact secret-shaped strings from screen text in `Pipeline`/`Prompts` before the prompt is built, which also
     keeps them out of the opt-in history, and before `TermExtractor` (a token is never a useful boost term). Start
     from the pattern families listed in section 4. The risk is a false positive that drops a context word.
   - Add the password managers Cotypist covers and `CapturePolicy.passwordManagers` doesn't (Keeper, RoboForm,
     NordPass, DataVault, mSecure, Norton Password Manager, KeePassX, PasswordWallet, Secrets, and alternate 1Password,
     LastPass and Dashlane IDs). A one-line set change with a test.
   - A short spike: can Safari private windows be detected (an AX attribute, or the window's tab bar)? Cotypist
     claims private-window detection as of 2026.5.3, and PopTalk's `isPrivateWindow` misses Safari today.
2. **Measure carry-over before building any cache (an offline replay).** Gain: a decision. Cost: S. Risk: none. The
   history already keeps each press's screen context, app and time. A script, counts only, would answer two
   questions. First, for dictations that were undone, repeated or typed over, was the corrected word among the screen
   terms of an earlier press in the same app in the last 5, 15 or 60 min, against the 4 of 29 at the press? Second,
   on the replay and bench, how many extra boost or cleanup swaps would a union of those terms cause? If the
   carry-over ceiling isn't clearly above the press-time one, stop here.
3. **If (2) pays: an in-memory carry-over of recent screen terms.** Gain: ≤ what (2) measures. Cost: M. Risk: low.
   Keep the screen terms (not the text) of the last few presses per app or window in memory, with a TTL of about
   10–15 min, cleared on screen lock, sleep and quit. Feed them to `boostTerms` below current-screen terms, and never
   to the cleanup prompt. Nothing new is read from the screen, nothing is persisted, and the exclusions apply as
   today: no terms from or for private or sensitive presses, and per-app profiles respected. `LearnedTerms` remains
   the only on-disk term store.
4. **Clipboard as an opt-in context source.** Gain: unknown (people often copy a name before dictating). Cost: S–M.
   Risk: medium. Off by default, read in memory at the press only, skipping `ConcealedType`/`TransientType` and
   password managers, and fed to terms only. Its value can't be estimated from history, since history doesn't keep
   the clipboard, so it would need a counts-only live trial. Lower priority than 1–3.
5. **Not recommended: continuous capture like Cotypist's.** That means AX observers in every app, periodic OCR, and a
   rolling per-app screen-text cache, in memory or on disk. The gain is capped by the numbers above, and the extra
   text raises false swaps. It costs always-on observers and OCR (Cotypist pays 3–4% of a core while typing), shows
   the screen-recording indicator, and drains battery. It also breaks PopTalk's simplest promise, that the screen is
   read only while the key is held. The on-disk variant would also break the rule that screen text is never persisted
   outside the opt-in history. Cotypist needs continuous capture because it completes on every keystroke. PopTalk
   acts once per press.
6. **Not needed: pre-press warm-up for latency.** Capture runs during the hold, alongside recording, so it is off the
   critical path except for very short presses. Revisit only if the `context total` timings show it on the path.

Already covered in PopTalk, so no proposal: learning vocabulary from the user's own typed fixes (`TypingWatch` offers
corrected words as vocabulary), field-centred OCR (#27), and Chromium/Electron AX exposure (#28).

## 6. Proposed follow-up issues (not filed; for owner review)

1. **Redact secrets from screen context and widen the password-manager list.** Add a secret-pattern redactor in
   PoptalkCore, applied to screen text before the prompt and term extraction, with tests per pattern family. Add the
   missing password-manager bundle IDs to `CapturePolicy`. Include a spike on Safari private-window detection.
2. **Replay: would terms carried over from recent presses fix more dictations?** A counts-only script over history:
   the corrected-word coverage of the same-app screen terms from earlier presses within 5, 15 and 60 min, against
   press-time coverage, and the extra swaps on replay and bench. It decides whether issue 3 happens.
3. **(Conditional on 2) In-memory carry-over of recent screen terms per app.** Terms only, a TTL, cleared on
   lock/sleep, lower boost weight, never in the cleanup prompt, never persisted. Needs a bench run and a history replay
   against main.
4. **(Optional) Opt-in clipboard terms.** Off by default, read at the press in memory, skipping concealed and
   transient types. Needs a live counts-only trial before shipping.

## Sources

- Cotypist privacy overview: <https://cotypist.app/help/privacy>
- Cotypist privacy policy: <https://cotypist.app/privacy>
- Cotypist iCloud sync: <https://cotypist.app/help/sync>
- Cotypist personalization: <https://cotypist.app/help/personalization>
- Cotypist tips: <https://cotypist.app/help/tips>
- Cotypist homepage (requirements, memory, battery modes): <https://cotypist.app/>
- Release notes (Sparkle appcast): <https://cotypist.app/updates/cotypist.xml>
- Implicator profile (Accessibility-based input, Qwen 2.5 1.5B, 1–2 GB): <https://www.implicator.ai/cotypist-the-german-indie-behind-ai-autocomplete-everywhere.md>
- Daring Fireball link (inline suggestions in the app's font): <https://daringfireball.net/linked/2026/06/18/cotypist>
- MacSparky review: <https://www.macsparky.com/blog/2026/05/cotypist-brings-smart-autocomplete-to-every-mac-app/>
- No Hacker News or Reddit threads on how Cotypist gets context turned up in searches.
- Earlier pass: #19, follow-ups #24–#28. Error attribution: #164, `docs/reviews/2026-12-03-real-accuracy.md`.
