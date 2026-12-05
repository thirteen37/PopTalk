#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["mlx-lm", "numpy"]
# ///
"""#164: how much of the v2/v3/ultra oracle headroom does a real hypothesis picker capture? Offline experiment.

PRIVACY: as asr_compare.py. Prints counts, rates, timings, model names and feature weights only; LM scores are cached
under the history folder (asr-cache/picker/) keyed by a hash of the text. Exceptions print their type and line only.
Run outside the sandbox with the training venv (it has an mlx-lm that loads Gemma 4): training/.venv/bin/python.

  hyp_picker.py selftest               synthetic data only
  hyp_picker.py prep                   PoptalkBench: ultra over history audio; v2/v3/ultra on the synthetic-voice bench
  hyp_picker.py prep-synth             only the synthetic-voice bench
  hyp_picker.py lm-smoke [v7]          synthetic text: cached-prefix scores equal uncached ones
  hyp_picker.py lm base|v7 [--budget 480]   resumable Gemma 4 E2B scoring; rerun until it says done
  hyp_picker.py report [--lm base|v7]  the tables
  hyp_picker.py lm-combo base|v7 [--budget 480]   resumable: span combinations and whole hypotheses, under each context variant
  hyp_picker.py span-report [--lm base|v7]   whole pick against span-combination pick, with and without the extra context
  hyp_picker.py replay-report          counts over scripts/replay-audio.zsh's outputs: the pick end to end, off vs on
  hyp_picker.py cleanup-report         the same outputs: what cleanup changed, by class, against the references; a term-swap guard
"""
import argparse, difflib, hashlib, itertools, json, math, random, re, statistics, sys, time, traceback
from collections import Counter, defaultdict
from datetime import datetime
from functools import lru_cache
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import asr_compare as A
import word_changes as wc

MODELS = ["v2", "v3", "ultra"]  # MODELS[0] is the default hypothesis and the vote's backbone
BASE = "mlx-community/gemma-4-e2b-it-4bit"
ADAPTER = A.MAIN / "adapters/gemma-4-e2b-poptalk-v7"  # loaded unfused; never fuse (#103)
TROUBLE = ("undo", "redictation", "typedCorrection", "correction")
COMBO_MAX = 32  # span combinations: up to this many, every one is scored; above, combo_search's shortcut
ORACLE_MAX = 4096  # the span oracle tries every combination up to this many
SHORT = 5  # Pipeline.shortDictationWords: the app blanks the screen text up to this many words
GAP, EARLIER_MAX, EARLIER_WORDS = 30 * 60, 3, 60  # earlier dictations in the same window: seconds back, how many, words kept
EMPTY_CTX = '<screen app="" window="">\n\n</screen>\n'
HES = set("um uh uhm umm erm er ah hmm mm mhm oh like".split())

# ---- tokens, spans, assembly ----

def toks(text):
    """Whitespace tokens as (raw, word key); a token with no word joins the one before."""
    out = []
    for t in text.split():
        k = tuple(A.words(t))
        if k: out.append([t, k])
        elif out: out[-1][0] += " " + t
    return [(t, k) for t, k in out]

def flat(tl): return tuple(w for _, k in tl for w in k)

def segment(H):
    """H: token lists, H[0] the backbone. Returns [("a", token) | ("s", span)]: anchors are backbone tokens that every
    other hypothesis matches; a span is what lies between two anchors, with each hypothesis's tokens there."""
    base = [k for _, k in H[0]]
    al = [A.align(base, [k for _, k in h])[1:] for h in H[1:]]
    anchors = [i for i in range(len(base)) if all(i in m for m, _ in al)]
    segs, prev = [], [0] * len(H)
    for i in anchors + [None]:
        end = [len(h) for h in H] if i is None else [i] + [p[i] for _, p in al]
        cands = [h[a:b] for h, a, b in zip(H, prev, end)]
        if len({flat(c) for c in cands}) > 1:
            dist = {}
            for n, c in enumerate(cands): dist.setdefault(flat(c), (flat(c), c, []))[2].append(n)
            segs.append(("s", {"cands": cands, "dist": list(dist.values())}))  # dist[0] holds the default
        else: segs += [("a", t) for t in cands[0]]
        if i is not None:
            segs.append(("a", H[0][i]))
            prev = [e + 1 for e in end]
    spans = [x for kind, x in segs if kind == "s"]
    for n, (kind, x) in enumerate(segs):
        if kind != "s": continue
        x["prev"] = segs[n - 1][1][1][-1] if n and segs[n - 1][0] == "a" else ""
        x["next"] = segs[n + 1][1][1][0] if n + 1 < len(segs) and segs[n + 1][0] == "a" else ""
        x["cls"] = span_class(x)
    return segs, spans

def assemble(segs, choice):
    """Text with `choice[j]` (a token list) in span j."""
    it = iter(choice)
    return " ".join(t for kind, x in segs for t, _ in ([x] if kind == "a" else next(it)))

def filler_only(a, b, prev, nxt):
    """The longer word list is the shorter plus hesitations, "you know"/"i mean" or repeated words."""
    short, long = sorted((list(a), list(b)), key=len)
    if len(short) == len(long): return False
    e, matched, _ = A.align(long, short)
    if e != len(long) - len(short): return False
    ctx, rest = [prev] + long + [nxt], []
    for i in (i for i in range(len(long)) if i not in matched):
        if long[i] in HES or ctx[i] == long[i] or ctx[i + 2] == long[i]: continue
        rest.append(long[i])
    return re.fullmatch(r"(you know |i mean )*", " ".join(rest) + " " if rest else "") is not None

def span_class(s):
    """number: a word only some candidates have is a digit or number word; filler: every alternative differs from the
    default by fillers or repeats only; else other."""
    ws = [set(k) for k, _, _ in s["dist"]]
    if any(A.numberish(w) for w in set.union(*ws) - set.intersection(*ws)): return "number"
    d = s["dist"][0][0]
    return "filler" if all(filler_only(d, k, s["prev"], s["next"]) for k, _, _ in s["dist"][1:]) else "other"

def vote(cands):
    """Word-level majority inside a span, ROVER-style on the backbone candidate: a word, deletion or insertion that
    both other hypotheses share wins; anything else stays as the backbone has it."""
    base, others = cands[0], cands[1:]
    subs, ins = [], []
    for c in others:
        _, _, p = A.align([k for _, k in base], [k for _, k in c])
        inv, gaps, cur = {v: k for k, v in p.items()}, [[] for _ in range(len(base) + 1)], 0
        for j, t in enumerate(c):
            if j in inv: cur = inv[j] + 1
            else: gaps[cur].append(t)
        subs.append([c[p[i]] if i in p else None for i in range(len(base))])
        ins.append(gaps)
    key = lambda t: t and t[1]
    out = []
    for i in range(len(base) + 1):
        g = [x[i] for x in ins]
        if g[0] and all(flat(x) == flat(g[0]) for x in g): out += g[0]
        if i == len(base): break
        v = [x[i] for x in subs]
        if all(key(x) == key(v[0]) for x in v) and key(v[0]) != base[i][1]: out += [v[0]] if v[0] else []
        else: out.append(base[i])
    return out

def silver_label(c, R):
    """Per span: the index in `dist` of the candidate that recognizer words R have between the span's anchors, or None."""
    bw, start, pos = [], [], 0  # backbone words; first word index of each seg (span: where it would start)
    for kind, x in c["segs"]:
        start.append(len(bw))
        bw += list(x[1]) if kind == "a" else list(x["dist"][0][0])
    _, matched, pairs = A.align(bw, R)
    out = []
    for n, (kind, x) in enumerate(c["segs"]):
        if kind != "s": continue
        a, b = start[n], start[n] + len(x["dist"][0][0])  # backbone word range of the span
        if (a and a - 1 not in matched) or (b < len(bw) and b not in matched): out.append(None); continue
        got = tuple(R[pairs[a - 1] + 1 if a else 0: pairs[b] if b < len(bw) else len(R)])
        out.append(next((d for d, (k, _, _) in enumerate(x["dist"]) if k == got), None))
    return out

# ---- data ----

def esc(s): return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
def attr(s): return esc(s).replace('"', "&quot;")
def sha(s): return hashlib.sha1(s.encode()).hexdigest()[:16]

def clip(key, hyps, ctx, screen, vocab, **kw):
    c = {"key": key, "hyps": [" ".join(h.split()) for h in hyps], "ctx": ctx, "screen": set(A.words(screen)), "vocab": set(A.words(vocab)), **kw}
    c["segs"], c["spans"] = segment([toks(h) for h in c["hyps"]])
    c["base"] = [s["dist"][0][1] for s in c["spans"]]
    return c

def sub_text(c, j, d):
    return assemble(c["segs"], c["base"][:j] + [c["spans"][j]["dist"][d][1]] + c["base"][j + 1:])

def out_words(c, choice): return tuple(A.words(assemble(c["segs"], choice)))

def where(r):
    """(seconds, app, window title) of a history request, the last two as its recorded prompt has them; None without one."""
    users = [m.get("content") for m in r.get("messages") or [] if m.get("role") == "user"]
    m = A.CTX.match(users[-1] or "") if users else None
    return (datetime.fromisoformat(r["at"]).timestamp(), m.group(1), m.group(2)) if m else None

def earlier(past, at, app, window):
    """past: [(seconds, app, window, final text, ...)] of dictations that were inserted and not undone. The texts of the
    last EARLIER_MAX of them in this app and window within GAP before `at`, oldest first, cut to the last EARLIER_WORDS
    words. An empty window title is no window: nothing."""
    prev = sorted(x for x in past if window and x[1:3] == (app, window) and at - GAP <= x[0] < at)[-EARLIER_MAX:]
    return " ".join(" ".join(x[3] for x in prev).split()[-EARLIER_WORDS:])

def blank(ctx):
    """The prompt context with no screen text, as Pipeline.cleanupContext leaves it for a short dictation."""
    return re.sub(r"(<screen [^>]*>\n).*?(\n</screen>)", r"\1\2", ctx, count=1, flags=re.S)

def variants(c):
    """{name: prompt context} a clip is scored under. ctx: as recorded (history) or built from the case (bench; the
    screen text stays whatever the length). earlier: ctx, then the earlier dictations in the same window. blank: ctx
    without its screen text, where the hypotheses are short enough that the app would blank it and ctx has some."""
    v = {"ctx": c["ctx"] or EMPTY_CTX}
    if c.get("earlier"): v["earlier"] = v["ctx"] + f"<earlier>{esc(c['earlier'])}</earlier>\n"
    if max(len(h.split()) for h in c["hyps"]) <= SHORT and blank(v["ctx"]) != v["ctx"]: v["blank"] = blank(v["ctx"])
    return v

def history_set():
    rows, _ = A.history()
    H = {m: A.load(A.cache_dir("hist") / f"{A.stem(m)}.json") for m in MODELS}
    W, Q = (A.load(A.cache_dir("hist") / f"{n}.json") for n in ("whisper-large-v3", "qwen3-asr-1.7b"))
    trouble, undone, past = set(), set(), []
    for line in (A.HIST / "history.jsonl").read_text().splitlines():
        try: r = json.loads(line)
        except ValueError: continue
        if not isinstance(r, dict): continue
        if r.get("type") in TROUBLE: trouble.add(r.get("id"))
        if r.get("type") == "undo": undone.add(r.get("id"))
        if r.get("type") == "request" and r.get("text") and not r.get("selection") and str(r.get("outcome") or "").startswith("Dictated") and (at := where(r)):
            past.append((*at, r["text"], r["id"]))
    past = [x for x in past if x[4] not in undone]
    out = []
    for r in rows:
        hy = [(H[m].get(r["id"]) or {}).get("hyp") for m in MODELS]
        if any(h is None for h in hy): continue
        users = [m.get("content") for m in r.get("messages") or [] if m.get("role") == "user"]
        ctx = A.parse_ctx(users[-1]) if users else None
        w, q = ((X.get(r["id"]) or {}).get("hyp") for X in (W, Q))
        c = clip("hist:" + r["id"], hy, users[-1][:users[-1].index("<transcript>")] if ctx else None, ctx[0] if ctx else "",
                 " ".join((ctx[1] if ctx else []) + (r.get("boost") or [])), trouble=r["id"] in trouble,
                 w=tuple(A.words(w)) if w is not None else None, q=tuple(A.words(q)) if q is not None else None,
                 earlier=earlier(past, *at) if (at := where(r)) else "")
        c["ref"] = c["w"] if c["w"] and c["w"] == c["q"] else None  # clip-level silver
        if c["w"] is not None and c["q"] is not None:
            for s, a, b in zip(c["spans"], silver_label(c, list(c["w"])), silver_label(c, list(c["q"]))):
                s["label"] = a if a == b else None
        out.append(c)
    return out

def bench_set(sub, kind="raw"):
    """kind "boost": each model's hypothesis after the app's CTC vocabulary boost."""
    H = {m: A.load(A.cache_dir(sub) / f"{A.stem(m)}-{kind}.json") for m in MODELS}
    out = []
    for b in A.bench_cases():
        hy = [(H[m].get(b["id"]) or {}).get("hyp") for m in MODELS]
        if any(h is None for h in hy): continue
        text, vocab = "\n".join(x for x in (b.get("ocr"), b.get("context")) if x), b.get("vocabulary") or []
        ctx = f'<screen app="{attr(b.get("app") or "")}" window="{attr(b.get("window") or "")}">\n{esc(text)}\n</screen>'
        ctx += (f"\n<vocabulary>{esc(', '.join(vocab))}</vocabulary>" if vocab else "") + "\n"
        out.append(clip(f"{sub}{'+boost' if kind == 'boost' else ''}:{b['id']}", hy, ctx, " ".join([text, b.get("window") or "", b.get("app") or ""]), " ".join(vocab),
                        ref=tuple(A.words(b.get("transcript") or b["speak"])), terms=b.get("mustContain") or []))
    return out

def prep():
    A.swift_hist("ultra")
    prep_synth()

def prep_synth():
    for m in MODELS:
        t = time.time()
        rep = A.swift_run(m, A.MAIN / "bench/cases.jsonl", A.cache_dir(f"swift-bench-synth/{m}"), ["--filter", "s-*"])
        runs = {c["id"]: c["runs"][0]["speech"] for c in rep["cases"] if c.get("audio") != "real" and c["runs"][0].get("speech")}
        for kind, key in (("raw", "raw"), ("boost", "boosted")):
            A.save(A.cache_dir("bench-synth") / f"parakeet-{m}-{kind}.json", {i: {"hyp": s[key], "sec": s["asrSeconds"], "dur": s.get("audioSeconds") or 0, **A.conf_fields(s, kind)} for i, s in runs.items()})
        print(f"synthetic-voice bench, parakeet {m}: {len(runs)} clips in {time.time() - t:.0f}s")

# ---- language model ----

def system_prompt():
    """Prompts.dictationSystem, read from the Swift source so it cannot drift."""
    src = (A._ROOT / "Sources/PoptalkCore/Prompts.swift").read_text()
    body = re.search(r'static var dictationSystem = """\n(.*?)\n    """', src, re.S).group(1)
    return re.sub(r"\\\n", "", "\n".join(l.removeprefix("    ") for l in body.split("\n"))).replace('\\"', '"')

def scorer(adapter):
    """score(ctx, texts) -> log P(text</transcript> | the app's dictation prompt up to <transcript>) per text, less a
    constant shared by the call: the tokens every text starts with are run once (cached KV) and not scored.
    tokens=True: the per-token log-probabilities of the whole transcript segment instead (pick_model.py)."""
    import copy
    import mlx.core as mx, mlx.nn as nn
    from mlx_lm import load
    from mlx_lm.models.cache import make_prompt_cache
    model, tok = load(BASE, adapter_path=str(adapter) if adapter else None)
    system = system_prompt()

    def ids(ctx, text):
        s = tok.apply_chat_template([{"role": "system", "content": system},
                                     {"role": "user", "content": f"{ctx}<transcript>{esc(text)}</transcript>"}], tokenize=False)
        return tok.encode(s[:s.rindex("</transcript>") + len("</transcript>")], add_special_tokens=False)

    def tail(x, cache):
        lp = nn.log_softmax(model(mx.array(x[:-1])[None], cache=cache)[0].astype(mx.float32), axis=-1)
        return mx.take_along_axis(lp, mx.array(x[1:])[:, None], axis=-1)[:, 0].tolist()

    def score(ctx, texts, cached=True, tokens=False):
        I = [ids(ctx, t) for t in texts]
        J = I + [ids(ctx, "")] if tokens else I  # an empty transcript ends the shared prefix where the transcript starts
        k = next((i for i, col in enumerate(zip(*J)) if len(set(col)) > 1), min(map(len, J)))
        k = max(1, min(k, min(map(len, I)) - 1))  # I[n][k-1] is the last shared token and the first one fed per text
        if not cached: return [sum(tail(x, make_prompt_cache(model))) - (sum(tail(I[0][:k], make_prompt_cache(model))) if k > 1 else 0) for x in I]
        cache = make_prompt_cache(model)
        if k > 1:
            model(mx.array(I[0][:k - 1])[None], cache=cache)
            mx.eval([c.state for c in cache])
        out = [tail(x[k - 1:], copy.deepcopy(cache)) for x in I]
        return out if tokens else [sum(x) for x in out]
    return score

def lm_jobs(c):
    """(distinct whole hypotheses as heard, default + every span substitution), or None when the three agree."""
    if not c["spans"]: return None
    whole = list({tuple(A.words(h)): h for h in reversed(c["hyps"])}.values())
    subs = [assemble(c["segs"], c["base"])] + [sub_text(c, j, d) for j, s in enumerate(c["spans"]) for d in range(1, len(s["dist"]))]
    return whole, subs

def lm_run(name, budget):
    path = A.cache_dir("picker") / f"lm-{name}.json"
    done = A.load(path)
    todo = [c for cs in load_sets().values() for c in cs if c["key"] not in done and lm_jobs(c)]
    if todo:
        score, start, errors = scorer(ADAPTER if name == "v7" else None), time.time(), Counter()
        for n, c in enumerate(todo):
            if time.time() - start > budget: break
            try:
                out = {"lp": {}, "sec": {}}
                for part, texts in zip(("whole", "span"), lm_jobs(c)):
                    for tag, ctx in (("nc", EMPTY_CTX), ("ctx", c["ctx"])):
                        if ctx is None: lps, out["sec"][f"{tag}-{part}"] = [out["lp"][part][sha(x)]["nc"] for x in texts], None
                        else:
                            t = time.time()
                            lps = score(ctx, texts)
                            out["sec"][f"{tag}-{part}"] = time.time() - t
                        for x, lp in zip(texts, lps): out["lp"].setdefault(part, {}).setdefault(sha(x), {})[tag] = lp
                done[c["key"]] = out
            except Exception as e:  # never the message
                errors[type(e).__name__] += 1
                done[c["key"]] = {"error": type(e).__name__}
            if n % 20 == 19: A.save(path, done)
        A.save(path, done)
        left = sum(c["key"] not in done for c in todo)
        print(f"lm {name}: {len(done)} clips cached, {left} left, errors {dict(errors)}, peak MLX {A.peak_gb():.1f} GB")
        print("done" if not left else "more left: rerun")
    else: print("done")

def lm_smoke(name):
    score = scorer(ADAPTER if name == "v7" else None)
    ctx = '<screen app="Notes" window="Trip">\nPacking list for Lisbon with Priya\n</screen>\n'
    texts = ["Please ask Priya about the Lisbon trip.", "Please ask Prea about the Lisbon trip.", "Please ask Priya about the Lisbon trip trip."]
    for label, x in (("no context", EMPTY_CTX), ("screen", ctx)):
        t = time.time(); a = score(x, texts); ta = time.time() - t
        b = score(x, texts, cached=False)
        da, db = [v - a[0] for v in a], [v - b[0] for v in b]
        print(f"{label}: cached {[round(v, 2) for v in da]} ({ta:.2f}s) uncached {[round(v, 2) for v in db]}")
        # a chunked forward differs from a whole one by a few tenths on this 4-bit model; every text in a call shares the chunking
        assert max(abs(p - q) for p, q in zip(da, db)) < 0.6, "cached and uncached scores differ"
        assert da[1] < 0 and da[2] < 0, "the clean sentence should score highest"
    print("lm-smoke ok")

# ---- learned span picker ----

FEATS = ["lm_noctx", "lm_ctx", "alt_v3", "alt_ultra", "def_v3", "def_ultra", "on_screen", "in_vocab", "len_diff", "span_len",
         "alt_empty", "def_empty", "alt_adds_filler", "alt_drops_filler", "char_dist"]
GROUPS = {"LM": ["lm_noctx", "lm_ctx"], "agreement": ["alt_v3", "alt_ultra", "def_v3", "def_ultra"], "screen": ["lm_ctx", "on_screen", "in_vocab"]}

def feats(c, j, d, lm):
    s = c["spans"][j]
    (dw, _, dh), (aw, _, ah) = s["dist"][0], s["dist"][d]
    L = (lm.get(c["key"]) or {}).get("lp", {}).get("span", {})
    base, alt = L.get(sha(sub_text(c, j, 0))), L.get(sha(sub_text(c, j, d)))
    lmd = [max(-30.0, min(30.0, alt[t] - base[t])) if alt and base else 0.0 for t in ("nc", "ctx")]
    only_a, only_d = set(aw) - set(dw), set(dw) - set(aw)
    frac = lambda ws, pool: sum(w in pool for w in ws) / len(ws) if ws else 0.0
    fo = filler_only(dw, aw, s["prev"], s["next"])
    return lmd + [1 in ah, 2 in ah, 1 in dh, 2 in dh, frac(only_a, c["screen"]) - frac(only_d, c["screen"]),
                  frac(only_a, c["vocab"]) - frac(only_d, c["vocab"]), len(aw) - len(dw), max(len(aw), len(dw)), not aw, not dw,
                  fo and len(aw) > len(dw), fo and len(aw) < len(dw), 1 - difflib.SequenceMatcher(None, " ".join(dw), " ".join(aw)).ratio()]

def featurize(clips, lm):
    for c in clips: c["X"] = [[feats(c, j, d, lm) for d in range(1, len(s["dist"]))] for j, s in enumerate(c["spans"])]

def fit(X, y, l2=1.0):
    """Ridge logistic regression on standardised features (Newton steps)."""
    import numpy as np
    X, y = np.asarray(X, float), np.asarray(y, float)
    mu, sd = X.mean(0), X.std(0) + 1e-9
    Z, w = np.c_[(X - mu) / sd, np.ones(len(X))], np.zeros(X.shape[1] + 1)
    reg = l2 * np.r_[np.ones(X.shape[1]), 0]
    for _ in range(30):
        p = 1 / (1 + np.exp(-Z @ w))
        w -= np.linalg.solve((Z * (p * (1 - p))[:, None]).T @ Z + np.diag(reg) + 1e-9 * np.eye(len(w)), Z.T @ (p - y) + reg * w)
    return mu, sd, w

def rows(clips, cols, only_other):
    X, y = [], []
    for c in clips:
        for s, xs in zip(c["spans"], c["X"]):
            if s.get("label") is None or (only_other and s["cls"] != "other"): continue
            for d, x in enumerate(xs, 1):
                X.append([x[i] for i in cols]); y.append(s["label"] == d)
    return X, y

def probs(model, clips, cols):
    import numpy as np
    mu, sd, w = model
    return [[list(1 / (1 + np.exp(-(np.c_[(np.asarray([[x[i] for i in cols] for x in xs], float) - mu) / sd, np.ones(len(xs))] @ w)))) for xs in c["X"]] for c in clips]

def learned(train, test, cols, only_other=False, folds=0):
    """Per test clip, per span, P(alternative d is right). folds > 0: cross-validation grouped by clip (train is test)."""
    if not folds: return probs(fit(*rows(train, cols, only_other)), test, cols)
    order = list(range(len(train)))
    random.Random(0).shuffle(order)
    out = [None] * len(train)
    for f in range(folds):
        held = set(order[f::folds])
        model = fit(*rows([c for i, c in enumerate(train) if i not in held], cols, only_other))
        for i, p in zip(sorted(held), probs(model, [train[i] for i in sorted(held)], cols)): out[i] = p
    return out

def choose(clips, P, thr, only_other=False):
    out = []
    for c, ps in zip(clips, P):
        ch = []
        for s, p in zip(c["spans"], ps):
            d = 1 + max(range(len(p)), key=p.__getitem__)
            ch.append(s["dist"][d if p[d - 1] >= thr and not (only_other and s["cls"] != "other") else 0][1])
        out.append(ch)
    return out

# ---- fixed pickers ----

def always(c, k): return [s["cands"][k] for s in c["spans"]]

def lm_whole(c, lm, tag):
    L = (lm.get(c["key"]) or {}).get("lp", {}).get("whole")
    if not L: return always(c, 0)
    return always(c, max(range(len(MODELS)), key=lambda k: (L[sha(c["hyps"][k])][tag] if sha(c["hyps"][k]) in L else
                                                              next(L[sha(h)][tag] for h in c["hyps"] if A.words(h) == A.words(c["hyps"][k]) and sha(h) in L), -k)))

@lru_cache(maxsize=None)
def ed(a, b): return A.align(a, b)[0]

def oracle_clip(c, ref, ks=range(len(MODELS))): return always(c, min(ks, key=lambda k: ed(ref, out_words(c, always(c, k)))))

def oracle_span(c, ref):
    # ponytail: one greedy pass, span by span with the rest held; an upper bound on the true span oracle's errors
    ch = list(c["base"])
    for j, s in enumerate(c["spans"]):
        ch[j] = min((x[1] for x in s["dist"]), key=lambda t: ed(ref, out_words(c, ch[:j] + [t] + ch[j + 1:])))
    return ch

def restrict(c, choice): return [x if s["cls"] == "other" else b for s, x, b in zip(c["spans"], choice, c["base"])]

# ---- span combinations: a candidate per span, the sentence the LM scores highest ----
# A combination is an index into `dist` per span; all zeros is the default (v2).

def choice(c, ds): return [s["dist"][d][1] for s, d in zip(c["spans"], ds)]
def combo_text(c, ds): return assemble(c["segs"], choice(c, ds))
def whole_ds(c, k): return tuple(next(d for d, x in enumerate(s["dist"]) if k in x[2]) for s in c["spans"])  # recognizer k's words in every span

def combo_search(c, score):
    """{combination: log-probability} for those scored; score(combinations) -> log-probabilities, comparable across calls."""
    sizes, seen = [len(s["dist"]) for s in c["spans"]], {}
    def run(xs):
        new = [x for x in dict.fromkeys(xs) if x not in seen]
        if new: seen.update(zip(new, score(new)))
    if math.prod(sizes) <= COMBO_MAX: run(itertools.product(*map(range, sizes)))
    else:
        # ponytail: each recognizer's own spans, then one left-to-right pass from the default taking the best candidate
        # per span with the later spans as v2 has them. A beam if the pick trails the span oracle on these clips.
        run([whole_ds(c, k) for k in range(len(c["hyps"]))])
        cur = (0,) * len(sizes)
        for j, n in enumerate(sizes):
            alts = [cur[:j] + (d,) + cur[j + 1:] for d in range(n)]
            run(alts)
            cur = max(alts, key=seen.get)
    return seen

def combo_pick(scored, margin=0, only=None):
    """The best-scored combination (among `only`), or the default unless that beats it by more than `margin` (HypPick.choose)."""
    base = (0,) * len(next(iter(scored)))
    best = max(only or scored, key=scored.get)
    return best if scored[best] > scored[base] + margin else base

def whole_pick(c, L, margin=0):
    """As lm_whole with a margin; L: {sha(hypothesis): log-probability}."""
    lp = [next(L[sha(h)] for h in c["hyps"] if A.words(h) == A.words(x) and sha(h) in L) for x in c["hyps"]]
    best = max((k for k in range(len(lp)) if not k or A.words(c["hyps"][k])), key=lambda k: (lp[k], -k))  # no words: no candidate (HypPick.candidates)
    return always(c, best if lp[best] > lp[0] + margin else 0)

def oracle_combo(c, ref):
    sizes = [len(s["dist"]) for s in c["spans"]]
    if math.prod(sizes) > ORACLE_MAX: return oracle_span(c, ref)  # ponytail: greedy above this, an upper bound on the errors there
    return min((choice(c, ds) for ds in itertools.product(*map(range, sizes))), key=lambda ch: ed(ref, out_words(c, ch)))

def combo_score(c, lp):
    """One clip under one context: its distinct whole hypotheses, then combo_search's combinations. lp(texts) ->
    log-probabilities comparable across calls. Texts scored, seconds and calls are kept apart for the two."""
    out = {"lp": {}, "sec": {"whole": 0, "combo": 0}, "n": {"whole": 0, "combo": 0}, "calls": 0}
    def run(part, texts):
        t = time.time()
        out["lp"].update(zip(map(sha, texts), lp(texts)))
        out["sec"][part] += time.time() - t
        out["n"][part] += len(texts)
        return [out["lp"][sha(x)] for x in texts]
    run("whole", lm_jobs(c)[0])
    def score(dss):
        out["calls"] += 1
        return run("combo", [combo_text(c, ds) for ds in dss])
    combo_search(c, score)
    return out

def combo_scored(c, e):
    """combo_search replayed from a combo_score result; None when a text it needs is not there."""
    try: return combo_search(c, lambda dss: [e["lp"][sha(combo_text(c, ds))] for ds in dss])
    except KeyError: return None

def entry(c, cache, v):
    """A clip's combo_score result under context variant v, or under ctx where v does not apply to it; None if not scored."""
    e = (cache.get(c["key"]) or {}).get(v if v in variants(c) else "ctx") or {}
    return e if "lp" in e else None

def scored(c, cache, v):
    """{combination: log-probability} from the cache, without those that leave no words (the default stays); None if not scored."""
    s = (e := entry(c, cache, v)) and combo_scored(c, e)
    return s and {ds: lp for ds, lp in s.items() if not any(ds) or out_words(c, choice(c, ds))}

def combo_run(name, budget):
    path = A.cache_dir("picker") / f"lm-{name}-combo.json"  # its own file: lm_run's cache stays as it is
    done = A.load(path)
    todo = [(c, v, ctx) for cs in load_sets().values() for c in cs if c["spans"] for v, ctx in variants(c).items() if v not in done.get(c["key"], {})]
    if not todo: return print("done")
    score, start, errors = scorer(ADAPTER if name == "v7" else None), time.time(), Counter()
    for n, (c, v, ctx) in enumerate(todo):
        if time.time() - start > budget: break
        try: res = combo_score(c, lambda texts: [sum(x) for x in score(ctx, texts, tokens=True)])  # tokens: scored from the transcript's start
        except Exception as e:  # never the message
            errors[type(e).__name__] += 1
            res = {"error": type(e).__name__}
        done.setdefault(c["key"], {})[v] = res
        if n % 20 == 19: A.save(path, done)
    A.save(path, done)
    left = sum(v not in done.get(c["key"], {}) for c, v, _ in todo)
    print(f"lm-combo {name}: {len(todo) - left} scored, {left} left, errors {dict(errors)}, peak MLX {A.peak_gb():.1f} GB")
    print("done" if not left else "more left: rerun")

def span_report(sets, lms, cache, lm_name):
    """sets as report's; lms: {name: lm_run's cache}; cache: combo_run's for lm_name."""
    hist, old = next(iter(sets.values())), lms.get(lm_name, {})
    R = range(len(MODELS))
    print(f"span combinations and scorer context, LM {lm_name}. Pickers: whole = the best whole hypothesis (shipped scores: lm_run's cache, as the "
          "report command; the rest: lm-combo's); spans of one = the best of the recognizers' own spans on v2's anchors (v2's case and "
          "punctuation there); span combo = the best mix of spans. mN: v2 stays unless beaten by more than N nats. A candidate with no words is never picked, as in the app.")
    print(f"Contexts: ctx = the recorded prompt (history) or the case's screen (bench, kept whatever the length); earlier = ctx plus up to "
          f"{EARLIER_MAX} earlier dictations, {EARLIER_WORDS} words, same app and window title, within {GAP // 60} min; blank = no screen text "
          f"for hypotheses of at most {SHORT} words, as the app does. A clip a context does not apply to keeps its ctx pick.")
    for name, cs in sets.items():
        diff = [c for c in cs if c["spans"]]
        vs = ["ctx"] + [v for v in ("earlier", "blank") if any(v in variants(c) for c in diff)]
        sizes = [math.prod(len(s["dist"]) for s in c["spans"]) for c in diff]
        print(f"\n{name}: hypotheses differ on {len(diff)} of {len(cs)} clips; combinations per clip median {pct(sizes, .5)}, p90 {pct(sizes, .9)}, "
              f"over {COMBO_MAX} (searched) on {sum(x > COMBO_MAX for x in sizes)}, over {ORACLE_MAX} (greedy oracle) on {sum(x > ORACLE_MAX for x in sizes)}; "
              "scored of applicable: " + ", ".join(f"{v} {sum(v in variants(c) and entry(c, cache, v) is not None for c in diff)}/{sum(v in variants(c) for c in diff)}" for v in vs))
        pk = [(f"always {m}", [always(c, k) for c in cs]) for k, m in enumerate(MODELS)]
        pk += [("oracle: best of 3 per clip", [oracle_clip(c, c["ref"]) if c["ref"] else c["base"] for c in cs]),
               ("oracle: best span combination", [oracle_combo(c, c["ref"]) if c["ref"] else c["base"] for c in cs])]
        ship = [{k: x["ctx"] for k, x in L.items()} if (L := (old.get(c["key"]) or {}).get("lp", {}).get("whole")) else None for c in cs]
        pk += [(f"whole, shipped scores, m{m}", [whole_pick(c, L, m) if L else c["base"] for c, L in zip(cs, ship)]) for m in (0, 1)]
        notes = []
        for v in vs:
            E, S = [entry(c, cache, v) for c in cs], [scored(c, cache, v) for c in cs]
            for m in (0, 1):
                combo = [choice(c, combo_pick(s, m)) if s else c["base"] for c, s in zip(cs, S)]
                pk += [(f"whole, {v}, m{m}", [whole_pick(c, e["lp"], m) if e else c["base"] for c, e in zip(cs, E)]),
                       (f"spans of one, {v}, m{m}", [choice(c, combo_pick(s, m, [ds for k in R if (ds := whole_ds(c, k)) in s])) if s else c["base"] for c, s in zip(cs, S)]),
                       (f"span combo, {v}, m{m}", combo)]
                mixed = sum(out_words(c, ch) not in {out_words(c, always(c, k)) for k in R} for c, ch in zip(cs, combo))
                size = [len(out_words(c, ch)) - len(out_words(c, c["base"])) for c, ch in zip(cs, combo)]
                notes.append(f"span combo, {v}, m{m}: {mixed} picks are a mix no single recognizer gave; fewer words than v2 on {sum(x < 0 for x in size)} clips, more on {sum(x > 0 for x in size)}")
        (hist_table if cs is hist else bench_table)(name, cs, pk)
        print("\n".join(notes))
    print("\n== cost ==\nper clip that differs, from lm-combo's run: texts scored and seconds, each call prefilling the prompt up to the transcript "
          "(the app has that prefix stored); calls = scoring calls of the span combination (1 unless searched)")
    for name, cs in sets.items():
        for v in ("ctx", "earlier", "blank"):
            es = [e for c in cs if c["spans"] and v in variants(c) and (e := entry(c, cache, v))]
            for part in ("whole", "combo") if es else ():
                n, t = [e["n"][part] for e in es], [e["sec"][part] for e in es]
                print(f"{name}, {v}, {'span combo' if part == 'combo' else 'whole'}: {len(es)} clips; texts median {pct(n, .5)}, p90 {pct(n, .9)}, max {max(n)}; "
                      f"seconds median {pct(t, .5):.2f}, p90 {pct(t, .9):.2f}" + (f"; calls max {max(e['calls'] for e in es)}" if part == "combo" else ""))

# ---- tables ----

def boot(diff, rng):
    b = sorted(statistics.mean(rng.choices(diff, k=len(diff))) for _ in range(4000))
    return b[100], b[3899]

def bench_table(title, clips, pickers):
    print(f"\n{title}: {len(clips)} clips, {sum(len(c['ref']) for c in clips)} reference words. chg, b/w (clips better/worse) are vs always-v2; "
          "the last three columns are the mean per-clip WER difference in points vs always-v2, v3, ultra with a paired bootstrap 95% interval")
    print(f"{'picker':34} {'WER%':>6} {'cWER%':>6} {'recall':>6} {'terms':>7} {'exa':>3} {'chg':>3} {'b/w':>7} {'vs v2':>21} {'vs v3':>21} {'vs ultra':>21}")
    rng, base, bases = random.Random(0), None, []
    for label, choices in pickers:
        outs = [ch if isinstance(ch, tuple) else out_words(c, ch) for c, ch in zip(clips, choices)]
        per = [ed(c["ref"], o) / max(1, len(c["ref"])) for c, o in zip(clips, outs)]
        base = base or (per, outs)
        if len(bases) < len(MODELS): bases.append(per)
        rec = [A.term_recall(c["terms"], " ".join(o)) for c, o in zip(clips, outs) if c["terms"]]
        hit = sum(A.term_recall([t], " ".join(o)) == 1 for c, o in zip(clips, outs) for t in c["terms"])
        diff = [100 * (p - q) for p, q in zip(per, base[0])]
        vs = []
        for bp in bases:
            dd = [100 * (p - q) for p, q in zip(per, bp)]
            vs.append("%+6.2f [%+.2f, %+.2f]" % (statistics.mean(dd), *boot(dd, rng)))
        print(f"{label:34} {100 * statistics.mean(per):6.1f} {100 * sum(ed(c['ref'], o) for c, o in zip(clips, outs)) / sum(len(c['ref']) for c in clips):6.1f} "
              f"{100 * statistics.mean(rec):6.1f} {hit:3}/{sum(len(c['terms']) for c in clips):<3} {sum(o == c['ref'] for c, o in zip(clips, outs)):3} "
              f"{sum(o != b for o, b in zip(outs, base[1])):3} {sum(x < 0 for x in diff):3}/{sum(x > 0 for x in diff):<3} " + " ".join(f"{v:>21}" for v in vs))

def hist_table(title, clips, pickers, oracle_label="oracle: best of 3 per clip"):
    silver = [i for i, c in enumerate(clips) if c["ref"]]
    print(f"\n{title}: {len(clips)} clips, {len(silver)} with clip-level silver ({sum(len(clips[i]['ref']) for i in silver)} words), "
          f"{sum(c['trouble'] for c in clips)} trouble-flagged")
    print("errs = word errors vs silver; gap = share of the always-v2 to oracle gap; chg = clips changed vs v2 (all clips); to/away = of the changed, "
          "closer to / further from silver (silver clips) or from Whisper+Qwen (summed edits; trouble and rest, all clips with both)")
    print(f"{'picker':34} {'errs':>5} {'gap':>5} {'chg':>4} {'silver chg to/away':>19} {'trouble chg to/away':>20} {'rest chg to/away':>18}")
    outs = {label: [out_words(c, ch) for c, ch in zip(clips, choices)] for label, choices in pickers}
    errs = {label: sum(ed(clips[i]["ref"], o[i]) for i in silver) for label, o in outs.items()}
    v2, top = outs[pickers[0][0]], errs[oracle_label]
    proxy = lambda c, o: ed(c["w"], o) + ed(c["q"], o)
    for label, o in outs.items():
        def split(idx, dist):
            ch = [i for i in idx if o[i] != v2[i]]
            return f"{len(ch):4} {sum(dist(clips[i], o[i]) < dist(clips[i], v2[i]) for i in ch):4}/{sum(dist(clips[i], o[i]) > dist(clips[i], v2[i]) for i in ch):<4}"
        both = [i for i, c in enumerate(clips) if c["w"] is not None and c["q"] is not None]
        gap = 100 * (errs[pickers[0][0]] - errs[label]) / max(1, errs[pickers[0][0]] - top)
        print(f"{label:34} {errs[label]:5} {gap:4.0f}% {sum(a != b for a, b in zip(o, v2)):4} {split(silver, lambda c, x: ed(c['ref'], x)):>19} "
              f"{split([i for i in both if clips[i]['trouble']], proxy):>20} {split([i for i in both if not clips[i]['trouble']], proxy):>18}")
    return errs

def load_sets():
    return {"history": history_set(), "real-voice bench": bench_set("bench"), "synthetic-voice bench": bench_set("bench-synth"),
            "real-voice bench, boosted hypotheses": bench_set("bench", "boost"), "synthetic-voice bench, boosted hypotheses": bench_set("bench-synth", "boost")}

def pct(xs, q): return sorted(xs)[min(len(xs) - 1, int(q * len(xs)))] if xs else float("nan")

def report(sets, lms, lm_name, thresholds=(0.5, 0.6, 0.7, 0.8, 0.9), asr_times=True):
    """sets: {name: clips}, the first with silver labels (training); lms: {name: LM cache}."""
    hist, lm = next(iter(sets.values())), lms.get(lm_name, {})
    for cs in sets.values(): featurize(cs, lm)

    print("== data ==")
    for name, cs in sets.items():
        sp = [s for c in cs for s in c["spans"]]
        print(f"{name}: {len(cs)} clips, hypotheses differ on {sum(bool(c['spans']) for c in cs)} ({100 * sum(bool(c['spans']) for c in cs) / max(1, len(cs)):.0f}%), "
              f"{len(sp)} spans ({dict(Counter(s['cls'] for s in sp))}), three-way spans {sum(len(s['dist']) > 2 for s in sp)}, "
              f"LM-scored clips: " + ", ".join(f"{n} {sum('lp' in (L.get(c['key']) or {}) for c in cs if c['spans'])}" for n, L in lms.items()))
    sp = [s for c in hist for s in c["spans"]]
    lab = [s for s in sp if s.get("label") is not None]
    print(f"history span silver: {len(lab)}/{len(sp)} spans labeled; label is the default (v2) on {sum(s['label'] == 0 for s in lab)}, an alternative on {sum(s['label'] > 0 for s in lab)}")
    for cls in ("filler", "number", "other"):
        x = [s for s in lab if s["cls"] == cls]
        print(f"  {cls}: {len(x)} labeled of {sum(s['cls'] == cls for s in sp)}; an alternative on {sum(s['label'] > 0 for s in x)}; of the "
              f"{sum(len({len(k) for k, _, _ in s['dist']}) > 1 for s in x)} whose candidates differ in length the label is the shortest on "
              f"{sum(len(s['dist'][s['label']][0]) == min(len(k) for k, _, _ in s['dist']) < max(len(k) for k, _, _ in s['dist']) for s in x)}")
    by = Counter((tuple(s["dist"][s["label"]][2])) for s in lab)
    print("  label backed by (0 v2, 1 v3, 2 ultra):", {"".join(map(str, k)): v for k, v in sorted(by.items())})

    # learned picker: cross-validated on history, then fit on all of history for the bench sets
    allc = list(range(len(FEATS)))
    variants = {"all features": allc, **{f"no {g}": [i for i in allc if FEATS[i] not in fs] for g, fs in GROUPS.items()},
                "LM only": [i for i in allc if FEATS[i] in GROUPS["LM"]], "agreement only": [i for i in allc if FEATS[i] in GROUPS["agreement"]]}
    P = {(name, v, oo): learned(hist, cs, cols, oo, folds=5 if cs is hist else 0)
         for name, cs in sets.items() for v, cols in variants.items() for oo in (False, True) if v == "all features" or not oo}
    silver = [c for c in hist if c["ref"]]
    cv = {t: sum(ed(c["ref"], out_words(c, ch)) for c, ch in zip(hist, choose(hist, P[next(iter(sets)), "all features", False], t)) if c["ref"]) for t in thresholds}
    best = min(thresholds, key=lambda t: (cv[t], -t))
    print(f"\nlearned picker: LM features from {lm_name}; threshold picked on history cross-validation: {best} (silver errors by threshold: {cv})")

    for name, cs in sets.items():
        is_hist = cs is hist
        ref = lambda c: c["ref"]
        pk = [(f"always {m}", [always(c, k) for c in cs]) for k, m in enumerate(MODELS)]
        pk += [("oracle: best of v2,v3 per clip", [oracle_clip(c, ref(c), (0, 1)) if ref(c) else c["base"] for c in cs]),
               ("oracle: best of 3 per clip", [oracle_clip(c, ref(c)) if ref(c) else c["base"] for c in cs]),
               ("oracle: best per span (greedy)", [oracle_span(c, ref(c)) if ref(c) else c["base"] for c in cs]),
               ("vote (word majority, ties v2)", [[vote(s["cands"]) for s in c["spans"]] for c in cs])]
        pk += [(f"LM whole, {n}, {'screen' if tag == 'ctx' else 'no context'}", [lm_whole(c, L, tag) for c in cs]) for n, L in lms.items() for tag in ("nc", "ctx")]
        how = "5-fold CV" if is_hist else "fit on history"
        pk += [(f"learned thr {t}{' *' if t == best else ''}", choose(cs, P[name, "all features", False], t)) for t in thresholds]
        pk += [(f"learned, {v}, thr {best}", choose(cs, P[name, v, False], best)) for v in variants if v != "all features"]
        table = hist_table if is_hist else bench_table
        boosted = None if is_hist or "+" in cs[0]["key"] else A.load(A.cache_dir(cs[0]["key"].split(":")[0]) / f"parakeet-{MODELS[0]}-boost.json") if asr_times else None
        if boosted: pk.append((f"ref: {MODELS[0]} + CTC boost (app today)", [tuple(A.words(boosted[c["key"].split(":", 1)[1]]["hyp"])) for c in cs]))
        table(f"{name} (learned: {how})", cs, pk)
        ex = [(l, [restrict(c, ch) for c, ch in zip(cs, chs)]) for l, chs in pk if not l.startswith(("learned", "ref:"))]
        ex += [(f"learned (fit on other spans) thr {t}", choose(cs, P[name, "all features", True], t, True)) for t in thresholds]
        table(f"{name}, filler-only and number-format spans left as v2 has them", cs, ex)

    # what the learned picker switches, and its weights
    ch = choose(hist, P[next(iter(sets)), "all features", False], best)
    sw = Counter()
    for c, x in zip(hist, ch):
        for s, t in zip(c["spans"], x):
            if flat(t) != s["dist"][0][0]:
                sw[s["cls"] + (" (drops words)" if len(flat(t)) < len(s["dist"][0][0]) else " (adds words)" if len(flat(t)) > len(s["dist"][0][0]) else " (same length)")] += 1
    print(f"\nlearned picker (CV, thr {best}) switched {sum(sw.values())} history spans away from v2:", dict(sorted(sw.items())))
    X, y = rows(hist, allc, False)
    _, _, w = fit(X, y)
    print(f"fit on all history: {len(X)} rows from {len(lab)} labeled spans, {sum(y)} positive. Weights on standardised features (bias {w[-1]:+.2f}):")
    for i in sorted(allc, key=lambda i: -abs(w[i])): print(f"  {FEATS[i]:18} {w[i]:+.2f}")
    X, y = rows(hist, allc, True)
    _, _, w = fit(X, y)
    print(f"fit on other spans only: {len(X)} rows, {sum(y)} positive: " + ", ".join(f"{FEATS[i]} {w[i]:+.2f}" for i in sorted(allc, key=lambda i: -abs(w[i]))[:8]))

    print("\n== cost ==")
    for n, L in lms.items():
        for part, what in (("whole", "whole-hypothesis pick"), ("span", "span features (default + every substitution)")):
            for tag in ("nc", "ctx"):
                t = [v["sec"][f"{tag}-{part}"] for c in hist if (v := L.get(c["key"])) and v.get("sec") and v["sec"].get(f"{tag}-{part}") is not None]
                if t: print(f"LM {n}, {what}, {'screen' if tag == 'ctx' else 'no context'}: median {statistics.median(t):.2f}s, p90 {pct(t, 0.9):.2f}s over {len(t)} history clips that differ")
    for m in MODELS if asr_times else []:
        t = [v["sec"] for v in A.load(A.cache_dir("hist") / f"parakeet-{m}.json").values() if v.get("hyp") is not None]
        if t: print(f"parakeet {m} recognition on history audio: median {statistics.median(t):.2f}s, p90 {pct(t, 0.9):.2f}s")

# ---- end to end: history replayed from audio, pick off vs on (scripts/replay-audio.zsh) ----

def span_errors(ref, hyp):
    """(word errors of `hyp` against `ref`, those outside filler-only and number-format spans); both are word lists."""
    _, spans = segment([[(w, (w,)) for w in ref], [(w, (w,)) for w in hyp]])
    e = [(ed(*(flat(c) for c in s["cands"])), s["cls"]) for s in spans]
    return sum(x for x, _ in e), sum(x for x, c in e if c == "other")

def replay_rows(outs, refs, trouble):
    """outs: {config: {id: out row}}, the first the baseline; refs: {id: (whisper words, qwen words)}. Returns table
    rows of counts: per config and subset, final-text word errors against the silver reference (both recognizers
    agree) or summed disagreement with the two (they differ), with and without filler-only and number-format spans."""
    ids = [i for i in next(iter(outs.values())) if all(i in o for o in outs.values()) and i in refs and None not in refs[i]]
    final = {cfg: {i: tuple(A.words(o[i].get("output") or "")) for i in ids} for cfg, o in outs.items()}
    def errs(cfg, i):
        w, q = refs[i]
        return span_errors(w, final[cfg][i]) if w and w == q else tuple(map(sum, zip(span_errors(w, final[cfg][i]), span_errors(q, final[cfg][i]))))
    base, rows = next(iter(outs)), []
    for cfg in outs:
        for silver in (True, False):
            for flagged in (True, False):
                sub = [i for i in ids if (bool(refs[i][0]) and refs[i][0] == refs[i][1]) == silver and (i in trouble) == flagged]
                e, b = [errs(cfg, i) for i in sub], [errs(base, i) for i in sub]
                ch = [n for n, i in enumerate(sub) if final[cfg][i] != final[base][i]]
                rows.append((cfg, "silver" if silver else "no silver", "trouble" if flagged else "rest", len(sub),
                             sum(len(refs[i][0]) for i in sub), sum(x for x, _ in e), sum(x for _, x in e), len(ch),
                             sum(e[n][0] < b[n][0] for n in ch), sum(e[n][0] > b[n][0] for n in ch),
                             sum(e[n][1] < b[n][1] for n in ch), sum(e[n][1] > b[n][1] for n in ch)))
    return rows

def replay_load():
    """({config: {id: out row}}, {id: (whisper words, qwen words)}, trouble-flagged ids), ids lowercased."""
    d = A.CACHE / "replay-audio"
    outs = {}
    for cfg in ["off"] + sorted(f.stem[4:] for f in d.glob("out-*.jsonl") if f.stem != "out-off"):
        outs[cfg] = {r["id"]: r for r in (json.loads(l) for l in (d / f"out-{cfg}.jsonl").read_text().splitlines() if l.strip())}
    W, Q = (A.load(A.cache_dir("hist") / f"{n}.json") for n in ("whisper-large-v3", "qwen3-asr-1.7b"))
    hyp = lambda X, i: tuple(A.words(X[i]["hyp"])) if (X.get(i) or {}).get("hyp") is not None else None
    refs = {i.lower(): (hyp(W, i), hyp(Q, i)) for i in set(W) | set(Q)}
    trouble = set()
    for line in (A.HIST / "history.jsonl").read_text().splitlines():
        try: r = json.loads(line)
        except ValueError: continue
        if isinstance(r, dict) and r.get("type") in TROUBLE: trouble.add(str(r.get("id")).lower())
    return {cfg: {i.lower(): r for i, r in o.items()} for cfg, o in outs.items()}, refs, trouble

def replay_report():
    outs, refs, trouble = replay_load()
    print("history replayed from audio, pick off vs on. errs: final-text word errors against the silver reference (Whisper large-v3 and Qwen3-ASR agree), "
          "or on the no-silver clips the summed word disagreement with the two; -fn: the same outside filler-only and number-format spans; "
          "chg: clips whose final words differ from pick off; b/w: of those, fewer / more errs than pick off")
    print(f"{'config':14} {'set':9} {'flag':7} {'clips':>5} {'ref words':>9} {'errs':>6} {'errs-fn':>7} {'chg':>4} {'b/w':>7} {'b/w -fn':>7}")
    for cfg, s, f, n, words, e, efn, ch, b, w, bfn, wfn in replay_rows(outs, refs, trouble):
        print(f"{cfg:14} {s:9} {f:7} {n:5} {words:9} {e:6} {efn:7} {ch:4} {b:3}/{w:<3} {bfn:3}/{wfn:<3}")
    print(f"\n{'config':14} {'n':>5} {'raw':>4} {'timeout':>7} {'empty':>5} {'p50 s':>6} {'p90 s':>6} {'asr p50':>7} {'asr p90':>7} {'pick p50 ms':>11} {'pick p90 ms':>11} {'differ':>6} {'changed':>7}")
    for cfg, o in outs.items():
        r = list(o.values())
        raw = [x for x in r if "(raw)" in x.get("label", "")]
        sec, asr = [x["seconds"] for x in r], [x["asrSeconds"] for x in r if x.get("asrSeconds") is not None]
        pk = [1000 * x["pickSeconds"] for x in r if (x.get("distinct") or 0) > 1]
        f = lambda xs, q, fmt: format(pct(xs, q), fmt) if xs else "-"
        print(f"{cfg:14} {len(r):5} {sum(x.get('reply') is not None for x in raw):4} {sum(x.get('reply') is None for x in raw):7} "
              f"{sum(not (x.get('output') or '').strip() for x in r):5} {f(sec, .5, '.2f'):>6} {f(sec, .9, '.2f'):>6} {f(asr, .5, '.2f'):>7} {f(asr, .9, '.2f'):>7} "
              f"{f(pk, .5, '.0f'):>11} {f(pk, .9, '.0f'):>11} {sum((x.get('distinct') or 0) > 1 for x in r):6} {sum(bool(x.get('pickChanged')) for x in r):7}")
    for cfg, on in list(outs.items())[1:]:
        print(f"pick {cfg}, changed picks by recognizer:", dict(Counter(x["picked"] for x in on.values() if x.get("pickChanged"))))
    print("raw: a guard rejected the reply; timeout: no reply; pick ms over the dictations it scored (candidates differ)")

# ---- cleanup's word changes on the replay: classes, fixes and breaks, a term-swap guard ----

CLASSES = ["term swap", "other sub", "del content", "del function", "insertion", "filler", "cue", "number", "format"]

def skeleton(s):
    out = ""
    for n, c in enumerate(s):
        if n == 0 or (c not in "aeiouyhw" and out[-1:] != c): out += c
    return out

def similarity(a, b):
    """SpelledLetters.similarity (applyBoosts' and echoesContext's score) on squashed strings: the better of
    1 - edit distance / longer length on the strings and on their consonant skeletons."""
    sim = lambda x, y: 1 - ed(x, y) / max(len(x), len(y)) if x or y else 0
    return max(sim(a, b), sim(skeleton(a), skeleton(b)))

def cleanup_changes(row):
    """(words into cleanup, final words, [(class, i1, i2, new words)]) for a replay out row: the prompt's transcript
    (after the prepass) against the output (after repairs and rejects). word_changes.py's filler, cue, number and
    format buckets keep their names; the rest go by edit: a substitution that brings in a screen or vocabulary term
    (word_changes.term_set) the heard words lack is a term swap. No cleanup call: no changes."""
    new = A.words(row.get("output") or "")
    if not row.get("user"): return new, new, []
    t, screen, vocab = wc.parse(row)
    old, terms = A.words(t), wc.term_set(screen, vocab)
    formatted = bool(re.search(r"[@/_]|\w\.\w|^\s*([-*]|\d+\.) ", row.get("output") or "", re.M))  # as wc.classify
    ops = [o for o in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes() if o[0] != "equal"]
    out = []
    for (op, i1, i2, j1, j2), b in zip(ops, wc.changes(old, new, terms, formatted), strict=True):
        a, n = old[i1:i2], new[j1:j2]
        if b in ("filler", "cue", "number", "format"): c = b
        elif op == "insert": c = "insertion"
        elif op == "delete": c = "del function" if all(w in wc.FUNCTION for w in a) else "del content"
        else: c = "term swap" if any(w in terms and w not in a for w in n) or "".join(n) in terms else "other sub"
        out.append((c, i1, i2, n))
    return old, new, out

def apply_changes(old, chs, keep):
    out, pos = [], 0
    for n, (_, i1, i2, new) in enumerate(chs):
        out += old[pos:i1] + (new if keep(n) else old[i1:i2])
        pos = i2
    return out + old[pos:]

def cleanup_rows(outs, refs, trouble, thresholds=(0.5, 0.6, 0.7, 0.8, 0.9, 1.01)):
    """Counters of counts: by (config, set, flag, class); totals by (config, set, flag); the guard by (config, set,
    flag, threshold); and every replayed dictation by (config, flag). A change's effect is leave-one-out: errs of the
    final words minus errs with that one change undone (> 0: it broke words, < 0: it fixed words). errs as
    replay_rows: word errors against the silver reference, or summed disagreement with the two recognizers. The
    guard undoes each term swap whose heard span is less than `threshold` similar to what replaced it.
    ponytail: the whole heard span against the whole replacement; score the best sub-run if spans come out too wide."""
    by, tot, guard, every = (defaultdict(Counter) for _ in range(4))
    for cfg, o in outs.items():
        for i, row in o.items():
            old, new, chs = cleanup_changes(row)
            flag = "trouble" if i in trouble else "rest"
            swaps = [n for n, c in enumerate(chs) if c[0] == "term swap"]
            sims = {n: similarity("".join(old[chs[n][1]:chs[n][2]]), "".join(chs[n][3])) for n in swaps}
            e = every[cfg, flag]
            e.update(n=1, called=bool(row.get("user")), changed=bool(chs), swapped=bool(swaps), swaps=len(swaps),
                     one=sum(chs[n][2] - chs[n][1] == 1 == len(chs[n][3]) for n in swaps))
            for t in thresholds: e[t] += sum(s < t for s in sims.values())
            w, q = refs.get(i) or (None, None)
            if w is None or q is None: continue
            silver = bool(w) and w == q
            errs = lambda x: ed(w, tuple(x)) if silver else ed(w, tuple(x)) + ed(q, tuple(x))
            key, ef = (cfg, "silver" if silver else "no silver", flag), errs(new)
            d = [ef - errs(apply_changes(old, chs, lambda m: m != n)) for n in range(len(chs))]
            tot[key].update(clips=1, ref=len(w), into=errs(old), final=ef, added=sum(max(x, 0) for x in d), removed=sum(max(-x, 0) for x in d))
            seen = set()
            for (c, *_), x in zip(chs, d):
                by[key + (c,)].update(changes=1, clips=c not in seen, fix=x < 0, brk=x > 0, same=x == 0, added=max(x, 0), removed=max(-x, 0))
                seen.add(c)
            for t in thresholds:
                rev = [n for n in swaps if sims[n] < t]
                guard[key + (t,)].update(swaps=len(swaps), reverted=len(rev), undone=sum(d[n] > 0 for n in rev), lost=sum(d[n] < 0 for n in rev),
                                         removed=sum(max(d[n], 0) for n in rev), fixes=sum(max(-d[n], 0) for n in rev),
                                         net=errs(apply_changes(old, chs, lambda m: m not in rev)) - ef)
    return by, tot, guard, every

def cleanup_report():
    outs, refs, trouble = replay_load()
    by, tot, guard, every = cleanup_rows(outs, refs, trouble)
    sets = [(s, f) for s in ("silver", "no silver") for f in ("trouble", "rest")]
    print("cleanup on the audio replay, pick off and on: the transcript in the prompt against the final text. errs: word errors against the silver "
          "reference (Whisper large-v3 and Qwen3-ASR agree), or on no-silver clips the summed word disagreement with the two. A change's effect "
          "is errs with it minus errs with only it undone. added/removed: errs the changes added / removed, each on its own.")
    print(f"\n{'config':6} {'set':9} {'flag':7} {'clips':>5} {'ref words':>9} {'errs in':>7} {'errs out':>8} {'added':>5} {'removed':>7}")
    for cfg in outs:
        for s, f in sets:
            t = tot[cfg, s, f]
            print(f"{cfg:6} {s:9} {f:7} {t['clips']:5} {t['ref']:9} {t['into']:7} {t['final']:8} {t['added']:5} {t['removed']:7}")
    print(f"\n{'config':6} {'set':9} {'flag':7} {'class':12} {'changes':>7} {'clips':>5} {'fix':>4} {'break':>5} {'neutral':>7} {'added':>5} {'removed':>7}")
    for cfg in outs:
        for s, f in sets:
            for c in CLASSES:
                t = by[cfg, s, f, c]
                print(f"{cfg:6} {s:9} {f:7} {c:12} {t['changes']:7} {t['clips']:5} {t['fix']:4} {t['brk']:5} {t['same']:7} {t['added']:5} {t['removed']:7}")
    print("\nguard: undo a term swap whose heard span is under the threshold in similarity to what replaced it (1.01: every swap). "
          "undone/lost: reverted swaps that had broken / fixed words; removed/fixes: the errs those had added / removed; net: errs after the guard minus before")
    print(f"{'config':6} {'set':9} {'flag':7} {'thr':>4} {'swaps':>5} {'reverted':>8} {'undone':>6} {'lost':>4} {'removed':>7} {'fixes':>5} {'net':>4}")
    for cfg in outs:
        for s, f in sets:
            for th in sorted({k[3] for k in guard}):
                t = guard[cfg, s, f, th]
                print(f"{cfg:6} {s:9} {f:7} {th:4.2f} {t['swaps']:5} {t['reverted']:8} {t['undone']:6} {t['lost']:4} {t['removed']:7} {t['fixes']:5} {t['net']:+4}")
    ths = sorted({k for e in every.values() for k in e if isinstance(k, float)})
    print("\nevery replayed dictation, no reference needed. 1:1: swaps of one word for one word; <thr: swaps the guard would undo")
    print(f"{'config':6} {'flag':7} {'n':>4} {'cleanup ran':>11} {'words changed':>13} {'>=1 term swap':>13} {'swaps':>5} {'1:1':>4} " + " ".join(f"{'<%.2f' % t:>5}" for t in ths))
    for (cfg, f), e in sorted(every.items()):
        print(f"{cfg:6} {f:7} {e['n']:4} {e['called']:11} {e['changed']:13} {e['swapped']:6} ({100 * e['swapped'] / e['n']:3.0f}%) {e['swaps']:5} {e['one']:4} " + " ".join(f"{e[t]:5}" for t in ths))

# ---- selftest ----

def selftest():
    A.selftest()
    T = lambda s: toks(s)
    assert [k for _, k in T("Hi — to-do, O'Brien.")] == [("hi",), ("to", "do"), ("o'brien",)] and T("Hi — x")[0][0] == "Hi —"
    segs, spans = segment([T("the cat sat on a mat"), T("the cat sat on the mat"), T("the cat um sat on the mat")])
    assert len(spans) == 2 and [len(s["dist"]) for s in spans] == [2, 2]
    assert spans[0]["dist"][0][2] == [0, 1] and spans[0]["cls"] == "filler" and spans[1]["cls"] == "other"
    assert assemble(segs, [s["cands"][2] for s in spans]) == "the cat um sat on the mat"
    assert assemble(segs, [vote(s["cands"]) for s in spans]) == "the cat sat on the mat"
    assert flat(vote([T("a b c"), T("a x c d"), T("a x c d")])) == ("a", "x", "c", "d") and flat(vote([T("a b c"), T("a c"), T("a c")])) == ("a", "c")
    assert flat(vote([T("a b c"), T("a x c"), T("a y c")])) == ("a", "b", "c")
    assert filler_only(["a"], ["a", "um"], "", "") and filler_only(["a"], ["a", "a"], "", "") and filler_only([], ["you", "know"], "x", "y")
    assert filler_only([], ["the"], "the", "") and not filler_only(["a"], ["a", "dog"], "", "") and not filler_only(["a"], ["b"], "", "")
    c = clip("t", ["we met at three today", "we met at 3 today", "we met at tree today"], None, "", "")
    assert c["spans"][0]["cls"] == "number" and len(c["spans"][0]["dist"]) == 3
    assert silver_label(c, "we met at 3 today".split()) == [1] and silver_label(c, "we met at four today".split()) == [None]
    assert silver_label(c, "we met up at 3 today".split()) == [1] and silver_label(c, "we met 3 today".split()) == [None]
    assert sub_text(c, 0, 2) == "we met at tree today" and oracle_span(c, ("we", "met", "at", "tree", "today")) == [c["spans"][0]["dist"][2][1]]
    assert system_prompt().startswith("You clean up dictated speech.") and "\\" not in system_prompt()
    assert span_errors("we met at three today".split(), "we met at 3 today".split()) == (1, 0)
    assert span_errors("the cat um sat on a mat".split(), "the cat sat on the mat".split()) == (2, 1)
    W = lambda s: tuple(s.split())
    refs = {"a": (W("ask mara now"), W("ask mara now")), "b": (W("call the bank"), W("call a bank")), "c": (W("x"), None)}
    outs = {"off": {i: {"output": o} for i, o in (("a", "Ask Marah now."), ("b", "Call the bank."), ("c", "x"))},
            "on": {i: {"output": o} for i, o in (("a", "Ask Mara now."), ("b", "Call bank."), ("c", "x"))}}
    rr = {(r[0], r[1], r[2]): r[3:] for r in replay_rows(outs, refs, {"b"})}
    assert rr["off", "silver", "rest"] == (1, 3, 1, 1, 0, 0, 0, 0, 0) and rr["on", "silver", "rest"] == (1, 3, 0, 0, 1, 1, 0, 1, 0)
    assert rr["off", "no silver", "trouble"][:4] == (1, 3, 1, 1) and rr["on", "no silver", "trouble"] == (1, 3, 2, 2, 1, 0, 1, 0, 1)
    assert skeleton("todoist") == "tdst" and similarity("mark", "marcus") == 0.5 and 0.75 < similarity("corevanta", "korvanta") < 0.9
    U = lambda screen, t: f'<screen app="Notes" window="Plan">\n{screen}\n</screen>\n<transcript>{t}</transcript>'
    co = {"x": {"a": {"user": U("Korvanta roadmap", "um ask core vanta about the the plan"), "output": "Ask Korvanta about the plan."},
                "b": {"user": U("Marcus Webb", "send it to mark today"), "output": "Send it to Marcus today."},
                "c": {"user": U("", "we will ship it on friday"), "output": "We ship this on Friday now."},
                "d": {"output": "Left as heard."}, "e": {"user": U("Marcus Webb", "tell mark"), "output": "Tell Marcus."}}}
    assert [c for c, *_ in cleanup_changes(co["x"]["a"])[2]] == ["filler", "term swap", "filler"]
    assert [c for c, *_ in cleanup_changes(co["x"]["c"])[2]] == ["del function", "other sub", "insertion"] and cleanup_changes(co["x"]["d"])[2] == []
    crefs = {"a": (W("ask korvanta about the plan"),) * 2, "b": (W("send it to mark today"),) * 2, "c": (W("we will ship it on friday"),) * 2,
             "e": (W("tell mark"), W("tell marc"))}
    by, tot, guard, every = cleanup_rows(co, crefs, {"b"})
    assert dict(tot["x", "silver", "rest"]) == dict(clips=2, ref=11, into=4, final=3, added=3, removed=4)
    nz = lambda c: {k: v for k, v in c.items() if v}
    assert nz(by["x", "silver", "rest", "term swap"]) == dict(changes=1, clips=1, fix=1, removed=2)
    assert nz(by["x", "silver", "trouble", "term swap"]) == dict(changes=1, clips=1, brk=1, added=1)
    assert by["x", "silver", "rest", "filler"]["changes"] == 2 and by["x", "silver", "rest", "filler"]["clips"] == 1
    assert nz(by["x", "no silver", "rest", "term swap"]) == dict(changes=1, clips=1, brk=1, added=1)  # 2 against the two, 1 undone
    g = lambda s, f, t: nz(guard["x", s, f, t])
    assert g("silver", "trouble", 0.5) == dict(swaps=1) and g("silver", "trouble", 0.6) == dict(swaps=1, reverted=1, undone=1, removed=1, net=-1)
    assert g("silver", "rest", 0.7) == dict(swaps=1) and g("silver", "rest", 0.9) == dict(swaps=1, reverted=1, lost=1, fixes=2, net=2)
    assert nz(every["x", "rest"]) == {"n": 4, "called": 3, "changed": 3, "swapped": 2, "swaps": 2, "one": 1, 0.6: 1, 0.7: 1, 0.8: 1, 0.9: 2, 1.01: 2}

    # end to end on synthetic clips: each hypothesis garbles some words; a fake LM prefers the true word, noisily
    rng = random.Random(1)
    pool = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo".split()
    def synth(n, tag, silver):
        clips, lm = [], {}
        for i in range(n):
            truth = [rng.choice(pool) for _ in range(12)]
            hyps = [" ".join(w if rng.random() > p else w + "x" for w in truth) for p in (0.12, 0.08, 0.10)]
            c = clip(f"{tag}{i}", hyps, None, " ".join(truth[:3]), "", ref=tuple(truth), terms=truth[:1], trouble=i % 5 == 0, w=tuple(truth), q=tuple(truth))
            if silver:
                for s, a in zip(c["spans"], silver_label(c, truth)): s["label"] = a
            if c["spans"]:
                whole, subs = lm_jobs(c)
                fake = lambda x: {t: -4.0 * sum(w.endswith("x") for w in x.split()) + rng.gauss(0, 2) for t in ("nc", "ctx")}
                lm[c["key"]] = {"lp": {"whole": {sha(x): fake(x) for x in whole}, "span": {sha(x): fake(x) for x in subs}}, "sec": {"nc-whole": 0.1, "ctx-whole": 0.2, "nc-span": 0.1, "ctx-span": 0.2}}
            clips.append(c)
        return clips, lm
    (h, l1), (b, l2) = synth(300, "h", True), synth(60, "b", False)
    lm = {**l1, **l2}
    featurize(h, lm); featurize(b, lm)
    err = lambda cs, chs: sum(ed(c["ref"], out_words(c, ch)) for c, ch in zip(cs, chs))
    e2 = err(h, [always(c, 0) for c in h])
    assert err(h, [always(c, 1) for c in h]) == sum(ed(c["ref"], tuple(A.words(c["hyps"][1]))) for c in h)
    ev, eo, es = err(h, [[vote(s["cands"]) for s in c["spans"]] for c in h]), err(h, [oracle_clip(c, c["ref"]) for c in h]), err(h, [oracle_span(c, c["ref"]) for c in h])
    el = err(h, choose(h, learned(h, h, list(range(len(FEATS))), folds=5), 0.5))
    eb = err(b, choose(b, learned(h, b, list(range(len(FEATS)))), 0.5))
    elm = err(h, [lm_whole(c, lm, "nc") for c in h])
    assert es <= min(eo, ev) and max(eo, ev, el, elm) < e2 and eb < err(b, [always(c, 0) for c in b]), (e2, ev, eo, es, el, elm, eb)
    assert err(h, choose(h, learned(h, h, [0], folds=5), 1.1)) == e2  # a threshold nothing reaches leaves v2
    print(f"synthetic: v2 {e2}, vote {ev}, LM whole {elm}, learned CV {el}, oracle clip {eo}, oracle span {es}")
    import contextlib, io
    with contextlib.redirect_stdout(io.StringIO()) as out: report({"history": h, "bench": b}, {"base": lm}, "base", asr_times=False)
    assert "learned thr" in out.getvalue() and "== cost ==" in out.getvalue()

    # span combinations: the product when small, else the search; the margin; the exact span oracle
    truth = "we met at three by a lake".split()
    fake = lambda c, good: lambda dss: [-4.0 * ed(tuple(good), tuple(A.words(combo_text(c, ds)))) for ds in dss]
    c = clip("m", ["we met at tree by the lake", "we met at three by the lake", "we met at tree by a lake"], None, "", "")
    assert [whole_ds(c, k) for k in range(3)] == [(0, 0), (1, 0), (0, 1)] and combo_text(c, (1, 1)) == " ".join(truth)
    sc = combo_search(c, fake(c, truth))
    assert len(sc) == 4 and combo_pick(sc) == combo_pick(sc, 1) == (1, 1) and combo_pick(sc, 8) == (0, 0)
    assert combo_pick(sc, 1, [whole_ds(c, k) for k in range(3)]) == (1, 0)  # a tie among the whole hypotheses: the first
    assert ed(tuple(truth), out_words(c, oracle_clip(c, tuple(truth)))) == 1 and out_words(c, oracle_combo(c, tuple(truth))) == tuple(truth)
    assert oracle_combo(c, ("no", "such", "words")) == c["base"]  # nothing helps: the default
    wide = pool[:12]
    g = lambda ok: " ".join(w if i % 2 == 0 or i in ok else w + "x" for i, w in enumerate(wide))
    c = clip("w", [g(()), g((1, 5, 9)), g((3, 7, 11))], None, "", "")
    calls = []
    sc = combo_search(c, lambda dss: calls.append(len(dss)) or fake(c, wide)(dss))
    assert len(c["spans"]) == 6 and len(sc) == sum(calls) == 9 and combo_pick(sc, 1) == (1,) * 6, (len(sc), calls)
    res = combo_score(c, lambda texts: [-4.0 * sum(w.endswith("x") for w in x.split()) for x in texts])
    assert res["n"] == {"whole": 3, "combo": 9} and res["calls"] == len(calls) and combo_pick(combo_scored(c, res)) == (1,) * 6
    assert whole_pick(c, res["lp"], 0) == always(c, 1) and whole_pick(c, res["lp"], 12) == always(c, 0)  # v3 and ultra tie: the first
    assert combo_scored(c, {"lp": {}}) is None  # nothing cached
    c = clip("e", ["okay", "", "okay then"], None, "", "")  # an LM that likes short: no words is no candidate (HypPick.candidates)
    res = combo_score(c, lambda texts: [-float(len(x.split())) for x in texts])
    assert combo_pick(combo_scored(c, res)) == (1,) and combo_pick(scored(c, {"e": {"ctx": res}}, "ctx")) == (0,) and whole_pick(c, res["lp"]) == always(c, 0)

    # earlier dictations in the same window, and the contexts a clip is scored under
    past = [(0, "Notes", "Plan", "first note"), (600, "Notes", "Plan", "second note"), (700, "Notes", "Other", "elsewhere"),
            (800, "Mail", "Plan", "other app"), (1000, "Notes", "Plan", "this one")]
    assert earlier(past, 1000, "Notes", "Plan") == "first note second note" and earlier(past, 600 + GAP + 1, "Notes", "Plan") == "this one"
    assert earlier(past, 2000, "Notes", "Plan") == "second note this one" and earlier(past, 1000, "Notes", "") == ""
    many = [(i, "Notes", "Plan", f"note {i} " + "word " * 30) for i in range(5)]
    assert earlier(many, 9, "Notes", "Plan").split()[-32:-30] == ["note", "4"] and len(earlier(many, 9, "Notes", "Plan").split()) == EARLIER_WORDS
    assert "note 1" not in earlier([(i, "Notes", "Plan", f"note {i}") for i in range(5)], 9, "Notes", "Plan")
    screen = '<screen app="Notes" window="Plan &gt; Q3">\nPacking list\nfor Lisbon\n</screen>\n<vocabulary>Priya</vocabulary>\n'
    c = clip("v", ["ask priya now", "ask prea now", "ask priya now"], screen, "", "")
    assert variants(c) == {"ctx": screen, "blank": '<screen app="Notes" window="Plan &gt; Q3">\n\n</screen>\n<vocabulary>Priya</vocabulary>\n'}
    c = clip("v", ["please ask priya about the trip now", "please ask prea about the trip now", "x"], screen, "", "", earlier="Booked <the> flights.")
    assert variants(c) == {"ctx": screen, "earlier": screen + "<earlier>Booked &lt;the&gt; flights.</earlier>\n"}
    assert variants(clip("v", ["a b", "a c", "a b"], None, "", "")) == {"ctx": EMPTY_CTX}

    # the span report end to end: a noise-free fake LM reaches the span oracle; without scores every pick stays v2
    cache = {}
    for c in h + b:
        if c["spans"]: cache[c["key"]] = {v: combo_score(c, lambda texts: [-4.0 * sum(w.endswith("x") for w in x.split()) for x in texts]) for v in variants(c)}
    picks = lambda cs, L, m: [choice(c, combo_pick(sc, m)) if (sc := scored(c, L, "ctx")) else c["base"] for c in cs]
    assert err(h, picks(h, cache, 1)) == err(h, [oracle_combo(c, c["ref"]) for c in h]) <= es and err(h, picks(h, {}, 0)) == e2
    with contextlib.redirect_stdout(io.StringIO()) as out: span_report({"history": h, "bench": b}, {"base": lm}, cache, "base")
    assert "span combo, ctx, m1" in out.getvalue() and "oracle: best span combination" in out.getvalue() and "== cost ==" in out.getvalue()
    print("selftest ok")

def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd")
    p.add_argument("name", nargs="?", default="base")
    p.add_argument("--budget", type=float, default=480)
    p.add_argument("--lm", default="base")
    a = p.parse_args()
    if a.cmd == "selftest": return selftest()
    if a.cmd == "lm-smoke": return lm_smoke(a.name)
    try:
        if a.cmd == "prep": prep()
        elif a.cmd == "prep-synth": prep_synth()
        elif a.cmd == "lm": lm_run(a.name, a.budget)
        elif a.cmd == "lm-combo": combo_run(a.name, a.budget)
        elif a.cmd == "span-report":
            span_report(load_sets(), {a.lm: A.load(A.cache_dir("picker") / f"lm-{a.lm}.json")}, A.load(A.cache_dir("picker") / f"lm-{a.lm}-combo.json"), a.lm)
        elif a.cmd == "replay-report": replay_report()
        elif a.cmd == "cleanup-report": cleanup_report()
        elif a.cmd == "report":
            lms = {n: A.load(A.cache_dir("picker") / f"lm-{n}.json") for n in ("base", "v7")}
            report(load_sets(), {n: L for n, L in lms.items() if L}, a.lm)
        else: p.error("unknown command")
    except Exception as e:  # never the message: it may quote a transcript
        sys.exit(f"error: {type(e).__name__} at lines {[f.lineno for f in traceback.extract_tb(e.__traceback__)]}")

if __name__ == "__main__":
    main()
