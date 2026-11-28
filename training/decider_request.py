"""Typed decision request rendering for the decision heads (#75, docs/plans/2026-11-29-decision-heads.md 5.1).

One chat prompt per (request, question): `<state>` first, then the question suffix, so every question of a request
shares the token prefix through `</state>` (cacheable). Each option ends in MARKER; a final MARKER closes the suffix.
The text format is a contract: the Swift port is tested against decider_golden.jsonl (messages, ids, marker positions).

State cap: user text is escaped first, then, if its tokens (add_special_tokens=False) exceed the cap, it becomes
decode(first cap//2 tokens) + " […] " + decode(last cap//2 tokens). A cut inside a multi-byte character decodes to
U+FFFD, as the tokenizer's decode does. The cap counts state tokens only; the joiner and the rest of the prompt add to it.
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
# Measured on 5k tasksource train states (E2B tokens): p50 47, p90 487, p95 775, p99 2252; 1024 is the smallest multiple of 256 covering 95%.
STATE_CAP_TOKENS = 1024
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


def truncate(tok, state: str, cap: int = STATE_CAP_TOKENS) -> str:
    """Keep the head and tail of an over-long state, dropping the middle."""
    ids = tok.encode(state, add_special_tokens=False)
    if len(ids) <= cap:
        return state
    return tok.decode(ids[:cap // 2]) + " […] " + tok.decode(ids[len(ids) - cap // 2:])


def prefix_messages(state: str, tok=None, cap: int = STATE_CAP_TOKENS) -> list[dict]:
    """Escape, then cap (only when a tokenizer is given), so escaping can't push the state past the cap."""
    state = escape(state)
    state = truncate(tok, state, cap) if tok else state
    return [{"role": "system", "content": SYSTEM}, {"role": "user", "content": f"<state>{state}</state>"}]


def question_suffix(q: Question) -> str:
    opts = "".join(f"\n<option>{escape(o)}</option>{MARKER}" for o in q.options)
    return f"<question>{escape(q.question)}</question>{opts}\n{MARKER}"


def build_messages(req: Request, qi: int, tok=None, cap: int = STATE_CAP_TOKENS) -> list[dict]:
    q = req.questions[qi]
    validate(q)
    sys_, user = prefix_messages(req.state, tok, cap)
    return [sys_, {"role": "user", "content": f"{user['content']}\n{question_suffix(q)}"}]


def render(tok, req: Request, qi: int, cap: int = STATE_CAP_TOKENS) -> tuple[list[int], list[int]]:
    msgs = build_messages(req, qi, tok, cap)
    text = tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
    ids = tok.encode(text, add_special_tokens=False)  # the template already emits <bos>
    return ids, [i for i, t in enumerate(ids) if t == MARKER_ID]


for _m in MODELS:
    if MODELS[_m].exists():
        assert load_tok(_m).encode(MARKER, add_special_tokens=False) == [MARKER_ID], f"{_m}: marker is not one token"
