#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = [
#   "mlx-audio==0.6.10", "misaki[en]", "numpy", "scipy",
#   "en-core-web-sm @ https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl",
# ]
# ///
"""#226: synthetic audio for the speech bench's `s-*` cases, for `PoptalkBench --audio-dir`.

  tts_bench.py kokoro|clone|say|real [--noise SET --snr DB] [--filter 's-*'] [--limit N] [--redo]

Writes bench/audio-<source>/<case id>.wav (16 kHz mono 16-bit), skipping files already there unless --redo.
  kokoro  Kokoro-82M (MLX), one of VOICES per case by a stable hash of its id
  clone   Chatterbox Turbo (MLX) cloning the user's voice from bench/audio-real, other cases' takes as reference
  say     the case's macOS `say` voice and rate, as PoptalkBench's `speak` (the baseline, as files to add noise to)
  real    nothing to generate: bench/audio-real as the source for --noise
--noise SET (office, cafe, living, street, kitchen: DEMAND channel 1; babble: Kokoro talkers; mix: one of those per
case) also writes bench/audio-<source>-<SET><DB>/ from the source dir at that SNR. Noise downloads stay in
training/out/noise/.

PRIVACY: clone audio, and real-noise variants, are the user's voice: every bench/audio-*/ is gitignored. This prints
case ids, durations, levels and timings only; it never reads or prints a transcript of the user's takes.
"""
import argparse, fnmatch, hashlib, io, json, math, os, subprocess, sys, tempfile, time, urllib.request, wave, zipfile
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
# The main checkout holds the gitignored real-voice takes, also when this runs from an agent worktree.
MAIN = ROOT.parents[2] if ROOT.parent.name == "worktrees" else ROOT
REAL = MAIN / "bench/audio-real"
NOISE = ROOT / "training/out/noise"
SR = 16_000

KOKORO = "mlx-community/Kokoro-82M-bf16"
CLONE = "mlx-community/chatterbox-turbo-fp16"
# US and UK, female and male; the first letter is Kokoro's lang_code (a: US, b: UK).
VOICES = ["af_heart", "af_bella", "am_michael", "am_fenrir", "bf_emma", "bf_isabella", "bm_george", "bm_fable"]
DEMAND = {"office": "OOFFICE", "cafe": "PCAFETER", "living": "DLIVING", "street": "STRAFFIC", "kitchen": "DKITCHEN"}
SETS = [*DEMAND, "babble"]
# Babble: made-up small talk, several Kokoro voices at once.
FILLER = [
    "Did you see the new coffee machine on the third floor?",
    "I think the train was running about ten minutes late this morning.",
    "We should book the big room for Thursday if it's still free.",
    "My sister keeps sending me photos of her garden, it's taken over the whole yard.",
    "Honestly the soup here is better than the sandwiches.",
    "I'm going to try that hiking trail near the lake this weekend.",
    "Can you pass me the charger when you get a second?",
    "They moved the recycling bins again, I have no idea where they went.",
    "The printer on this side is jammed, use the one by the window.",
    "We watched an old movie last night and fell asleep halfway through.",
    "I keep forgetting to water the plant on my desk.",
    "Somebody left a box of cookies in the kitchen if you want one.",
]
TALKERS = 6


def stable(s):
    return int.from_bytes(hashlib.sha256(s.encode()).digest()[:8], "big")


def voice_for(case_id):
    return VOICES[stable(case_id) % len(VOICES)]


def out_dir(source, noise=None, snr=None):
    return ROOT / "bench" / (f"audio-{source}" + (f"-{noise}{snr}" if noise else ""))


def load_cases(pattern, limit):
    rows = [json.loads(l) for l in (ROOT / "bench/cases.jsonl").read_text().splitlines() if l.strip()]
    rows = [r for r in rows if r.get("speak") and fnmatch.fnmatchcase(r["id"], pattern)]
    return rows[:limit] if limit else rows


def read_wav(path):
    with wave.open(str(path)) as w:
        assert w.getsampwidth() == 2 and w.getnchannels() == 1 and w.getframerate() == SR, f"{path.name}: not 16 kHz mono 16-bit"
        return np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768


def write_wav(path, x):
    """Atomic, so a killed run never leaves a partial file that a rerun would skip."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    with wave.open(str(tmp), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes((np.clip(x, -1, 1) * 32767).astype("<i2").tobytes())
    os.replace(tmp, path)


def to16k(x, sr):
    from scipy.signal import resample_poly
    g = math.gcd(sr, SR)
    return np.asarray(x, np.float32) if sr == SR else resample_poly(x, SR // g, sr // g).astype(np.float32)


def frame_power(x, n=SR // 50):
    f = x[: len(x) // n * n].reshape(-1, n)
    return (f.astype(np.float64) ** 2).mean(axis=1)


def active(p, db=40):
    """Frames within `db` of the loudest: speech, not the pauses around it."""
    return p > p.max() * 10 ** (-db / 10) if len(p) and p.max() > 0 else np.zeros(len(p), bool)


def speech_power(x):
    p = frame_power(x)
    a = active(p)
    return float(p[a].mean()) if a.any() else 0.0


def trim(x, pad=SR // 10):
    n = SR // 50
    a = np.flatnonzero(active(frame_power(x)))
    return x[max(0, a[0] * n - pad): (a[-1] + 1) * n + pad] if len(a) else x[:0]


def mix(speech, noise, snr, offset):
    """`speech` plus a `noise` stretch from `offset` (wrapping), scaled to `snr` dB under the speech's active power."""
    seg = np.take(noise, np.arange(offset, offset + len(speech)), mode="wrap")
    ps, pn = speech_power(speech), float((seg.astype(np.float64) ** 2).mean())
    y = speech + seg * (math.sqrt(ps / (pn * 10 ** (snr / 10))) if ps > 0 and pn > 0 else 0)
    peak = float(np.abs(y).max()) if len(y) else 0
    return (y * (0.99 / peak) if peak > 0.99 else y).astype(np.float32)


def dbfs(x):
    return 10 * math.log10(max(speech_power(x), 1e-12))


# ---- sources ----

def generate(model, text, **kw):
    parts = list(model.generate(text=text, **kw))
    return to16k(np.concatenate([np.array(r.audio, np.float32) for r in parts]), parts[0].sample_rate)


def kokoro_voice():
    """(text, voice) -> 16 kHz samples."""
    from mlx_audio.tts.utils import load_model
    model = load_model(KOKORO)
    return lambda text, voice: generate(model, text, voice=voice, lang_code=voice[0], speed=1.0)


def kokoro():
    speak = kokoro_voice()
    return lambda c: speak(c["speak"], voice_for(c["id"]))


def clone_reference(case_id, takes, seconds=12):
    """Other cases' takes, trimmed and joined from a per-case start until `seconds` long: never the case's own take."""
    takes = [t for t in takes if t.stem != case_id]
    if not takes: sys.exit(f"no takes in {REAL}: record some first (docs/real-voice-bench.md)")
    start, ref = stable(case_id) % len(takes), []
    for t in takes[start:] + takes[:start]:
        ref += [trim(read_wav(t)), np.zeros(SR * 3 // 10, np.float32)]
        if sum(map(len, ref)) >= seconds * SR: break
    return np.concatenate(ref)


def clone():
    import mlx.core as mx
    from mlx_audio.tts.utils import load_model
    takes = sorted(REAL.glob("*.wav"))
    model = load_model(CLONE)

    def one(c):
        mx.random.seed(stable(c["id"]) % 2**32)
        return generate(model, c["speak"], ref_audio=clone_reference(c["id"], takes), sample_rate=SR)
    return one


def say(c):
    with tempfile.TemporaryDirectory() as d:
        aiff, wav = Path(d, "a.aiff"), Path(d, "a.wav")
        subprocess.run(["/usr/bin/say", *(["-v", c["voice"]] if c.get("voice") else []),
                        *(["-r", str(c["rate"])] if c.get("rate") else []), "-o", str(aiff), "--", c["speak"]], check=True)
        subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{SR}", "-c", "1", str(aiff), str(wav)], check=True)
        return read_wav(wav)


# ---- noise ----

def noise_track(name):
    path = NOISE / f"{name}.wav"
    if path.exists(): return read_wav(path)
    if name == "babble":
        speak = kokoro_voice()
        talkers = []
        for i in range(TALKERS):
            x = speak("\n".join(FILLER[i * 2:] + FILLER[: i * 2]), VOICES[i])
            talkers.append(x / math.sqrt(speech_power(x)))
        n = max(map(len, talkers))
        track = sum(np.roll(np.resize(t, n), stable(f"babble-{i}") % n) for i, t in enumerate(talkers))
    else:
        env = DEMAND[name]
        print(f"downloading DEMAND {env} (CC BY 4.0, ~100 MB) into {NOISE}", flush=True)
        url = f"https://zenodo.org/api/records/1227121/files/{env}_16k.zip/content"
        with urllib.request.urlopen(url) as r, zipfile.ZipFile(io.BytesIO(r.read())) as z:
            member = next(m for m in z.namelist() if m.endswith("ch01.wav"))
            NOISE.mkdir(parents=True, exist_ok=True)
            path.write_bytes(z.read(member))
        return read_wav(path)
    track = (track * (0.3 / np.abs(track).max())).astype(np.float32)
    write_wav(path, track)
    return track


def noisy(case_id, speech, noise, snr, tracks):
    name = SETS[stable(case_id + "/noise") % len(SETS)] if noise == "mix" else noise
    if name not in tracks: tracks[name] = noise_track(name)
    n = tracks[name]
    return mix(speech, n, snr, stable(f"{case_id}/{name}") % len(n))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("source", choices=["kokoro", "clone", "say", "real"])
    ap.add_argument("--noise", choices=[*SETS, "mix"])
    ap.add_argument("--snr", type=int, help="dB of speech over noise, with --noise")
    ap.add_argument("--filter", default="s-*")
    ap.add_argument("--limit", type=int, help="only the first N cases (a smoke test)")
    ap.add_argument("--redo", action="store_true")
    a = ap.parse_args()
    if bool(a.noise) != (a.snr is not None): ap.error("--noise and --snr go together")
    cases = load_cases(a.filter, a.limit)
    src = REAL if a.source == "real" else out_dir(a.source)

    if a.source != "real":
        todo = [c for c in cases if a.redo or not (src / f"{c['id']}.wav").exists()]
        print(f"{a.source}: {len(cases) - len(todo)} of {len(cases)} already in {src.relative_to(ROOT)}", flush=True)
        synth = {"kokoro": kokoro, "clone": clone, "say": lambda: say}[a.source]() if todo else None
        for c in todo:
            t = time.time()
            x = synth(c)
            write_wav(src / f"{c['id']}.wav", x)
            print(f"  {c['id']}: {len(x) / SR:.1f} s in {time.time() - t:.1f} s, {dbfs(x):.0f} dBFS"
                  + ("  SILENT?" if dbfs(x) < -50 or len(x) < SR // 2 else ""), flush=True)

    if a.noise:
        dst, tracks = out_dir(a.source, a.noise, a.snr), {}
        done = 0
        for c in cases:
            f, g = src / f"{c['id']}.wav", dst / f"{c['id']}.wav"
            if not f.exists() or (g.exists() and not a.redo): continue
            write_wav(g, noisy(c["id"], read_wav(f), a.noise, a.snr, tracks))
            done += 1
        print(f"{a.noise} at {a.snr} dB: wrote {done} into {dst.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
