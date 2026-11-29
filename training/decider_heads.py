"""Code readout on the frozen model's last-token state, its losses, temperature fit and export (#75, plan 7).

CodeReadout: logits = softcap(h @ R.T, 30) + b over 22 rows: the codes A..T (rows 0-19), then yes (20) and no (21).
init_from_lm_head copies the LM head's rows for those tokens (the tied embedding, dequantized), so step 0 is the
zero-shot model. noul: z = l_yes - l_no, p = sigmoid(z / T); choice, score, rank: the question's first K codes,
softmax(l / T) (a rank orders by logit). Losses take scores [B, K] with a bool mask [B, K] (pads False) and soft
targets [B, K]; the loss is the mean over rows. Temperatures are fit per kind and applied by the consumer.
Export: adapters/decider-<base>-v2/{heads.safetensors, config.json}; the keys are the contract the Swift port reads.
"""
import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from safetensors.numpy import load_file, save_file

from decider_request import PROMPT_VERSION, STATE_CAP_TOKENS

NEG = -1e9
EMD_WEIGHT = 0.5
SOFTCAP = 30.0  # E2B and E4B final_logit_softcapping
YES, NO = 20, 21
BASE_IDS = {"e2b": "mlx-community/gemma-4-e2b-it-4bit", "e4b": "mlx-community/gemma-4-e4b-it-4bit"}  # alias -> ModelSettings id
KINDS = ("noul", "choice", "score", "rank")


class CodeReadout(nn.Module):
    def __init__(self, R0, b0=None):
        super().__init__()
        self.weight = mx.array(R0, dtype=mx.float32)
        self.bias = mx.zeros(self.weight.shape[0]) if b0 is None else mx.array(b0, dtype=mx.float32)
        self._r0 = self.weight  # "_": not a parameter

    def __call__(self, h):  # [N, H] -> [N, 22]
        return mx.tanh(h @ self.weight.T / SOFTCAP) * SOFTCAP + self.bias

    def drift(self):
        return mx.sum((self.weight - self._r0) ** 2)


def init_from_lm_head(model, answer_ids: dict) -> CodeReadout:
    """Embedding lookup dequantizes the rows, the same weights embed_tokens.as_linear multiplies by."""
    ids = mx.array([*answer_ids["codes"], answer_ids["yes"], answer_ids["no"]])
    return CodeReadout(model.model.embed_tokens(ids).astype(mx.float32))


def _masked(s, mask):
    return mx.where(mask, s, NEG)


def noul_loss(logit, p):
    return mx.mean(nn.losses.binary_cross_entropy(logit, p, with_logits=True))


def choice_loss(s, t, mask):
    return -mx.mean(mx.sum(t * (_masked(s, mask) - mx.logsumexp(_masked(s, mask), axis=-1, keepdims=True)), axis=-1))


def score_loss(s, t, mask):
    q = mx.softmax(_masked(s, mask), axis=-1)
    emd = mx.sum(mx.abs(mx.cumsum(q, axis=-1) - mx.cumsum(t, axis=-1)), axis=-1)
    return choice_loss(s, t, mask) + EMD_WEIGHT * mx.mean(emd)


def rank_loss(s, t, mask):
    """Plackett-Luce over the order of the target (descending, ties by option index; pads last)."""
    order = mx.array(np.argsort(-np.where(np.array(mask), np.array(t), -1.0), axis=-1, kind="stable"))
    ss = mx.take_along_axis(_masked(s, mask), order, axis=-1)
    m = mx.take_along_axis(mask, order, axis=-1)
    suffix = mx.logcumsumexp(ss, axis=-1, reverse=True)
    return -mx.mean(mx.sum(mx.where(m, ss - suffix, 0.0), axis=-1))


LOSS = {"choice": choice_loss, "score": score_loss, "rank": rank_loss}


def fit_temperature(logits, targets, warn=True) -> float:
    """T in [0.25, 32] minimising the NLL of softmax(logits / T) against soft targets [N, K]; dense log grid. The top
    is wide because the zero-shot readout's softcapped logits are overconfident on soft targets."""
    z, t = np.asarray(logits, np.float64), np.asarray(targets, np.float64)
    Ts = np.exp(np.linspace(np.log(0.25), np.log(32), 600))
    def nll(T):
        x = z / T
        x = x - x.max(-1, keepdims=True)
        return -(t * (x - np.log(np.exp(x).sum(-1, keepdims=True)))).sum(-1).mean()
    i = int(np.argmin([nll(T) for T in Ts]))
    if warn and i in (0, len(Ts) - 1):
        print(f"warning: temperature {Ts[i]:.3g} is at the edge of the grid [0.25, 32]", flush=True)
    return float(Ts[i])


def export(root: Path, ro: CodeReadout, base: str, answer_ids: dict, temperature: dict, lam: float) -> Path:
    d = Path(root) / f"decider-{base}-v2"
    d.mkdir(parents=True, exist_ok=True)
    save_file({"readout.weight": np.array(ro.weight, np.float32), "readout.bias": np.array(ro.bias, np.float32)},
              str(d / "heads.safetensors"))
    (d / "config.json").write_text(json.dumps({
        "base": BASE_IDS.get(base, base), "promptVersion": PROMPT_VERSION, "answerIds": answer_ids, "softcap": SOFTCAP,
        "layer": "final", "finalPosition": "last", "temperature": {k: temperature[k] for k in KINDS},
        "stateCap": STATE_CAP_TOKENS, "lam": lam}, indent=1))
    return d


def load_heads(d: Path):
    c = json.loads((Path(d) / "config.json").read_text())
    w = load_file(str(Path(d) / "heads.safetensors"))
    return CodeReadout(w["readout.weight"], w["readout.bias"]), c
