# Generic decision heads on vanilla E2B and E4B (#75)

Status: design, approach approved by the owner; not built. Base: main at 06e0fb5.

## 1. Intent

PopTalk already makes several judgements around the cleanup LLM, and each is a zero-shot yes/no prompt on the resident model, scored as log P(yes) − log P(no) by `MLXProvider.yesNoScore`:
- the fidelity probe (on by default, threshold +2.0, held-out recall 0.58);
- the sound-alike term check (off, threshold −7.12).

These scores aren't calibrated. Each needs a threshold fitted per task and per adapter, and at threshold 0 the term check says "no" to nearly every true match. More judgements are queued (skip gate, screen echoes, level-aware fidelity), and some aren't yes/no.

The aim is **one generic decision model for each base model**, vanilla Gemma 4 E2B and vanilla E4B. It makes **Jev-style typed decisions**. Jev is TypeSafe's hosted "System One" model; the Decision Index's public suite uses the same request shape: a `state` plus typed questions with declared options. It handles four kinds of decision:

- **noul:** a yes/no question; returns p(yes).
- **choice:** one of K declared options; returns a probability for each option.
- **rating:** a bounded scale; returns a probability for each step and an expected value. Tasksource calls this `score`.
- **ranking:** an order over K items, with a score for each item.

It should be calibrated out of the box, and be the starting point for per-use-case fine-tunes (fidelity guard, skip gate, term matching, echo checks). It is not itself any of those.

## 2. Goals, non-goals, anti-goals

Goals:
- All four types, each from **one prefill of the frozen base model**, on E2B and on E4B.
- **Calibrated probabilities**, so that 0.5 means something.
- **Cheap specialisation**: a use case gets a fine-tune in minutes, not GPU-hours.
- **Independent of the cleanup adapter**: v7, a later E2B LoRA, an E4B LoRA (#156) or none all use the same heads.
- **A Swift runtime** that the app and `PoptalkBench` can call, and that matches the Python scores.

Non-goals:
- Replacing the fidelity probe, the term check or the skip gate in this project. Those are later fine-tunes, each with its own bench and replay.
- Changing the cleanup model or its prompts.
- More than 20 options per decision. Jev degrades past 20; Decision Index's 32-candidate ranking sets are evaluated anyway (§5.6).
- Text generation and vision decisions.

Anti-goals (it fails even if it technically works when):
- **It slows dictation:** a decision costs noticeably more than today's yes/no probe, about 60 ms on the Swift path.
- **It ties to v7:** the heads need a refit whenever the cleanup adapter changes.
- **It mixes base and adapter weights:** a cleanup generation ever runs with v7 detached, even partly.
- **It leaks evaluation data into training:** its training rows overlap the evaluation sets, whether the Decision Index, PopTalk's bench, the held-out set or the pairs files.
- **It ships public data:** public benchmark or dataset content is committed to the repo.

## 3. Constraints

- **Base models:** both are on disk as text-only 4-bit copies.
  - E2B: `~/Library/Application Support/Poptalk/models/gemma-4-e2b-it-4bit-text`, hidden size 1536, 35 layers.
  - E4B: `…/gemma-4-e4b-it-4bit-text`, hidden size 2560, 42 layers.
- **Both stay frozen.** No LoRA and no fusing (#103). Feature extraction is inference only, so the E4B training-memory question (#156) doesn't arise.
- **On E2B, v7 is loaded unfused, and decisions run on the base weights.** mlx-swift-lm's `unload(adapter:)` / `load(adapter:)` swaps the LoRA layers out and back without reloading weights. `container.perform` doesn't serialise this: it returns the stream, and the token loop runs afterwards in its own Task. So the decider needs its own rule:
  - A decision never runs while any generation is decoding on that model.
  - The pipeline already orders things this way: the term check and skip gate run before cleanup, and the fidelity check runs after.
  - A speculative live-preview generation (`LivePreview.speculative`) is cancelled, and its end awaited, before the adapter comes off.
  - A non-speculative generation in flight makes the decision wait. That shouldn't happen given the pipeline order, so it's logged as a bug if it does.
  - The adapter is restored with `defer`, even on error.
- **The model reads left to right only.** That keeps the shipped model unchanged. In a request, everything an option or the answer depends on comes before it.
- **No reuse of the dictation's KV cache.** It was computed with v7 loaded, and keys and values from adapter weights aren't valid for base-weight decisions, even on the same text. Decisions keep their own cache instead (§5.5).
- **Training data** (owner, 2026-11-29):
  - Public human-labelled data is allowed for the generic decider, mainly `tasksource/tasksource-jev-typed-decisions`.
  - Claude writes only the PopTalk-shaped decisions, through `claude -p` and never Gemma or templates.
  - Cleanup training keeps its Claude-only rule.
- **Public data stays out of the repo.** Public datasets and benchmarks are downloaded to `training/out/` (git-ignored) and never committed. Use only rows whose `license_use` permits training.
- **Privacy:** no history content anywhere.
- **GPU:** feature extraction and Decision Index runs take about 1 to 3 hours per model. Each runs in the background from the main session, after asking.
- **Python:** `training/` (uv, `mlx-lm`). The Decision Index kit gets its own environment if its dependencies clash.

## 4. Approaches considered

| | What | Trade-off | Verdict |
|---|---|---|---|
| A. Label-token LoRA | Train a LoRA to answer with one label token (yes/no, A–T, 1–N) and read those logits | Reuses `mlx_lm.lora` and `yesNoScore`. But it's an hours-long LoRA run per base, rankings and choices take one pass per item, it's tied to its own adapter, and E4B training memory is unproven (#156). | Rejected: slower to train and to run. |
| B1. Heads on the resident model (v7) | Frozen v7 E2B, heads on its hidden states | No adapter swap, but a refit whenever v7 changes. | Rejected: ties the base to one cleanup adapter. |
| **B2. Heads on vanilla E2B/E4B** | Frozen base, small typed heads on hidden states at marker positions | Trains in minutes, one pass for every type including rankings, works with any cleanup adapter. Costs: the v7 bypass on E2B; quality is capped by the frozen model (the zero-shot probes reached AUC 0.94–0.98). | **Chosen** (owner). |
| C. Fold decisions into the cleanup fine-tune | Decision rows in v10's data | v9 showed that mixed row types leak, and it ties the decider to every cleanup retrain. | Rejected. |

## 5. Design

### 5.1 Request format (one prefill)

Tasksource rows and Decision Index requests already share the field names `state`, `question`, `kind`, `options`/criteria and `target`. The decider takes the same fields, so both sources map onto it mechanically.

The prompt is a chat prompt with a fixed system instruction per kind, followed by:

1. `state`.
2. `question`. For a rating, the question plus the ordered scale anchors.
3. The options, one per line, each ending in a **marker**. A noul has none.
4. A **final marker**.

```
system: You make one decision about the text below. …
user:   <state>…</state>
        <question>Which screen term did the speaker mean?</question>
        <option>Korvanta</option>⟦
        <option>Cortana</option>⟦
        <option>none of these</option>⟦
        ⟦
```

This is a sketch; the exact text is the builder's.
- **Markers are ordinary text tokens.** The model is frozen, so new embeddings can't be learned. The marker is a single token the tokenizer never merges with its neighbours.
- **Option order is shuffled in training**, with tasksource's permutations plus our own. Whether averaging the forward and reversed orders at run time is worth it is measured, not assumed.
- **Long states are capped.** The builder picks the cap from the length distribution, around 1–2k tokens, by truncating from the middle. The cap counts towards Decision Index coverage.

**Several questions about one state.** A request can carry one `state` and several questions (Jev and Decision Index requests already do). The state is prefilled once and cached. Each question's suffix (question, options, markers) is prefilled on a copy of that cache, so the markers sit in the suffix and the heads work unchanged.

### 5.2 Heads

Two heads per base model. Each is a linear layer, or a small MLP if the dev split shows it helps, at most about 1M parameters.
- **Noul head:** the hidden state at the final marker, through a sigmoid, gives p(yes). It's trained with binary cross-entropy on the soft `[p_true]` targets.
- **Option head:** a scalar score from each option marker's hidden state together with the final marker's, for example `w · [h_i ; h_final]`.
  - **choice:** softmax over the options, cross-entropy against the soft target.
  - **rating:** the scale steps are the options, so it gives a probability per step and an expected value. Trained with cross-entropy against tasksource's soft (neighbour-interpolated) targets, plus an earth-mover term.
  - **ranking:** sorted by score. Training uses choice and rating rows plus the Claude-written ranking items (Plackett–Luce loss).

Which hidden-state layer: the builder picks it on a dev split of about 20k rows, comparing the last layer (after the final norm) with two or three middle layers.

### 5.3 Training

1. **Extract features** (`training/decider_features.py`). One `mlx_lm` prefill per row on the vanilla base saves hidden states at the markers. Rows that share a tasksource `group_id` share a state, so the state is prefilled once per group and cached.
   - Run the layer sweep on the 20k dev subset, extracting several layers.
   - Then extract the full set at the chosen layer, separately for E2B and E4B.
   - Storage is fp16 under `training/out/decider/`, about 1–2 GB for E2B at 100k rows.
2. **Train the heads** (`training/decider_train.py`) on the saved states. This takes minutes.
3. **Calibrate** with one temperature per kind, fitted on dev.
4. **Export** to `adapters/decider-<base>-v1/heads.safetensors` plus a `config.json`, committed. The config records:
   - the base model id;
   - the layer;
   - the marker token;
   - the temperatures;
   - the prompt version.

Later use cases repeat steps 1 to 4 on their own data. Each starts from the generic heads, either initialised from them or with them frozen plus a small task head; the builder picks per use case.

### 5.4 Data

- **Public, general:** tasksource `default` train split, text only, rows whose `license_use` permits training.
  - Sample about 100k rows, stratified by source and kind, with no source over about 3%.
  - Use the full pool only if the dev curves keep rising.
- **Claude-written, PopTalk-shaped: about 3k items** across the four kinds, invented text only:
  - Is this cleaned text faithful at this level?
  - Is this heard span this term?
  - Which screen term does this span mean, if any?
  - Does this transcript need cleanup?
  - Does this reply echo the screen?
  - Rate this cleanup's fidelity.
  - Rank these candidate cleanups.

  Writing uses a small `claude -p` driver: Opus, about 50 items per call, cached replies, about 60 calls. A relabel pass covers about 10% of items, and items where the two passes disagree are dropped. `ClaudeTeacher` runs the cleanup pipeline, so it isn't the right tool here; the driver reuses its `claudeCall`.
- **Overlap checks:**
  - Drop tasksource train rows whose `state` matches a Decision Index test request, exactly or after normalising (case, whitespace, punctuation). Many sources are shared: ANLI, HellaSwag, BANKING77, CLINC150.
  - Every Claude-written split passes `contamination.py` against PopTalk's bench, `training/heldout.jsonl` and the pairs files.
- **Splits:**
  - Tasksource keeps its own validation and test splits.
  - The Claude items split 80/10/10.
  - `training/term_pairs*.jsonl` and `training/fidelity_pairs*.jsonl` are never trained on; they are transfer tests only.

### 5.5 Swift runtime

- **API:** `PoptalkMLX` gets a decider with `noul`, `choose`, `rate` and `rank`. Each builds the request and runs one prefill on the base weights. The request text is pinned in Swift and checked against Python by a test.
- **Hidden states:** the forward pass to the chosen layer is copied into `PoptalkMLX`, rather than forking mlx-swift-lm.
  - Modules are pulled out by key path, as `MappedPLE` already does, and the KV-sharing map is rebuilt.
  - The reason: `@_spi(GemmaEncoder)` doesn't reach the per-layer embeddings or `previousKvs` on the real models, and the package is pinned `exact: "3.33.0"`.
  - Tests check that the copy matches the stock model's logits on a few prompts, so a version bump that breaks it fails loudly.
- **Bypass and concurrency:** as in §3. Behind a decider lock, cancel and await any speculative preview, unload v7, prefill, then restore v7 with `defer`.
  - If unload/load costs more than about 5 ms, fall back to a per-layer flag that skips the LoRA path, under the same lock.
  - E4B has no adapter to bypass.
- **Prompt cache:** the decider owns a `PrefixCache` on base weights, separate from v7's. It takes snapshots at the end of each kind's system instruction and at the end of the state.
  - That serves several questions about one state, the second option order, and repeated instruction text.
  - The existing class handles trimming the sliding-window layers, so the copied forward pass must take a KV cache.
  - The speed gates in §5.6 are measured with the cache cold.
  - Later, not in this project: prefilling the decision state while the dictation key is held (as #139 does for cleanup), taking turns with v7's hold prefill under the decider lock.
- **Parity test:** the same requests in Python and Swift agree within a small tolerance.
- **App wiring:** none in this project beyond what `PoptalkBench` needs.

### 5.6 Evaluation, gates and stop rule

**Gates.** All are required for "done", on each base model unless noted.

| Gate | Measure | Bar |
|---|---|---|
| Calibration | ECE on the tasksource test split, per kind, after temperature scaling | ≤ 0.05 |
| Term transfer, base E2B, no further fine-tune | AUC on `term_pairs_heldout.jsonl` | ≥ 0.978 (zero-shot `term_probe.py` on base E2B, issue #75, 2026-11-24) |
| | Precision and recall at p = 0.5 on the same file | ≥ 0.90 and ≥ 0.75 (zero-shot recall at score 0 was about 0) |
| Fidelity transfer, base E2B, no further fine-tune | AUC on `fidelity_pairs_heldout.jsonl` | ≥ 0.949 (zero-shot `fidelity_probe.py --prompt rules-sys` on base E2B) |
| Speed, E2B, release build | One noul, including the v7 bypass | ≤ 60 ms |
| | A 10-item ranking | ≤ 120 ms |
| Parity | Python vs Swift, and `swift test` | Both pass |

Re-run the zero-shot baselines back to back with the heads on one build. Don't compare against the numbers quoted in the issue.

**Reported, not gated.** The Decision Index public index for each base model, against Strands Decider v2 (E2B 57.1, E4B 63.2) and Jev 1.14 (60.7). This includes:
- nDCG@10 on ToolRet and BRIGHT for rankings;
- per-kind accuracy;
- Kendall τ on the Claude-written ranking test.

Iterate on a stratified sample of about 5k requests. The full run (about 110k requests) is once per base model, after asking.

**Stop rule.** Suppose the transfer gates fail after three things have been tried:
- the layer sweep;
- a linear head versus an MLP;
- data doubled.

Then stop and report. Adding a LoRA under the heads is a new decision for the owner, not part of this project.

### 5.7 Calls made here, not by the owner

- Two heads (noul and option), with rating and ranking on the option head.
- About 100k tasksource rows plus 3k Claude items, and a new small `claude -p` driver rather than `ClaudeTeacher`.
- The forward pass copied into `PoptalkMLX`; no mlx-swift-lm fork.
- The concurrency rule in §3: cancel speculative previews, wait for anything else.
- The gate bars in §5.6, and the stop rule.
- The Decision Index is reported, not gated.
- Several questions about one state, with the state cached once.
- Heads committed under `adapters/`; public data never committed.
- No app wiring.

### 5.8 Left to the builder

- the marker token;
- the exact prompt text;
- the state-length cap;
- the layer;
- linear versus a small MLP;
- loss details;
- whether to average two option orders;
- the file layout inside `training/`;
- how to wrap the Python decider as a Decision Index engine.

## 6. First step: spike (throwaway), before any data work

1. **Bypass cost:** time `unload(adapter:)` / `load(adapter:)` on v7 in a release build.
2. **Hidden states in Swift:** get one layer's hidden state for E2B through a copied forward pass, matching mlx-lm's within tolerance.
3. **Quick head:** fit a linear noul head on hidden states for `term_pairs.jsonl` (60 pairs), and score `term_pairs_heldout.jsonl`.

**Kill or rethink if:**
- the bypass costs more than about 20 ms and the per-layer flag can't fix it;
- the copied forward pass can't match mlx-lm;
- the quick head's held-out AUC is below 0.90 at every layer tried.

That last bar is low because 60 pairs is very little data, and the zero-shot probe already gets 0.978.

## 7. Revision 2 (2026-11-29): frozen model, code readout

**Why.** The layer sweep and its diagnosis (`.superpowers/…/diagnosis-1-report.md`, summarised in `docs/reviews/2026-11-29-strands-decider-v2-notes.md`) found no trainer bug. Frozen E2B marker states carry little linear signal for the generic tasksource mix:

| Kind | Dev result |
|---|---|
| noul | BCE ~0.67, AUC ~0.62 |
| choice | CE ~0.94, against a uniform 1.13 |

Strands Decider v1 (this design plus a LoRA) reached only 29 on the Decision Index. The owner chose to keep the model frozen and adopt Strands v2's readout. This section supersedes §5.1, §5.2 and the hidden-state parts of §5.5.

**Request format.**
- One user message: `<state>…</state>`, `<question>…</question>`, then the options one per line under answer codes `A.` … `T.` (at most 20). Score levels are listed lowest first.
- The message ends with an answer instruction per kind:
  - noul: "Answer yes or no."
  - choice: "Answer with the letter of the best option."
  - score: "Answer with the letter of the level."
  - rank: the same as choice.
- There are no ⟦ markers.
- The chat template adds the generation prompt, thinking off.

**Readout.**
- The final layer's hidden state after the norm, at the **last prompt token**, which is what the model would read to produce its answer. In Swift this is the existing `asLinear` tap: no copied forward pass.
- A readout matrix `R` (22 × H) plus a bias, initialised from the LM head's rows (the tied embedding) for the 20 code tokens and the `yes` / `no` tokens. The builder picks the spellings the zero-shot model actually emits.
- Logits = `softcap30(R·h) + b`.
  - noul: `p = sigmoid((l_yes − l_no)/T)`.
  - choice, score, rank: softmax over the question's own first K codes, divided by `T`. A rank orders by code logit.
- Training updates only `R` and `b`: cross-entropy on soft targets, the score loss keeps its earth-mover term, and the rank loss is Plackett–Luce. An L2 pull toward the initial `R` keeps the zero-shot prior, with its strength chosen on dev.
- At step 0, the readout is the zero-shot model. That's the baseline the gates compare against.

**Features.** One vector per question: the final layer at the last token. Each state's shared prefix is cached across its questions, as before.

**Unchanged:**
- the data;
- the gates, including transfer against the zero-shot probes;
- the generation gate and the `loraEnabled` bypass (Ruling 10);
- calibration per kind.

The layer sweep and the option-head design are retired.
