# Stats screen (#202): proposal

Status: built in #202, with the owner's decisions on the issue: counts per day rather than running totals (lifetime figures are sums), per-term uses in the Vocabulary tab only, no menu-bar line, no off switch, and a usage-history chart.

## Summary

Add a **Stats** tab to Settings, fed by a small counter file that PopTalk keeps whether or not the opt-in history is on. It holds counts and dates only, never text. The headline accuracy figure is **kept as dictated**: the share of dictations that drew no undo, voice correction, redictation or typed fix while PopTalk was still watching. Under it sits **words changed afterwards per 100 words dictated**. Lifetime counters start from a "since" date. Reset zeroes them and touches nothing else. v1 is this Mac only.

From this Mac's history (20 Nov to 9 Dec 2026, 1,059 requests), the screen would show today:

| Stat | Value |
|---|---|
| Words dictated | 8,716 in 938 dictations |
| Kept as dictated | 80.0 % (750 of 938) |
| Words changed afterwards | 4.3 per 100 words (374 words: 76 typed, 298 by voice) |
| Undone / fixed by voice / said again / fixed by typing | 93 / 73 / 54 / 11 dictations (188 distinct) |
| Voice edits | 105 (100 of them corrected a fresh PopTalk insert) |
| Saved terms used | 11 of 18, 21 times; 14 of those 21 dictations kept |
| Vocabulary offers | 1 accepted of 25 shown; the accepted term hasn't come up since |
| Learned from the screen | 1 term on the list, not reused yet |

187 of the 188 fixes came within 3 minutes. Undone or redictated takes held 687 words, which the kept rate counts and the words-changed figure leaves out.

## Recommended stats and exact definitions

A **dictation** is a request whose outcome inserted text (`.insert`, pasted) with no selection. Tap-then-hold edits, the raw-cleanup offer and selection edits are not dictations.

### Dictation

1. **Words dictated**: the sum of `SpeechMetrics.words(text)` over dictations, where `text` is the inserted text. "In N dictations" goes next to it.
2. **Kept as dictated** (the accuracy headline): `1 − fixed / dictations`. A dictation is *fixed* when at least one of these hit it, counted once however many did:
   - **undo**: PopTalk's undo (right-⌥ double tap, `undo(_:)`);
   - **voice correction**: a voice edit of its text in the same field within 180 s (`LastInsert.corrected`);
   - **redictation**: said again within 30 s, or 120 s after it was deleted (`LastInsert.redictated`);
   - **typed fix**: a typed change found by `TypingWatch` / `TypedCorrection`.

   No extra "within N minutes" cutoff is needed. Each signal has its own window already, and the history shows nearly every fix lands within 3 minutes.
3. **Words changed afterwards, per 100 words dictated**: `100 × (typed + voice) / words dictated`.
   - typed: for each typed fix, the sum over `TypedCorrection.changes` of `max(old.count, new.count)`.
   - voice: for each voice correction, the same over a word diff of the selection against its replacement.
   - Undone and redictated takes are left out: kept-as-dictated already counts them, and they mix real errors with the user changing their mind.

   This is not a word error rate. Label it as written and don't print "95.7 % word accuracy".

### Corrections

4. **Undone**, **fixed by voice**, **said again**, **fixed by typing**: the number of dictations each signal hit. One take can show in two rows (undone, then said again), so the rows add up to more than the "fixed" total.
5. **Voice edits**: requests with a selection that were applied, plus tap-then-hold edits. The sub-line gives how many were voice corrections of a fresh PopTalk insert, which separates fixing PopTalk from editing your own text.

### Vocabulary and learning

6. **Saved terms used**: how many saved terms PopTalk wrote at least once, out of how many are saved, and the total number of times. A term is *written* when the inserted text spells it (whole word, case-sensitive, as in `Pipeline.count`) more often than the recognizer's raw transcript did. Boosts, aliases, casing fixes and the cleanup all count. A use is taken back if the same dictation is undone or the term is typed over (`TypedCorrection.reverted`, `LastInsert.unlearned`), as #130 already does for learned terms.
7. **Per-term usage** (in the Vocabulary tab, not the Stats tab): uses and last used, next to each saved term. Stats shows only the top 5 by uses.
8. **Vocabulary offers**: accepted out of shown, across all three offer paths (outcome overlay, typed-fix offer, redictation offer). **Paid off**: how many accepted terms were then written at least once and not taken back. This answers "words successfully learned" for offers.
9. **Learned from the screen**: terms added to `LearnedTerms` (new entries), and **reused**: writes of a term that was already on the learned list before that dictation and weren't taken back. This answers "words successfully learned automatically" for screen terms. The current list size comes from `LearnedTerms.terms().count`.

### Left out

Words per minute, time saved and latency are left out (no recording length is counted, and none was asked for). Per-app breakdowns are also left out. Each is cheap to add later as a counter.

## What each figure can't see

Put a short version in the tab footer.

- **Fixes PopTalk wasn't watching for.** A fix made after the next dictation, in another field or app, or after an edit elsewhere in the field breaks `InsertAnchors`. ⌘Z pressed by hand instead of PopTalk's undo is also missed. So are terminals and secure fields, where `TypingWatch` doesn't run. All of these make the kept rate read **high**.
- **Changes that weren't errors.** Undoing to rephrase, or saying it again differently, counts as a fix. The kept rate reads **low** for these. The words-changed figure leaves undos out for this reason.
- **Voice corrections that select the whole take.** The word diff counts only what changed, but rewording the whole thing still counts every word.
- **Term uses** compare the inserted text with the raw transcript. A term the recognizer already heard right doesn't count as a use. That's intended: it counts what PopTalk added.

## Data sources

| Stat | Without history (new counters) | History (opt-in) |
|---|---|---|
| Words, dictations, voice edits | counter at apply | `request.text`, `selection` |
| Undo / voice / redictation / typed | counters at each signal | `HistoryEvent` kinds |
| Words changed | counters from `TypedCorrection.changes` and the voice diff | `typedCorrection.text`, correction `by` request |
| Saved-term uses | counter and per-term file | `rawTranscript` vs `text`, saved terms |
| Offers shown/accepted | counters | `vocabularyOffer`, `vocabularyAccepted/Declined` (overlay path only) |
| Learned / reused | counters at `learn()` | not recorded |

The stats must not depend on history. History is opt-in and can be wiped, and the owner asked for lifetime figures.

### Gaps in today's code that the build must fix

1. **Corrections and redictations are only detected with history on.** `process()` sets `focused = history.isEnabled && cleanup == nil ? … : nil`, and `LastInsert.requestID` is nil without history, while both `corrected` and `redictated` guard on it. Fix: always give `LastInsert` its request id and always run detection; only the `history.append` stays behind `isEnabled`. The undo and typed-fix paths do the same, since `id` is nil without history.
2. **Accepting a typed-fix offer writes no event.** `watchTyping`'s `offer:` → `showTypedOffer` adds the term but appends nothing (`showOutcome`'s overlay offers do). Add a `vocabularyAccepted` event and the counter. Without this, the history understates accepted offers, and seeding (below) will too.
3. **The trace has no boost stage.** `applyBoosts`, `boostFilter` and `splitFused` are listed in `Pipeline.rules` but never `mark`ed. Term use therefore comes from comparing the inserted text with the raw transcript, not from the trace. `recaseTerms` is traced but fired 0 times in the 69 traced dictations so far.

## New counters

One small Codable struct in PoptalkCore (`UsageStats`) with pure update functions that the app calls at the existing hook points. It is stored as `stats.json` next to `vocabulary.json` (Application Support, not synced, mode 0600).

```text
since: Date
dictations, words, voiceEdits, voiceEditsCorrecting: Int
fixed, undos, voiceCorrections, redictations, typedFixes: Int
wordsChangedTyped, wordsChangedVoice: Int
termUses, termUsesKept: Int
offersShown, offersAccepted, offersPaidOff: Int
learnedAdded, learnedReused: Int
```

To count each dictation once in `fixed`, `LastInsert` and `undone` carry a `fixed: Bool`. Only the first signal increments `fixed`.

Per-term usage goes in `term-usage.json`: `{ lowercased saved term: { uses, lastUsed, fromOffer } }`. It is keyed only by **saved** vocabulary, which vocabulary.json already stores as text, so no new kind of text is persisted. An entry goes when its term is deleted. `fromOffer` is set when a term is added by accepting an offer, which drives `offersPaidOff`.

Learned screen terms are **never** keyed in the stats. They get counts only, so screen text doesn't outlive `LearnedTerms`' 30-day pruning. `learnedReused` comes from `learn()` itself: a term in `fromBoost + fromCasing` that was already on the list before `record`.

**Seeding:** on the first launch with stats, if this Mac's `history.jsonl` has requests, compute the counters from it once, counts only, and set `since` to the first request's date. Without seeding, the 19 days already recorded would be lost. Seeding misses learned terms and typed-offer accepts (not in history). The same pure function serves as the unit-test oracle for the live counters.

## Where it lives

- **A ninth Settings tab, "Stats"** (`chart.bar`), between Vocabulary and Sync. It is a read-only screen with one button, so a tab suits it better than a sheet. The window is 560 pt wide and fits 8 toolbar tabs from 510 pt (#168), so a ninth needs about 570–575 pt. Check the toolbar at the new width.
- **A menu-bar line** under the status summary: `8,716 words · 80% kept` (disabled style, click opens the Stats tab). It costs one menu item. Drop it if the menu should stay short.

### Mockup

```text
┌─ Stats ────────────────────────────────────────────────────────────┐
│  Since 20 Nov 2026                                  [Reset Stats…] │
│                                                                    │
│  Dictation                                                         │
│    Words dictated              8,716     in 938 dictations         │
│    Kept as dictated              80%     750 of 938                │
│    Words changed afterwards      4.3     per 100 words             │
│                                                                    │
│  Corrections                                                       │
│    Undone                         93                               │
│    Fixed by voice                 73                               │
│    Said again                     54                               │
│    Fixed by typing                11                               │
│    Voice edits                   105     100 fixing a dictation    │
│                                                                    │
│  Vocabulary                                                        │
│    Saved terms used          11 of 18    21 times                  │
│      Term A 6 · Term B 4 · Term C 2 · Term D 2 · Term E 1          │
│    Offers accepted            1 of 25    0 used since              │
│    Learned from the screen         1     0 reused                  │
│                                                                    │
│  Counts only, kept on this Mac; no text. PopTalk sees fixes made   │
│  soon after a dictation in the same field: later fixes, ⌘Z by hand │
│  and terminals aren't counted.                                     │
└────────────────────────────────────────────────────────────────────┘
```

Term names are placeholders here. The real tab shows the user's saved terms, as the Vocabulary tab already does.

## Reset

- **Reset Stats…** asks for confirmation, then zeroes every counter and every `uses` in `term-usage.json`, and sets `since` to now. `lastUsed` and `fromOffer` stay, so the Vocabulary tab can still show which terms are stale.
- Reset doesn't touch history, vocabulary or learned terms. Wiping history doesn't reset stats, and turning history off doesn't stop them.
- There is no re-seed after a reset: a reset means starting from zero.

## Sync

- **v1: this Mac only**, labelled "on this Mac". Counters are cheap to keep correct locally, and summing across Macs brings in reset and tombstone semantics.
- **Later, if wanted:** one `stats-<deviceID>.json` per Mac in the iCloud PopTalk folder, written only by its Mac (the history and vocabulary pattern, reusing `HistoryStore.syncedFiles`), summed for display, with a "This Mac / All Macs" picker. A reset of all Macs leaves a `reset-<ms>` tombstone like the history wipe. It would follow the vocabulary sync toggle, or get its own. About half a day more.

## Privacy

- `stats.json` holds integers and one date. `term-usage.json` holds saved-term keys, which the user typed or accepted and which vocabulary.json already stores, plus counts and dates.
- No transcripts, screen text or learned-term text are written outside `HistoryStore` and `LearnedTerms`, as `CLAUDE.md` requires.
- Logging: at most a `Timing.log` count line, no text.

## Build size

About one branch, roughly 450 lines including tests:

- PoptalkCore: `UsageStats` struct and store with update functions, the per-term usage store, and seeding from history records. About 200 lines, plus about 150 lines of tests (each signal increments once, fix dedup, word-diff counts, take-backs, seed matches live counting, reset).
- App: the hooks in `process`, `apply`, `undo`, `watchTyping`, `learn` and `showOutcome`/`resolveOffer`, plus un-gating correction and redictation detection and the typed-offer event. About 60 lines.
- Settings: the Stats tab, the reset dialog, the "Used" column in Vocabulary, and the menu line. About 150 lines.
- README and how-it-works: a short paragraph each.

There is no model, prompt or pipeline-guard change, so no bench or replay.

## Open questions for the owner

1. **Headline:** is "kept as dictated" the accuracy figure you want, or would you rather lead with words changed per 100?
2. **Seed from history:** start the lifetime counters from your history (since 20 Nov), or from zero at install?
3. **Sync:** is this Mac only fine for v1?
4. **Reset scope:** should reset also clear per-term `lastUsed`, or only the counts (as proposed)?
5. **Menu-bar line:** wanted, or Settings only?
6. **Off switch:** should stats have a toggle, or always be on (counts only, local)?
7. **Voice edits:** count edits of your own text (5 of 105 so far) in the corrections section, or keep them only as a separate line, as proposed?
