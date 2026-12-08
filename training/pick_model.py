#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["numpy", "scikit-learn", "num2words"]
# ///
"""#164: can a small trained model pick the hypothesis better than the LM argmax? Offline experiment.

One row per clip and distinct non-v2 hypothesis; the target is the word errors it saves over v2 against the silver
reference; a clip takes its best-scored candidate if the score clears a threshold, else v2. Cross-validation is
grouped by clip, the threshold is tuned inside each training fold, and the real-voice bench is never trained on.

Recognizer confidences (the caches' conf, toks, ctc and dur, from PoptalkBench --confidences; rebuild the caches with
asr_compare.py swift-hist / swift-bench and hyp_picker.py prep-synth): the cf_*, rate_* and ctc_d features, the two
fixed rules that use them, and the calibration table.

PRIVACY: as hyp_picker.py. Prints counts, rates, scores and feature names only. Per-token LM scores are cached under
the history folder (asr-cache/picker/tok-*.json) keyed by a hash of the text; features and models stay in memory.

  pick_model.py selftest          invented data only
  pick_model.py lm base|v7 [--budget 480]   training/.venv/bin/python (mlx-lm); resumable, rerun until "done"
  pick_model.py report [--lm base] [--seeds 10] [--old] [--labels]   --old: the models from before the confidence features;
      --labels: pick_label.py's hand labels (not skips) replace the history clips' silver references
  pick_model.py report --forward ISO-TIME [--lm base] [--seeds 10]   #166: train on the hand labels made up to then, score
      those made after (and the dictations recorded after, when 30+); silver dropped, errors normalised as voices
  pick_model.py boost              #165: words the vocabulary boost fixed and broke on the clips it changed, against the
      hand labels and the silver reference, by term source; for the stored history and the current code (the last
      scripts/replay-audio.zsh run). Seconds; label more with pick_label.py --boost-changed
  pick_model.py voices [--lm base]   #166: more recognizers in the shipped pick, on the hand-labelled history clips (silver
      dropped) and the real-voice bench (boosted); the new ones are PICK_RECS's beyond v2,v3,ultra,apple

$PICK_RECS (comma separated, default v2,v3,ultra,apple): the recognizers loaded, as PoptalkBench ids; each needs its
asr-cache files (asr_compare.py swift-hist / swift-bench). lm scores the texts of a recognizer added later.
"""
import argparse, difflib, os, random, re, statistics, sys, time, traceback, warnings
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import asr_compare as A
import hyp_picker as H
import pick_label as P

RECS = os.environ.get("PICK_RECS", "v2,v3,ultra,apple").split(",")  # RECS[0] is the default; RECS[:3] the synthetic bench's
BASE = ["is_v3", "is_ultra", "is_apple", "support", "v2_support", "lm_d", "lm_nc_d", "lm_mean_d", "lm_min_d", "lm_best", "lm_gap",
         "ed_v2", "ed_v2_rel", "centr_d", "sup_c", "sup_v", "len_d", "n_words", "num_d", "screen_d", "vocab_d",
         "n_other", "n_filler", "n_number", "char_dist"]
# Recognizer confidence. cf: the recognizer's own for the clip; mean, min, low: over word confidences (a word's is its
# least confident token's; low: under LOW); diff: over the words where the candidate and v2 differ; _v2: v2's own
# hypothesis; _d: the candidate's minus v2's. rate: words a second. ctc_d: the CTC log-likelihood gained over v2's.
CF = ["cf", "cf_v2", "cf_d", "cf_mean_d", "cf_min", "cf_v2_min", "cf_min_d", "cf_diff", "cf_diff_min", "cf_v2_diff", "cf_v2_diff_min",
      "cf_diff_d", "cf_low", "cf_v2_low", "cf_low_d", "rate_v2", "rate_d"]
CF_SMALL = ["cf_d", "cf_min_d", "cf_v2_diff_min", "cf_diff_d", "cf_low_d", "rate_v2"]
CTC = ["ctc_d"]
FEATS = BASE + CF + CTC
LOW = 0.5
GROUPS = {"recognizer": ["is_v3", "is_ultra", "is_apple"], "LM": ["lm_d", "lm_nc_d", "lm_mean_d", "lm_min_d", "lm_best", "lm_gap"],
          "agreement": ["support", "v2_support", "centr_d", "sup_c", "sup_v"], "screen": ["screen_d", "vocab_d"]}
SETS = {"lm+rec": ["lm_d", "is_v3", "is_ultra", "is_apple"],
        "small": ["lm_d", "lm_nc_d", "is_apple", "support", "v2_support", "centr_d", "n_other", "len_d"], "all": BASE,
        **{f"no {g}": [f for f in BASE if f not in fs] for g, fs in GROUPS.items()}}
SETS.update({"small+cf": SETS["small"] + CF_SMALL, "small+ctc": SETS["small"] + CTC, "small+cf+ctc": SETS["small"] + CF_SMALL + CTC,
             "all+cf": BASE + CF, "all+cf+ctc": FEATS})
# lr: P(better) - 0.5; cfr: 1 - v2's least confidence on the words that differ; else errors saved (lmm, lmctc: nats)
GRID = {"lmm": (0, 1, 2, 3, 5, 8), "lmctc": (0, 1, 2, 3, 5, 8), "cfr": (-0.01, 0.02, 0.05, 0.1, 0.2, 0.3, 0.5, 0.7), "lr": (0, 0.1, 0.2, 0.3),
        None: (0, 0.1, 0.2, 0.3, 0.5)}
RULES = {"lmm": "LM argmax, margin tuned", "cfr": "LM m1 where v2 is unsure, tuned", "lmctc": "LM + CTC argmax, margin tuned"}
CONFIGS = [("lmm", "lm+rec"), ("lr", "lm+rec"), ("lr", "small"), ("lr", "all"), ("ridge", "all"), ("tree", "small"), ("tree", "all"),
           ("gbt", "small"), ("gbt", "all"), ("rf", "all")] + [("lr", f"no {g}") for g in GROUPS]
CONF = [("lmm", "lm+rec"), ("cfr", "lm+rec"), ("lmctc", "lm+rec"), ("lr", "small"), ("lr", "small+cf"), ("lr", "small+ctc"), ("lr", "small+cf+ctc"),
        ("gbt", "small"), ("gbt", "small+cf"), ("gbt", "small+cf+ctc"), ("rf", "all"), ("rf", "all+cf"), ("rf", "all+cf+ctc")]

# ---- data ----

def with_models(models, fn):
    old, H.MODELS = H.MODELS, models
    try: return fn()
    finally: H.MODELS = old

def attach(clips, sub, suffix=""):
    """Each clip's cache entries, one per recognizer, as c["rc"]: where the confidences are."""
    E = [A.load(A.cache_dir(sub) / f"{A.stem(r)}{suffix}.json") for r in RECS]
    for c in clips: c["rc"] = [E[j].get(c["key"].split(":", 1)[1]) or {} for j in range(len(c["hyps"]))]
    return clips

def load_sets():
    return {"history (raw)": attach(with_models(RECS, H.history_set), "hist"),
            "real voice (raw)": attach(with_models(RECS, lambda: H.bench_set("bench")), "bench", "-raw"),
            "real voice (boosted)": attach(with_models(RECS, lambda: H.bench_set("bench", "boost")), "bench", "-boost"),
            "synthetic voice (boosted)": attach(with_models(RECS[:3], lambda: H.bench_set("bench-synth", "boost")), "bench-synth", "-boost")}

def lm_run(name, budget):
    path = A.cache_dir("picker") / f"tok-{name}.json"
    done = A.load(path)
    todo = lm_todo([c for cs in load_sets().values() for c in cs], done)
    if todo:
        score, start, errors = H.scorer(H.ADAPTER if name == "v7" else None), time.time(), Counter()
        for n, c in enumerate(todo):
            if time.time() - start > budget: break
            texts = list(dict.fromkeys(c["hyps"]))
            try:
                nc = score(H.EMPTY_CTX, texts, tokens=True)
                ctx = score(c["ctx"], texts, tokens=True) if c["ctx"] else nc
                done[c["key"]] = {**done.get(c["key"], {}), **{H.sha(t): {"nc": [round(x, 3) for x in a], "ctx": [round(x, 3) for x in b]} for t, a, b in zip(texts, nc, ctx)}}
            except Exception as e:  # never the message
                errors[type(e).__name__] += 1
                done[c["key"]] = {**done.get(c["key"], {}), "error": type(e).__name__}
            if n % 20 == 19: A.save(path, done)
        A.save(path, done)
        left = len(lm_todo(todo, done))
        print(f"lm {name}: {len(done)} clips cached, {left} left, errors {dict(errors)}, {time.time() - start:.0f}s, peak MLX {A.peak_gb():.1f} GB")
        print("done" if not left else "more left: rerun")
    else: print("done")

def lm_todo(clips, done):
    """Clips whose hypotheses differ and that have a text not yet scored; a recognizer added since gets its clips scored
    again whole, in one call as before. Failed ones ({} or "error") are not retried."""
    return [c for c in clips if len({tuple(A.words(h)) for h in c["hyps"]}) > 1 and (c["key"] not in done or
            done[c["key"]] and "error" not in done[c["key"]] and any(H.sha(t) not in done[c["key"]] for t in c["hyps"]))]

# ---- candidates and features ----

def word_conf(e, hyp):
    """Per word of `hyp` (as A.words): (its least confident token's confidence, start, end), or None where unknown.
    The entry's tokens are the raw text's; a boosted text's words take those of the raw words they align to."""
    toks, text, owner = e.get("toks") or [], "", []
    for i, t in enumerate(toks):
        piece = t[0].replace("▁", " ").replace("’", "'")
        text, owner = text + piece, owner + [i] * len(piece)
    raw, rw = [], []
    for m in re.finditer(r"[^\W_']+(?:'+[^\W_']+)*", text):
        ix = sorted(set(owner[m.start():m.end()]))
        raw.append((min(toks[i][3] for i in ix), toks[ix[0]][1], toks[ix[-1]][2]))
        rw.append(m.group().lower())
    hw = A.words(hyp)
    if rw == hw: return raw
    pairs = A.align(hw, rw)[2]
    return [raw[pairs[i]] if i in pairs else None for i in range(len(hw))]

def conf_stats(e, hyp, diff):
    """(the recognizer's own confidence, mean and min word confidence, mean and min over the word positions `diff`,
    words under LOW). Unknown words count as the mean; no `diff` words (the other side only added some): the mean."""
    ws = [x[0] if x else None for x in word_conf(e, hyp)]
    known = [x for x in ws if x is not None]
    fill = statistics.mean(known) if known else float(e.get("conf") or 0)
    ws = [fill if x is None else x for x in ws]
    dw = [ws[i] for i in diff] or [fill]
    return float(e.get("conf") or fill), fill, min(ws, default=fill), statistics.mean(dw), min(dw), sum(x < LOW for x in ws)

def cands(c, S, lm):
    """(v2's words, [candidate]) over recognizers S: one candidate per distinct non-v2 word sequence, with its
    features and, when the clip has a reference, the word errors it saves over v2."""
    hyp = {r: c["hyps"][RECS.index(r)] for r in S}
    W = {r: tuple(A.words(hyp[r])) for r in S}
    sup, text = {}, {}
    for r in S:
        sup.setdefault(W[r], []).append(r)
        text.setdefault(W[r], hyp[r])
    d, L = W[S[0]], lm.get(c["key"]) or {}
    rc = dict(zip(RECS, c.get("rc") or [{}] * len(RECS)))
    dur = rc[S[0]].get("dur") or 0
    st = {w: L.get(H.sha(t)) for w, t in text.items()}
    c["lm_missing"] = len(sup) > 1 and not all(st.values())
    st = {w: (sum(e["ctx"]), statistics.mean(e["ctx"]), min(e["ctx"]), sum(e["nc"])) if not c["lm_missing"] and e else (0.0,) * 4 for w, e in st.items()}
    cl = lambda v, m=30.0: max(-m, min(m, v))
    frac = lambda ws, pool: sum(x in pool for x in ws) / len(ws) if ws else 0.0
    cent = lambda x: statistics.mean(H.ed(x, W[r]) for r in S)
    out = []
    for w, rs in sup.items():
        if w == d: continue
        third = set().union(*[set(W[r]) for r in S if W[r] not in (w, d)])
        only_c, only_v = set(w) - set(d), set(d) - set(w)
        cls = Counter(s["cls"] for s in H.segment([H.toks(text[d]), H.toks(text[w])])[1])
        e, same, pairs = A.align(d, w)
        cd = conf_stats(rc[S[0]], hyp[S[0]], [i for i in range(len(d)) if i not in same])
        cw = conf_stats(rc[rs[0]], text[w], sorted(set(range(len(w))) - {pairs[i] for i in same}))
        ctc = rc[rs[0]]["ctc"] - rc[S[0]]["ctc"] if rc[rs[0]].get("ctc") and rc[S[0]].get("ctc") else 0.0
        f = dict(cf=cw[0], cf_v2=cd[0], cf_d=cw[0] - cd[0], cf_mean_d=cw[1] - cd[1], cf_min=cw[2], cf_v2_min=cd[2], cf_min_d=cw[2] - cd[2],
                 cf_diff=cw[3], cf_diff_min=cw[4], cf_v2_diff=cd[3], cf_v2_diff_min=cd[4], cf_diff_d=cw[3] - cd[3], cf_low=min(cw[5], 10),
                 cf_v2_low=min(cd[5], 10), cf_low_d=cl(cw[5] - cd[5], 5), rate_v2=min(len(d) / dur, 8) if dur else 0.0,
                 rate_d=cl((len(w) - len(d)) / dur, 2) if dur else 0.0, ctc_d=cl(ctc),
                 is_v3="v3" in rs, is_ultra="ultra" in rs, is_apple="apple" in rs, support=len(rs), v2_support=len(sup[d]),
                 lm_d=cl(st[w][0] - st[d][0]), lm_nc_d=cl(st[w][3] - st[d][3]), lm_mean_d=cl(st[w][1] - st[d][1], 5), lm_min_d=cl(st[w][2] - st[d][2]),
                 lm_best=st[w][0] >= max(x[0] for x in st.values()), lm_gap=cl(st[w][0] - max(x[0] for k, x in st.items() if k != w)),
                 ed_v2=min(e, 10), ed_v2_rel=e / max(1, len(d)), centr_d=cent(w) - cent(d), sup_c=frac(only_c, third), sup_v=frac(only_v, third),
                 len_d=cl(len(w) - len(d), 5), n_words=min(len(d), 60), num_d=sum(A.numberish(x) for x in only_c | only_v),
                 screen_d=frac(only_c, c["screen"]) - frac(only_v, c["screen"]), vocab_d=frac(only_c, c["vocab"]) - frac(only_v, c["vocab"]),
                 n_other=cls["other"], n_filler=cls["filler"], n_number=cls["number"],
                 char_dist=1 - difflib.SequenceMatcher(None, " ".join(d), " ".join(w)).ratio())
        out.append({"w": w, "recs": rs, "x": [float(f[k]) for k in FEATS], "lm": st[w][0] - st[d][0], "more": len(rs) - len(sup[d]), "cent": cent(w) - cent(d), "ctc": ctc, "v2dm": cd[4],
                    "delta": cerr(c, d) - cerr(c, w) if c.get("ref") is not None else None})
    return d, out

def cerr(c, w):
    """Word errors of `w` against the clip's reference; a clip with "norm" (forward) has a `norm`ed one, so `w` is too."""
    return H.ed(c["ref"], norm(w) if c.get("norm") else w)

def prepare(clips, S, lm):
    for c in clips: c["d"], c["cands"] = cands(c, S, lm)

# ---- fixed pickers: each returns the picked words ----

def best(c, key, thr):
    """The candidate with the highest key, if it clears thr; else v2."""
    if not c["cands"]: return c["d"]
    k = max(c["cands"], key=key)
    return k["w"] if key(k) > thr else c["d"]

def lm_pick(c, margin): return best(c, lambda k: k["lm"], margin)
def ctc_pick(c, margin, lm=1): return best(c, lambda k: lm * k["lm"] + k["ctc"], margin)  # lm 0: the acoustic score alone
def consensus(c): return best(c, lambda k: -k["cent"], 0)  # the hypothesis closest to all the others (MBR), ties v2
def majority(c): return best(c, lambda k: k["more"], 0)  # backed by more recognizers than v2's own hypothesis
def oracle(c): return best(c, lambda k: k["delta"], 0)
def always(c, r): return next((k["w"] for k in c["cands"] if r in k["recs"]), c["d"])

# ---- learned pickers ----

def model(kind, seed):
    from sklearn.ensemble import GradientBoostingRegressor, RandomForestRegressor
    from sklearn.linear_model import LogisticRegression, Ridge
    from sklearn.pipeline import make_pipeline
    from sklearn.preprocessing import StandardScaler
    from sklearn.tree import DecisionTreeRegressor
    return {"lr": lambda: make_pipeline(StandardScaler(), LogisticRegression(C=0.1, max_iter=1000)),
            "ridge": lambda: make_pipeline(StandardScaler(), Ridge(alpha=30.0)),
            "tree": lambda: DecisionTreeRegressor(max_depth=3, min_samples_leaf=15, random_state=seed),
            "gbt": lambda: GradientBoostingRegressor(n_estimators=60, max_depth=2, learning_rate=0.05, subsample=0.7, min_samples_leaf=10, random_state=seed),
            "rf": lambda: RandomForestRegressor(n_estimators=100, min_samples_leaf=8, max_features=0.5, random_state=seed)}[kind]()

def fit(kind, cols, train, seed):
    """Returns score(clip) -> one score per candidate. lmm is the LM delta itself (only its margin is tuned)."""
    import numpy as np
    ix = [FEATS.index(f) for f in cols]
    if kind == "lmm": return lambda c: [k["lm"] for k in c["cands"]]
    if kind == "lmctc": return lambda c: [k["lm"] + k["ctc"] for k in c["cands"]]
    if kind == "cfr":  # the LM argmax at margin 1, kept only where v2 was unsure of a word the two differ on
        return lambda c: [1 - k["v2dm"] if k["lm"] > 1 and k["lm"] >= max(x["lm"] for x in c["cands"]) else -1.0 for k in c["cands"]]
    X = np.array([[k["x"][i] for i in ix] for c in train for k in c["cands"]])
    delta = np.array([k["delta"] for c in train for k in c["cands"]], float)
    m = model(kind, seed)
    if kind == "lr":  # is it better than v2, weighted by how much; a tie is a light vote for keeping v2
        m.fit(X, delta > 0, logisticregression__sample_weight=np.where(delta != 0, np.minimum(np.abs(delta), 3), 0.5))
        return lambda c: list(m.predict_proba(np.array([[k["x"][i] for i in ix] for k in c["cands"]]))[:, 1] - 0.5)
    m.fit(X, np.clip(delta, -3, 3))
    return lambda c: list(m.predict(np.array([[k["x"][i] for i in ix] for k in c["cands"]])))

def pick(c, scores, thr):
    j = max(range(len(scores)), key=scores.__getitem__)
    return c["cands"][j]["w"] if scores[j] > thr else c["d"]

def folds(clips, n, seed):
    order = list(range(len(clips)))
    random.Random(seed).shuffle(order)
    return [[clips[i] for i in order[f::n]] for f in range(n)]

def oof(kind, cols, clips, n, seed):
    """Out-of-fold candidate scores, by clip key."""
    fs, out = folds(clips, n, seed), {}
    for f, held in enumerate(fs):
        score = fit(kind, cols, [c for g, fold in enumerate(fs) if g != f for c in fold], seed)
        for c in held: out[c["key"]] = score(c)
    return out

def tune(kind, cols, train, seed):
    """The threshold with the fewest silver errors on out-of-fold scores inside `train`; ties go to the stricter one."""
    S = oof(kind, cols, train, 4, seed + 1000)
    return min(GRID.get(kind, GRID[None]), key=lambda t: (sum(cerr(c, pick(c, S[c["key"]], t)) for c in train), -t))

def cv_picks(kind, cols, clips, seed):
    """{clip key: picked words} for the silver clips with a candidate, each scored by a model that never saw it."""
    fs, out = folds(clips, 5, seed), {}
    for f, held in enumerate(fs):
        train = [c for g, fold in enumerate(fs) if g != f for c in fold]
        thr, score = tune(kind, cols, train, seed), fit(kind, cols, train, seed)
        for c in held: out[c["key"]] = pick(c, score(c), thr)
    return out

def boot(diff, rng, f=sum):
    b = sorted(f(rng.choices(diff, k=len(diff))) for _ in range(4000))
    return b[100], b[3899]

# ---- tables ----

def silver_table(clips, seeds, configs):
    """Returns {label: [per-seed {clip key: words}]} after printing the cross-validation table."""
    sil = [c for c in clips if c.get("ref")]
    tr = [c for c in sil if c["cands"]]
    rows = {"v2 only": lambda c: c["d"], **{f"always {r}": (lambda c, r=r: always(c, r)) for r in RECS[1:] if any(r in k["recs"] for c in tr for k in c["cands"])},
            "majority (ties v2)": majority, "consensus (closest to the others)": consensus,
            "LM argmax, margin 0": lambda c: lm_pick(c, 0), "LM argmax, margin 1": lambda c: lm_pick(c, 1),
            "CTC argmax, margin 1": lambda c: ctc_pick(c, 1, 0), "LM + CTC argmax, margin 1": lambda c: ctc_pick(c, 1), "oracle": oracle}
    runs = {label: [{c["key"]: f(c) for c in sil}] for label, f in rows.items()}
    for kind, fs in configs:
        runs[f"{kind}, {fs}" if kind not in RULES else RULES[kind] + " in CV"] = [{**runs["v2 only"][0], **cv_picks(kind, SETS[fs], tr, s)} for s in range(seeds)]
    err = lambda c, p: H.ed(c["ref"], p[c["key"]])
    base, ref = runs["v2 only"][0], runs["LM argmax, margin 1"][0]
    rng = random.Random(0)
    print(f"{'picker':44} {'errs':>13} {'min-max':>9} {'trouble':>7} {'chg':>5} {'b/w vs v2':>10} {'vs LM m1':>8} {'95% over clips':>15} {'seeds <LM':>9}")
    for label, ps in runs.items():
        tot = [sum(err(c, p) for c in sil) for p in ps]
        m = lambda f: statistics.mean(f(p) for p in ps)
        diff = [statistics.mean(err(c, p) for p in ps) - err(c, ref) for c in sil]
        lo, hi = boot(diff, rng)
        print(f"{label:44} {statistics.mean(tot):7.1f} ±{statistics.pstdev(tot):4.1f} {min(tot):4}-{max(tot):<4} {m(lambda p: sum(err(c, p) for c in sil if c['trouble'])):7.1f} "
              f"{m(lambda p: sum(p[c['key']] != c['d'] for c in sil)):5.1f} {m(lambda p: sum(err(c, p) < err(c, base) for c in sil)):4.1f}/{m(lambda p: sum(err(c, p) > err(c, base) for c in sil)):<5.1f} "
              f"{sum(diff):+8.1f} [{lo:+6.1f},{hi:+6.1f}] {sum(t < sum(err(c, ref) for c in sil) for t in tot):4}/{len(tot)}")
    return runs

def test_table(title, train, test, seeds, configs):
    """Fit on every silver history clip (threshold from cross-validation there), score the held-out set."""
    tr = [c for c in train if c.get("ref") and c["cands"]]
    rows = {"v2 only": lambda c: c["d"], "consensus (closest to the others)": consensus, "LM argmax, margin 0": lambda c: lm_pick(c, 0),
            "LM argmax, margin 1": lambda c: lm_pick(c, 1), "CTC argmax, margin 1": lambda c: ctc_pick(c, 1, 0),
            "LM + CTC argmax, margin 1": lambda c: ctc_pick(c, 1), "oracle": oracle}
    runs, thrs = {label: [[f(c) for c in test]] for label, f in rows.items()}, {}
    for kind, fs in configs:
        label = f"{kind}, {fs}" if kind not in RULES else RULES[kind] + " on history"
        runs[label], thrs[label] = [], []
        for s in range(seeds):
            thr, score = tune(kind, SETS[fs], tr, s), fit(kind, SETS[fs], tr, s)
            thrs[label].append(thr)
            runs[label].append([pick(c, score(c), thr) if c["cands"] else c["d"] for c in test])
    wer = lambda c, w: H.ed(c["ref"], w) / max(1, len(c["ref"]))
    per = {label: [statistics.mean(wer(c, p[i]) for p in ps) for i, c in enumerate(test)] for label, ps in runs.items()}
    words, rng = sum(len(c["ref"]) for c in test), random.Random(0)
    print(f"\n{title}: {len(test)} clips, {words} reference words, candidates differ on {sum(bool(c['cands']) for c in test)}. WER: mean per clip; "
          "cWER: all errors over all words; thr: the tuned thresholds across seeds")
    print(f"{'picker':44} {'WER%':>12} {'cWER%':>6} {'chg':>5} {'b/w vs v2':>10} {'b/w vs LM m1':>12} {'vs LM m1, points':>26} {'thr':>10}")
    for label, ps in runs.items():
        w = [100 * statistics.mean(wer(c, p[i]) for i, c in enumerate(test)) for p in ps]
        cw = 100 * statistics.mean(sum(H.ed(c["ref"], p[i]) for i, c in enumerate(test)) for p in ps) / words
        diff = [100 * (a - b) for a, b in zip(per[label], per["LM argmax, margin 1"])]
        bw = lambda other: f"{sum(a < b - 1e-9 for a, b in zip(per[label], per[other])):3}/{sum(a > b + 1e-9 for a, b in zip(per[label], per[other])):<3}"
        t = thrs.get(label)
        print(f"{label:44} {statistics.mean(w):6.1f} ±{statistics.pstdev(w):4.1f} {cw:6.1f} {statistics.mean(sum(x != c['d'] for x, c in zip(p, test)) for p in ps):5.1f} "
              f"{bw('v2 only'):>10} {bw('LM argmax, margin 1'):>12} {statistics.mean(diff):+6.2f} [%+.2f, %+.2f] " % boot(diff, rng, statistics.mean)
              + (f"{min(t):g}..{max(t):g}" if t else ""))

def importances(clips):
    import numpy as np
    from sklearn.tree import export_text
    tr = [c for c in clips if c.get("ref") and c["cands"]]
    delta = [k["delta"] for c in tr for k in c["cands"]]
    print(f"rows {len(delta)} from {len(tr)} clips: better than v2 {sum(x > 0 for x in delta)}, tie {sum(x == 0 for x in delta)}, worse {sum(x < 0 for x in delta)}")
    m = model("lr", 0)
    X, d = np.array([k["x"] for c in tr for k in c["cands"]]), np.array(delta, float)
    m.fit(X, d > 0, logisticregression__sample_weight=np.where(d != 0, np.minimum(np.abs(d), 3), 0.5))
    w = m[-1].coef_[0]
    print("logistic regression, all features, weights on standardised features: " + ", ".join(f"{FEATS[i]} {w[i]:+.2f}" for i in np.argsort(-np.abs(w))))
    g = model("gbt", 0).fit(X, np.clip(d, -3, 3))
    print("gradient boosting, all features, impurity importance: " + ", ".join(f"{FEATS[i]} {g.feature_importances_[i]:.2f}" for i in np.argsort(-g.feature_importances_) if g.feature_importances_[i] >= 0.01))
    r = model("rf", 0).fit(X, np.clip(d, -3, 3))
    print("random forest, all features, impurity importance: " + ", ".join(f"{FEATS[i]} {r.feature_importances_[i]:.2f}" for i in np.argsort(-r.feature_importances_) if r.feature_importances_[i] >= 0.01))
    from sklearn.metrics import roc_auc_score
    y = d[d != 0] > 0
    if 0 < y.sum() < len(y):
        auc = {f: roc_auc_score(y, X[d != 0, FEATS.index(f)]) for f in ["lm_d", "support", "centr_d"] + CF + CTC}
        print(f"one feature alone, AUC of better vs worse than v2 ({y.sum()} vs {len(y) - y.sum()} rows; 0.5 = no signal, under 0.5 = signal the other way): "
              + ", ".join(f"{f} {a:.2f}" for f, a in sorted(auc.items(), key=lambda x: -abs(x[1] - 0.5))))
    cols = SETS["small+cf+ctc"]
    ix = [FEATS.index(f) for f in cols]
    t = model("tree", 0).fit(X[:, ix], np.clip(d, -3, 3))
    print("depth-3 tree on small+cf+ctc (value: predicted errors saved over v2):\n" + export_text(t, feature_names=cols, decimals=2))

def calibration(name, clips, S):
    """Does a recognizer's word confidence tell its wrong words (not matched to the reference) from its right ones?"""
    from sklearn.metrics import roc_auc_score
    clips = [c for c in clips if c.get("ref")]
    print(f"calibration, {name}: {len(clips)} clips with a reference. AUC: wrong words rank below right ones by confidence (0.5 = no signal). "
          "bins: word error % (words) by confidence; clip AUC: the clip's own confidence against any error in it")
    edges = (0, 0.5, 0.8, 0.95, 0.99, 1.01)
    for r in S:
        j, y, p, cy, cp, total, off = RECS.index(r), [], [], [], [], 0, 0
        for c in clips:
            e, hw = c["rc"][j], A.words(c["hyps"][j])
            _, same, pairs = A.align(list(c["ref"]), hw)
            ok, wc = {pairs[i] for i in same}, word_conf(e, c["hyps"][j])
            total, off = total + len(hw), off + sum(x is None for x in wc)
            for i, x in enumerate(wc):
                if x: y.append(i not in ok); p.append(x[0])
            if e.get("conf") is not None: cy.append(hw != list(c["ref"])); cp.append(e["conf"])
        if not y or not 0 < sum(y) < len(y): print(f"  {r:6} no confidences"); continue
        auc = lambda yy, pp: f"{roc_auc_score(yy, [-x for x in pp]):.3f}" if 0 < sum(yy) < len(yy) else "n/a"
        bins = [[w for w, x in zip(y, p) if lo <= x < hi] for lo, hi in zip(edges, edges[1:])]
        q = sorted(p)
        print(f"  {r:6} words {total}, without a confidence {off}, wrong {sum(y)} ({100 * sum(y) / len(y):.1f}%), AUC {auc(y, p)}, "
              f"mean confidence right {statistics.mean(x for w, x in zip(y, p) if not w):.3f} wrong {statistics.mean(x for w, x in zip(y, p) if w):.3f}, "
              f"confidence p10/p50/p90 {q[len(q) // 10]:.2f}/{q[len(q) // 2]:.2f}/{q[9 * len(q) // 10]:.2f}; bins "
              + ", ".join(f"<{hi:.2g}: {100 * sum(b) / len(b):.0f}% ({len(b)})" if b else f"<{hi:.2g}: -" for b, hi in zip(bins, edges[1:]))
              + f"; clip AUC {auc(cy, cp)} ({sum(cy)}/{len(cy)} clips with an error)")

def report(sets, lm, seeds, configs=CONF):
    hist, tests = next(iter(sets.values())), list(sets.items())[1:]
    for S in (RECS[:3], RECS):
        print(f"\n===== candidate set {{{', '.join(S)}}} =====")
        for cs in sets.values():
            if cs is hist or len(cs[0]["hyps"]) >= len(S): prepare(cs, S, lm)
        sil = [c for c in hist if c.get("ref")]
        print(f"history: {len(hist)} clips, {len(sil)} silver ({sum(len(c['ref']) for c in sil)} words, {sum(c['trouble'] for c in sil)} trouble-flagged), "
              f"candidates differ on {sum(bool(c['cands']) for c in sil)} silver clips, LM scores missing on {sum(c['lm_missing'] for c in hist)}")
        print(f"cross-validation on history silver: 5 folds grouped by clip, {seeds} seeds, threshold tuned inside each training fold. errs: word errors vs "
              "silver, mean ±sd over seeds; trouble: errs on trouble-flagged clips; vs LM m1: errs minus the LM argmax margin 1's, with a bootstrap over clips")
        silver_table(hist, seeds, configs)
        importances(hist)
        if S == RECS:
            for name, cs in sets.items(): calibration(name, cs, S[:len(cs[0]["hyps"])])
        for name, cs in tests:
            if len(cs[0]["hyps"]) >= len(S): test_table(f"held out, {name}", hist, cs, min(seeds, 5), configs[:13])

# ---- forward test (#166) ----

FWD = [("lr", "small+cf"), ("gbt", "small+cf+ctc"), ("rf", "all+cf")]
SHIP = "LM argmax, margin 1 (shipped)"

def forward(hist, lm, cut, seeds, labels, rec_at, configs=FWD):
    """Hand labels (`norm`ed, as the picks scored against them) made at or before `cut` train each picker, its
    threshold tuned by cross-validation there; the labels made after are scored, and of those the dictations recorded
    after `cut` alone when there are 30 or more. Returns {(candidate set, test set, picker): errors}."""
    from datetime import datetime
    after = lambda s: bool(s) and datetime.fromisoformat(s) > cut
    cs = []
    for c in hist:
        i = c["key"].split(":", 1)[1]
        lab = labels.get(i) or {}
        c["ref"], c["norm"] = (norm(A.words(lab["text"])), True) if "text" in lab else (None, False)
        if "text" in lab: c["fwd"], c["later"] = after(lab["at"]), after(rec_at.get(i)); cs.append(c)
    train, test = [c for c in cs if not c["fwd"]], [c for c in cs if c["fwd"]]
    subsets = [("labelled after", range(len(test)))]
    later = [i for i, c in enumerate(test) if c["later"]]
    if len(later) >= 30: subsets.append(("recorded after", later))
    print(f"forward test at {cut.isoformat()}: {len(cs)} hand-labelled clips every recognizer heard; train {len(train)} labelled up to then, "
          f"test {len(test)} labelled after, {len(later)} of them recorded after ({'scored' if len(later) >= 30 else 'under 30: not scored'}). "
          f"Errors normalised (digits spelled out, {'/'.join(sorted(FILL))} dropped); trained rows mean of {seeds} seeds. saved: vs shipped, "
          "b/w: clips better/worse, 95%: paired bootstrap over clips")
    res = {}
    for S in (RECS[:3], RECS):
        prepare(cs, S, lm)
        tr = [c for c in train if c["cands"]]
        runs = {SHIP: [[lm_pick(c, 1) for c in test]]}
        for kind, fs in configs:
            runs[f"{kind}, {fs}"] = []
            for s in range(seeds):
                thr, score = tune(kind, SETS[fs], tr, s), fit(kind, SETS[fs], tr, s)
                runs[f"{kind}, {fs}"].append([pick(c, score(c), thr) if c["cands"] else c["d"] for c in test])
        runs["perfect"] = [[oracle(c) for c in test]]
        print(f"\n===== candidate set {{{', '.join(S)}}}: train {len(tr)} clips with candidates, LM scores missing on "
              f"{sum(c['lm_missing'] for c in cs)} =====")
        for name, ix in subsets:
            per = {label: [statistics.mean(cerr(test[i], p[i]) for p in ps) for i in ix] for label, ps in runs.items()}
            print(f"{name}: {len(ix)} clips, {sum(len(test[i]['ref']) for i in ix)} reference words, candidates differ on {sum(bool(test[i]['cands']) for i in ix)}")
            print(f"{'picker':34} {'errs':>7} {'saved':>7} {'b/w':>7} {'95%':>16}")
            for label, e in per.items():
                d = [b - x for b, x in zip(per[SHIP], e)]
                res[(", ".join(S), name, label)] = sum(e)
                print(f"{label:34} {sum(e):7.1f} {sum(d):+7.1f} {sum(x > 0 for x in d):3}/{sum(x < 0 for x in d):<3} [%+6.1f, %+6.1f]" % boot(d, random.Random(0)))
    return res

# ---- voices (#166) ----

FILL = set("uh um er ah hmm mm".split())
SHIPPED = ["v2", "v3", "ultra"]

def spell(w):
    """A word with digits as num2words says it, as A.words: 30pm -> thirty pm, 2nd -> second, 1999 -> nineteen ninety nine."""
    from num2words import num2words
    def say(m):  # ponytail: 4-digit 1100-2099 read as a year, no decimals or times; both sides get the same treatment
        n = int(m[1])
        s = num2words(n, to="ordinal") if m[2] else num2words(n, to="year") if len(m[1]) == 4 and 1100 <= n <= 2099 else num2words(n)
        return f" {s.replace(' and ', ' ')} "
    return A.words(re.sub(r"(\d+)(st|nd|rd|th)?", say, w))

def norm(ws):
    """Words as cleanup would leave them: digits spelled out, the fillers FILL dropped."""
    return tuple(x for w in ws for x in (spell(w) if any(ch.isdigit() for ch in w) else (w,)) if x not in FILL)

def voice_sets(new):
    out = {"shipped v2+v3+ultra": SHIPPED, **{f"+{x}": SHIPPED + [x] for x in new}}
    if len(new) > 1: out["+" + "+".join(new)] = SHIPPED + new
    for x in new: out[f"{x} for v3"], out[f"{x} for ultra"] = ["v2", x, "ultra"], ["v2", "v3", x]
    return out

def voices(title, clips, lm, new):
    """Each recognizer alone, then the shipped pick (LM argmax, margin 1) and the perfect pick over each set, raw and
    normalised, on the clips with a reference. Returns {row: (raw errors, normalised errors)}."""
    cs = [c for c in clips if c.get("ref") is not None]
    refs = [(tuple(c["ref"]), norm(c["ref"])) for c in cs]
    n, res = [sum(len(r[i]) for r in refs) for i in (0, 1)], {}
    def row(label, outs, extra=""):  # outs: per clip (raw words, normalised words)
        e = [(H.ed(r[0], o[0]), H.ed(r[1], o[1])) for r, o in zip(refs, outs)]
        res[label] = tuple(sum(x[i] for x in e) for i in (0, 1))
        print(f"{label:34} " + " ".join(f"{res[label][i]:5} {100 * res[label][i] / max(1, n[i]):6.2f} {sum(x[i] == 0 for x in e):4}" for i in (0, 1)) + extra)
        return [x[1] for x in e]
    print(f"\n{title}: {len(cs)} clips, {n[0]} reference words, {n[1]} normalised (digits spelled out, {'/'.join(sorted(FILL))} dropped "
          "on both sides). errs, cWER% (all errors over all reference words), exa (clips exactly right): raw, then normalised")
    print(f"{'':34} {'errs':>5} {'cWER%':>6} {'exa':>4} {'errs':>5} {'cWER%':>6} {'exa':>4}")
    for j, r in enumerate(RECS): row(f"{r} alone", [(w, norm(w)) for c in cs for w in [tuple(A.words(c["hyps"][j]))]])
    print(f"\npick: the shipped LM argmax, margin 1 nat; perfect: each clip's best candidate. vs shipped (same kind, normalised): "
          "errors saved, clips better/worse, paired bootstrap 95% over clips; noLM: clips with LM scores missing (they keep v2)")
    print(f"{'set':34} {'errs':>5} {'cWER%':>6} {'exa':>4} {'errs':>5} {'cWER%':>6} {'exa':>4} {'saved':>6} {'b/w':>7} {'95%':>13} {'noLM':>4}")
    base = {}
    for label, S in voice_sets(new).items():
        prepare(cs, S, lm)
        opts = [[c["d"]] + [k["w"] for k in c["cands"]] for c in cs]
        for kind, outs in (("pick", [(w, norm(w)) for c in cs for w in [lm_pick(c, 1.0)]]),
                           ("perfect", [(min(o, key=lambda w: H.ed(r[0], w)), min(map(norm, o), key=lambda w: H.ed(r[1], w))) for o, r in zip(opts, refs)])):
            e = [H.ed(r[1], o[1]) for r, o in zip(refs, outs)]
            d = [b - x for b, x in zip(base.setdefault(kind, e), e)]
            lo, hi = boot(d, random.Random(0))
            row(f"{label}, {kind}", outs, f" {sum(d):+6} {sum(x > 0 for x in d):3}/{sum(x < 0 for x in d):<3} [{lo:+5},{hi:+5}] "
                                         f"{sum(c['lm_missing'] for c in cs) if kind == 'pick' else '':>4}")
    return res

# ---- selftest ----

# ---- boost (#165) ----

BOOST_REFS = ("label", "silver", "silver, labelled clips")

def term_source(term, r):
    """saved: in the record's prompt <vocabulary> (the saved vocabulary then); screen: all its words in the prompt's
    screen text (a learned term on screen too counts here); other: neither (learned, most likely); no prompt: nothing
    recorded to tell."""
    users = [m.get("content") for m in r.get("messages") or [] if m.get("role") == "user"]
    ctx = A.parse_ctx(users[-1]) if users else None
    if not ctx: return "no prompt"
    if term.lower() in {v.lower() for v in ctx[1]}: return "saved"
    return "screen" if set(A.words(term)) <= set(A.words(ctx[0])) else "other"

def boost_sources(r, a, b):
    """The sources of the record's boost terms in what b changed in a, joined with +; unattributed: no term's words there."""
    a, b, out = A.words(a), A.words(b), set()
    for op, _, _, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if op != "equal":
            new = set(b[j1:j2])
            out |= {term_source(t, r) for t in r.get("boost") or [] if set(A.words(t)) & new} or {"unattributed"}
    return "+".join(sorted(out))

def fix_break(ref, a, b):
    """Normalised (`norm`) reference words right in b and not in a (fixed), the reverse (broken), and errors b saves."""
    ref, a, b = norm(ref), norm(a), norm(b)
    (ea, ma, _), (eb, mb, _) = A.align(ref, a), A.align(ref, b)
    return len(mb - ma), len(ma - mb), ea - eb

def boost_tally(rows, labels, v2raw, off, silver):
    """{view (P.boosts): {"n": clip counts, ref kind (BOOST_REFS): {"all" or source: Counter}}} over the changed clips."""
    out = {}
    for r in rows:
        lab = labels.get(r["id"]) or {}
        ref = A.words(lab["text"]) if "text" in lab else None
        for view, pair in P.boosts(r, v2raw.get(r["id"]), off.get(r["id"])).items():
            if not P.changed(pair): continue
            v = out.setdefault(view, {"n": Counter()})
            v["n"].update(["changed", "labelled" if ref is not None else "skipped" if lab else "unlabelled"])
            src, s = boost_sources(r, *pair), silver.get(r["id"])
            for kind, x in zip(BOOST_REFS, (ref, s, s if ref is not None else None)):
                if x is None: continue
                f, b, saved = fix_break(x, *map(A.words, pair))
                for k in ("all", src):
                    v.setdefault(kind, {}).setdefault(k, Counter()).update(clips=1, fixed=f, broken=b, saved=saved, better=int(saved > 0), worse=int(saved < 0))
    return out

def boost_report():
    rows, _ = A.history()
    W, Q, V2 = (A.load(A.CACHE / "hist" / f"{n}.json") for n in ("whisper-large-v3", "qwen3-asr-1.7b", A.stem("v2")))
    silver = {i: w for i, x in W.items() if (w := A.words(x.get("hyp") or "")) and w == A.words((Q.get(i) or {}).get("hyp") or "")}
    T = boost_tally(rows, P.load_labels(P.labels_path()), {i: x.get("hyp") for i, x in V2.items()}, P.replay_boosted(), silver)
    print("Word counts after `norm` (digits spelled out, fillers dropped). fixed/broken: reference words right only after/before "
          "the boost; saved: errors saved (negative: added); better/worse: clips. Source: of the terms in the changed words.")
    for view, name in (("stored", "stored history (rawTranscript vs the default recognizer's boosted text)"),
                       ("current", "current code (v2 cache vs the last replay-audio run, pick off)")):
        v = T.get(view)
        if not v: print(f"\n{name}: no changed clips"); continue
        print(f"\n{name}: " + ", ".join(f"{k} {v['n'][k]}" for k in ("changed", "labelled", "skipped", "unlabelled")))
        print(f"{'reference':24} {'source':22} {'clips':>5} {'fixed':>5} {'broken':>6} {'saved':>5} {'better':>6} {'worse':>5}")
        for kind in BOOST_REFS:
            for src, c in sorted(v.get(kind, {}).items(), key=lambda kv: (kv[0] != "all", kv[0])):
                print(f"{kind:24} {src:22} " + " ".join(f"{c[k]:{w}}" for k, w in (("clips", 5), ("fixed", 5), ("broken", 6), ("saved", 5), ("better", 6), ("worse", 5))))

def boost_selftest():
    prompt = '<screen app="A" window="W">\nKestrel notes\n</screen>\n<vocabulary>Zed</vocabulary>\n<transcript>x</transcript>'
    rec = lambda i, raw, text, **kw: {"id": i, "rawTranscript": raw, "transcript": text, "boost": ["Kestrel", "Zed"],
                                      "messages": [{"role": "user", "content": prompt}], **kw}
    rows = [rec("b1", "ping the cat at 3", "Ping Kestrel at 3"), rec("b2", "zen mode", "Zed mode"), rec("b3", "a b", "a b"),
            rec("b4", "x", "y", messages=[])]
    assert term_source("Zed", rows[0]) == "saved" and term_source("kestrel", rows[0]) == "screen" and term_source("Quux", rows[0]) == "other"
    assert boost_sources(rows[3], "x", "y") == "unattributed" and fix_break(("at", "3", "um"), ("at", "three"), ("a", "three")) == (0, 1, -1)
    labels = {"b1": {"text": "ping Kestrel at three"}, "b2": {"text": "zen mode"}, "b4": {"how": "skip"}}
    T = boost_tally(rows, labels, {"b3": "a b", "b1": "ping the cat at 3"}, {"b3": "a c", "b1": "ping the cat at 3"}, {"b2": ("zen", "mode")})
    s = T["stored"]
    assert s["n"] == Counter(changed=3, labelled=2, skipped=1), s["n"]
    assert s["label"]["all"] == Counter(clips=2, fixed=1, broken=1, saved=1, better=1, worse=1), s["label"]
    assert s["label"]["screen"]["fixed"] == 1 and s["label"]["saved"]["broken"] == 1 and set(s["label"]) == {"all", "screen", "saved"}
    assert s["silver"] == s["silver, labelled clips"] == {"all": Counter(clips=1, broken=1, saved=-1, worse=1), "saved": Counter(clips=1, broken=1, saved=-1, worse=1)}
    assert T["current"] == {"n": Counter(changed=1, unlabelled=1)}, T["current"]

def selftest():
    """Invented clips: four recognizers garble words at different rates; the fourth is the worst but the fake LM likes
    its mistakes, so the LM argmax over-picks it and recognizer identity is worth learning."""
    global RECS
    rng, crng = random.Random(2), random.Random(3)
    e = {"toks": [[" He", 0, 0.1, 0.9], ["llo", 0.1, 0.2, 0.5], [",", 0.2, 0.2, 0.99], ["▁wor", 0.3, 0.4, 0.8], ["ld", 0.4, 0.5, 0.7]]}
    assert word_conf(e, "Hello, world") == [(0.5, 0, 0.2), (0.7, 0.3, 0.5)]
    assert word_conf(e, "hello big World.") == [(0.5, 0, 0.2), None, (0.7, 0.3, 0.5)] and word_conf({}, "a b") == [None, None]
    assert conf_stats(e, "Hello, world", [1])[1:] == (0.6, 0.5, 0.7, 0.7, 0) and conf_stats(e, "Hello, world", [])[3] == 0.6
    def entry(h):  # two tokens a word; a garbled word is a low-confidence one, and costs acoustic likelihood
        bad = [w[-1] in "xy" for w in h.split()]
        cf = [crng.uniform(0.2, 0.7) if b else crng.uniform(0.8, 1) for b in bad]
        return {"dur": 5.0, "conf": statistics.mean(cf), "ctc": -3.0 * sum(bad) + crng.gauss(0, 1) - 50,
                "toks": [t for i, (w, x) in enumerate(zip(h.split(), cf)) for t in ([" " + w[:2], i, i + 0.5, x], [w[2:], i + 0.5, i + 1, min(1, x + 0.1)])]}
    pool = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo".split()
    def synth(n, tag):
        clips, lm = [], {}
        for i in range(n):
            truth = [rng.choice(pool) for _ in range(10)]
            hyps = [" ".join(w if rng.random() > p else w + s for w in truth) for p, s in ((0.10, "x"), (0.08, "x"), (0.06, "x"), (0.25, "y"))]
            c = H.clip(f"{tag}{i}", hyps, None, "", "", ref=tuple(truth), trouble=i % 5 == 0, rc=[entry(h) for h in hyps])
            lm[c["key"]] = {H.sha(h): {t: [-1.0 - 4.0 * w.endswith("x") - 0.5 * w.endswith("y") + rng.gauss(0, 0.5) for w in h.split()] for t in ("nc", "ctx")} for h in hyps}
            clips.append(c)
        return clips, lm
    (h, l1), (b, l2) = synth(240, "h"), synth(60, "b")
    prepare(h, RECS, {**l1, **l2}); prepare(b, RECS, {**l1, **l2})
    c = next(c for c in h if len(c["cands"]) > 1)
    assert all(len(k["x"]) == len(FEATS) and k["w"] != c["d"] for k in c["cands"]) and len({k["w"] for k in c["cands"]}) == len(c["cands"])
    assert oracle(c) in [c["d"]] + [k["w"] for k in c["cands"]] and lm_pick(c, 1e9) == c["d"] and always(c, "v2") == c["d"]
    err = lambda cs, f: sum(H.ed(c["ref"], f(c)) for c in cs)
    tr = [c for c in h if c["cands"]]
    e2, elm, eo = err(h, lambda c: c["d"]), err(h, lambda c: lm_pick(c, 1)), err(h, oracle)
    cv = {kind: sum(H.ed(c["ref"], p[c["key"]]) for p in [cv_picks(kind, FEATS, tr, 0)] for c in tr) + err([c for c in h if not c["cands"]], lambda c: c["d"])
          for kind in ("lr", "gbt", "tree")}
    assert eo <= min(cv.values()) and max(cv.values()) < e2 and cv["lr"] < elm, (e2, elm, cv, eo)
    assert set(cv_picks("lmm", SETS["lm+rec"], tr, 0)) == {c["key"] for c in tr}
    assert tune("lmm", SETS["lm+rec"], tr, 0) in GRID["lmm"] and tune("cfr", SETS["lm+rec"], tr, 0) in GRID["cfr"]
    k = next(k for c in tr for k in c["cands"] if k["recs"] == ["apple"] and k["delta"] < 0)
    assert k["v2dm"] > LOW and k["x"][FEATS.index("cf_diff_min")] < 0.7 and k["x"][FEATS.index("rate_v2")] == 2.0  # v2 right and sure, apple not
    cvs = lambda kind, fs: sum(H.ed(c["ref"], p[c["key"]]) for p in [cv_picks(kind, SETS[fs], tr, 0)] for c in tr)
    plain, cf, ctc = cvs("lr", "small"), cvs("lr", "small+cf"), cvs("lmctc", "lm+rec")
    assert cf < plain and ctc < sum(H.ed(c["ref"], lm_pick(c, 1)) for c in tr), (plain, cf, ctc)
    print(f"synthetic, clips that differ: lr small {plain}, lr small+cf {cf}, LM + CTC {ctc}")
    print(f"synthetic: v2 {e2}, LM margin 1 {elm}, learned CV {cv}, oracle {eo}")
    import contextlib, io
    with contextlib.redirect_stdout(io.StringIO()) as out: report({"history": h, "bench": b}, {**l1, **l2}, 2, CONF[:5])
    assert all(x in out.getvalue() for x in ("held out, bench", "lr, small+cf", RULES["cfr"], "calibration, bench", "cf_v2_diff_min")), out.getvalue()[-3000:]
    # lm_todo: a recognizer added later gets its clip scored again; a failure is not retried
    mk = lambda key, hs, ref=None: H.clip(key, hs, None, "", "", ref=ref)
    done = {"t:1": {H.sha("a b"): {}, H.sha("a c"): {}}, "t:3": {}}
    c1, c3 = mk("t:1", ["a b", "a c", "a d"]), mk("t:3", ["x", "y"])
    assert lm_todo([mk("t:1", ["a b", "a c"]), mk("t:2", ["a b", "a  b"]), c3], done) == [] and lm_todo([c1, c3], done) == [c1]
    done["t:1"]["error"] = "X"
    assert lm_todo([c1], done) == []
    # voices: a fifth recognizer, digits and fillers normalised away, an empty reference
    assert norm(A.words("Meet at 3pm on the 2nd, um, in 1999 with 105")) == tuple("meet at three pm on the second in nineteen ninety nine with one hundred five".split())
    old, RECS = RECS, RECS[:4] + ["new"]
    try:
        cs = [mk("h:1", ["the hat sat"] * 4 + ["The cat sat."], ("the", "cat", "sat")), mk("h:2", ["meet at three pm um"] * 3 + ["x", "meet at 3 pm"], ("meet", "at", "3", "pm")),
              mk("h:3", [""] * 4 + ["uh"], ()), mk("h:4", ["a"] * 5)]
        lm = {"h:1": {H.sha(t): {"nc": [x], "ctx": [x]} for t, x in (("the hat sat", -5.0), ("The cat sat.", -1.0))}}
        with contextlib.redirect_stdout(io.StringIO()): r = voices("t", cs, lm, ["new"])
    finally: RECS = old
    assert (r["v2 alone"], r["apple alone"], r["new alone"]) == ((3, 1), (5, 5), (1, 0)), r
    assert r["shipped v2+v3+ultra, pick"] == r["shipped v2+v3+ultra, perfect"] == (3, 1) and r["+new, pick"] == r["new for v3, pick"] == (2, 0), r
    assert r["+new, perfect"] == (0, 0) and set(r) >= {"new for ultra, perfect"}, r
    # forward: labelled after the cut from clip 80 (40 test), recorded after from 85 (35: scored); 3 unlabelled
    from datetime import datetime, timezone
    f, fl = synth(123, "f:")
    at = lambda i, n: f"2026-12-0{1 + 8 * (i >= n)}T00:00:00+0000"
    labels = {c["key"][2:]: {"text": " ".join(c["ref"]), "at": at(i, 80)} for i, c in enumerate(f[:120])}
    with contextlib.redirect_stdout(io.StringIO()):
        r = forward(f, fl, datetime(2026, 12, 5, tzinfo=timezone.utc), 2, labels, {c["key"][2:]: at(i, 85) for i, c in enumerate(f)})
    for S in ("v2, v3, ultra", "v2, v3, ultra, apple"):
        assert r[(S, "labelled after", "perfect")] <= r[(S, "labelled after", "lr, small+cf")] < r[(S, "labelled after", SHIP)], r
        assert (S, "recorded after", "rf, all+cf") in r
    boost_selftest()
    print("selftest ok")

def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd")
    p.add_argument("name", nargs="?", default="base")
    p.add_argument("--budget", type=float, default=480)
    p.add_argument("--lm", default="base")
    p.add_argument("--seeds", type=int, default=10)
    p.add_argument("--old", action="store_true")
    p.add_argument("--labels", action="store_true")
    p.add_argument("--forward", metavar="ISO-TIME")
    a = p.parse_args()
    warnings.filterwarnings("ignore")
    if a.cmd == "selftest": return selftest()
    try:
        if a.cmd == "lm": lm_run(a.name, a.budget)
        elif a.cmd == "report" and a.forward:
            from datetime import datetime
            rows, _ = A.history()
            forward(with_models(RECS, H.history_set), A.load(A.cache_dir("picker") / f"tok-{a.lm}.json"), datetime.fromisoformat(a.forward),
                    a.seeds, P.load_labels(P.labels_path()), {r["id"]: r.get("at") for r in rows})
        elif a.cmd == "report":
            sets = load_sets()
            if a.labels: print(f"hand labels: {P.apply_labels(sets['history (raw)'])} history clips use one as the reference")
            report(sets, A.load(A.cache_dir("picker") / f"tok-{a.lm}.json"), a.seeds, CONFIGS if a.old else CONF)
        elif a.cmd == "boost": boost_report()
        elif a.cmd == "voices":
            sets, lm = load_sets(), A.load(A.cache_dir("picker") / f"tok-{a.lm}.json")
            hist, new = sets["history (raw)"], [r for r in RECS if r not in SHIPPED + ["apple"]]
            for c in hist: c["ref"] = None  # hand labels only
            labelled = sum("text" in r for r in P.load_labels(P.labels_path()).values())
            print(f"recognizers {RECS}, new {new}; hand labels: {P.apply_labels(hist)} of {labelled} on clips every recognizer heard")
            voices("history, hand-labelled", hist, lm, new)
            voices("real-voice bench, boosted", sets["real voice (boosted)"], lm, new)
        else: p.error("unknown command")
    except Exception as e:  # never the message: it may quote a transcript
        sys.exit(f"error: {type(e).__name__} at lines {[f.lineno for f in traceback.extract_tb(e.__traceback__)]}")

if __name__ == "__main__":
    main()
