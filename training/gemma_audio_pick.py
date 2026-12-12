#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11,<3.13"
# dependencies = ["mlx-vlm==0.8.4", "numpy"]
# ///
"""#229: Gemma 4 E2B hearing the audio, as a fallback when the recognizers disagree. Offline experiment (mlx-vlm,
the instruct 4-bit from the HF cache with its audio tower; mlx-vlm 0.8.4 has the #903 audio fixes).

  choose   score each distinct candidate as log P(candidate + end of turn | prompt, terms, audio), summed over its
           tokens; the prompt and audio are prefilled once and their KV cache restored for every candidate
  correct  the audio, the numbered candidates and the terms; greedy, capped at 1.5x the longest candidate's tokens,
           stops at the end of turn; flags runaway (hit the cap) and empty output

Only clips whose candidates differ in words (the fallback's case); --all for every one.

  gemma_audio_pick.py --history [--limit N]
      the gold labels (history/pick-labels.jsonl, training/pick_label.py) joined to their history records. Candidates:
      the record's own (.candidates, live) or, before the app stored them, the replay-audio caches (v2 boosted and the
      pick, scripts/replay-audio.zsh) plus the offline raw v3/ultra hypotheses (asr_compare.py). Terms: .boost plus
      the prompt's vocabulary. Out: <history>/gemma-audio-pick/<time>.jsonl (mode 600).
  gemma_audio_pick.py --audio-dir bench/audio-real --filter 's-*' --bench-json A.json [B.json ...] [--limit N]
      bench cases with DIR/<id>.wav. PoptalkBench records only the default recognizer's text (speech.boosted) and the
      pick's (speech.pick.text), so each file adds its speechModel's boosted text and its pick; pass a --pick run plus
      --provider raw runs of the other models to get every candidate. Reference: the case's transcript or speak (what
      was said; `written` is the cleaned-up text). Out: training/out/gemma-audio-pick-<dir>-<time>.jsonl.
  gemma_audio_pick.py --report OUT.jsonl      the summary again, from a run's output

Prints counts, rates and timings only; --show prints transcripts, for a person debugging locally (never in logs).
Run outside the sandbox, with no other GPU job.
"""
import argparse, fnmatch, json, math, os, statistics, sys, time, traceback, warnings
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import asr_compare as A
import pick_label as PL

MODEL = "mlx-community/gemma-4-e2b-it-4bit"
BUCKETS = ("<15", "15-20", "20-25", "25+")
MAX_TERMS = 40
MODES = ("v2", "pick", "choose", "correct", "oracle")

# ---- pure helpers ----

def edits(ref, hyp): return A.align(A.words(ref), A.words(hyp))[0]

def snr_db(x, sr=16000, frame=0.02):
    """10th-percentile 20 ms frame RMS against the 95th, in dB; None for under two frames."""
    import numpy as np
    n = int(sr * frame)
    k = len(x) // n
    if k < 2: return None
    rms = np.sqrt(np.mean(np.square(np.asarray(x[:k * n], np.float64).reshape(k, n)), axis=1))
    lo, hi = np.percentile(rms, [10, 95])
    return float(20 * math.log10(max(hi, 1e-9) / max(lo, 1e-9)))

def bucket(db): return "?" if db is None else "<15" if db < 15 else "15-20" if db < 20 else "20-25" if db < 25 else "25+"

def distinct(cands):
    """[(name, text)] -> [(names, text)], one per word sequence, first text kept, in order."""
    groups = {}
    for name, text in cands: groups.setdefault(tuple(A.words(text)), ([], text))[0].append(name)
    return [(names, text) for names, text in groups.values()]

def _cand_words(cands): return {w for t in cands for w in A.words(t)}

def missing(cands, ref): return len(set(A.words(ref)) - _cand_words(cands))

def recovered(out, cands, ref):
    """Reference words no candidate has that the output has (distinct words)."""
    return len((set(A.words(ref)) - _cand_words(cands)) & set(A.words(out)))

def invented(out, cands, ref):
    """Output words in no candidate and not in the reference (distinct words)."""
    return len(set(A.words(out)) - _cand_words(cands) - set(A.words(ref)))

def choose_prompt(terms):
    return "Transcribe the audio exactly." + (f"\nTerms: {', '.join(terms[:MAX_TERMS])}" if terms else "") + "\n"

def correct_prompt(texts, terms):
    return ("Speech recognizers heard this audio as:\n" + "".join(f"{i}. {t}\n" for i, t in enumerate(texts, 1))
            + (f"Terms: {', '.join(terms[:MAX_TERMS])}\n" if terms else "")
            + "They may mishear names. Listen and write exactly what was said. Reply with the transcript only.\n")

# ---- inputs ----

def replay_picked():
    """{id: (model, text)}: the pick, from the last scripts/replay-audio.zsh run's pick-on file."""
    f = A.CACHE / "replay-audio" / "out-on.jsonl"
    rows = (json.loads(l) for l in (f.read_text().splitlines() if f.exists() else []) if l.strip())
    return {o["id"]: (o.get("picked") or "v2", o["transcript"]) for o in rows if o.get("transcript") is not None and not o.get("vadSkipped")}

def history_items(skips):
    rows = {r["id"]: r for r in A.history()[0]}
    off, on = PL.replay_boosted(), replay_picked()
    raw = {m: A.load(A.CACHE / "hist" / f"{A.stem(m)}.json") for m in ("v3", "ultra")}
    for i, lab in PL.load_labels(PL.labels_path()).items():
        r = rows.get(i)
        if "text" not in lab or r is None: skips["no label or record"] += 1; continue
        if r.get("candidates"):
            cands = [(c["model"], c["transcript"]) for c in r["candidates"]]
            v2 = next((t for m, t in cands if m == "v2"), cands[0][1])
            pick = next((c["transcript"] for c in r["candidates"] if c.get("picked")), r.get("transcript") or v2)
            src = "live"
        elif i in off and i in on:
            pm, pick = on[i]
            # ponytail: the unpicked v3/ultra are their raw (unboosted) offline hypotheses; the app's were boosted
            cands = [("v2", off[i]), (pm, pick)] + [(f"{m}-raw", raw[m][i]["hyp"]) for m in raw
                                                     if m != pm and (raw[m].get(i) or {}).get("hyp") is not None]
            v2, src = off[i], "replay"
        else: skips["no candidates"] += 1; continue
        yield {"id": i, "src": src, "audio": A.HIST / r["audio"], "ref": lab["text"], "cands": cands, "v2": v2, "pick": pick,
               "terms": A.hist_prompt(r) or []}

def bench_items(audio_dir, glob, jsons, skips):
    per = {}
    for f in jsons:
        rep = json.loads(Path(f).read_text())
        prov = rep.get("provider") or {}
        if Path(prov.get("audioDir") or "").name != audio_dir.name: print(f"warning: {Path(f).name} ran on audio {prov.get('audioDir')}")
        m = prov.get("speechModel") or "v2"
        m = "v2" if m == "best" else m  # best: speech.boosted is v2's
        for c in rep["cases"]:
            s = ((c.get("runs") or [{}])[0] or {}).get("speech")
            if not s: continue
            d = per.setdefault(c["id"], {"cands": {}, "pick": None})
            d["cands"].setdefault(m, s["boosted"])
            if s.get("pick") and s["pick"].get("text") is not None:
                d["cands"].setdefault(s["pick"]["picked"], s["pick"]["text"])
                d["pick"] = d["pick"] or s["pick"]["text"]
    for c in (json.loads(l) for l in (A.MAIN / "bench/cases.jsonl").read_text().splitlines() if l.strip()):
        if not fnmatch.fnmatch(c["id"], glob) or not (audio_dir / f"{c['id']}.wav").exists(): continue
        d = per.get(c["id"])
        if not d: skips["not in --bench-json"] += 1; continue
        cands = list(d["cands"].items())
        v2 = d["cands"].get("v2", cands[0][1])
        yield {"id": c["id"], "src": "bench", "audio": audio_dir / f"{c['id']}.wav", "ref": c.get("transcript") or c["speak"],
               "cands": cands, "v2": v2, "pick": d["pick"] or v2, "terms": A.bench_prompt(c) or []}

# ---- the model ----

class Gemma:
    def __init__(self, repo=MODEL):
        import mlx.core as mx
        from mlx_vlm import load
        from mlx_vlm.prompt_utils import apply_chat_template
        from mlx_vlm.utils import prepare_inputs
        from mlx_vlm.models.gemma4.gemma4 import masked_scatter
        self.mx, self._template, self._prepare, self._scatter = mx, apply_chat_template, prepare_inputs, masked_scatter
        self.model, self.proc = load(repo)
        assert self.model.audio_tower is not None, "no audio tower: not the full checkpoint"
        self.lm, self.tok = self.model.language_model, self.proc.tokenizer
        self.eot = self.tok.convert_tokens_to_ids("<turn|>")
        eos = getattr(self.model.config, "eos_token_id", None) or []
        self.stop = {self.eot, *(eos if isinstance(eos, list) else [eos])}

    def inputs(self, text, wave):
        p = self._template(self.proc, self.model.config, text, num_audios=1)
        return self._prepare(self.proc, audio=[wave], prompts=[p])

    def encode(self, inp):
        """Audio soft tokens, projected into the language model's space."""
        mx = self.mx
        enc, _ = self.model.audio_tower(inp["input_features"], ~inp["input_features_mask"].astype(mx.bool_))
        feats = self.model.embed_audio(enc)
        mx.eval(feats)
        return feats

    def prefill(self, ids, feats, cache=None):
        """Logits after the last prompt token, and the cache holding the prompt."""
        mx = self.mx
        e = self.model.get_input_embeddings(input_ids=ids)  # no audio given: text embeddings, per-layer inputs with audio zeroed
        mask = mx.broadcast_to(mx.expand_dims(ids == self.model.config.audio_token_id, -1), e.inputs_embeds.shape)
        emb = self._scatter(e.inputs_embeds, mask, feats.astype(e.inputs_embeds.dtype))
        cache = cache if cache is not None else self.model.make_cache()
        logits = self.lm(inputs_embeds=emb, per_layer_inputs=e.per_layer_inputs, cache=cache).logits[:, -1]
        mx.eval(logits)
        return logits, cache

    def snapshot(self, cache):
        s = [(c.state, c.meta_state) for c in cache]
        self.mx.eval([x for st, _ in s for x in st if x is not None])
        return s

    def restore(self, snap):
        cache = self.model.make_cache()
        for c, (st, meta) in zip(cache, snap):
            c.state = st
            if meta: c.meta_state = meta
        return cache

    def tokens(self, text): return self.tok.encode(text, add_special_tokens=False)

    def logp(self, last, cache, toks):
        """Sum of log P(toks), the first predicted by `last`, the rest by feeding toks[:-1] through `cache`."""
        mx = self.mx
        rows = [last]
        if len(toks) > 1: rows.append(self.lm(mx.array([toks[:-1]]), cache=cache).logits[0])
        return self.lp_sum(mx.concatenate(rows), toks)

    def lp_sum(self, logits, toks):
        """Sum over i of log P(toks[i]) under logits row i."""
        mx = self.mx
        x = logits.astype(mx.float32)
        x = x - mx.logsumexp(x, axis=-1, keepdims=True)
        return float(mx.sum(x[mx.arange(len(toks)), mx.array(toks)]))

    def greedy(self, last, cache, cap):
        """(text, stopped at the end of turn)."""
        mx, out = self.mx, []
        for _ in range(cap):
            t = int(mx.argmax(last, axis=-1).item())
            if t in self.stop: return self.tok.decode(out).strip(), True
            out.append(t)
            last = self.lm(mx.array([[t]]), cache=cache).logits[:, -1]
        return self.tok.decode(out).strip(), False

# ---- the run ----

def run_item(g, it, kv_check=False):
    wave = A.pcm(it["audio"])
    groups = distinct(it["cands"])
    texts = [t for _, t in groups]
    lat = {}
    t0 = time.perf_counter()
    inp = g.inputs(choose_prompt(it["terms"]), wave)
    feats = g.encode(inp)
    lat["encode"] = time.perf_counter() - t0
    # choose: one prefill, the cache restored per candidate
    t0 = time.perf_counter()
    last, cache = g.prefill(inp["input_ids"], feats)
    snap = g.snapshot(cache)
    toks = [g.tokens(t) + [g.eot] for t in texts]
    scores = [g.logp(last, g.restore(snap), tk) for tk in toks]
    best = max(range(len(texts)), key=scores.__getitem__)
    lat["choose"] = time.perf_counter() - t0
    # the last candidate again through the prefill's own cache (restore never touches it): must match exactly
    kv = abs(g.logp(last, cache, toks[-1]) - scores[-1]) if kv_check else None
    # correct
    t0 = time.perf_counter()
    inp2 = g.inputs(correct_prompt(texts, it["terms"]), wave)
    cap = max(8, math.ceil(1.5 * max(len(tk) - 1 for tk in toks)))
    last2, cache2 = g.prefill(inp2["input_ids"], feats)
    out, stopped = g.greedy(last2, cache2, cap)
    lat["correct"] = time.perf_counter() - t0
    db = snr_db(wave)
    hyp = {"v2": it["v2"], "pick": it["pick"], "choose": texts[best], "correct": out}
    errs = {k: edits(it["ref"], v) for k, v in hyp.items()}
    errs["oracle"] = min(edits(it["ref"], t) for t in texts)
    return {"id": it["id"], "src": it["src"], "snr": db, "bucket": bucket(db), "dur": len(wave) / 16000,
            "refWords": len(A.words(it["ref"])), "distinct": len(texts), "terms": len(it["terms"][:MAX_TERMS]),
            "promptTokens": [int(inp["input_ids"].shape[1]), int(inp2["input_ids"].shape[1])], "cap": cap,
            "errs": errs, "missing": missing(texts, it["ref"]),
            "recovered": {k: recovered(hyp[k], texts, it["ref"]) for k in ("choose", "correct")},
            "invented": {k: invented(hyp[k], texts, it["ref"]) for k in ("choose", "correct")},
            "runaway": not stopped, "empty": not A.words(out), "lat": lat, "kvDiff": kv,
            "ref": it["ref"], "cands": [[n, t] for n, t in groups], "scores": scores, **hyp}

def summary(recs, peak=None):
    print(f"\n{'snr':6} {'n':>4} {'words':>6} | word errors: " + " ".join(f"{m:>7}" for m in MODES)
          + " | vs pick better/worse: choose correct | missing rec(correct) inv(correct) | runaway empty")
    for b in ("all", *BUCKETS, "?"):
        rs = [r for r in recs if b == "all" or r["bucket"] == b]
        if not rs: continue
        e = {m: sum(r["errs"][m] for r in rs) for m in MODES}
        bw = {m: (sum(r["errs"][m] < r["errs"]["pick"] for r in rs), sum(r["errs"][m] > r["errs"]["pick"] for r in rs)) for m in ("choose", "correct")}
        print(f"{b:6} {len(rs):4} {sum(r['refWords'] for r in rs):6} | {'':12} " + " ".join(f"{e[m]:7}" for m in MODES)
              + f" | {'':14} {bw['choose'][0]:3}/{bw['choose'][1]:<3} {bw['correct'][0]:3}/{bw['correct'][1]:<3}"
              + f" | {sum(r['missing'] for r in rs):7} {sum(r['recovered']['correct'] for r in rs):12} {sum(r['invented']['correct'] for r in rs):12}"
              + f" | {sum(r['runaway'] for r in rs):7} {sum(r['empty'] for r in rs):5}")
    words = sum(r["refWords"] for r in recs) or 1
    print("WER%: " + ", ".join(f"{m} {100 * sum(r['errs'][m] for r in recs) / words:.1f}" for m in MODES)
          + f"; choose recovered {sum(r['recovered']['choose'] for r in recs)}, invented {sum(r['invented']['choose'] for r in recs)} (0 by design)")
    def q(xs, p): return sorted(xs)[min(len(xs) - 1, int(p * len(xs)))]
    for k in ("encode", "choose", "correct"):
        xs = [r["lat"][k] for r in recs]
        print(f"latency {k:8} median {statistics.median(xs):.3f}s  p90 {q(xs, .9):.3f}s  max {max(xs):.3f}s")
    print(f"audio median {statistics.median(r['dur'] for r in recs):.1f}s; prompt tokens median choose "
          f"{statistics.median(r['promptTokens'][0] for r in recs):.0f}, correct {statistics.median(r['promptTokens'][1] for r in recs):.0f}"
          + (f"; peak memory {peak:.2f} GB" if peak else ""))
    kv = [r["kvDiff"] for r in recs if r.get("kvDiff") is not None]
    if kv: print(f"KV reuse check: |restored - prefill cache| log P of a candidate {max(kv):.4f} nats")

def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--history", action="store_true")
    p.add_argument("--audio-dir", type=Path)
    p.add_argument("--filter", default="s-*")
    p.add_argument("--bench-json", nargs="+", default=[])
    p.add_argument("--report", type=Path, help="print the summary of an earlier run's output")
    p.add_argument("--limit", type=int)
    p.add_argument("--all", action="store_true", help="also clips whose candidates agree")
    p.add_argument("--show", action="store_true", help="print transcripts (local debugging only)")
    a = p.parse_args()
    if a.report: return summary([json.loads(l) for l in a.report.read_text().splitlines() if l.strip()])
    if a.history == bool(a.audio_dir): p.error("give --history or --audio-dir")
    if a.audio_dir and not a.bench_json: p.error("--audio-dir needs --bench-json (the recognizers' texts)")
    os.umask(0o077)
    warnings.filterwarnings("ignore")
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    stamp, skips = time.strftime("%Y%m%d-%H%M%S"), {"no label or record": 0, "no candidates": 0, "not in --bench-json": 0, "candidates agree": 0}
    try:
        if a.history:
            items, out = history_items(skips), A.HIST / "gemma-audio-pick" / f"{stamp}.jsonl"
        else:
            items = bench_items(a.audio_dir.resolve(), a.filter, a.bench_json, skips)
            out = Path(__file__).resolve().parent / "out" / f"gemma-audio-pick-{a.audio_dir.name}-{stamp}.jsonl"
        out.parent.mkdir(parents=True, exist_ok=True)
        os.chmod(out.parent, 0o700)
        t0 = time.time()
        g = Gemma()
        print(f"loaded {MODEL} in {time.time() - t0:.1f}s")
        g.mx.reset_peak_memory()
        recs = []
        with out.open("w") as f:
            for it in items:
                if a.limit and len(recs) >= a.limit: break
                if len(distinct(it["cands"])) < 2 and not a.all: skips["candidates agree"] += 1; continue
                r = run_item(g, it, kv_check=not recs)
                recs.append(r)
                f.write(json.dumps(r) + "\n"); f.flush()
                if a.show: print(json.dumps({k: r[k] for k in ("id", "ref", "cands", "scores", "v2", "pick", "choose", "correct")}, indent=1))
                if len(recs) % 25 == 0: print(f"{len(recs)} items, {time.time() - t0:.0f}s", flush=True)
        srcs = {s: sum(r["src"] == s for r in recs) for s in dict.fromkeys(r["src"] for r in recs)}
        print(f"{len(recs)} items ({', '.join(f'{k} {v}' for k, v in srcs.items())}); skipped: "
              + (", ".join(f"{k} {v}" for k, v in skips.items() if v) or "none") + f"; out {out.name} in {out.parent}")
        if recs: summary(recs, g.mx.get_peak_memory() / 1e9)
    except KeyboardInterrupt: print()
    except Exception as e:  # never the message: it may quote a transcript
        if a.show: raise
        sys.exit(f"error: {type(e).__name__} at lines {[f.lineno for f in traceback.extract_tb(e.__traceback__)]}")

if __name__ == "__main__":
    main()
