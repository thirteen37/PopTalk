# Matching names and terms

Speech recognition often mishears names and jargon. Several steps match what was heard against terms PopTalk knows (your vocabulary, terms on screen, terms it learned) and write the term's spelling. They run in the order below. The rest of the pipeline is in [How PopTalk works](how-it-works.md#the-pipeline).

```mermaid
flowchart TD
    T["Terms: saved vocabulary, learned screen terms,<br/>up to 60 screen terms, each with aliases"]
    A["Audio"] --> P["Parakeet TDT transcribes,<br/>without the terms"]
    P --> B["Boosting (FluidAudio):<br/>Parakeet CTC 110M proposes term replacements"]
    T --> B
    B --> R["PopTalk re-applies the boosts<br/>onto the transcript, then respaces fused phrases"]
    R --> C["Casing fix<br/>(E2B fine-tunes, on)"]
    T --> C
    C --> S["Sound-alike terms<br/>(experimental, off): the model says yes or no"]
    T --> S
    S --> M["Cleanup model, with the terms in its prompt"]
```

## Which terms

Terms come from three places, in this order:

| Source | What | Code |
| --- | --- | --- |
| Saved vocabulary | Your terms in Settings → Vocabulary, with their "heard as" forms | |
| Learned screen terms | Opt-in; [below](#learned-screen-terms) | `LearnedTerms` |
| Screen terms | Up to 60, from the screen context the model sees | `Pipeline.boostTerms`, `TermExtractor` |

- **Screen terms** are proper nouns and capitalized phrases, camelCase, ALLCAPS, and identifiers with digits, `_` or `-`. They're ranked by closeness to the cursor, presence in the window title, and frequency.
- **Single dictionary words** among the screen and learned terms ("Install", "Setup") are neither boosted nor recased (#130, `Pipeline.recaseCandidates`).

### Aliases

Each term also gets aliases for how it's likely heard (`Pipeline.boostAliases`). A saved term's "heard as" forms are aliases too.

| Rule | Example |
| --- | --- |
| camelCase split | "FluidAudio" → "fluid audio" |
| `-` `_` `.` as spaces, digits spelled out, lowercased | "gpt-4o" → "gpt four o" |
| A phrase's fused form | "Q3 OKRs" → "q3okrs" |

## Boosting, during recognition

FluidAudio rescores the audio to find terms the recognizer missed.

Parakeet TDT transcribes first, with no knowledge of the terms. FluidAudio's `VocabularyBoostingSession` then runs a second, small CTC model (Parakeet CTC 110M) over the same audio. It finds spans that look like a term or alias, scores how well the audio fits the term, and proposes replacements.

| Threshold | Value | Meaning | Code |
| --- | --- | --- | --- |
| `minSimilarity` | 0.7 | How close the heard span must be to the term before it's considered | `Pipeline.boostMinSimilarity` |
| `cbw` | 1 | The context-biasing weight: the extra credit a term gets when the audio is rescored | `Pipeline.boostCbw` |

Both were tuned on the real-voice and synthetic speech benches (#99). On real voice, cbw 1 roughly triples the words boosting fixes without breaking more; from 1.5 up it replaces correctly heard words. A `minSimilarity` below 0.7 broke words on real voice.

## Re-applying the boosts

PopTalk applies FluidAudio's proposals to the transcript itself, more carefully than FluidAudio's own rewrite.

It keeps only the replacements FluidAudio marks as replace and applies them to the original transcript (`Pipeline.applyBoosts`). FluidAudio's own rewrite over-applied (#70): it swapped "Pop Talk build" and "3.30pm" for "PopTalk".

- Each term goes only onto the run of words in its span most like the term or an alias, if that reaches the same `minSimilarity` and adds no digits the term lacks. The span's other words stay.
- The run may take in a neighbouring word that completes the term. The rescorer can propose "fluid" alone for FluidAudio, which would leave "FluidAudio audio".
- A term made only of dictionary words, saved ones included, never replaces correctly spelled words that spell something else ("installed" → "Install", "the requests" → "Pull Requests", #132). It can still repair a misheard span or take a "heard as" form.
- Then `splitFused` respaces phrase terms heard as one word ("Q3OKRs" → "Q3 OKRs").

## Casing fix, before cleanup

Words that equal a term up to case and spacing get its spelling: "meal prep" → "Meal Prep", "fluid audio" → "FluidAudio" (`Pipeline.recaseTerms`). It runs for E2B fine-tunes only; E4B fixes terms itself and did worse when they were pre-fixed.

It holds back:

- On whole words only.
- A term under 5 characters joins only pieces of 3+ characters or single letters ("d b t" → "DBT", not "an a" → "Ana").
- Single-word terms made of dictionary words ("Inbox") are skipped. A phrase mixing dictionary words and names gives only its names.
- A term the screen shows in more than one spelling is skipped.

Setting: "Fix screen-term casing before cleanup" (Settings → Advanced, on).

## Sound-alike terms (experimental)

For words the steps above left alone that only sound like a term ("core vanta" for Korvanta), the loaded model is asked whether the heard words are the term. Off by default.

1. **Shortlist.** `Pipeline.termShortlist` finds runs of 1–3 words at least 0.75 similar to a term. It compares the raw spellings and sound-folded ones (ph→f, x→ks, qu→kw, q→k, z→s, soft c→s, other c→k), and skips runs overlapping a term already heard exactly.
2. **Yes or no.** Each candidate gets one question to the loaded model ("is this heard text the term?"). PopTalk reads how much likelier "yes" is than "no" without generating: about 12 ms a dictation after the shortlist.
3. **Decision.** A score at or above −7.12, fitted for the v6 adapter, gives the term's spelling before cleanup. The threshold needs refitting when the default adapter changes.

On invented held-out pairs: precision 0.96, recall 0.79 (#75). MLX and E2B fine-tunes only. Setting: "Match sound-alike terms (experimental)" (Settings → Advanced), shown with the casing fix on.

## Cleanup

The language model sees the screen context and the terms in its prompt and fixes what's left, such as casing in context and names the steps above couldn't place. On real voice this recovers most of the term recall (#99).

A dictation of 5 words or fewer gets the app, window title, domain and vocabulary but no screen text, because the model copied long screens instead of cleaning so little (#116). The steps above still use the screen.

## Similarity

| Measure | Definition | Used by |
| --- | --- | --- |
| `similarity` (`Pipeline.similarity`) | 1 − edit distance / longer length, the better of the raw strings and their consonant skeletons | The matching steps above |
| `soundSimilarity` | The better of `similarity` and the same on the sound-folded strings | [Fixing a misheard word](how-it-works.md#fixing-a-misheard-word) (#176) |

## Learned screen terms

Opt-in ("Remember screen terms that fix dictations", Settings → Context): a screen term that changed a dictation, through a boost or the casing fix, is remembered on this Mac only. It boosts and recases later dictations without being on screen.

- Up to 200 terms; one unused for 30 days is dropped (`LearnedTerms`).
- It needs screen boosting on.
- Undoing a dictation, or fixing a term it wrote by typing or a tap-then-hold edit, forgets that term (#130). Saved vocabulary is never removed that way.
