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


@needs_tok
def test_truncation_exact(tok):
    state = "alpha beta gamma delta epsilon zeta eta theta"
    n = len(tok.encode(state, add_special_tokens=False))
    cap = 6
    ids = tok.encode(state, add_special_tokens=False)
    want = tok.decode(ids[:3]) + " […] " + tok.decode(ids[n - 3:])
    assert want == "alpha beta gamma […]  zeta eta theta"
    assert f"<state>{want}</state>" in build_messages(Request(state, [CH("a", "b")]), 0, tok, cap)[1]["content"]


@needs_tok
def test_escape_cannot_push_past_cap(tok):
    state = "<option>" * 40
    content = build_messages(Request(state, [CH("a", "b")]), 0, tok, 8)[1]["content"]
    inner = content[len("<state>"):content.index("</state>")]
    assert len(tok.encode(inner, add_special_tokens=False)) <= 8 + 3  # cap plus the joiner


@needs_tok
def test_golden_file_matches(tok):
    rows = [json.loads(l) for l in GOLDEN.open()]
    assert len({r["request"]["state"] for r in rows}) == 11 and {q["kind"] for r in rows for q in r["request"]["questions"]} == {"noul", "choice", "score", "rank"}
    assert any("[…]" in r["messages"][1]["content"] for r in rows)
    for r in rows:
        req = Request(r["request"]["state"], [Question(**q) for q in r["request"]["questions"]])
        cap = r.get("cap", STATE_CAP_TOKENS)
        assert build_messages(req, r["qi"], tok, cap) == r["messages"]
        assert render(tok, req, r["qi"], cap) == (r["ids"], r["marker_positions"])


# --- decider_data (Task 2) ---
from decider_data import norm_state, to_rows, drop_overlap  # noqa: E402

COPA = {"state": "The girl kept talking to her friend. What was the cause of this?", "kind": "choice",
        "options": "['Her friend sat next to her at lunch.', 'Her friend forgot to bring his lunch.']", "target": "[1.0, 0.0]",
        "question": "Select the option that best answers the question.", "source": "balanced-copa", "id": "c:train:1",
        "group_id": "c:train:1", "license_use": "commercial"}


def test_norm_state_collapses_case_space_punct():
    assert norm_state("Hello,  World!") == norm_state("hello world")


def test_to_rows_keeps_soft_targets():
    (r,) = to_rows(COPA)
    assert r["target"] == [1.0, 0.0] and r["kind"] == "choice" and len(r["options"]) == 2 and r["source"] == "balanced-copa"
    (s,) = to_rows({**COPA, "kind": "score", "options": "['a', 'b', 'c']", "target": "[0.0, 0.25, 0.75]"})
    assert s["target"] == [0.0, 0.25, 0.75]
    (n,) = to_rows({**COPA, "kind": "noul", "options": "[]", "target": "[0.166]"})
    assert n["target"] == [0.166] and n["options"] == []


def test_to_rows_drops_invalid():
    assert to_rows({**COPA, "options": "['only one']", "target": "[1.0]"}) == []
    assert to_rows({**COPA, "target": "[0.3, 0.3]"}) == []


def test_overlap_drop():
    rows = [to_rows(COPA)[0], to_rows({**COPA, "state": "Other state."})[0]]
    kept, n = drop_overlap(rows, {norm_state("the girl kept talking to her friend what was the cause of this")})
    assert [r["state"] for r in kept] == ["Other state."] and n == 1


def test_pick_cap_and_pick():
    from decider_data import pick, pick_cap
    assert pick_cap([100] * 95 + [5000] * 5) == 256 and pick_cap([700] * 10) == 768 and pick_cap([9000] * 10) == 2048
    meta = [("a", "choice", f"a{i}") for i in range(1000)] + [("b", "noul", f"b{i}") for i in range(50)]
    got = pick(meta, 2000, 1)  # per-source cap 60: the 50-row source is kept whole, the 1000-row one is cut to 60
    assert sum(i[0] == "b" for i in got) == 50 and sum(i[0] == "a" for i in got) == 60
