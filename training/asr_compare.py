#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["mlx-whisper", "mlx-audio", "numpy"]
# ///
"""#164: speech recognizers on the real-voice bench (ground truth) and the opt-in history audio (none).

PRIVACY: prints counts, rates, timings and model names only. Hypotheses are cached inside the history folder
(asr-cache/, mode 700) so deleting history deletes them. Never print a transcript, hypothesis or screen text;
exceptions print their type and the clip index. Run outside the sandbox, from anywhere.

  asr_compare.py selftest
  asr_compare.py smoke REC [--prompt]        synthetic `say` audio; the only command that prints a hypothesis
  asr_compare.py swift-bench v2|v3|apple|... PoptalkBench --provider raw on bench/audio-real (raw and boosted)
  asr_compare.py bench REC [--prompt]        a Python recognizer on bench/audio-real
  asr_compare.py bench-report
  asr_compare.py swift-hist v2|v3|apple      PoptalkBench --provider raw over history audio (raw hypotheses)
  asr_compare.py hist REC [--prompt] [--budget 480]   resumable; rerun until it says done
  asr_compare.py analyze --silver A,B        Part 2 tables
"""
import argparse, html, json, os, re, resource, statistics, subprocess, sys, tempfile, time
from collections import Counter
from contextlib import contextmanager
from pathlib import Path

# The main checkout (it has the build and the gitignored real-voice audio), also when run from an agent worktree.
_ROOT = Path(__file__).resolve().parents[1]
MAIN = _ROOT.parents[2] if _ROOT.parent.name == "worktrees" else _ROOT
BENCH_BIN = _ROOT / ".build/release/PoptalkBench"  # a worktree's own build when it has one
if not BENCH_BIN.exists(): BENCH_BIN = MAIN / ".build/release/PoptalkBench"
AUDIO_REAL = MAIN / "bench/audio-real"
HIST = Path(os.environ.get("POPTALK_HISTORY") or os.environ.get("POPTALK_HISTORY_DIR") or Path.home() / "Library/Application Support/Poptalk/history")  # the override: invented data
CACHE = HIST / "asr-cache"

# ---- metrics: mirror of Sources/PoptalkCore/SpeechMetrics.swift ----

def words(s):
    parts = re.split(r"[^\w']|_", s.lower().replace("’", "'"))
    return [w for w in (p.strip("'") for p in parts) if w]

def tokens(s):
    """Original-cased tokens, one per `words` entry, with whether each starts a sentence."""
    out, prev_end = [], 0
    for m in re.finditer(r"[^\W_']+(?:'+[^\W_']+)*", s.replace("’", "'")):
        gap = s[prev_end:m.start()]
        out.append((m.group(), not out or bool(re.search(r"[.!?:\n]", gap))))
        prev_end = m.end()
    return out

def align(ref, hyp):
    """(edits, matched ref positions, ref position -> hyp position matched or substituted)."""
    n, m = len(ref), len(hyp)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1): d[i][0] = i
    for j in range(m + 1): d[0][j] = j
    for i in range(1, n + 1):
        ri, di, dp = ref[i - 1], d[i], d[i - 1]
        for j in range(1, m + 1):
            di[j] = min(dp[j - 1] + (ri != hyp[j - 1]), dp[j] + 1, di[j - 1] + 1)
    matched, pairs, i, j = set(), {}, n, m
    while i > 0 and j > 0:
        same = ref[i - 1] == hyp[j - 1]
        if d[i][j] == d[i - 1][j - 1] + (not same):
            if same: matched.add(i - 1)
            pairs[i - 1] = j - 1
            i, j = i - 1, j - 1
        elif d[i][j] == d[i - 1][j] + 1: i -= 1
        else: j -= 1
    return d[n][m], matched, pairs

def wer(ref, hyp):
    r = words(ref)
    e = align(r, words(hyp))[0]
    return e / len(r) if r else float(e)

def term_recall(terms, text):
    if not terms: return None
    hyp = " " + " ".join(words(text)) + " "
    return sum(" " + " ".join(words(t)) + " " in hyp for t in terms) / len(terms)

def selftest():
    assert words("It’s a to-do, O'Brien's 'quoted' 3.30pm") == ["it's", "a", "to", "do", "o'brien's", "quoted", "3", "30pm"]
    assert [t for t, _ in tokens("It’s a to-do. O'Brien")] == ["It's", "a", "to", "do", "O'Brien"]
    assert [s for _, s in tokens("Hi there. Bob went")] == [True, False, True, False]
    assert align("a b c".split(), "a x c d".split())[0] == 2
    assert align("a b c".split(), "a c".split())[1] == {0, 2}
    assert wer("the cat sat", "the cat") == 1 / 3
    assert term_recall(["Meal Prep", "Todoist"], "my meal prep on to do ist") == 0.5
    assert term_recall([], "x") is None
    assert parse_ctx('<screen app="A" window="B &amp; C">\nhello Foo\n</screen>\n<vocabulary>X, Y</vocabulary>\n<transcript>t') == ("hello Foo B & C A", ["X", "Y"])
    assert shape("fooBar", False) == "identifier" and shape("v2", False) == "digits" and shape("Paris", False) == "capitalised"
    assert bench_prompt({"vocabulary": ["Zed"], "context": "Projects: Inbox, Meal Prep, q3 okrs"}) == ["Zed", "Projects", "Inbox", "Meal Prep", "q3"]
    assert numberish("three") and numberish("30pm") and not numberish("tree")
    rows = [{"r": ["a", "b"], "x": ["a", "c"], "y": ["a", "b"]}, {"r": ["d"], "x": ["d"], "y": []}]
    assert oracle(rows, "r", ["x"]) == 1 and oracle(rows, "r", ["y"]) == 1 and oracle(rows, "r", ["x", "y"]) == 0
    assert stem("v3") == "parakeet-v3" and stem("apple") == "apple"
    print("selftest ok")

# ---- private plumbing ----

def cache_dir(sub=""):
    d = CACHE / sub
    d.mkdir(parents=True, exist_ok=True)
    os.chmod(CACHE, 0o700)
    return d

def load(path):
    return json.loads(path.read_text()) if path.exists() else {}

def save(path, obj):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(obj))
    os.chmod(tmp, 0o600)
    tmp.replace(path)

@contextmanager
def quiet():
    """Recognizer libraries may print what they hear: send fd 1 and 2 to /dev/null meanwhile."""
    sys.stdout.flush(); sys.stderr.flush()
    saved, null = (os.dup(1), os.dup(2)), os.open(os.devnull, os.O_WRONLY)
    os.dup2(null, 1); os.dup2(null, 2)
    try: yield
    finally:
        sys.stdout.flush(); sys.stderr.flush()
        os.dup2(saved[0], 1); os.dup2(saved[1], 2)
        for fd in (*saved, null): os.close(fd)

def pcm(path):
    import numpy as np
    out = subprocess.run(["ffmpeg", "-nostdin", "-v", "quiet", "-i", str(path), "-f", "f32le", "-ac", "1", "-ar", "16000", "-"],
                         capture_output=True, check=True).stdout
    return np.frombuffer(out, np.float32)

def peak_gb():
    try:
        import mlx.core as mx
        return mx.get_peak_memory() / 1e9
    except Exception: return float("nan")

# ---- recognizers: name -> loader returning transcribe(samples, prompt) -> str ----

def whisper(repo):
    def make():
        import mlx_whisper
        def run(samples, prompt):
            return mlx_whisper.transcribe(samples, path_or_hf_repo=repo, language="en", verbose=None, initial_prompt=", ".join(prompt) if prompt else None,
                                          condition_on_previous_text=False)["text"]
        return run
    return make

def mlx_audio(repo, **kw):
    """mlx-audio models: samples in, terms as `hotwords`."""
    def make():
        import mlx.core as mx
        from mlx_audio.stt.utils import load_model
        model = load_model(repo)
        def run(samples, prompt):
            return model.generate(mx.array(samples), **kw, **({"hotwords": prompt} if prompt else {})).text
        return run
    return make

RECOGNIZERS = {
    "whisper-large-v3": whisper("mlx-community/whisper-large-v3-mlx"),
    "whisper-large-v3-turbo": whisper("mlx-community/whisper-large-v3-turbo"),
    "qwen3-asr-1.7b": mlx_audio("mlx-community/Qwen3-ASR-1.7B-8bit", language="English"),
    "granite-speech-5.0-2b": mlx_audio("ibm-granite/granite-speech-5.0-2b"),
}

def recognizer(name):
    import numpy as np
    with quiet():  # ponytail: hides load errors too; rerun `smoke` with ASR_DEBUG=1 to see them (synthetic audio only)
        run = RECOGNIZERS[name]()
        run(np.zeros(16000, np.float32), None)  # warm up: model load stays out of the timings
        return run

def transcribe_all(name, items, prompt, out_path, budget):
    """items: [(key, audio path, prompt text)]. Caches {key: {hyp, sec, dur}}; resumable."""
    done = load(out_path)
    todo = [it for it in items if it[0] not in done]
    if not todo: return done, True
    run, start, errors = recognizer(name), time.time(), Counter()
    for n, (key, path, ptext) in enumerate(todo):
        if time.time() - start > budget: break
        try:
            samples = pcm(path)
            t = time.time()
            with quiet(): hyp = run(samples, ptext if prompt else None)
            done[key] = {"hyp": hyp.strip(), "sec": time.time() - t, "dur": len(samples) / 16000}
        except Exception as e:  # never the message: it may quote the audio's text
            errors[type(e).__name__] += 1
            done[key] = {"hyp": None, "sec": 0, "dur": 0, "error": type(e).__name__}
        if n % 20 == 19: save(out_path, done)
    save(out_path, done)
    left = sum(it[0] not in done for it in items)
    print(f"{name}{'+prompt' if prompt else ''}: {len(done)}/{len(items)} cached, {left} left, errors {dict(errors)}, peak MLX {peak_gb():.1f} GB, "
          f"maxrss {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1e9:.1f} GB")
    return done, left == 0

# ---- bench (ground truth) ----

def bench_cases():
    cases = [json.loads(l) for l in (MAIN / "bench/cases.jsonl").read_text().splitlines() if l.strip()]
    return [c for c in cases if c["id"].startswith("s-") and (AUDIO_REAL / f"{c['id']}.wav").exists()]

TERM = r"(?:[A-Z][\w'-]*|[a-z]+[A-Z]\w*|\w*\d\w*)"

def bench_prompt(c):
    """Saved vocabulary plus capitalised, camelCase or digit-bearing runs on the case's screen: a rough stand-in for
    Pipeline.boostTerms (which also drops dictionary-word terms)."""
    screen = " ".join(c.get(k) or "" for k in ("window", "context", "ocr"))
    return list(dict.fromkeys((c.get("vocabulary") or []) + re.findall(rf"{TERM}(?: {TERM})*", screen)))[:60] or None

def bench_score(label, hyps, secs=None, durs=None):
    """hyps: {case id: text}. One table row of counts."""
    cases = [c for c in bench_cases() if hyps.get(c["id"]) is not None]
    refs = [c.get("transcript") or c["speak"] for c in cases]
    hs = [hyps[c["id"]] for c in cases]
    per = [wer(r, h) for r, h in zip(refs, hs)]
    edits = sum(align(words(r), words(h))[0] for r, h in zip(refs, hs))
    rec = [x for x in (term_recall(c.get("mustContain") or [], h) for c, h in zip(cases, hs)) if x is not None]
    terms = [(t, h) for c, h in zip(cases, hs) for t in c.get("mustContain") or []]
    hit = sum(term_recall([t], h) == 1 for t, h in terms)
    exact = sum(words(r) == words(h) for r, h in zip(refs, hs))
    t = f"{statistics.median(secs):6.2f}" if secs else "     -"
    rtf = f"{sum(secs) / sum(durs):6.3f}" if secs and durs and sum(durs) else "     -"
    print(f"{label:38} {len(cases):3} {100 * statistics.mean(per):6.1f} {100 * edits / sum(len(words(r)) for r in refs):6.1f} "
          f"{100 * statistics.mean(rec):6.1f} {hit:3}/{len(terms):<3} {exact:3} {t} {rtf}")
    return per

HEAD = f"{'recognizer':38} {'n':>3} {'WER%':>6} {'cWER%':>6} {'recall':>6} {'terms':>7} {'exa':>3} {'s/clip':>6} {'RTF':>6}"

def stem(model):
    """A PoptalkBench speech model's cache name: Parakeet's are parakeet-<id>, Apple's recognizer is apple."""
    return model if model == "apple" else f"parakeet-{model}"

def oracle(rows, ref, names):
    """Word errors against `ref` when each clip takes the best of `names`' hypotheses (word lists)."""
    return sum(min(align(x[ref], x[n])[0] for n in names) for x in rows)

def swift_run(model, cases_file, out, extra):
    """PoptalkBench prints what it heard: stdout and stderr are dropped. Returns the result JSON."""
    out.mkdir(parents=True, exist_ok=True)
    for old in out.glob("*.json"): old.unlink()
    r = subprocess.run([str(BENCH_BIN), "--provider", "raw", "--runs", "1", "--speech-model", model, "--cases", str(cases_file),
                        "--out", str(out), "--confidences", *extra], cwd=MAIN, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    files = list(out.glob("*.json"))
    if r.returncode or not files: sys.exit(f"PoptalkBench exit {r.returncode}, {len(files)} result files")
    os.chmod(files[0], 0o600)
    return json.loads(files[0].read_text())

def conf_fields(s, kind="raw"):
    """A cache entry's recognizer-confidence fields from a PoptalkBench --confidences speech run: the recognizer's own
    confidence, the raw text's tokens as [token, start, end, confidence] (text: stays in the private cache), and the
    CTC log-likelihood of this kind's text."""
    return {"conf": s.get("confidence"), "toks": [[t["token"], t["start"], t["end"], t["confidence"]] for t in s.get("tokens") or []],
            "ctc": s.get("ctcBoosted" if kind == "boost" else "ctcRaw")}

def swift_bench(model):
    t = time.time()
    rep = swift_run(model, MAIN / "bench/cases.jsonl", cache_dir(f"swift-bench/{model}"), ["--filter", "s-*", "--audio-dir", str(AUDIO_REAL)])
    runs = {c["id"]: c["runs"][0]["speech"] for c in rep["cases"] if c.get("audio") == "real" and c["runs"][0].get("speech")}
    durs = {c["id"]: len(pcm(AUDIO_REAL / f"{c['id']}.wav")) / 16000 for c in bench_cases()}
    for kind, key in (("raw", "raw"), ("boost", "boosted")):
        save(cache_dir("bench") / f"{stem(model)}-{kind}.json",
             {i: {"hyp": s[key], "sec": s["asrSeconds"] + (s["rescoreSeconds"] if kind == "boost" else 0), "dur": durs.get(i, 0), **conf_fields(s, kind)} for i, s in runs.items()})
    # the mirror must reproduce the bench's own numbers
    refs = {c["id"]: c.get("transcript") or c["speak"] for c in bench_cases()}
    off = sum(abs(wer(refs[i], s["raw"]) - s["werRaw"]) > 1e-9 or abs(wer(refs[i], s["boosted"]) - s["werBoosted"]) > 1e-9 for i, s in runs.items())
    print(f"{stem(model)}: {len(runs)} real clips in {time.time() - t:.0f}s; python WER differs from the bench's on {off} clips; "
          f"boost fixed {sum(s['boostFixed'] for s in runs.values())} broken {sum(s['boostBroken'] for s in runs.values())}")

def bench_report():
    print(HEAD)
    per = {}
    for f in sorted(cache_dir("bench").glob("*.json")):
        d = load(f)
        ok = {k: v for k, v in d.items() if v["hyp"] is not None}
        per[f.stem] = dict(zip([c["id"] for c in bench_cases() if c["id"] in ok],
                               bench_score(f.stem, {k: v["hyp"] for k, v in ok.items()}, [v["sec"] for v in ok.values()], [v["dur"] for v in ok.values()])))
    import random
    rng = random.Random(0)
    for base in ("parakeet-v2-raw", "parakeet-v2-boost"):
        if base not in per: continue
        print(f"\npaired vs {base} (per-clip WER): clips better / worse / same; mean difference in points, bootstrap 95% interval")
        for name, p in per.items():
            if name == base: continue
            diff = [100 * (p[i] - per[base][i]) for i in p if i in per[base]]
            boots = sorted(statistics.mean(rng.choices(diff, k=len(diff))) for _ in range(4000))
            print(f"{name:38} {sum(x < 0 for x in diff):3} / {sum(x > 0 for x in diff):3} / {sum(x == 0 for x in diff):3}   "
                  f"{statistics.mean(diff):+6.1f}  [{boots[100]:+.1f}, {boots[3899]:+.1f}]")

# ---- history ----

CTX = re.compile(r'^<screen app="([^"]*)" window="([^"]*)">\n(.*)\n</screen>(?:\n<vocabulary>(.*)</vocabulary>)?\n<transcript>', re.S)

def parse_ctx(content):
    """(screen text with window and app, vocabulary) from a recorded prompt, as scripts/replay.zsh build() reads it."""
    m = CTX.match(content or "")
    if not m: return None
    app, window, screen, vocab = (html.unescape(g or "") for g in m.groups())
    return f"{screen} {window} {app}", [v for v in vocab.split(", ") if v]

def history():
    rows, trouble = {}, set()
    for line in (HIST / "history.jsonl").read_text().splitlines():
        try: r = json.loads(line)
        except ValueError: continue
        if not isinstance(r, dict): continue
        if r.get("type") in ("undo", "redictation", "typedCorrection"): trouble.add(r.get("id"))
        if r.get("type") == "request" and not r.get("selection") and r.get("audio") and (HIST / r["audio"]).exists():
            rows[r["id"]] = r
    return sorted(rows.values(), key=lambda r: r.get("at") or 0), trouble

def hist_prompt(r):
    users = [m.get("content") for m in r.get("messages") or [] if m.get("role") == "user"]
    ctx = parse_ctx(users[-1]) if users else None
    terms = list(dict.fromkeys((r.get("boost") or [])[:60] + (ctx[1] if ctx else [])))
    return terms or None

def swift_hist(model):
    rows, _ = history()
    d = cache_dir("swift-hist")
    cases = d / "cases.jsonl"
    cases.write_text("".join(json.dumps({"id": f"h{i}", "kind": "dictation", "transcript": "x", "audio": str(HIST / r["audio"])}) + "\n"
                             for i, r in enumerate(rows)))
    os.chmod(cases, 0o600)
    t = time.time()
    rep = swift_run(model, cases, d / model, ["--boost", "off"])
    out = {}
    for c in rep["cases"]:
        s = c["runs"][0].get("speech")
        if s: out[rows[int(c["id"][1:])]["id"]] = {"hyp": s["raw"], "sec": s["asrSeconds"], "dur": s.get("audioSeconds") or 0, **conf_fields(s)}
    save(cache_dir("hist") / f"{stem(model)}.json", out)
    print(f"{stem(model)}: {len(out)}/{len(rows)} history clips in {time.time() - t:.0f}s, median asr {statistics.median(v['sec'] for v in out.values()):.2f}s")

FILLERS = set("um uh uhm umm erm er ah hmm mm mhm like you know i mean".split())
NUMBER_WORDS = set("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen "
                   "nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand million billion percent dollars dollar "
                   "first second third am pm point oh".split())

def numberish(w): return any(ch.isdigit() for ch in w) or w in NUMBER_WORDS

_dict = None
def in_dictionary(w):
    global _dict
    if _dict is None:
        p = Path("/usr/share/dict/words")
        _dict = {x.lower() for x in p.read_text().split()} if p.exists() else set()
    w = w.lower().split("'")[0]
    # ponytail: suffix stripping, not a lemmatiser; fine for a shape tally
    return any(x in _dict for x in (w, w.removesuffix("s"), w.removesuffix("es"), w.removesuffix("ed"), w.removesuffix("d"),
                                    w.removesuffix("ing"), w.removesuffix("ing") + "e", w.removesuffix("ly"), w.removesuffix("ies") + "y"))

def shape(tok, sentence_start):
    if any(ch.isdigit() for ch in tok): return "digits"
    if re.search(r"[a-z][A-Z]", tok) or (len(tok) > 1 and tok.isupper()): return "identifier"
    if tok[0].isupper() and tok != "I" and not tok.startswith("I'") and (not sentence_start or not in_dictionary(tok)): return "capitalised"
    return "lowercase dictionary" if in_dictionary(tok) else "lowercase non-dictionary"

def disagreement(pairs):
    """pairs: [(words a, words b)]. Word rate = edits / the longer side, summed; clip rate = clips that differ."""
    pairs = [(a, b) for a, b in pairs if a is not None and b is not None]
    if not pairs: return None
    e = sum(align(a, b)[0] for a, b in pairs)
    return 100 * e / max(1, sum(max(len(a), len(b)) for a, b in pairs)), 100 * sum(a != b for a, b in pairs) / len(pairs), len(pairs)

def matrix(title, rows, cols):
    """rows: list of {source: words or None}."""
    print(f"\n{title}: {len(rows)} clips. Cell: word disagreement % / clips that differ %")
    print(" " * 24 + "".join(f"{c[:13]:>14}" for c in cols[1:]))
    for i, a in enumerate(cols[:-1]):
        cells = []
        for j, b in enumerate(cols[1:], 1):
            r = disagreement([(x[a], x[b]) for x in rows]) if j > i else None
            cells.append(f"{r[0]:6.1f} /{r[1]:5.1f}" if r else " " * 13)
        print(f"{a[:23]:24}" + " ".join(cells))

def analyze(silver_names, short):
    rows, trouble = history()
    hyps = {f.stem: load(f) for f in sorted(cache_dir("hist").glob("*.json"))}
    recs = [n for n in hyps if sum(1 for r in rows if (hyps[n].get(r["id"]) or {}).get("hyp") is not None) >= 0.9 * len(rows)]
    print(f"history dictations with audio: {len(rows)}; recognizers with >=90% coverage: {recs}; skipped: {[n for n in hyps if n not in recs]}")
    data = []
    for r in rows:
        dictated = str(r.get("outcome") or "").startswith("Dictated")
        x = {"raw": words(r.get("rawTranscript") or ""), "boosted": words(r.get("transcript") or ""),
             "text": words(r.get("text") or "") if dictated else None, "_r": r}
        for n in recs:
            h = (hyps[n].get(r["id"]) or {}).get("hyp")
            x[n] = words(h) if h is not None else None
        data.append(x)
    cols = ["raw", "boosted", "text"] + recs
    if short: cols = [c for c in cols if c in short.split(",")]
    by_model = Counter(x["_r"].get("speechModel") for x in data)
    print(f"by speechModel: {dict(by_model)}; inserted (outcome Dictated*): {sum(x['text'] is not None for x in data)}; "
          f"trouble-flagged: {sum(x['_r']['id'] in trouble for x in data)}")
    print(f"median words per clip (stored raw): {statistics.median(len(x['raw']) for x in data)}; total words {sum(len(x['raw']) for x in data)}")

    print("\n== 1. pairwise disagreement ==")
    matrix("all", data, cols)
    for m in sorted(k for k in by_model if k):
        matrix(f"speechModel {m}", [x for x in data if x["_r"].get("speechModel") == m], cols)

    print("\n== 5. troubled (undo, redictation, typedCorrection) vs untroubled ==")
    matrix("troubled", [x for x in data if x["_r"]["id"] in trouble], cols)
    matrix("untroubled", [x for x in data if x["_r"]["id"] not in trouble], cols)

    a, b = silver_names.split(",")
    if a not in recs or b not in recs: sys.exit(f"silver needs cached {a} and {b}")
    silver = [x for x in data if x[a] and x[a] == x[b]]
    rest = [x for x in data if not (x[a] and x[a] == x[b])]
    print(f"\n== 2. silver reference: {a} == {b} after normalisation ==")
    print(f"qualify: {len(silver)}/{len(data)} clips ({100 * len(silver) / len(data):.0f}%), {sum(len(x[a]) for x in silver)} words; "
          f"median words silver {statistics.median(len(x[a]) for x in silver) if silver else 0} vs other {statistics.median(len(x['raw']) for x in rest) if rest else 0}; "
          f"troubled share silver {100 * sum(x['_r']['id'] in trouble for x in silver) / max(1, len(silver)):.0f}% vs other {100 * sum(x['_r']['id'] in trouble for x in rest) / max(1, len(rest)):.0f}%")
    r1, r2 = disagreement([(x["raw"], x["boosted"]) for x in silver]), disagreement([(x["raw"], x["boosted"]) for x in rest])
    print(f"bias check, raw vs boosted disagreement: silver {r1[0]:.1f}% of words, other {r2[0]:.1f}%" if r1 and r2 else "")
    print(f"{'source':24} {'subset':8} {'n':>4} {'WER%':>6} {'cWER%':>6} {'exact':>9} {'sub':>5} {'del':>5} {'ins':>5}")
    for label, sub in [("all", silver)] + [(m, [x for x in silver if x["_r"].get("speechModel") == m]) for m in sorted(k for k in by_model if k)]:
        for src in ["raw", "boosted", "text"] + [n for n in recs if n not in (a, b)]:
            s = [x for x in sub if x[src] is not None]
            if not s: continue
            al = [(x, align(x[a], x[src])) for x in s]
            edits, refw = sum(e for _, (e, _, _) in al), sum(len(x[a]) for x in s)
            subs = sum(len(p) - len(m) for _, (_, m, p) in al)
            dels = sum(len(x[a]) - len(p) for x, (_, _, p) in al)
            print(f"{src[:23]:24} {label:8} {len(s):4} {100 * statistics.mean(e / len(x[a]) for x, (e, _, _) in al):6.1f} {100 * edits / refw:6.1f} "
                  f"{sum(e == 0 for _, (e, _, _) in al):4}/{len(s):<4} {subs:5} {dels:5} {edits - subs - dels:5}")

    print("\n== 3. stage attribution on silver clips that were inserted (per silver word) ==")
    cat, shapes, ctx_hit, ins = Counter(), Counter(), Counter(), Counter()
    for x in silver:
        if x["text"] is None: continue
        ref, toks = x[a], tokens((hyps[a][x["_r"]["id"]])["hyp"])
        (_, mr, pr), (_, mb, _), (_, mt, pt) = align(ref, x["raw"]), align(ref, x["boosted"]), align(ref, x["text"])
        for name, src, pairs in (("raw", x["raw"], pr), ("text", x["text"], pt)): ins[name] += len(src) - len(pairs)
        users = [m.get("content") for m in x["_r"].get("messages") or [] if m.get("role") == "user"]
        ctx = parse_ctx(users[-1]) if users else None
        screen = set(words(ctx[0])) if ctx else set()
        vocab = set(words(" ".join((ctx[1] if ctx else []) + (x["_r"].get("boost") or []))))
        cat["silver words"] += len(ref)
        for i, w in enumerate(ref):
            okr, okb, okt = i in mr, i in mb, i in mt
            if okr and okb and okt: continue
            hyp_r = x["raw"][pr[i]] if i in pr else ""
            hyp_t = x["text"][pt[i]] if i in pt else ""
            if numberish(w) or numberish(hyp_r) or numberish(hyp_t): cat["excluded: number formatting"] += 1; continue
            if not okr:
                if okt: cat["speech error, boost fixed" if okb else "speech error, cleanup fixed"] += 1
                else:
                    cat["speech error survived to text"] += 1
                    if okb: cat["  (of which boost had fixed, cleanup undid)"] += 1
                    cat["  (of which raw substituted)" if i in pr else "  (of which raw dropped the word)"] += 1
                    ctx_hit["no recorded prompt" if ctx is None else "on screen" if w in screen else "in vocabulary/boost list" if w in vocab else "nowhere in context"] += 1
                    if len(toks) == len(ref): shapes[shape(*toks[i])] += 1
            elif not okb: cat["correct word boost broke" + (", cleanup repaired" if okt else "")] += 1
            elif w in FILLERS or (i > 0 and ref[i - 1] == w) or (i + 1 < len(ref) and ref[i + 1] == w): cat["excluded: cleanup removed filler/repeat"] += 1
            else: cat["correct word cleanup broke" + (" (substituted)" if i in pt else " (dropped)")] += 1
    for k, v in cat.items(): print(f"{k:48} {v:6}")
    print(f"inserted words with no silver counterpart: raw {ins['raw']}, text {ins['text']}")
    print("survived speech errors, was the silver word in context:", dict(ctx_hit))
    print("survived speech errors, shape of the silver word:", dict(shapes))
    print("rules: number formatting = the silver, raw or text word has a digit or is a number word; filler/repeat = silver word in "
          f"{sorted(FILLERS)} or equal to its neighbour. Cleanup dropping a self-correction still counts as 'cleanup broke (dropped)'.")

    # What the silver pair leaves out: raw words with no silver counterpart, by kind.
    kinds = Counter()
    for x in silver:
        _, _, pr = align(x[a], x["raw"])
        used = set(pr.values())
        for j, w in enumerate(x["raw"]):
            if j in used: continue
            rep = (j > 0 and x["raw"][j - 1] == w) or (j + 1 < len(x["raw"]) and x["raw"][j + 1] == w)
            kinds["filler" if w in FILLERS else "repeat" if rep else "number" if numberish(w) else "other"] += 1
    print("raw words with no silver counterpart, by kind:", dict(kinds))

    print("\n== context: boost and a term prompt ==")
    for label, sub in (("all", data), ("silver", silver)):
        ch = [x for x in sub if x["raw"] != x["boosted"]]
        line = f"{label}: boost changed {len(ch)}/{len(sub)} clips"
        for n in recs:
            if n.endswith("+prompt"):
                line += f"; {n} equals boosted on {sum(x[n] == x['boosted'] for x in ch)}, equals raw on {sum(x[n] == x['raw'] for x in ch)}"
        print(line + (f"; silver equals boosted on {sum(x[a] == x['boosted'] for x in ch)}, raw on {sum(x[a] == x['raw'] for x in ch)}" if label == "silver" else ""))
    for n in recs:
        base = n.removesuffix("+prompt")
        if n == base or base not in recs: continue
        both = [x for x in data if x[n] is not None and x[base] is not None]
        prompted = sum(1 for x in both if hist_prompt(x["_r"]))
        blow = sum(len(x[n]) > 2 * len(x[base]) + 5 for x in both)
        empty = sum(not x[n] and bool(x[base]) for x in both)
        ok = [x for x in both if len(x[n]) <= 2 * len(x[base]) + 5]
        d = disagreement([(x[n], x[base]) for x in ok])
        print(f"{n} vs {base}: {prompted}/{len(both)} clips had terms; changed {sum(x[n] != x[base] for x in both)} clips; "
              f"output over 2x+5 words longer on {blow}; empty on {empty}; without those {d[0]:.1f}% of words differ")
        sv = [x for x in silver if x[n] is not None]
        print(f"  on silver clips: prompt changed {sum(x[n] != x[a] for x in sv)}/{len(sv)} (every change there is away from the two-recognizer agreement)")

    print("\n== 4. oracle headroom: a second Parakeet hypothesis ==")
    if "parakeet-v2" in recs and "parakeet-v3" in recs:
        for m in sorted(k for k in by_model if k):
            same = disagreement([(x["raw"], x[f"parakeet-{m}"]) for x in data if x["_r"].get("speechModel") == m and f"parakeet-{m}" in x])
            if same: print(f"re-run check, stored {m} raw vs offline {m} re-run: {same[0]:.1f}% of words, {same[1]:.0f}% of {same[2]} clips differ")
        print(f"{'stored':8} {'silver n':>8} {'raw wrong':>9} {'v2 right':>8} {'v3 right':>8} {'either':>7} {'boosted wrong':>13} {'v2/v3 right':>11}")
        for m in ["all"] + sorted(k for k in by_model if k):
            s = [x for x in silver if (m == "all" or x["_r"].get("speechModel") == m) and x["parakeet-v2"] is not None and x["parakeet-v3"] is not None]
            wrong = [x for x in s if x["raw"] != x[a]]
            bwrong = [x for x in s if x["boosted"] != x[a]]
            v2, v3 = sum(x["parakeet-v2"] == x[a] for x in wrong), sum(x["parakeet-v3"] == x[a] for x in wrong)
            either = sum(x["parakeet-v2"] == x[a] or x["parakeet-v3"] == x[a] for x in wrong)
            beither = sum(x["parakeet-v2"] == x[a] or x["parakeet-v3"] == x[a] for x in bwrong)
            print(f"{m:8} {len(s):8} {len(wrong):9} {v2:8} {v3:8} {either:7} {len(bwrong):13} {beither:11}")
        s = [x for x in silver if x["parakeet-v2"] is not None and x["parakeet-v3"] is not None]
        e2, e3 = [align(x[a], x["parakeet-v2"])[0] for x in s], [align(x[a], x["parakeet-v3"])[0] for x in s]
        n = max(1, sum(len(x[a]) for x in s))
        print(f"word errors vs silver on {len(s)} clips: v2 {sum(e2)} ({100 * sum(e2) / n:.1f}%), v3 {sum(e3)} ({100 * sum(e3) / n:.1f}%), "
              f"per-clip oracle pick {sum(map(min, e2, e3))} ({100 * sum(map(min, e2, e3)) / n:.1f}%)")
    else: print("skipped: run swift-hist v2 and v3 first")

    print("\n== 6. oracle over recognizer sets: silver word errors when each clip takes its best hypothesis ==")
    P = [n for n in ("parakeet-v2", "parakeet-v3", "parakeet-ultra") if n in recs]
    sets = [P[:1], P] + ([P + ["apple"], P[:1] + ["apple"], ["apple"]] if "apple" in recs else [])
    s = [x for x in silver if all(x[n] is not None for n in sets[2 if "apple" in recs else 1])]
    n = max(1, sum(len(x[a]) for x in s))
    for names in sets:
        e = oracle(s, a, names)
        print(f"{'+'.join(names):48} {len(s):4} clips {e:5} errors ({100 * e / n:.1f}%), all right on {sum(any(x[m] == x[a] for m in names) for x in s)}")
    if "apple" in recs:
        full = [x for x in data if all(x[m] is not None for m in P + ["apple"])]
        for label, sub in (("all", full), ("silver", s)):
            print(f"apple differs from every Parakeet hypothesis on {sum(all(x['apple'] != x[m] for m in P) for x in sub)}/{len(sub)} {label} clips; "
                  f"Parakeet hypotheses differ among themselves on {sum(any(x[m] != x[P[0]] for m in P) for x in sub)}")
        best = lambda x: min(align(x[a], x[m])[0] for m in P)
        print(f"silver clips no Parakeet got right: {sum(best(x) > 0 for x in s)}, of which apple right: {sum(best(x) > 0 and x['apple'] == x[a] for x in s)}; "
              f"apple has fewer errors than the best Parakeet on {sum(align(x[a], x['apple'])[0] < best(x) for x in s)}, more on "
              f"{sum(align(x[a], x['apple'])[0] > best(x) for x in s)}")
    for m in P + ["apple"] * ("apple" in recs):
        t = sorted(v["sec"] for v in hyps[m].values() if v.get("hyp") is not None)
        print(f"{m:16} asr seconds per clip: median {statistics.median(t):.2f}, p90 {t[int(0.9 * len(t))]:.2f} (each from its own swift-hist run)")

def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd")
    p.add_argument("name", nargs="?")
    p.add_argument("--prompt", action="store_true")
    p.add_argument("--budget", type=float, default=480)
    p.add_argument("--silver", default="whisper-large-v3,qwen3-asr-1.7b")
    p.add_argument("--cols", help="analyze: only these sources in the matrices")
    a = p.parse_args()
    suffix = "+prompt" if a.prompt else ""
    if a.cmd == "selftest": selftest()
    elif a.cmd == "smoke":
        text, ptext = "Please ask Priya to review the Kubernetes migration plan before Thursday.", ["Priya", "Kubernetes", "Grafana"]
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["say", "-o", f"{d}/a.aiff", text], check=True)
            run = RECOGNIZERS[a.name]() if os.environ.get("ASR_DEBUG") else recognizer(a.name)
            t = time.time()
            hyp = run(pcm(f"{d}/a.aiff"), ptext if a.prompt else None)
            print(f"synthetic hyp: {hyp!r}  ({time.time() - t:.2f}s, WER {wer(text, hyp):.2f}, peak MLX {peak_gb():.1f} GB)")
    elif a.cmd == "swift-bench": swift_bench(a.name)
    elif a.cmd == "bench":
        items = [(c["id"], AUDIO_REAL / f"{c['id']}.wav", bench_prompt(c)) for c in bench_cases()]
        transcribe_all(a.name, items, a.prompt, cache_dir("bench") / f"{a.name}{suffix}.json", a.budget)
    elif a.cmd == "bench-report": bench_report()
    elif a.cmd == "swift-hist": swift_hist(a.name)
    elif a.cmd == "hist":
        rows, _ = history()
        items = [(r["id"], HIST / r["audio"], hist_prompt(r)) for r in rows]
        _, done = transcribe_all(a.name, items, a.prompt, cache_dir("hist") / f"{a.name}{suffix}.json", a.budget)
        print("done" if done else "more left: rerun")
    elif a.cmd == "analyze": analyze(a.silver, a.cols)
    else: p.error("unknown command")

if __name__ == "__main__":
    main()
