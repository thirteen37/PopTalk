# LoRA fine-tuning practices for small Gemma, applied to the E2B adapter recipe

Research review, 2026-12-10. Sources are primary where possible (papers, Google/Unsloth/mlx-lm docs and the installed
mlx_lm 0.32.2 source). "Verified" means checked in code or in an adapter file here; "unverified" means read in a
secondary source only, or taken from a paper's full text that this review did not open.

Recipe under review: `mlx-community/gemma-4-e2b-it-4bit`, `mlx_lm.lora`, mask_prompt, last 16 of 35 layers, keys
q,k,v,o,gate,up,down, rank 16, scale 2.0, dropout 0, batch 1 x accumulation 4, Adam (mlx_lm's default, no weight
decay, no clipping), lr 1e-4 cosine to 1e-6, warmup 10, one pass over ~6,300 rows. One run is about 70 min (the
`lora-v7.yaml` comment, 6,016 iterations); a full bench pass is roughly 15-20 min (estimated from result-file
timestamps).

## What to change in our recipe

Ranked by expected value per GPU hour. GPU costs are for this Mac.

| # | Change | Expected effect | GPU cost | Evidence |
|---|---|---|---|---|
| 1 | Fix the seed plumbing in `training/lora_ordered.py`, and split the init seed from the order seed | Seed experiments mean what they say | None | Strong (verified in code, below) |
| 2 | Judge recipes on 3 seeds per arm. Score each case by its pass fraction across seeds, run each case once instead of 3 times, add a teacher-forced log-prob margin, and use paired tests | Separates a real 1-2% gain from the ~4% of cases that flip between seeds | 3 runs per arm, ~3.5 h | Strong for the method, medium for the exact thresholds |
| 3 | Soup the seeds: average the products B·A across 3 seed runs (exact as a rank-48 concat, or SVD back to rank 16) | Removes much of the per-seed coin-flip on near-tie cases, with one adapter shipped | Reuses #2's runs, plus minutes of CPU | Medium: soups work for full fine-tunes, and LoRA merging must use B·A; a seed soup of LoRAs is untested here |
| 4 | Move the adapter onto the layers that make the K/V: `num_layers: 22` (layers 13-34) or 35 | Lets the adapter change how the prompt and screen context are encoded. Today it cannot | ~1.3x (22) to ~2x (35) per run (estimate); more unfused decode cost; the format adapter must be retrained to the same shape | Strong that today's adapter has no K/V LoRA (verified); medium that the change helps |
| 5 | Train longer on the same rows: 2 epochs, or one pass over the whole pool instead of 40% | Pushes near-tie cases further from the decision boundary, which may lower seed sensitivity | ~2x per run | Mixed: helps stability in BERT-era work; multi-epoch hurt in one LoRA instruction study |
| 6 | Add narrow skills as matched contrastive pairs, and screen new rows by current-adapter loss before training | Fewer over-generalisations like the "X absent → do nothing" break; less effort spent on rows the model already gets right | None (data only) | Medium |
| 7 | Leave rank, scale, LR, dropout and weight decay as they are, and don't adopt rsLoRA, LoRA+ or DoRA now | Not where the noise comes from | None | Medium |

### 1. The hash-ordered trainer ignores the seed (verified)

`lora_ordered.py` keys each batch on `sha256(f"{seed}:{epoch}:{text}")`. But mlx_lm 0.32.2's `trainer.train` calls
`iterate_batches(dataset=..., batch_size=..., max_seq_length=..., loop=True, comm_group=world)` without `seed`
(`tuner/trainer.py` ~line 276), so `seed` is always `None`. Every run through `lora_ordered.py` gets the same order,
whatever its config seed. `test_lora_ordered.py` passes `seed=` directly, so it does not catch this. The config
seed still reaches `mx.random.seed` (`lora.py` `train_model`), and that seeds the LoRA A init.

The upshot: if the "different data order" pair went through `lora_ordered.py`, the two runs had the same order and
differed only in A's init. In plain `mlx_lm.lora`, one `seed` sets both `np.random.seed` (order) and
`mx.random.seed` (init). Dodge et al. found that init and order each account for a comparable share of fine-tuning
variance ([arXiv 2002.06305](https://arxiv.org/abs/2002.06305)). Fix: pass `args.seed` (or a separate `order_seed`)
into the wrapped `iterate_batches`, and add an `init_seed`. Then the two sources of noise can be measured separately.

## 1. Gemma-specific gotchas

- **KV sharing makes the current adapter read-only over the context (verified).** E2B has 35 layers with
  `num_kv_shared_layers: 20` (the HF cache `config.json`). In mlx_lm's `gemma4_text.py`, layers 15-34 have no
  `k_proj`/`v_proj` (`has_kv = layer_idx < 35 - 20`). They reuse the K/V of layer 13 (the last sliding layer) and
  layer 14 (the last full layer) through `previous_kvs`. `linear_to_lora_layers` matches keys by name and skips
  missing ones silently. The v7 adapter holds 160 tensors on layers 19-34, for q, o, gate, up and down only, with no
  k or v. So everything trained sits downstream of frozen K/V: the adapter can change which context it attends to
  and what it does with it, but not how the transcript, screen text or selection are encoded. Prompt-position hidden
  states in layers 19-34 feed nothing, because later layers read layer 13/14's K/V. Google's model card confirms
  35 layers with a 512-token sliding window and per-layer embeddings for E2B
  ([model card](https://ai.google.dev/gemma/docs/core/model_card_4)). Unsloth documents the same KV sharing
  (`num_kv_shared_layers` 20 for E2B, 18 for E4B) ([Unsloth Gemma 4](https://unsloth.ai/docs/models/gemma-4/train)).
  A community write-up warns that PEFT/LoRA target lists silently match only some layers on Gemma 4
  ([gemma4-lora-traps](https://huggingface.co/SubMaroon/gemma4-lora-traps); it covers 26B-A4B, not E2B).
  Recommendation 4 follows from this. Layer 13's sliding window also means sliding shared layers see only the last
  512 tokens of a long screen context.
- **The shared layers have double-wide MLPs (verified).** `use_double_wide_mlp: true`: the adapter's
  `gate/up/down` on layers 15-34 are 1536↔12288. Most of today's LoRA parameters sit there. That fits
  Thinking Machines' finding that MLP LoRA does most of the work
  ([LoRA Without Regret](https://thinkingmachines.ai/blog/lora/)).
- **Chat template and system role.** Gemma 4 has a native `system` turn (`<|turn>system ... <turn|>`). Gemma 1-3 put
  system text in the first user turn. Turns end with `<turn|>`
  ([Gemma prompt formatting](https://gemma.ai/get-started/prompt-formatting/)). The local `chat_template.jinja`
  trims the system content (`| trim`), adds `<|think|>` only when `enable_thinking`, and the generation prompt is a
  bare `<|turn>model\n` (verified). mlx_lm's mask_prompt offset renders `messages[:-1]` with
  `add_generation_prompt=True` (`tuner/datasets.py`), so the trained span is the reply plus `<turn|>`, as it should
  be. `generation_config.json` lists EOS ids 1, 106 and 50. The app renders through the same jinja with
  `enable_thinking: false` (`DecisionPrompt.swift`). Keep it that way: any hand-built prompt string is a train/infer
  mismatch risk.
- **Empty thought channel.** Google recommends adding an empty `<|channel>thought<channel|>` to non-thinking training
  prompts only for 26B-A4B and 31B ([prompt formatting](https://gemma.ai/get-started/prompt-formatting/)). It does not
  apply to E2B. Unsloth recommends the non-thinking template for the small models
  ([Unsloth](https://unsloth.ai/docs/models/gemma-4/train)).
- **Quantized base (QLoRA-style).** QLoRA matches 16-bit fine-tuning with a 4-bit base when LoRA is on all linear
  layers ([arXiv 2305.14314](https://arxiv.org/html/2305.14314), Sec. 4). Unsloth rates the accuracy gap from
  quantization as minimal for E2B/E4B ([Unsloth](https://unsloth.ai/docs/models/gemma-4/train)). Training on the
  4-bit base and serving unfused on the same 4-bit base is consistent. A bf16-base run (the bf16 E2B is in the HF
  cache) would only make sense if inference moved to bf16 too. Not recommended.
- **Tied embeddings / PLE.** `tie_word_embeddings: true` and a 262k vocab (verified). Leave embeddings and the
  per-layer embedding tables out of LoRA: they are huge, and our task adds no tokens.
- **Known tooling bugs.** The HF/Unsloth `use_cache=False` bug corrupts KV-shared layers in PyTorch
  ([Unsloth](https://unsloth.ai/docs/models/gemma-4/train);
  [HF forum](https://discuss.huggingface.co/t/fine-tuning-gemma-4-e2b-on-macbook-m3/175228)). mlx_lm's forward pass
  is unaffected: it passes intermediate K/V explicitly whether or not there is a cache (verified). mlx-vlm had an
  alpha vs alpha/r scaling bug (unverified, secondary). In mlx_lm, `scale` multiplies `x·A·B` directly (verified), so
  2.0 equals PEFT's α=32 at r=16, i.e. α=2r.

## 2. Hyperparameters

- **LR.** LoRA's best LR is about 10x full fine-tuning's, and LoRA is more LR-sensitive. Pick "the highest value that
  enables stable training", sweeping about 1e-5 to 5e-4. Reported best values: 1e-4 to 2e-4 at ranks 16-64
  ([Biderman et al. 2024](https://arxiv.org/html/2405.09673), Sec. 4.7;
  [Thinking Machines](https://thinkingmachines.ai/blog/lora/)). Google's Gemma QLoRA guide uses 5e-5; Unsloth's
  examples use 2e-4 ([HF forum](https://discuss.huggingface.co/t/fine-tuning-gemma-4-e2b-on-macbook-m3/175228);
  [Unsloth](https://unsloth.ai/docs/models/gemma-4/train)). **Keep 1e-4.** Sweep {5e-5, 2e-4} only with 2+ seeds
  each.
- **Rank/scale.** With LoRA on all linear layers, rank barely matters ([QLoRA](https://arxiv.org/html/2305.14314),
  Sec. 4). Under 1/r scaling the best LR is nearly rank-independent ([Thinking Machines](https://thinkingmachines.ai/blog/lora/)).
  α=2r is the usual heuristic ([Biderman](https://arxiv.org/html/2405.09673);
  [Raschka](https://magazine.sebastianraschka.com/p/practical-tips-for-finetuning-llms)). rsLoRA's α/√r matters at
  high ranks ([arXiv 2312.03732](https://arxiv.org/abs/2312.03732)), not at 16. **Keep r16, scale 2.0.**
- **Modules/layers.** All modules, MLP most of all. Attention-only underperforms
  ([Biderman](https://arxiv.org/html/2405.09673); [Thinking Machines](https://thinkingmachines.ai/blog/lora/)). The
  number of adapted layers is the critical knob ([QLoRA](https://arxiv.org/html/2305.14314);
  [Raschka](https://magazine.sebastianraschka.com/p/practical-tips-for-finetuning-llms)). mlx_lm notes that fewer
  layers saves memory "but may reduce quality with large datasets"
  ([LORA.md](https://raw.githubusercontent.com/ml-explore/mlx-lm/main/mlx_lm/LORA.md)). See recommendation 4, plus
  the KV-sharing point above.
- **Epochs.** Mixed evidence. On Tulu-v2, LoRA needed ~4 epochs, against 2 for full fine-tuning
  ([Biderman](https://arxiv.org/html/2405.09673)); multi-epoch Alpaca training hurt
  ([Raschka](https://magazine.sebastianraschka.com/p/practical-tips-for-finetuning-llms)). Unsloth defaults to 1
  epoch ([Unsloth](https://unsloth.ai/docs/models/gemma-4/train)). Ours is a narrow task scored by exact match, with
  ~1,575 optimizer steps. Test 2 epochs against 1 on 2 seeds each before deciding.
- **Batch.** LoRA tolerates large batches worse than full fine-tuning, and both do best at small batches
  ([Thinking Machines](https://thinkingmachines.ai/blog/lora/)). Effective batch 4 is fine. The textbook way to cut
  step noise is a larger batch (SGD noise scales with lr/batch), but no LoRA source shows that it reduces seed
  disagreement. Low priority. If tried: batch 4 x accumulation 4 fits in 48 GB (unverified), with lr scaled ~√4.
- **Warmup, dropout, weight decay, clipping.** Unsloth uses warmup 5 / 3%, dropout 0 and weight decay 0.001; Google
  uses dropout 0.05 and `max_grad_norm` 0.3 ([Unsloth](https://unsloth.ai/docs/models/gemma-4/train);
  [HF forum](https://discuss.huggingface.co/t/fine-tuning-gemma-4-e2b-on-macbook-m3/175228)). LoRA itself
  regularises more than dropout or weight decay ([Biderman](https://arxiv.org/abs/2405.09673)). mlx_lm has no
  clipping flag. **No change.**

## 3. Reducing run-to-run variance

- **Expect it.** Seed-only reruns of BERT fine-tuning vary widely, with init and order contributing comparably
  ([Dodge et al.](https://arxiv.org/abs/2002.06305)). Min-max gaps reach 17 points for LoRA on small sets (MonteCLoRA,
  via search summary, unverified). Single-seed PEFT gains often vanish under paired multi-seed evaluation (2026 AACL
  short paper, via search summary, unverified). Our 11-20 flips in ~380 cases (3-5%) are ordinary.
- **Train longer / lower LR.** The BERT-era fixes were Adam with bias correction (mlx_lm has it), LR 2e-5, 10%
  warmup and long training (20 epochs) on small sets ([Mosbach et al., Sec. 6](https://arxiv.org/html/2006.04884);
  [Zhang et al.](https://arxiv.org/abs/2006.05987)). The mechanism (optimisation never settling) differs from ours,
  so this supports #5 only weakly.
- **Checkpoint averaging within a run (LAWA/EMA): expected not to help.** The gains are largest at high LR
  ([Sanyal et al.](https://arxiv.org/abs/2306.03241)), and the speedups are mostly in convergence
  ([Kaddour](https://arxiv.org/abs/2209.14981)). The last 6 checkpoints of a cosine run ending at 1e-6 are nearly
  the same model, and averaging inside a run cannot remove differences between runs. That matches the observed
  null result. (Averaging A and B separately inside one run is roughly fine, because the checkpoints share a basis.)
- **Seed soups: the variance tool that targets this.** Weight-averaging fine-tunes from one pretrained init lands
  in the same basin and often beats the best single run ([Wortsman et al., model soups](https://arxiv.org/abs/2203.05482)).
  For LoRA, average the products, not the factors. B·A is not identifiable (any invertible R gives B·R⁻¹·R·A).
  Seeds start from different A inits (`mx.random.uniform`, verified), so averaging A and B separately mixes unaligned
  bases and adds cross terms. LoRA weights align worse than full fine-tunes and need alignment before merging
  ([KnOTS, arXiv 2410.19735](https://arxiv.org/abs/2410.19735)). Product-first merging beats factor merging by
  >10% in one vision study (search summary, unverified). Exact recipe for k seeds: `A* = [A1 … Ak]` (concat on the
  rank axis), `B* = [B1; …; Bk] / k`, same `scale`, so the adapter is rank 16k. To keep rank 16 (FastQLoRALinear
  cost, and swap compatibility with the format adapter, which needs the same rank, keys and layers): QR both
  factors, SVD the small (16k x 16k) core, keep the top 16. Report the captured energy per module. Untested here.
- **Multi-seed evaluation.** See section 5. Report each recipe as mean ± range over 3 seeds, never one run.

## 4. Data

- **Narrow additions over-generalise unless contrasted.** Fine-tuning on a narrow behaviour can generalise far
  beyond it, and the framing of the same rows changes whether it does ([emergent misalignment,
  arXiv 2502.17424](https://arxiv.org/abs/2502.17424)). An extreme case, but the same mechanism as "X absent → do
  nothing" spreading to related edits. Counterfactual pairs (minimal edits that flip the label) make models less
  sensitive to spurious features ([Kaushik et al.](https://arxiv.org/abs/1909.12434)), and models drop up to 25% on
  such pairs when trained without them ([contrast sets](https://arxiv.org/abs/2004.02709)). **Recommendation:** add
  every "don't act" row as half of a minimal pair: same request with X present → act, X absent → no-op, same surface
  form, equal counts. Add the related-edit rows that broke as explicit positives. The 193-pair name set that
  pre-dates this review already follows that pattern.
- **How much.** No source gives a safe fraction. Practical rule from the cases above (medium-low evidence): add in
  pairs, keep a new kind to a few percent of rows (~100 rows was ~1.6% and still broke neighbours when unpaired),
  and gate on the neighbouring bench families, not only the targeted one.
- **Why 110 rows moved nothing and 50 helped.** Rows the model already handles carry little gradient. Prioritise
  rows that are learnable, worth learning and not yet learnt ([RHO-LOSS, arXiv 2206.07137](https://arxiv.org/abs/2206.07137)).
  **Recommendation:** before training, score candidate rows by the current adapter's loss on the target (one forward
  pass, minutes of GPU). Keep the high-loss rows that a second check confirms are correct; drop near-zero-loss rows
  as filler.
- **Order/curriculum.** Order alone moves outcomes as much as init ([Dodge](https://arxiv.org/abs/2002.06305)).
  Keep new rows randomly interleaved, never in a block (under cosine decay, late rows get ~1e-6). The hash order in
  `lora_ordered.py` is fine once the seed reaches it.
- **Dedup and contamination.** Near-duplicates inflate memorisation and train-eval overlap
  ([Lee et al., arXiv 2107.06499](https://arxiv.org/abs/2107.06499)). Dedup teacher rows by normalised n-gram or
  embedding similarity within a kind (teacher batches repeat themselves), and keep the existing contamination check
  against bench/held-out.
- **Teacher data checks.** Keep the code checks. Add the loss screen above, a second independent Claude judgement on
  rows where adapter and teacher disagree, and the existing personal-data scan.

## 5. Evaluation of small deltas

- **The 3 repeats are spent on nothing.** Cases flip 3/3 ↔ 0/3, so decoding is effectively deterministic and the
  repeats measure no model variance. Spend that time on seeds: 1 pass per case per adapter, 3 adapters per recipe.
- **Paired tests.** Comparing two models on the same questions cuts variance for free; cluster standard errors
  when questions are related (our families); aim for ~1,000 items for fine-grained claims
  ([Miller, arXiv 2411.00640](https://arxiv.org/html/2411.00640)). For one baseline against one candidate, use an
  exact McNemar test on the discordant cases. p<0.05 needs at least 9-1 of 10, 12-3 of 15, 15-4 of 19 or 18-7 of 25
  (computed here). Two seeds of the *same* recipe already disagree on 11-20 cases, so a single-seed comparison
  mostly measures seed noise. With 3 seeds per arm, score each case by its pass fraction, then paired-bootstrap the
  mean difference over cases, resampling whole families.
- **Continuous scores.** Next-token probabilities remove sampling noise. Don't lower temperature to reduce variance,
  because it shifts scores ([Miller](https://arxiv.org/html/2411.00640)). Continuous measures and task framing can
  cut seed variance ([Madaan et al., arXiv 2406.10229](https://arxiv.org/abs/2406.10229); details unverified).
  **Recommendation:** for each bench case, log the teacher-forced log-prob of the reference reply and of its known
  failure reply (e.g. the unchanged text for a no-op case). The margin moves before the greedy outcome flips. It needs
  no generation and costs minutes.
- **More cases** in the swinging families (16-20 → 40+) narrow the per-family error. Write them with Claude, as for
  existing cases. Binomial SE at n=20, p=0.8 is ±9 points, so ±2 cases is within 1 SE.

## 6. Alternatives

- **DoRA** splits magnitude and direction, with gains over LoRA on LLaMA-class benchmarks
  ([arXiv 2402.09353](https://arxiv.org/abs/2402.09353)). mlx_lm supports `fine_tune_type: dora`
  ([LORA.md](https://raw.githubusercontent.com/ml-explore/mlx-lm/main/mlx_lm/LORA.md)), and mlx-swift-lm has DoRA
  layers (verified in `.build/checkouts`). But "no inference overhead" assumes fusing, which we can't do (#103), and
  the split-K fast path is LoRA-only. Not now.
- **LoRA+** (different LRs for B and A; ~1-2% gains, up to 2x faster): the best ratio is ~2¹-2² for LLaMA
  ([arXiv 2402.12354](https://arxiv.org/abs/2402.12354); ratio from a search summary of the paper). Needs a custom
  optimizer in mlx_lm. Small upside; skip.
- **Full fine-tune of E2B.** 2.3B effective / 5.1B with embeddings ([model card](https://ai.google.dev/gemma/docs/core/model_card_4)).
  Full fine-tuning of the non-embedding weights in bf16 with Adam is roughly 4 GB weights + 4 GB grads + 16 GB fp32
  moments + activations (estimate): it would likely fit in 48 GB. But the result must be requantized to 4-bit to
  ship at today's speed, which is the rounding problem of #103 at full scale. LoRA matches full fine-tuning on
  small instruction sets anyway ([Thinking Machines](https://thinkingmachines.ai/blog/lora/)) and forgets less
  ([Biderman](https://arxiv.org/abs/2405.09673)). Not worth it.
- **Logit distillation / on-policy distillation.** GKD trains the student on its own generations with teacher
  feedback, which fixes the train/inference mismatch ([arXiv 2306.13649](https://arxiv.org/abs/2306.13649)). Claude
  exposes no logits, so the teacher would have to be an open model with Gemma's vocab (a larger Gemma 4). That
  conflicts with the rule that training targets come from the Claude teacher, and needs a decision first. A
  Claude-compatible variant: sample the adapter's own outputs on training inputs and have Claude correct the
  failures into new SFT rows (on-policy data, off-policy loss).
- **Preference tuning (DPO)** optimises preferences directly, with no reward model or RL
  ([arXiv 2305.18290](https://arxiv.org/abs/2305.18290)). It fits "don't change this" well: chosen = untouched text,
  rejected = the adapter's actual over-edit, which teaches the boundary without a narrow SFT block. `mlx-lm-lora` runs
  DPO/ORPO/CPO on quantized bases on Apple Silicon and supports Gemma
  ([mlx-lm-lora](https://github.com/Goekdeniz-Guelmez/mlx-lm-lora); Gemma 4 support unverified). Worth a spike after
  #1-#3: a short DPO stage on top of the SFT adapter, a few hundred pairs, 2 seeds.

## Suggested first experiment (needs GPU approval)

Fix #1, then train the current rows on 3 seeds (~3.5 h), bench each once, and build the rank-48 and rank-16 soups.
That gives the seed-noise baseline (pairwise disagreement, per-family range) and tests the soup in one go. Then
compare `num_layers: 22` on the same 3 seeds (~4.5 h) against that baseline.
