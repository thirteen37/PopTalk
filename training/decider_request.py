"""Typed decision request rendering for the decision heads (#75, docs/plans/2026-11-29-decision-heads.md 7).

One user message per (request, question): `<state>` first, then `<question>`, the options one per line under the codes
`A.` … `T.` (score levels lowest first), then the kind's answer instruction; the chat template adds the generation
prompt (thinking off). The readout is the last prompt token, where the model would emit its answer code or yes/no.
Every question of a request shares the token prefix through `</state>` (cacheable). The text format is a contract: the
Swift port is tested against decider_golden.jsonl (messages, ids, answer ids).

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

PROMPT_VERSION = "decider-v2"
CODES = [chr(65 + i) for i in range(20)]
ANSWER = {"noul": "Answer yes or no.", "choice": "Answer with the letter of the best option.",
          "score": "Answer with the letter of the level.", "rank": "Answer with the letter of the best option."}
# Spellings base E2B emits first after the generation prompt (zero-shot top-1 on dev requests, #75 Revision 2 report).
CODE_SPELLING, YES, NO = "{}", "yes", "no"
# Measured on 5k tasksource train states (E2B tokens): p50 47, p90 487, p95 775, p99 2252; 1024 is the smallest multiple of 256 covering 95%.
STATE_CAP_TOKENS = 1024
MODELS = {m: Path.home() / f"Library/Application Support/Poptalk/models/gemma-4-{m}-it-4bit-text" for m in ("e2b", "e4b")}
_CODE_AT_LINE = re.compile(r"^([A-T])\. ", re.M)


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


def escape(text: str, option: bool = False) -> str:
    """Neutralise our tags in user text so it can't forge a section; in option text also a line opening with a code
    ("B. "), so a multi-line option can't forge the next option."""
    text = re.sub(r"<(/?)(state|question)>", r"< \1\2>", text)
    return _CODE_AT_LINE.sub(r"\1) ", text) if option else text


def validate(q: Question):
    n = len(q.options)
    if q.kind == "noul" and n or q.kind in ("choice", "rank") and not 2 <= n <= 20 or q.kind == "score" and not 2 <= n <= 11:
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
    return [{"role": "user", "content": f"<state>{state}</state>"}]


def question_suffix(q: Question) -> str:
    opts = "".join(f"{c}. {escape(o, True)}\n" for c, o in zip(CODES, q.options))
    return f"<question>{escape(q.question)}</question>\n{opts}{ANSWER[q.kind]}"


def build_messages(req: Request, qi: int, tok=None, cap: int = STATE_CAP_TOKENS) -> list[dict]:
    q = req.questions[qi]
    validate(q)
    (user,) = prefix_messages(req.state, tok, cap)
    return [{"role": "user", "content": f"{user['content']}\n{question_suffix(q)}"}]


def render(tok, req: Request, qi: int, cap: int = STATE_CAP_TOKENS) -> list[int]:
    msgs = build_messages(req, qi, tok, cap)
    text = tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
    return tok.encode(text, add_special_tokens=False)  # the template already emits <bos>


def answer_token_ids(tok) -> dict:
    """{codes: [20 ids], yes, no}: the readout rows, each the one token the model emits for that answer."""
    def one(w):
        ids = tok.encode(w, add_special_tokens=False)
        assert len(ids) == 1, f"{w!r} is {len(ids)} tokens"
        return ids[0]
    return {"codes": [one(CODE_SPELLING.format(c)) for c in CODES], "yes": one(YES), "no": one(NO)}
