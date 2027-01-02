# How PopTalk works

The detailed reference: what each key does, how a dictation flows through the pipeline, and memory use. For an overview, installation and limits, see the [README](../README.md).

- [Settings](settings.md): every setting, tab by tab, and the A/B environment variables.
- [Matching names and terms](matching-terms.md): how misheard names and jargon get their spelling.
- [Dictation guards](guards.md): the code checks around the cleanup model. Their bench and replay numbers are in [Guard evidence](guards-evidence.md).

## The hotkey

Everything runs from one key, right ⌥ by default. Hold it to talk; tap it to accept or cancel; double-tap it to undo.

Settings → General → "Trigger key" picks another (#245): left ⌥, right ⌘, right ⌃, right ⇧ or Fn/Globe (`TriggerKey`). Every gesture below moves with it, and the overlay's keycaps, Settings and the menu name it. Each is a modifier, read from the event tap's modifier-change events by its own side's flag, so the same key on the other side can't hide its release. A tap of one reaches the app as a lone modifier press, which apps ignore. F13–F19 aren't offered: a tap would reach the app as a key press (a terminal can print an escape sequence for one), and keeping them out would take an active event tap on every keystroke.

- **Clashes.** Raw is Shift, on either side but never the trigger itself: with right ⇧ as the trigger, raw is left ⇧.
- **Fn/Globe.** A lone Fn press also runs System Settings › Keyboard › "Press 🌐 key to" (the emoji picker, the input source or Dictation), and the event tap only listens, so it can't stop that. Settings warns next to the option unless that setting (`AppleFnUsageType` in `com.apple.HIToolbox`) is Do Nothing.
- The examples below say right ⌥.

| Right ⌥ | Does |
| --- | --- |
| Hold | Dictate, or edit the selection |
| Tap | Accept the showing offer, or cancel a recording |
| Double tap | Undo |
| Tap, then hold | Edit the last insert |
| Hold, then Space | Hands-free: recording stays on after release; tap to finish, Esc to cancel |

The timings, with their defaults. The first two change in Settings → Advanced ([ranges](settings.md#advanced)).

| Timing | Default | Meaning |
| --- | --- | --- |
| Longest tap | 300 ms | A press shorter than this is a tap. A longer setting also delays the recording bubble. |
| Double-tap speed | 0.4 s | The second tap must be pressed within this time of the first one's release. |
| Undo window | 5 s | How long the overlay stays up, and with it undo and offers. |

### Dictate and cancel

Hold right ⌥, talk, and release. A tap under 300 ms cancels, and so does pressing another key while ⌥ is down (⌥E and the like), except Space, which goes [hands-free](#hands-free).

Three taps that cancel within 10 seconds show "Hold to talk: a tap cancels" (#242, `TapHint`). Only taps that stand alone with the overlay hidden count: a double tap, a tap that accepts an offer, and any hold start the count over.

### Mic problems

When a recording gives nothing to transcribe, the overlay says which of two things happened (#242, `AudioGate.verdict`):

- **No audio at all**: no buffers, or every sample below 16-bit resolution (digital silence). That is a muted input, a closed lid's built-in mic, or a dead or wrong device. The error names the input ("No sound from ‹mic›") and says how to fix it: check it's on and unmuted, or choose another from the menu bar's Input submenu. The submenu lists the connected mics, with the one in use checked, and sets the same thing as Settings → General → Input device. A mic that fails to open says "Couldn't open ‹mic›" the same way. The device name is logged; nothing else about the audio is.
- **Audio but no speech**: below the level gate, no voice by the [silence check](#silence-check), or an empty transcript. A short notice says "Didn't hear any speech".

Both need the hold to last at least 1 s (`AudioGate.reportAfter`). A shorter one is taken for an accidental hold just past the tap threshold, and ends as before: no card, only Basso. Either way Basso plays once.

### Sounds

With Settings → General → "Play sounds" on (the default), PopTalk plays quiet macOS system sounds (#244): Tink when the recording bubble shows, Pop with the result, Basso on an error or when nothing was heard. Undo and adding a word to your vocabulary make no sound.

The mic opens at the key press, before the 300 ms that tell a hold from a tap (#209), so Tink plays into a recording that is already running: through speakers, the mic hears it. It is left in rather than cut out, because cutting it would also cut what you started saying at the press. On the 50 real-voice bench clips with Tink mixed in at 0.3 s, as loud as the speech, the raw word error rate stayed at 15.2%; Parakeet hears Tink alone as nothing, and the voice check doesn't take it for a voice, so a hold with only Tink in it still inserts nothing. Pop and Basso play only after the mic has stopped. Playing a sound takes about 20 ms of the main thread (60–90 ms the first time), after the mic is already running.

### Lowering other audio

With Settings → General → "Lower other audio while recording" on (off by default, #248), music, video or a call doesn't compete with your voice. When the recording bubble shows (past the tap threshold, so a tap leaves the volume alone), PopTalk turns the default output's volume down to a quarter of what it was, then plays Tink louder by as much, so it sounds as before. Whenever the recording stops (release, cancel, an error, nothing heard, hands-free's finish, Esc or time limit, or PopTalk quitting) the volume goes back, but only if it is still what PopTalk set: a change you made meanwhile stays.

- It lowers the system volume; it doesn't pause media, which would need private APIs or media keys and could resume something PopTalk didn't pause. A video or podcast keeps playing, quietly.
- Calls aren't detected: a call's audio is lowered like anything else. On a Bluetooth headset whose mic you dictate with, the headset is in call mode; it is lowered all the same.
- An output whose volume can't be set (some USB and HDMI devices) is left alone.
- While lowered, the volume before is kept in PopTalk's settings, so if PopTalk crashes mid-recording, the next launch puts it back (again, only if it's still at PopTalk's level). Lowering and restoring log the volume levels, nothing else.

### Undo

Two taps undo the showing result. The undo runs on the second release, so ⌥ is up before any backspaces go out.

Undo works only while the overlay is up. Typing in the field closes the overlay, so undo can't take back your typing. In a terminal, undo works differently ([Terminals](#terminals)).

To replace a bad take, undo it and dictate again; when the new take is similar, it counts as a redictation of the undone one (#95, [History](#history)), with its vocabulary offer (#97).

### Accept an offer

A tap accepts the offer showing in the overlay, such as remembering a corrected word as vocabulary. It acts 0.4 s later, once it can't be the start of a double tap; a second press in that time drops the accept.

Like undo, it works only while the overlay is up: a tap can't accept an offer you've typed past. PopTalk catches no keys here: Esc and Return go to the app (only [hands-free](#hands-free) catches Esc).

### Raw, with Shift

Hold Shift (either one) at any point in a hold, even before ⌥, to insert the recogniser's transcript as is. Vocabulary boosting still applies, but nothing else: no spoken formatting, numbers, cancels, cleanup model, casing fix or term learning, so it's faster too. With a selection, it replaces it rather than being read as an instruction.

- While recording, the overlay's footer says "Raw — no cleanup" as soon as Shift is seen. It is redrawn at once, and the cleaned preview goes.
- Until your third raw dictation, recording shows a "⇧ hold for raw" keycap in its place (`rawHintUses` in UserDefaults; never in degraded mode). "Always show key hints" (Settings → Advanced, off) keeps it past that.
- The outcome says "Raw" and undo works as usual. History records the outcome as "Raw" with no model call.
- Shift is a modifier, so it doesn't cancel.

### Hands-free

Press Space while the key is down, at any point in a hold (even within the first 300 ms) or a tap, then hold, and recording stays on after you let go (#238). The Space is kept from the app.

- **Finish.** The next press of the key, a tap or a hold, finishes at its release: it runs the release path as a hold's release does (Best of, cleanup, format, the outcome and undo). Shift during the first hold or the finishing press works as usual.
- **Cancel.** Esc. While hands-free, it is the one key PopTalk catches and keeps from the app; the recording is dropped and the overlay goes. Other keys and mouse clicks don't cancel, so a stray key doesn't lose a long dictation. A double tap wasn't used to cancel: the finish would have had to wait out the double-tap window first.
- **Overlay.** The recording footer says "Hands-free", with keycaps for the trigger key (tap to finish) and esc (cancel) in place of the ⇧ hint. Tink plays at the lock, unless the recording bubble isn't up yet (it plays then anyway).
- **Time limit.** 10 minutes from the lock (`GestureTiming.handsFreeLimit`), then it finishes and inserts as a tap would. 30 s before, the footer says "Hands-free · stops in 30 s" and Tink plays.
- **Selection.** As with a hold: with text selected (or on a tap, then hold), what you say is an edit of it.
- **Live preview.** Each preview re-transcribes the whole recording, so it runs less often as the recording grows (`LivePreview.interval`: every 0.5 s up to 30 s, then every 1/60 of its length, 2 s at 2 minutes and 10 s at 10), which keeps the work linear. The cleaned preview still runs at pauses, and is dropped when new words come.
- **Memory.** Audio is 16 kHz float, about 3.8 MB a minute: 38 MB at the limit, plus a copy per preview.
- **The event tap.** Keeping a key from the app needs an active event tap, which every key-down then waits on. A second tap does this and is on only while the key is down or hands-free is on, so the rest of the time no keystroke waits on PopTalk.

### Edit the last insert

Tap, then press again and hold, to edit the text PopTalk just inserted. It runs as if that text were selected (live preview included) and is applied in place; undo puts the previous text back, and that text becomes the last insert again, so another tap, then hold edits it anew (#236).

It needs the insert untouched: its field focused with the same text and not a password field, or, in a terminal, nothing typed since. Otherwise the overlay says "Nothing to edit" and nothing is inserted.

### The hotkey, from press to the end of the undo window

```mermaid
stateDiagram-v2
    state "Idle" as Idle
    state "Held, under 300 ms" as Arming
    state "Recording, live preview" as Recording
    state "Working" as Working
    state "Outcome, undo window" as Outcome
    state "Notice" as Notice
    state "Typed-fix offer" as Offer
    state "Hands-free, live preview" as HandsFree

    [*] --> Idle
    Idle --> Arming: right ⌥ down
    Arming --> Idle: released, or another key, cancels
    Arming --> Idle: a lone tap accepts a showing offer 0.4 s later
    Arming --> Idle: a second tap within 0.4 s undoes a showing outcome
    Arming --> Recording: still held at 300 ms (right after a tap, an edit of the last insert)
    Arming --> Notice: right after a tap, still held, nothing to edit
    Arming --> Notice: speech model loading
    Recording --> Idle: another key, cancels
    Recording --> Working: released
    Arming --> HandsFree: Space
    Recording --> HandsFree: Space (released, recording goes on)
    HandsFree --> Working: a press of the key, at its release, or 10 minutes
    HandsFree --> Idle: Esc, cancels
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

## Editing by voice

Select text (or tap, then hold, for the last insert), hold right ⌥ and say what to do with it. The edit model rewrites the selection, and the overlay shows the change.

An edit whose reply PopTalk turns down (the instruction echoed back, the text doubled) leaves the text as it was. The overlay says "No change — say it another way" (#175).

### Saved rewrites

The menu bar's Rewrite Selection lists saved instructions ("Make it more formal", "Turn into bullet points"; edit them in Settings → Rewrites). Picking one runs it on the selection exactly as if you had held right ⌥ over it and said it (#240): the instruction text goes in as the transcript, skipping the microphone and speech recognition, and through the same edit path, so the overlay shows the same diff, a double tap undoes it, history records it (with history on) and Stats count it as a voice edit. It works with the speech model still loading; the edit model has to be ready, as for any edit.

The status menu doesn't take focus, so the selection is read from the app you were in. If that app is no longer in front when the menu closes, PopTalk brings it back first. With nothing selected, the overlay says "Nothing selected". There's no length check of its own: the edit model's reply is capped at 1,024 tokens (about 700 words) and 20 s, and a longer rewrite fails with "Didn't understand the model's reply" or "Model took too long", leaving the text as it was. Instructions are stored in local `UserDefaults` (`rewrites`), never synced. A shortcut per rewrite isn't there yet.

### Fixing a misheard word

Say "change X to Y" ("replace X with Y", "X should be Y") to replace every whole-word X, in any case, and keep the rest as it was (#155). When X is in the text exactly once, Y goes in its place without the model, which could change the word next to X instead (#233); Y keeps X's capitals as for a sound match. A Y that describes the change ("uppercase", "past tense"), "the X" changed to a bare Y ("change the date to Friday"), or a Y that would double the word next to X, still goes to the model. When X is there more than once, the model decides which, and an answer that keeps every X but changes another word is turned down with "Couldn't find which word to change".

Saying the misheard word often gets it heard as the word you meant ("change sync to sync" over "sink"). So when X isn't in the text, or is only there already spelled as Y, PopTalk looks for the run of 1–3 words that sounds like it, without the model (#176). If no run clearly wins, as when the model's answer can't be placed or changes nothing, the text stays as it was and the overlay says "Couldn't find which word to change".

You can also just say the right word: a bare correction goes in place of the run that sounds like it. Spelling the word ("A J A Y") still works too (#50). So does spelling Y ("change cafe to K A F K A" puts in "Kafka"; "all caps" and "capital" work as for a spelled word) when X is in the text (#188). With X in the text once, a Y that says the word and then spells it ("change ginger to Jinja, J I N J A", "change following up to file F I L E"), spells words with "space" between them ("K A I space L E E" puts in "Kai Lee"), or says how to write it goes in without the model (#234): "in caps" uppercases ("B-O-O-X in caps" is "BOOX"), "one word" joins ("change post code to one word"), and "with a capital F" capitalizes the first F only ("one word fair price with a capital F" is "Fairprice"). The spelling wins, cased as you said the word when the two spell the same. It allows for how the recognizer hears spellings: two letters run together ("file Fi L E"), the misheard word said again before its spelling ("change ginger to Ginger, J I N J A" puts in "Jinja"), and "or caps" for "all caps" right after the letters. When the word said and its spelling differ otherwise, or Y has another instruction, the model decides.

"20" and "twenty" sound the same, so in "change X to Y" a number in X counts in either form (`numbersAsWritten`). The same number said twice ("change twenty to 20") switches the one in the text to its other form. Words are only written below 1,000 ("1984" may be a year), and "two", "four" and other numbers that sound like another word stay as said ("change two to two" may want "too"). "Spell out the numbers" goes to the edit model as "write the numbers as words", which it follows more reliably.

Details (`Pipeline.changeBySound`, `Pipeline.bareCorrection`):

| Check | Value |
| --- | --- |
| [`soundSimilarity`](matching-terms.md#similarity) of the run to X | at least 0.75 |
| The spelling itself alike ("mail"/"male") | at least 0.5; 0.6 when X is heard as a word of its own |
| Lead over every other spot | 0.2; 0.1 over a dictionary word when the run has none (a name heard as "motypus", #218) |
| Bare correction: `soundSimilarity` | 0.95, with the same 0.2 lead |
| Bare correction: what counts | one or two words, or "it should be …", over a passage at least 3 words longer, that the edit model answers as a short correction, or as a replacement made mostly of the words you said rather than the text's ("It should be synced.", #185) |

- When no word is found but one comes close, the overlay offers it: "Change “train” to “bus”?". Tap right ⌥ to make the change, or ignore it and nothing changes. The tap works only while the same text is still selected (or the last insert is untouched); undo works as for any edit.
- When other words were close, the overlay names them: "tap to change it, tap again for “buzz” or “truss”". Each tap puts the next one in place of the last, up to three in all. The same goes for a change that was made while the recognizers heard different words ("tap for “buzz” instead"). Only taps of the trigger key count, so nothing you type is caught, and typing hides the overlay. A word offered for the vocabulary waits until there is no next word.
- An edit PopTalk isn't sure about is offered the same way instead of made ("Ask before an unsure edit", Settings → Advanced, on by default). See [asking before an unsure edit](#asking-before-an-unsure-edit).
- Split or joined words count ("any way" for "anyway"), and a word at a sentence start keeps its capital. So does a capitalized name: "change dalvenna to dalvenna" over "run by Dalvena" puts in "Dalvenna", unless Y has capitals of its own ("iPhone") (#220).
- Words split differently count too, even when the letters differ a little: "range toe" or "fern dales" for a one-word name, "vecks macks" for "Vexmax", one heard word for two spoken ones with the sound at the join blurred (b/d/g/v as p/t/k/f). Both sides need 5+ letters (#218).
- Words that only point at X are dropped first: "change the Brackwell to …", "change where it says Lumiform to …" (#218).
- A run never gains a leading "the", "a" or "an" ("the Zorvex" isn't "Zorvex" split differently; "Cal is" can still be "Calvis"), and X already in the text as said is left to the model, even said twice (#218).
- Two sound-alikes in the text ("their … there"), or the word heard already in it as said, count as a tie.
- A bare correction that finds no run: the model's answer is used as before.
- A corrected name or term is offered for your vocabulary; a dictionary word ("whether" for "weather") isn't (#185).
- Sound-alikes spelled far apart are missed ("right"/"write", "Erin"/"Aaron", "site"/"sight").

### The edit path

```mermaid
flowchart TD
    I["Instruction, over a selection or the last insert"] --> Sp{"A spelled word?<br/>A J A Y"}
    Sp -- yes --> SpW["That word goes in"]
    Sp -- no --> CB{"change X to Y,<br/>X not in the text or only spelled as Y?"}
    CB -- yes --> Snd{"A run of 1–3 words sounds like X,<br/>0.2 ahead of every other?"}
    Snd -- yes --> Rep["Replace that run with Y, no model"]
    Snd -- no --> M["Edit model"]
    CB -- no --> M
    M --> Ok{"Reply usable?"}
    Ok -- "echoes the instruction or doubles the text" --> NC["No change — say it another way"]
    Ok -- "a change that can't be placed or changes nothing" --> NF["Couldn't find which word to change"]
    Ok -- yes --> Kind{"What was said?"}
    Kind -- "change X to Y" --> WW["Every whole-word X becomes Y"]
    Kind -- "a bare correction" --> BC["Into the run that sounds like it,<br/>else the model's answer"]
    Kind -- "anything else" --> Ans["The model's answer"]
```

## The overlay

The overlay is the small panel that shows what PopTalk heard, what it inserted or changed, and what you can do next.

### Live preview

While you hold the key, the overlay shows one block of text, the newest words at the bottom (up to 8 lines, the top fading). At each pause, it shows the cleaned-up text so far with the words it changed underlined, then any words heard since. What came before the sentence being spoken turns grey.

For an edit, the instruction sits small on top and the planned change below ("Correct →"): the old words struck through on red next to the new ones on blue.

If you pause before letting go, release inserts that result without running the model again. Details:

- Release hears the whole hold again, which can come out a word or a stop different from the preview's hearing. When you said nothing after the preview's run (no 0.3 s of the rest louder than a pause allows), it still inserts the preview, as heard then (#175).
- The preview hears with the default recognizer (v2 under Best of). A dictation whose Best-of pick chose another recognizer's hearing runs again on it instead. An edit does too, when its pick chose another hearing.
- A raw fallback after a guard rejected the reply (#147) is reused too, since a second run would reject it again. A timeout or failure runs again.
- Settings → General turns the preview off; it uses the GPU at each pause.

### After a dictation

The overlay shows what was inserted, 14 pt and up to 8 lines, with the words the cleanup changed underlined. What was heard is no longer repeated above it (#184). A longer text keeps whole sentences from its start and end, with "···" between.

In a terminal, a dictation with a line break says it has no undo, instead of just leaving out the keycap.

### After an edit

The overlay quotes the instruction as heard and shows the change in place: removed words struck through on red, added words on blue.

- When fewer than half the words are kept (a rewrite), the old text sits small above the new instead, labelled Before and After.
- A fix in a text over 8 lines shows only the sentences it changed.
- An edit that changes nothing ("No change — say it another way", "Couldn't find which word to change", or an error such as a timeout) quotes what was heard, says nothing changed, and shows how to try again: hold over the selection, or tap then hold for the last insert.

### The compact pill

An outcome's full card stays up for a read time, then shrinks into a pill for the rest of the undo window (#205): the icon, the label ("Corrected", "Dictated"), one hint ("⌥⌥ undo", or "tap to add" with a vocabulary offer) and the same countdown bar, about 200 × 46 pt. Undo, accept and typing work the same in both forms.

- The read time is 1.5 s, or 3 s when there's more to read: an edit's diff (old text shown) or the speech models' differing hearings. If that would leave under 1.5 s of pill (a short undo window), the card stays up for the whole window. Errors and notices never shrink.
- The panel's frame shrinks toward its anchor in about 0.3 s with a light spring; the card's text fades out first and the pill's in after. The countdown bar moves with the frame and keeps draining. With Reduce Motion on, the two crossfade instead.

### Position and status icons

The overlay moves above the field you're typing in if it would cover it. Drag it to move it: the position is remembered per display, and right-clicking it resets that display.

A row of small icons shows anything inactive: a model still loading, a missing permission, a context source turned off, history recording on.

## Fix it by typing

Instead of dictating a correction, fix the dictated text in the field. If you replaced words speech recognition misheard with a name or term ("todo list" → Todoist), the overlay offers to add it to your vocabulary, with what was heard as an alias. Tap right ⌥ to add it, or ignore it.

- PopTalk compares your version with what it inserted about 2 s after you stop typing. The offer stays up while you type.
- It diffs the two word by word (`TypedCorrection`). A replaced word that came from the transcript, where your word didn't, counts as misheard.
- PopTalk stops watching when you leave the field, dictate again or undo, or after 3 minutes.
- With history on, your version is recorded with the dictation. Stats count the fix either way.
- Not in terminals or password fields, and only in apps whose text fields PopTalk can read.

## Writing conventions

With Settings → Context → "Learn how I write from my typing" on (off by default), PopTalk learns how you write a few things and writes your dictations the same way: "6pm" or "6 PM", "6m" or "6 meters", "$40" or "$40.00", "5%" or "5 percent", "Dec 9th" or "Dec 9", "ok" or "okay", "alright" or "all right", US or UK spelling, and words you spell differently from PopTalk ("email" where it wrote "e-mail").

- **Rules are data.** Each rule lists its forms, each a regex `match`, a `write` template (`{h}{m?:}{ap|lower}m`) and an example. The built-in rules ship with PopTalk; yours go in `convention-rules.json` next to it (Conventions… → Open Rules File). A rule with a built-in's id replaces it, and `"enabled": false` turns one off. On load each rule is checked: every example matches only its own form, each form's rendering reads back as that form and doesn't change on a second pass, the regex takes under 5 ms on long text and on long runs of one character (where nested quantifiers blow up), and no example matches another rule. A rule that fails is turned off and listed with why; while any rule has a problem, nothing learned for a missing rule is dropped. A form with `"rewriteFrom": false` is counted but never rewritten: the built-in "6m", "6 m", "5g" and "5h" may mean millions, minutes or 5G.
- **Learning.** The hotkey's event tap passes the keys you type (only ones from a keyboard, not keys another app posts) to a run of at most 64 characters, in memory; Return, a click, a shortcut or another app starts a new run. At each word end, on a background queue, the rule forms and word pairs the run ends with are counted, once the field, read back over Accessibility, shows the same words. Fixing a dictation by typing ("6 PM" → "6pm") counts as three uses. Only counts are stored (`conventions.json`, this Mac only, mode 0600) and logged, never text. A form applies once it has 5 uses on 3 different days and 80% of the recent uses (older ones count for less, halving every 90 days). Word pairs come from comparing what you type with what PopTalk wrote lately, held in memory only.
- **Never learned from:** terminals, code editors (unless the editor's profile in Settings → Apps turns on "Learn writing conventions from typing here"), password fields and password managers, private windows, secure input, keyboard layouts that can't type ASCII, PopTalk's own windows, and apps whose profile turns off "Learn and use writing conventions". A website profile that turns it off stops the rewriting there, not the learning (keystrokes don't look up the page).
- **Applying.** Pinned forms always apply; learned ones while learning is on. A last pass over the dictation's text, after cleanup and formatting and before fitting it to the cursor, rewrites matches to your form. It leaves URLs, email addresses, paths, domains and filenames ("github.com", "notes.txt"), amounts ("$6m"), code and your vocabulary terms alone, keeps a capital that starts a sentence, and keeps a sentence's final period when "p.m." becomes "pm". A Shift (raw) dictation isn't rewritten.
- `conventions.json` and `convention-rules.json` are separate from history, sync, stats and learned screen terms: wiping one doesn't touch the others.

## Terminals

In a terminal, ⌘Z isn't a text undo, so undo removes the dictated text with backspaces. It only works if you haven't typed since, and not for dictations containing a line break. Editing the last insert, or undoing an edit, backspaces only from the first character that changes and pastes the rest, so a new final word costs a few keys, not the whole line.

A selection in a terminal is the terminal's highlight, not the shell's, so PopTalk only edits one on the input line (#232): the cursor's row, which the terminal reports over Accessibility, where the selected text appears exactly once. It then moves with ← to the end of the change, backspaces over the changed characters, pastes the new ones and moves back with →; undo and a tap-then-hold edit of the result do the same. Any other selection, such as a highlight left in the scrollback after copying output, is ignored and what you say is dictated at the cursor. PopTalk never presses ⌘C in a terminal to read one. It assumes the cursor is at the end of what you typed, before a right prompt, so a cursor moved back with ← throws the edit off. It needs a terminal that reports the cursor's row, as iTerm2 and Rex do; Ghostty (and apps built on it) doesn't, so a selection there is always ignored. If the line changes before the edit lands, the overlay says "Selection moved" and the result goes to the clipboard.

PopTalk treats these as terminals:

- Ghostty, Terminal, iTerm2, kitty, WezTerm, Alacritty, Warp, Hyper, Tabby and Rex
- apps built on Ghostty's library, such as Herdr
- any app that registers as a shell for Unix executables

To change whether an app counts, add a profile for it in Settings → Apps and set Terminal to On or Off; Automatic shows what PopTalk detects (#152).

## Spoken formatting and numbers

Some spoken commands are applied in code, before the cleanup model sees the text.

| Say | Get | When |
| --- | --- | --- |
| "quote … unquote", "open paren … close paren" | “…”, (…) | Always |
| "new line", "new paragraph" | A line break, a blank line | Always; also a "new line" the recognizer left unpunctuated, where it reads as a command |
| "question mark", "exclamation mark" (or "point"), "period", "full stop" | ? ! . | Where the words around them read as a command (#181, #182) |
| Spoken numbers | Digits: "twenty five percent" → 25%, "three thirty pm" → 3:30 PM | Where unambiguous; zero to nine stay words in prose |

A spoken mark reads as a command at the end of the dictation, beside a pause, or before a capitalized word, and not after "a", "the", "to" and the like. So "lunch, question mark" → "lunch?", but "put a question mark after it" stays. "period" and "full stop" also need a pause before them. When that's unclear the words stay.

## Snippets

A snippet is a trigger phrase and a saved text (#239). When a dictation is only a trigger ("office address", "calendar link"), PopTalk inserts the text as you saved it, line breaks included, and skips everything else: no spoken formatting, cleanup model, format, writing conventions or term learning. The overlay says "Snippet", and undo works as for any insert. Add, edit and delete them in Settings → Vocabulary → Snippets.

- **Matching.** The whole dictation must be the trigger. Case, punctuation, spacing, hyphens and hesitations (um, uh) don't count, so "Um, office address." matches; "my office address is on Main Street" doesn't, and goes through the pipeline as usual. A trigger inside a longer dictation never fires.
- **When.** Right after hesitations are stripped, before anything else, on the transcript the cleanup would get (with Best of, the picked one). The live preview shows the snippet text too.
- **Over a selection** (or on a tap, then hold, over the last insert) the text replaces it, as a dictation would, rather than being read as an instruction.
- **Raw.** With Shift held, nothing is expanded: you get the words as heard.
- **Recognition.** Triggers aren't added to the recognizer's boost list: they are everyday words Parakeet already hears, and boosting them would pull other dictations toward them.
- **Storage.** `snippets.json` next to `vocabulary.json`, on this Mac only (no iCloud sync yet). Snippet text is never logged; with history on, a snippet dictation is recorded like any other, with its inserted text and no model call.

## While the model loads, and the safety net

**While models load.** If the language model isn't ready yet, dictation inserts the raw transcript, and the overlay offers **clean up now** once it is: tap right ⌥. Edits need the model: until it's ready they leave the selection unchanged.

**Safety net.** When the cleanup goes wrong, PopTalk inserts the raw transcript instead. That happens when the cleanup:

- drops content: sentences, quoted or bracketed text, line breaks;
- undoes a spoken self-correction by stopping where you corrected yourself ("Tom, no, make that Mike" coming out as "Tom"). The self-correction then goes in as you said it, not applied;
- runs far longer than what you said;
- copies the screen.

Two fixes go the other way, keeping the cleanup:

- One kind of self-correction is applied in code before the cleanup: a unit corrected to another of its kind keeps its number, so "6 days, no, months" is written "6 months" (#182).
- A word opening the dictation that the cleanup dropped is put back: "So", "And", "But", "Well", "Okay", a short interjection like "Oops," or "By the way,", an opening "Like" said without a pause after it, or an opening "No", "Sorry", "Wait" or "Actually" (#105, #171, #208).

Each check and its order are in [Dictation guards](guards.md), and what they cost and buy in [Guard evidence](guards-evidence.md).

## The pipeline

On release, a dictation goes through these stages. An edit takes [the edit path](#the-edit-path) instead.

```mermaid
flowchart TD
    Ctx["Screen context,<br/>read while the key is held"]
    R["Release"] --> V{"Silence check:<br/>any voice?"}
    V -- no --> No["Nothing inserted"]
    V -- yes --> ASR["Speech recognition:<br/>Best of v2, v3 and Ultra, boosted by terms"]
    Ctx -.-> ASR
    ASR --> Sh{"Shift held?"}
    Sh -- yes --> Raw["Insert as heard"]
    Sh -- no --> Sn{"Only a snippet trigger?"}
    Sn -- yes --> SnI["Insert the snippet text"]
    Sn -- no --> Sel{"Text selected,<br/>or tap-then-hold?"}
    Sel -- yes --> Ed["The edit path"]
    Sel -- no --> Pre["Prepass: hesitations, casing fix,<br/>spoken commands, numbers"]
    Pre --> LLM["Cleanup model"]
    Ctx -.-> LLM
    LLM --> G{"Guards pass?"}
    LLM -- "model loading or too slow" --> Fb["Raw fallback:<br/>the pre-passed transcript"]
    G -- no --> Fb
    G -- yes --> F["Format for the app, if on"]
    Fb --> F
    F --> Cv["Writing conventions, if any"]
    Cv --> Ins["Fit to the cursor, insert,<br/>show the overlay"]
```

### Silence check

A recording with no voice in it ends as an empty transcript does ("Nothing", with "Didn't hear any speech" for a hold of 1 s or more, see [mic problems](#mic-problems)), without the recognizers or the language model, which otherwise make up words from silence (#167).

- [Silero VAD](https://github.com/snakers4/silero-vad) (FluidAudio's `VadManager`, loaded with the speech models) scores each 256 ms of the recording.
- If no chunk reaches 0.7 (`AudioGate.voiceThreshold`), the recording is silent. Silent history clips peaked at 0.24–0.51, speech at 0.99–1.00.
- It adds under 1 ms per second of audio. If the VAD can't load, recordings are transcribed as before.
- Setting: "Skip silent recordings" (Settings → Advanced, on).

### Speech recognition

[Parakeet TDT](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v2), via [FluidAudio](https://github.com/FluidInference/FluidAudio), turns the audio into text. CTC vocabulary boosting from your saved terms and from names visible on screen fixes terms it mishears ([Matching names and terms](matching-terms.md)).

| Speech model | Notes |
| --- | --- |
| Best of v2, v3 and Ultra | The default (#164, #172). Runs all three and keeps the likeliest transcript. |
| Parakeet TDT v2 | What Best of falls back to |
| Parakeet TDT v3, Ultra | Also part of Best of |
| Bark 3.0 Clean, Phonon-2 | |

A single model can be picked in Settings → Models.

**How Best of picks.** Parakeet v2, v3 and Ultra run side by side on each dictation, boosted alike. The base E2B model (LoRA off) scores each distinct transcript as the cleanup prompt's transcript; one that beats v2's by more than 1 nat is cleaned up instead (`Pipeline.pickHypothesis`). Before that, a "U" where another recognizer heard "you" in the same place (Ultra writes it now and then) becomes "you" (`HypPick.spellingYou`).

**Edits.** An edit is usually about a word v2 misheard, and it mishears it again when it's said a second time. So all three recognizers hear an edit too, and the selection decides, with no model (`EditPick`): first a "change X to Y" with X in the text as said, then one whose X sounds like a word there, then one that gives an offer, else v2's. When several fit, the Y most of them heard wins. A word v2 heard spelled out stays as v2 heard it. When most of them heard nothing, the edit does nothing. An edit that still finds no word offers the likeliest change, from what all three heard and the words on screen (`EditOffer`); a tap of the trigger key takes it.

- On history replayed from saved audio it removed about a quarter of the final-text word errors (155 to about 114).
- It costs about 0.1 s at the median, 100 MB of memory and 600 MB of disk.
- v3 and Ultra download in the background after v2 loads; until they're there it runs as v2 alone.
- History records each recognizer's transcript (`candidates`).

**Speech model details.** The outcome shows what was inserted, as with one recognizer. "Show speech model details" (Settings → Advanced) adds a row below it for each place the recognizers heard different words: two words before, each variant with the recognizers that heard it (the picked one first, in blue), and the word after. Those words are dotted in the inserted text (#184).

### Screen context

PopTalk reads what's around the cursor so the model can spell names and terms as they appear on screen. It reads the focused field, nearby text (Accessibility), the window title and the web domain, plus OCR around the field when an app hides its text.

**Never read.** Password fields, password managers and private browser windows.

- Password managers (`CapturePolicy.passwordManagers`): 1Password, Bitwarden, Apple Passwords and Keychain Access, Proton Pass, LastPass, Dashlane, Keeper, RoboForm, NordPass, Enpass, KeePassXC, KeePassX, DataVault, mSecure, Norton Password Manager, PasswordWallet, Secrets.
- Private windows: Chromium browsers and Firefox mark a private window in its title. Safari doesn't, so PopTalk reads the description of Safari's address field, which ends "in a private window" there (English UI).

**Secrets are redacted.** Once read, every piece of screen text (field, nearby text, OCR, window title) goes through `SecretRedactor` where the snapshot is built. Matches become `[redacted]`, and the cursor offset moves to match. So a secret on screen never reaches the prompt, the opt-in history, the boost terms or remembered screen terms.

- Redacted: AWS, Stripe, OpenAI, GitHub, Google and Slack keys; Bearer tokens; JWTs; PEM private keys; `password=`/`secret:`-style pairs; `user:pass@` in URLs; `sig=` signatures; `export` lines whose name says KEY, TOKEN, SECRET or PASSWORD; IBANs with a valid checksum.
- Kept, since the patterns are narrow on purpose: `password: String` in code, commit hashes, UUIDs and plain URLs.

**Turning sources off.** Each source can be turned off in Settings → Context, or per app or website in Settings → Apps. The most specific profile (app and website, then app, then website) turns sources off for that press, and a source off in Context stays off everywhere.

- A source turned off is never read, except the window title. It's always read, because `CapturePolicy.isPrivateWindow` matches on it and OCR uses it to find the window. With its toggle off, it's dropped before the prompt and never logged.
- The page's host is looked up to match a website profile, and reaches the prompt only if the profile allows the web domain.

Opt-in, a screen term that changed a dictation is remembered on this Mac and helps later dictations without the screen: [Learned screen terms](matching-terms.md#learned-screen-terms).

With usage history on, names and terms from your earlier dictations and typed fixes help too. When a dictation has something that sounds close to one, it goes into the prompt's vocabulary list: [Names you've used before](matching-terms.md#names-youve-used-before).

### Language model

A PopTalk fine-tune of Gemma 4 E2B cleans up dictations and runs edits, in-process with [MLX](https://github.com/ml-explore/mlx-swift-lm). MLX is the only provider (#204): PopTalk's prompts, guards and fine-tunes are tuned for Gemma. Other MLX models can be picked in Settings.

| Option | Notes |
| --- | --- |
| E2B fine-tune (default) | A LoRA adapter, `adapters/gemma-4-e2b-poptalk-v10`, applied unfused on the base, for both of PopTalk's jobs. v10 (#219) is v9's data plus edits inside longer passages (a word that isn't in the selection, cutting a phrase, a loose sound-alike), the average of three training runs; it gets more edits right than v9 (77 vs 73 of 83) and ties on dictation. v9 (#216) put LoRA on 22 layers instead of 16 and fixed more dictations than v8. v9 is still bundled as a custom model id (`adapters/gemma-4-e2b-poptalk-v9`); v8 (#186) and v7 are no longer bundled, and a saved one falls back to v10 |
| Base Gemma 4 E4B | With prompts tuned for it |
| A custom model id | A local LoRA adapter folder (as `training/` makes), applied on its base at load |

For E2B fine-tunes, words that match a term on screen or in your vocabulary up to case are first given its spelling ("meal prep" → "Meal Prep"): the [casing fix](matching-terms.md#casing-fix-before-cleanup).

### Cleanup level

How much the cleanup changes (#96). Set in Settings → Models and per app or website in Settings → Apps, resolved with the context sources at each press. Edits ignore the level.

| Level | Does |
| --- | --- |
| Verbatim | Keeps word fillers and self-corrections as said |
| Clean (default) | Removes them |
| Polished | Also fixes grammar and homophones |

Um and uh go at every level.

**Today every model gets the Clean prompt**, byte for byte as before, and both pickers are greyed out. A level other than Clean adds one `<style cleanup="verbatim"/>` (or `"polished"`) line before `<transcript>`, only for a model trained on it (`ModelSettings.levelModels`, empty for now).

- History records the resolved level with each request, and the timing log names it.
- `PoptalkDatagen render` takes an item's `cleanup`, and bench cases can carry one. `PoptalkBench --levels` sends it to a candidate model that isn't marked yet.

### Asking before an unsure edit

Before a spoken edit changes the selection, `EditCheck` works out how sure it is that this is the change you asked for. An unsure one leaves the text as it was and shows the change for a tap of right ⌥, like a nearest word. Typing hides the offer.

- **How sure.** The base model is asked twice, in questions whose answers lean opposite ways, whether this is surely the change that was asked for. Its answer counts as much as how many recognizers heard the new words, and how many words changed. Nothing is trained: the ranks and the limit come from invented edits, and the limit held back 5% of the right ones.
- **Left alone.** Requests for another wording of the whole text ("make it more formal"), rewrites picked from the menu, and every edit when the model doesn't answer.
- **Cost.** About 0.1 s per edit checked.
- **Counts.** With usage history on, each edit's trace has how sure it was (`editCheck`). `scripts/edit-check-counts.zsh` counts the changes made, held back, accepted and ignored, without any text.

### Skip-cleanup gate (experimental)

Off by default. A dictation goes in as heard, without the model, only if it has no filler or correction cue, no spoken command, starts capitalized, ends with `.`, `!` or `?`, has at most 40 words, and the sound-alike shortlist finds no near-miss term in it (`Pipeline.skipsLLM`). Setting: "Skip cleanup for clean dictations" (Settings → Advanced).

## Format for the app

With "Format for the app" on (Settings → Models, off by default), a dictation is laid out for the app it goes into. It runs after cleanup and its guards, before the insert is fitted to the cursor. Edits, raw (Shift) dictations and the "clean up now" offer aren't formatted.

Each app gets a style: its profile's (Settings → Apps → Format), else the automatic one (#170):

| Style | Automatic for | Shipped style calls the model |
| --- | --- | --- |
| Prompt | Terminals and the Claude app | For dictations over 25 words |
| Chat | Slack, Messages, WhatsApp, Discord, Telegram, Signal, Beeper | Never: code rules only |
| Email | Mail, Outlook, Gmail, Outlook on the web | For dictations over 25 words |
| None | Everything else | |

### Styles are prompts

Chat, Email and Prompt are built in, each with a default prompt that holds its rules and two or three worked examples. Settings → Models → Edit Styles… edits a prompt (Reset to Default puts the shipped one back) or adds a style with its own name and prompt, which any app profile can then pick. A new or edited style needs no training: the format fine-tune is trained to follow any style prompt.

Styles are stored in this Mac's UserDefaults (`formatStyles`): only edited and added ones, so a new default reaches a style you never changed.

### What a style may change

Casing, punctuation, line breaks, blank lines, list markers, and how a number, date or time is written ("December" or "Dec", "six" or "6", "third" or "3rd", "Tuesday" or "Tue", "7 pm" or "7pm", "5 percent" or "5%"). That is all "tone" covers: never word choice. Fixed rules before every style's prompt say so, and a code check enforces it (`Pipeline.formatKeepsWords`):

- The reply must have the input's words in order. Different spellings of one number, ordinal, month, weekday, time, percentage or dollar amount count as the same word.
- Whole hours and dollars may gain zeros ("6 pm" or "6:00 pm", "$5" or "$5.00").
- A day after a month may drop its ordinal mark ("February 28th" or "Feb 28"); "came 3rd" still isn't "came 3".
- "second" after a tens word is part of the ordinal ("22nd" or "twenty-second"); "a second" and "a thirty second clip" stay a duration (#191).
- It must keep every line break and list the input had (Chat may add none). A list may drop the "and" or "or" before its last item.
- A reply that fails, or a call that times out, inserts the cleanup output unformatted.

### When the format model runs

The format model is picked in Settings → Advanced → Format model:

| Format model | Notes |
| --- | --- |
| The format fine-tune (default) | [Below](#the-format-fine-tune) |
| The cleanup model with its LoRA layers off | Base E2B for the default fine-tune |
| Base Gemma 4 E4B | Loads only with formatting on, about 3 GB more |

- Shipped Email and Prompt call it for dictations over 25 words; shorter ones have nothing to lay out.
- Shipped Chat never does. Its code rules lowercase the first word (not "I", a name, an acronym or a vocabulary or screen term) and drop one final period.
- A dictation right after one whose final period was dropped puts it back, and starts with a capital: "running late", then "see you at noon", gives "running late. See you at noon" (`LastInsert.period`). The cursor must be right after the first one; in an app that doesn't tell PopTalk the cursor, or tells it wrong (Beeper, always at the start), the second must start within 20 s with no key pressed in between.
- An edited or added style calls the model on every dictation, since its prompt may change a number or a capital in one line. An edited Chat then follows its prompt, and its code rules are the fallback.
- A raw fallback, a Verbatim dictation and a skipped cleanup get no format call: Chat's code rules, or nothing.

**Preview, history, logs.** The live preview includes the format step, so release reuses it. History (opt-in) records the style, the format call and whether the check passed. The timing log has the style id, the format time and the check result, no text.

### The format fine-tune

`adapters/gemma-4-e2b-poptalk-format2` is a LoRA adapter for base E2B, trained to lay out a cleaned-up dictation in whatever style prompt it is given (`ModelSettings.formatFineTune`).

**Training.** Its rows come from the Claude teacher (`training/make_data_format.zsh`). Claude writes styles (invented ones, edited built-ins and the shipped three) with dictations for them, and answers each through the app's own `Pipeline.format`. Only replies that pass the word check and the style's checks are kept. format2 (#193) adds styles that state a lowercase start and ordinal words that stay words, and drops rows that break either (6,118 rows). It has v9's and v10's shape (rank 16, the last 22 layers, the same 7 projections, `training/lora-format2-l22.yaml`), so it fits their layers exactly. The app bundles format2 only; format1 (16 layers, v7's and v8's shape) is no longer bundled, and a saved format1 setting reads as format2.

**How it runs.** Never fused, and not a second model. For each format call, `MLXProvider.formatComplete(adapter:)` points the cleanup fine-tune's LoRA layers at the format adapter's weights (`update(parameters:)`, no module replaced) and back after, inside the call's exclusive hold on the model, so cleanup never sees them.

- Both adapters stay resident: about 68 MB more, with formatting on.
- The swap itself takes no measurable time. Cleanup output after a format call is byte for byte what it was (`PoptalkBench --format-swap-check`).
- With a cleanup model whose base or LoRA shape differs, the format call runs that model with LoRA off instead, and logs why.
- A plain base E2B cleanup model gets the format adapter's layers added for the call and removed after.

**Scores.**

| Bench | Format fine-tune | Base E4B | Base E2B |
| --- | --- | --- | --- |
| `bench/format-cases.jsonl` (3 runs), Email | 14/18 | 12/18 | 9/18 |
| `bench/format-cases.jsonl` (3 runs), Prompt | 10/12 | 8/12 | 7/12 |
| `bench/format-heldout.jsonl`, all | 74/93 | 55/93 | 31/93 |

The held-out set is 93 Claude-written cases in styles the training never saw (`training/format_data.py` holds them out). The fine-tune's 74/93 there is Chat 8/9, Email 14/15, Prompt 13/15 and own styles 39/54. Its known weak spot: a non-Chat style that asks for a lowercase start, which the training data had too few of.

**Speed.** For 26–50-word dictations, p50 is about 0.6 s (base E2B 0.48 s, base E4B 0.71 s; measured before the in-place swap, which took about 50 ms off each call). Per token it runs at the speed of the cleanup fine-tune.

- **The LoRA's cost per token (#192).** An unfused LoRA added about 4 ms a token on E2B: 7.6–7.9 ms with LoRA off, 11.4–11.9 ms with v7's or the format adapter. Nearly all of it was one kernel: for a single token, `x @ lora_a` has 16 output columns, and MLX ran it as a long serial sum over the input, about 85 µs for each of the 16 down projections (12288 inputs).
- **Split-K.** `FastQLoRALinear` (`FastLoRA.swift`) splits that sum into 16 partial products and adds them at the end, on one-token steps only (prefill is unchanged). v7 now runs at about 8.8 ms a token. A long format call (`PoptalkBench --format-swap-check`) went from 0.91 s to 0.69 s, and on the history replay the format call's p50 went from 504 to 403 ms (p90 828 → 665 ms).
- **Same replies.** The F32 sums are added in another order, so a near-tie could pick another token. In practice the bench outputs were identical in all 1,986 runs, and the replay counts didn't change.
- **Not the fix.** Compiling the LoRA branch per layer gained nothing measurable.
- **Adapted projections.** v7 adapts 80 projections, not 112: E2B's last 16 layers have no k/v projections of their own.

**Benching.** `PoptalkBench --format-cases bench/format-cases.jsonl` runs the step alone on invented cases (a case can carry an edited or added style's prompt), scored by `FormatCase.score`, with the app's default format model. `--format-model base-e2b` or `base-e4b` runs it on a base, `--format-adapter DIR` on another adapter. `scripts/replay.zsh --format on` replays history with the format fine-tune, `--format base` or `e4b` with a base.

## Spoken instructions

Some words of a dictation are about the text instead of part of it: "colon" and "slash" said for the symbol, "put that in quotes", "all caps", a word spelled out, "new line". The same words can also be ordinary text ("we slash prices", "colon cancer"). A separate model pass decides which, after the [prepass](guards.md#prepass) and before cleanup reads the dictation (`Sources/PoptalkCore/SpokenInstructions.swift`).

- **The model.** `adapters/gemma-4-e2b-poptalk-instructions`, a LoRA adapter for base E2B, swapped in on the cleanup model for the call as the format fine-tune is (`ModelSettings.instructionFineTune`). With a cleanup model it doesn't fit (E4B), the pass is skipped.
- **The reply** is a list of edits, one per line (`docs slash api => docs/api`), or NONE. Code puts them in, so the model can't touch words it doesn't name.
- **The check.** An edit goes in only if it has the form of an instruction carried out (`Pipeline.showsInstruction`): no new words, and a mark, line break, joined words, capitals or a spelled word to show for it. It must also use up the words that asked for it, so "data base" isn't joined unless "one word" was said. That looks at form only, with no list of command words. A reply that isn't edits of what was said is dropped whole. Straight quotes it adds become curly ones, as elsewhere.
- **When it fails** or runs out of time (1 s plus 20 ms a word), the text goes on as said.
- **Self-corrections** ("no, Tuesday") are left to the cleanup model.
- **Edits.** With a selection, the pass runs only on the text of "replace this with …" and on the Y of "change X to Y", unless Y is spelled letter by letter: the edit writes that itself, with X's casing.
- **Training.** Rows, inputs and targets, come from the Claude teacher, checked by a second blind pass (`training/meta_data.py`, `training/lora-meta2.yaml`). `training/meta_pass.py` scores it on `training/meta_heldout.jsonl`; `training/meta_replay.py` counts what it changes on local history, printing masked shapes only.
- **Benching.** `PoptalkBench --instructions off` skips the pass, `--instructions DIR` runs another adapter.

## Edit steps

An edit can say which of several words it means ("change the third red to blue", "drop the last very", "all but the first"), in any wording. The edit model counts badly, so a separate pass reads the text and what was said and replies with steps, and code finds the places (`Sources/PoptalkCore/EditSteps.swift`).

- **The model.** `adapters/gemma-4-e2b-poptalk-steps`, a LoRA adapter for base E2B, swapped in on the cleanup model like the spoken-instruction one (`ModelSettings.stepsFineTune`). With a cleanup model it doesn't fit (E4B), the pass is skipped.
- **The reply** is one step per line, `change | 3 | red | blue` or `remove | -1 | very`, or NONE. Which is a number from the start or the end, a list, `not 1`, `all`, or `?` when it wasn't said. `all` of a word that is there once counts as `?`.
- **When it's used.** Only when a step says which one, or there are two or more steps. Everything else goes on as if the pass hadn't run, about 0.2 s later. It isn't asked when no word that was said is in the text twice and the words said come from one place in the text, nor for "replace this with …", or for a "change X to Y" with X in the text once and a Y that is short or spelled out.
- **Training.** Texts, edits and steps come from the Claude teacher; a second, blind pass does each edit by hand, and rows that differ are dropped (`training/ops_data.py`, `training/lora-ops1.yaml`). `training/edit_ops.py` scores it.
- **Benching.** `PoptalkBench --steps off` skips the pass, `--steps DIR` runs another adapter.

## Speed

On an M-series Mac, the time from releasing the key to inserted text is usually under a second.

- The fixed start of each prompt (instructions, screen context) is cached between requests, which cuts prompt processing time.
- With MLX, once the screen is read during the hold, a dictation's prompt is prefilled up to the transcript and cached (#139), so release only processes the transcript.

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

## History

Usage history is opt-in (Settings → Sync). Besides each request, its reply and outcome, it records:

- **Re-dictation:** a dictation into the same field within 30 s of the insert, or 120 s after it was deleted or undone, that is at least 0.6 similar to the last raw transcript is recorded as saying it again (`Redictation`).
- **Names you've used before** (#206): the history also feeds a lexicon of names and jargon, held in memory only and rebuilt from the files at launch. [Matching names and terms](matching-terms.md#names-youve-used-before) has the details. Turning history off or wiping it empties the lexicon.
- **Kept replays** (#210): `scripts/replay.zsh --keep` keeps a replay's inputs and outputs in the history folder (`replays/`, the last 3 runs), so a wipe deletes them too. `scripts/replay-diff.zsh` counts what changed between two of its configs.
- **Trace** (#182): each request's history line lists the stages and rules it reached (`Pipeline.rules`), whether each changed or decided anything, and seconds for the timed ones. Names and numbers only, no text. [Dictation guards](guards.md#names-and-trace) has the names.

**Protection** (#201): PopTalk doesn't encrypt the history itself; macOS does. FileVault protects the files on this Mac against a stolen disk. Sync (#76) writes plain JSON-lines files to iCloud Drive, end-to-end encrypted only with Advanced Data Protection on; without it, Apple holds the keys. Neither stops other apps running as you from reading the local history files.

## Stats

Settings → Stats (#202) shows counts kept per local calendar day in `stats.json` (Application Support, mode 0600, never synced): integers per day, and per saved term its uses, last use and whether it came from an offer. No dictated text, screen text or learned-term text. Totals are sums over the days.

- **Dictation:** an applied insert with nothing selected. Words are `SpeechMetrics.words` of what was inserted.
- **Fixed:** a dictation hit by at least one signal, counted once: PopTalk's undo, a voice correction of it (same field, within 180 s), saying it again (`Redictation`), or a typed fix (`TypedCorrection`). Each signal counts once per dictation, on the dictation's day. These run with history off too; only the history lines need it on.
- **Words changed:** for a typed fix or voice correction, each run of changed words counts its longer side (`TypedCorrection.wordsChanged`).
- **Saved-term uses:** a saved term the inserted text spells (whole word, case-sensitive) more often than the raw transcript. An undo, or a typed or voice fix that removes the term, takes the use back.
- **Offers:** shown and accepted on all three paths (outcome, typed fix, redictation). Accepting a typed-fix offer now writes a `vocabularyAccepted` history line with the term.
- **Learned from the screen:** terms `learn()` added, and writes of terms already on the list; an undo or typed fix takes them back. The terms themselves stay in memory.
- **Seeding:** on first launch with Stats, `UsageStats.seed` replays this Mac's history (its local file and its own synced file) through the same updates, from its first request. History doesn't record learned terms or offers shown after a typed fix. A reset never re-seeds.
- Per-term uses show in the Vocabulary tab. The Stats tab shows totals only.

## Memory

With the default model, PopTalk uses about 1.6 GB of memory (about 3 GB with Gemma 4 E4B).

- PopTalk keeps a text-only copy of the Gemma model (without its vision and audio weights) and reads Gemma's per-layer embeddings from that file on disk rather than holding them in memory.

## Settings

Every setting, with its default and range, is in [Settings](settings.md).
