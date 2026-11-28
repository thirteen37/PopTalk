"""Typed decision request rendering for the decision heads (#75, docs/plans/2026-11-29-decision-heads.md 5.1).

One chat prompt per (request, question): `<state>` first, then the question suffix, so every question of a request
shares the token prefix through `</state>` (cacheable). Each option ends in MARKER; a final MARKER closes the suffix.
The text format is a contract: the Swift port is tested against decider_golden.jsonl.
"""
import re
import shutil
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

PROMPT_VERSION = "decider-v1"
MARKER = "⟦"
MARKER_ID = 254634  # one token in both the E2B and E4B tokenizers; asserted below when the copies exist
# ponytail: 1536 is a guess; revisit from the tasksource length distribution (Task 2).
STATE_CAP_TOKENS = 1536
MODELS = {m: Path.home() / f"Library/Application Support/Poptalk/models/gemma-4-{m}-it-4bit-text" for m in ("e2b", "e4b")}
SYSTEM = ("You make one decision about the text in <state>. Read the <question>, then each <option>; "
          f"a marker follows every option and a final marker closes the request.")


@dataclass
class Question:
    kind: Literal["noul", "choice", "score", "rank"]
    question: str
    options: list[str]


@dataclass
class Request:
    state: str
    questions: list[Question]


def load_tok(model: str):
    """Tokenizer only. Copies the tokenizer files aside: the model's config.json trips transformers' strict validation."""
    from transformers import AutoTokenizer
    d = Path(tempfile.mkdtemp())
    for f in ("tokenizer.json", "tokenizer_config.json", "chat_template.jinja"):
        shutil.copy(MODELS[model] / f, d / f)
    try:
        return AutoTokenizer.from_pretrained(d)
    finally:
        shutil.rmtree(d)


def escape(text: str) -> str:
    """Neutralise MARKER and our tags in user text so they can't forge a marker or a section."""
    return re.sub(r"<(/?)(option|state|question)>", r"< \1\2>", text.replace(MARKER, "["))


def validate(q: Question):
    n = len(q.options)
    if q.kind == "noul" and n or q.kind in ("choice", "rank") and not 2 <= n <= 20 or q.kind == "score" and n > 11:
        raise ValueError(f"bad {q.kind} question with {n} options")


def prefix_messages(state: str) -> list[dict]:
    return [{"role": "system", "content": SYSTEM}, {"role": "user", "content": f"<state>{escape(state)}</state>"}]


def question_suffix(q: Question) -> str:
    opts = "".join(f"\n<option>{escape(o)}</option>{MARKER}" for o in q.options)
    return f"<question>{escape(q.question)}</question>{opts}\n{MARKER}"


def build_messages(req: Request, qi: int) -> list[dict]:
    q = req.questions[qi]
    validate(q)
    sys_, user = prefix_messages(req.state)
    return [sys_, {"role": "user", "content": f"{user['content']}\n{question_suffix(q)}"}]


def truncate(tok, state: str) -> str:
    """Keep the head and tail of an over-long state, dropping the middle."""
    ids = tok.encode(state, add_special_tokens=False)
    if len(ids) <= STATE_CAP_TOKENS:
        return state
    h = STATE_CAP_TOKENS // 2
    return tok.decode(ids[:h]) + " […] " + tok.decode(ids[-h:])


def render(tok, req: Request, qi: int) -> tuple[list[int], list[int]]:
    msgs = build_messages(Request(truncate(tok, req.state), req.questions), qi)
    text = tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
    ids = tok.encode(text, add_special_tokens=False)  # the template already emits <bos>
    return ids, [i for i, t in enumerate(ids) if t == MARKER_ID]


for _m in MODELS:
    if MODELS[_m].exists():
        assert load_tok(_m).encode(MARKER, add_special_tokens=False) == [MARKER_ID], f"{_m}: marker is not one token"
