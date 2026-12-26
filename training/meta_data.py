#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Training data for the spoken-instruction pass: an E2B adapter that reads a raw dictation, finds the words said ABOUT
the text ("colon", "put that in quotes", "new line") and replies with the edits that carry them out, or NONE. The edit
form keeps ordinary dictations cheap (a two-token reply) and safe (code can only change the words an edit names).

  meta_data.py write   Claude writes rows (said, written), one file per call in out/write/; only missing calls run
  meta_data.py check   a second, blind Claude call writes each `said` again; rows where the two disagree are dropped
  meta_data.py build   → out/items.jsonl, out/data/{train,valid}.jsonl, meta_dev.jsonl and meta_heldout.jsonl (never trained on),
                       samples-meta2.jsonl; edits are derived from (said, written) in code and checked by applying them.
                       Syncs lora-meta2.yaml's iters to EPOCHS.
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

OUT = Path("training/out/meta2")
HELDOUT = Path("training/meta_heldout.jsonl")   # g-* calls: scored once, for the final numbers
DEV = Path("training/meta_dev.jsonl")           # h-* calls: meta1's held-out set, whose misses shaped this data
CONFIG = Path("training/lora-meta2.yaml")
SAMPLES = Path("training/samples-meta2.jsonl")
ROWS, EPOCHS, CHECK_BATCH = 24, 2, 40
CALLS = {"symbol": 30, "how": 14, "mention": 22, "pair": 14, "plain": 18, "fragment": 8, "mixed": 14,
         "h-symbol": 2, "h-how": 1, "h-mention": 2, "h-pair": 1, "h-plain": 2, "h-fragment": 1, "h-mixed": 1,
         # meta2: rows with several instructions (85% of meta1's had one edit, and the model stopped after one)
         "multi": 36, "how2": 14, "files": 14, "scope": 10,
         "g-symbol": 3, "g-multi": 2, "g-how": 2, "g-mention": 3, "g-pair": 1, "g-plain": 3, "g-fragment": 1, "g-mixed": 2}

# The adapter's whole prompt. The app must send it byte for byte.
PROMPT = ('Find words in this dictation that are said about the text rather than being part of it: a spoken symbol or '
          'punctuation mark, how to write or spell something, or a line break. Reply with one line per change, "words as '
          'heard => as written", or NONE.')

RULES = """The dictation tool types what a person says. Nearly everything said is the text itself. Sometimes a few words \
are said ABOUT the text, as an instruction to the tool, and the tool carries them out:
- a symbol or punctuation mark by its name, meant as the symbol: "shopping colon eggs" → "shopping: eggs", "cook slash \
driver" → "cook/driver". Spacing follows normal writing: no space before a colon, none around a slash, underscore or \
in-word hyphen, a space on both sides of an ampersand between words. A dash between two parts of a sentence is " — "; inside a word, a range of numbers or a command option it is "-". Web addresses, emails, paths, times \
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
    "multi": "every row has TWO to FOUR instructions, each its own place in the text: several symbols, the same one twice, two or three line breaks, "
             "a colon and then another symbol, quotes and a line break. 8 to 60 words. Symbols for this batch: {symbols}, new line, new paragraph.",
    "how2": "every row has one or two instructions on how to write something, with the ordinary words around it kept whole: in caps, all caps, capital letters "
            "(\"capital c corner\"), as digits or figures, with a hyphen, one word, in quotes, in parentheses, spelled letter by letter, \"with a k\". The instruction may come before or after its words.",
    "files": "every row names a file, path, email address, web address, command with options, hashtag, handle or code name by its spoken symbols: dot, slash, "
             "underscore, dash, dash dash, at sign, tilde, pipe, colon, equals sign, hashtag. Most have two or more symbols, some two such names. Write each whole.",
    "scope": "every row has one instruction whose words to change are two to five words, not just the last one (a title put in quotes, a phrase in caps, a phrase in "
             "parentheses, a name spelled over several words), the rest of the sentence kept word for word.",
    "mixed": "every row is a dictation of 30 to 90 words with one or two instructions somewhere in it, the rest ordinary text; in a third of the "
             "rows, also use a symbol's name elsewhere as an ordinary word. Symbols for this batch: {symbols}.",
}


def ask(kind, k):
    r = R(f"meta1-{kind}-{k}")
    body = ASK[re.sub("^[hg]-", "", kind)]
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


def fits(x, y):
    """Whether `x` => `y` has the form of an instruction carried out, whatever its words are: `y` says nothing `x` didn't
    (its letters are words of `x`, in order, perhaps joined), and it shows something the words can't say themselves: a mark, symbol
    or line break `x` lacks, words joined, capitals, or a word `x` spells out. An instruction carried out also uses up the
    words that said it, so but for a spelled word `y` has fewer. So an edit that only drops, repeats or
    rewords what was said doesn't pass: on real speech that was the adapter's common mistake."""
    low = lambda t: re.findall(r"[^\W\d_]+", t.lower().replace("’", "'"))
    said, new = low(x), low(y)
    at = used = 0
    joined = False
    for w in new:
        for i in range(at, len(said)):
            n = next((n for n in range(1, len(said) - i + 1) if "".join(said[i:i + n]) == w), None)
            if n: at, used, joined = i + n, used + n, joined or n > 1; break
        else: return False
    marks = lambda t: Counter(c for c in t if not c.isalnum() and c not in " ,.")
    caps = sum(c.isupper() for c in y) > sum(c.isupper() for c in x)
    comma = lambda t: sum(c in ",." for c in t)
    spelled = re.search(r"(?<!\w)(?:[^\W\d_][ ,-]+){2,}[^\W\d_](?!\w)", x)
    return bool(spelled) or used < len(said) and (bool(marks(y) - marks(x)) or joined or caps or comma(y) > comma(x))


def applied(said, reply, check=False):
    """The text with the reply's edits in, made left to right: each line changes the first place its left side is found
    after the edit before it. None when a line isn't an edit or its left side isn't there. `check`: an edit that doesn't
    `fits` is left out, the others stay."""
    lines = [l for l in reply.strip().split("\n") if l.strip() != "NONE"]
    out, at = "", 0
    for line in lines:
        x, sep, y = line.partition(" => ")
        m = re.compile(rf"(?<!\w){re.escape(x)}(?!\w)").search(said, at) if sep and x else None
        if not m: return None
        y = y.replace("\\n", "\n")
        out += said[at:m.start()] + (y if not check or fits(x, y) else m.group())
        at = m.end()
    return re.sub(r"[ \t]*(\n+)[ \t]*", r"\1", out + said[at:]) if lines else said


def edits(said, written):
    """The reply that turns `said` into `written`: a line per changed run of words, widened until its left side is the
    first such words after the edit before it."""
    if norm(said) == norm(written): return "NONE"
    a, b = said.split(), re.findall(r"\n+|[^\s]+", written)
    runs = [list(o[1:]) for o in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes() if o[0] != "equal"]
    def first(r, lo):
        if r[0] == r[1] or r[2] == r[3]: return False  # a side can't be empty
        text = " ".join(a[lo:])
        m = re.compile(rf"(?<!\w){re.escape(' '.join(a[r[0]:r[1]]))}(?!\w)").search(text)
        return m is not None and m.start() == len(" ".join(a[lo:r[0]])) + (r[0] > lo)
    i = 0
    while i < len(runs):
        r, lo, left = runs[i], runs[i - 1][1] if i else 0, True
        hi = runs[i + 1][0] if i + 1 < len(runs) else len(a)
        while not first(r, lo) and (r[0] > lo or r[1] < hi):
            if left and r[0] > lo or r[1] >= hi: r[0] -= 1; r[2] -= 1
            else: r[1] += 1; r[3] += 1
            left = not left
        if not first(r, lo) and i + 1 < len(runs): runs[i:i + 2] = [[r[0], runs[i + 1][1], r[2], runs[i + 1][3]]]
        else: i += 1
    side = lambda t: re.sub(r" *(\n+) *", r"\1", " ".join(t)).replace("\n", "\\n")
    return "\n".join(f"{' '.join(a[r[0]:r[1]])} => {side(b[r[2]:r[3]])}" for r in runs)


def dashes(said, written):
    """One style for a spoken dash between words: meta1's writers used three."""
    return re.sub(r" (?:-|–|--) (?=\w)", " — ", written) if re.search(r"(?i)\bdash\b", said) and " - " not in said else written


def written_rows():
    """(id, kind, said, written) of every written row, `said` on one line and deduped."""
    seen = set()
    for f in sorted((OUT / "write").glob("*.json")):
        for i, r in enumerate(jl(f)):
            said = " ".join(r["said"].split())
            if said and loose(said) not in seen:
                seen.add(loose(said))
                yield f"{f.stem}-{i:02}", f.stem.rsplit("-", 1)[0], said, dashes(said, r["written"].strip())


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
    held_grams = set().union(*(grams(r[2]) for r in rows if r[1][:2] in ("h-", "g-")))
    for id_, kind, said, want in rows:
        held = kind[:2] in ("h-", "g-")
        reply = edits(said, want)
        why = ("unchecked" if id_ not in second else "disagree" if loose(dashes(said, second[id_])) != loose(want)
               else "personal" if personal.search(said + " " + want) else "blocked" if BLOCK_RE.search(said)
               else "bench" if grams(said) & known else "held" if not held and grams(said) & held_grams
               else "edits" if (applied(said, reply) is None or norm(applied(said, reply)) != norm(want))
               else "changed-plain" if re.sub("^[hg]-", "", kind) in ("mention", "plain") and reply != "NONE" else None)
        if why: drops[f"{kind}:{why}"] += 1
        else: kept.append({"id": id_, "kind": kind, "said": said, "want": want, "reply": reply})
    write(OUT / "items.jsonl", kept)
    for path, mark in ((DEV, "h-"), (HELDOUT, "g-")):
        write(path, [{"id": r["id"], "set": "held2", "kind": r["kind"][2:], "said": r["said"], "want": [r["want"]]} for r in kept if r["kind"].startswith(mark)])
    chats = [{"messages": [{"role": "system", "content": PROMPT}, {"role": "user", "content": r["said"]}, {"role": "assistant", "content": r["reply"]}]}
             for r in kept if r["kind"][:2] not in ("h-", "g-")]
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
                       ("no change here.", "no change here."), ("a slash b slash c or a slash", "a/b/c or a slash"), ("a drop this b", "a b"), ("ends with colon", "ends with:"), ("new line start", "\nstart"),
                       ("one colon two colon three", "one: two: three"), ("he said open quote hi close quote", 'he said "hi"')]:
        r = edits(said, want)
        assert applied(said, r) is not None and norm(applied(said, r)) == norm(want), (said, r, applied(said, r))
    for x, y in [("shopping colon", "shopping:"), ("cook slash driver", "cook/driver"), ("joan that's j o a n", "joan"), ("stop in caps", "STOP"),
                 ("blue jay one word", "bluejay"), ("six colon fifteen", "6:15"), ("lunch period", "lunch."), ("soon new line lena", "soon\nlena")]: assert fits(x, y), (x, y)
    for x, y in [("the the", "the"), ("gonna", "going to"), ("twenty two", "22"), ("no wait it", "it"), ("well-known", "known"), ("is", "was")]: assert not fits(x, y), (x, y)
    assert edits("same text", "same text.") == "NONE"
    assert edits("a new line b new line c", "a\nb\nc").count("new line => ") == 2
    assert edits("no colon here colon yes", "no colon here: yes") == "here colon => here:"
    assert applied("a b", "x") is None and applied("a b", "c => d") is None and applied("a b", "b => c\nNONE") == "a c"
    print("ok")


if __name__ == "__main__":
    {"write": write_rows, "check": check, "build": build, "test": test}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
