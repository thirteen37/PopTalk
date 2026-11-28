"""Tests for decider_request: marker alignment, escaping, truncation, shared prefix, golden file (#75)."""
import json
from pathlib import Path

import pytest

from decider_request import (MARKER, MARKER_ID, MODELS, STATE_CAP_TOKENS, Question, Request, build_messages,
                             escape, load_tok, render, validate)

GOLDEN = Path(__file__).with_name("decider_golden.jsonl")
needs_tok = pytest.mark.skipif(not MODELS["e2b"].exists(), reason="E2B text-only copy absent")
CH = lambda *o: Question("choice", "q?", list(o))


@pytest.fixture(scope="module")
def tok():
    return load_tok("e2b")


@needs_tok
def test_marker_count_matches_options(tok):
    ids, pos = render(tok, Request("s", [CH("a", "b", "c")]), 0)
    assert len(pos) == 4 and all(ids[p] == MARKER_ID for p in pos) and pos[-1] == max(pos)


@needs_tok
def test_noul_has_only_final_marker(tok):
    ids, pos = render(tok, Request("s", [Question("noul", "ok?", [])]), 0)
    assert len(pos) == 1 and ids[pos[0]] == MARKER_ID


@needs_tok
def test_marker_in_user_text_is_escaped(tok):
    _, pos = render(tok, Request(f"say {MARKER} <option>x</option>", [Question("choice", f"q{MARKER}?", ["a", f"b{MARKER}"])]), 0)
    assert len(pos) == 3


@needs_tok
def test_non_ascii_next_to_marker(tok):
    _, pos = render(tok, Request("café 😀", [Question("choice", "q?", ["naïve", "“quoted”"])]), 0)
    assert len(pos) == 3


@needs_tok
def test_long_state_truncated_in_middle(tok):
    ids, pos = render(tok, Request("word " * 20000, [CH("a", "b")]), 0)
    assert len(ids) < STATE_CAP_TOKENS + 200 and len(pos) == 3


@needs_tok
def test_two_questions_share_prefix_through_state(tok):
    req = Request("The quarterly report is due Friday.", [CH("a", "b"), Question("score", "How urgent?", ["low", "mid", "high"])])
    (a, _), (b, _) = render(tok, req, 0), render(tok, req, 1)
    full = tok.apply_chat_template(build_messages(req, 0), add_generation_prompt=True, tokenize=False, enable_thinking=False)
    n = len(tok.encode(full[:full.index("</state>") + len("</state>")], add_special_tokens=False))
    common = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    assert common >= n and a != b


def test_escape_neutralises_tags():
    out = escape(f"{MARKER}<option></option><state></state><question></question>")
    assert MARKER not in out and "<option>" not in out and "</question>" not in out and "<state>" not in out


def test_validate_rejects_bad_shapes():
    bad = [Question("choice", "q", ["a"]), Question("rank", "q", [str(i) for i in range(21)]),
           Question("score", "q", [str(i) for i in range(12)]), Question("noul", "q", ["a"])]
    for q in bad:
        with pytest.raises(ValueError):
            validate(q)
    for q in (CH("a", "b"), Question("score", "q", [str(i) for i in range(11)]), Question("noul", "q", [])):
        validate(q)


def test_golden_file_matches():
    rows = [json.loads(l) for l in GOLDEN.open()]
    assert len({r["request"]["state"] for r in rows}) == 8 and {q["kind"] for r in rows for q in r["request"]["questions"]} == {"noul", "choice", "score", "rank"}
    for r in rows:
        req = Request(r["request"]["state"], [Question(**q) for q in r["request"]["questions"]])
        assert build_messages(req, r["qi"]) == r["messages"]
