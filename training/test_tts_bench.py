"""#226: tts_bench's pure helpers (no models, no downloads)."""
import numpy as np

import tts_bench as tb


def test_voices_are_stable_and_all_used():
    ids = [f"s-case-{i}" for i in range(200)]
    assert [tb.voice_for(i) for i in ids] == [tb.voice_for(i) for i in ids]
    assert {tb.voice_for(i) for i in ids} == set(tb.VOICES)


def test_mix_hits_the_snr_over_active_speech():
    rng = np.random.default_rng(0)
    speech = np.concatenate([np.zeros(8000), 0.3 * np.sin(np.arange(32000) / 5), np.zeros(8000)]).astype(np.float32)
    noise = rng.standard_normal(100_000).astype(np.float32)
    y = tb.mix(speech, noise, 10, 12_345)
    added = y - speech
    assert len(y) == len(speech)
    assert abs(10 * np.log10(tb.speech_power(speech) / np.mean(added.astype(np.float64) ** 2)) - 10) < 0.1


def test_trim_drops_leading_and_trailing_silence():
    x = np.concatenate([np.zeros(16000), np.full(8000, 0.2), np.zeros(16000)]).astype(np.float32)
    assert 8000 <= len(tb.trim(x)) <= 8000 + 2 * 1600 + 320


def test_clone_reference_never_uses_the_cases_own_take(tmp_path):
    for i in range(4):
        tb.write_wav(tmp_path / f"s-{i}.wav", np.full(tb.SR * 4, 0.1 * (i + 1), np.float32))
    takes = sorted(tmp_path.glob("*.wav"))
    ref = tb.clone_reference("s-2", takes)
    assert len(ref) >= 12 * tb.SR
    assert not np.any(np.isclose(ref, 0.3, atol=1e-3))


def test_noise_dirs_name_the_set_and_snr():
    assert tb.out_dir("kokoro").name == "audio-kokoro"
    assert tb.out_dir("clone", "cafe", 10).name == "audio-clone-cafe10"
