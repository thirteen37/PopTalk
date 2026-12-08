#!/usr/bin/env -S uv run
# /// script
# requires-python = ">=3.11"
# dependencies = ["gnureadline"]  # macOS Pythons ship libedit, which ignores the pre-filled edit text
# ///
"""#166: hand labels for the history dictations where the recognizers disagree. Run it in your own terminal: it plays
each clip and shows you its candidate transcripts.

Candidates per clip: the app's own (history.jsonl `candidates`, since #164; shown as live-<model>, * on the one it
picked; `live` is the stored transcript of a dictation without them, boosted (#165)), `v2-boost` (v2 boosted by the
current code: asr-cache/replay-audio/out-off.jsonl from scripts/replay-audio.zsh, when there is one) and the offline
recognizer caches (asr-cache/hist: v2, v3, ultra, apple, unboosted). Only clips with more than one
distinct word sequence; those where the Parakeets differ (what the shipped pick chooses among) first, then the ones
only Apple's differs on, newest first within each; words some other candidate lacks are highlighted.

Keys (any key stops playback first):
  1-9  that candidate is right       e  type the text (pre-filled from a candidate)
  r    replay                        s  skip (unsure; shown again only with --skipped)
  b    back one                      q  quit

Saved after every answer to <history>/pick-labels.jsonl (mode 600), so quit and run again to resume. One record per
clip: {"id", "text" (absent for a skip), "how": pick|typed|skip, "recs": recognizers whose words match, "at"}.
pick_model.py report --labels uses them as the reference.

  pick_label.py [--skipped]   label
  pick_label.py --boost-changed [--relabel]   #165: only the clips the vocabulary boost changed (`boosts`), skipped
                              ones included; --relabel: labelled ones too (any list), to judge them with the boosted text
  pick_label.py --count       counts only
  pick_label.py selftest      invented data only

History: $POPTALK_HISTORY_DIR (default ~/Library/Application Support/Poptalk/history).
$PICK_LABEL_PLAYER replaces afplay (for tests).
"""
import argparse, json, os, re, subprocess, sys, time, traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import asr_compare as A

RECS = ["v2", "v3", "ultra", "apple"]  # as pick_model.RECS
WORD = re.compile(r"[^\W_'’]+(?:['’]+[^\W_'’]+)*")  # one match per A.words entry
HL = ("\033[1;33m", "\033[0m")

def labels_path(): return A.HIST / "pick-labels.jsonl"

def replay_boosted():
    """{id: v2 boosted by the current code} from the last scripts/replay-audio.zsh run (pick off), or {}."""
    f = A.CACHE / "replay-audio" / "out-off.jsonl"
    rows = (json.loads(l) for l in (f.read_text().splitlines() if f.exists() else []) if l.strip())
    return {o["id"]: o["transcript"] for o in rows if o.get("transcript") is not None and not o.get("vadSkipped")}

def boosts(r, v2raw, off):
    """#165: (unboosted, boosted) texts per view, None without both. stored: what the app heard (rawTranscript, and the
    default recognizer's boosted text); current: the offline v2 cache and `replay_boosted`.
    ponytail: a pick made before history recorded candidates (2026-12-04) passes as a stored boost change."""
    cands = r.get("candidates") or []
    b = cands[0]["transcript"] if cands else r.get("transcript")
    return {"stored": (r["rawTranscript"], b) if r.get("rawTranscript") is not None and b is not None else None,
            "current": (v2raw, off) if v2raw is not None and off is not None else None}

def changed(pair): return pair is not None and A.words(pair[0]) != A.words(pair[1])

def clips():
    """Disagreeing history dictations, newest first: {id, audio, dur, boost (`boosts` changed it in either view),
    groups: [(words, first text, [recognizers])]}."""
    rows, _ = A.history()
    caches = {m: A.load(A.CACHE / "hist" / f"{A.stem(m)}.json") for m in RECS}  # read only: not cache_dir
    off, out = replay_boosted(), []
    for r in reversed(rows):
        cands = [(f"live-{c['model']}" + "*" * bool(c.get("picked")), c["transcript"]) for c in r.get("candidates") or []]
        if not r.get("candidates") and r.get("transcript") is not None: cands.append(("live", r["transcript"]))
        if r["id"] in off: cands.append(("v2-boost", off[r["id"]]))
        cands += [(m, caches[m][r["id"]]["hyp"]) for m in RECS if (caches[m].get(r["id"]) or {}).get("hyp") is not None]
        groups = {}
        for name, text in cands: groups.setdefault(tuple(A.words(text)), (text, []))[1].append(name)
        if len(groups) > 1:
            dur = next((caches[m][r["id"]].get("dur") for m in RECS if r["id"] in caches[m]), None)
            bv = boosts(r, (caches["v2"].get(r["id"]) or {}).get("hyp"), off.get(r["id"]))
            out.append({"id": r["id"], "audio": A.HIST / r["audio"], "dur": dur, "boost": any(map(changed, bv.values())),
                        "groups": [(w, t, n) for w, (t, n) in groups.items()]})
    return sorted(out, key=lambda c: not parakeets_differ(c))  # the shipped pick's disagreements first; stable: newest first within

def parakeets_differ(c): return sum(any("apple" not in n for n in ns) for _, _, ns in c["groups"]) > 1

def marked(groups, hl=HL):
    """Each group's text with the words that some other group does not match highlighted."""
    out = []
    for i, (w, text, _) in enumerate(groups):
        odd = {j for k, g in enumerate(groups) if k != i for j in range(len(w)) if j not in A.align(list(w), list(g[0]))[1]}
        n = iter(range(len(w) + 1000))
        out.append(WORD.sub(lambda m: f"{hl[0]}{m[0]}{hl[1]}" if next(n) in odd else m[0], text) or "(nothing)")
    return out

def load_labels(path):
    return {r["id"]: r for r in (json.loads(l) for l in path.read_text().splitlines() if l.strip())} if path.exists() else {}

def save_labels(path, labels):
    tmp = path.with_suffix(".tmp")
    tmp.write_text("".join(json.dumps(r) + "\n" for r in labels.values()))
    os.chmod(tmp, 0o600)
    tmp.replace(path)

def record(c, how, text=None):
    r = {"id": c["id"]}
    if text is not None: r["text"] = text
    w = tuple(A.words(text)) if text is not None else None
    return r | {"how": how, "recs": [n for v, _, ns in c["groups"] if v == w for n in ns], "at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}

def todo(cs, labels, skipped=False, relabel=False):
    return [c for c in cs if c["id"] not in labels or relabel or skipped and labels[c["id"]]["how"] == "skip"]

def apply_labels(clips, path=None):
    """pick_model.py report --labels: a hand label (not a skip) replaces the clip's silver reference. Returns how many."""
    L, n = load_labels(path or labels_path()), 0
    for c in clips:
        r = L.get(c["key"].split(":", 1)[1])
        if r and "text" in r: c["ref"], n = tuple(A.words(r["text"])), n + 1
    return n

def duration(c):
    if c["dur"]: return c["dur"]
    try: return float(re.search(r"estimated duration: ([\d.]+)", subprocess.run(["afinfo", str(c["audio"])], capture_output=True, text=True).stdout)[1])
    except Exception: return None

# ---- terminal ----

def getkey(prompt):
    print(prompt, end="", flush=True)
    if sys.stdin.isatty():
        import termios, tty
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        try:
            tty.setcbreak(fd)
            k = sys.stdin.read(1)
        finally: termios.tcsetattr(fd, termios.TCSADRAIN, old)
    else: k = sys.stdin.read(1)
    print(k if k.isprintable() else "")
    return k

def ask(text):
    import gnureadline as readline
    readline.set_startup_hook(lambda: readline.insert_text(text))
    try: return input("  text: ")
    except EOFError: return ""
    finally: readline.set_startup_hook()

def run(cs, labels, path, key=getkey, ask=ask, player=None):
    """The labelling loop over clips `cs`; saves `labels` to `path` after every answer."""
    player, proc, i = player or os.environ.get("PICK_LABEL_PLAYER") or "afplay", None, 0
    def stop():
        nonlocal proc
        if proc: proc.terminate(); proc.wait()
        proc = None
    def play():
        nonlocal proc
        stop()
        proc = subprocess.Popen([player, str(c["audio"])], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    def answer(r):
        nonlocal i
        labels[c["id"]] = r
        save_labels(path, labels)
        i += 1
    try:
        while i < len(cs):
            c, n = cs[i], len(cs[i]["groups"])
            d, was = duration(c), labels.get(c["id"])
            print(f"\n{i + 1}/{len(cs)}  {f'{d:.1f} s' if d else '? s'}" + (f"  (was {was['how']})" if was else ""))
            for j, (line, (_, _, names)) in enumerate(zip(marked(c["groups"]), c["groups"]), 1): print(f"  {j}  {' '.join(names):24} {line}")
            play()
            while True:
                k = key(f"  [1-{n}] right  [e]dit  [r]eplay  [s]kip  [b]ack  [q]uit: ")
                stop()
                if k.isdigit() and 1 <= int(k) <= n: answer(record(c, "pick", c["groups"][int(k) - 1][1])); break
                if k == "e":
                    j = key(f"  start from [1-{n}]: ")
                    t = ask(c["groups"][int(j) - 1 if j.isdigit() and 1 <= int(j) <= n else 0][1]).strip()
                    if t: answer(record(c, "typed", t)); break
                elif k == "r": play()
                elif k == "s": answer(record(c, "skip")); break
                elif k == "b": i = max(0, i - 1); break
                elif k in ("q", ""): return
    finally: stop()

# ---- selftest ----

def selftest():
    import contextlib, io, tempfile
    d = Path(tempfile.mkdtemp())
    A.HIST, A.CACHE = d, d / "asr-cache"
    req = lambda i, at, **kw: {"type": "request", "id": i, "at": at, "audio": f"{i}.m4a", **kw}
    lines = [req("r1", 1), req("r2", 2), req("r3", 3, candidates=[{"model": "v2", "transcript": "Send it to Bob.", "picked": False},
                                                                   {"model": "v3", "transcript": "Send it to Rob.", "picked": True}]),
             req("r4", 4, selection="x"), {"type": "undo", "id": "r1"}, req("r5", 5)]
    (d / "history.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines) + "not json\n")
    for i in ("r1", "r2", "r3", "r4"): (d / f"{i}.m4a").write_bytes(b"")
    hyp = {"v2": {"r1": "the cat sat", "r2": "ok", "r3": "send it to bob"}, "v3": {"r1": "The cat sat.", "r2": "Ok."},
           "ultra": {"r1": "the hat sat", "r2": "ok"}, "apple": {"r1": "the cat sat", "r4": "x y"}}
    for m, h in hyp.items(): A.save(A.cache_dir("hist") / f"{A.stem(m)}.json", {i: {"hyp": t, "dur": 2.5} for i, t in h.items()})
    cs = clips()
    assert [c["id"] for c in cs] == ["r3", "r1"], cs
    assert [c["id"] for c in sorted(cs, key=lambda c: not parakeets_differ(c))] == ["r3", "r1"]
    assert not parakeets_differ({"groups": [((), "", ["v2", "v3"]), ((), "", ["apple"])]})
    assert cs[0]["groups"] == [(("send", "it", "to", "bob"), "Send it to Bob.", ["live-v2", "v2"]), (("send", "it", "to", "rob"), "Send it to Rob.", ["live-v3*"])]
    assert [g[2] for g in cs[1]["groups"]] == [["v2", "v3", "apple"], ["ultra"]] and cs[1]["dur"] == 2.5
    assert marked(cs[1]["groups"], ("[", "]")) == ["the [cat] sat", "the [hat] sat"]
    g = [(tuple(A.words(t)), t, []) for t in ("A b, c.", "a c", "")]
    assert marked(g, ("[", "]")) == ["[A] [b], [c].", "[a] [c]", "(nothing)"]
    # r3: unknown key, replay, skip; r1: back; r3: pick 2; r1: edit from 1 and cancel, edit from 2 and type
    path, keys, labels = labels_path(), iter("xrsb2e1e2"), {}
    with contextlib.redirect_stdout(io.StringIO()): run(cs, labels, path, lambda _: next(keys), lambda t: "the bat sat" if t == "the hat sat" else "", "true")
    L = load_labels(path)
    assert L == labels and set(L) == {"r3", "r1"} and oct(path.stat().st_mode & 0o777) == "0o600"
    assert {k: v for k, v in L["r3"].items() if k != "at"} == {"id": "r3", "text": "Send it to Rob.", "how": "pick", "recs": ["live-v3*"]}
    assert {k: v for k, v in L["r1"].items() if k != "at"} == {"id": "r1", "text": "the bat sat", "how": "typed", "recs": []}
    assert todo(cs, L) == [] and record(cs[1], "typed", "The cat, sat")["recs"] == ["v2", "v3", "apple"]
    keys = iter("bsq")  # back at the first clip stays there; skip; quit
    with contextlib.redirect_stdout(io.StringIO()): run(cs, labels, path, lambda _: next(keys), player="true")
    L = load_labels(path)
    assert L["r3"]["how"] == "skip" and "text" not in L["r3"] and L["r3"]["recs"] == [] and L["r1"]["how"] == "typed"
    assert todo(cs, L) == [] and todo(cs, L, True) == [cs[0]]
    hist = [{"key": "hist:r1", "ref": None}, {"key": "hist:r3", "ref": ("x",)}, {"key": "hist:r9", "ref": ("y",)}]
    save_labels(path, {"r1": record(cs[1], "typed", "The bat sat."), "r3": record(cs[0], "skip")})
    assert apply_labels(hist) == 1 and [c["ref"] for c in hist] == [("the", "bat", "sat"), ("x",), ("y",)]
    # #165: r6 boosted at the time (live), r7 only by the current code (v2-boost); r2's replay equals its v2
    lines += [req("r6", 6, rawTranscript="ping the cat", transcript="Ping Kestrel."), req("r7", 7, rawTranscript="a b", transcript="A b.")]
    (d / "history.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines))
    for i in ("r6", "r7"): (d / f"{i}.m4a").write_bytes(b"")
    hyp["v2"] |= {"r6": "ping the cat", "r7": "a b"}
    A.save(A.cache_dir("hist") / "parakeet-v2.json", {i: {"hyp": t, "dur": 2.5} for i, t in hyp["v2"].items()})
    (A.cache_dir("replay-audio") / "out-off.jsonl").write_text("".join(json.dumps(o) + "\n" for o in [
        {"id": "r7", "transcript": "A bee."}, {"id": "r2", "transcript": "OK"}, {"id": "r1", "transcript": "", "vadSkipped": True}]))
    cs = clips()
    assert [(c["id"], c["boost"]) for c in cs] == [("r7", True), ("r6", True), ("r3", False), ("r1", False)], cs
    assert [g[2] for g in cs[0]["groups"]] == [["live", "v2"], ["v2-boost"]] and [g[2] for g in cs[1]["groups"]] == [["live"], ["v2"]]
    assert boosts({"rawTranscript": "x", "transcript": "y", "candidates": [{"transcript": "X."}]}, None, "x") == {"stored": ("x", "X."), "current": None}
    L = {"r6": record(cs[1], "skip"), "r7": record(cs[0], "pick", "a b")}
    assert [c["id"] for c in todo([c for c in cs if c["boost"]], L, True)] == ["r6"]
    assert [c["id"] for c in todo([c for c in cs if c["boost"]], L, True, True)] == ["r7", "r6"]
    print("selftest ok")

def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("cmd", nargs="?", choices=["selftest"])
    p.add_argument("--count", action="store_true", help="print counts only")
    p.add_argument("--skipped", action="store_true", help="also show the clips skipped before")
    p.add_argument("--boost-changed", action="store_true", help="#165: only clips the vocabulary boost changed, skipped ones included")
    p.add_argument("--relabel", action="store_true", help="also show the clips labelled before")
    a = p.parse_args()
    if a.cmd == "selftest": return selftest()
    os.umask(0o077)
    try:
        path, cs = labels_path(), clips()
        labels = load_labels(path)
        if a.boost_changed: cs = [c for c in cs if c["boost"]]
        skipped = a.skipped or a.boost_changed
        if a.count:
            hows = [r["how"] for r in labels.values()]
            print(f"clips {len(cs)} (Parakeets differ {sum(map(parakeets_differ, cs))}, boost changed {sum(c['boost'] for c in cs)}), "
                  f"left {len(todo(cs, labels, skipped, a.relabel))}, labelled {sum(h != 'skip' for h in hows)} (typed {hows.count('typed')}), skipped {hows.count('skip')}")
            return
        run(todo(cs, labels, skipped, a.relabel), labels, path)
        hows = [r["how"] for r in labels.values()]
        print(f"\nlabelled {sum(h != 'skip' for h in hows)}, skipped {hows.count('skip')}, left {len(todo(cs, labels))} of {len(cs)}")
    except KeyboardInterrupt: print()
    except Exception as e:  # never the message: it may quote a transcript
        sys.exit(f"error: {type(e).__name__} at lines {[f.lineno for f in traceback.extract_tb(e.__traceback__)]}")

if __name__ == "__main__":
    main()
