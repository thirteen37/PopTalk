"""#229: gemma_audio_pick's pure helpers (no model)."""
import numpy as np

import gemma_audio_pick as g


def test_edits_ignore_case_and_punctuation_and_keep_numbers_as_written():
    assert g.edits("Meet at 3:30, OK?", "meet at 3 30 ok") == 0
    assert g.edits("meet at 3 30", "meet at three thirty") == 2
    assert g.edits("the cat sat", "the hat sat down") == 2


def test_snr_compares_the_loud_frames_with_the_quiet_ones():
    rng = np.random.default_rng(0)
    noise = 0.001 * rng.standard_normal(16000)
    tone = 0.1 * np.sin(np.arange(16000) / 3)
    db = g.snr_db(np.concatenate([noise, noise + tone]))
    assert 35 < db < 45  # 0.1 / sqrt(2) RMS over 0.001
    assert g.snr_db(np.zeros(100)) is None


def test_buckets():
    assert [g.bucket(x) for x in (None, 3, 15, 19.9, 20, 24.9, 25, 60)] == ["?", "<15", "15-20", "15-20", "20-25", "20-25", "25+", "25+"]


def test_distinct_groups_by_words():
    assert g.distinct([("v2", "Send it to Bob."), ("v3", "send it to bob"), ("ultra", "Send it to Rob.")]) == [
        (["v2", "v3"], "Send it to Bob."), (["ultra"], "Send it to Rob.")]


def test_recovered_and_invented_words():
    cands, ref = ["ping the cast", "ping the cat"], "Ping Kestrel today."
    assert g.missing(cands, ref) == 2  # kestrel, today
    assert g.recovered("ping kestrel", cands, ref) == 1
    assert g.recovered("ping the cat", cands, ref) == 0
    assert g.invented("Ping Kestral now", cands, ref) == 2  # kestral, now
    assert g.invented("ping the cat today", cands, ref) == 0


def test_prompts_put_terms_in_and_number_the_candidates():
    assert g.choose_prompt([]) == "Transcribe the audio exactly.\n"
    assert "Terms: A, B\n" in g.choose_prompt(["A", "B"])
    p = g.correct_prompt(["one", "two"], ["Zed"])
    assert "1. one\n2. two\n" in p and "Terms: Zed\n" in p
