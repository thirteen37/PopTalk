"""Tests for format_data's checks (#170, #193): built-in edits, the writer's expectations, written styles, blocked names,
the rules a style's prompt implies."""
from format_data import apply_edit, blocker, implied_checks, row_fails, sixgrams, styles_of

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


def test_a_lowercase_start_lowers_the_first_letter_but_not_i_names_or_acronyms():
    f = lambda inp, out, name=None: row_fails(inp, out, False, [], [], ["lowercase_start"], opens_with_name=name)
    assert f("Adds a banner to the form.", "adds a banner to the form.") is None
    assert f("Adds a banner to the form.", "Adds a banner to the form.") == "lowercase_start"
    assert f("I fixed the banner.", "I fixed the banner.") is None
    assert f("I'm done with the banner.", "i'm done with the banner.") == "lowercase_start"
    assert f("API keys rotate on Monday.", "API keys rotate on Monday.") is None
    assert f("Kofi fixed it.", "Kofi fixed it.", name=True) is None
    assert f("Kofi fixed it.", "kofi fixed it.", name=True) == "lowercase_start"
    assert f("Kofi fixed it.", "Kofi fixed it.", name=False) == "lowercase_start"
    # Unknown (format1's writer didn't say): a capital stays when the word is capitalized mid-sentence too.
    assert f("Kofi fixed it, thanks Kofi.", "Kofi fixed it, thanks Kofi.") is None
    assert f("Welcome to issue 42.", "Welcome to issue 42.") == "lowercase_start"
    assert f("Kofi fixed it.", "kofi fixed it.") is None
    assert f("\"Done\" is the word.", "\"done\" is the word.") is None  # the first letter, after any quote
    # Or when the data never has the word in lowercase: a name the writer didn't flag.
    g = lambda inp, out: row_fails(inp, out, False, [], [], ["lowercase_start"], common={"welcome", "says"})
    assert g("Mateo says hi.", "Mateo says hi.") is None
    assert g("Welcome to issue 42.", "Welcome to issue 42.") == "lowercase_start"


def test_ordinal_words_stay_words():
    f = lambda inp, out: row_fails(inp, out, False, [], [], ["ordinal_words"])
    assert f("Our first try took three days.", "our first try took 3 days.") is None
    assert f("Our first try took three days.", "our 1st try took 3 days.") == "ordinal_words"
    assert f("It's on the 21st.", "it's on the 21st.") is None  # digits the text had
    assert f("It's on the 21st.", "it's on the twenty-first.") is None


def test_a_prompt_implies_the_rules_it_states():
    assert implied_checks("Style: chat.\n- Start with a lowercase letter, unless the first word is \"I\", a name or an acronym.") == {"lowercase_start"}
    assert implied_checks("- Lowercase the first letter of the message, unless it's an acronym.") == {"lowercase_start"}
    assert implied_checks("- Everything lowercase, including I and names.") == set()  # all_lowercase's business
    assert implied_checks("- List items start with a lowercase letter.") == set()
    assert implied_checks("- Numbers zero to nine become digits. Ordinals like \"first\" stay as words.") == {"ordinal_words"}
    assert implied_checks("- Numbers as digits: \"three\" → \"3\". Leave ordinals like \"first\" as words.") == {"ordinal_words"}
    assert implied_checks("- Every number as digits: \"two\" → \"2\", \"first\" → \"1st\".") == set()
    assert implied_checks("- Counts and ordinals always in digits.") == set()
    # A date rule that writes a day as digits beside "first stays": the count can't tell them apart, so no check.
    assert implied_checks("- \"June first\" becomes \"June 1st\". Ordinals like \"first\" stay as words.") == set()


def test_focus_styles_are_own_styles():
    rows = [{"name": "Release notes", "prompt": "Lowercase start; ordinals stay words.", "checks": ["lowercase_start", "ordinal_words"], "inputs": []}]
    out = list(styles_of("focus", 2, rows, BUILTINS))
    assert out[0][0]["style"]["id"] == "focus-002-0" and out[0][0]["checks"] == ["lowercase_start", "ordinal_words"]
