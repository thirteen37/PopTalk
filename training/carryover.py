#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Would screen terms carried over from earlier presses have caught the words the owner corrected to? (#179) Counts
over the opt-in history; prints counts and rates only, never history text or bundle IDs.

  carryover.py --bench .build/release/PoptalkBench [--history FILE]...   (run outside the sandbox)
  carryover.py --selftest

Corrected words, as error_profile.py (#164) finds them: in a redictation pair, the second take's words absent from the
first take; in a typed correction, the user's words absent from the transcript; in a voice correction labelled
Corrected, the edit's words absent from the selection. Function words are left out.
Screen terms are `PoptalkBench --screen-terms`: `Pipeline.boostTerms(saved: [])` over the screen stored in each press's
prompt, so the extraction is the app's (the cursor isn't stored: taken as the end, which only reorders the 60-term cap).
A word is among a press's terms if it is a whole term ("kestrel" for "Kestrel", "fluidaudio" for "FluidAudio") or a
non-dictionary word of a phrase term.
Carry-over: the union of the terms of every press in the same app (or in any app) within W minutes before this one.
Cost, on dictations with no trouble signal: terms the carry-over adds per press, and how many could swap or recase a
word there (`applyBoosts` with every 1-3 word span proposed, `recaseTerms`) to a term the inserted text doesn't have.
Bench rows (no history) can't be measured: their cases have no earlier presses."""
import argparse
import glob
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import error_profile as ep  # noqa: E402

WINDOWS = (5, 15, 60)
SCREEN = re.compile(r'<screen app="([^"]*)" window="([^"]*)">\n(.*?)\n</screen>(?:\n<vocabulary>(.*?)</vocabulary>)?', re.S)


def unesc(s):
    return s.replace("&quot;", '"').replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&")


def split_screen(b):
    """Pipeline joins OCR and field text with "\\n", clipped to 3000 and 4000 characters: split back (scripts/replay.zsh)."""
    if len(b) <= 4000:
        return "", b
    p = next((i for i, c in enumerate(b) if c == "\n" and i <= 3000 and len(b) - i - 1 <= 4000), None)
    return (b[:p], b[p + 1:]) if p is not None else ("", b)


def press_rows(reqs):
    """One --screen-terms row per request whose prompt kept a screen block."""
    rows = {}
    for r in reqs.values():
        u = next((m.get("content") or "" for m in reversed(r.get("messages") or []) if m.get("role") == "user"), "")
        if m := SCREEN.search(u):
            ocr, ax = split_screen(unesc(m.group(3)))
            rows[r["id"]] = {"id": r["id"], "app": unesc(m.group(1)), "window": unesc(m.group(2)), "ax": ax, "ocr": ocr,
                             "vocabulary": [unesc(v) for v in (m.group(4) or "").split(", ") if v]}
    return rows


def dictionary(w):
    return w in ep.DICT or ep.wc.stem(w) in ep.DICT


def keys(terms):
    """The words that count as among `terms`: whole terms squashed, and non-dictionary words of phrase terms."""
    out = set()
    for t in terms:
        ws = ep.norms(t)
        out.add("".join(ws))
        if len(ws) > 1:
            out.update(w for w in ws if not dictionary(w) and w not in ep.wc.FUNCTION)
    out.discard("")
    return out


def targets(ds, reqs, events):
    """(dictation id, corrected word, source) for each corrected word."""
    out, seen, typed = [], set(), {}
    for e in events:
        t = e.get("type")
        if t == "redictation" and (e["id"], e.get("by")) not in seen:
            seen.add((e["id"], e.get("by")))
            a, b = ds.get(e["id"]), reqs.get(e.get("by"))
            if a and b:
                A, B = a["tw"], ep.norms(b.get("transcript"))
                out += [(e["id"], B[j], "redictation") for _, _, _, j1, j2 in ep.ops(A, B) for j in range(j1, j2)
                        if B[j] not in ep.wc.FUNCTION]
        elif t == "typedCorrection" and e["id"] in ds and ep.ts(e.get("at")) >= ep.ts(typed.get(e["id"], {}).get("at")):
            typed[e["id"]] = e
        elif t == "correction" and e["id"] in ds and (b := reqs.get(e.get("by"))) and b.get("outcome") == "Corrected":
            sel = set(ep.norms(b.get("selection")))
            out += [(e["id"], w, "voice correction") for w in ep.norms(b.get("text")) if w not in sel and w not in ep.wc.FUNCTION]
    for i, e in typed.items():
        d = ds[i]
        said, U = set(d["tw"]), ep.norms(e.get("text"))
        out += [(i, U[j], "typed correction") for _, _, _, j1, j2 in ep.ops(d["xw"], U) for j in range(j1, j2)
                if U[j] not in said and U[j] not in ep.wc.FUNCTION]
    return out


def earlier(reqs, at, bundle, minutes, same_app):
    return [r for r in reqs.values() if at - minutes * 60 <= ep.ts(r.get("at")) < at
            and (not same_app or r.get("bundleID") == bundle)]


def carry(reqs, terms, r, minutes, same_app):
    """Term texts (lowercased key -> text) of earlier presses in the window."""
    out = {}
    for e in earlier(reqs, ep.ts(r.get("at")), r.get("bundleID"), minutes, same_app):
        for t in terms.get(e["id"], []):
            out.setdefault(t.lower(), t)
    return out


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(len(xs) * p))] if xs else 0


def rate(k, n):
    return f"{k} ({100 * k / n:.0f}%)" if n else "0"


def hit_table(ds, reqs, events, rows, terms):
    """Corrected words found at the press and with the carry-over, by source."""
    ts = targets(ds, reqs, events)
    screen_words = {i: set(ep.norms(r["ocr"] + "\n" + r["ax"])) for i, r in rows.items()}
    recorded = {i: keys(r.get("boost") or []) for i, r in reqs.items()}
    tkeys = {i: keys(t) for i, t in terms.items()}
    cols = ["source", "words", "dictionary words", "press: screen text", "press: terms", "press: recorded boost"]
    cols += [f"{'same app' if s else 'any app'} {m} min: {k}" for k in ("terms", "screen text") for s in (True, False) for m in WINDOWS]
    groups = {"all": ts}
    for src in ("redictation", "typed correction", "voice correction"):
        groups[src] = [t for t in ts if t[2] == src]
    groups["all, not dictionary words"] = [t for t in ts if not dictionary(t[1])]
    groups["redictation, current config"] = [t for t in ts if t[2] == "redictation" and ds[t[0]]["cur"]]
    out = []
    for g, xs in groups.items():
        n = len(xs)
        row = [g, n, sum(dictionary(w) for _, w, _ in xs),
               rate(sum(w in screen_words.get(i, ()) for i, w, _ in xs), n),
               rate(sum(w in tkeys.get(i, ()) for i, w, _ in xs), n),
               rate(sum(w in recorded.get(i, ()) for i, w, _ in xs), n)]
        for k in ("terms", "screen text"):
            for s in (True, False):
                for m in WINDOWS:
                    c = 0
                    for i, w, _ in xs:
                        r = ds[i]["r"]
                        prior = [e["id"] for e in earlier(reqs, ep.ts(r.get("at")), r.get("bundleID"), m, s)] + [i]
                        pool = tkeys if k == "terms" else screen_words
                        c += any(w in pool.get(p, ()) for p in prior)
                    row.append(rate(c, n))
        out.append(row)
    return cols, out


def untroubled(ds):
    return [d for d in ds.values() if not d["sig"] and not d["inferred"] and d["r"].get("rawTranscript")]


def cost_rows(ds, reqs, rows, terms):
    """--screen-terms rows for untroubled dictations, each with the press terms and every term any carry-over adds."""
    out = []
    for d in untroubled(ds):
        i = d["r"]["id"]
        if i not in rows:
            continue
        extra = carry(reqs, terms, d["r"], max(WINDOWS), False)
        out.append(rows[i] | {"raw": d["r"]["rawTranscript"], "transcript": d["r"].get("transcript") or "",
                              "terms": sorted(set(terms.get(i, [])) | set(extra.values()))})
    return out


def in_text(term, text):
    """The term's words appear together in `text` (case-insensitive), or as one word."""
    tw, xw = ep.norms(term), ep.norms(text)
    return bool(tw) and ("".join(tw) in xw or any(xw[k:k + len(tw)] == tw for k in range(len(xw))))


def cost_table(ds, reqs, terms, judged):
    """Per window: added terms per press, and dictations where an added term could swap or recase a word to a term the
    inserted text doesn't have. `judged`: id -> {swaps, recases} from --screen-terms."""
    cols = ["carry-over", "dictations", "added terms p50", "p90", "mean", "could swap (boost)", "false swaps / dictation",
            "recase changes", "recase not in text"]
    out = []
    xs = [d for d in untroubled(ds) if d["r"]["id"] in judged]
    n = len(xs)
    # Today: the press's own terms, for scale.
    sw = [sum(t in judged[d["r"]["id"]]["swaps"] and not in_text(t, d["r"].get("text") or "") for t in terms.get(d["r"]["id"], []))
          for d in xs]
    out.append(["press terms only (today)", n, pct([len(terms.get(d["r"]["id"], [])) for d in xs], .5),
                pct([len(terms.get(d["r"]["id"], [])) for d in xs], .9),
                f"{sum(len(terms.get(d['r']['id'], [])) for d in xs) / max(n, 1):.1f}", rate(sum(k > 0 for k in sw), n),
                f"{sum(sw) / max(n, 1):.2f}", "", ""])
    for s in (True, False):
        for m in WINDOWS:
            added, sw, rc, rc_bad = [], [], 0, 0
            for d in xs:
                i, text = d["r"]["id"], d["r"].get("text") or ""
                own = {t.lower() for t in terms.get(i, [])} | {t.lower() for t in d["r"].get("boost") or []}
                extra = [t for k, t in carry(reqs, terms, d["r"], m, s).items() if k not in own]
                added.append(len(extra))
                sw.append(sum(t in judged[i]["swaps"] and not in_text(t, text) for t in extra))
                rec = [t for t in extra if t in judged[i]["recases"]]
                rc += bool(rec)
                rc_bad += any(t not in text for t in rec)
            out.append([f"{'same app' if s else 'any app'}, {m} min", n, pct(added, .5), pct(added, .9),
                        f"{sum(added) / max(n, 1):.1f}", rate(sum(k > 0 for k in sw), n), f"{sum(sw) / max(n, 1):.2f}",
                        rate(rc, n), rate(rc_bad, n)])
    return cols, out


def bench(exe, rows, tmp):
    """PoptalkBench --screen-terms over rows, in the private temp dir; returns its lines by id."""
    src, dst = os.path.join(tmp, "in.jsonl"), os.path.join(tmp, "out.jsonl")
    with open(src, "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in rows)
    with open(dst, "w") as f:
        subprocess.run([exe, "--screen-terms", src], stdout=f, check=True)
    return {o["id"]: o for o in map(json.loads, open(dst))}


def report(reqs, events, exe):
    ds = ep.prepare(reqs, events)
    rows = press_rows(reqs)
    tmp = tempfile.mkdtemp(prefix="poptalk-carryover-")
    os.chmod(tmp, 0o700)
    try:
        terms = {i: o["screen"] for i, o in bench(exe, rows.values(), tmp).items()}
        print(f"requests {len(reqs)}, with a screen block {len(rows)}, dictations {len(ds)}; "
              f"screen terms per press p50 {pct([len(t) for t in terms.values()], .5)}, p90 {pct([len(t) for t in terms.values()], .9)}")
        ep.show("1. Corrected words among screen terms (press, then press or earlier presses in the window)",
                *hit_table(ds, reqs, events, rows, terms))
        judged = bench(exe, cost_rows(ds, reqs, rows, terms), tmp)
        ep.show("2. Cost on dictations with no trouble signal", *cost_table(ds, reqs, terms, judged))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def selftest():
    def req(i, sec, app, transcript, **kw):
        return {"type": "request", "id": i, "at": f"2026-01-01T10:{sec // 60:02}:{sec % 60:02}Z", "bundleID": app,
                "rawTranscript": transcript, "transcript": transcript, "text": transcript, "action": "insert",
                "model": "adapters/gemma-4-e2b-poptalk-v7", "speechModel": "v2", "outcome": "Dictated"} | kw
    scr = lambda s: [{"role": "user", "content": f'<screen app="A" window="W">\n{s}\n</screen>\n<transcript>x</transcript>'}]
    rs = [req("p", 0, "a", "earlier press", messages=scr("Kestrel &amp; Fernhill")),
          req("q", 30, "b", "other app", messages=scr("Quillon")),
          req("d", 200, "a", "ping kestral and quill on", messages=scr("nothing here")),
          req("e", 220, "a", "ping kestrel and quillon"),
          req("f", 1000, "a", "all good here", messages=scr("Zed"))]
    ev = [{"type": "redictation", "id": "d", "by": "e", "at": "2026-01-01T10:03:40Z"}]
    reqs = {r["id"]: r for r in rs}
    ds = ep.prepare(reqs, ev)
    rows = press_rows(reqs)
    assert rows["p"]["ax"] == "Kestrel & Fernhill" and "e" not in rows
    assert split_screen("a" * 3000 + "\n" + "b" * 1500) == ("a" * 3000, "b" * 1500)
    assert sorted(w for _, w, _ in targets(ds, reqs, ev)) == ["kestrel", "quillon"]
    assert keys(["Yarrowly Freight", "FluidAudio"]) == {"yarrowlyfreight", "yarrowly", "fluidaudio"}
    terms = {"p": ["Kestrel", "Fernhill"], "q": ["Quillon"], "d": [], "f": ["Zed"]}
    _, t = hit_table(ds, reqs, ev, rows, terms)
    allrow = dict(zip(hit_table(ds, reqs, ev, rows, terms)[0], t[0]))
    assert allrow["press: terms"] == "0 (0%)" and allrow["same app 5 min: terms"] == "1 (50%)"
    assert allrow["any app 5 min: terms"] == "2 (100%)" and allrow["same app 5 min: screen text"] == "1 (50%)"
    # f is the untroubled dictation: 60 min, same app, it carries Kestrel and Fernhill.
    cr = {r["id"]: r for r in cost_rows(ds, reqs, rows, terms)}
    assert sorted(cr) == ["f", "p", "q"] and cr["f"]["terms"] == ["Fernhill", "Kestrel", "Quillon", "Zed"]
    none = {"swaps": [], "recases": []}
    _, c = cost_table(ds, reqs, terms, {"p": none, "q": none, "f": {"swaps": ["Kestrel"], "recases": ["Fernhill"]}})
    assert c[3][4] == "0.7" and c[3][5] == "1 (33%)" and c[3][7] == "1 (33%)" and c[2][4] == "0.0"  # same app 60 min: 2 for f
    assert c[6][4] == "1.7"  # any app 60 min: f also gets Quillon, q gets Kestrel and Fernhill
    assert in_text("Fluid Audio", "use fluidaudio now") and in_text("Q3 OKRs", "the q3 okrs") and not in_text("art", "start")
    print("carryover self-test ok")


def main():
    sys.excepthook = lambda t, e, tb: print(  # a message could quote history text
        f"error: {t.__name__} at lines {[ln for _, ln in traceback.walk_tb(tb)]}", file=sys.stderr)
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--history", action="append", help="history JSONL file (repeatable)")
    ap.add_argument("--bench", default=".build/release/PoptalkBench")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        return selftest()
    home = os.path.expanduser("~/Library")
    paths = args.history or (glob.glob(f"{home}/Application Support/Poptalk/history/history.jsonl")
                             + glob.glob(f"{home}/Mobile Documents/com~apple~CloudDocs/PopTalk/history/history-*.jsonl"))
    if not paths:
        sys.exit("No history files found.")
    print(f"history files: {len(paths)}")
    report(*ep.load(paths), args.bench)


if __name__ == "__main__":
    main()
