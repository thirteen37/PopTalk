#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Training data for the edit-steps pass: an E2B adapter that reads the text and a spoken edit of it, and replies with
steps ("change | 3 | red | blue") or NONE. The model does the understanding; code finds the place and counts.

  ops_data.py write   Claude writes rows (text, said, steps), one file per call in out/write/; only missing calls run
  ops_data.py check   a second, blind Claude call does each edit by hand; rows where the steps give another text are dropped
  ops_data.py build   → out/data/{train,valid}.jsonl, ops_dev.jsonl and ops_heldout.jsonl (never trained on),
                      samples-ops1.jsonl. Syncs lora-ops1.yaml's iters to EPOCHS.
  ops_data.py test    self-test, no Claude
Run from the repo root, outside the sandbox. Env: META_JOBS (calls at once, 6), CC_PERSONAL (gen.py cc_personal)."""
import json
import re
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from contamination import BLOCK, BLOCK_RE  # noqa: E402
from edit_ops import applied, norm, places  # noqa: E402
from gen import R, cc_personal, claude_json, jl, write  # noqa: E402
from meta_data import pool, tries  # noqa: E402

OUT = Path("training/out/ops1")
HELDOUT = Path("training/ops_heldout.jsonl")   # g-* calls: scored once, for the final numbers
DEV = Path("training/ops_dev.jsonl")           # h-* calls: for tuning
CONFIG = Path("training/lora-ops1.yaml")
SAMPLES = Path("training/samples-ops1.jsonl")
ROWS, EPOCHS, CHECK_BATCH = 24, 2, 24
CALLS = {"nth": 24, "loose": 20, "several": 18, "remove": 14, "inside": 10, "plain": 22, "sound": 12, "spelled": 8, "other": 26, "long": 16,
         **{f"{p}-{k}": 1 for p in "hg" for k in ["nth", "loose", "several", "remove", "inside", "plain", "sound", "spelled", "other", "long"]}}

# The adapter's whole prompt. The app must send it byte for byte, then "Text: …\nSaid: …".
PROMPT = ('Turn this spoken edit of the text into steps, one per line: "change | which | words in the text | new words" or '
          '"remove | which | words in the text". Which is 1 for the first, -1 for the last, 1,2 for several, not 1 for all but the '
          'first, all, or ? when it isn\'t said. Reply NONE when it isn\'t about changing or removing particular words.')

RULES = """A person looks at a text they typed and says an edit of it out loud; a speech recognizer writes down what they said. \
The edit is turned into steps, which a program then carries out:
- op: "change" or "remove".
- which: which one is meant when the words are in the text more than once, counted from the start of the text, whole words, \
any casing. 1 the first, 2 the second; -1 the last, -2 the one before the last; "1,3" several; "not 1" all but the first; \
"all" when they ask for every one; "?" when they don't say. Write it the way they said it: "the last" is -1 even when it is also the third.
- old: the words to change, copied as they are IN THE TEXT, and only those. Not the words that say which one or point ("the word", "where it says").
- new: the new words exactly as said, without what isn't part of them ("please", "instead", "not red").
When the words that sound like a position are themselves in the text ("change the second week to the third week" over a \
text that says "the second week"), they are the words to change: old "second week", new "third week", which "?".
Two changes are two steps. An edit that isn't about changing or removing particular words has no steps: style, length, \
tone, grammar, translation, adding something, moving something, or plain new text said to replace the whole."""

SYSTEM = f"""You write training data for a voice-editing tool. Reply with JSON only.

{RULES}

Each row is {{"text": the text, "said": what the recognizer heard, "steps": [{{"op", "which", "old", "new"}}]}}; "new" is left \
out for remove. "said" is realistic recognizer output: about half sentence-cased with a period, half lowercase without; some \
with a filler or a restart. People phrase edits in many ways, not only "change X to Y": use many different ones.
Texts: everyday invented messages, emails, notes, documents and prompts, 1 to 4 sentences unless asked otherwise. In the \
texts a repeated word must sound natural. Vary topics, words, and names from many cultures. Never use the same repeated \
word twice in a batch. No real people or personal details, and nothing you know about the person you are working for. \
Never use: {", ".join(BLOCK)}."""

TOPICS = ["cooking", "a house move", "code review", "a school trip", "travel", "gardening", "a band", "a budget", "a bug report", "a wedding", "health",
          "a novel", "opening hours", "sports", "a job advert", "a meeting", "retail", "biology", "history", "weather", "car repair", "a contract", "music", "pets"]
ASK = {
    "nth": "every text has some word (a noun, verb, adjective, number, name or small word) two to six times, and the edit changes one of them by its position: first to sixth, 2nd, "
           "last, second to last, third from the end, the middle one of three. Mostly plain ways of saying it. In about 1 row in 8 there are fewer than the number said; still give the steps as said.",
    "loose": "every text has some word two to six times, and the edit changes one of them by its position, said loosely: the position after the change (\"…, the third one\"), "
             "as its own sentence, with \"where it says\", a restart, a correction (\"the first, no, the second\"), politeness, or a remark on what it shouldn't be.",
    "several": "every row changes more than one place: the first two, the first and the third, all but the last, every one, or two or three separate changes in one breath joined in "
               "different ways (and, then, a comma, also), with and without positions, sometimes different words.",
    "remove": "every row removes a word or a few words, half of them by position (the text has the word more than once), half without; said many ways (remove, delete, take out, drop, get rid of, lose, scratch, cut).",
    "inside": "every text holds a phrase that sounds like a position (\"the last bus\", \"second week\", \"first floor\", \"third draft\"), and the edit changes or removes that phrase or a "
              "word of it. In a third of the rows the word also repeats elsewhere, and a position is really meant.",
    "plain": "every row changes one word or short phrase that is in the text once, without a position (which \"?\"): change, replace, swap, should be, make that, it's X not Y, I meant. "
             "Some new phrases hold \"to\", \"and\" or \"with\" (\"Tuesday to Thursday\").",
    "sound": "the recognizer misheard the word to change: \"said\" has a word that sounds like the one in the text but is spelled otherwise (a homophone, a near miss, or a name), and "
             "old is the word as it is in the text. A third with a position. Never where two words in the text could be meant.",
    "spelled": "the new word, usually a name or a term, is spelled letter by letter (\"change Jon to J O H N\"), sometimes said first; new is exactly as said, letters and all. A third with a position.",
    "other": "NO row has steps: give []. Style, length, tone, grammar, translation, lists, adding or moving something, questions, and in a third of the rows plain new text said to replace "
             "the whole, some of it with words like first, second, last, change or remove (\"let's change trains at the second stop\").",
    "long": "texts of 80 to 200 words. The edit changes or removes something by position, or without one, among a word that repeats three to eight times; a quarter have no steps.",
}


def ask(kind, k):
    r = R(f"ops1-{kind}-{k}")
    return (f"Write {ROWS} rows. In this batch, {ASK[re.sub('^[hg]-', '', kind)]}\nTopics to draw on: {', '.join(r.sample(TOPICS, 6))}."
            '\nReply: {"rows": [{"text": "...", "said": "...", "steps": [...]}, ...]}')


def line(s):
    """A step as the model writes it."""
    clean = lambda t: " ".join(str(t).split())
    parts = [s["op"], clean(s["which"]), clean(s["old"])] + ([clean(s["new"])] if s["op"] == "change" else [])
    if s["op"] not in ("change", "remove") or not all(parts) or any("|" in p for p in parts): raise ValueError(f"step {s}")
    return " | ".join(parts)


def write_rows():
    todo = [(kind, k) for kind, n in CALLS.items() for k in range(n) if not (OUT / "write" / f"{kind}-{k:02}.json").exists()]
    def one(job):
        def rows():
            got = claude_json(SYSTEM, ask(*job))["rows"]
            return [{"text": r["text"].strip(), "said": " ".join(r["said"].split()), "reply": "\n".join(map(line, r["steps"])) or "NONE"} for r in got]
        write(OUT / "write" / f"{job[0]}-{job[1]:02}.json", tries(job, rows))
    pool(todo, one)


def written_rows():
    seen = set()
    for f in sorted((OUT / "write").glob("*.json")):
        for i, r in enumerate(jl(f)):
            key = (r["text"].lower(), r["said"].lower())
            if key not in seen:
                seen.add(key)
                yield {"id": f"{f.stem}-{i:02}", "kind": f.stem.rsplit("-", 1)[0], **r}


def check():
    done = {x["id"] for f in (OUT / "check").glob("*.json") for x in jl(f)}
    rows = [r for r in written_rows() if r["id"] not in done]
    R("ops1-check").shuffle(rows)
    first = len(list((OUT / "check").glob("*.json")))
    system = ("You edit text by hand, exactly as asked. Reply with JSON only. Each item has a text and an edit of it that someone said out loud, as a speech recognizer "
              "wrote it, so a word may be misheard. If the edit is about changing or removing particular words, give the whole text with only that done: count repeated words "
              "with care, whole words in any casing, from the start of the text. A new word spelled letter by letter goes in as the word. Fix nothing else but the spacing and, at a sentence's "
              "start, the capital. If it asks for a place that isn't there, give \"MISSING\". If the edit is anything else (style, length, tone, grammar, translation, adding, moving, or "
              "plain new text), give \"NONE\".")
    def one(job):
        n, batch = job
        user = json.dumps({str(i): {"text": r["text"], "said": r["said"]} for i, r in enumerate(batch)}, ensure_ascii=False) + '\nReply: {"rows": {"0": "the text", ...}}'
        got = tries(("check", n), lambda: {i: c["rows"][str(i)] for c in [claude_json(system, user)] for i in range(len(batch))})
        write(OUT / "check" / f"{n:03}.json", [{"id": r["id"], "text": got[i]} for i, r in enumerate(batch)])
    pool([(first + n, rows[i:i + CHECK_BATCH]) for n, i in enumerate(range(0, len(rows), CHECK_BATCH))], one)


def loose(s):
    """For comparing with the hand-made edit: casing, commas, end marks and a/an aside."""
    return re.sub(r"\ban\b", "a", re.sub(r"[,.!?;:]+(?=\s|$)", "", norm(s)).lower())


def beyond(reply, text):
    """Every step's words are in the text, but some step asks for more of them than there are."""
    steps = [l.split(" | ") for l in reply.split("\n")]
    count = lambda s: [abs(int(n)) for n in re.findall(r"-?\d+", s[1])]
    return all(places(s[2], text) for s in steps) and any(n > len(places(s[2], text)) for s in steps for n in count(s))


def why_not(r, by_hand):
    """Why a row is dropped, or None."""
    if by_hand is None: return "unchecked"
    if r["reply"] == "NONE": return None if by_hand.strip() == "NONE" else "disagree"
    if beyond(r["reply"], r["text"]): return None if by_hand.strip() == "MISSING" else "disagree"
    got, how = applied(r["reply"], r["text"])
    return "void" if how != "ok" else None if loose(got) == loose(by_hand) else "disagree"


def chat(r):
    return [{"role": "system", "content": PROMPT}, {"role": "user", "content": f"Text: {r['text']}\nSaid: {r['said']}"}]


def build():
    hand = {x["id"]: x["text"] for f in (OUT / "check").glob("*.json") for x in jl(f)}
    personal = cc_personal()
    assert personal, "no personal strings to scan for: set git config user.name or CC_PERSONAL"
    grams = lambda s: {tuple(w[i:i + 6]) for w in [re.findall(r"\w+", s.lower())] for i in range(len(w) - 5)}
    known = set()
    for p in ["bench/cases.jsonl", "training/heldout.jsonl", "training/edit_ops_cases.jsonl"]:
        for r in jl(Path(p)): known |= grams(r.get("selection") or r.get("text") or "")
    rows, drops, kept = list(written_rows()), Counter(), []
    held = lambda r: r["kind"][:2] in ("h-", "g-")
    held_grams = set().union(*(grams(r["text"]) for r in rows if held(r)))
    for r in rows:
        both = r["text"] + " " + r["said"]
        why = ("personal" if personal.search(both) else "blocked" if BLOCK_RE.search(both) else "bench" if grams(r["text"]) & known
               else "held" if not held(r) and grams(r["text"]) & held_grams else why_not(r, hand.get(r["id"])))
        if why: drops[f"{r['kind']}:{why}"] += 1
        else: kept.append(r)
    write(OUT / "items.jsonl", kept)
    for path, mark in ((DEV, "h-"), (HELDOUT, "g-")):
        write(path, [{"id": r["id"], "set": "held" if mark == "g-" else "dev", "kind": r["kind"][2:], "said": r["said"], "text": r["text"], "steps": r["reply"],
                      "want": None if r["reply"] == "NONE" or beyond(r["reply"], r["text"]) else [applied(r["reply"], r["text"])[0]]}
                     for r in kept if r["kind"].startswith(mark)])
    chats = [{"messages": chat(r) + [{"role": "assistant", "content": r["reply"]}]} for r in kept if not held(r)]
    R("ops1-train").shuffle(chats)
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
    cups = "The red cup, the red plate and the red bowl."
    row = lambda *steps: {"text": cups, "reply": "\n".join(map(line, steps)) or "NONE"}
    third = row({"op": "change", "which": 3, "old": "red", "new": "blue"})
    assert third["reply"] == "change | 3 | red | blue"
    assert why_not(third, "The red cup, the red plate and the blue bowl.") is None
    assert why_not(third, "The red cup, the blue plate and the red bowl.") == "disagree" and why_not(third, None) == "unchecked"
    fifth = row({"op": "remove", "which": "5", "old": "red"})
    assert why_not(fifth, "MISSING") is None and why_not(fifth, cups) == "disagree"
    assert why_not(row(), "NONE") is None and why_not(row({"op": "remove", "which": "1", "old": "green"}), "MISSING") == "void"
    assert why_not(row({"op": "change", "which": "not 1", "old": "red", "new": "B L U E"}), "The red cup, the blue plate and the blue bowl.") is None
    assert set(ASK) == {re.sub("^[hg]-", "", k) for k in CALLS}
    print("ok,", sum(CALLS.values()), "calls,", sum(CALLS.values()) * ROWS, "rows")


if __name__ == "__main__":
    {"write": write_rows, "check": check, "build": build, "test": test}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
