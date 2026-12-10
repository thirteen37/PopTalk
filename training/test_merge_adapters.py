import json

import numpy as np
from safetensors.numpy import load_file, save_file

from merge_adapters import main, merge

R = 4
CONFIG = {"model": "base", "fine_tune_type": "lora", "num_layers": 2, "seed": 61,
          "lora_parameters": {"keys": ["q"], "rank": R, "scale": 2.0, "dropout": 0.0}}
MODS = {"layers.0.q": (24, 16), "layers.1.q": (16, 32)}  # (in, out)


def adapter(seed):
    g = np.random.default_rng(seed)
    w = {}
    for m, (i, o) in MODS.items():
        w[m + ".lora_a"] = g.standard_normal((i, R)).astype(np.float32)
        w[m + ".lora_b"] = g.standard_normal((R, o)).astype(np.float32)
    return w


def delta(w, m):
    return w[m + ".lora_a"].astype(np.float64) @ w[m + ".lora_b"].astype(np.float64)


def test_exact_merge_is_the_mean_delta():
    ws = [adapter(s) for s in (1, 2, 3)]
    config, out, errors = merge([CONFIG] * 3, ws, keep_rank=False)
    assert config["lora_parameters"]["rank"] == 3 * R and not errors
    for m in MODS:
        assert out[m + ".lora_a"].shape == (MODS[m][0], 3 * R)
        np.testing.assert_allclose(delta(out, m), np.mean([delta(w, m) for w in ws], axis=0), rtol=1e-5, atol=1e-5)


def test_truncating_a_rank_r_delta_at_rank_r_is_exact():
    w = adapter(1)
    for ws in ([w], [w, w, w]):  # one adapter, or N copies (mean ΔW still rank r)
        config, out, errors = merge([CONFIG] * len(ws), ws, keep_rank=True)
        assert config["lora_parameters"]["rank"] == R
        assert max(errors.values()) < 1e-6
        for m in MODS:
            assert out[m + ".lora_b"].shape == (R, MODS[m][1])
            np.testing.assert_allclose(delta(out, m), delta(w, m), rtol=1e-4, atol=1e-4)


def test_truncation_is_the_best_rank_r_approximation():
    ws = [adapter(s) for s in (1, 2, 3)]
    _, out, errors = merge([CONFIG] * 3, ws, keep_rank=True)
    for m in MODS:
        mean = np.mean([delta(w, m) for w in ws], axis=0)
        s = np.linalg.svd(mean, compute_uv=False)
        best = np.sqrt((s[R:] ** 2).sum() / (s**2).sum())
        assert abs(errors[m] - best) < 1e-6
        assert abs(np.linalg.norm(mean - delta(out, m)) / np.linalg.norm(mean) - best) < 1e-5


def test_mismatched_configs_refuse():
    other = json.loads(json.dumps(CONFIG))
    other["lora_parameters"]["scale"] = 4.0
    try:
        merge([CONFIG, other], [adapter(1), adapter(2)], keep_rank=True)
    except AssertionError as e:
        assert "lora_parameters" in str(e)
    else:
        raise AssertionError("merged adapters with different scales")


def test_config_and_weights_round_trip(tmp_path):
    dirs = []
    for s in (1, 2):
        d = tmp_path / f"seed{s}"
        d.mkdir()
        save_file(adapter(s), str(d / "adapters.safetensors"))
        (d / "adapter_config.json").write_text(json.dumps(CONFIG | {"seed": s}))
        dirs.append(str(d))
    for flag, rank in ((["--exact"], 2 * R), ([], R)):
        out = tmp_path / f"soup{rank}"
        main([str(out), *dirs, *flag])
        config = json.loads((out / "adapter_config.json").read_text())
        assert config == CONFIG | {"seed": 1, "lora_parameters": CONFIG["lora_parameters"] | {"rank": rank}}
        w = load_file(str(out / "adapters.safetensors"))
        assert set(w) == set(adapter(1)) and all(v.dtype == np.float32 for v in w.values())
        assert w["layers.0.q.lora_a"].shape == (24, rank)
