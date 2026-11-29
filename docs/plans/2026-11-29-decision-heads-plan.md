# Decision Heads Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task by task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Calibrated Jev-style decisions on frozen vanilla Gemma 4 E2B and E4B: noul, choice, rating and ranking. Each comes from small heads read off one prefill, and each is the starting point for per-use-case fine-tunes.

**Architecture:**
- **Python (`training/`)** renders typed requests, extracts hidden states at marker tokens with `mlx_lm`, trains two heads (noul and option), calibrates them, and exports them to `adapters/decider-<base>-v1/`.
- **Swift (`PoptalkMLX`)** renders the same requests and reads the same hidden state. It reads the final hidden state through a tap on the tied output embedding, or a copied forward pass if the spike picks a middle layer.
- **On E2B**, Swift bypasses the v7 LoRA for each decision, behind a gate that never overlaps a generation.

**Tech stack:**
- Python 3.12, `uv`, `mlx-lm`, `datasets` (new), `pytest` (new, dev group).
- Swift 6, mlx-swift-lm 3.33.0 (pinned), swift-testing.

**Spec:** `docs/plans/2026-11-29-decision-heads.md`. Read it first. Section numbers below (§) refer to it.

## Global Constraints

- **Base models:** `ModelSettings.e2b` = `mlx-community/gemma-4-e2b-it-4bit` (hidden 1536, 35 layers) and `ModelSettings.e4b` = `mlx-community/gemma-4-e4b-it-4bit` (hidden 2560, 42 layers). Both are loaded from their text-only copies and stay frozen. No LoRA, and never fuse (#103).
- **Generation and decisions never overlap** on one model. Decisions cancel speculative previews and wait for any other generation. v7 is restored with `defer`, even on error.
- **Public data never enters the repo.** Datasets, Decision Index content and extracted features live under `training/out/` (git-ignored). Use only tasksource rows whose `license_use` permits training.
- **Claude writes PopTalk-shaped items only.** That's about 3k items, through `claude -p` with Opus (`claude-opus-5-5`), invented text, no personal data. Gemma and templates never write them.
- **Transfer test files are never trained on:** `training/term_pairs*.jsonl` and `training/fidelity_pairs*.jsonl`.
- **No history content** in data, logs, the repo or agent context. Counts only.
- **Builds and git run outside the sandbox:** `swift build`, `swift test`, `git` and `gh`. Gate commits on `swift test > .build/t.log 2>&1 && ! rg -q 'Test run with .* failed' .build/t.log`.
- **GPU jobs are never run by a subagent.** That covers feature extraction, the full Decision Index runs and the baseline re-runs. A step that says **[GPU: main session]** stops and hands back. The main session asks the owner, then runs it in the background.
- **Never merge with the cleanup prompts:** don't change `Prompts.swift` or any fine-tune prompt.
- **Every new issue goes on Project #4** (`gh project item-add 4 --owner thirteen37 --url <url>`, then set Status).
- **Heads format:** `adapters/decider-<e2b|e4b>-v1/heads.safetensors` and `config.json`, with the keys fixed in Task 5.

## Review Focus

1. **Option text containing the marker or the tags** (for example a state quoting `<option>`). Marker positions would be off by one and score the wrong option. Expect: the renderer escapes it, and the marker count always equals options + 1. Pinned in Tasks 1 and 7.
2. **A state over the length cap.** Expect: the state is truncated in the middle, while the question, the options and every marker survive. Pinned in Tasks 1 and 7.
3. **A decision that throws or is cancelled while v7 is unloaded.** Expect: v7 is loaded again afterwards, and the next cleanup matches the output from before. Pinned in Task 9.
4. **A decision requested during a live preview or a cleanup.** Expect: the preview is cancelled, the cleanup is waited for, and no generation ever steps with v7 off. Pinned in Task 8.
5. **Non-ASCII next to a marker** (accents, emoji, curly quotes). Expect: the marker is still a single token, found by id. Pinned in Tasks 1 and 7.

Bad request shapes are also rejected with an error, not scored: fewer than 2 options, more than 20, or a scale over 11 steps.

---

### Task 0: Spike (throwaway branch `decider-spike`, not merged)

This settles three things before any data work (§6): the bypass cost, the layer, and whether a head can beat the zero-shot probe at all.

**Files:** anything under `scratch/` on the branch. The only thing kept is `docs/reviews/2026-11-29-decider-spike.md`, cherry-picked to main.

- [ ] **Step 1: Bypass timing.** In a `PoptalkBench` scratch flag, load v7 the way `MLXProvider.Models.get` does, then time 20 rounds of `model.unload(adapter:)` + `model.load(adapter:)` inside `container.perform` in a release build. Record the median and p95.
- [ ] **Step 2: Final-hidden-state tap.** Subclass `QuantizedEmbedding` as `TapEmbedding`. When `tapping` is set, its `asLinear(_:)` stores its input and returns `x[.ellipsis, ..<1]`. Swap it in at `language_model.model.embed_tokens`, as `MappedPLE.swap` does. Check on E2B base:
  - `stock.asLinear(captured)` equals the stock logits before softcap (max abs diff ≤ 1e-3);
  - a tap-off call is bit-identical to the stock model.
- [ ] **Step 3: Layer read in Python.** For each of the 60 + 73 term pairs, render a noul ("Is the heard text this term?") and take hidden states at the final token from E2B base: layer 35 after the final norm, and layers 12, 18 and 24. Fit a logistic regression per layer on `term_pairs.jsonl` and report held-out AUC on `term_pairs_heldout.jsonl`.
- [ ] **Step 4: Write the review.** In `docs/reviews/2026-11-29-decider-spike.md`, give the bypass median and p95, the tap result, the AUC per layer, and the decision.
  - **Layer:** "final" if the final layer is within 0.01 AUC of the best layer. Otherwise name the best layer, which means Task 7 copies the forward pass.
  - **Kill or rethink if** the bypass is over about 20 ms and a per-layer flag can't fix it, or the best held-out AUC is under 0.90.
- [ ] **Step 5:** Cherry-pick the review to main and commit (`docs: Decider spike results (#75)`). Delete the branch and any worktree. **Stop and report to the main session.** The owner decides go or no-go before Task 1.

---

### Task 1: Request rendering (Python) and golden file

**Files:**
- Create: `training/decider_request.py`, `training/test_decider.py`, `training/decider_golden.jsonl`
- Modify: `training/pyproject.toml` (add `datasets` to dependencies, and `[dependency-groups] dev = ["pytest"]`)

**Interfaces (produced):**
- `PROMPT_VERSION = "decider-v1"`.
- `MARKER: str`: one token, chosen here. It must tokenize to exactly one id in both base tokenizers and never merge with its neighbours. Try `"⟦"` first.
- `MARKER_ID: int`: that token's id, the same in both tokenizers. Assert this at import.
- `STATE_CAP_TOKENS: int`: chosen from the tasksource length distribution, around 1024–2048.
- `@dataclass Question: kind: Literal["noul","choice","score","rank"]; question: str; options: list[str]`. For a noul, `options` is empty.
- `@dataclass Request: state: str; questions: list[Question]`.
- `prefix_messages(state: str) -> list[dict]`: the system instruction plus `<state>…</state>`.
- `question_suffix(q: Question) -> str`: `<question>…</question>`, each option as `<option>…</option>` followed by `MARKER`, then a final `MARKER`.
- `render(tok, req: Request, qi: int) -> tuple[list[int], list[int]]`: the token ids for prefix + question `qi` through the chat template (thinking off, as `fidelity_probe.py` does), and the marker positions. The last position is the final marker.
- `escape(text: str) -> str`: neutralises `MARKER`, `<option>`, `</option>`, `<state>` and `<question>` in user text.
- `validate(q: Question)`: raises `ValueError` for a choice or ranking with fewer than 2 or more than 20 options, a score with more than 11 steps, or a noul with options.

- [ ] **Step 1: Write the failing tests** in `training/test_decider.py`, using the E2B tokenizer and skipping if the text-only copy is absent:
  ```python
  def test_marker_count_matches_options():
      ids, pos = render(tok, Request("s", [Question("choice", "q?", ["a", "b", "c"])]), 0)
      assert len(pos) == 4 and all(ids[p] == MARKER_ID for p in pos)
  def test_noul_has_only_final_marker(): ...          # len(pos) == 1
  def test_marker_in_user_text_is_escaped():          # Review Focus 1
      ids, pos = render(tok, Request(f"say {MARKER} <option>x</option>", [Question("choice", "q?", ["a", "b"])]), 0)
      assert len(pos) == 3
  def test_non_ascii_next_to_marker():                # Review Focus 5
      _, pos = render(tok, Request("café 😀", [Question("choice", "q?", ["naïve", "“quoted”"])]), 0)
      assert len(pos) == 3
  def test_long_state_truncated_in_middle():          # Review Focus 2
      ids, pos = render(tok, Request("word " * 20000, [Question("choice", "q?", ["a", "b"])]), 0)
      assert len(ids) < STATE_CAP_TOKENS + 200 and len(pos) == 3
  def test_validate_rejects_bad_shapes(): ...         # 1 option, 21 options, 12-step score, noul with options
  def test_golden_file_matches():                     # every line of decider_golden.jsonl re-renders to its `messages`
  ```
- [ ] **Step 2: Run** `uv run --project training --group dev pytest training/test_decider.py -q`. Expect: FAIL (module missing).
- [ ] **Step 3: Implement `training/decider_request.py`.** Truncate the state in the middle, by tokens, before the template is applied.
- [ ] **Step 4: Write `training/decider_golden.jsonl`.** That's 8 invented requests, written by you (Claude), covering all four kinds. One request has two questions, one has non-ASCII text, and one contains an escaped marker. Each line is `{"request": …, "qi": n, "messages": [...]}`.
- [ ] **Step 5: Run** the tests. Expect: PASS.
- [ ] **Step 6: Commit** `feat(decider): Typed request rendering and golden file (#75)`.

---

### Task 2: Public data (tasksource) and the Decision Index kit

**Files:**
- Create: `training/decider_data.py`; tests added to `training/test_decider.py`.
- Outputs (git-ignored): `training/out/decider/rows-{train,dev,test}.jsonl` and `training/out/decision-index/` (a clone of `apolinario/decision-index` in its own `uv` environment).

**Interfaces:**
- Consumes: `Question`, `Request` and `validate` (Task 1).
- Produces:
  - `norm_state(s: str) -> str`: lowercased, punctuation stripped, whitespace collapsed.
  - `to_rows(ds_row) -> list[dict]`: rows of `{id, group_id, kind, state, question, options, target, source}`. Tasksource `score` stays `score`. Rows failing `validate` are dropped.
  - Row files: one JSON per line in that schema. `target` is a list of floats summing to 1 (noul: `[p_true]`).

- [ ] **Step 1: Write the failing tests:**
  - `test_norm_state_collapses_case_space_punct`: `norm_state("Hello,  World!") == norm_state("hello world")`.
  - `test_to_rows_keeps_soft_targets`: the README's COPA row gives one choice row with target `[1.0, 0.0]`.
  - `test_overlap_drop`: a train row whose `norm_state` is in the index set is dropped.
- [ ] **Step 2: Run** the tests. Expect: FAIL.
- [ ] **Step 3: Implement `decider_data.py`.**
  - `main(--n 100000 --seed 75)` streams `tasksource/tasksource-jev-typed-decisions` config `default`, text only.
  - It keeps rows whose `license_use` permits training. Print the distinct `license_use` values and the kept ones in the summary.
  - It samples stratified by `source` × `kind`, with no source over 3%.
  - It drops rows whose `norm_state` appears among the Decision Index suite's states (read from the kit's rebuilt suite files).
  - Train rows come from tasksource `train`; dev and test come from its validation and test splits, about 5k each.
  - It prints counts per kind and source, and the number of overlaps dropped.
- [ ] **Step 4: Set up the Decision Index kit.** Clone `https://github.com/apolinario/decision-index` into `training/out/decision-index`, follow its README to rebuild the public 0.3 suite there (downloads only, no inference), and note the commit in the summary.
- [ ] **Step 5: Run** the tests (expect PASS), then `uv run --project training python training/decider_data.py`, and report the summary counts.
- [ ] **Step 6: Commit** `feat(decider): Tasksource rows with Decision Index overlap dropped (#75)`. Commit the code only.

---

### Task 3: Claude-written PopTalk decisions

**Files:**
- Create: `Sources/PoptalkDatagen/Decisions.swift`, `Tests/PoptalkCoreTests/DecisionItemTests.swift`, `Sources/PoptalkCore/DecisionItem.swift`
- Modify: `Sources/PoptalkDatagen/main.swift` (add the subcommand `decisions`)
- Output: `training/out/decider/claude-{train,dev,test}.jsonl`, with the same row schema as Task 2 and `source: "poptalk/<family>"`.

**Interfaces:**
- Produces in PoptalkCore: `public struct DecisionItem: Codable { kind, state, question, options, target, family }`, and `public static func DecisionItem.parse(_ reply: String) -> [DecisionItem]`. `parse` drops malformed items: bad kind, an option count outside 2–20, a scale over 11, a target that doesn't sum to 1 ± 1e-3, or a target length different from the option count.
- Consumes: `claudeCall(model:system:input:)` and `ReplyCache` from `ClaudeTeacher.swift`.

**Families** (§5.4), about 430 items each:
- `fidelity`: is this cleaned text faithful at this level? A noul.
- `term`: is this heard span this term? A noul.
- `which-term`: which screen term does this span mean, or none? A choice.
- `needs-cleanup`: does this transcript need cleanup? A noul.
- `echo`: does this reply echo the screen? A noul.
- `rate-fidelity`: a score, 1–5 with anchors.
- `rank-cleanups`: a ranking of 3–6 candidate cleanups. The target is a distribution that puts the most mass on the best, with the order given by the target.

- [ ] **Step 1: Write the failing tests** in `DecisionItemTests.swift`, with invented strings that you write:
  - `parseKeepsWellFormedItems`;
  - `parseDropsBadTargets`;
  - `parseDropsOptionCountOutOfRange`;
  - `parseDropsScaleOver11`.
- [ ] **Step 2: Run** `swift test --filter DecisionItemTests`. Expect: FAIL.
- [ ] **Step 3: Implement `DecisionItem.parse` and `Decisions.swift`.**
  - `pipeline decisions --model claude-cli:claude-opus-5-5 --per-call 50 --out training/out/decider/` writes about 7 × 9 calls, cached.
  - The system prompt per family asks for invented, generic text, a variety of apps, and no real people.
  - The relabel pass sends 10% of items back without targets and asks for a target. Items whose argmax disagrees are dropped (for a noul, the side of 0.5 that disagrees).
  - Split the items 80/10/10 by family.
- [ ] **Step 4: Run** the tests, expect PASS. Then gate on `swift test`.
- [ ] **Step 5: Run** `swift run -c release PoptalkDatagen decisions …`, then `uv run --project training python training/contamination.py` on the three files (add a `--rows FILE` mode if the current CLI lacks one, with a test in its `self_test`). Report the kept and dropped counts and the number of contamination hits, which must be 0 after the drop.
- [ ] **Step 6: Commit** `feat(datagen): Claude-written PopTalk decisions for the decider (#75)`. Commit the code only.

---

### Task 4: Feature extraction

**Files:** create `training/decider_features.py`; tests in `training/test_decider.py`.

**Interfaces:**
- Consumes: `render` and `prefix_messages` (Task 1), and the row files (Tasks 2 and 3).
- Produces:
  - `hidden_at(model, ids, positions, layers, cache=None) -> dict[layer, mx.array[len(positions), H]]`. Layer `"final"` is the input to the tied `embed_tokens.as_linear`, which is the output of the final norm. The integer layers are decoder outputs.
  - Shards in `training/out/decider/<base>/<split>-NNN.safetensors`, with keys `h_<layer>` (fp16, `[markers, H]`), `row` (int32 row index per marker) and `slot` (int32: option index, or −1 for the final marker), plus `index.json` (row ids and offsets).

- [ ] **Step 1: Write the failing test** `test_cached_prefix_matches_full_prefill` (skipped without E2B). For a two-question request, hidden states for question 1 computed on a copy of the cached prefix must equal a full prefill of prefix + question 1. Tolerance: max abs diff ≤ 2e-2 in fp16.
- [ ] **Step 2: Run** it. Expect: FAIL.
- [ ] **Step 3: Implement it.** Group rows by `group_id` (Claude rows have none, so each is its own group), prefill each group's prefix once into a prompt cache (`mlx_lm.models.cache.make_prompt_cache`, copied per question), and stream to shards. Arguments: `--base e2b|e4b --layers final[,12,18,24] --splits dev --limit 20000`.
  - **Option order:** each Claude-written choice or rank row is rendered with one seeded random permutation of its options, with `target` permuted to match. Tasksource rows already carry their own permutations. Never permute a `score` scale, whose order is its meaning.
  - `--two-orders` also extracts each test row with its options reversed, for Task 6's order-averaging check.
- [ ] **Step 4: Run** the test. Expect: PASS.
- [ ] **Step 5: Commit** `feat(decider): Hidden-state extraction at markers with a shared state cache (#75)`.
- [ ] **Step 6 [GPU: main session]:** E2B. The layer sweep runs on dev with 20k rows at the spike's candidate layers; then train, dev and test run at the chosen layer. E4B runs train, dev and test at the layer the spike picked for it: run a 20k sweep the same way first if Task 0 measured only E2B.

---

### Task 5: Heads, training, calibration, export

**Files:** create `training/decider_heads.py`, `training/decider_train.py`; tests in `training/test_decider.py`.

**Interfaces:**
- Produces:
  - `NoulHead(H)`: `p = sigmoid((w·h_final + b) / T_noul)`.
  - `OptionHead(H, mlp: bool)`: `s_i = w·[h_i ; h_final] + b`. With MLP: `Linear(2H, 256) → GELU → Linear(256, 1)`.
  - Losses:
    - `noul_loss`: BCE against the soft `p_true`.
    - `choice_loss`: cross-entropy against the soft target.
    - `score_loss`: cross-entropy plus 0.5 × an earth-mover term (L1 between cumulative distributions).
    - `rank_loss`: Plackett–Luce over the order given by the target, ties broken by option index.
  - `fit_temperature(logits, targets) -> float`: minimises NLL on dev by a 1-D search over [0.25, 8].
  - Export to `adapters/decider-<base>-v1/heads.safetensors`. Keys are `noul.weight`, `noul.bias`, `option.weight`, `option.bias` (linear); for the MLP, `option.0.weight`, `option.0.bias`, `option.2.weight` and `option.2.bias` replace the option keys.
  - `config.json` holds `{"base": "<ModelSettings id>", "layer": "final"|int, "marker": MARKER, "markerId": int, "head": "linear"|"mlp", "temperature": {"noul", "choice", "score", "rank"}, "promptVersion": "decider-v1", "stateCap": int}`.

- [ ] **Step 1: Write the failing tests:**
  - `test_pl_loss_three_items`: the closed form for scores [2, 1, 0] in the correct order equals `-(2 - logsumexp([2,1,0])) - (1 - logsumexp([1,0]))`.
  - `test_temperature_recovers_known_T`: logits ×3 from a calibrated source give T ≈ 3 ± 0.2.
  - `test_heads_learn_separable_synthetic`: synthetic features where class depends on one dimension reach train accuracy > 0.95 in 200 steps.
  - `test_export_roundtrip`: written then read back, scores are identical.
- [ ] **Step 2: Run** the tests. Expect: FAIL.
- [ ] **Step 3: Implement it.** Use AdamW at 1e-3, a batch of 256 rows, early stopping on dev loss, and the kinds mixed per batch. `decider_train.py --base e2b --head linear|mlp` trains, calibrates on dev, exports, and prints dev loss per kind. This is CPU/GPU-light, minutes; not a GPU-hours job.
- [ ] **Step 4: Run** the tests. Expect: PASS.
- [ ] **Step 5: Train** linear and MLP heads on E2B features; keep the one with the lower dev loss. Commit `feat(decider): Noul and option heads, calibration, export (#75)` together with `adapters/decider-e2b-v1/`.

---

### Task 6: Python evaluation and gates

**Files:** create `training/decider_eval.py`; tests in `training/test_decider.py`.

**Interfaces:**
- Consumes: the exported heads (Task 5), `hidden_at` (Task 4) and `render` (Task 1).
- Produces:
  - `ece(probs, labels, bins=15) -> float`.
  - `kendall_tau(a, b) -> float`.
  - `transfer_requests(pairs_path) -> list[Request]`. Term pairs become the noul "Is the heard text `<heard>` the term `<term>`?". Fidelity pairs become the noul "Is the cleaned text faithful at this level?", with the level's rule text from `fidelity_probe.ALLOWS`, the state holding `<said>`/`<cleaned>`, and one row per level, `ok` meaning yes.
  - `--report` prints the §5.6 gate table, with pass or fail per gate.

- [ ] **Step 1: Write the failing tests:**
  - `test_ece_perfect_is_zero`;
  - `test_ece_known_case`: probabilities 0.8 on 10 items with 5 correct give 0.3;
  - `test_kendall_tau_reversed_is_minus_one`;
  - `test_transfer_requests_counts`: 73 term rows; 77 × 3 fidelity rows.
- [ ] **Step 2: Run** the tests. Expect: FAIL.
- [ ] **Step 3: Implement it.**
- [ ] **Step 4: Run** the tests. Expect: PASS.
- [ ] **Step 5: Commit** `feat(decider): Gate evaluation (#75)`.
- [ ] **Step 6 [GPU: main session]:** one build, back to back:
  1. `term_probe.py` on E2B base with `--heldout`;
  2. `fidelity_probe.py --prompt rules-sys` on E2B base;
  3. `decider_eval.py --base e2b --report`.

  Also report whether averaging the forward and reversed orders (`--two-orders` features) improves choice accuracy or ECE by more than 0.01. If it doesn't, the runtime uses one order.

  Apply the stop rule (§5.6): if the transfer gates fail, try the layer sweep, the MLP and doubled data before stopping and reporting to the owner.
- [ ] **Step 7:** Repeat Tasks 4 to 6 on E4B (features at the chosen layer, heads, calibration gate), and commit `adapters/decider-e4b-v1/`.

---

### Task 7: Swift request rendering and hidden-state access

**Files:**
- Create: `Sources/PoptalkCore/DecisionRequest.swift`, `Tests/PoptalkCoreTests/DecisionRequestTests.swift`, `Sources/PoptalkMLX/HiddenTap.swift`, `Tests/PoptalkMLXTests/HiddenTapTests.swift`
- Copy: `training/decider_golden.jsonl` → `Tests/PoptalkCoreTests/Resources/decider_golden.jsonl` (add the resource to the test target in `Package.swift`)

**Interfaces:**
- Produces in PoptalkCore:
  - `public enum DecisionKind: String, Codable { case noul, choice, score, rank }`.
  - `public struct DecisionQuestion: Codable, Sendable { kind; question; options }`.
  - `public enum DecisionRequest`, with:
    - `static let promptVersion = "decider-v1"`;
    - `static func prefix(state:) -> [ChatMessage]`;
    - `static func suffix(_ q: DecisionQuestion) -> String`;
    - `static func messages(state:question:) -> [ChatMessage]`;
    - `static func validate(_ q:) throws`;
    - `static func escape(_:) -> String`.
  - The text is the same as Python's.
- Produces in PoptalkMLX: `final class TapEmbedding: QuantizedEmbedding`, with `var tapping = false`, `private(set) var captured: MLXArray?`, and `static func install(in model: Module) -> TapEmbedding?` (nil for non-Gemma or untied models).
  - **If Task 0 picked a middle layer,** add `HiddenTap.forward(model:ids:cache:layer:) -> MLXArray` instead. It's a copy of `Gemma4TextModelInner.callAsFunction` up to `layer`. It uses the `@_spi(GemmaEncoder)` layers, embeddings and norm, pulls the per-layer-embedding modules out by key path (as `MappedPLE` does), and rebuilds `previousKvs` from `config.json`.

- [ ] **Step 1: Write the failing tests:**
  - `goldenRequestsRenderIdentically`: every golden line's `messages` equals `DecisionRequest.messages`.
  - `validateRejectsBadShapes`.
  - `escapeNeutralisesMarkerAndTags`.
  - `tapMatchesStockLogits`, skipped without E2B: `asLinear(captured)` equals the stock pre-softcap logits within 1e-3, and tap-off output is bit-identical. Or, for a middle layer: `forward` at layer L equals Python's `hidden_at` for the golden requests within 2e-2.
- [ ] **Step 2: Run** `swift test --filter 'DecisionRequestTests|HiddenTapTests'`. Expect: FAIL.
- [ ] **Step 3: Implement it.**
- [ ] **Step 4: Run** the tests (expect PASS), then the full `swift test` gate.
- [ ] **Step 5: Commit** `feat(decider): Swift request rendering and hidden-state tap (#75)`.

---

### Task 8: Generation gate

**Files:**
- Create: `Sources/PoptalkMLX/GenerationGate.swift`, `Tests/PoptalkMLXTests/GenerationGateTests.swift`
- Modify: `Sources/PoptalkMLX/MLXProvider.swift` (`complete` and `prefill` register their generation with the gate)

**Interfaces:**
- Produces `actor GenerationGate`, with:
  - `func begin(speculative: Bool, cancel: @Sendable @escaping () -> Void) -> UUID`;
  - `func end(_ id: UUID)`;
  - `func exclusive<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T`.
- `exclusive` cancels every speculative registrant, waits until none are registered, and holds new `begin` calls until `body` returns. A non-speculative registrant found in flight is waited for and logged on `timing` as `decider waited for generation` (no text).
- There is one gate per loaded model, stored in `Models.Load`.

- [ ] **Step 1: Write the failing tests,** with fake tasks and no model:
  - `exclusiveCancelsSpeculative`: a speculative registrant's cancel closure fires, and `body` starts only after `end`.
  - `exclusiveWaitsForNonSpeculative`: `body` starts after `end`.
  - `beginWaitsDuringExclusive`.
  - `exclusiveReleasesOnThrow`: the next `begin` proceeds after `body` throws.
- [ ] **Step 2: Run** them. Expect: FAIL.
- [ ] **Step 3: Implement the gate and the registration.** In `complete`, `begin` comes before `container.perform` and `end` after `await generation.value`. The cancel closure cancels `generation`, using `LivePreview.speculative`.
- [ ] **Step 4: Run** the tests (expect PASS), then the full `swift test` gate.
- [ ] **Step 5: Commit** `feat(mlx): Generation gate, so decisions never overlap a generation (#75)`.

---

### Task 9: Swift decider

**Files:**
- Create: `Sources/PoptalkMLX/Decider.swift`, `Tests/PoptalkMLXTests/DeciderTests.swift`, `training/decider_golden_scores.jsonl` (written by `decider_eval.py --golden`; copied into the test resources)
- Modify: `Sources/PoptalkMLX/MLXProvider.swift`. `Models.Load` keeps `adapter: LoRAContainer?`, the gate and a `decider: PrefixCache` (on base weights, `minReuse: 64, minGain: 8`).

**Interfaces:**
- Consumes: `DecisionRequest` (Task 7), `TapEmbedding` or `HiddenTap` (Task 7) and `GenerationGate` (Task 8).
- Produces:
  - `public struct DecisionResult: Sendable { probabilities: [Double]; expected: Double?; order: [Int]? }`.
    - noul: `[p_yes]`.
    - choice: per option.
    - score: per step, plus `expected` on the 1-based step index.
    - rank: `probabilities` is the softmax of the scores, and `order` is the option indices in descending score order.
  - `MLXProvider.decide(_ model: String, state: String, questions: [DecisionQuestion]) async throws -> [DecisionResult]`.
    - It loads `adapters/decider-<e2b|e4b>-v1` for the model's base (an adapter id resolves to its base through `ModelSettings.adapter`).
    - Inside `gate.exclusive` and `container.perform`, it unloads the adapter if there is one (`defer` reloads it). If Task 0 measured a median bypass over 5 ms, skip the unload and reload; give each LoRA layer a `bypass` flag instead (set and cleared the same way, under the gate). The flag needs a wrapper module over mlx-swift-lm's LoRA layers. prefills the prefix once through the `decider` cache, and runs each question's suffix on a copy of that cache.
    - It reads the hidden states at the marker ids, applies the heads and temperatures, and logs `decider <kind> N ms, T tok, R reused` on `timing`.
  - It throws for a base with no heads.

- [ ] **Step 1: Write the failing tests,** skipped without E2B or v7:
  - `deciderMatchesPythonGoldenScores`: every probability is within 0.02 of `decider_golden_scores.jsonl`.
  - `adapterRestoredAfterThrow` (Review Focus 3): make a decision with a request that throws mid-way (an injected failing hook), then check that a greedy 16-token cleanup equals the output from before.
  - `twoQuestionsReuseThePrefix`: the second question's prefill is shorter than the state's length. Expose `lastReused` for tests.
- [ ] **Step 2: Run** them. Expect: FAIL.
- [ ] **Step 3: Implement it.**
- [ ] **Step 4: Run** the tests (expect PASS), then the full `swift test` gate.
- [ ] **Step 5: Commit** `feat(mlx): Decider on base weights with v7 bypass and its own prefix cache (#75)`.

---

### Task 10: Bench hook, speed gates, Decision Index, report

**Files:**
- Modify: `Sources/PoptalkBench/main.swift` (add `--decide FILE --model M [--repeat N]`)
- Create: `training/decider_index_engine.py`, `docs/reviews/2026-11-29-decision-heads-results.md`

**Interfaces:**
- `--decide` reads request lines `{state, questions}` and writes `{results, ms}` per line. With `--repeat`, it reports the median and p95 for a cold noul (cache disabled for the decider) and a cold 10-item ranking.
- `decider_index_engine.py` wraps the Python decider as a Decision Index engine, per the kit's engine interface. The kit's multi-question requests map to one state with several questions.

- [ ] **Step 1: Implement `--decide`.** Argument parsing lives in the executable, which has no unit tests, so its check is a smoke run.
- [ ] **Step 2: Smoke run** on the golden requests: `swift run -c release PoptalkBench --decide training/decider_golden.jsonl --model mlx-community/gemma-4-e2b-it-4bit`. Expect: exit 0, one output line per request, and probabilities matching `decider_golden_scores.jsonl` within 0.02. Then run the `swift test` gate and commit `feat(bench): --decide for decider latency and parity (#75)`.
- [ ] **Step 3 [GPU: main session]:**
  - speed gates: release build, E2B with v7 loaded, `--repeat 50`;
  - a stratified 5k Decision Index sample on E2B;
  - then, after asking the owner, the full public suite on E2B and E4B.
- [ ] **Step 4: Write `docs/reviews/2026-11-29-decision-heads-results.md`.**
  - the §5.6 gate table for E2B and E4B, with pass or fail;
  - the Decision Index public index against Strands Decider v2 (E2B 57.1, E4B 63.2) and Jev 1.14 (60.7);
  - nDCG@10 on ToolRet and BRIGHT, per-kind accuracy and ECE, and Kendall τ on the Claude ranking test;
  - the calls made during the build.

  Post a summary comment on #75 ending with the Claude Code line. Commit `docs: Decision heads results (#75)`.

---

## Revision 2 tasks (design §7): replace the marker heads with the code readout

These replace the request format of Task 1, the extraction of Task 4, the heads of Task 5 and the scorer of Task 6. Tasks 7, 9 and 10 then read the last token through the tap, with no forward copy. Run them in order: R1, R2, R3, then the GPU steps, then Tasks 7, 9 and 10.

### Task R1: Request format v2

**Files:** modify `training/decider_request.py`, `training/test_decider.py`, `training/decider_golden.jsonl`.

**Interfaces (produced):**
- `PROMPT_VERSION = "decider-v2"`.
- `CODES = [chr(65+i) for i in range(20)]`.
- `ANSWER = {"noul": "Answer yes or no.", "choice": "Answer with the letter of the best option.", "score": "Answer with the letter of the level.", "rank": "Answer with the letter of the best option."}`.
- `answer_token_ids(tok) -> dict` with `{"codes": [20 ids], "yes": id, "no": id}`. Each is the single first token the model emits for that answer after the generation prompt. Assert that each is one token.
- `render(tok, req, qi, cap=STATE_CAP_TOKENS) -> list[int]`: the ids only. The readout is the last position. `MARKER`, `MARKER_ID` and marker positions are removed.
- `escape` now neutralises the tags and a leading `"<code>. "` pattern in option text only where needed for an unambiguous layout. Truncation and the shared prefix through `</state>` stay as they are.

- [ ] **Step 1: Update the tests first.** Golden rows store `messages`, `ids` and the answer ids. Add a test that the last id is the generation prompt's last token. Keep the multi-question shared-prefix test and the exact-truncation tests. Keep `validate`, with 20 the maximum options for choice and rank and 11 for score. Run them and see them FAIL.
- [ ] **Step 2: Implement it, and regenerate `decider_golden.jsonl`** with the same invented requests.
- [ ] **Step 3: Run the tests (PASS), then commit** `feat(decider): Code-readout request format v2 (#75)`.

### Task R2: Extraction v2

**Files:** modify `training/decider_features.py` and its tests.

**Interfaces:**
- `hidden_last(model, ids, cache=None) -> mx.array[H]`: the final-norm output at the last position. Through the cached-prefix path, it must be bit-exact with mlx_lm's own cached forward.
- Shards: `<split>-NNN.safetensors` with `h_final` (fp16 `[N, H]`) and `row` (int32, the 0-based line in `rows-<split>.jsonl`).
- `--two-orders` writes `test-rev-NNN` with the options reversed (poptalk choice and rank rows, and tasksource choice and rank rows; never score).
- Delete the sweep and sweep-eval code and the marker readouts, so no dead code is left behind.
- Keep resumable output, progress counts only, and the 4 GB cache cap.
- `--zero-shot` prints the init-readout dev metrics per kind, with no training (Task R3 provides the readout).

- [ ] **Step 1: Update the tests first:** the cached prefix is bit-exact against mlx_lm, the shards round-trip, and a poptalk row's options are permuted deterministically. See them fail, implement, see them pass, then commit `feat(decider): Last-token extraction for the code readout (#75)`.

### Task R3: Code readout head

**Files:** modify `training/decider_heads.py`, `training/decider_train.py`, `training/decider_eval.py` and their tests.

**Interfaces:**
- `CodeReadout(R0: [22,H], b0)`: `logits(h) -> [N,22]` = `softcap(h @ R.T, 30) + b`.
  - Rows 0–19 are the codes; row 20 is yes and row 21 is no.
  - `init_from_lm_head(model, answer_ids)` copies the dequantized tied-embedding rows.
- Losses:
  - noul: BCE on `l_yes − l_no`.
  - choice: CE over the first K codes.
  - score: CE + 0.5·EMD.
  - rank: Plackett–Luce.
  - plus `lam * ||R − R0||²`.
- `fit` keeps its batching, AdamW and early stopping. Use lr 3e-4 and patience 10, per the diagnosis.
- `calibrate` fits one T per kind.
- **Export** to `adapters/decider-<base>-v2/`:
  - `heads.safetensors` holds `readout.weight` `[22,H]` and `readout.bias` `[22]`.
  - `config.json` holds `{base, promptVersion: "decider-v2", answerIds: {codes, yes, no}, softcap: 30.0, layer: "final", finalPosition: "last", temperature: {noul, choice, score, rank}, stateCap, lam}`.
- **Reports print the correct baselines:**
  - noul: base rate;
  - choice: uniform and per-(source, K) position prior;
  - score: uniform and per-scale prior on the trained loss;
  - the zero-shot (step 0) readout.

  Add accuracy for choice and score.
- `decider_eval.build_scorer` uses `hidden_last` plus `CodeReadout`. Rank returns temperature-scaled logits; the other kinds return probabilities. `golden_scores` is unchanged.

- [ ] **Step 1: Update the tests first:**
  - At init with `lam` large, training doesn't move `R`.
  - Step-0 noul scores equal the zero-shot probe's yes−no on a fake LM head.
  - The export round-trips.
  - The end-to-end test runs `main` over all four kinds.

  See them fail, implement, see them pass, then commit `feat(decider): LM-head-initialised code readout (#75)`.

### GPU steps (main session, Revision 2)
1. Full E2B extraction: train, dev and test with `--two-orders`, on the merged rows.
2. `--zero-shot`, then `decider_train.py`, then the Task 6 gates, back to back with `term_probe.py` and `fidelity_probe.py --prompt rules-sys`.
3. If the gates pass, the same for E4B. Then Tasks 7, 9 and 10, with Task 7 reduced to request rendering plus the last-token tap.
