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

- **Prompt choice:** default prompts, as above. Training on GEPA needs the routing change first.
- **v10's change rows and v9's look-alike rows (#134) are not included.** v10 failed on e-grammar and on replay, and the #134 rows live only on `v9-rebuild`. Add either as its own A/B once E4B Clean has a baseline.
- **Full `swift test` gate:** not run, because PoptalkMLXTests loads the real models. PoptalkCoreTests passed (506 tests). Run the full gate before merging.
- **Time and memory figures are estimates.** mlx_lm's "Peak mem" and the first report's it/s will settle them.
