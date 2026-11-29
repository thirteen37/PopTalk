# Strands Decider v2: how it differs from our decision heads (#75)

Source: the Hugging Face model card and `decision_config.json` of `StrandsAgents/strands-decider-E2B-gemma4-v2-2611` (Apache-2.0), read 2026-11-29. All numbers below are the card's own claims, not measured here.

## Architecture

| | Strands Decider v1 (E2B) | Strands Decider v2 (E2B) | Our design (§5) |
|---|---|---|---|
| Base | Gemma 4 E2B-it | Gemma 4 E2B-it | Gemma 4 E2B-it 4-bit |
| Trained weights | LoRA r16 + pointer head | LoRA r64, merged into a full bf16 model (10.2 GB); 3 seeds averaged | none (frozen); ~1M-param heads |
| Readout | pointer head: decoder state at the answer position and at each option's last token | **token readout**: 255 rows, one per answer code (A, B, …, IV), **initialised from the LM head's rows for those codes** and trained; read at the **last prompt token** | per-option marker states plus a final state, linear or MLP |
| Attention | causal | `prefix_bidir` on every layer: state tokens see the whole state, question tokens see the state plus their own question; no sliding window | causal, stock |
| Calibration | one temperature per type | one temperature for all types (1.5456) | one per kind |
| Data | 135,602 rows | 17.5M rows (8.9B tokens): 72% LLM-written from task specs, 6% generators, 22% from 200+ public datasets; 96% English | ~96k tasksource + ~3k Claude |
| Types | — | choice (2–255), noul, score (2–10 levels) | noul, choice, score, rank |
| Decision Index 0.3 public | **29.3** | **57.1** | not measured |

Other details:
- **Several questions per state.** Answers don't depend on the other questions; each extra question costs only its own tokens (62 ms for 1 and 92 ms for 30 on an H100).
- **No truncation:** prompts up to 32k tokens are refused, not cut.
- **Options as codes.** They're listed in the prompt under codes A, B, …, so any option set works with the fixed readout. Noul and score use the same readout.

## What this means for us

1. **Our frozen heads have less capacity than v1, which scored 29.3.** v1 already had a LoRA under its head. The generic sweep result (noul near chance, score worse than uniform, see the diagnosis) is in line with this. It's possibly worse than it should be because of a training defect, but frozen heads were never going to approach v2's 57.
2. **The cheapest idea worth taking is v2's token readout, initialised from the LM head.**
   - List the options under codes A, B, … and ask for the code (or yes/no for a noul).
   - Read the final hidden state at the last prompt token: the tap we already have, so no copied forward pass.
   - Score with the LM head's rows for those codes, then train a correction on top.
   - It starts exactly at today's zero-shot probe (term AUC 0.978, fidelity 0.949) and can only move away from it under training. For PopTalk's own decisions, the base model already knows the answer well, and that is where it matters.
3. **Bidirectional state attention** helps a lot in v2 (it's one of v1 → v2's three big changes). It needs custom masks and wouldn't share the cleanup model's KV cache. We ruled it out for the frozen design, and that still stands.
4. **A LoRA decider** would close most of the gap to v2. But it either detaches v7 per decision (the `loraEnabled` flags toggle v7; a second adapter set on the same layers isn't supported by the pinned mlx-swift-lm as far as we know), or needs its own model copy. Revisit only if PopTalk's own decisions need more than frozen heads give.
5. **Using Strands Decider itself:** a separate 10 GB bf16 model (about 2.5–3 GB at 4-bit) with `prefix_bidir` attention, so a custom runtime and extra RAM. That breaks the "no added RAM" premise.
