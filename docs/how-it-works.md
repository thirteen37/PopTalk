# How PopTalk works

The detailed reference: what each key does, how a dictation flows through the pipeline, memory use, and every setting. For an overview, installation and limits, see the [README](../README.md).

## Using it, in detail

| Right ⌥ | Does |
| --- | --- |
| Hold | Dictate, or edit the selection |
| Tap | Accept the showing offer, or cancel a recording |
| Double tap | Undo |
| Tap, then hold | Edit the last insert |

- **Hold and talk.** The times here are the defaults; "Longest tap" (150–500 ms) and "Double-tap speed" (250–800 ms) in Settings → Advanced change them, and a longer tap also delays the recording bubble. A tap under 300 ms, or pressing another key while ⌥ is down (⌥E and the like), cancels. A tap also accepts the offer showing in the overlay (below), 0.4 s later, once it can't be the start of a double tap; a second press in that time drops the accept. Two taps, the second pressed within 0.4 s of the first one's release, undo the showing result; the undo runs on the second release, so ⌥ is up before any backspaces go out. Hold that second press instead and it records an edit of the text PopTalk just inserted, run as if that text were selected (live preview included) and applied in place; undo puts the previous text back. It needs the insert untouched: its field focused with the same text and not a password field, or in a terminal nothing typed since. Otherwise the overlay says "Nothing to edit" and nothing is inserted. An edit, of the last insert or a selection, whose reply PopTalk turns down (the instruction echoed back, the text doubled) leaves the text as it was and says "No change — say it another way" (#175).
- **Raw, with Shift.** Shift (either one) down at any point in a hold, even before ⌥, inserts the recogniser's transcript as is, vocabulary boosting included: no spoken formatting, numbers, cancels, cleanup model, casing fix or term learning, so it's faster too. With a selection it replaces it rather than being read as an instruction. While recording, the overlay's footer says "Raw — no cleanup" as soon as Shift is seen (redrawn at once, and the cleaned preview goes), in place of the "⇧ hold for raw" keycap that recording shows until three raw dictations (`rawHintUses` in UserDefaults; never in degraded mode); the outcome says "Raw", undo works as usual, and history records the outcome as "Raw" with no model call. Shift is a modifier, so it doesn't cancel.
- **Live preview.** While you hold the key, the overlay shows one block of text, the newest words at the bottom (up to 8 lines, the top fading): at each pause, the cleaned-up text so far with the words it changed underlined, then any words heard since; what came before the sentence being spoken turns grey. For an edit, the instruction sits small on top and the planned change below ("Correct →"), the old words struck through on red next to the new ones on blue. If you pause before letting go, release inserts that result without running the model again. Release hears the whole hold again, which can come out a word or a stop different from the preview's hearing; when you said nothing after the preview's run (no 0.3 s of the rest louder than a pause allows), it still inserts the preview, as heard then (#175). The preview hears with the default recognizer (v2 under Best of); a dictation whose Best-of pick chose another recognizer's hearing runs again on it instead. Edits never run the pick, so a held edit always gets its preview. That includes a raw fallback after a guard rejected the reply (#147), which a second run would reject again; a timeout or failure runs again.
- **Overlay.** After a dictation, the overlay shows what was inserted, 14 pt and up to 8 lines, with the words the cleanup changed underlined; what was heard is no longer repeated above it (#184). A longer text keeps whole sentences from its start and end, with "···" between. After an edit, it quotes the instruction as heard and shows the change in place: removed words struck through on red, added words on blue. When fewer than half the words are kept (a rewrite), the old text sits small above the new instead, labelled Before and After; a fix in a text over 8 lines shows only the sentences it changed. An edit that changes nothing ("No change — say it another way", "Couldn't find which word to change", or an error such as a timeout) quotes what was heard, says nothing changed, and shows how to try again (hold over the selection, or tap then hold for the last insert). In a terminal, a dictation with a line break says it has no undo instead of just leaving out the keycap. A **double tap of right ⌥** undoes it and a **tap** accepts an offer, such as remembering a corrected word as vocabulary. Both work only while the overlay is up (the undo window, 5 s by default); typing in the field closes it, so undo can't take back your typing and a tap can't accept an offer you've typed past. PopTalk catches no keys: Esc and Return always go to the app. The overlay moves above the field you're typing in if it would cover it. Drag it to move it; the position is remembered per display, and right-clicking it resets that display. A row of small icons shows anything inactive: a model still loading, a missing permission, a context source turned off, history recording on.
- **Fixing a misheard word by voice.** Over a selection or the last insert, "change X to Y" ("replace X with Y", "X should be Y") replaces every whole-word X, any case, and keeps the rest as it was (#155). Saying the misheard word often gets it heard as the word you meant ("change sync to sync" over "sink"), so when X isn't in the text, or is only there already spelled as Y, PopTalk looks for the run of 1–3 words that sounds like it (#176, `Pipeline.changeBySound`): `soundSimilarity` (below) of at least 0.75, the spelling itself at least 0.5 alike ("mail"/"male"; 0.6 when X is heard as a word of its own), split or joined words count ("any way" for "anyway"), and a word at a sentence start keeps its capital. It replaces that run only if it beats every other spot by 0.2; this needs no model. Otherwise, as when the model's answer can't be placed or changes nothing, the text stays as it was and the overlay says "Couldn't find which word to change". Two sound-alikes in the text ("their … there"), or the word heard already in it as said, count as a tie. A bare correction, one or two words or "it should be …" over a passage at least 3 words longer, that the edit model answers as a short correction, goes in place of the run that sounds like it, at 0.95 and the same 0.2 lead (`Pipeline.bareCorrection`); otherwise the model's answer is used as before. Spelling the word ("A J A Y") still works too (#50). Sound-alikes spelled far apart are missed ("right"/"write", "Erin"/"Aaron", "site"/"sight").
- **Fix it by typing.** Instead of dictating a correction, fix the dictated text in the field. About 2 s after you stop typing, PopTalk compares your version with what it inserted. If you replaced words speech recognition misheard with a name or term ("todo list" → Todoist), the overlay offers to add it to your vocabulary, with what was heard as an alias: tap **right ⌥** to add it, or ignore it. It stays up while you type. With history on, your version is recorded with the dictation. PopTalk stops watching when you leave the field, dictate again or undo, or after 3 minutes. Not in terminals or password fields, and only in apps whose text fields PopTalk can read.
- **Terminals.** In Ghostty, Terminal, iTerm2, kitty, WezTerm, Alacritty, Warp, Hyper and Tabby, Rex, apps built on Ghostty's library (such as Herdr), and any app that registers as a shell for Unix executables, undo removes the dictated text with backspaces, since ⌘Z isn't a text undo there. It only works if you haven't typed since, and not for dictations containing a line break. To change whether an app counts, Settings → Apps: add a profile for the app and set Terminal to On or Off; Automatic shows what PopTalk detects (#152).
- **Spoken formatting.** "quote … unquote", "open paren … close paren", "new line" and "new paragraph" are applied in code. So are "question mark", "exclamation mark" (or "point"), "period" and "full stop", and a "new line" the recognizer left unpunctuated, where the words around them read as a command (#181, #182; "lunch, question mark" → "lunch?"): at the end of the dictation, beside a pause, or before a capitalized word, and not after "a", "the", "to" and the like ("put a question mark after it" stays; "period" and "full stop" also need a pause before them). When that's unclear the words stay. Spoken numbers become digits where unambiguous ("twenty five percent" → 25%, "three thirty pm" → 3:30 PM); zero to nine stay words in prose.
- **While models load.** If the language model isn't ready yet, dictation inserts the raw transcript, and the overlay offers **clean up now** once it is: tap right ⌥. Edits need the model: until it's ready they leave the selection unchanged.
- **Safety net.** If the cleanup drops content (sentences, quoted or bracketed text, line breaks), undoes a spoken self-correction by stopping where you corrected yourself ("Tom, no, make that Mike" coming out as "Tom"), runs far longer than what you said, or copies the screen, PopTalk inserts the raw transcript instead. A reverted self-correction then goes in as you said it, not applied. One kind of self-correction is applied in code before the cleanup: a unit corrected to another of its kind keeps its number, so "6 days, no, months" is written "6 months" (#182). A word opening the dictation that the cleanup dropped ("So", "And", "But", "Well", "Okay", or a short interjection like "Oops," or "By the way,") is put back, as is an opening "No", "Sorry", "Wait" or "Actually" (#105, #171). Each check, its order and what it costs and buys are in [Dictation guards](guards.md).

The hotkey, from press to the end of the undo window:

```mermaid
stateDiagram-v2
    state "Idle" as Idle
    state "Held, under 300 ms" as Arming
    state "Recording, live preview" as Recording
    state "Working" as Working
    state "Outcome, undo window" as Outcome
    state "Notice" as Notice
    state "Typed-fix offer" as Offer

    [*] --> Idle
    Idle --> Arming: right ⌥ down
    Arming --> Idle: released, or another key, cancels; a lone tap accepts a showing offer 0.4 s later, a second tap within 0.4 s undoes a showing outcome
    Arming --> Recording: still held at 300 ms (right after a tap: an edit of the last insert)
    Arming --> Notice: right after a tap, still held, nothing to edit
    Arming --> Notice: speech model loading
    Recording --> Idle: another key, cancels
    Recording --> Working: released
    Working --> Idle: no speech heard
    Working --> Outcome: result applied
    Working --> Notice: error
    Notice --> Idle
    Outcome --> Arming: right ⌥ down (a tap or double tap leaves it up until it acts)
    Outcome --> Idle: undone, offer accepted, you type, or 5 s pass
    Idle --> Offer: you fixed a misheard term by typing, 2 s pause
    Offer --> Arming: right ⌥ down
    Offer --> Idle: 6 s pass
```

What a release does with what was said:

```mermaid
stateDiagram-v2
    state "Transcribe" as Transcribe
    state which <<choice>>
    state "Edit the selection or the last insert" as Edit
    state "Clean up the dictation" as Cleanup
    state "Insert the raw transcript" as Raw
    state "Apply, show the overlay" as Apply

    [*] --> Transcribe
    Transcribe --> which
    which --> Edit: text selected, or tap-then-hold (the last insert)
    which --> Cleanup: otherwise
    Cleanup --> Raw: model still loading or too slow, or a guard rejected the reply
    Cleanup --> Apply
    Raw --> Apply
    Edit --> Apply
    Apply --> [*]
```

## Pipeline

0. **Silence check (#167):** [Silero VAD](https://github.com/snakers4/silero-vad) (FluidAudio's `VadManager`, loaded with the speech models) scores each 256 ms of the recording; if no chunk reaches 0.7 (`AudioGate.voiceThreshold`), the press ends as an empty transcript does ("Nothing"), without the recognizers or the language model, which otherwise make up words from silence. Silent history clips peaked at 0.24–0.51, speech at 0.99–1.00; it adds under 1 ms per second of audio. If the VAD can't load, recordings are transcribed as before. Setting: "Skip silent recordings" (Settings → Advanced, on).
1. **Speech:** [Parakeet TDT](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2) via [FluidAudio](https://github.com/FluidInference/FluidAudio), with CTC vocabulary boosting from your saved terms and from names visible on screen. The default, "Best of v2, v3 and Ultra" (#164, #172), runs Parakeet v2, v3 and Ultra side by side on each dictation, boosted alike, and the base E2B model (LoRA off) scores each distinct transcript as the cleanup prompt's transcript; one that beats v2's by more than 1 nat is cleaned up instead (`Pipeline.pickHypothesis`). On history replayed from saved audio it removed about a quarter of the final-text word errors (155 to about 114), for about 0.1 s at the median, 100 MB of memory and 600 MB of disk. It needs the MLX provider: with LM Studio or Apple it runs as v2 alone. v3 and Ultra download in the background after v2 loads, and until they're there it runs as v2 alone too. A single model (v2, v3, Ultra, Bark 3.0 Clean, Phonon-2) can be picked in Settings → Models. The outcome shows what was inserted, as with one recognizer; "Show speech model details" (Settings → Advanced) adds a row below it for each place the recognizers heard different words: two words before, each variant with the recognizers that heard it (the picked one first, in blue), and the word after. Those words are dotted in the inserted text (#184). History records each recognizer's transcript (`candidates`) either way.
2. **Screen context:** the focused field, nearby text (Accessibility), the window title and the web domain, plus OCR around the field when an app hides its text. Password fields, password managers (`CapturePolicy.passwordManagers`: 1Password, Bitwarden, Apple Passwords and Keychain Access, Proton Pass, LastPass, Dashlane, Keeper, RoboForm, NordPass, Enpass, KeePassXC, KeePassX, DataVault, mSecure, Norton Password Manager, PasswordWallet, Secrets) and private browser windows are never read. Chromium browsers and Firefox mark a private window in its title; Safari doesn't, so PopTalk reads the description of Safari's address field, which ends "in a private window" there (English UI). Once read, every piece of screen text (field, nearby text, OCR, window title) goes through `SecretRedactor` where the snapshot is built: AWS, Stripe, OpenAI, GitHub, Google and Slack keys, Bearer tokens, JWTs, PEM private keys, `password=`/`secret:`-style pairs, `user:pass@` in URLs, `sig=` signatures, `export` lines whose name says KEY, TOKEN, SECRET or PASSWORD, and IBANs with a valid checksum become `[redacted]`, and the cursor offset moves to match. So a secret on screen never reaches the prompt, the opt-in history, the boost terms or remembered screen terms. The patterns are narrow on purpose: `password: String` in code, commit hashes, UUIDs and plain URLs stay. Each source can be turned off in Settings → Context, or per app or website in Settings → Apps: the most specific profile (app and website, then app, then website) turns sources off for that press, and a source off in Context stays off everywhere. A source turned off is never read, except the window title: it's always read, because `CapturePolicy.isPrivateWindow` matches on it and OCR uses it to find the window; with its toggle off, it's dropped before the prompt and never logged. The page's host is looked up to match a website profile, and reaches the prompt only if the profile allows the web domain. Opt-in, a screen term that changed a dictation (a boost wrote it, or the casing fix used its spelling) is remembered on this Mac and boosts and recases later dictations without the screen; unused for 30 days, it's dropped.
3. **Language model:** a PopTalk fine-tune of Gemma 4 E2B (a LoRA adapter, `adapters/gemma-4-e2b-poptalk-v7`, applied unfused on the base) running in-process with [MLX](https://github.com/ml-explore/mlx-swift-lm), for both of PopTalk's jobs; base Gemma 4 E4B with prompts tuned for it is an option in Settings. LM Studio and Apple's on-device model can be used instead; Apple's is the one for Macs with 8 GB of memory or less. A custom model id can also be a local LoRA adapter folder (as `training/` makes), applied on its base at load; for E2B fine-tunes, words that match a term on screen or in your vocabulary up to case are first given its spelling ("meal prep" → "Meal Prep").
4. **Cleanup level (#96):** Verbatim keeps word fillers and self-corrections as said, Clean (the default) removes them, and Polished also fixes grammar and homophones; um and uh go at every level. It is set in Settings → Models and per app or website in Settings → Apps, and resolved with the context sources at each press. A level other than Clean adds one `<style cleanup="verbatim"/>` (or `"polished"`) line before `<transcript>`, only for a model trained on it (`ModelSettings.levelModels`, empty for now). So today every model gets the Clean prompt, byte for byte as before, and both pickers are greyed out. Edits ignore the level. History records the resolved level with each request, and the timing log names it. `PoptalkDatagen render` takes an item's `cleanup` and bench cases can carry one; `PoptalkBench --levels` sends it to a candidate model that isn't marked yet.

### Format for the app (#170)

With "Format for the app" on (Settings → Models, off by default), a dictation is laid out for the app it goes into, after cleanup and its guards, before the insert is fitted to the cursor. Each app gets a style: its profile's (Settings → Apps → Format), else automatic: Prompt in terminals and the Claude app, Chat in Slack, Messages, WhatsApp, Discord, Telegram and Signal, Email in Mail, Outlook, Gmail and Outlook on the web, None elsewhere. Edits, raw (Shift) dictations and the "clean up now" offer aren't formatted.

- **Styles are prompts.** Chat, Email and Prompt are built in, each with a default prompt that holds its rules and two or three worked examples. Settings → Models → Edit Styles… edits a prompt (Reset to Default puts the shipped one back) or adds a style with its own name and prompt, which any app profile can then pick. Styles are stored in this Mac's UserDefaults (`formatStyles`): only edited and added ones, so a new default reaches a style you never changed. A new or edited style needs no training: the format fine-tune is trained to follow any style prompt.
- **What a style may change.** Casing, punctuation, line breaks, blank lines, list markers, and how a number, date or time is written ("December" or "Dec", "six" or "6", "third" or "3rd", "Tuesday" or "Tue", "7 pm" or "7pm", "5 percent" or "5%"). That is all "tone" covers: never word choice. Fixed rules before every style's prompt say so, and a code check (`Pipeline.formatKeepsWords`) enforces it: the reply must have the input's words in order, reading different spellings of one number, ordinal, month, weekday, time, percentage or dollar amount as the same word, and keep every line break and list the input had (Chat may add none). A list may drop the "and" or "or" before its last item. A reply that fails, or a call that times out, inserts the cleanup output unformatted.
- **When the model runs.** The format model (Settings → Advanced → Format model) is the format fine-tune by default (below); or the cleanup model with its LoRA layers off (base E2B for the default fine-tune); or base Gemma 4 E4B, which loads only with formatting on, about 3 GB more. Shipped Email and Prompt call it for dictations over 25 words (shorter ones have nothing to lay out); shipped Chat never does: its code rules lowercase the first word (not "I", a name, an acronym or a vocabulary or screen term) and drop one final period. An edited or added style calls the model on every dictation, since its prompt may change a number or a capital in one line; an edited Chat then follows its prompt, and its code rules are the fallback. A raw fallback, a Verbatim dictation, a skipped cleanup and any provider but MLX get no format call: Chat's code rules, or nothing.
- **Preview, history, logs.** The live preview includes the format step, so release reuses it. History (opt-in) records the style, the format call and whether the check passed; the timing log has the style id, the format time and the check result, no text.

#### The format fine-tune

`adapters/gemma-4-e2b-poptalk-format1` is a LoRA adapter for base E2B, trained to lay out a cleaned-up dictation in whatever style prompt it is given (`ModelSettings.formatFineTune`). Its rows come from the Claude teacher (`training/make_data_format.zsh`): Claude writes styles (invented ones, edited built-ins and the shipped three) with dictations for them, answers each through the app's own `Pipeline.format`, and only replies that pass the word check and the style's checks are kept (3,725 rows, 8.7% dropped). It has v7's recipe (rank 16, the last 16 layers, the same 7 projections, `training/lora-format1.yaml`) so it fits v7's layers exactly.

- **How it runs.** Never fused, and not a second model: for each format call `MLXProvider.formatComplete(adapter:)` points v7's LoRA layers at the format adapter's weights (`update(parameters:)`, no module replaced) and back after, inside the call's exclusive hold on the model, so cleanup never sees them. Both adapters stay resident: about 51 MB more, with formatting on. The swap itself takes no measurable time; cleanup output after a format call is byte for byte what it was (`PoptalkBench --format-swap-check`). With a cleanup model whose base or LoRA shape differs, the format call runs that model with LoRA off instead, and logs why. A plain base E2B cleanup model gets the format adapter's layers added for the call and removed after.
- **Scores.** On `bench/format-cases.jsonl` (3 runs) it passed Email 14/18 and Prompt 10/12, against 9/18 and 7/12 for base E2B and 12/18 and 8/12 for base E4B. On `bench/format-heldout.jsonl`, 93 Claude-written cases in styles the training never saw (`training/format_data.py` holds them out): 74/93 (Chat 8/9, Email 14/15, Prompt 13/15, own styles 39/54), against 55/93 for base E4B and 31/93 for base E2B. Its known weak spot: a non-Chat style that asks for a lowercase start, which the training data had too few of.
- **Speed.** 26–50-word dictations: p50 about 0.6 s (base E2B 0.48 s, base E4B 0.71 s; measured before the in-place swap, which took about 50 ms off each call). Per token it runs at the speed of the cleanup fine-tune. An unfused LoRA added about 4 ms a token on E2B (7.6–7.9 ms with LoRA off, 11.4–11.9 ms with v7's or the format adapter), mostly in one kernel: for a single token, `x @ lora_a` has 16 output columns, and MLX runs it as a long serial sum over the input (about 85 µs for each of the 16 down projections, whose input is 12288 wide; v7 adapts 80 projections, as E2B's last 16 layers have no k/v projections of their own). `FastQLoRALinear` (#192) splits that sum into 16 partial products added at the end; this brought v7 to about 8.8 ms a token, and a long format call (`PoptalkBench --format-swap-check`) from 0.91 s to 0.69 s. Its F32 sums are added in another order, so a reply can differ from the plain layer's in rare near-ties; prefill is unchanged. Compiling the LoRA branch per layer (fusing its scale, cast and add) gained nothing measurable.

`PoptalkBench --format-cases bench/format-cases.jsonl` runs the step alone on invented cases (a case can carry an edited or added style's prompt), scored by `FormatCase.score`, with the app's default format model; `--format-model base-e2b` or `base-e4b` runs it on a base, `--format-adapter DIR` on another adapter. `scripts/replay.zsh --format on` replays history with the format fine-tune, `--format base` or `e4b` with a base.

### Matching names and terms

Several steps match what was heard against terms PopTalk knows. In order:

1. **Which terms.** Your saved vocabulary comes first, then learned screen terms (opt-in, below), then up to 60 terms pulled from the screen context the model sees (`Pipeline.boostTerms`, `TermExtractor`). A single dictionary word among the screen and learned terms ("Install", "Setup") is neither boosted nor recased (#130, `Pipeline.recaseCandidates`). Screen terms are proper nouns and capitalized phrases, camelCase, ALLCAPS, and identifiers with digits, `_` or `-`. They're ranked by closeness to the cursor, presence in the window title, and frequency. Each term also gets aliases for how it's likely heard (`Pipeline.boostAliases`): camelCase split, `-` `_` `.` as spaces, digits spelled out, lowercased ("FluidAudio" → "fluid audio", "gpt-4o" → "gpt four o"), plus a phrase's fused form ("Q3 OKRs" → "q3okrs"). A saved term's "heard as" forms are aliases too.
2. **Boosting, during recognition (FluidAudio).** Parakeet TDT transcribes first, with no knowledge of the terms. FluidAudio's `VocabularyBoostingSession` then runs a second, small CTC model (Parakeet CTC 110M) over the same audio, finds spans that look like a term or alias, scores how well the audio fits the term, and proposes replacements. Two thresholds control it: `minSimilarity` (0.7), how close the heard span must be to the term before it's considered, and `cbw` (1), the context-biasing weight, the extra credit a term gets when the audio is rescored (`Pipeline.boostCbw`, `boostMinSimilarity`). Both were tuned on the real-voice and synthetic speech benches (#99): cbw 1 roughly triples the words boosting fixes on real voice without breaking more, and from 1.5 up it replaces correctly heard words; `minSimilarity` below 0.7 broke words on real voice.
3. **Re-applying the boosts (PopTalk).** PopTalk keeps only the replacements FluidAudio marks as replace and applies them to the original transcript itself (`Pipeline.applyBoosts`), because FluidAudio's own rewrite over-applied (#70: it swapped "Pop Talk build" and "3.30pm" for "PopTalk"). Each term goes only onto the run of words in its span most like the term or an alias, if that reaches the same `minSimilarity` and adds no digits the term lacks; the span's other words stay. The run may take in a neighbouring word that completes the term (the rescorer can propose "fluid" alone for FluidAudio, which would leave "FluidAudio audio"). A term made only of dictionary words, saved ones included, never replaces correctly spelled words that spell something else ("installed" → "Install", "the requests" → "Pull Requests", #132); it can still repair a misheard span or take a "heard as" form. Then `splitFused` respaces phrase terms heard as one word ("Q3OKRs" → "Q3 OKRs").
4. **Casing fix, before cleanup (E2B fine-tunes only).** Words that equal a term up to case and spacing get its spelling (`Pipeline.recaseTerms`: "meal prep" → "Meal Prep", "fluid audio" → "FluidAudio"). It holds back on whole words only; a term under 5 characters joins only pieces of 3+ characters or single letters ("d b t" → "DBT", not "an a" → "Ana"); single-word terms made of dictionary words ("Inbox") are skipped, a phrase mixing dictionary words and names gives only its names; and a term the screen shows in more than one spelling is skipped too. Setting: "Fix screen-term casing before cleanup". E4B fixes terms itself and did worse when they were pre-fixed.
5. **Sound-alike terms (experimental, off).** For words the steps above left alone that only sound like a term ("core vanta" for Korvanta), `Pipeline.termShortlist` finds runs of 1–3 words at least 0.75 similar to a term. It compares the raw spellings and sound-folded ones (ph→f, x→ks, qu→kw, q→k, z→s, soft c→s, other c→k) and skips runs overlapping a term already heard exactly. Each candidate then gets one yes/no question to the loaded model ("is this heard text the term?"); PopTalk reads how much likelier "yes" is than "no" without generating, about 12 ms a dictation after the shortlist. A score at or above −7.12, fitted for the v6 adapter, gives the term's spelling before cleanup. On invented held-out pairs: precision 0.96, recall 0.79 (#75). MLX and E2B fine-tunes only; turn it on in Settings → Models, "Match sound-alike terms (experimental)", shown with the casing fix on. The threshold needs refitting when the default adapter changes.
6. **Cleanup.** The language model sees the screen context and the terms in its prompt and fixes what's left, such as casing in context and names the steps above couldn't place. On real voice this recovers most of the term recall (#99). A dictation of 5 words or fewer gets the app, window title, domain and vocabulary but no screen text, because the model copied long screens instead of cleaning so little (#116); the steps above still use the screen.

`similarity` in these steps is 1 − edit distance / longer length, the better of the raw strings and their consonant skeletons (`Pipeline.similarity`). `soundSimilarity`, for edits (#176), is the better of that and the same on the sound-folded strings.

Related matching elsewhere:
- **Learned screen terms** (opt-in, "Remember screen terms that fix dictations"): a screen term that changed a dictation, through a boost or the casing fix, is remembered on this Mac only. It boosts and recases later dictations without being on screen, up to 200 terms, dropped after 30 days unused (`LearnedTerms`). It needs screen boosting on. Undoing a dictation, or fixing a term it wrote by typing or a tap-then-hold edit, forgets that term (#130); saved vocabulary is never removed that way.
- **Skip-cleanup gate** (experimental, off): a dictation goes in as heard only if it has no filler or correction cue, no spoken command, starts capitalized, ends with `.`, `!` or `?`, has at most 40 words, and the sound-alike shortlist finds no near-miss term in it (`Pipeline.skipsLLM`).
- **Typed fixes:** when you fix a dictation by typing, PopTalk diffs your version against the insert word by word (`TypedCorrection`). A replaced word that came from the transcript, where your word didn't, counts as misheard and becomes a vocabulary offer, with what was heard as its alias.
- **Re-dictation** (history only): a dictation into the same field within 30 s of the insert, or 120 s after it was deleted or undone, that is at least 0.6 similar to the last raw transcript is recorded as saying it again (`Redictation`).
- **Trace** (history only, #182): each request's history line lists the stages and rules it reached (`Pipeline.rules`), whether each changed or decided anything, and seconds for the timed ones. Names and numbers only, no text. [`docs/guards.md`](guards.md) has the names.

On an M-series Mac, the time from releasing the key to inserted text is usually under a second. The fixed start of each prompt (instructions, screen context) is cached between requests, which cuts prompt processing time. With MLX, once the screen is read during the hold, a dictation's prompt is prefilled up to the transcript and cached (#139), so release only processes the transcript.

While the key is held, screen context and the selection are read alongside the recording, so they're ready at release:

```mermaid
sequenceDiagram
    actor User
    participant App as PopTalk
    participant Mic as Microphone
    participant Screen as Screen context
    participant ASR as Parakeet
    participant LLM as Gemma, MLX
    participant Overlay

    User->>App: hold right ⌥
    App->>Mic: start recording
    Note over App: 300 ms later, unless a tap or another key cancels
    par
        App->>Screen: read field, nearby text, title, OCR
    and
        App->>Screen: read the selection
    end
    App->>Overlay: show recording
    opt MLX, no selection
        App->>LLM: prefill the dictation prompt up to the transcript (#139)
    end
    loop every 0.5 s while held
        App->>ASR: transcribe the audio so far
        App->>Overlay: live transcript
        opt paused with new words, live preview on
            App->>LLM: speculative cleanup or edit
            LLM-->>App: result
            App->>Overlay: cleaned text or planned edit, changes marked
        end
    end
```

At release:

```mermaid
sequenceDiagram
    actor User
    participant App as PopTalk
    participant ASR as Parakeet
    participant LLM as Gemma, MLX
    participant Field as Focused app
    participant Overlay
    participant History

    User->>App: release right ⌥
    App->>ASR: transcribe, boosted by vocabulary and screen terms
    ASR-->>App: transcript
    App->>Overlay: what was heard
    alt live preview ran on this transcript, or nothing was said after it
        Note over App: reuse its result
    else edit the selection
        App->>LLM: edit prompt, cached prefix
        LLM-->>App: action and text
    else dictation
        App->>LLM: cleanup prompt, cached prefix
        LLM-->>App: cleaned text
        Note over App: guards (docs/guards.md), raw transcript if a check fails
    end
    App->>Field: paste
    App->>Overlay: what was inserted (an edit: the change marked), double-tap right ⌥ to undo
    opt history on
        App->>History: request, reply and outcome
    end
    opt double tap within the undo window
        User->>App: tap right ⌥ twice
        App->>Field: ⌘Z, or backspaces in a terminal
    end
    opt you fix it by typing
        User->>Field: type
        Field-->>App: value changed, Accessibility
        Note over App: 2 s after the last change, diff your version against the insert
        opt a misheard term
            App->>Overlay: offer it, tap right ⌥ to add
        end
        opt history on, once PopTalk stops watching
            App->>History: your version, linked to the request
        end
    end
```

## Memory

With the default model, PopTalk uses about 1.6 GB of memory (about 3 GB with Gemma 4 E4B). Apple's on-device model runs in macOS, outside PopTalk, so it suits Macs with 8 GB or less; Settings suggests it there. PopTalk keeps a text-only copy of the Gemma model (without its vision and audio weights) and reads Gemma's per-layer embeddings from that file on disk rather than holding them in memory.

## Settings

Tuning details and experimental features are on the Advanced tab.

- **General:** input device, live cleanup preview (on by default; it uses the GPU at each pause), reset overlay position, launch at login, version.
- **Context:** which context sources are read, and whether to remember screen terms that fix dictations (off by default; stored on this Mac only, never synced; turning it off offers to forget them). Below that, opt-in local usage history, for training better models: off by default, audio optional, wiped with one button (this Mac or, with history sync on, all of them).
- **Models:** the speech model (Best of v2, v3 and Ultra by default, MLX only; Parakeet TDT v2, v3, Ultra, Bark 3.0 Clean, Phonon-2); the language-model provider (MLX, LM Studio, Apple, with LM Studio's server and models); the cleanup level (Verbatim, Clean, Polished; greyed out unless the cleanup model was trained for levels, and each app profile can set its own); "Format for the app" (off) and Edit Styles… (see [Format for the app](#format-for-the-app-170)); load status.
- **Advanced:** the undo window (2–15 s, default 5), the longest tap (150–500 ms, default 300) and the double-tap speed (250–800 ms, default 400); the MLX model for each role (cleanup and edit), including a custom Hugging Face id or local folder, and the format model (the format fine-tune, the cleanup model's base, or Gemma 4 E4B); "Fix screen-term casing before cleanup" (on; shown only for an E2B fine-tune adapter), and under it "Match sound-alike terms" (experimental, off); "Show speech model details" (off; shown with Best-of and MLX: when the recognizers heard different words, the outcome adds a row per place they differ, marks the one picked and stays up 1.5 times as long, #172); "Skip cleanup for clean dictations" (experimental, off: inserts a dictation with no fillers or corrections as heard, without the model).
- **Permissions:** live status of each permission.
- **Vocabulary:** saved terms. Add, edit (double-click or the pencil) or delete them, each with optional "heard as" forms the recognizer should map to it. PopTalk offers to remember a correction; it never saves one silently. Imports from FluidVoice. Below, "Learned from screen" lists remembered screen terms (up to 200, newest first): move one to your vocabulary, delete it, or forget all.
- **Sync:** iCloud Drive sync, each toggle off by default and turning one off offers to delete this Mac's synced copy. Saved vocabulary (`PopTalk/vocabulary`, one file per Mac): each file holds the latest change per term, and the newest change wins, so a delete on one Mac sticks. Usage history, when it's on (`PopTalk/history`, audio excluded), to merge your Macs' history.

Settings for A/B runs: `POPTALK_PLE_MMAP=0` keeps the per-layer embeddings in memory, `POPTALK_LORA_SPLITK=0` runs LoRA layers as mlx-swift-lm's `QLoRALinear` (#192), `POPTALK_PROMPT_CACHE=0` turns off the prompt cache, and `POPTALK_SKIP_LLM=1` forces the skip-cleanup gate on (`0` off). Speech-bench options for the matching steps: `--boost on|off`, `--cbw`, `--min-similarity`, `--recase-terms on|off`, `--sound-alike on`; real-voice runs are in [Real-voice speech bench](real-voice-bench.md).
