"""The Python decider as a Decision Index engine (#75): `decision_index run --engine decider_index_engine:DeciderEngine`.

Maps the kit's request to ours: `state` (JSON text if not a string) is the state, each question one of ours:
`choice` (criteria descriptions, in order, are the options) or `noul` (instructions are the question). The kit has no
score or rank kinds. Options: `model` (base, default e2b), `heads` (dir, default adapters/decider-<model>-v2),
`allow_truncate=true` (our state cap cuts the middle of a state over STATE_CAP_TOKENS; the kit says never cut, so the
default refuses it as Unsupported).

Needs training's environment plus the kit: from the repo root
    PYTHONPATH=training uv run --project training --with-editable training/out/decision-index \\
        python -m decision_index run --engine decider_index_engine:DeciderEngine --model e2b \\
        --option heads=<dir> --rows <rows.jsonl.gz> --out <dir>
"""
from pathlib import Path

from decision_index.engines import Engine, Unsupported
from decision_index.engines.base import text

from decider_eval import build_scorer
from decider_request import STATE_CAP_TOKENS, Question, Request, escape

HERE = Path(__file__).parent


def to_request(state, questions) -> tuple[Request, list]:
    """(our Request, per kept question key, its option keys); raises Unsupported for what the heads can't take."""
    qs, keys = [], []
    for q in questions.values():
        if q["type"] == "noul":
            qs.append(Question("noul", text(q.get("instructions", "")), [])); keys.append(None)
        elif q["type"] == "choice":
            k = list(q["criteria"])
            if not 2 <= len(k) <= 20:
                raise Unsupported(f"{len(k)} options; the readout has 20 codes")
            qs.append(Question("choice", text(q.get("instructions", "")), [text(q["criteria"][x]) or x for x in k])); keys.append(k)
        else:
            raise Unsupported("Unsupported question type " + str(q["type"]))
    return Request(text(state), qs), keys


class DeciderEngine(Engine):
    name = "decider"
    latency = "In-process request wall time: render, last-token readout per question; excludes model loading."

    def __init__(self, model="e2b", heads=None, allow_truncate=False, **options):
        super().__init__(model=model, heads=heads, allow_truncate=allow_truncate, **options)
        from decider_features import load
        self.base, self.allow_truncate = model, bool(allow_truncate)
        self.heads = Path(heads) if heads else HERE.parent / "adapters" / f"decider-{model}-v2"
        self.tok = load(model)[1]
        self.score = build_scorer(model, self.heads)
        self.provenance = {"repo": "poptalk", "base": model, "heads": self.heads.name}

    def __call__(self, state, questions):
        req, keys = to_request(state, questions)
        if not self.allow_truncate and len(self.tok.encode(escape(req.state), add_special_tokens=False)) > STATE_CAP_TOKENS:
            raise Unsupported(f"state over {STATE_CAP_TOKENS} tokens; the decider cuts its middle")
        answers = {}
        for (k, q), opts, i in zip(questions.items(), keys, range(len(keys))):
            p = self.score(req, i)
            if opts is None:
                answers[k] = {"type": "noul", "noul": p[0]}
            else:
                probs = dict(zip(opts, p))
                answers[k] = {"type": "choice", "choice": max(opts, key=probs.get), "probabilities": probs}
        return {"model": f"decider-{self.base}", "answers": answers}, None
