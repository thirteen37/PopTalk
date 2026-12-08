"""Tests for format_data's checks (#170): built-in edits, the writer's expectations, written styles, blocked names."""
from format_data import apply_edit, blocker, row_fails, sixgrams, styles_of

DEFAULT = "Style: email.\n- Rule one.\n- Rule two.\n\nExample 1\n<transcript>a</transcript>\nA"
BUILTINS = {"email": {"id": "email", "name": "Email", "prompt": DEFAULT}}


def test_an_edit_drops_rules_and_adds_new_ones_before_the_examples():
    assert apply_edit(DEFAULT, ["- Rule two."], "- Write Dec.") == \
        "Style: email.\n- Rule one.\n- Write Dec.\n\nExample 1\n<transcript>a</transcript>\nA"
    assert apply_edit("Style: chat.\n- One.", [], "- Two.") == "Style: chat.\n- One.\n- Two."
    assert apply_edit(DEFAULT, ["- Not a rule."], "- x") is None  # a dropped line must be in it
    assert apply_edit(DEFAULT, [], "") is None  # no edit at all


def test_rows_must_meet_the_writers_expectations():
    inp = "We need tape, labels and boxes on December third."
    good = "We need:\n- tape\n- labels\n- boxes on Dec 3rd."
    assert row_fails(inp, good, True, ["- tape", "Dec 3rd"], ["December"], []) is None
    assert row_fails(inp, inp, True, [], [], []) == "list missing"
    assert row_fails(inp, good, False, [], [], []) == "list added"
    assert row_fails(inp, good, True, ["7pm"], [], []) == "must '7pm'"
    assert row_fails(inp, good, True, [], ["Dec"], []) == "must_not 'Dec'"
    # A list the text already had is no list added.
    assert row_fails("Todo:\n- a\n- b\n- c", "todo:\n- a\n- b\n- c", False, [], [], ["all_lowercase"]) is None


def test_style_checks():
    assert row_fails("Hi. Bye.", "hi.\nbye", False, [], [], ["one_line"]) == "one_line"
    assert row_fails("Hi there.", "Hi there", False, [], [], ["all_lowercase"]) == "all_lowercase"
    assert row_fails("Hi there.", "hi there.", False, [], [], ["no_final_period"]) == "no_final_period"
    assert row_fails("Hi there...", "hi there...", False, [], [], ["no_final_period"]) is None


def test_written_styles_become_app_styles():
    rows = [{"name": "Terse", "prompt": "Lowercase everything, digits for numbers.", "checks": ["all_lowercase"], "inputs": []},
            {"name": "Bad", "prompt": "x", "inputs": []},
            {"name": "Odd", "prompt": "A long enough prompt here.", "checks": ["rhyme"], "inputs": []}]
    out = list(styles_of("own", 4, rows, BUILTINS))
    assert out[0][0]["style"] == {"id": "own-004-0", "name": "Terse", "prompt": "Lowercase everything, digits for numbers."}
    assert out[0][0]["written"] == out[0][0]["style"]["prompt"] and out[0][0]["checks"] == ["all_lowercase"]
    assert [why for _, why in out[1:]] == ["no prompt", "unknown check"]
    edited = list(styles_of("h-edited", 0, [{"base": "email", "drop": [], "add": "- Use digits.", "inputs": []}], BUILTINS))
    assert edited[0][0]["style"]["id"] == "email" and "- Use digits." in edited[0][0]["style"]["prompt"]
    assert edited[0][0]["written"] == "- Use digits."
    shipped = list(styles_of("shipped", 0, [{"base": "email", "inputs": []}], BUILTINS))
    assert shipped[0][0]["style"] == BUILTINS["email"] and shipped[0][0]["written"] == ""


def test_bench_names_are_blocked_as_written():
    blocked = blocker()
    assert blocked("Thanks, Marta") and blocked("ask the plumber")
    assert not blocked("set max retries to 5") and not blocked("a grace period")


def test_sixgrams():
    assert sixgrams("One two three four five six seven") == {("one", "two", "three", "four", "five", "six"),
                                                            ("two", "three", "four", "five", "six", "seven")}
