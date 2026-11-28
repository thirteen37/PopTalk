"""Decision heads on frozen Gemma hidden states, their losses, temperature fit and export (#75).

NoulHead: p = sigmoid((w.h_final + b) / T_noul). OptionHead: s_i = w.[h_i ; h_final] + b (linear, or MLP 2H-256-1).
Losses take scores [B, K] with a bool mask [B, K] (pads False) and soft targets [B, K]; the loss is the mean over rows.
The temperatures are stored in config.json and applied by the consumer; the weights are trained at T = 1.
Export: adapters/decider-<base>-v1/{heads.safetensors, config.json}; the keys are the contract the Swift port reads.
"""
import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from safetensors.numpy import load_file, save_file

from decider_request import MARKER, MARKER_ID, PROMPT_VERSION, STATE_CAP_TOKENS

NEG = -1e9
EMD_WEIGHT = 0.5
BASE_IDS = {"e2b": "mlx-community/gemma-4-e2b-it-4bit", "e4b": "mlx-community/gemma-4-e4b-it-4bit"}  # alias -> ModelSettings id
KINDS = ("noul", "choice", "score", "rank")


class NoulHead(nn.Module):
    def __init__(self, H: int):
        super().__init__()
        self.lin = nn.Linear(H, 1)

    def __call__(self, final):  # [B, H] -> logit [B]
        return self.lin(final)[:, 0]


class OptionHead(nn.Module):
    def __init__(self, H: int, mlp: bool = False):
        super().__init__()
        self.mlp = mlp
        if mlp:
            self.l0, self.l2 = nn.Linear(2 * H, 256), nn.Linear(256, 1)
        else:
            self.lin = nn.Linear(2 * H, 1)

    def __call__(self, opts, final):  # [B, K, H], [B, H] -> scores [B, K]
        x = mx.concatenate([opts, mx.broadcast_to(final[:, None], opts.shape)], axis=-1)
        return (self.l2(nn.gelu(self.l0(x))) if self.mlp else self.lin(x))[..., 0]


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


def fit_temperature(logits, targets) -> float:
    """T in [0.25, 8] minimising the NLL of softmax(logits / T) against soft targets [N, K]; dense log grid."""
    z, t = np.asarray(logits, np.float64), np.asarray(targets, np.float64)
    Ts = np.exp(np.linspace(np.log(0.25), np.log(8), 400))
    def nll(T):
        x = z / T
        x = x - x.max(-1, keepdims=True)
        return -(t * (x - np.log(np.exp(x).sum(-1, keepdims=True)))).sum(-1).mean()
    return float(Ts[int(np.argmin([nll(T) for T in Ts]))])


def _weights(nh: NoulHead, oh: OptionHead) -> dict:
    w = {"noul.weight": nh.lin.weight, "noul.bias": nh.lin.bias}
    if oh.mlp:
        w |= {"option.0.weight": oh.l0.weight, "option.0.bias": oh.l0.bias,
              "option.2.weight": oh.l2.weight, "option.2.bias": oh.l2.bias}
    else:
        w |= {"option.weight": oh.lin.weight, "option.bias": oh.lin.bias}
    return {k: np.array(v, dtype=np.float32) for k, v in w.items()}


def export(root: Path, nh: NoulHead, oh: OptionHead, base: str, layer, temperature: dict, position: str = "marker") -> Path:
    d = Path(root) / f"decider-{base}-v1"
    d.mkdir(parents=True, exist_ok=True)
    save_file(_weights(nh, oh), str(d / "heads.safetensors"))
    (d / "config.json").write_text(json.dumps({
        "base": BASE_IDS.get(base, base), "layer": layer, "finalPosition": position, "marker": MARKER, "markerId": MARKER_ID, "head": "mlp" if oh.mlp else "linear",
        "temperature": {k: temperature[k] for k in KINDS}, "promptVersion": PROMPT_VERSION,
        "stateCap": STATE_CAP_TOKENS}, indent=1, ensure_ascii=False))
    return d


def load_heads(d: Path):
    c = json.loads((Path(d) / "config.json").read_text())
    w = load_file(str(Path(d) / "heads.safetensors"))
    H = w["noul.weight"].shape[1]
    nh, oh = NoulHead(H), OptionHead(H, c["head"] == "mlp")
    mods = {"noul": nh.lin} | ({"option.0": oh.l0, "option.2": oh.l2} if oh.mlp else {"option": oh.lin})
    for p, m in mods.items():
        m.weight, m.bias = mx.array(w[f"{p}.weight"]), mx.array(w[f"{p}.bias"])
    return nh, oh, c
