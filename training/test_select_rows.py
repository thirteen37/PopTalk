from select_rows import picked

ROWS = [f'{{"messages": [{{"role": "user", "content": "row {i}"}}]}}' for i in range(2000)]


def test_adding_rows_keeps_earlier_picks():
    before = [r for r in ROWS[:1000] if picked(r, 0.4)]
    after = [r for r in ROWS if picked(r, 0.4)]
    assert after[: len(before)] == before


def test_raising_frac_only_adds_rows():
    assert {r for r in ROWS if picked(r, 0.3)} <= {r for r in ROWS if picked(r, 0.4)}


def test_frac_is_roughly_kept():
    assert 700 < sum(picked(r, 0.4) for r in ROWS) < 900


def test_trailing_newline_does_not_matter():
    assert all(picked(r, 0.4) == picked(r + "\n", 0.4) for r in ROWS[:200])
