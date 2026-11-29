"""Tests for decider_request: code layout, escaping, truncation, shared prefix, answer tokens, golden file (#75)."""
import json
import re
from pathlib import Path

import pytest

from decider_request import (ANSWER, CODES, MODELS, STATE_CAP_TOKENS, Question, Request, answer_token_ids, build_messages,
                             escape, load_tok, render, validate)

GOLDEN = Path(__file__).with_name("decider_golden.jsonl")
needs_tok = pytest.mark.skipif(not MODELS["e2b"].exists(), reason="E2B text-only copy absent")
CH = lambda *o: Question("choice", "q?", list(o))
CODE_LINE = re.compile(r"^[A-T]\. ", re.M)


@pytest.fixture(scope="module")
def tok():
    return load_tok("e2b")


def _content(req, qi=0, tok=None):
    return build_messages(req, qi, tok)[-1]["content"]


def test_codes_one_per_line_then_answer():
    c = _content(Request("s", [CH("a", "b", "c")]))
    assert c == "<state>s</state>\n<question>q?</question>\nA. a\nB. b\nC. c\n" + ANSWER["choice"]
    assert len(build_messages(Request("s", [CH("a", "b")]), 0)) == 1  # one user message, no system prompt
    assert CODES[0] == "A" and CODES[-1] == "T" and len(CODES) == 20


def test_noul_has_no_codes():
    c = _content(Request("s", [Question("noul", "ok?", [])]))
    assert c.endswith("</question>\nAnswer yes or no.") and not CODE_LINE.search(c)


def test_code_pattern_in_option_is_escaped():
    req = Request("A. state line", [Question("choice", "B. q?", ["x\nB. forged", "C. leading", "y"])])
    assert len(CODE_LINE.findall(_content(req))) == 3
    assert "A. state line" in _content(req) and "B. q?" in _content(req)  # inside tags: unambiguous, left alone


@needs_tok
def test_render_ends_with_generation_prompt(tok):
    req = Request("s", [CH("a", "b", "c")])
    kw = dict(tokenize=False, enable_thinking=False)
    gen = tok.apply_chat_template(build_messages(req, 0), add_generation_prompt=True, **kw)
    body = tok.apply_chat_template(build_messages(req, 0), add_generation_prompt=False, **kw)
    tail = tok.encode(gen[len(body):], add_special_tokens=False)
    ids = render(tok, req, 0)
    assert gen.startswith(body) and tail and ids[-len(tail):] == tail and ids == tok.encode(gen, add_special_tokens=False)


@needs_tok
def test_answer_tokens_single(tok):
    a = answer_token_ids(tok)
    assert len(a["codes"]) == len(set(a["codes"])) == 20 and a["yes"] != a["no"]
    assert len({*a["codes"], a["yes"], a["no"]}) == 22


@needs_tok
def test_non_ascii_renders(tok):
    req = Request("café 😀", [Question("choice", "q?", ["naïve", "“quoted”"])])
    assert len(CODE_LINE.findall(_content(req, tok=tok))) == 2 and render(tok, req, 0)


@needs_tok
def test_long_state_truncated_in_middle(tok):
    ids = render(tok, Request("word " * 20000, [CH("a", "b")]), 0)
    assert len(ids) < STATE_CAP_TOKENS + 200


@needs_tok
def test_two_questions_share_prefix_through_state(tok):
    req = Request("The quarterly report is due Friday.", [CH("a", "b"), Question("score", "How urgent?", ["low", "mid", "high"])])
    a, b = render(tok, req, 0), render(tok, req, 1)
    full = tok.apply_chat_template(build_messages(req, 0), add_generation_prompt=True, tokenize=False, enable_thinking=False)
    n = len(tok.encode(full[:full.index("</state>") + len("</state>")], add_special_tokens=False))
    common = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    assert common >= n and a != b


def test_escape_neutralises_tags():
    out = escape("<state></state><question></question>")
    assert "</question>" not in out and "<state>" not in out and "</state>" not in out


def test_validate_rejects_bad_shapes():
    bad = [Question("choice", "q", ["a"]), Question("rank", "q", [str(i) for i in range(21)]),
           Question("score", "q", [str(i) for i in range(12)]), Question("score", "q", []), Question("noul", "q", ["a"])]
    for q in bad:
        with pytest.raises(ValueError):
            validate(q)
    for q in (CH("a", "b"), CH(*map(str, range(20))), Question("score", "q", [str(i) for i in range(11)]), Question("noul", "q", [])):
        validate(q)


@needs_tok
def test_truncation_exact(tok):
    state = "alpha beta gamma delta epsilon zeta eta theta"
    n = len(tok.encode(state, add_special_tokens=False))
    cap = 6
    ids = tok.encode(state, add_special_tokens=False)
    want = tok.decode(ids[:3]) + " […] " + tok.decode(ids[n - 3:])
    assert want == "alpha beta gamma […]  zeta eta theta"
    assert f"<state>{want}</state>" in build_messages(Request(state, [CH("a", "b")]), 0, tok, cap)[-1]["content"]


@needs_tok
def test_escape_cannot_push_past_cap(tok):
    state = "<state>" * 40
    content = build_messages(Request(state, [CH("a", "b")]), 0, tok, 8)[-1]["content"]
    inner = content[len("<state>"):content.index("</state>")]
    assert len(tok.encode(inner, add_special_tokens=False)) <= 8 + 3  # cap plus the joiner


@needs_tok
def test_golden_file_matches(tok):
    rows = [json.loads(l) for l in GOLDEN.open()]
    assert len({r["request"]["state"] for r in rows}) == 13 and {q["kind"] for r in rows for q in r["request"]["questions"]} == {"noul", "choice", "score", "rank"}
    assert any("[…]" in r["messages"][-1]["content"] for r in rows)
    assert any("\nB) " in r["messages"][-1]["content"] for r in rows)  # the option-escape rule is pinned
    a = answer_token_ids(tok)
    for r in rows:
        req = Request(r["request"]["state"], [Question(**q) for q in r["request"]["questions"]])
        q, cap = req.questions[r["qi"]], r.get("cap", STATE_CAP_TOKENS)
        assert build_messages(req, r["qi"], tok, cap) == r["messages"]
        assert render(tok, req, r["qi"], cap) == r["ids"]
        assert r["answer_ids"] == ([a["yes"], a["no"]] if q.kind == "noul" else a["codes"][:len(q.options)])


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


# ---- heads, losses, calibration, export (Task 5) ----
import json as _json  # noqa: E402

import mlx.core as mx  # noqa: E402
import numpy as np  # noqa: E402
from safetensors.numpy import load_file, save_file  # noqa: E402

from decider_heads import (KINDS, CodeReadout, choice_loss, export, fit_temperature, init_from_lm_head, load_heads,  # noqa: E402
                           noul_loss, rank_loss, score_loss)
from decider_train import check_disjoint, fit, load_features  # noqa: E402

IDS = {"codes": list(range(100, 120)), "yes": 7, "no": 9}


def _lse(x):
    return float(np.log(np.exp(x).sum()))


def test_pl_loss_three_items():
    want = -(2 - _lse([2, 1, 0])) - (1 - _lse([1, 0]))
    got = rank_loss(mx.array([[2., 1., 0.]]), mx.array([[.6, .3, .1]]), mx.ones((1, 3), dtype=mx.bool_))
    assert abs(got.item() - want) < 1e-5
    # ties broken by option index: equal targets rank as 0, 1, 2
    tie = rank_loss(mx.array([[2., 1., 0.]]), mx.array([[1 / 3] * 3]), mx.ones((1, 3), dtype=mx.bool_))
    assert abs(tie.item() - want) < 1e-5


def test_losses_basic():
    m = mx.ones((1, 3), dtype=mx.bool_)
    s, t = mx.array([[0., 0., 0.]]), mx.array([[1., 0., 0.]])
    assert abs(choice_loss(s, t, m).item() - np.log(3)) < 1e-5
    # EMD term: all mass on bin 0 vs uniform prediction: cdf diff |1/3-1|+|2/3-1|+0 = 1; 0.5 weight
    assert abs(score_loss(s, t, m).item() - (np.log(3) + 0.5)) < 1e-5
    assert abs(noul_loss(mx.array([0.]), mx.array([0.3])).item() - np.log(2)) < 1e-5


def test_temperature_recovers_known_T():
    rng = np.random.default_rng(0)
    z = rng.normal(size=(4000, 4))
    p = np.exp(z) / np.exp(z).sum(1, keepdims=True)
    y = np.array([rng.choice(4, p=r) for r in p])
    t = np.eye(4)[y]
    assert abs(fit_temperature(z * 3, t) - 3) < 0.2


class _FakeLM:
    """The tied-embedding shape of mlx_lm's Gemma 4: model.model.embed_tokens, here 4-bit like the real one."""
    def __init__(self, V=128, H=64):
        import mlx.nn as nn
        self.model = nn.Module()
        self.model.embed_tokens = nn.QuantizedEmbedding.from_embedding(nn.Embedding(V, H), group_size=64, bits=4)


def test_step0_noul_equals_zero_shot_probe():
    from mlx_lm.models.gemma4_text import logit_softcap
    lm = _FakeLM()
    ro = init_from_lm_head(lm, IDS)
    h = mx.random.normal((5, 64))
    full = logit_softcap(30.0, lm.model.embed_tokens.as_linear(h))  # the zero-shot probe's logits
    L = ro(h)
    assert L.shape == (5, 22)
    assert mx.allclose(L[:, 20] - L[:, 21], full[:, 7] - full[:, 9], atol=1e-4).item()
    assert mx.allclose(L[:, :20], full[:, 100:120], atol=1e-4).item()


def _items(n, H, seed):
    """Mixed kinds whose answer is linear in h: noul by dim 0's sign, choice/score/rank by the largest of dims 1-3."""
    rng = np.random.default_rng(seed)
    out = []
    for j in range(n):
        h = rng.normal(size=H).astype(np.float32)
        k = ("noul", "choice", "score", "rank")[j % 4]
        t = np.array([float(h[0] > 0)], np.float32) if k == "noul" else np.eye(3, dtype=np.float32)[int(np.argmax(h[1:4]))]
        out.append({"kind": k, "h": h, "t": t, "key": None})
    return out


def test_lam_large_keeps_R_at_init():
    H = 8
    R0 = np.random.default_rng(3).normal(size=(22, H)).astype(np.float32)
    tr, dv = _items(256, H, 4), _items(64, H, 5)
    moved = {lam: np.abs(np.array(fit(tr, dv, R0, lam, steps=200, eval_every=50).weight) - R0).max() for lam in (0.0, 1e4)}
    assert moved[1e4] < 2e-3 and moved[0.0] > 20 * moved[1e4]


def test_calibrated_selection_prefers_well_ranked():
    """dev_loss compares readouts after calibrating each: an overconfident but well-ranked one (R0 x 5) beats a shrunk,
    worse-ranked one, though the raw T = 1 loss says the opposite."""
    from decider_train import _loss, dev_loss
    rng, H = np.random.default_rng(6), 8
    R0 = np.zeros((22, H), np.float32)
    R0[np.arange(20), np.arange(20) % H], R0[20, 0], R0[21, 0] = 1.0, 1.0, -1.0
    items = []
    for j in range(400):  # targets are exactly R0's (calibrated) probabilities
        h = rng.normal(size=H).astype(np.float32)
        t = np.array([1 / (1 + np.exp(-2 * h[0]))]) if j % 2 == 0 else np.exp(h[:4]) / np.exp(h[:4]).sum()
        items.append({"kind": ("noul", "choice")[j % 2], "h": h, "t": t.astype(np.float32), "key": None})
    over, bad = CodeReadout(R0 * 5), CodeReadout(0.2 * (R0 + 1.5 * rng.normal(size=R0.shape).astype(np.float32)))
    assert _loss(over, items)[0].item() > _loss(bad, items)[0].item()
    assert dev_loss(over, items) < dev_loss(bad, items)
    assert _loss(over, items, {"noul": 5., "choice": 5., "score": 1., "rank": 1.})[0].item() < _loss(over, items)[0].item()


def test_fit_temperature_warns_at_grid_edge(capsys):
    z = np.random.default_rng(0).normal(size=(200, 3)) * 1e3
    assert fit_temperature(z, np.full((200, 3), 1 / 3)) == pytest.approx(32) and "edge of the grid" in capsys.readouterr().out
    fit_temperature(z, np.full((200, 3), 1 / 3), warn=False)
    fit_temperature(np.eye(3)[[0, 1, 2] * 10] * 2, np.eye(3)[[0, 1, 2] * 10] * .8 + .2 / 3)
    assert capsys.readouterr().out == ""


def test_export_roundtrip(tmp_path):
    H = 8
    ro = CodeReadout(np.random.default_rng(0).normal(size=(22, H)).astype(np.float32), np.arange(22, dtype=np.float32))
    T = dict(noul=1., choice=2., score=1., rank=1.)
    d = export(tmp_path, ro, base="e2b", answer_ids=IDS, temperature=T, lam=0.01)
    from safetensors.numpy import load_file
    w = load_file(str(d / "heads.safetensors"))
    assert d.name == "decider-e2b-v2" and set(w) == {"readout.weight", "readout.bias"} and w["readout.weight"].shape == (22, H)
    ro2, c = load_heads(d)
    x = mx.random.normal((3, H))
    assert np.array_equal(np.array(ro(x)), np.array(ro2(x)))
    assert c == {"base": "mlx-community/gemma-4-e2b-it-4bit", "promptVersion": "decider-v2", "answerIds": IDS, "softcap": 30.0,
                 "layer": "final", "finalPosition": "last", "temperature": T, "stateCap": STATE_CAP_TOKENS, "lam": 0.01}


def test_check_disjoint():
    tr = [{"id": "a", "group_id": "g1"}]
    check_disjoint(tr, [{"id": "b", "group_id": "g2"}])
    for bad in ({"id": "a", "group_id": "g9"}, {"id": "z", "group_id": "g1"}):
        with pytest.raises(ValueError):
            check_disjoint(tr, [bad])
    with pytest.raises(ValueError):
        check_disjoint([{"id": "a", "example_id": "e"}], [{"id": "b", "example_id": "e"}])


def _shard(d, name, rows, h):
    save_file({"h_final": h.astype(np.float16), "row": np.array(rows, np.int32)}, str(d / f"{name}.safetensors"))


def test_load_features_synthetic_shards(tmp_path):
    H = 4
    d = tmp_path / "e2b"
    d.mkdir()
    h = np.arange(5 * H, dtype=np.float32).reshape(5, H)
    _shard(d, "test-000", [2, 0], h[:2]), _shard(d, "test-001", [1], h[2:3]), _shard(d, "test-rev-000", [0, 1], h[3:])
    f = load_features(tmp_path, "e2b", "test")
    assert sorted(f) == [0, 1, 2] and np.array_equal(f[2], h[0]) and np.array_equal(f[1], h[2])  # rev shards are not test
    r = load_features(tmp_path, "e2b", "test-rev")
    assert sorted(r) == [0, 1] and np.array_equal(r[0], h[3])


def test_main_end_to_end_mixed_kinds(tmp_path, capsys):
    import decider_train
    from decider_features import order
    rng = np.random.default_rng(2)
    H = 6
    kinds = [("noul", 0, [0.7]), ("choice", 3, [.2, .5, .3]), ("score", 4, [.1, .2, .3, .4]), ("rank", 3, [.5, .3, .2])]
    (tmp_path / "e2b").mkdir()
    save_file({"weight": rng.normal(size=(22, H)).astype(np.float32), "ids": np.array([*IDS["codes"], 7, 9], np.int32)},
              str(tmp_path / "e2b" / "readout0.safetensors"))
    def split(name, n, ids):
        rows = []
        for i in range(n):
            k, no, tg = kinds[i % 4]
            src = "poptalk/x" if i % 8 == 1 else "x"  # some choice rows render permuted
            rows.append({"id": f"{ids}{i}", "group_id": f"g{ids}{i}", "kind": k, "state": "s", "question": "q",
                         "options": [f"o{j}" for j in range(no)], "target": tg, "source": src})
        (tmp_path / f"rows-{name}.jsonl").write_text("\n".join(_json.dumps(r) for r in rows))
        if name != "test":
            _shard(tmp_path / "e2b", f"{name}-000", list(range(n)), rng.normal(size=(n, H)))
        return rows
    split("train", 40, "t"), split("dev", 20, "d"), split("test", 8, "x")
    row = {"kind": "choice", "id": "t1", "source": "poptalk/x", "options": list("abc"), "target": [.2, .5, .3]}
    assert np.allclose(decider_train._target(row), np.array(row["target"])[order(row, False)])  # rendered order
    decider_train.main(["--data", str(tmp_path), "--out", str(tmp_path / "a"), "--steps", "120", "--lams", "0,0.1"])
    o = capsys.readouterr().out
    assert all(w in o for w in ("uniform", "prior", "step0", "trained", "acc", "lam"))
    c = _json.loads((tmp_path / "a" / "decider-e2b-v2" / "config.json").read_text())
    assert c["answerIds"] == IDS and c["lam"] in (0.0, 0.1) and set(c["temperature"]) == {"noul", "choice", "score", "rank"}
    assert all(np.isfinite(v) and v > 0 for v in c["temperature"].values())
    decider_train.zero_shot(tmp_path, tmp_path, "e2b")
    assert "step0" in capsys.readouterr().out
    # the zero-shot fixture: readout0 as fp16 v2 heads in the given dir, bias 0, T = 1 (PoptalkMLXTests' parity heads)
    decider_train.main(["--data", str(tmp_path), "--export-zero-shot", str(tmp_path / "zs")])
    assert load_file(str(tmp_path / "zs" / "heads.safetensors"))["readout.weight"].dtype == np.float16
    ro, c = load_heads(tmp_path / "zs")
    assert c["temperature"] == dict.fromkeys(KINDS, 1.0) and not np.array(ro.bias).any()
    r0 = load_file(str(tmp_path / "e2b" / "readout0.safetensors"))["weight"]
    assert np.array_equal(np.array(ro.weight), r0.astype(np.float16).astype(np.float32))
    # a test row sharing a group_id with train fails loudly
    bad = _json.loads((tmp_path / "rows-test.jsonl").read_text().splitlines()[0])
    bad["group_id"] = "gt0"
    (tmp_path / "rows-test.jsonl").write_text(_json.dumps(bad))
    with pytest.raises(ValueError):
        decider_train.main(["--data", str(tmp_path), "--out", str(tmp_path / "z"), "--steps", "1"])


# --- decider_eval (#75 Task 6) ---
from decider_eval import auc, ece, gate_table, golden_scores, kendall_tau, report, transfer_requests, transfer_labels  # noqa: E402

TRAIN = Path(__file__).parent


def test_ece_perfect_is_zero():
    assert ece([1.0, 0.0, 1.0, 0.0], [1, 0, 1, 0]) == 0


def test_ece_known_case():
    assert ece([0.8] * 10, [1] * 5 + [0] * 5) == pytest.approx(0.3)


def test_kendall_tau_reversed_is_minus_one():
    assert kendall_tau([1, 2, 3, 4], [4, 3, 2, 1]) == -1 and kendall_tau([1, 2, 3], [5, 6, 7]) == 1


def test_auc_basic():
    assert auc([0.9, 0.8, 0.2, 0.1], [1, 1, 0, 0]) == 1 and auc([0.5, 0.5], [1, 0]) == 0.5


def test_transfer_requests_counts():
    t = transfer_requests(TRAIN / "term_pairs_heldout.jsonl")
    f = transfer_requests(TRAIN / "fidelity_pairs_heldout.jsonl")
    assert len(t) == 73 and len(f) == 77 * 3
    assert all(r.questions[0].kind == "noul" for r in t + f)
    assert len(transfer_labels(TRAIN / "term_pairs_heldout.jsonl")) == 73
    assert len(transfer_labels(TRAIN / "fidelity_pairs_heldout.jsonl")) == 231


def test_gate_table_pass_fail():
    rows = gate_table({"choice": 0.02, "noul": 0.09}, ([0.9, 0.8, 0.1], [1, 1, 0]), ([0.9, 0.1], [1, 0]))
    ok = {r[0]: r[3] for r in rows}
    assert ok["ECE choice"] and not ok["ECE noul"] and ok["term AUC"] and ok["term precision@0.5"]
    assert ok["term recall@0.5"] and ok["fidelity AUC"]
    bad = {r[0]: r[3] for r in gate_table({}, ([0.4, 0.6], [1, 0]), ([0.4, 0.6], [1, 0]))}
    assert not bad["term AUC"] and not bad["fidelity AUC"]


def test_report_and_golden_with_fake_scorer(tmp_path, capsys):
    fake = lambda req, qi: [0.5] * max(1, len(req.questions[qi].options))
    calib = {"noul": ([0.5, 0.5], [1, 0])}
    assert report(fake, TRAIN / "term_pairs_heldout.jsonl", TRAIN / "fidelity_pairs_heldout.jsonl", calib) is not None
    o = capsys.readouterr().out
    assert "FAIL" in o and "n/a" in o and "calibration: not evaluated" in o
    assert all(n in o for n in ("term AUC", "term precision@0.5", "term recall@0.5", "fidelity AUC", "ECE choice"))
    out = tmp_path / "g.jsonl"
    n = golden_scores(fake, GOLDEN, out)
    rows = [json.loads(l) for l in out.read_text().splitlines()]
    assert n == len(rows) > 0 and rows[0]["qi"] == 0 and rows[0]["probabilities"]


def test_golden_expected_and_order(tmp_path):
    g = tmp_path / "g.jsonl"
    qs = [Question("score", "s?", []), Question("rank", "r?", ["a", "b", "c"]), Question("choice", "c?", ["a", "b"])]
    g.write_text(json.dumps({"request": {"state": "x", "questions": [q.__dict__ for q in qs]}, "qi": 0, "expected": 99}) + "\n"
                 + json.dumps({"request": {"state": "x", "questions": [q.__dict__ for q in qs]}, "qi": 1, "order": [9]}) + "\n"
                 + json.dumps({"request": {"state": "x", "questions": [q.__dict__ for q in qs]}, "qi": 2}) + "\n")
    fake = lambda req, qi: {0: [0.5, 0.25, 0.25], 1: [0.0, 1.0, 1.0], 2: [0.3, 0.7]}[qi]
    out = tmp_path / "o.jsonl"
    golden_scores(fake, g, out, header={"heads": "x/decider-e2b-v2"})
    h, a, b, c = [json.loads(l) for l in out.read_text().splitlines()]
    assert h == {"heads": "x/decider-e2b-v2"}
    assert a["expected"] == pytest.approx(1.75) and "order" not in a
    assert b["order"] == [1, 2, 0] and sum(b["probabilities"]) == pytest.approx(1) and "expected" not in b
    assert c["probabilities"] == [0.3, 0.7] and "order" not in c and "expected" not in c


def test_to_rows_drops_non_english():
    assert to_rows({**COPA, "source": "multilingual/xcopa/et"}) == []
    assert len(to_rows({**COPA, "source": "multilingual/paws-x/en"})) == 1  # English slices are kept
    assert len(to_rows({**COPA, "source": "multilingual/NusaX-senti/eng"})) == 1
    assert to_rows({**COPA, "source": "multilingual/paws-x/de"}) == []
    assert to_rows({**COPA, "source": "language-identification"}) == []
    assert len(to_rows(COPA)) == 1


# --- decider_features (#75 Task 4) ---
def needs_model(f):
    """Loads E2B on the GPU; deselect with -m "not model"."""
    return pytest.mark.model(pytest.mark.skipif(not MODELS["e2b"].exists(), reason="E2B text-only copy absent")(f))


@pytest.fixture(scope="module")
def e2b():
    """GPU: these model tests switch MLX back to the GPU (conftest pins the CPU, where a forward takes minutes)."""
    from decider_features import load
    mx.set_default_device(mx.gpu)
    yield load("e2b")
    mx.set_default_device(mx.cpu)


def close(got, want, rel=0.05, cos=0.995):
    """bf16 noise: cached and full prefills differ by a few ulps (mlx_lm's own cache path too: cos ~0.999 at the last
    token's final state, ~1 in logits up to 30)."""
    g, w = (np.array(a.astype(mx.float16)).astype(np.float32) for a in (got, want))
    c = (g * w).sum(1) / np.linalg.norm(g, axis=1) / np.linalg.norm(w, axis=1)
    return np.abs(g - w).max() <= rel * np.abs(w).max() and c.min() >= cos


@needs_model
def test_cached_prefix_matches_mlx_lm(e2b):
    from mlx_lm.models.cache import make_prompt_cache
    from decider_features import boundary, copy_cache, hidden_last, prefill
    model, tok = e2b
    req = Request("The quarterly report is due Friday and the draft is half done.",
                  [CH("send it now", "wait a day", "ask for help"), Question("score", "How urgent?", ["low", "mid", "high"])])
    renders = [render(tok, req, 0), render(tok, req, 1)]
    n = boundary(renders)
    assert 0 < n < min(map(len, renders)) and boundary([renders[0]] * 2) == len(renders[0]) - 1
    cache = prefill(model, renders[0][:n])
    for ids in renders:  # both from one prefix cache: question 1 must not leak into question 2's copy
        got = hidden_last(model, ids[n:], copy_cache(cache))
        assert got.shape == (1536,) and close(got[None], hidden_last(model, ids)[None])
        # exact against mlx_lm's own cached forward (its cache, filled by model()): prefill + copy_cache change nothing
        ref_cache = make_prompt_cache(model)
        model(mx.array(ids[:n])[None], cache=ref_cache)
        assert mx.array_equal(got, model.model(mx.array(ids[n:])[None], cache=ref_cache)[0, -1]).item()


def test_order_permutes_poptalk_choice_rows_only():
    from decider_features import order
    row = lambda kind, src, i="r1": {"id": i, "kind": kind, "source": src, "options": list("abcdefgh")}
    p = order(row("choice", "poptalk/edit"), False)
    assert p != list(range(8)) and sorted(p) == list(range(8)) and p == order(row("choice", "poptalk/edit"), False)
    assert p != order(row("choice", "poptalk/edit", "r2"), False)  # seeded by id
    assert order(row("rank", "poptalk/x"), False) != list(range(8))
    assert order(row("score", "poptalk/x"), False) == list(range(8)) == order(row("choice", "ai2_arc"), False)
    assert order(row("score", "poptalk/x"), True) == list(range(8))  # a score scale is never reordered
    assert order(row("choice", "ai2_arc"), True) == list(range(8))[::-1] and order(row("choice", "poptalk/edit"), True) == p[::-1]


@needs_model
def test_extract_shards_roundtrip(e2b, tmp_path):
    import decider_features as F
    from safetensors.numpy import load_file
    model, tok = e2b
    st = "Ship the patch tonight or wait for review."
    rows = [{"id": "a", "group_id": "g", "kind": "choice", "state": st, "question": "Which?", "options": ["ship", "wait", "ask"],
             "target": [.2, .5, .3], "source": "x"},
            {"id": "b", "kind": "noul", "state": "Short note.", "question": "Is it short?", "options": [], "target": [.9], "source": "x"},
            {"id": "c", "group_id": "g", "kind": "score", "state": st, "question": "How risky?", "options": ["low", "mid", "high"],
             "target": [.2, .2, .6], "source": "x"},
            {"id": "poptalk/d", "group_id": "g", "kind": "rank", "state": st, "question": "Order?", "options": list("pqrstu"),
             "target": [.3, .2, .2, .1, .1, .1], "source": "poptalk/x"}]
    for sp in ("dev", "test"):
        (tmp_path / f"rows-{sp}.jsonl").write_text("\n".join(json.dumps(r) for r in rows))
    args = ["--splits", "dev,test", "--two-orders", "--data", str(tmp_path), "--out", str(tmp_path)]
    F.main(args)
    d = tmp_path / "e2b"
    assert sorted(p.name for p in d.glob("*.safetensors")) == ["dev-000.safetensors", "readout0.safetensors", "test-000.safetensors",
                                                                   "test-rev-000.safetensors"]
    w, rev = load_file(str(d / "dev-000.safetensors")), load_file(str(d / "test-rev-000.safetensors"))
    assert set(w) == {"h_final", "row"} and w["h_final"].dtype == np.float16 and w["h_final"].shape == (4, 1536)
    assert sorted(w["row"].tolist()) == [0, 1, 2, 3] and sorted(rev["row"].tolist()) == [0, 3]  # never score or noul
    def want(i, reverse=False):
        r = rows[i]
        q = Question(r["kind"], r["question"], [r["options"][p] for p in F.order(r, reverse)])
        return F.hidden_last(model, render(tok, Request(st, [q]), 0))[None]
    at = lambda sh, i: mx.array(sh["h_final"][sh["row"].tolist().index(i)][None].astype(np.float32))
    for i in (2, 3):  # through the shared-state cache; row 3 permuted (poptalk), so it renders in order(row)
        assert close(at(w, i), want(i)), i
    assert close(at(rev, 3), want(3, True)) and not np.array_equal(rev["h_final"][rev["row"].tolist().index(3)],
                                                                  w["h_final"][w["row"].tolist().index(3)])
    t = (d / "dev-000.safetensors").stat().st_mtime_ns
    F.main(args)  # resumable: an existing shard is skipped
    assert (d / "dev-000.safetensors").stat().st_mtime_ns == t


@needs_model
def test_init_readout_equals_model_logits(e2b):
    from mlx_lm.models.gemma4_text import logit_softcap
    from decider_features import hidden_last
    model, tok = e2b
    a = answer_token_ids(tok)
    ids, rows = render(tok, Request("Lunch at noon or one?", [CH("noon", "one")]), 0), mx.array([*a["codes"], a["yes"], a["no"]])
    want, h = model(mx.array(ids)[None])[0, -1][rows], hidden_last(model, ids)
    assert mx.array_equal(logit_softcap(30.0, h @ model.model.embed_tokens(rows).T), want).item()  # bf16: bit-exact
    got = init_from_lm_head(model, a)(h.astype(mx.float32)[None])[0]  # the fp32 readout: within bf16 rounding
    assert mx.abs(got - want.astype(mx.float32)).max().item() <= 0.125  # one bf16 ulp at |logit| in [16, 32)


@needs_model
def test_build_scorer_contract(e2b, tmp_path):
    from decider_eval import build_scorer
    model, tok = e2b
    T = dict(noul=1., choice=2., score=1., rank=3.)
    d = export(tmp_path, init_from_lm_head(model, answer_token_ids(tok)), "e2b", answer_token_ids(tok), T, 0.0)
    fn = build_scorer("e2b", d)
    req = Request("Lunch at noon or one?", [Question("noul", "Is it about food?", []), CH("noon", "one"),
                                             Question("rank", "Order them.", ["a", "b", "c"])])
    (p,), ch, rk = fn(req, 0), fn(req, 1), fn(req, 2)
    assert 0 < p < 1 and len(ch) == 2 and sum(ch) == pytest.approx(1, abs=1e-5) and len(rk) == 3
    assert sum(rk) != pytest.approx(1, abs=1e-3)  # rank: logits / T, not probabilities


# --- merge-claude (#75 Task 3) ---
def test_merge_claude_idempotent(tmp_path):
    from decider_data import merge_claude
    row = lambda i, src: json.dumps({"id": i, "group_id": i, "kind": "noul", "state": "s", "question": "q", "options": [], "target": [1.0], "source": src})
    for sp in ("train", "dev", "test"):
        (tmp_path / f"rows-{sp}.jsonl").write_text(row(f"x-{sp}", "pub") + "\n" + row("poptalk/old", "poptalk/echo") + "\n")
        (tmp_path / f"claude-{sp}.jsonl").write_text(row(f"poptalk/echo/{sp}", "poptalk/echo") + "\n" + row("poptalk/term/1", "poptalk/term") + "\n")
    assert merge_claude(tmp_path)["dev"] == (1, 3)
    assert merge_claude(tmp_path)["dev"] == (1, 3)  # a rerun doesn't duplicate
    ids = [json.loads(l)["id"] for l in (tmp_path / "rows-train.jsonl").read_text().splitlines()]
    assert ids == ["x-train", "poptalk/echo/train", "poptalk/term/1"]


def test_swift_bridge_roundtrip(tmp_path):
    from decider_eval import swift_metrics, to_swift
    rows = [{"id": f"n{i}", "group_id": f"n{i}", "kind": "noul", "state": "s", "question": "q?", "options": [], "target": [float(i % 2)],
             "source": "x"} for i in range(4)]
    rows += [{"id": "c0", "group_id": "c0", "kind": "choice", "state": "s", "question": "q?", "options": ["a", "b"], "target": [1.0, 0.0],
              "source": "poptalk/echo/1"}]
    (tmp_path / "rows-dev.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
    assert to_swift("dev", tmp_path / "in.jsonl", tmp_path) == 5
    sent = [json.loads(l) for l in (tmp_path / "in.jsonl").read_text().splitlines()]
    # a perfect fake answers the rendered rows: noul by target, choice on the rendered target's top
    out = [{"id": r["id"], "qi": 0, "probabilities": [0.95 if r["target"][0] else 0.05]} if r["kind"] == "noul"
           else {"id": r["id"], "qi": 0, "probabilities": [0.9 if t else 0.1 for t in r["target"]]} for r in sent]
    (tmp_path / "out.jsonl").write_text("".join(json.dumps(o) + "\n" for o in out))
    m = swift_metrics("dev", tmp_path / "out.jsonl", tmp_path)
    assert m["noul"]["n"] == 4 and m["noul"]["auc"] == 1 and m["noul"]["ece"] == pytest.approx(0.05)
    assert m["choice"]["n"] == 1 and m["choice"]["ece"] == pytest.approx(0.1)
