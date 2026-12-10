import json

import mlx.core as mx

from score_rows import main, score_row, select

ROLES = {"system": 2, "user": 2, "assistant": 3}
V = 128


class Tok:
    """Chat template shaped like Gemma's: <bos> then per turn [role] content [end]; the generation prompt is [3]."""

    def apply_chat_template(self, messages, tools=None, add_generation_prompt=False, return_dict=False):
        ids = [1]
        for m in messages:
            ids += [ROLES[m["role"]], *map(ord, m["content"]), 4]
        return ids + [3] * add_generation_prompt


class Oracle:
    """Predicts every token from `start` on with near certainty and every earlier one wrong, so any prompt
    position the mask lets through adds ~30 nats to the loss."""

    def __init__(self, tokens, start):
        self.tokens, self.start = tokens, start

    def __call__(self, inputs):
        T = inputs.shape[1]
        logits = [[0.0] * V for _ in range(T)]
        for t in range(T):
            nxt = self.tokens[t + 1]
            logits[t][nxt if t + 1 >= self.start else (nxt + 1) % V] = 30.0
        return mx.array([logits])


ROW = {"messages": [{"role": "system", "content": "sys"}, {"role": "user", "content": "uh hi there"},
                    {"role": "assistant", "content": "Hi there."}]}


def test_mask_covers_exactly_the_assistant_turn():
    full = Tok().apply_chat_template(ROW["messages"])
    start = len(Tok().apply_chat_template(ROW["messages"][:-1], add_generation_prompt=True))
    assert full[start - 1] == 3 and full[start] == ord("H")
    s = score_row(Oracle(full, start), Tok(), ROW)
    assert s["tokens"] == len("Hi there.") + 1  # content and the turn's end token
    assert s["loss"] < 1e-3


def test_one_unmasked_prompt_token_would_show():
    full = Tok().apply_chat_template(ROW["messages"])
    start = len(Tok().apply_chat_template(ROW["messages"][:-1], add_generation_prompt=True))
    assert score_row(Oracle(full, start + 1), Tok(), ROW)["loss"] > 1  # first target token mispredicted


def test_select_threshold_and_hardest_fraction_per_category():
    cats = ["a"] * 4 + ["b"] * 2
    losses = [0.01, 0.5, 0.2, 0.0, 0.03, 0.9]
    assert select(cats, losses, min_loss=0.05) == {1, 2, 5}
    assert select(cats, losses, keep_frac=0.5) == {1, 2, 5}
    assert select(cats, losses, keep_frac=0.25) == {1, 5}
    assert select(cats, losses, min_loss=0.3, keep_frac=0.75) == {1, 5}


def test_select_cli_keeps_lines_in_order_and_counts(tmp_path, capsys):
    rows = tmp_path / "rows.jsonl"
    rows.write_text("".join(json.dumps({"id": f"r{i}", "messages": []}) + "\n" for i in range(4)))
    scores = tmp_path / "scores.jsonl"
    scores.write_text("".join(json.dumps({"i": i, "loss": l, "tokens": 5}) + "\n" for i, l in enumerate([0.9, 0.0, 0.4, 0.01])))
    items = tmp_path / "items.jsonl"
    items.write_text("".join(json.dumps({"id": f"r{i}", "cat": c}) + "\n" for i, c in enumerate("xxyy")))
    main(["select", str(rows), str(scores), "--items", str(items), "--min-loss", "0.05"])
    out = capsys.readouterr()
    assert [json.loads(l)["id"] for l in out.out.splitlines()] == ["r0", "r2"]
    assert "1/2     x" in out.err and "1/2     y" in out.err and "2/4 rows" in out.err
