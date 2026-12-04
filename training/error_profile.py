#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Where real dictations go wrong, by stage (#164): counts over the opt-in history. Prints counts, rates, lengths,
model and app-class names only, never history text; an exception prints its type and line numbers, not its message.

  error_profile.py [--history FILE]...   (default: this Mac's history and every Mac's synced file; run outside the sandbox)
  error_profile.py --selftest

A dictation is an inserted request with no selection. Trouble signals are the event lines about it: undo,
redictation, typedCorrection, correction (a voice edit of the inserted text). Columns: `all`, and `current` for the
default config (CURRENT). Words are compared lowercased, without punctuation (as SpeechMetrics.words).
Tables: 1 trouble rate, 2 what the stages did, 3 redictation pairs, 4 typed corrections, 5 undo, 6 cleanup's changes
in word_changes.py's buckets.
ponytail: stage attribution asks "is the word anywhere in the raw transcript / screen", not "at that spot"; align
all three texts if short common words make that too generous."""
import argparse
import difflib
import glob
import html
import json
import os
import re
import statistics
import sys
import traceback
from collections import Counter
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import word_changes as wc  # noqa: E402

CURRENT = ("gemma-4-e2b-poptalk-v7", "v2")
TERMINALS = {"com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty",  # Terminal.swift
             "com.github.wez.wezterm", "org.alacritty", "io.alacritty", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview",
             "co.zeit.hyper", "org.tabby", "com.superlogical.rex"}
CHAT = {"com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "com.microsoft.teams2", "com.microsoft.teams", "org.whispersystems.signal-desktop"}
SIGNALS = ["undo", "redictation", "typedCorrection", "correction"]
LENGTHS = ["1-3", "4-8", "9-20", "21+"]
try:
    DICT = {w.strip() for w in open("/usr/share/dict/words") if w[:1].islower()}
except OSError:
    DICT = set()


def pairs(s):
    """(normalised word, the whitespace token it came from) for each word of s."""
    return [(w, tok) for tok in (s or "").split() for w in wc.WORD.findall(tok.lower().replace("’", "'"))]


def norms(s):
    return [w for w, _ in pairs(s)]


def shape(tok):
    core = tok.strip(".,;:!?\"'()[]{}")
    low = core.lower().split("'")[0]
    if re.search(r"\d", core): return "has digit"
    if re.search(r"[_/]|\.\w", core) or re.search(r"[a-z][A-Z]", core): return "identifier-like"
    if low in wc.FUNCTION or core.lower() in wc.FUNCTION: return "function word"
    if low in DICT or wc.stem(low) in DICT: return "dictionary word"
    return "capitalised, not in dictionary" if core[:1].isupper() else "lowercase, not in dictionary"


def ops(a, b):
    return [o for o in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if o[0] != "equal"]


def edits(a, b):
    return sum(max(i2 - i1, j2 - j1) for _, i1, i2, j1, j2 in ops(a, b))


def kept(a, b):
    """Positions of a that align unchanged to b."""
    return {i for m in difflib.SequenceMatcher(None, a, b, autojunk=False).get_matching_blocks() for i in range(m.a, m.a + m.size)}


def ts(s):
    try:
        return datetime.fromisoformat(s).timestamp()
    except (TypeError, ValueError):
        return 0.0


def context(r):
    """(screen text, vocabulary list) from the recorded prompt, as scripts/replay.zsh build() reads them."""
    u = next((m.get("content") or "" for m in reversed(r.get("messages") or []) if m.get("role") == "user"), "")
    m = re.search(r"<screen[^>]*>\n?(.*?)\n?</screen>(?:\n<vocabulary>(.*?)</vocabulary>)?", u, re.S)
    return (html.unescape(m.group(1)), [v for v in html.unescape(m.group(2) or "").split(", ") if v]) if m else ("", [])


def load(paths):
    reqs, events, seen = {}, [], set()
    for p in paths:
        with open(p, errors="replace") as f:
            for line in f:
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(r, dict) or "id" not in r:
                    continue
                if r.get("type") == "request":
                    reqs.setdefault(r["id"], r)
                elif (k := (r.get("type"), r["id"], r.get("at"), r.get("by"))) not in seen:
                    seen.add(k)
                    events.append(r)
    return reqs, events


def prepare(reqs, events):
    """Dictations by id, each with its word lists, config and signals."""
    ds, failed = {}, Counter()
    for n, r in enumerate(reqs.values()):
        try:
            if r.get("action") != "insert" or (r.get("selection") or "").strip() or r.get("kind") == "edit":
                continue
            tp = pairs(r.get("transcript"))
            if not tp:
                continue
            tw, xw, rw = [w for w, _ in tp], norms(r.get("text")), norms(r.get("rawTranscript"))
            cfg = (os.path.basename((r.get("model") or "none").rstrip("/")), r.get("speechModel") or "?")
            b = r.get("bundleID")
            ds[r["id"]] = dict(
                r=r, tp=tp, tw=tw, xw=xw, rw=rw, cfg=cfg, cur=cfg == CURRENT, at=ts(r.get("at")), sig=set(), inferred=False,
                len=LENGTHS[(len(tw) > 3) + (len(tw) > 8) + (len(tw) > 20)],
                app="terminal" if b in TERMINALS else "chat" if b in CHAT else "other",
                boosted=rw != tw, cleaned=tw != xw, rawfb="(raw)" in (r.get("outcome") or ""), noreply=r.get("reply") is None,
                edits=edits(tw, xw), latency=r.get("latency") or 0.0)
        except Exception as e:  # never print the record
            failed[type(e).__name__] += 1
            print(f"skipped request #{n}: {type(e).__name__}", file=sys.stderr)
    for e in events:
        if e.get("type") in SIGNALS and e["id"] in ds:
            ds[e["id"]]["sig"].add(e["type"])
    # No `correction` event, but a voice edit labelled Corrected in the same app within 180 s (LastInsert.corrected's
    # window) of the latest dictation there. Reported beside the signals, not counted as one.
    order = sorted(reqs.values(), key=lambda r: ts(r.get("at")))
    last = {}
    for r in order:
        if r["id"] in ds:
            last[r.get("bundleID")] = ds[r["id"]]
        elif (r.get("selection") or "").strip() and (r.get("outcome") or "").startswith("Corrected"):
            d = last.get(r.get("bundleID"))
            if d and ts(r.get("at")) - d["at"] <= 180 and "correction" not in d["sig"]:
                d["inferred"] = True
    return ds


def rate(k, n):
    return f"{k} ({100 * k / n:.0f}%)" if n else "0"


def eras(ds):
    xs = list(ds.values())
    return {"all": xs, "current": [d for d in xs if d["cur"]]}


def t1_trouble(ds):
    def row(name, xs):
        n = len(xs)
        return ([name, n] + [rate(sum(s in d["sig"] for d in xs), n) for s in SIGNALS]
                + [rate(sum(bool(d["sig"]) for d in xs), n), sum(d["inferred"] for d in xs)])
    e = eras(ds)
    rows = [row(k, xs) for k, xs in e.items()]
    for cfg, n in Counter(d["cfg"] for d in e["all"]).most_common():
        if n >= 20:
            rows.append(row(" + ".join(cfg), [d for d in e["all"] if d["cfg"] == cfg]))
    for k, xs in e.items():
        rows += [row(f"{k}: {b} words", [d for d in xs if d["len"] == b]) for b in LENGTHS]
        rows += [row(f"{k}: {a}", [d for d in xs if d["app"] == a]) for a in ("terminal", "chat", "other")]
    return ["slice", "dictations", "undo", "redictation", "typed", "voice corr", "any", "Corrected edit, no event"], rows


def t2_stages(ds):
    rows = []
    for k, xs in eras(ds).items():
        groups = [("untroubled", [d for d in xs if not d["sig"]]), ("troubled", [d for d in xs if d["sig"]])]
        groups += [(s, [d for d in xs if s in d["sig"]]) for s in SIGNALS]
        for g, ys in groups:
            n = len(ys)
            rows.append([f"{k}: {g}", n] + [rate(sum(d[f] for d in ys), n) for f in ("boosted", "cleaned", "rawfb", "noreply")]
                        + [rate(sum(not d["boosted"] and not d["cleaned"] for d in ys), n)]
                        + [f"{sum(d['edits'] for d in ys) / n:.2f}" if n else "-", f"{sum(len(d['tw']) for d in ys) / n:.1f}" if n else "-"])
    return ["group", "dictations", "boost changed", "cleanup changed words", "raw fallback", "no model reply",
            "neither changed words", "mean word edits", "mean words"], rows


class Tally:
    """Counts per (section, label) for the `all` and `current` columns, printed in section then first-seen order."""
    def __init__(self):
        self.c = {"all": Counter(), "current": Counter()}

    def cols(self, cur):
        return lambda sec, label, n=1: [self.c[k].update({(sec, label): int(n)}) for k in (("all", "current") if cur else ("all",))]

    def get(self, label, col="all"):
        return sum(v for (_, lab), v in self.c[col].items() if lab == label)

    def rows(self):
        return [[lab, self.c["all"][(s, lab)], self.c["current"][(s, lab)]] for s, lab in sorted(self.c["all"], key=lambda k: k[0])]


HEAD = ["", "all", "current"]


def t3_redictations(ds, reqs, events):
    t, seen = Tally(), set()
    for e in events:
        if e.get("type") != "redictation" or (e["id"], e.get("by")) in seen:
            continue
        seen.add((e["id"], e.get("by")))
        a, b = ds.get(e["id"]), reqs.get(e.get("by"))
        inc = t.cols(a and a["cur"])
        if not a or not b:
            inc(0, "pairs with a take missing from the history")
            continue
        A, bp = a["tw"], pairs(b.get("transcript"))
        B = [w for w, _ in bp]
        raw, text = set(a["rw"]), set(a["xw"])
        screen, vocab = context(a["r"])
        screen, vocab = set(norms(screen)), set(norms(" ".join(vocab)))
        clean = kept(A, a["xw"])
        inc(0, "pairs")
        inc(0, "pairs: second take had its own signal", bool(ds.get(b["id"], {}).get("sig")))
        inc(0, "pairs: first take was undone", "undo" in a["sig"])
        inc(1, "same words in both takes", A == B)
        if A == B:
            inc(1, "  first take: cleanup changed words", a["cleaned"])
            inc(1, "  first take: raw fallback", a["rawfb"])
            inc(1, "  inserted words also the same in both takes", a["xw"] == norms(b.get("text")))
            continue
        inc(2, "different words")
        inc(2, "  first take: cleanup changed words", a["cleaned"])
        inc(2, "  first take: raw fallback", a["rawfb"])
        for bucket in wc.changes(A, B, wc.term_set("", "")):
            inc(3, f"  take 1 -> take 2 change is a {bucket} (word_changes bucket)")
        for op, i1, i2, j1, j2 in ops(A, B):
            inc(2, f"  spans: {op}")
            for i in range(i1, i2):
                inc(4, "first-take words absent from the second take")
                inc(4, "  stage: already in rawTranscript (speech)" if A[i] in raw else "  stage: introduced by boost")
                inc(4, "  cleanup also changed or dropped it", i not in clean)
                inc(5, f"  first-take shape: {shape(a['tp'][i][1])}")
            for j in range(j1, j2):
                inc(6, "second-take words absent from the first take")
                inc(6, "  already in the first take's inserted text (cleanup had it)", B[j] in text)
                inc(6, "  in the first take's rawTranscript (boost removed it)", B[j] in raw)
                if B[j] not in wc.FUNCTION:
                    inc(6, "  not a function word")
                    inc(6, "    on the first take's screen", B[j] in screen)
                    inc(6, "    in the first take's vocabulary", B[j] in vocab)
                inc(7, f"  second-take shape: {shape(bp[j][1])}")
        same = kept(A, B) - clean  # the transcript agreed with take 2 here, the inserted text didn't
        inc(8, "first-take words the takes agree on that cleanup changed or dropped", len(same))
        inc(8, "  not counting fillers", sum(A[i] not in wc.FILLERS for i in same))
        inc(8, "  pairs with any (not counting fillers)", any(A[i] not in wc.FILLERS for i in same))
    return t


def t4_typed(ds, events):
    t, latest = Tally(), {}
    for e in events:
        if e.get("type") == "typedCorrection":
            t.cols(False)(0, "typedCorrection event lines (all eras; not split)")
            if e["id"] in ds and ts(e.get("at")) >= ts(latest.get(e["id"], {}).get("at")):
                latest[e["id"]] = e
    for i, e in latest.items():
        d = ds[i]
        inc = t.cols(d["cur"])
        X, up = d["xw"], pairs(e.get("text"))
        U = [w for w, _ in up]
        said = set(d["tw"])
        screen, vocab = context(d["r"])
        screen, vocab = set(norms(screen)), set(norms(" ".join(vocab)))
        inc(0, "dictations with a typed correction (latest version each)")
        inc(0, "  same words: punctuation, casing or spacing only", X == U)
        inc(0, "  words changed", X != U)
        inc(0, "  user's version over 1.5x the inserted words (kept typing)", len(U) > 1.5 * len(X))
        spans = ops(X, U)
        inc(0, "  a wrong word was in the transcript (speech error passed through)", any(w in said for o in spans for w in X[o[1]:o[2]]))
        inc(0, "  a wrong word was not in the transcript (cleanup introduced)", any(w not in said for o in spans for w in X[o[1]:o[2]]))
        inc(0, "  a right word was in the transcript (cleanup changed or dropped it)", any(w in said for o in spans for w in U[o[3]:o[4]]))
        inc(0, "  a right content word was on screen or in vocabulary",
            any(w not in wc.FUNCTION and (w in screen or w in vocab) for o in spans for w in U[o[3]:o[4]]))
        inc(0, "  changed more than 5 words (a rewrite, or other text in the field)", sum(max(o[2] - o[1], o[4] - o[3]) for o in spans) > 5)
        for op, i1, i2, j1, j2 in spans:
            inc(1, f"  spans: {op}")
            for w in X[i1:i2]:
                inc(2, "wrong words (inserted, then replaced or deleted)")
                inc(2, "  in the transcript (speech error passed through)" if w in said else "  not in the transcript (cleanup introduced)")
            for w in U[j1:j2]:
                inc(3, "right words (the user's)")
                inc(3, "  in the transcript (cleanup changed or dropped a correct word)" if w in said else "  not in the transcript")
                inc(3, "  on screen", w in screen)
                inc(3, "  in vocabulary", w in vocab)
                inc(3, "  not in the transcript, not a function word, on screen or in vocabulary",
                    w not in said and w not in wc.FUNCTION and (w in screen or w in vocab))
            for j in range(j1, j2):
                inc(4, f"  right-word shape: {shape(up[j][1])}")
    return t


def t5_undo(ds, events):
    undo_at, redo_at = {}, {}
    for e in events:
        if e.get("type") in ("undo", "redictation"):
            (undo_at if e["type"] == "undo" else redo_at).setdefault(e["id"], []).append(ts(e.get("at")))
    rows = []
    for k, xs in eras(ds).items():
        for g, ys in (("undone", [d for d in xs if "undo" in d["sig"]]), ("not undone", [d for d in xs if "undo" not in d["sig"]])):
            n = len(ys)
            soon = sum(any(0 <= r - u <= 120 for u in undo_at.get(d["r"]["id"], []) for r in redo_at.get(d["r"]["id"], [])) for d in ys)
            rows.append([f"{k}: {g}", n, rate(sum(d["cleaned"] for d in ys), n), rate(sum(d["rawfb"] for d in ys), n),
                         rate(sum("redictation" in d["sig"] for d in ys), n), rate(soon, n)]
                        + [rate(sum(d["len"] == b for d in ys), n) for b in LENGTHS]
                        + [f"{statistics.median(d['latency'] for d in ys):.2f}" if n else "-"])
    return (["group", "dictations", "cleanup changed words", "raw fallback", "redictated", "redictated <=2 min after undo"]
            + [f"{b} words" for b in LENGTHS] + ["median latency s"]), rows


def t6_cleanup(ds):
    rows = []
    for k, xs in eras(ds).items():
        for g, ys in [("all dictations", xs), ("untroubled", [d for d in xs if not d["sig"]]),
                      ("troubled", [d for d in xs if d["sig"]])] + [(s, [d for d in xs if s in d["sig"]]) for s in SIGNALS]:
            c, per, with_other, casing = Counter(), Counter(), 0, 0
            for d in ys:
                r = d["r"]
                screen, vocab = context(r)
                _, cs = wc.classify({"transcript": r.get("transcript") or "", "output": r.get("text") or "",
                                     "screen": screen, "vocabulary": vocab})
                c.update(cs)
                per.update(set(cs))
                with_other += any(b in wc.OTHER for b in cs)
                casing += not d["cleaned"] and (r.get("text") or "").strip() != (r.get("transcript") or "").strip()
            n = len(ys)
            rows.append([f"{k}: {g}", n, rate(sum(d["cleaned"] for d in ys), n), rate(casing, n)]
                        + [f"{c[b]}/{per[b]}" for b in wc.BUCKETS] + [rate(with_other, n)])
    return (["group", "dictations", "words changed", "casing/punct only"] + [f"{b} chg/dict" for b in wc.BUCKETS]
            + ["dictations w/ function, form, homophone or content"]), rows


def show(title, head, rows):
    lines = [head] + rows
    widths = [max(len(str(r[i])) for r in lines) for i in range(len(head))]
    print(f"\n== {title}")
    print("\n".join("  ".join(str(v).ljust(w) for v, w in zip(r, widths)).rstrip() for r in lines))


def report(reqs, events):
    ds = prepare(reqs, events)
    kinds = Counter(e.get("type") for e in events)
    print(f"requests {len(reqs)}, dictations {len(ds)}; event lines: " + (", ".join(f"{k} {v}" for k, v in kinds.most_common()) or "none"))
    labels = Counter(o if (o := (reqs.get(e.get("by")) or {}).get("outcome")) in ("Corrected", "Replaced", "Edited", "Inserted", "Nothing")
                     else "other" for e in events if e.get("type") == "correction" and e["id"] in ds)
    print("correction events on dictations, by the editing request's label: " + (", ".join(f"{k} {v}" for k, v in labels.most_common()) or "none"))
    show("1. Trouble rate (dictations followed by each signal)", *t1_trouble(ds))
    show("2. What the stages did, by group", *t2_stages(ds))
    show("3. Redictation pairs (first take -> second take, transcripts)", HEAD, t3_redictations(ds, reqs, events).rows())
    show("4. Typed corrections (inserted text -> the user's version)", HEAD, t4_typed(ds, events).rows())
    show("5. Undo", *t5_undo(ds, events))
    show("6. Cleanup's word changes, transcript -> inserted text (word_changes.py buckets)", *t6_cleanup(ds))


def selftest():
    def req(i, transcript, text, sec, **kw):
        return {"type": "request", "id": i, "at": f"2026-01-01T10:00:{sec:02}Z", "app": "Terminal", "bundleID": "com.apple.Terminal",
                "rawTranscript": transcript, "transcript": transcript, "text": text, "action": "insert", "outcome": "Dictated",
                "model": "adapters/gemma-4-e2b-poptalk-v7", "speechModel": "v2", "reply": text, "kind": "dictation", "latency": 1.0} | kw
    screen = [{"role": "user", "content": '<screen app="A" window="W">\nKestrel &amp; co\n</screen>\n<transcript>x</transcript>'}]
    rs = [req("a", "send the report to casey tomorrow", "Send the report to Casey tomorrow.", 0),
          req("b", "um ping kestral about the build", "Ping kestral about the build.", 10, messages=screen),
          req("c", "ping kestrel about the build", "Ping Kestrel about the build.", 20, model="other", speechModel="v3"),
          req("d", "the cat sat", "The dog sat.", 30),
          req("e", "fix it", "Fixed", 35, selection="the report", action="replace", outcome="Corrected", kind="edit")]
    ev = [{"type": "undo", "id": "b", "at": "2026-01-01T10:00:15Z"},
          {"type": "redictation", "id": "b", "by": "c", "at": "2026-01-01T10:00:21Z"},
          {"type": "typedCorrection", "id": "d", "at": "2026-01-01T10:00:40Z", "text": "The cat sat."}]
    reqs = {r["id"]: r for r in rs}
    ds = prepare(reqs, ev)
    assert len(ds) == 4 and ds["b"]["sig"] == {"undo", "redictation"} and ds["d"]["inferred"] and not ds["a"]["inferred"]
    assert ds["b"]["cleaned"] and not ds["a"]["cleaned"] and ds["d"]["edits"] == 1
    assert t1_trouble(ds)[1][1][:3] == ["current", 3, "1 (33%)"]
    t3 = t3_redictations(ds, reqs, ev)
    assert t3.get("pairs") == t3.get("different words") == 1 and t3.get("  stage: already in rawTranscript (speech)") == 2
    assert t3.get("    on the first take's screen") == 1 and t3.get("  not counting fillers") == 0
    t4 = t4_typed(ds, ev)
    assert t4.get("  not in the transcript (cleanup introduced)") == 1
    assert t4.get("  in the transcript (cleanup changed or dropped a correct word)") == 1
    assert t5_undo(ds, ev)[1][0][5] == "1 (100%)"
    assert t6_cleanup(ds)[1][0][4] == "1/1"  # one filler removal, in one dictation
    assert shape("foo_bar") == "identifier-like" and shape("Q3") == "has digit" and shape("the") == "function word"
    report(reqs, ev)
    print("\nerror_profile self-test ok")


def main():
    sys.excepthook = lambda t, e, tb: print(  # a message could quote history text
        f"error: {t.__name__} at lines {[ln for _, ln in traceback.walk_tb(tb)]}", file=sys.stderr)
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--history", action="append", help="history JSONL file (repeatable)")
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
    report(*load(paths))


if __name__ == "__main__":
    main()
