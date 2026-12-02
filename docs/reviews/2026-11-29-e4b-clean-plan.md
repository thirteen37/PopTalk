# E4B Clean adapter: plan and GPU steps (2026-11-29, #156)

Everything up to the GPU is done: the data is built, the config is written, and there's a two-adapter measurement mode. Nothing here has trained or loaded a model yet.

## What's built

- **Data:** `training/make_data_e4b_clean.zsh`, with the gen.py section "E4B, an adapter per cleanup level". The items are build7's, with one change: v7's teacher inputs (tone, translate and rephrase edits, plus d-teach-runon) are answered by Claude instead of E4B. The teacher is `PoptalkDatagen pipeline --model claude-cli:claude-opus-5-5` on E4B's Clean prompts. An E4B student shouldn't learn its own replies. The existing checks (`m6_teacher`, `teacher_target`) still drop bad replies, and d-teach-runon replies must keep the rule's words exactly, so dictation stays verbatim and sentence-opening so/well/okay survive. No new template rows were added.
- **Level split:** each level builds into its own directory, `LEVEL_OUT[level]`, with its own manifest (`training/manifest-e4b-clean.json`). There are two checks:
  - `build-e4b-clean` and `teach-e4b-clean` fail if any item has a `cleanup` other than clean (`level_only`).
  - `split-e4b-clean` fails if any rendered row has a `<style cleanup=…/>` tag or E4B's "Cleanup level:" rules (`level_leak`).

  Both have self-tests in `gen.py check` (`check_levels156`). A Polished set later gets its own `LEVEL_OUT["polished"]`.
- **Prompt:** Clean rows render with `Prompts.dictationSystem` / `editSystem`, the same prompts as v7. I checked which prompt applies at Clean. Base E4B (`ModelSettings.e4b`) gets the GEPA `e4bDictationSystem` with no level rule. An adapter's id is its directory, though, and `Prompts.dictation(model:)` / `edit(model:)` only pick GEPA for exactly `ModelSettings.e4b`. So the app sends an E4B adapter the default prompts. `dg render` produces those prompts by construction, and the training rows' set of system prompts hashes identical to v7's. GEPA is the teacher's prompt only. Training on GEPA instead would need an app change that routes E4B-based adapters to E4B's prompts. That's not done; say if you want it.
- **Config:** `training/lora-e4b-clean.yaml`. It uses v7's recipe and seed on `mlx-community/gemma-4-e4b-it-4bit`: batch 1 × grad-accum 4, last 16 of 42 layers, rank 16, 6052 iters (1513 optimizer steps). The header has the expected time (~2.5 h), the expected peak memory (~12–16 GB on the 48 GB Mac, stop it if Peak mem passes 24 GB) and the ship bar.
- **Two-adapter hook:** `PoptalkBench --adapter-swap A B [--rounds 5] [--dictation ID] [--separate]`, backed by `MLXProvider.activateAdapter` (`unload(adapter:)` + `load(adapter:)` on the loaded model; each adapter is read once and stays resident; the swap drops that model's prefix caches). `ModelCallRecorder` now records `firstTokenSeconds`, set by MLX on the first chunk. That has a unit test. The swap itself needs a model, so it has none.

## Data counts (no row text)

| | v7 | e4b-clean |
|---|---|---|
| items | 15,675 | 15,764 |
| train / valid | 15,048 / 627 | 15,134 / 630 |
| e-tone | 317 | 325 |
| e-translate | 256 | 283 |
| e-rephrase | 112 | 149 |
| d-teach-runon | 352 | 369 |

- The other 14,638 items are byte for byte v7's (same sorted hash).
- Teacher: 1,171 of 1,240 replies passed the checks. 15 e-tone rows were dropped for sharing a phrase with a bench case, and build's dedup and contamination check took a few more.
- 0 items have a `cleanup` field. 0 rendered rows carry a level tag or level rules.
- Claude spend: 16 batch calls (the 400 run-ons). The 840 edit replies were already in `training/out/claude-cache` from v9's run on the same inputs. A cache hit means the E4B prompt today is byte-identical to the one it was asked with.
- The data stays in `training/out/e4b-clean/` (gitignored). The manifest and `samples-e4b-clean.jsonl` are committed, as for earlier versions.

## What the code says about two adapters today

- `MLXProvider`'s models are keyed by id. Two adapter ids (say Clean as the cleanup model and Polished as another) load **two copies of base E4B**.
- `--separate` measures that cost.
- `--adapter-swap` measures the alternative: one base, both adapters' weights resident (~55–60 MB each at rank 16 × 16 layers on E4B's widths), and a swap.
- The swap drops the prefix caches, so the first dictation after a swap prefills its system prompt again. That's part of the swap cost.
- Unverified: all 16 adapted layers (26–41) are among E4B's 18 KV-shared layers, so the cached KV may not depend on the adapter. If so, a real per-level swap could keep the caches. Check that outputs match with the caches kept before relying on it.

## GPU commands, in order (from the repo root, outside the sandbox, after merging)

0. Build, no GPU: `swift build -c release`. If `training/out/e4b-clean/data` is missing, also run `training/make_data_e4b_clean.zsh` (free: every reply is cached).

1. **Train** (~2.5 h; watch "Peak mem"):
   ```
   uv run --project training mlx_lm.lora --config training/lora-e4b-clean.yaml
   mkdir -p adapters/gemma-4-e4b-poptalk-clean
   cp training/out/adapters-e4b-clean/{adapter_config.json,adapters.safetensors} adapters/gemma-4-e4b-poptalk-clean/
   ```

2. **Bench vs v7, back to back on one build.** Then run `.build/release/PoptalkBench --compare <v7 file> <e4b file>` for each set: d, e, l, s, h, and the -model files.
   ```
   zsh training/bench.zsh adapters/gemma-4-e2b-poptalk-v7
   zsh training/bench.zsh adapters/gemma-4-e4b-poptalk-clean
   ```

3. **Replay vs main, back to back.** Report counts only.
   ```
   scripts/replay.zsh current
   scripts/replay.zsh --model adapters/gemma-4-e4b-poptalk-clean current
   ```

4. **Two-adapter check.** A copy of the Clean adapter stands in for Polished. Run it with nothing else on the GPU. Wired memory is system-wide, so read the deltas between steps.
   ```
   cp -R adapters/gemma-4-e4b-poptalk-clean adapters/gemma-4-e4b-poptalk-clean-copy
   vm_stat | head -8
   .build/release/PoptalkBench --adapter-swap adapters/gemma-4-e4b-poptalk-clean adapters/gemma-4-e4b-poptalk-clean-copy --rounds 5 --separate
   vm_stat | head -8
   rm -rf adapters/gemma-4-e4b-poptalk-clean-copy
   ```
   Optional reference: the same with `adapters/gemma-4-e2b-poptalk-v7` and a copy of it. For prefill/gen splits, run `/usr/bin/log stream --level info --predicate 'subsystem == "io.lyx.poptalk"'` alongside.

5. **All-Claude set** (built; see the next section). Train it (~2.5 h), then bench and replay it back to back with v7 and e4b-clean on one build:
   ```
   uv run --project training mlx_lm.lora --config training/lora-e4b-clean-claude.yaml
   mkdir -p adapters/gemma-4-e4b-poptalk-clean-claude
   cp training/out/adapters-e4b-clean-claude/{adapter_config.json,adapters.safetensors} adapters/gemma-4-e4b-poptalk-clean-claude/
   zsh training/bench.zsh adapters/gemma-4-e2b-poptalk-v7
   zsh training/bench.zsh adapters/gemma-4-e4b-poptalk-clean
   zsh training/bench.zsh adapters/gemma-4-e4b-poptalk-clean-claude
   scripts/replay.zsh current
   scripts/replay.zsh --model adapters/gemma-4-e4b-poptalk-clean current
   scripts/replay.zsh --model adapters/gemma-4-e4b-poptalk-clean-claude current
   ```
   The ship bar is the same. The two-adapter check doesn't need repeating: the adapters have the same shape.

## All-Claude Clean set: `e4b-clean-claude` (built, ready to train)

`training/make_data_e4b_clean_claude.zsh` builds a second Clean set beside `e4b-clean`, which stays unchanged for the A/B. The code is in the gen.py section "E4B Clean, all Claude-written". The training config is `training/lora-e4b-clean-claude.yaml`: same recipe, iters synced by the script.

### Where the reused rows came from

None of e4b-clean's 14,638 reused rows was written by Claude:

| Source | Rows | Generator |
|---|---|---|
| gen.py templates over the lexicon | 11,288 | text_dictation 2,279; program_edits 2,643; v3_dictation 761; v3_edits 388; v4_dictation 628; v5 259; v6_dictation 599; m6_dictation 810; m6_edits 700; keep7 358; numgroup 463; as_said 500; sidebar 300; v7_dictation (mutators over template bases) 600 |
| v8's sentence pool (real-use lengths, reused since v6) | 2,324 | m6_v8: d-v8-*, d-guard-*, and small shares of the correction families |
| `say` + Parakeet over template text | 1,026 | the five *-audio categories |
| E4B teacher | 0 | e4b-clean already replaced these with Claude's answers |

The 1,126 Claude-taught rows (tone, translate, rephrase, run-ons) had Claude's targets on template inputs. The full run rewrote them too (118 writer calls), so every input and target in the set is Claude's.

### The pipeline

1. **write-cc:** for each of the 61 categories, Claude (`claude -p`, Opus) writes rows, inputs and targets both, at v7's count. Each call states the screen bucket (none, short at 150–1,000 characters, long at 1,500–2,500), using v7's per-category mix of buckets and its share of rows with vocabulary. It gets a one-line note on the category and 3 v7 rows as behaviour examples, with a rule against reusing their wording. Bench and prompt names are listed as banned.
2. **teach-cc:** rows that break the brief, duplicates, and rows that hit a bench or held-out case are dropped (`contamination.Checker` on the input and the writer's target).
3. **Teacher:** `PoptalkDatagen pipeline --model claude-cli:…` answers each row through the app's Pipeline, on E4B's Clean prompts with its guards.
4. **build-cc:** keeps a row only when the teacher agrees with the writer. A dictation needs the same words, with numbers allowed in either form and no guard rejection. An edit needs the same action and text: names exact, sentences the same words. Each category is capped at v7's count. Afterwards `Phrases` checks the target for bench phrases, then render, then split with the level checks.
5. **Writer's target instead of the teacher's** in two categories, where E4B's prompt contradicts the app's behaviour. In d-numgroup the prompt keeps numbers as said, so the writer's digits are used, checked against the teacher's other words. In d-instead the prompt keeps "instead", which v7 drops.
6. **The *-audio categories** are recognizer-style transcripts written by Claude. Running speech for real would mean `say` + Parakeet, and I didn't run it under the no-GPU rule.

### Dry run: each category's first call (2026-11-29)

| | Calls | Rows | Cost |
|---|---|---|---|
| Writer | 61 | 880 | $8.02 |
| Teacher | 33 batch calls | 852 | $3.64 |

- 804 rows were kept after the teacher's checks. That's 9% dropped: 28 at the brief and contamination stage, 48 where the teacher disagreed.
- The drop is 0–21% in every category except e-correct-spelled at 36%. There, Pipeline's own spelled-word rule answers before the model and gets some wrong ("capital P lowercase g …" → "gBouncer", "S-I-O-B-H-A-N, capital S" → "siobhanS"). That's worth its own issue.
- What the teacher's disagreements catch: a dropped sentence-opening So, Well or Actually; a cue kept; a dropsContent reject; a wrong spelling.
- The first pass dropped 21% overall. It counted digits against number words and "instead" as disagreements, and those checks are now relaxed.
- `CC_OVER` is set from these rates: 1.25× by default, 1.45× for the 20%+ categories, 1.8× for e-correct-spelled.

### Full run (2026-11-29): done, on claude -p

- **Writer:** 2,066 calls in all, $320.29. That's 5.3M input and 14.8M output tokens, from `write/usage.jsonl`. Another 63 attempts failed on malformed JSON and weren't logged; the retry covered most of them.
- **Teacher:** 769 batch calls, $103.27.
- **Total:** about $424 at claude -p rates.
- **Teacher prompts:** the teacher answered on E4B's Clean prompts, the gap families included, so the set is consistent. From the next build on, the teacher answers on the default prompts the adapters train and run on (`Prompts.dictationSystem` / `editSystem`). That drops the d-numgroup / d-instead writer-target exceptions (`CC_WRITER`). The switch goes in `claudePipeline`, `Sources/PoptalkDatagen/ClaudeTeacher.swift`: it passes `ModelSettings.e4b` to `runPipeline`, and that picks E4B's prompts.
- **Result:**
  - 19,689 teacher inputs.
  - 18,071 agreed with the writer, a 14% drop from the 20,943 rows written.
  - 15,894 kept after the caps.
  - 15,754 rows after split: 15,124 train and 630 valid, 6,048 iters.

Two bugs found and fixed on the way:

- **The teacher hung for 2 h before its first call.** `claudePipeline`'s per-row loop called `Misses.all` twice per row, and `all` sorts every miss by its SHA-256 key. That's quadratic in the 18,941 rows. A plain `count` fixed it, and the pre-scan now takes seconds.
- **`claude -p` leaks the user's profile into the writer.** Despite `--system-prompt`, the writer put the user's name into the screens of 78 written rows. `cc_personal()` now builds a filter at runtime from git config and `CC_PERSONAL`, so no personal data is in the repo. `teach-cc` drops matching rows, and `build-cc` asserts none are left. The writer brief now forbids it too. The built data has 0 matches. The e4b-clean set and v7 never had any.

**Gap families** (docs/reviews/2026-11-29-e4b-clean-regressions.md). Each is capped at 80, from 130 written, with no screen:

| Family | Kept | Agreed / teacher inputs | Drop | What fails |
|---|---|---|---|---|
| e-change-in-passage ("change X to Y", X in the selection) | 80 | 115 / 127 | 12% | |
| e-change-absent (X not in the selection) | 80 | 101 / 125 | 22% | the teacher invents an edit; the target is an empty `correct`, which Pipeline turns into nothing pasted, #155's refusal |
| e-should-be-word (number and lowercase fixes, the passage's casing) | 80 | 120 / 123 | 8% | Y capitalized mid-sentence is dropped at the brief |
| d-cue-as-words ("new paragraph" etc. as plain words) | 80 | 123 / 126 | 5% | |
| d-homophone-keep (weather/whether etc. kept as said) | 59 | 59 / 130 | 55% | E4B's prompt makes the teacher fix homophones, and those rows drop |

**Per category, the final rows against e4b-clean.** These are the categories that differ; all others are equal to e4b-clean's count:

| Category | e4b-clean | e4b-clean-claude |
|---|---|---|
| d-as-said | 500 | 489 |
| d-keep-marks | 144 | 70 |
| d-num | 160 | 153 |
| d-numgroup | 463 | 457 |
| d-v8-names | 176 | 170 |
| d-v8-short | 513 | 377 |
| e-bullets | 231 | 206 |
| e-replace-tense | 78 | 67 |
| e-shorter | 255 | 212 |
| e-tone | 325 | 319 |
| e-translate | 283 | 249 |
| 15 others | | 1–4 fewer each |
| 5 gap families | 0 | 379 |
| total | 15,764 | 15,754 |

### Full run: size, for pricing (estimated before the run)

- **Writer:** 1,918 calls for 18,886 rows (61 done).

  | Bucket | Calls | Rows per call | Input tokens per call | Output tokens per call | claude -p cost per call |
  |---|---|---|---|---|---|
  | long | 1,138 | 6 | ~2,750 | ~8,700 | $0.186 |
  | short | 590 | 14 | ~2,500 | ~5,700 | $0.124 |
  | none | 190 | 25 | ~2,300 | ~3,800 | $0.085 |

  - The input is the same 2,897-character system prompt plus a 1.5–2.5k-character user message per call; the system prompt can be cached.
  - Total: about 5.0M input and 14M output tokens, about $300 at the dry run's claude -p rates.
- **Teacher:** about 730 batch calls of ~26 rows each. Each is ~9.3k input tokens, almost all the cached system prompt (E4B's GEPA prompt plus the batch instructions), and ~2.7k output tokens. Total about 6.8M input and 2.0M output, about $80 at the dry run's rate.

Rows per call for each category, and the dry call's input and output tokens:

| Category | v7 rows | Rows to write | Calls | Rows/call (none/short/long) | Dry call: in / out tokens |
|---|---|---|---|---|---|
| d-as-said | 500 | 625 | 55 | 25/14/6 | 2585 / 5316 |
| d-cancel | 330 | 478 | 43 | 25/14/6 | 2606 / 7289 |
| d-correct-later | 282 | 352 | 31 | 25/14/6 | 2396 / 4524 |
| d-correction-audio | 85 | 106 | 10 | 25/14/6 | 2489 / 4941 |
| d-correction-m6 | 250 | 362 | 32 | 25/14/6 | 2359 / 4967 |
| d-correction-text | 511 | 741 | 60 | 25/14/6 | 2417 / 5471 |
| d-email-url | 118 | 148 | 12 | 25/14/6 | 2330 / 5323 |
| d-filler-audio | 55 | 69 | 6 | 25/14/6 | 2367 / 5499 |
| d-filler-text | 222 | 278 | 21 | 25/14/6 | 2352 / 4967 |
| d-guard-answer | 157 | 196 | 31 | -/14/6 | 2754 / 11090 |
| d-guard-ask | 221 | 276 | 42 | -/14/6 | 2747 / 10601 |
| d-guard-do | 199 | 249 | 38 | -/14/6 | 2892 / 8125 |
| d-guard-short | 147 | 184 | 30 | -/14/6 | 2792 / 6832 |
| d-imperative | 199 | 248 | 28 | 25/14/6 | 2507 / 4642 |
| d-instead | 325 | 406 | 35 | 25/14/6 | 2505 / 7750 |
| d-keep-audio | 63 | 78 | 6 | 16/14/6 | 2354 / 3893 |
| d-keep-cue | 60 | 75 | 7 | 20/14/6 | 2401 / 5212 |
| d-keep-lead | 358 | 448 | 56 | 25/14/6 | 2588 / 6456 |
| d-keep-marks | 144 | 180 | 14 | 25/14/6 | 2371 / 6131 |
| d-keep-opener | 60 | 74 | 10 | 6/14/6 | 2763 / 7491 |
| d-keep-text | 124 | 155 | 14 | 25/14/6 | 2573 / 5124 |
| d-list | 119 | 149 | 12 | 25/14/6 | 2520 / 5358 |
| d-multi-screen | 146 | 182 | 21 | -/14/6 | 2932 / 6958 |
| d-multi-text | 189 | 274 | 21 | 25/14/6 | 2545 / 5307 |
| d-mutated | 658 | 822 | 88 | 25/14/6 | 2705 / 5545 |
| d-names-audio | 767 | 959 | 97 | -/14/6 | 2602 / 7336 |
| d-names-text | 795 | 994 | 105 | -/14/6 | 2575 / 5676 |
| d-names-vocab | 103 | 130 | 10 | 25/14/6 | 2759 / 9942 |
| d-no-echo | 249 | 311 | 32 | -/14/6 | 2457 / 4529 |
| d-no-list | 150 | 188 | 26 | 20/14/6 | 2652 / 10865 |
| d-num | 160 | 200 | 16 | 25/14/6 | 2496 / 4916 |
| d-numgroup | 463 | 579 | 50 | 25/14/6 | 2445 / 6291 |
| d-question-audio | 56 | 71 | 6 | 19/14/4 | 2404 / 4853 |
| d-question-text | 125 | 156 | 14 | 25/14/6 | 2336 / 4351 |
| d-restate | 268 | 389 | 35 | 25/14/6 | 2459 / 4408 |
| d-short-sidebar | 300 | 375 | 63 | -/-/6 | 2644 / 10694 |
| d-spelled | 74 | 92 | 8 | 25/14/6 | 2365 / 5140 |
| d-terminal | 298 | 372 | 62 | -/-/6 | 2816 / 6853 |
| d-terminal-names | 120 | 150 | 25 | -/-/6 | 2811 / 6930 |
| d-v8-long | 251 | 314 | 49 | -/14/6 | 2905 / 9527 |
| d-v8-names | 176 | 220 | 35 | -/14/6 | 2877 / 13125 |
| d-v8-say | 457 | 571 | 87 | -/14/6 | 2850 / 6888 |
| d-v8-short | 513 | 641 | 100 | -/14/6 | 2744 / 6030 |
| e-bullets | 231 | 290 | 18 | 25/14/6 | 2271 / 5635 |
| e-case | 91 | 114 | 7 | 25/14/4 | 2184 / 3305 |
| e-context-m6 | 250 | 312 | 40 | -/14/6 | 2553 / 10630 |
| e-correct-context | 448 | 560 | 68 | -/14/6 | 2506 / 8618 |
| e-correct-grammar | 153 | 191 | 11 | 25/14/6 | 2426 / 3616 |
| e-correct-joined | 119 | 149 | 19 | -/14/6 | 2533 / 6616 |
| e-correct-spelled | 421 | 758 | 50 | 25/14/6 | 2296 / 5483 |
| e-correct-typo | 195 | 243 | 14 | 25/14/6 | 2251 / 3580 |
| e-insert-after | 250 | 362 | 21 | 25/14/6 | 2246 / 4234 |
| e-insert-before | 150 | 189 | 11 | 25/14/3 | 2239 / 4419 |
| e-insert-imperative | 60 | 75 | 6 | 25/14/1 | 2262 / 4316 |
| e-insert-m6 | 450 | 562 | 38 | 25/14/6 | 2490 / 5025 |
| e-numbered | 82 | 101 | 7 | 25/14/6 | 2397 / 4727 |
| e-replace | 367 | 459 | 25 | 25/14/6 | 2327 / 2450 |
| e-replace-bare | 98 | 122 | 7 | 25/14/5 | 2162 / 2020 |
| e-replace-tense | 78 | 98 | 6 | 25/14/5 | 2164 / 2867 |
| e-shorter | 255 | 319 | 19 | 25/14/6 | 2331 / 4227 |
| e-spelled-misheard | 93 | 115 | 8 | 25/14/6 | 2288 / 3157 |
| total | 14638 | 18886 | 1918 | | |

The dry call is the category's first call, in its most common bucket. Output size follows the bucket.

### What an API backend (Message Batches) would replace

- **Writer:** the only `claude -p` call is `claude_json()` in `training/gen.py`.
  - Prompts: `CC_SYSTEM` (with `contamination.BLOCK` filled in) and `cc_prompt()`.
  - Plan: `cc_plan()`.
  - Output and cache: one file per call in `training/out/e4b-clean-claude/write/<cat>-<bucket>-NN.json`. A file that exists is done. `usage.jsonl` holds the token counts.
  - A batch backend would submit `write_cc()`'s `todo` list in one batch and write the same files.
- **Teacher:**
  - Prompts: the app's own. `claudePipeline` (`Sources/PoptalkDatagen/ClaudeTeacher.swift`) runs `runPipeline` (`Sources/PoptalkDatagen/main.swift`) with `ModelSettings.e4b`, so `Pipeline` builds them through `Prompts.dictation` / `Prompts.edit` (`Sources/PoptalkCore/Prompts.swift`).
  - Batching: `TeacherBatch` (`Sources/PoptalkCore/TeacherBatch.swift`). `system(_:)` adds the batch instructions to the app's system prompt, `input(_:)` builds the JSON array of rows, and `parse` / `valid` / `answer(_:size:jobs:maxCalls:run:store:)` handle the replies.
  - Backend: only the `run` closure (`claudeRun` / `claudeCall`) would change.
  - Rounds: `claudePipeline` already collects each round's cache misses before answering them, so one Message Batch per round fits as it is.
  - Cache: `ReplyCache`, one file per model call in `training/out/claude-cache/<TeacherBatch.Call.key>.txt`. The key is SHA-256 of (model, json flag, system, user) for each row, not each batch. Replies stored under the same model string (`claude-opus-5-5`) are reused by every rerun, whichever backend wrote them.

### Rebuild or top up (no GPU)

```
CC_JOBS=6 zsh training/make_data_e4b_clean_claude2.zsh
```

A rerun with every reply cached makes no Claude calls: it rebuilds, renders, splits and syncs the config's iters. To top up a short category, raise its `CC_OVER_CAT` and rerun; only the missing calls are made. A usage or rate limit stops the writer cleanly, and the next rerun resumes from the saved files.

The code now builds e4b-clean-claude2 (next section). e4b-clean-claude itself is commit df58c77's `make_data_e4b_clean_claude.zsh`.

## e4b-clean-claude2 (2026-11-30): built, ready to train

**Why:** e4b-clean-claude won the history replay (1 raw fallback, against 8 for v7 and 9 for e4b-clean), but on the bench it lost to e4b-clean on number grouping, names from the screen, a spoken list, a "never mind" cancel and an article kept as said. The rows below were written from those area names only. No bench or held-out case was read.

**What changed** (gen.py "E4B Clean, all Claude-written"; `training/make_data_e4b_clean_claude2.zsh`):
- **Teacher on the adapters' default prompts.** The new `PoptalkDatagen pipeline … --prompts default` runs it on E2B's id, which gets `Prompts.dictationSystem` / `editSystem`; the old setup used E4B's GEPA prompts. The d-numgroup / d-instead writer-target exceptions are gone. d-numgroup now needs the teacher's digit groups to equal the writer's.
- **Two checked writer-target rules,** because the default prompt is silent on, or against, a convention the data has to teach:
  - e-bullets / e-numbered: the teacher's list items, ignoring case and any lead-in, must equal the writer's. The target is the writer's v7-style list, and `list_keeps_casing` must pass.
  - d-article-keep / d-homophone-keep: the writer's target may use only the transcript's words, and the teacher's may differ from it in at most 3 words.
- **e-shorter's check:** at least 80% of the teacher's words must come from the selection; before, every word had to.
- **Top-ups:** every category was topped up to e4b-clean's count, and d-list was raised to 200.
  - New rows come from raised `CC_OVER_CAT` values.
  - Short replies now dedupe per screen, as v7 did.
  - build-cc keeps `CC_SLACK` (1.3×, and 3.5× for d-keep-marks) of each target.
  - split caps each category at its target after its pre-pass check.
- **New families,** each with `must_contain` / `must_not_contain` words checked on both the writer's and the teacher's output:

  | Family | Rows | What it teaches |
  |---|---|---|
  | d-names-screen-fix | 110 | names misheard, fixed to the screen's spelling |
  | d-lookalike-keep | 80 | a screen look-alike that must not replace the word as said |
  | d-cancel-cue | 80 | "never mind", "scratch that" and similar cancels |
  | d-article-keep | 80 | articles and small words kept as said |

**Claude:**
- Writer: 243 new calls, $35.36. The other 2,066 calls are e4b-clean-claude's, cloned.
- Teacher: 870 batch calls, $110.55. It's a full rerun, because the prompt changed.
- No rate limits were hit.

**Result:**
- 16,592 rows: 15,929 train and 663 valid, 6,368 iters.
- Every category is at e4b-clean's count or above, except d-multi-screen at 143 of 146.
- Personal-data matches in the built data: 0.
- `training/lora-e4b-clean-claude2.yaml` uses the 4-bit base, lora-e4b-clean-claude's recipe, and adapter_path `training/out/adapters-e4b-clean-claude2`.

Drop rates under the default-prompt teacher, from rows written to rows agreed:
- d-numgroup: 30% (471 agreed, 463 kept).
- d-homophone-keep: 1% under its rule; 48% before the rule.
- d-article-keep: 5% under its rule.
- d-instead: 37%. The teacher keeps "instead".
- d-cancel 38%, d-cancel-cue 55%, e-change-absent 46%.
- e-shorter 33%, e-insert-before 31%, e-replace-bare / e-replace-tense / e-translate / d-numgroup 30%.
- Most other categories: 3–25%.

**Train** (GPU, ~2.5 h): `uv run --project training mlx_lm.lora --config training/lora-e4b-clean-claude2.yaml`, then bench and replay back to back with e4b-clean-claude and v7.

## e4b-clean-claude3 (2026-12-01): built, ready to train

**Why:** e4b-clean-claude2 fails screen-name cases that v7 passes. It keeps a heard common name when the screen shows the person. It takes only half of a multi-word project name's casing. On "fix the name" it picks a different screen term instead of the one that sounds like the selection. The data had swap rows and keep rows, but no pair that shows the rule between them.

**What changed** (gen.py "e4b-clean-claude3" section; `training/make_data_e4b_clean_claude3.zsh`). The data is claude2's train and valid as built, plus two families from the same writer prompt and the same default-prompt teacher:
- **d-name-contrast:** pairs that share one transcript over two screens.
  - Swap: the screen shows the entity the sentence means, and the target writes its exact spelling with full casing (checked case-sensitively).
  - Keep: the screen has an unrelated look-alike, and the target keeps the word as heard.
  - A pair is dropped whole if either half fails the writer checks, the teacher or the pre-pass. It lands whole in train or in valid.
- **e-name-pick:** "fix the name" on a misheard term. The screen has 2–4 terms and the target is `correct` with the one that sounds like the selection, exactly.

**Result:**

| Family | Written | Brief | Contaminated | To teacher | Kept |
|---|---|---|---|---|---|
| d-name-contrast (pairs) | 260 | 7 | 11 | 242 | 193 (386 rows) |
| e-name-pick | 100 | 8 | 8 (+1 dup) | 83 | 79 |

- Teacher agreement: d-name-contrast 426 of 484 rows (88%), 193 of 242 pairs whole (80%). e-name-pick 81 of 83 (2 more were dropped for a bench or held-out phrase).
- Claude cost: writer 81 calls, $16.61; teacher 24 batch calls, $4.19.
- Data: 16,375 train and 682 valid. 11 of 272 new pairs and rows went to valid. lora-e4b-clean-claude3.yaml has 6,548 iters.
- Personal-data matches: 0.

**Train** (GPU): `uv run --project training mlx_lm.lora --config training/lora-e4b-clean-claude3.yaml`, then bench and replay back to back with e4b-clean-claude2 and v7.

## claude4 (2026-12-02): built, ready to train

**Why:** real use (docs/reviews/2026-12-02-real-usage-profile.md) is short dictations into coding-agent terminals with busy screens, where words almost never change to a screen spelling. claude2's dictation rows went to chat and email, ran long, swapped to a screen name in 24.5% of rows, and overused a few Irish names (docs/reviews/2026-12-02-screen-name-skew.md).

**What changed** (gen.py "claude4" section; `training/make_data_claude4.zsh`). The data is claude2's edit rows as built, plus new dictation rows in place of claude2's:
- **Writer:** each `claude -p` call writes 3 screens with 5 dictations over each, in claude2's family mix (CC4_MIX). Screens are 85% terminals running coding agents (Ghostty, Terminal, iTerm2, tmux panes), 8% team chat and 7% notes, browser or AI chat app. Each screen has 15–25 capitalized terms. Transcript lengths are set per row (CC4_WORDS, CC4_BANDS).
- **Two screen families:** d-screen-swap (a screen term heard as words that sound like it) and d-screen-case (a screen term's casing). Every other row must take no word from the screen.
- **Checks:**
  - A swapped term must sound like a span of the transcript (`cc4_sim` ≥ 0.6), and no other screen token may sound as close.
  - Writer and teacher targets take no other screen word.
  - Each term is swapped in at most 3 rows, and the swap family is capped at 7.5% of rows.
  - Each first name appears in at most 0.5% of rows, screen included.
  - Irish and Gaelic names are dropped (CC4_BANNED_NAMES).
- **Teacher:** the same as before (`PoptalkDatagen pipeline --prompts default`). The writer runs with `--effort low` (`CC_EFFORT`), which cost $0.07 a call against $0.17 at the default effort.

**Result:**

| | Written | Brief | Duplicate | Contaminated / banned name | To teacher | Agreed | Name cap | Pre-pass | Kept |
|---|---|---|---|---|---|---|---|---|---|
| Dictation rows | 5,550 | 230 | 289 | 19 / 11 | 5,001 | 4,112 (82%) | 637 | 111 | 3,362 |

- **Data:**
  - 7,822 train and 328 valid: claude2's 4,593 edit train rows plus 3,229 new dictation rows.
  - 37 of 936 screens (133 rows) went to valid.
  - lora-e2b-claude4.yaml has 3,128 iters.
- **Shape of the train dictation rows,** against real use:
  - Terminals 88%, chat 5%, other 7%.
  - Transcript words p10 / p50 / p90: 3 / 8 / 21 (real use 3 / 8 / 20).
  - Takes a screen word: 7.1%. Casing from the screen: 6.3%. Swaps to a screen name: 3.4% (real use 3.5%).
  - Screen words taken, by shape: identifiers 101, lowercase words 66, other proper nouns 59, first names 0.
  - Names on screen p50 / p90: 17 / 24 (real use 15 / 26).
  - Spoken numbers: 14.9%, above the ~10% target. Lists: 1.1%.
  - Top first name: 0.53% of rows ("Claude", the agent's name on screen, is exempt).
- **Claude cost:**
  - Writer: 370 calls, $26.76.
  - Teacher: 201 batch calls, $28.63.
  - Dry run: $1.21.
  - Total: $56.60.
- **Personal-data matches:** 0.
- **Short of claude2's ~11k dictation rows** because of the $60 budget. The name cap also cost 637 agreed rows: the writer reuses a few first names across screens. A top-up is a rerun with a higher `CC4_CALLS`.

**Train** (GPU): `uv run --project training mlx_lm.lora --config training/lora-e2b-claude4.yaml`, then bench and replay back to back with v7 and E2B claude2.

## Ship bar

- **Model:** see the header of `training/lora-e4b-clean.yaml`. In short:
  - d, e and h at or above v7, both ship gate and model only.
  - No case that is 3/3 on v7 and 0/3 here.
  - l's Clean cases at or above v7's.
  - s within 1 case of v7.
  - On replay: raw fallbacks, dropsContent and timeouts (at the app's 4 s) no higher than v7's in the same session.
- **Two-adapter check:**
  - The second resident adapter adds ≤ 100 MB of footprint.
  - A swap takes ≤ 50 ms.
  - The first dictation after a swap is within ~0.2 s of "A again".
  - The `--separate` line shows what the app's current one-model-per-id path costs instead (expect about one more base, a few GB). If it's that large, the per-level swap should share the base.

## Not settled

- **Prompt choice:** settled. The user kept the default prompts for adapters, with no GEPA.
- **e4b-clean-claude shortfalls:**
  - d-v8-short is 377 of 513: Claude repeats 1–5-word replies, and duplicates are dropped.
  - d-keep-marks is 70 of 144: when the prepass leaves "new line" or "open bracket" as words, the teacher writes the mark anyway, and split's prepass check drops those rows, as for v7.
  - e-shorter, e-bullets and e-translate are 25–43 rows short.
  - Top-ups are cheap reruns (raise `CC_OVER_CAT`) if the bench points at these.
- **v10's change rows and v9's look-alike rows (#134) are not included.** v10 failed on e-grammar and on replay, and the #134 rows live only on `v9-rebuild`. Add either as its own A/B once E4B Clean has a baseline.
- **Full `swift test` gate:** not run, because PoptalkMLXTests loads the real models. PoptalkCoreTests passed (506 tests). Run the full gate before merging.
- **Time and memory figures are estimates.** mlx_lm's "Peak mem" and the first report's it/s will settle them.
