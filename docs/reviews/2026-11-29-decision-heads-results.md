# Decision heads (#75): E2B results, stopped

Status: stopped after the E2B transfer gates failed (2026-11-29). E4B will be tried next. Design: `docs/plans/2026-11-29-decision-heads.md` §7 (Revision 2, frozen base + code readout).

## What was built (branch `decider-75`)
- **Prompt contract (`decider-v2`).** Python `training/decider_request.py` and Swift `DecisionPrompt.swift` render the same ids on all 15 golden rows.
- **Data: 98,418 train rows** (tasksource jev typed decisions, commercial-licence, English, Decision Index overlap dropped), plus 2,938 Claude-written PopTalk decisions.
- **Training pipeline:**
  - Feature extraction (final hidden state at the last prompt token, cached-prefix grouping).
  - Readout `R` [22×H], initialised from the LM head rows for `A`–`T`, `yes` and `no`.
  - Temperature per kind, export to `adapters/decider-<base>-v2/`.
- **Swift runtime: `MLXProvider.decide`.**
  - v7 bypass through `loraEnabled` flags (~1 µs).
  - `GenerationGate`, hidden-state tap, prefix cache for several questions on one state.
  - `PoptalkBench --decide`.
- **Eval:** `decider_eval.py` (transfer gates, golden scores, Swift drift bridge) and `decider_index_engine.py` (Decision Index kit engine).

## E2B results
Dev set (tasksource + Claude rows), trained against the untrained (zero-shot) readout:

| Kind | n | Uniform | Prior | Zero-shot | Trained |
|---|---|---|---|---|---|
| noul AUC | 740 | 0.500 | 0.500 | 0.583 | **0.705** |
| choice accuracy | 3,777 | 0.368 | 0.447 | 0.472 | **0.554** |
| score accuracy | 400 | 0.255 | 0.420 | 0.312 | **0.477** |
| rank top-1 | 44 | 0.182 | 0.182 | 0.409 | **0.477** |

- The weight-penalty sweep picked `lam = 0` (calibrated dev loss 1.015, against 1.129 at `lam = 1`).
- Temperatures: noul 1.17, choice 1.13, score 1.11, rank 3.80.

PopTalk transfer gates (held-out pairs; baselines re-run back to back, same machine):

| Gate | Existing zero-shot probe | Decider zero-shot | Decider trained | Required |
|---|---|---|---|---|
| term AUC | 0.978 (`term_probe.py`) | 0.958 | 0.944 | ≥ 0.978 |
| term P / R at p = 0.5 | — | 0 / 0 | 0.913 / 0.636 | ≥ 0.90 / ≥ 0.75 |
| fidelity AUC | 0.949 (`fidelity_probe.py --prompt rules-sys`) | 0.789 | 0.817 | ≥ 0.949 |

ECE per kind was not evaluated: `decider_eval.py --report` passes an empty calibration dict (gap, see below).

## Why it failed
Most of the loss comes from the prompt, not from training:
- **The decider zero-shot readout already scores below the existing probes.** It reads the same LM-head rows on the same frozen model.
- **The only difference is the wording.** The transfer questions are one generic line. For fidelity it is "Is the cleaned text faithful at this level? At this level …". The probes use task prompts: `rules-sys` puts the full fidelity rules in a system prompt.
- **Training moves little:** +0.03 fidelity AUC, −0.014 term AUC. With a frozen model, a 22-row readout cannot add task knowledge the prompt left out.

Generic decisions improve with training but stay weak (noul AUC 0.71). For comparison, Strands Decider v2 trains a LoRA r64 with bidirectional state attention on 17.5M rows (`docs/reviews/2026-11-29-strands-decider-v2-notes.md`).

## Not run
- Speed gates on an idle GPU. A contended smoke run gave cold noul 114 ms and 10-option rank 150 ms (gates 60 / 120 ms).
- Swift drift gate on dev, the ~700-token cached-prefix bit-exact test, and regenerating `training/decider_golden_scores.jsonl`. It still holds the zero-shot fixture scores.
- Decision Index (would be unofficial: the suite can't be imported without the gated HLE set).
- E4B.

## For the E4B attempt
1. **Reword before retraining.**
   - Give the term and fidelity transfer requests the probes' own rules text, in the state or the question.
   - Re-score with the untrained readout first: it measures the prompt alone in minutes.
   - The same applies to E2B, which was never re-scored this way.
2. **Check E4B's answer tokens.** Confirm bare `A`–`T` and lowercase `yes`/`no` are single tokens.
3. **Then extract** (~4–5 h at E4B's width), train and gate as for E2B. Commands are in `.superpowers/sdd/2026-11-29-decision-heads-plan/task-10-report.md`.
4. **Fix the eval gap:** feed the tasksource test split to `report()` so the ECE gates are measured.
5. **If wording doesn't close the gap,** the remaining option is a LoRA decider. It costs a v7 detach per decision or a second model copy (Strands notes, point 4).
