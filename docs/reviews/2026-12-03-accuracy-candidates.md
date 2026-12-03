# Accuracy candidates beyond retraining the text-only cleanup LoRA

Research of 2026-12-03. Nothing here was benchmarked; "checkout" means read in `.build/checkouts/` (FluidAudio 0.18.3,
mlx-swift-lm 3.33.0, both the pinned and the latest releases). Vendor numbers are marked as such. "Unverified" means I
found no source or only a secondary one.

The common thread: six data rounds moved nothing because the cleanup model only sees text. When Parakeet mishears a
project or tool name, the text has lost what was said, and the model can only guess from the screen (and guessing is
what produced the wrong-name swaps). Every candidate below that ranks high gives the pipeline acoustic evidence.

## Shortlist

| # | Candidate | Expected gain, and the evidence | Build cost here | Latency / memory | Main risk |
|---|---|---|---|---|---|
| 1 | **Accept/reject gate on screen-term substitutions, from acoustic + text features** (TDT token confidence, CTC term score against the original word's score, string and phonetic similarity). A small classifier, not an LLM. | Fewer wrong-name swaps and more correct ones. CTC word spotting lifts keyword F-score 0.44 → 0.87 on a transducer; FluidAudio's own table shows one threshold trading 332 → 40 false insertions for 1,220 → 1,082 hits, so the evidence separates but a single cutoff doesn't. | Low. `TokenTiming.confidence` and `VocabularyRescorer.CandidateEvidence` are public and unused by the app. Needs labelled audio (TTS plus Claude-written cases). | ~0 ms, ~0 MB | TTS audio doesn't match real misrecognitions; the real audio set is small. |
| 2 | **A/B the recognizer inside FluidAudio**: `.ultra`, `.bark3`, `.phonon2` against v2. | Ultra 5.80% against v3's 6.26% on the leaderboard's English sets (vendor); v2 sits at ~6.05%. No rare-word numbers exist for any of them. | Very low: one `AsrModelVersion` case, then the speech bench. | Same as today (encoder 321–595 MB on disk) | May not move names at all; v3-family casing and punctuation differ from v2. |
| 3 | **Context-prompted recognizer, Qwen3-ASR (0.6B or 1.7B) with screen terms in its prompt**, as a second pass on shaky dictations or as the recognizer. | The largest published effect: named-entity WER 11.75% → 2.76% with an entity list; keyword F1 69 → 92 (list of spoken terms) and 87 (session-wide list, mostly absent terms). Leaderboard mean 4.94% against Parakeet v3's 5.58%. | Medium: new Swift dependency (speech-swift, MLX + CoreML) or own port; whether its API takes context is unverified. | Unverified on a Mac. 1.7B is likely 1–2 GB and over budget next to Gemma; 0.6B is the one to try. | Speech LLMs are sensitive to distractor count and list order, and weaker on non-read speech. Busy screens are exactly many distractors. |
| 4 | **Two hypotheses, pick per differing span** (TDT against a CTC beam or a second model), decided by the gate in 1 or by the LLM. | Up to 49% relative entity-WER reduction from LLM selection among hypotheses (RECOVER); fine-tuned N-best correction beats the N-best oracle (HyPoradise). Gains shrink when WER is already low. | Medium. TDT decoding is greedy (no N-best); `ctcBeamSearch` is public. An LLM version changes the prompt, so a retrain. | A second decode: tens of ms | The second hypothesis is the weaker 110M CTC model; a retrain is the route that has not paid. |
| 5 | **Gemma 4 E2B hearing the audio** (first-pass text plus audio in the cleanup prompt). | Audio-conditioned correction with retrieved entities: up to 30% WER and 74% entity-error reduction (Apple). Gemma's own ASR is weak (E4B 9.7% on test-other), so only as a corrector. | High: the pinned Swift `Gemma4` drops the audio weights; port the audio path, write a mel front end, retrain with audio. | +610 MB (measured from the weights file); +125–250 prompt tokens for 5–10 s, est. +60–150 ms (unmeasured) | Large build on a path with a history of bugs, no published result for this model in this role. |
| 6 | **Shaky-word marks in the cleanup prompt** (confidence per word). | 10% relative WER over plain LLM correction on disordered speech; one study restricts edits to low-confidence words to stop over-correction. | Low code, but a prompt change and a retrain. | ~0 | Same as every retrain so far. |
| – | Smaller text model, or an edit tagger, replacing E2B | None expected: cleanup isn't the bottleneck. Qwen3 0.6B / 1.7B already failed here (#68). | – | – | – |

Suggested order: 2 (an afternoon, and it sets the baseline for everything else), then 1, then a spike on 3 with the
0.6B model. 5 only if 3 shows that audio plus context works and the memory can't be afforded.

## 1. Gemma 4 E2B/E4B hearing the audio

- **The checkpoints take audio.** E2B and E4B carry a ~300M-parameter audio encoder; audio is capped at 30 s and costs 25
  tokens per second (40 ms each; Gemma 3n used 6.25). The model card asks for audio after the text in the prompt.
  [Model card](https://huggingface.co/google/gemma-4-E4B-it), [audio docs](https://ai.google.dev/gemma/docs/capabilities/audio).
  The local `mlx-community/gemma-4-e2b-it-4bit` config confirms it: `gemma4_audio`, 12 layers, hidden 1024, 128 mel bins,
  `audio_seq_length` 750. mlx-swift-lm's source describes it as a conformer from the Universal Speech Model family.
- **Size, measured:** in that 4-bit file the `audio_tower` tensors are 609.7 MB (not quantized), against 2,604 MB for the
  language model. `TextOnlyModel` strips them today.
- **(a) mlx-swift-lm 3.33.0: no.** `MLXVLM/Models/Gemma4.swift` filters `audio_tower` and `embed_audio` out in
  `sanitize` with the comment "This port currently supports text + vision only". The encoder itself is ported
  (`MLXLMCommon/Models/Gemma4Encoders.swift`, `Gemma4AudioModel`) but only EmbeddingGemma 2 instantiates it; the audio
  branch in `Gemma4Unified` is for the 12B model, which has no encoder. 3.33.0 is the latest release and its notes list
  audio only for embeddings. [Releases](https://github.com/ml-explore/mlx-swift-lm/releases). LoRA would not be the
  obstacle: `loraLayers` are the language model's layers in both classes.
- **(b) Python: yes, with a rough history.** mlx-vlm produced gibberish for Gemma 4 audio until April 2026 (missing
  feature extractor, mel preprocessing, weight loading), fixed on main the same week.
  [Issue #903](https://github.com/Blaizzy/mlx-vlm/issues/903). mlx-tune documents Gemma 4 ASR fine-tuning on MLX with
  audio entries in the messages and LoRA on the language layers, optionally the audio tower; it reports no WER.
  [mlx-tune audio](https://arahim.dev/mlx-tune/audio.html). `mlx-lm` is text only. Whether `mlx_vlm.lora` itself trains
  on audio rows: unverified. Unsloth supports Gemma 4 audio fine-tuning on CUDA.
  [Unsloth guide](https://unsloth.ai/docs/models/gemma-4/train).
- **ASR quality.** Google reports FLEURS WER 0.08 (E4B) and 0.09 (E2B), multilingual average. A third-party run of E4B
  (Q4 GGUF) gives LibriSpeech test-clean 4.08% and test-other 9.74% normalized.
  [Dataset card](https://huggingface.co/datasets/huckiyang/gemma-4-public-bench-eval). Parakeet v3 is 1.52% / 3.13%, so
  Gemma 4 is roughly three times worse as a recognizer and should not replace Parakeet. E2B: no English numbers found.
  A LoRA on E2B took dysarthric-speech WER from 0.302 to 0.204. [arXiv 2605.02782](https://arxiv.org/pdf/2605.02782).
- **Correcting a first pass with the audio in context.** Apple: a speech LLM detects an entity, retrieves phonetically
  similar entities and re-decodes with them, for up to 30.2% WER and 73.6% entity-error reduction.
  [arXiv 2409.15353](https://arxiv.org/abs/2409.15353). ReHear gives an audio LLM the hypothesis and the audio.
  [arXiv 2602.18721](https://arxiv.org/html/2602.18721v1). IBM's NLE edits a hypothesis with acoustic embeddings, 5.67%
  on the leaderboard. [arXiv 2603.08397](https://arxiv.org/abs/2603.08397). None of these uses Gemma 4.
- **Cost on a 5–10 s clip:** 125–250 extra prompt tokens plus one encoder pass. My estimate is +60–150 ms on the dev
  Mac; nothing published, so measure in Python first.

## 2. Recognizers

English Open ASR leaderboard means. The board changed its test sets in 2026, so the two columns don't compare.

| Model | Older mean | Oct 2026 mean | Text context | Runs from Swift |
|---|---|---|---|---|
| Parakeet TDT 0.6b v2 | 6.05 | – | CTC word spotting (FluidAudio) | FluidAudio (current) |
| Parakeet TDT 0.6b v3 | 6.26–6.34 | 5.58 | same | FluidAudio |
| Qwen3-ASR-1.7B | 5.76 | 4.94 | **Yes**, free text in the system prompt | speech-swift (MLX, CoreML); CoreML 0.6B |
| Granite Speech 4.1 2B / 5.0 2B | 5.33 / – | 5.35 / 5.06 | **Yes** (`-plus`: "Keywords: …") | MLX weights exist; Swift port unverified |
| Canary-Qwen 2.5B | 5.63 | 5.38 | Not found | None found |
| Cohere Transcribe 2B | 5.42 | – | Not found | FluidAudio (CoreML q8), speech-swift |
| Nemotron 3.5 Transcribe | – | 4.71 | Yes, the best documented | No: 30B MoE. FluidAudio's "Lite" is its encoder + CTC only |
| Voxtral Small 24B / Mini 3B | – / 7.05 | 5.81 / – | API feature (100 terms); open weights unverified | speech-swift (Mini 3B, RTF 0.074 on M5 Pro) |
| Whisper large-v3 | 7.44 | 6.66 | Prompt, unreliable for rare words | WhisperKit; speech-swift (turbo) |
| Moonshine v2 Medium (245M) | 6.65 (vendor) | – | No | ONNX; Swift unverified |
| Kyutai STT | Unverified | – | Not found | speech-swift (MLX) |
| LFM3-Audio-2B | – | – | Fixed prompt in FluidAudio's port | FluidAudio (1.9 GB, RTFx 18–25) |

Sources: [Nemotron 3.5 Transcribe report](https://research.nvidia.com/labs/nemotron/files/NVIDIA-Nemotron-3.5-Transcribe-Technical-Report.pdf)
(Oct 2026 column, Table 11), [leaderboard mirror](https://benchmarklist.com/benchmarks/open_asr_leaderboard/),
[Cohere](https://huggingface.co/blog/CohereLabs/cohere-transcribe-03-2026-release),
[Moonshine](https://moonshine-voice.readthedocs.io/en/latest/models/accuracy/),
[speech-swift](https://github.com/soniqo/speech-swift), [Voxtral](https://mistral.ai/news/voxtral-transcribe-2),
FluidAudio `Documentation/ASR/LFM3Audio.md`.

- **Context actually works in speech LLMs, on entity benchmarks.** From the Nemotron report's Table 11, measured by
  NVIDIA: Qwen3-ASR-1.7B on ContextASR-Bench goes from WER 2.92 / entity WER 11.75 / entity miss rate 14.81 to
  1.53 / 2.76 / 1.80 with an entity list. On Contextual Earnings-22, keyword F1 goes 69 → 92 with the spoken keywords
  and 87 with the whole call's keyword list. Granite Speech 4.1-2b-plus reports keyword F1 77.2 → 97.4 on LibriSpeech
  test-other and 74.1 → 84.4 on GigaSpeech. [Card](https://huggingface.co/ibm-granite/granite-speech-4.1-2b-plus).
- **The caveat that matters here.** A comparison of Whisper-based biasing with three speech LLMs finds the speech LLMs
  good on read speech, worse on non-read speech, and sensitive to the number of distractors and their order in the
  prompt; the biasing methods cut biased-word WER by up to 88% relative.
  [arXiv 2608.05759](https://arxiv.org/abs/2608.05759). PopTalk's screens carry 15–26 names of which usually none is
  spoken, which is the distractor case.
- **Whisper prompting** is the weak form: a plain prompt changes average WER little; a trie with synthetic
  pronunciations cuts biased-word error 43–44%. [arXiv 2508.17796](https://arxiv.org/html/2508.17796v1).
- **Qwen3-ASR speed:** the paper gives 92 ms time to first token for 0.6B on a server GPU.
  [arXiv 2601.21337](https://arxiv.org/abs/2601.21337). Mac latency and memory: unverified.
- **Newer Parakeet from NVIDIA:** none found; the derivatives below are third-party.

**The FluidAudio versions asked about** (all share v3's tokenizer, 15 s window and decoder contract, so every v3 decode
path and the CTC keyword boost apply unchanged; `ModelNames.swift`, `Documentation/ASR/`):

- **`ultra`**: moondream's full-precision post-training of v3, 25 languages, int8 encoder, 595 MB. Vendor: 5.80%
  against v3's 6.26% on the leaderboard's seven English sets, with the largest gains on meetings and earnings calls.
  [Card](https://huggingface.co/matenek/parakeet-ultra). FluidAudio's own run: test-other 3.81% against v3's 4.12%.
- **`phonon2`**: Fermion Research's quantization-aware re-training of v3, English, five weight values per row, 321 MB.
  Vendor: 5.21% against its teacher's 4.96%, so smaller, not better.
  [Card](https://huggingface.co/FermionResearch/Phonon-2). Its encoder ladder runs a 5 s window in ~6 ms.
- **`bark3Clean`**: Conway Research's Underdog Bark 3.0 (post-trained from Ultra, English), trained to drop fillers,
  false starts and repeated words; 410 MB. Vendor says Bark 3.0 ties v3 on average and wins on meetings.
  [Coverage](https://runtimewire.com/article/underdog-bark-3-speech-model). FluidAudio measures test-other 4.66%
  (v3 4.12%; the references are verbatim, so deletions count against it). It overlaps the cleanup model's job and
  removes the fillers before the level setting can keep them, so `.bark3` is the fairer comparison.

None of the three has published rare-word or named-entity numbers. FluidAudio's docs call v2 "a bit more accurate" than
v3 for English, so each needs a run on PopTalk's speech bench against v2.

## 3. Fixing recognition errors without a new recognizer

What the checkout offers:

- **Per-token confidence: yes.** `TokenTiming.confidence` is public (the joint's softmax probability of the emitted
  token). The app passes `tokenTimings` to the rescorer and never reads the confidence.
- **N-best: no.** `TdtHypothesis` is a single greedy hypothesis. The v3-family joint returns top-K ids and logits per
  step, but `TdtJointDecision` is internal; v2's joint has none.
- **A second hypothesis is available:** `ctcBeamSearch` (public, with an optional ARPA model) over the CTC model the
  keyword boost already loads.
- **Substitution evidence: yes.** `VocabularyRescorer.CandidateEvidence` (public) gives, per candidate term: the base
  phrase, similarity, the term's CTC score, the original word's CTC score, the boost applied, time span and outcome.

| Technique | Reported gain | Here |
|---|---|---|
| CTC word spotting (what FluidAudio does) | F-score 0.44 → 0.87, WER 13.06 → 9.90 on a hybrid transducer; shallow fusion reaches 0.75–0.80 and is 20–45 times slower. [arXiv 2406.07096](https://arxiv.org/html/2406.07096v1) | In place. The remaining lever is the accept decision, not the method. |
| Shallow fusion / phrase-boosting tree in the decoder | GPU-PB beats other open biasing methods (no numbers retrieved). [arXiv 2508.07014](https://arxiv.org/abs/2508.07014v2) | Needs a custom TDT decode loop in Swift over CoreML. High cost, modest gain over word spotting. |
| TCPGen and other trained biasing modules | Unverified here | Needs recognizer training. Out of scope. |
| N-best to the LLM | Fine-tuned LLM beats the N-best oracle. [HyPoradise](https://arxiv.org/abs/2309.15701). No gain when WER is already low. [arXiv 2408.16180](https://www.arxiv.org/pdf/2408.16180) | Only two hypotheses available, and a retrain. |
| Confidence to the LLM | 10% relative WER over plain LLM correction, 47% on TORGO. [arXiv 2509.25048](https://arxiv.org/abs/2509.25048v1). Correcting only low-confidence words limits new errors. [arXiv 2407.21414](https://arxiv.org/pdf/2407.21414) | Cheap to produce; prompt change and retrain. Usable without a retrain as a guard: a confident word may not be swapped. |
| Phonetic retrieval of entities for the shaky span | 33–39% relative WER on rare-entity queries. [arXiv 2409.06062](https://arxiv.org/abs/2409.06062). LLM revision of entities from slide context (numbers not retrieved). [arXiv 2506.10779](https://arxiv.org/html/2506.10779) | Screen terms are the entity set. A phonetic key next to today's string similarity is a small change. |
| Compact corrector rescored with acoustic scores | 1.5% / 3.3% on LibriSpeech with ~15× fewer parameters than LLM correctors. [arXiv 2405.15216](https://arxiv.org/abs/2405.15216) | Supports scoring candidates acoustically instead of trusting the text model. |

## 4. Small text models for cleanup

- **Already tried.** Issue #68: Qwen3-1.7B scored 60/108 on held-out dictation and Qwen3-0.6B 39/108, against E2B's 81.
  "Small bases memorise but generalise poorly." Don't repeat it.
- **E4B is the known lever in the other direction:** +5 dictation cases at 1.7× the latency
  (`docs/reviews/2026-12-01-seed-and-e2b-claude2.md`).
- **An edit tagger** (keep / delete / replace per token, as GECToR does for grammar,
  [arXiv 2005.12592](https://arxiv.org/abs/2005.12592)) is realistic for fillers and self-corrections: disfluency
  taggers as small as 1.3 MiB hold up. [arXiv 2104.10769](https://www.arxiv.org/pdf/2104.10769). LLMs on the same task
  show over-deletion and under-deletion. [arXiv 2509.20321](https://arxiv.org/abs/2509.20321v1). It can't do voice
  edits, number formatting or lists, so it would be a second model beside Gemma, and it doesn't touch the names problem.
- **From scratch or distilled:** no evidence it would beat a 2B model that already runs in 190 ms. Not worth it while
  the errors come from the recognizer.

## 5. Decision model

The generic decider failed its gates because a frozen model with a one-line question scored below the existing
task-specific probes (`docs/reviews/2026-11-29-decision-heads-results.md`). The narrower tasks below differ in one way:
they add inputs the text model never had.

- **Accept or reject one candidate substitution.** Inputs: the term's CTC score and the original word's, the lowest TDT
  confidence in the span, string and phonetic similarity, span length, whether the term is user vocabulary or a screen
  term, how many screen terms compete. Optionally the existing term probe's logit as one more feature (it already has
  AUC 0.978 on text alone). A logistic regression or small tree model; no LoRA, no adapter detach, no latency.
- **Choose between two hypotheses per differing span**, with "neither, keep the first" as an option. Same features, plus
  which recognizer produced each side.

Evidence for the framing:

- Selection among hypotheses for entities, with deterministic guards, gives up to 49% relative entity-WER reduction
  and leaves overall WER unchanged. [RECOVER, arXiv 2603.16411](https://arxiv.org/abs/2603.16411).
- FluidAudio's floors table (section 3) is a hand-set version of this decision, and one threshold moves it a long way: raising `minSimilarity` from 0.55
  to 0.60 took precision from 86.2% to 96.3% for one lost hit (`CustomVocabulary.md`). A learned gate over several features should do better than one floor.
- Restricting corrections to low-confidence words is what keeps LLM correction from adding errors
  ([arXiv 2407.21414](https://arxiv.org/pdf/2407.21414)); the claude3 wrong-name swap is that failure.
- Real use swaps a word to a screen name in 3.5% of dictations, so the gate's job is mostly to say no. Its precision
  matters more than its recall, and the bench should count wrong swaps separately.

Open question for the owner: the gate needs audio with known truth. TTS (`Speech.synthesize`) is free but too clean;
the private real-audio set is the better fit and is the owner's call to use.
