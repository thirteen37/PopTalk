#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Training data for the spoken-instruction pass: an E2B adapter that reads a raw dictation, finds the words said ABOUT
the text ("colon", "put that in quotes", "new line") and replies with the edits that carry them out, or NONE. The edit
form keeps ordinary dictations cheap (a two-token reply) and safe (code can only change the words an edit names).

  meta_data.py write   Claude writes rows (said, written), one file per call in out/write/; only missing calls run
  meta_data.py check   a second, blind Claude call writes each `said` again; rows where the two disagree are dropped
  meta_data.py build   → out/items.jsonl, out/data/{train,valid}.jsonl, training/meta_heldout.jsonl (h-* calls only),
                       samples-meta1.jsonl; edits are derived from (said, written) in code and checked by applying them.
                       Syncs lora-meta1.yaml's iters to EPOCHS.
  meta_data.py test    self-test, no Claude
Run from the repo root, outside the sandbox. Env: META_JOBS (calls at once, 6), CC_PERSONAL (gen.py cc_personal)."""
import difflib
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from contamination import BLOCK, BLOCK_RE  # noqa: E402
from gen import R, cc_personal, cc_text, claude_json, jl, write  # noqa: E402

OUT = Path("training/out/meta1")
HELDOUT = Path("training/meta_heldout.jsonl")
CONFIG = Path("training/lora-meta1.yaml")
SAMPLES = Path("training/samples-meta1.jsonl")
ROWS, EPOCHS, CHECK_BATCH = 24, 2, 40
CALLS = {"symbol": 30, "how": 14, "mention": 22, "pair": 14, "plain": 18, "fragment": 8, "mixed": 14,
         "h-symbol": 2, "h-how": 1, "h-mention": 2, "h-pair": 1, "h-plain": 2, "h-fragment": 1, "h-mixed": 1}

# The adapter's whole prompt. The app must send it byte for byte.
PROMPT = ('Find words in this dictation that are said about the text rather than being part of it: a spoken symbol or '
          'punctuation mark, how to write or spell something, or a line break. Reply with one line per change, "words as '
          'heard => as written", or NONE.')

RULES = """The dictation tool types what a person says. Nearly everything said is the text itself. Sometimes a few words \
are said ABOUT the text, as an instruction to the tool, and the tool carries them out:
- a symbol or punctuation mark by its name, meant as the symbol: "shopping colon eggs" → "shopping: eggs", "cook slash \
driver" → "cook/driver". Spacing follows normal writing: no space before a colon, none around a slash, underscore or \
in-word hyphen, a space on both sides of a dash or an ampersand between words. Web addresses, emails, paths, times \
("six colon fifteen" → "6:15") and commands are written whole.
- how to write something: in quotes, in parentheses, in caps, with a capital, as one word, hyphenated, as digits, or \
spelled out letter by letter ("joan that's j o a n" → "joan"). The instruction's own words go.
- a line break: "new line" → a line break, "new paragraph" → a blank line.
Everything else stays exactly as heard, word for word: casing, grammar, wording, fillers, punctuation, number words. \
The only other thing that may go is a comma or period the recognizer put around the instruction's words. These are \
always text and stay:
- the same words with their ordinary meaning ("retailers slash prices", "colon cancer", "a dash of salt", "in that \
period", "a new line of coats", "quote for the job"), and sentences that talk about a symbol ("put a colon after the name", "the slash is missing").
- requests to a person, a team or an AI assistant ("make the title bold", "delete the old file", "rename it to utils").
- self-corrections and take-backs ("on monday no sorry tuesday", "scratch that"): another step handles those, so leave them."""

SYSTEM = f"""You write training data for a dictation tool. Reply with JSON only.

{RULES}

Each row is {{"said": what the speech recognizer heard, "written": the text after carrying out the instructions}}. For a \
row without instructions, "written" equals "said", character for character. In JSON, a line break is \\n.
"said" is realistic recognizer output: about half the rows sentence-cased with commas and periods (it often puts a comma \
or period around a spoken symbol's name: "the list, colon, eggs"), the rest lowercase with little or no punctuation.
Content: everyday invented text of many kinds: messages, emails, notes, documents, and prompts to coding assistants \
about files, code, commands and settings. Vary topics, length, sentence shape, where in the sentence the instruction \
comes, and names from many cultures. No two rows alike. No real people or personal details, and nothing you know about \
the person you are working for. Never use: {", ".join(BLOCK)}."""

SYMBOLS = ["colon", "slash", "forward slash", "backslash", "dash", "hyphen", "underscore", "at sign", "hashtag or hash", "ampersand",
           "percent sign", "plus sign", "equals sign", "asterisk or star", "open and close paren", "open and close bracket", "open and close quote",
           "semicolon", "comma", "period or full stop", "question mark", "exclamation point or mark", "dot dot dot or ellipsis", "apostrophe",
           "dollar sign", "tilde", "pipe", "greater than or less than sign", "dot in file names and domains", "bullet"]
TOPICS = ["cooking", "a house move", "code review", "a school trip", "travel", "a config file", "gardening", "a band", "a budget", "a bug report",
          "a wedding", "shell commands", "health", "a novel", "shop opening hours", "file names", "sports", "a job advert", "a meeting agenda",
          "folder layout", "retail news", "biology", "history", "weather", "a web page's text", "car repair", "a contract", "social posts", "music practice", "API design"]
ASK = {
    "symbol": "every row has one spoken symbol or mark meant as the symbol (a few have two). Symbols for this batch: {symbols}. Use each in several "
              "natural ways, most of them plain and short; colon and slash on their own, between ordinary words, are the most common in real use.",
    "how": "every row has an instruction on how to write something, or a line break: quotes, parentheses, caps, a capital letter, one word, "
           "hyphenated, digits, a name or word spelled letter by letter, new line, new paragraph. Phrase them the many ways people do.",
    "mention": "NO row has an instruction. Every row uses one or more of these words as ordinary text, with their everyday meaning or talking about "
               "the mark itself: {symbols}, line, paragraph, quote, capital, caps, bold, spell. Make them hard: the word where a symbol could almost go.",
    "pair": "write 12 pairs, 24 rows: the two rows of a pair share the symbol's name or the instruction's words and are close in length and shape, "
            "but in one it is meant as the symbol or an instruction, in the other it is ordinary text. Words for this batch: {symbols}.",
    "plain": "NO row has an instruction or a symbol's name. Ordinary dictation, 3 to 80 words: include requests to people and to coding assistants "
             "(delete, rename, replace, change, add, make it shorter), self-corrections and fillers left in, questions, lists said inline, number words and names.",
    "fragment": "every row is a fragment of 1 to 6 words, the new text someone says to put in place of a selected word. About half have a spoken "
                "symbol or an instruction, some being only that (\"slash\" → \"/\", \"docs slash api\", \"colon\", \"in caps urgent\"); the rest are ordinary words, "
                "some with a symbol's name as an ordinary word next to its object. Symbols: {symbols}.",
    "mixed": "every row is a dictation of 30 to 90 words with one or two instructions somewhere in it, the rest ordinary text; in a third of the "
             "rows, also use a symbol's name elsewhere as an ordinary word. Symbols for this batch: {symbols}.",
}


def ask(kind, k):
    r = R(f"meta1-{kind}-{k}")
    body = ASK[kind.removeprefix("h-")]
    syms = ["colon", "slash"] * (r.random() < 0.6) + r.sample(SYMBOLS[2:], 5)
    return (f"Write {ROWS} rows. In this batch, " + body.format(symbols=", ".join(syms)) + f"\nTopics to draw on: {', '.join(r.sample(TOPICS, 5))}."
            + '\nReply: {"rows": [{"said": "...", "written": "..."}, ...]}')


def pool(todo, one):
    t = time.time()
    with ThreadPoolExecutor(int(os.environ.get("META_JOBS", 6))) as ex: list(ex.map(one, todo))
    print(f"{len(todo)} claude calls in {time.time() - t:.0f} s", file=sys.stderr)


def tries(name, f):
    for n in range(3):
        try: return f()
        except (RuntimeError, ValueError, KeyError, AttributeError, TypeError, subprocess.TimeoutExpired) as e:
            print(f"{name}: try {n + 1}: {type(e).__name__} {str(e)[:200]}", file=sys.stderr)
    raise SystemExit(f"{name}: no reply")


def write_rows():
    todo = [(kind, k) for kind, n in CALLS.items() for k in range(n) if not (OUT / "write" / f"{kind}-{k:02}.json").exists()]
    def one(job):
        rows = tries(job, lambda: [{"said": r["said"], "written": r["written"]} for r in claude_json(SYSTEM, ask(*job))["rows"]])
        write(OUT / "write" / f"{job[0]}-{job[1]:02}.json", rows)
    pool(todo, one)


def norm(s):
    """Spacing around line breaks and the final period don't count; everything else does."""
    s = re.sub(r"[ \t]+", " ", s.replace("“", '"').replace("”", '"').replace("’", "'")).strip()
    return re.sub(r" *(\n+) *", r"\1", s).rstrip(".")


def loose(s):
    """For comparing two writers: case and commas aside too."""
    return re.sub(r",(?!\d)", "", norm(s)).lower()


def applied(said, reply):
    """The text with the reply's edits in; None when a line isn't an edit or its left side isn't there exactly once."""
    if reply.strip() == "NONE": return said
    out = said
    for line in reply.strip().split("\n"):
        x, sep, y = line.partition(" => ")
        pat = rf"(?<!\w){re.escape(x)}(?!\w)"
        if not sep or not x or len(re.findall(pat, out)) != 1: return None
        out = re.sub(pat, lambda _: y.replace("\\n", "\n"), out)
    return re.sub(r"[ \t]*(\n+)[ \t]*", r"\1", out)


def edits(said, written):
    """The reply that turns `said` into `written`: a line per changed run of words, widened until it is there once."""
    if norm(said) == norm(written): return "NONE"
    a, b = said.split(), re.findall(r"\n+|[^\s]+", written)
    runs = [list(o[1:]) for o in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if o[0] != "equal"]
    text = " ".join(a)
    once = lambda r: r[0] < r[1] and len(re.findall(rf"(?<!\w){re.escape(' '.join(a[r[0]:r[1]]))}(?!\w)", text)) == 1
    i = 0
    while i < len(runs):
        r, left = runs[i], True
        while not once(r) and (r[0] > 0 or r[1] < len(a)):
            if left and r[0] > 0: r[0] -= 1; r[2] -= 1
            elif r[1] < len(a): r[1] += 1; r[3] += 1
            left = not left
            if i and r[0] < runs[i - 1][1]: break
            if i + 1 < len(runs) and r[1] > runs[i + 1][0]: break
        if i + 1 < len(runs) and r[1] >= runs[i + 1][0]: runs[i:i + 2] = [[r[0], runs[i + 1][1], r[2], runs[i + 1][3]]]
        elif i and r[0] <= runs[i - 1][1]: runs[i - 1:i + 1] = [[runs[i - 1][0], r[1], runs[i - 1][2], r[3]]]; i -= 1
        else: i += 1
    side = lambda t: re.sub(r" *(\n+) *", r"\1", " ".join(t)).replace("\n", "\\n")
    return "\n".join(f"{' '.join(a[r[0]:r[1]])} => {side(b[r[2]:r[3]])}" for r in runs)


def written_rows():
    """(id, kind, said, written) of every written row, `said` on one line and deduped."""
    seen = set()
    for f in sorted((OUT / "write").glob("*.json")):
        for i, r in enumerate(jl(f)):
            said = " ".join(r["said"].split())
            if said and loose(said) not in seen:
                seen.add(loose(said))
                yield f"{f.stem}-{i:02}", f.stem.rsplit("-", 1)[0], said, r["written"].strip()


def check():
    rows = list(written_rows())
    done = {i for f in (OUT / "check").glob("*.json") for i in (x["id"] for x in jl(f))}
    rows = [r for r in rows if r[0] not in done]
    R("meta1-check").shuffle(rows)
    first = len(list((OUT / "check").glob("*.json")))
    todo = [(first + n, rows[i:i + CHECK_BATCH]) for n, i in enumerate(range(0, len(rows), CHECK_BATCH))]
    system = f"You are the dictation tool. Reply with JSON only.\n\n{RULES}"
    def one(job):
        n, batch = job
        user = ("Give the text the tool should type for each dictation. Judge each on its own.\n"
                + json.dumps({str(i): r[2] for i, r in enumerate(batch)}, ensure_ascii=False)
                + '\nReply: {"rows": {"0": "the typed text", ...}}')
        got = tries(("check", n), lambda: {i: claude["rows"][str(i)] for claude in [claude_json(system, user)] for i in range(len(batch))})
        write(OUT / "check" / f"{n:03}.json", [{"id": r[0], "written": got[i]} for i, r in enumerate(batch)])
    pool(todo, one)


def build():
    second = {x["id"]: x["written"] for f in (OUT / "check").glob("*.json") for x in jl(f)}
    personal = cc_personal()
    assert personal, "no personal strings to scan for: set git config user.name or CC_PERSONAL"
    grams = lambda s: {tuple(w[i:i + 6]) for w in [re.findall(r"\w+", s.lower())] for i in range(len(w) - 5)}
    known = set()
    for p in [Path("bench/cases.jsonl"), Path("training/heldout.jsonl"), Path("training/meta_cases.jsonl")]:
        for r in jl(p): known |= grams(r.get("transcript") or r.get("speak") or r.get("said") or "")
    drops, kept = Counter(), []
    rows = list(written_rows())
    held_grams = set().union(*(grams(r[2]) for r in rows if r[1].startswith("h-")))
    for id_, kind, said, want in rows:
        held = kind.startswith("h-")
        reply = edits(said, want)
        why = ("unchecked" if id_ not in second else "disagree" if loose(second[id_]) != loose(want)
               else "personal" if personal.search(said + " " + want) else "blocked" if BLOCK_RE.search(said)
               else "bench" if grams(said) & known else "held" if not held and grams(said) & held_grams
               else "edits" if (applied(said, reply) is None or norm(applied(said, reply)) != norm(want))
               else "changed-plain" if kind.removeprefix("h-") in ("mention", "plain") and reply != "NONE" else None)
        if why: drops[f"{kind}:{why}"] += 1
        else: kept.append({"id": id_, "kind": kind, "said": said, "want": want, "reply": reply})
    write(OUT / "items.jsonl", kept)
    write(HELDOUT, [{"id": r["id"], "set": "held2", "kind": r["kind"][2:], "said": r["said"], "want": [r["want"]]} for r in kept if r["kind"].startswith("h-")])
    chats = [{"messages": [{"role": "system", "content": PROMPT}, {"role": "user", "content": r["said"]}, {"role": "assistant", "content": r["reply"]}]}
             for r in kept if not r["kind"].startswith("h-")]
    R("meta1-train").shuffle(chats)
    n = max(1, len(chats) // 20)
    write(OUT / "data" / "valid.jsonl", chats[:n]); write(OUT / "data" / "train.jsonl", chats[n:])
    SAMPLES.write_text("".join(json.dumps(c, ensure_ascii=False) + "\n" for c in chats[:30]))
    steps = (len(chats) - n) * EPOCHS // 4
    text = CONFIG.read_text()
    for pat, to in [(r"(?m)^iters: \d+", f"iters: {steps * 4}"), (r"(arguments: \[1\.0e-4, )\d+", rf"\g<1>{steps}"),
                    (r"(?m)^steps_per_eval: \d+", f"steps_per_eval: {steps * 2}")]: text = re.sub(pat, to, text)
    CONFIG.write_text(text)
    print("kept", dict(Counter(r["kind"] for r in kept)), "\ndropped", dict(drops),
          f"\ntrain {len(chats) - n}, valid {n}, NONE {sum(c['messages'][2]['content'] == 'NONE' for c in chats)}, iters {steps * 4}")


def test():
    for said, want in [("shopping colon eggs", "shopping: eggs"), ("a slash b and a slash c", "a/b and a/c"), ("soon new line lena", "soon\nlena"),
                       ("Hi, new paragraph, bye", "Hi\n\nbye"), ("slash", "/"), ("the the slash the", "the the/the"), ("put stop in caps", "put STOP"),
                       ("no change here.", "no change here."), ("ends with colon", "ends with:"), ("new line start", "\nstart"),
                       ("one colon two colon three", "one: two: three"), ("he said open quote hi close quote", 'he said "hi"')]:
        r = edits(said, want)
        assert applied(said, r) is not None and norm(applied(said, r)) == norm(want), (said, r, applied(said, r))
    assert edits("same text", "same text.") == "NONE"
    assert applied("a b a", "a => c") is None and applied("a b", "x") is None
    print("ok")


if __name__ == "__main__":
    {"write": write_rows, "check": check, "build": build, "test": test}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
