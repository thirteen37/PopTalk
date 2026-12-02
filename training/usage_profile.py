#!/usr/bin/env -S uv run
"""Counts-only profile of real PopTalk use, to brief the Claude writer (#156): apps, levels, lengths, and which kinds of
words a dictation's inserted text gains over its transcript, by shape only. Prints no history text, ever.
Usage: usage_profile.py [HISTORY.jsonl ...]   (default: this Mac's history and every Mac's synced file)
Run outside the sandbox. The same screen-name measures as training rows: compare with docs/reviews/2026-12-02-*.md."""
import glob, json, os, re, sys
from collections import Counter

COMMON = {w.strip() for w in open("/usr/share/dict/words") if w[:1].islower()}
FIRST = {w.strip().lower() for w in open("/usr/share/dict/propernames")}
WORD = re.compile(r"[^\W\d_][\w'’.-]*[\w]|[^\W\d_]")
TOKEN = re.compile(r"\S+")
NUMWORD = re.compile(r"\b(zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty|"
                     r"hundred|thousand|million|percent|o'clock)\b", re.I)


def shape(w):
    """What kind of word w is, from its spelling alone."""
    core = w.strip(".,;:!?\"'()[]{}")
    if re.search(r"\d", core): return "has digits"
    if re.search(r"[_/]|\.\w", core) or re.search(r"[a-z][A-Z]", core): return "code identifier"
    if len(core) >= 2 and core.isupper(): return "acronym"
    if core[:1].isupper() and core.lower() not in COMMON:
        return "first name" if core.lower() in FIRST else "other proper noun"
    if core[:1].isupper(): return "capitalized word"
    return "lowercase word"


def name_like(w):
    return len(w) >= 3 and w[0].isupper() and w.lower() not in COMMON


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(p * len(xs)))] if xs else 0


home = os.path.expanduser("~/Library")
paths = sys.argv[1:] or (glob.glob(f"{home}/Application Support/Poptalk/history/history.jsonl")
                         + glob.glob(f"{home}/Mobile Documents/com~apple~CloudDocs/PopTalk/history/history-*.jsonl"))
seen, rows = set(), []
for p in paths:
    for line in open(p):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if r.get("type") == "request" and r.get("id") not in seen and r.get("transcript"):
            seen.add(r["id"]); rows.append(r)

c = Counter()
apps, levels, lengths, new_shapes, screen_new, names_on_screen = Counter(), Counter(), [], Counter(), Counter(), []
for r in rows:
    edit = bool(r.get("selection"))
    c["edits" if edit else "dictations"] += 1
    apps[r.get("bundleID") or "?"] += 1
    if edit:
        continue
    levels[r.get("cleanup") or "unset"] += 1
    t, out = r["transcript"], r.get("text") or ""
    lengths.append(len(TOKEN.findall(t)))
    user = next((m.get("content", "") for m in reversed(r.get("messages") or []) if m.get("role") == "user"), "")
    m = re.search(r"<screen[^>]*>\n?(.*?)</screen>", user, re.S)
    screen = m.group(1) if m else ""
    c["with screen text"] += bool(screen.strip())
    c["spoken number words"] += bool(NUMWORD.search(t))
    c["digits inserted"] += bool(re.search(r"\d", out))
    c["list inserted"] += bool(re.search(r"(?m)^\s*([-*•]|\d+\.) ", out))
    said = {w.lower() for w in WORD.findall(t)}
    said_exact = set(WORD.findall(t))
    screen_words = set(WORD.findall(screen))
    names = {w for w in screen_words if name_like(w)}
    if names:
        c["names on screen"] += 1
        names_on_screen.append(len(names))
    gained = [w for w in WORD.findall(out) if w.lower() not in said]
    c["casing changed"] += any(w.lower() in said and w not in said_exact and w in screen_words for w in WORD.findall(out))
    if gained:
        c["gained a word"] += 1
    for w in set(gained):
        new_shapes[shape(w)] += 1
        if w in screen_words:
            screen_new[shape(w)] += 1
    if names and set(gained) & names:
        c["swapped to a screen name"] += 1

d = c["dictations"]
print(f"requests {len(rows)}: dictations {d}, edits {c['edits']}  (files {len(paths)})")
print("apps (bundle ID, all requests):", ", ".join(f"{a} {n}" for a, n in apps.most_common(15)))
print("cleanup levels:", ", ".join(f"{k} {v}" for k, v in levels.most_common()))
print(f"transcript words p10/p50/p90/max: {pct(lengths, .1)}/{pct(lengths, .5)}/{pct(lengths, .9)}/{max(lengths, default=0)}")
for k in ["with screen text", "names on screen", "spoken number words", "digits inserted", "list inserted",
          "gained a word", "casing changed", "swapped to a screen name"]:
    print(f"  {k:26} {c[k]:5} ({100 * c[k] / max(d, 1):4.1f}% of dictations)")
print(f"  names on screen p50/p90: {pct(names_on_screen, .5)}/{pct(names_on_screen, .9)}; swaps per dictation with names: "
      f"{100 * c['swapped to a screen name'] / max(c['names on screen'], 1):.1f}%")
print("words gained over the transcript, by shape (from screen / all):")
for k, v in new_shapes.most_common():
    print(f"  {k:18} {screen_new[k]:4} / {v}")
