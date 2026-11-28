# Decider spike results (#75)

Task 0 of the decision-heads plan (`docs/plans/2026-11-29-decision-heads.md` §6). The spike code was on a throwaway branch and was not merged. This file is all that was kept.

## Decisions

| Question | Result |
|---|---|
| v7 bypass, `unload(adapter:)` + `load(adapter:)` | median **25.6 ms**, p95 **26.1 ms** (an earlier run: 26.5 / 30.0). Over the ~5 ms design bar and the ~20 ms kill bar. |
| v7 bypass, per-layer flag (`QLoRALinear.loraEnabled`, layer list cached) | off + on: median **0.001 ms**, p95 0.001 ms. Bit-identical to base when off and to v7 when on. **This fixes the bypass.** |
| Final-hidden-state tap | **Pass.** Max abs diff 0.0 on both checks (bit-identical). |
| Held-out AUC per layer (final marker, L2 1e-2) | 12: **0.989**, 18: **0.989**, 24: 0.977, final: 0.954 |
| Chosen layer | **12** (best; final is 0.036 below it, outside the 0.01 band). 18 is tied within noise. |
| Verdict | **Go.** No kill criterion holds (see below). |

## 1. Bypass timing

E2B base is loaded from the text-only copy, and v7 is loaded on it with `LoRAContainer.from(directory:)` and `model.load(adapter:)`, as `MLXProvider.Models.get` does. This is a release build (`swift build -c release`) and each round runs inside one `container.perform`. There are 20 rounds.

| Run | unload + load | unload alone | load alone |
|---|---|---|---|
| Run 1 | median 26.469, p95 30.030, max 33.282 ms | median 11.677, p95 14.203 ms | median 14.761, p95 17.340 ms |
| Run 2 | median 25.575, p95 26.101, max 26.291 ms | median 11.221, p95 11.487 ms | median 14.319, p95 14.606 ms |

The first round is no slower than the median in run 1, and in run 2 it is the max at 26.3 ms. Both halves rebuild modules: `unload` puts each layer back through `reverted()` and `update(modules:)`, and `load` rebuilds the adapter layers and runs `update(parameters:verify:)`. The logits after the 20 rounds are bit-identical to v7's before them, and unloaded logits are bit-identical to base. v7 and base differ by up to 16.9 in max abs logit.

**The per-layer flag is already in the pinned mlx-swift-lm (3.33.0).** `QLoRALinear` has `public var loraEnabled`, and with it off `callAsFunction` returns the base output before the LoRA matmuls. v7 on E2B has 80 LoRA layers, all of them `QLoRALinear`: the last 16 layers, which are all KV-shared, have no k/v projections, so 16 × 5.

| Toggle (off then on) | Time |
|---|---|
| over a cached `[LoRALayer]` list | median 0.001 ms, p95 0.001 ms, max 0.002 ms |
| `Module.setLoRAEnabled(_:)` (walks `namedModules()` each call) | median 1.879 ms, p95 1.947 ms |

Logits with the flag off are bit-identical to base (max abs diff 0.0). With it back on, they are bit-identical to v7 (0.0), checked twice. So the decider should cache the layer list once per load and flip `loraEnabled` under the decider lock, as §5.5 already allows. It should not use unload/load.

## 2. Final-hidden-state tap (Swift)

`TapEmbedding` subclasses `QuantizedEmbedding` with the same weight, scales, biases, group size, bits and mode, and is swapped in at `language_model.model.embed_tokens`. When `tapping` is set, `asLinear(_:)` stores its input and returns `x[.ellipsis, ..<1]`. The test prompt is 22 tokens on E2B base. The stock logits are `[1, 22, 262144]` bf16, and the captured state is `[1, 22, 1536]` bf16, which covers every position, not just the last.

| Check | Result |
|---|---|
| softcap(stock `asLinear`(captured)) vs stock logits | max abs diff **0.0**, bit-identical |
| tap off vs stock model | bit-identical, max abs diff **0.0** |

The check compares after the softcap, because the stock pre-softcap logits aren't reachable from outside. The softcap is the same compiled `tanh(x / 30) * 30` as `Gemma4Fusions`, so equal outputs from the same op on the same weights mean the captured input is the stock final-norm output.

## 3. Layer read (Python)

The manual forward mirrors mlx-lm's `Gemma4TextModel.__call__`: the embedding with its scale, the per-layer inputs (get and project), the masks, and the `previous_kvs` sharing map. It reads the outputs of `layers[12]`, `layers[18]` and `layers[24]` (0-based), plus `norm(layers[34] output)` ("final"). Against `model.language_model(x)` on one 90-token noul prompt, the max abs logit diff is **0** and the argmax is equal.

Each pair is rendered with `decider_request.render` as one noul. The state holds the heard text and the term, and the question asks whether the heard text is the term. Features are taken at two positions:
- the **final marker** (`marker_positions[-1]`), which the noul head reads (§5.2);
- the **last prompt token**, 5 tokens later, after the chat template's `<turn|>\n<|turn>model\n`.

The logistic regression is numpy gradient descent: 500 steps, learning rate 0.1, L2 as listed. It is fitted on `term_pairs.jsonl` (n = 60, 28 positive), with features standardised on the fit set. Held-out AUC is on `term_pairs_heldout.jsonl` (n = 73, 33 positive). Fit-set AUC is 1.000 everywhere.

**Final marker** (held-out AUC):

| L2 | 12 | 18 | 24 | final |
|---|---|---|---|---|
| 1e-3 | 0.9909 | 0.9886 | 0.9758 | 0.9538 |
| 1e-2 | 0.9894 | 0.9886 | 0.9773 | 0.9538 |
| 1e-1 | 0.9871 | 0.9894 | 0.9803 | 0.9553 |

**Last prompt token** (held-out AUC):

| L2 | 12 | 18 | 24 | final |
|---|---|---|---|---|
| 1e-3 | 0.9697 | 0.9894 | 0.9924 | 0.9856 |
| 1e-2 | 0.9682 | 0.9902 | 0.9939 | 0.9848 |
| 1e-1 | 0.9689 | 0.9909 | 0.9947 | 0.9841 |

Bootstrap of AUC(layer) − AUC(final) over held-out rows (1000 resamples, L2 1e-2), mean and 95% interval:

| Position | 12 | 18 | 24 |
|---|---|---|---|
| final marker | +0.036 [+0.001, +0.083] | +0.035 [+0.009, +0.071] | +0.024 [+0.001, +0.056] |
| last token | −0.017 [−0.050, +0.008] | +0.005 [−0.005, +0.021] | +0.009 [+0.000, +0.025] |

For reference, the zero-shot `term_probe.py` on E2B base scored 0.978 held-out.

## Layer decision

By the brief's rule, at the final marker the head reads, with L2 1e-2:
- the best layer is 12 (0.9894), with 18 at 0.9886;
- final (0.9538) is 0.036 below it, and the bootstrap interval excludes 0;
- so the layer is **12**, and Task 7 copies the forward pass to layer 12.

That is no extra work over the design: §5.5 already plans the copied forward. It also means a decision prefill can stop after 13 of 35 layers. Layer 12 comes before the KV-shared layers (15 to 34), so the shared-KV map isn't needed up to it.

18 is statistically tied with 12, and it is the steadier of the two across L2. Task 7's 20k-row dev split (§5.2) should settle 12 against 18. Neither choice changes the build.

## Verdict: go

- **Bypass over ~20 ms and no per-layer flag:** does not hold. Unload/load costs ~26 ms, but the existing `loraEnabled` flag costs ~1 µs and is exact.
- **Copied forward can't match mlx-lm:** does not hold. The Python manual forward matches exactly. The Swift tap is bit-identical, but this spike did not copy the Swift forward to a middle layer; that is Task 7.
- **Best held-out AUC below 0.90 at every layer:** does not hold. The best is 0.991 (layer 12, L2 1e-3), above the 0.978 zero-shot probe.

## Concerns

- The layer choice depends on the position. At the final marker, middle layers clearly beat final (+0.035). At the last prompt token, final is within 0.01 of the best (0.985 against 24's 0.994), and there the tap alone would do, with no forward copy. The design reads the final marker, so the layer is 12. If the request format ever moves the read to the last token, redo this check.
- The held-out set is small (73 rows, 1320 positive-negative pairs). Differences under ~0.02 AUC are inside the bootstrap noise, so 12 against 18 against 24 is unresolved.
- The Swift tap reads only the final norm. A middle layer needs the copied forward (Task 7), and its match against mlx-lm in Swift is still untested. The Python mirror matching exactly is strong evidence that the structure is right.
- `setLoRAEnabled(_:)` walks the whole module tree (~1.9 ms). The decider should cache the layer list per load and rebuild it if the adapter is ever reloaded.
