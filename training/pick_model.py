#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["numpy", "scikit-learn"]
# ///
"""#164: can a small trained model pick the hypothesis better than the LM argmax? Offline experiment.

One row per clip and distinct non-v2 hypothesis; the target is the word errors it saves over v2 against the silver
reference; a clip takes its best-scored candidate if the score clears a threshold, else v2. Cross-validation is
grouped by clip, the threshold is tuned inside each training fold, and the real-voice bench is never trained on.

PRIVACY: as hyp_picker.py. Prints counts, rates, scores and feature names only. Per-token LM scores are cached under
the history folder (asr-cache/picker/tok-*.json) keyed by a hash of the text; features and models stay in memory.

  pick_model.py selftest          invented data only
  pick_model.py lm base|v7 [--budget 480]   training/.venv/bin/python (mlx-lm); resumable, rerun until "done"
  pick_model.py report [--lm base] [--seeds 10]
"""
import argparse, difflib, random, statistics, sys, time, traceback, warnings
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import asr_compare as A
import hyp_picker as H

RECS = ["v2", "v3", "ultra", "apple"]  # RECS[0] is the default
FEATS = ["is_v3", "is_ultra", "is_apple", "support", "v2_support", "lm_d", "lm_nc_d", "lm_mean_d", "lm_min_d", "lm_best", "lm_gap",
         "ed_v2", "ed_v2_rel", "centr_d", "sup_c", "sup_v", "len_d", "n_words", "num_d", "screen_d", "vocab_d",
         "n_other", "n_filler", "n_number", "char_dist"]
GROUPS = {"recognizer": ["is_v3", "is_ultra", "is_apple"], "LM": ["lm_d", "lm_nc_d", "lm_mean_d", "lm_min_d", "lm_best", "lm_gap"],
          "agreement": ["support", "v2_support", "centr_d", "sup_c", "sup_v"], "screen": ["screen_d", "vocab_d"]}
SETS = {"lm+rec": ["lm_d", "is_v3", "is_ultra", "is_apple"],
        "small": ["lm_d", "lm_nc_d", "is_apple", "support", "v2_support", "centr_d", "n_other", "len_d"], "all": FEATS,
        **{f"no {g}": [f for f in FEATS if f not in fs] for g, fs in GROUPS.items()}}
GRID = {"lmm": (0, 1, 2, 3, 5, 8), "lr": (0, 0.1, 0.2, 0.3), None: (0, 0.1, 0.2, 0.3, 0.5)}  # lr: P(better) - 0.5; else errors saved
CONFIGS = [("lmm", "lm+rec"), ("lr", "lm+rec"), ("lr", "small"), ("lr", "all"), ("ridge", "all"), ("tree", "small"), ("tree", "all"),
           ("gbt", "small"), ("gbt", "all"), ("rf", "all")] + [("lr", f"no {g}") for g in GROUPS]

# ---- data ----

def with_models(models, fn):
    old, H.MODELS = H.MODELS, models
    try: return fn()
    finally: H.MODELS = old

def load_sets():
    return {"history (raw)": with_models(RECS, H.history_set), "real voice (raw)": with_models(RECS, lambda: H.bench_set("bench")),
            "real voice (boosted)": with_models(RECS, lambda: H.bench_set("bench", "boost")),
            "synthetic voice (boosted)": with_models(RECS[:3], lambda: H.bench_set("bench-synth", "boost"))}

def lm_run(name, budget):
    path = A.cache_dir("picker") / f"tok-{name}.json"
    done = A.load(path)
    todo = [c for cs in load_sets().values() for c in cs if c["key"] not in done and len({tuple(A.words(h)) for h in c["hyps"]}) > 1]
    if todo:
        score, start, errors = H.scorer(H.ADAPTER if name == "v7" else None), time.time(), Counter()
        for n, c in enumerate(todo):
            if time.time() - start > budget: break
            texts = list(dict.fromkeys(c["hyps"]))
            try:
                nc = score(H.EMPTY_CTX, texts, tokens=True)
                ctx = score(c["ctx"], texts, tokens=True) if c["ctx"] else nc
                done[c["key"]] = {H.sha(t): {"nc": [round(x, 3) for x in a], "ctx": [round(x, 3) for x in b]} for t, a, b in zip(texts, nc, ctx)}
            except Exception as e:  # never the message
                errors[type(e).__name__] += 1
                done[c["key"]] = {}
            if n % 20 == 19: A.save(path, done)
        A.save(path, done)
        left = sum(c["key"] not in done for c in todo)
        print(f"lm {name}: {len(done)} clips cached, {left} left, errors {dict(errors)}, {time.time() - start:.0f}s, peak MLX {A.peak_gb():.1f} GB")
        print("done" if not left else "more left: rerun")
    else: print("done")

# ---- candidates and features ----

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
        e = H.ed(d, w)
        f = dict(is_v3="v3" in rs, is_ultra="ultra" in rs, is_apple="apple" in rs, support=len(rs), v2_support=len(sup[d]),
                 lm_d=cl(st[w][0] - st[d][0]), lm_nc_d=cl(st[w][3] - st[d][3]), lm_mean_d=cl(st[w][1] - st[d][1], 5), lm_min_d=cl(st[w][2] - st[d][2]),
                 lm_best=st[w][0] >= max(x[0] for x in st.values()), lm_gap=cl(st[w][0] - max(x[0] for k, x in st.items() if k != w)),
                 ed_v2=min(e, 10), ed_v2_rel=e / max(1, len(d)), centr_d=cent(w) - cent(d), sup_c=frac(only_c, third), sup_v=frac(only_v, third),
                 len_d=cl(len(w) - len(d), 5), n_words=min(len(d), 60), num_d=sum(A.numberish(x) for x in only_c | only_v),
                 screen_d=frac(only_c, c["screen"]) - frac(only_v, c["screen"]), vocab_d=frac(only_c, c["vocab"]) - frac(only_v, c["vocab"]),
                 n_other=cls["other"], n_filler=cls["filler"], n_number=cls["number"],
                 char_dist=1 - difflib.SequenceMatcher(None, " ".join(d), " ".join(w)).ratio())
        out.append({"w": w, "recs": rs, "x": [float(f[k]) for k in FEATS], "lm": st[w][0] - st[d][0], "more": len(rs) - len(sup[d]), "cent": cent(w) - cent(d),
                    "delta": H.ed(c["ref"], d) - H.ed(c["ref"], w) if c.get("ref") else None})
    return d, out

def prepare(clips, S, lm):
    for c in clips: c["d"], c["cands"] = cands(c, S, lm)

# ---- fixed pickers: each returns the picked words ----

def best(c, key, thr):
    """The candidate with the highest key, if it clears thr; else v2."""
    if not c["cands"]: return c["d"]
    k = max(c["cands"], key=key)
    return k["w"] if key(k) > thr else c["d"]

def lm_pick(c, margin): return best(c, lambda k: k["lm"], margin)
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
    return min(GRID.get(kind, GRID[None]), key=lambda t: (sum(H.ed(c["ref"], pick(c, S[c["key"]], t)) for c in train), -t))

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
            "LM argmax, margin 0": lambda c: lm_pick(c, 0), "LM argmax, margin 1": lambda c: lm_pick(c, 1), "oracle": oracle}
    runs = {label: [{c["key"]: f(c) for c in sil}] for label, f in rows.items()}
    for kind, fs in configs:
        runs[f"{kind}, {fs}" if kind != "lmm" else "LM argmax, margin tuned in CV"] = [{**runs["v2 only"][0], **cv_picks(kind, SETS[fs], tr, s)} for s in range(seeds)]
    err = lambda c, p: H.ed(c["ref"], p[c["key"]])
    base, ref = runs["v2 only"][0], runs["LM argmax, margin 1"][0]
    rng = random.Random(0)
    print(f"{'picker':36} {'errs':>13} {'min-max':>9} {'trouble':>7} {'chg':>5} {'b/w vs v2':>10} {'vs LM m1':>8} {'95% over clips':>15} {'seeds <LM':>9}")
    for label, ps in runs.items():
        tot = [sum(err(c, p) for c in sil) for p in ps]
        m = lambda f: statistics.mean(f(p) for p in ps)
        diff = [statistics.mean(err(c, p) for p in ps) - err(c, ref) for c in sil]
        lo, hi = boot(diff, rng)
        print(f"{label:36} {statistics.mean(tot):7.1f} ±{statistics.pstdev(tot):4.1f} {min(tot):4}-{max(tot):<4} {m(lambda p: sum(err(c, p) for c in sil if c['trouble'])):7.1f} "
              f"{m(lambda p: sum(p[c['key']] != c['d'] for c in sil)):5.1f} {m(lambda p: sum(err(c, p) < err(c, base) for c in sil)):4.1f}/{m(lambda p: sum(err(c, p) > err(c, base) for c in sil)):<5.1f} "
              f"{sum(diff):+8.1f} [{lo:+6.1f},{hi:+6.1f}] {sum(t < sum(err(c, ref) for c in sil) for t in tot):4}/{len(tot)}")
    return runs

def test_table(title, train, test, seeds, configs):
    """Fit on every silver history clip (threshold from cross-validation there), score the held-out set."""
    tr = [c for c in train if c.get("ref") and c["cands"]]
    rows = {"v2 only": lambda c: c["d"], "consensus (closest to the others)": consensus, "LM argmax, margin 0": lambda c: lm_pick(c, 0),
            "LM argmax, margin 1": lambda c: lm_pick(c, 1), "oracle": oracle}
    runs, thrs = {label: [[f(c) for c in test]] for label, f in rows.items()}, {}
    for kind, fs in configs:
        label = f"{kind}, {fs}" if kind != "lmm" else "LM argmax, margin tuned on history"
        runs[label], thrs[label] = [], []
        for s in range(seeds if kind in ("gbt", "rf", "lr", "ridge", "tree", "lmm") else 1):
            thr, score = tune(kind, SETS[fs], tr, s), fit(kind, SETS[fs], tr, s)
            thrs[label].append(thr)
            runs[label].append([pick(c, score(c), thr) if c["cands"] else c["d"] for c in test])
    wer = lambda c, w: H.ed(c["ref"], w) / max(1, len(c["ref"]))
    per = {label: [statistics.mean(wer(c, p[i]) for p in ps) for i, c in enumerate(test)] for label, ps in runs.items()}
    words, rng = sum(len(c["ref"]) for c in test), random.Random(0)
    print(f"\n{title}: {len(test)} clips, {words} reference words, candidates differ on {sum(bool(c['cands']) for c in test)}. WER: mean per clip; "
          "cWER: all errors over all words; thr: the tuned thresholds across seeds")
    print(f"{'picker':36} {'WER%':>12} {'cWER%':>6} {'chg':>5} {'b/w vs v2':>10} {'b/w vs LM m1':>12} {'vs LM m1, points':>26} {'thr':>10}")
    for label, ps in runs.items():
        w = [100 * statistics.mean(wer(c, p[i]) for i, c in enumerate(test)) for p in ps]
        cw = 100 * statistics.mean(sum(H.ed(c["ref"], p[i]) for i, c in enumerate(test)) for p in ps) / words
        diff = [100 * (a - b) for a, b in zip(per[label], per["LM argmax, margin 1"])]
        bw = lambda other: f"{sum(a < b - 1e-9 for a, b in zip(per[label], per[other])):3}/{sum(a > b + 1e-9 for a, b in zip(per[label], per[other])):<3}"
        t = thrs.get(label)
        print(f"{label:36} {statistics.mean(w):6.1f} ±{statistics.pstdev(w):4.1f} {cw:6.1f} {statistics.mean(sum(x != c['d'] for x, c in zip(p, test)) for p in ps):5.1f} "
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
    ix = [FEATS.index(f) for f in SETS["small"]]
    t = model("tree", 0).fit(X[:, ix], np.clip(d, -3, 3))
    print("depth-3 tree on the small set (value: predicted errors saved over v2):\n" + export_text(t, feature_names=SETS["small"], decimals=2))

def report(sets, lm, seeds, configs=CONFIGS):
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
        for name, cs in tests:
            if len(cs[0]["hyps"]) >= len(S): test_table(f"held out, {name}", hist, cs, min(seeds, 5), configs[:10])

# ---- selftest ----

def selftest():
    """Invented clips: four recognizers garble words at different rates; the fourth is the worst but the fake LM likes
    its mistakes, so the LM argmax over-picks it and recognizer identity is worth learning."""
    rng = random.Random(2)
    pool = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo".split()
    def synth(n, tag):
        clips, lm = [], {}
        for i in range(n):
            truth = [rng.choice(pool) for _ in range(10)]
            hyps = [" ".join(w if rng.random() > p else w + s for w in truth) for p, s in ((0.10, "x"), (0.08, "x"), (0.06, "x"), (0.25, "y"))]
            c = H.clip(f"{tag}{i}", hyps, None, "", "", ref=tuple(truth), trouble=i % 5 == 0)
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
    assert tune("lmm", SETS["lm+rec"], tr, 0) in GRID["lmm"]
    print(f"synthetic: v2 {e2}, LM margin 1 {elm}, learned CV {cv}, oracle {eo}")
    import contextlib, io
    with contextlib.redirect_stdout(io.StringIO()) as out: report({"history": h, "bench": b}, {**l1, **l2}, 2, CONFIGS[:3])
    assert "held out, bench" in out.getvalue() and "lr, small" in out.getvalue()
    print("selftest ok")

def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd")
    p.add_argument("name", nargs="?", default="base")
    p.add_argument("--budget", type=float, default=480)
    p.add_argument("--lm", default="base")
    p.add_argument("--seeds", type=int, default=10)
    a = p.parse_args()
    warnings.filterwarnings("ignore")
    if a.cmd == "selftest": return selftest()
    try:
        if a.cmd == "lm": lm_run(a.name, a.budget)
        elif a.cmd == "report": report(load_sets(), A.load(A.cache_dir("picker") / f"tok-{a.lm}.json"), a.seeds)
        else: p.error("unknown command")
    except Exception as e:  # never the message: it may quote a transcript
        sys.exit(f"error: {type(e).__name__} at lines {[f.lineno for f in traceback.extract_tb(e.__traceback__)]}")

if __name__ == "__main__":
    main()
