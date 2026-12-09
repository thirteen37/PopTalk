#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Training data for the general formatter LoRA (#170): an E2B adapter that lays out cleaned-up dictation in whatever
style prompt it gets, built-in, edited or the owner's own. Run from the repo root via make_data_format.zsh. FMT_SET
names the set (format1, format2, …): its files are training/out/FMT_SET, training/lora-FMT_SET.yaml and
training/samples-FMT_SET.jsonl.

  format_data.py write    Claude writes styles and inputs (`claude -p`, gen.py's claude_json), one file per call in
                          out/write/; only calls not made yet run. Call kinds: own (invented styles), edited (the
                          built-ins with rules added or dropped), shipped (the built-ins as they are), and h-* (the
                          same three for the held-out set, never trained on), and focus (#193: own styles that each
                          state a lowercase start, ordinal words or both).
  format_data.py teach    → out/teach.jsonl: every written style × input that keeps the brief, deduped, sharing no
                          6-word run with a bench or held-out case, and free of the runner's personal details; the
                          teacher (PoptalkDatagen format, Claude through the app's Pipeline.format) answers it.
  format_data.py build    → out/items.jsonl: rows whose reply passed the app's word check and the writer's checks
                          (`row_fails`, with the checks the style's prompt implies), held-out rows apart →
                          bench/format-heldout.jsonl (FMT_HELDOUT=keep: the set as it is, its rows not taught and
                          its texts kept out like the bench's); drop counts in out/stats.json
  format_data.py split    → out/data/{train,valid}.jsonl from out/rendered.jsonl (PoptalkDatagen render-format); valid
                          holds about 5% of the written styles whole, so it measures styles never trained on. Syncs
                          the set's yaml's iters to one epoch.
  format_data.py scan     fails on any built row with the runner's name, handle or email (gen.py cc_personal)

Env: FMT_OWN, FMT_EDITED, FMT_SHIPPED, FMT_FOCUS (writer calls; defaults 70, 30, 20, 0), FMT_H_OWN, FMT_H_EDITED,
FMT_H_SHIPPED (held-out calls; 6, 3, 2), FMT_JOBS (writer calls at once, 6), CC_PERSONAL (extra comma-separated personal strings),
DG (the PoptalkDatagen binary, .build/release/PoptalkDatagen)."""
import json
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from contamination import BLOCK  # noqa: E402
from gen import R, cc_personal, cc_text, claude_json, jl, write  # noqa: E402

SET = os.environ.get("FMT_SET", "format1")
OUT = Path(f"training/out/{SET}")
BENCH = Path("bench/format-cases.jsonl")
HELDOUT = Path("bench/format-heldout.jsonl")
KEEP_HELDOUT = os.environ.get("FMT_HELDOUT") == "keep"
CONFIG = Path(f"training/lora-{SET}.yaml")
SAMPLES = Path(f"training/samples-{SET}.jsonl")
STYLES_PER_CALL, INPUTS_PER_STYLE = 3, 12
HELD_PER_STYLE = 3
# The checks a style can declare; `row_fails` runs them on the teacher's output.
CHECKS = {"one_line", "all_lowercase", "no_final_period", "no_list", "lowercase_start", "ordinal_words"}
I_WORDS = {"I", "I'm", "I'll", "I've", "I'd"}
DIGIT_ORDINAL = re.compile(r"\b\d+(?:st|nd|rd|th)\b")
ORDINAL_WORD = r"(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)"
# #193: rules a style's prompt states, checked whatever the writer declared (format1's writer declared neither).
LOWER_START = re.compile(r"(?im)^\W*(?:(?:start|begin)s?(?: the \w+)? with a lower-?case|lower-?case the (?:first|opening) "
                         r"(?:letter|word)|(?:the )?first (?:letter|word) (?:is |in )?lower-?case)")
ORDINALS_STAY = re.compile(rf"(?i)(?:ordinal|[\"“]{ORDINAL_WORD}[\"”])[^.\n]{{0,60}}\b(?:stays?|alone|as words?|as they are|as written)\b"
                           rf"|\bleave\b[^.\n]{{0,30}}(?:ordinal|[\"“]{ORDINAL_WORD}[\"”])")  # an ordinal word in quotes
ORDINALS_TO_DIGITS = re.compile(rf"(?i)\b{ORDINAL_WORD}\b\W{{0,3}}\s*(?:→|->|becomes|to)\s*\W?\w*\s*\d+(?:st|nd|rd|th)"
                                r"|ordinals?\b[^.\n]{0,25}\bdigits|ordinals too")
LIST_LINE = re.compile(r"^[ \t]*(?:[-*•–]|\d{1,2}[.)])[ \t]+", re.M)  # Pipeline.listMarker
# Names the format bench cases use: kept out of written rows, like contamination.BLOCK for the cleanup bench.
FORMAT_BLOCK = ["Marta", "Leo", "Hannah", "Omar", "Lena", "Priyanka", "Theo", "Ola", "Kai", "Grace", "Wren", "Sol", "Dev",
                "Mia", "Max", "Ivy", "Rosa", "Eli", "Bo", "Nadia", "Tom", "Morgan", "Riley", "Jordan", "Casey", "Sam"]

DESTINATIONS = [
    "a team chat channel", "texts to family", "a group chat with friends", "an email to a colleague", "an email to a client",
    "an email to a landlord or school", "a support ticket", "a git commit message", "a pull request description",
    "a code review comment", "a prompt to an AI coding agent in a terminal", "a prompt to a chat assistant",
    "meeting notes", "a personal journal", "a shopping or packing list note", "a recipe card", "a short social post",
    "a calendar event description", "a customer support reply", "a parents' group chat", "release notes",
    "a project status update", "a gaming community chat", "a formal letter", "a to-do app task", "lecture notes",
    "a sales follow-up", "a newsletter blurb", "an incident report", "a doctor's office message"]
CONVENTIONS = [
    "every number as digits", "numbers one to nine as words, 10 and up as digits", "ordinals as digits (1st, 22nd)",
    "ordinals spelled out (first, twenty-second)", "months shortened (Jan, Feb, Sept)", "months shortened with a period (Jan., Feb.)",
    "months in full", "weekdays shortened (Mon, Tue)", "times like 7pm", "times like 7 PM", "times like 7 p.m.",
    "times like 7:00 pm (minutes always shown)", "all lowercase", "lowercase first letter, no final period",
    "sentence case", "never a list, one line", "lists with \"- \"", "lists with \"* \"", "lists with \"• \"",
    "numbered lists \"1. \" for steps", "numbered lists \"1) \"", "list items each end with a period",
    "list items start with a capital", "list items start lowercase", "a paragraph per topic", "every sentence on its own line",
    "greeting and sign-off on their own lines", "greeting kept on the first line with the text",
    "no exclamation marks (a period instead)", "a colon before every list", "two items stay in the sentence, lists from three",
    "lists from two items", "a blank line between list and text", "percent written as %", "percent written as the word"]
TOPICS = [
    "a product launch", "a flaky test", "a database migration", "a team offsite", "a kid's school trip", "a dentist visit",
    "a broken boiler", "a book club", "a birthday dinner", "a quarterly budget", "an API rate limit", "a hiring loop",
    "a conference talk", "a wedding", "a car repair", "a garden project", "a marathon", "a vet appointment",
    "a holiday rota", "an invoice dispute", "a design review", "a login bug", "a data export", "a moving day",
    "a volunteer shift", "a podcast episode", "a sales pipeline", "a security patch", "a yoga class", "a camping trip",
    "an onboarding plan", "a newsletter", "a lease renewal", "a translation project", "a board game night",
    "a server outage", "a refactor", "a grant application", "a science fair", "a charity bake sale"]

SYSTEM = """You write training data for PopTalk, a Mac dictation app. After the user dictates, a cleanup step hands \
over clean text, and a formatter then lays it out in the style the user set up for the app it goes into. Each style \
is a prompt the user writes in Settings. You write styles and the cleaned-up texts the formatter gets. Reply with \
JSON only, no other text.

What the formatter may change, and so all a style may ask for: capitalization, punctuation, line breaks, blank \
lines, list markers, and how a number, date or time is written ("December" or "Dec", "six" or "6", "third" or "3rd", \
"7 pm" or "7pm"). It may never add, drop, change or reorder a word: so no style may ask for a greeting or sign-off \
that wasn't said, a heading, shorter text, other words, 24-hour times, "3 Dec" from "December 3rd" (a reorder), \
emoji, or a translation. When it makes a list it may drop the "and" or "or" before the last item, nothing else.

Cleaned-up text (the formatter's input) looks like this: sentence case with commas and periods; numbers 10 and up \
as digits and zero to nine as words ("two people", "15 minutes"), "first" and "tenth" alone as words, compound \
ordinals as digits ("21st"); times as "3:30 PM" or "7 PM"; months and weekdays in full; one paragraph, unless the \
speaker said "new line" or "new paragraph" (a line break there) or dictated a list item by item (already one item \
per line). Enumerations stay inline ("we need tape, labels and boxes"). Spoken self-corrections and fillers are \
already gone. It reads like natural speech: run-on in places, informal, not polished.

Content: everyday made-up text. Invented people (common first names from many cultures, sometimes with surnames), \
invented companies, products and projects; real public software and tools are fine. No real people, addresses, \
phone numbers or personal details; emails and links use example domains. Never use anything you know about the \
person you are working for: not their name, handle, email or details. Never use these names or terms: {block}. Vary \
topics, sentence shapes and openings; no two texts alike."""

STYLE_SCHEMA = """{"name": "2 to 4 words", "prompt": "the style's whole prompt, as the user typed it", \
"checks": [...], "inputs": [INPUT, ...]}"""
EDIT_SCHEMA = """{"base": "chat" | "email" | "prompt", "name": "the built-in's name", "drop": ["a rule line of the \
built-in's prompt to delete, copied exactly", ...], "add": "the rule lines to add at the end, one per line, starting \
\\"- \\"", "checks": [...], "inputs": [INPUT, ...]}"""
SHIPPED_SCHEMA = """{"base": "chat" | "email" | "prompt", "inputs": [INPUT, ...]}"""
INPUT_SCHEMA = """INPUT is {"text": "the cleaned-up text", "list": true if the formatted text should have a list \
under this style, else false, "must": ["short exact strings the formatted text must contain, from this style's \
rules: a converted date, time or number, a list line such as \\"- tape\\", a greeting line"], "must_not": ["exact \
strings it must not contain, such as the form a rule converts away"], "opens_with_name": true if the text's first \
word is a name, product, brand or acronym, else false}. Put in "must" and "must_not" only what the \
style's rules decide; where they leave it open (say, the case of a list item's first letter), leave it out. Both may \
be [] when the style changes nothing checkable in that text."""
CHECKS_NOTE = """"checks" lists the ones of these the style always demands, for every text: "one_line" (no line \
break the text didn't have), "all_lowercase", "no_final_period", "no_list", "lowercase_start" (the first letter \
lowercase, unless the first word is "I", a name or an acronym), "ordinal_words" (ordinal words such as "first" are \
never turned into digits)."""
INPUTS_NOTE = """For each style write {n} texts that would plausibly be dictated into where the style is used: \
{short} short (3 to 25 words), {medium} medium (26 to 60) and {long} long (61 to 150). Across a style's texts, \
include: an enumeration of three or more parallel items, one of only two items, numbers, dates or times in the \
forms the cleanup leaves, a text the style leaves almost unchanged, and, where it fits the destination, a greeting \
and sign-off. One text in four has a line break or a dictated list already in it, which every style keeps. Topics \
for this call: {topics}, and anything else that fits."""


FOCUS_RULES = [
    "the text starts with a lowercase letter, unless its first word is \"I\" (or I'm, I'll), a name or an acronym",
    "the text starts with a lowercase letter, unless its first word is \"I\" (or I'm, I'll), a name or an acronym",
    "counts become digits (\"three\" → \"3\") but ordinal words stay words (\"first\", \"second\", \"third\")",
    "small numbers as digits, ordinal words (\"first\", \"second\") left as words",
    "a lowercase first letter (not for \"I\", names or acronyms), and ordinal words such as \"first\" stay words "
    "while counts become digits",
    "a lowercase first letter (not for \"I\", names or acronyms) and ordinal words left as written"]
FOCUS_INPUTS = """For a style with a lowercase start: about half its texts open with an ordinary word (\"Adds\", \
\"Welcome\", \"Quick\", \"The\"), the others with \"I\", \"I'm\", a person's name, a product or an acronym (\
\"opens_with_name\" true for a name, product or acronym). For a style that keeps ordinal words: most texts use one or \
two ordinal words (\"our first try\", \"the second floor\", \"for the third time\") beside counts the style turns \
into digits, and some use \"first\" or \"second\" in other senses (\"at first\", \"just a second\")."""


def call_plan():
    """(kind, k): writer calls, held-out ones (h-own etc.) apart."""
    n = lambda key, d: int(os.environ.get(key, d))
    return ([("own", k) for k in range(n("FMT_OWN", 70))] + [("edited", k) for k in range(n("FMT_EDITED", 30))]
            + [("shipped", k) for k in range(n("FMT_SHIPPED", 20))] + [("focus", k) for k in range(n("FMT_FOCUS", 0))]
            + [("h-own", k) for k in range(n("FMT_H_OWN", 6))]
            + [("h-edited", k) for k in range(n("FMT_H_EDITED", 3))] + [("h-shipped", k) for k in range(n("FMT_H_SHIPPED", 2))])


def builtin():
    """The built-in styles as the app has them (PoptalkDatagen format-styles), by id."""
    dg = os.environ.get("DG", ".build/release/PoptalkDatagen")
    out = subprocess.run([dg, "format-styles"], capture_output=True, text=True, check=True).stdout
    return {s["id"]: s for s in map(json.loads, out.splitlines())}


def prompt(kind, k, styles):
    r = R(f"format-{kind}-{k}")
    held = kind.startswith("h-")
    topics = ", ".join(r.sample(TOPICS[1::2] if held else TOPICS[::2], 4))  # held-out calls get their own topics
    sizes = dict(n=INPUTS_PER_STYLE, short=4, medium=5, long=3)
    inputs = INPUTS_NOTE.format(topics=topics, **sizes) + "\n\n" + INPUT_SCHEMA
    shown = "\n\n".join(f"Built-in style {s['name']} (base \"{i}\"), its prompt:\n<<<\n{s['prompt']}\n>>>" for i, s in styles.items())
    base = kind.removeprefix("h-")
    if base == "own":
        where = r.sample(DESTINATIONS, STYLES_PER_CALL)
        conv = [", ".join(r.sample(CONVENTIONS, 3)) for _ in where]
        ideas = "\n".join(f"- for {w}: for instance {c} (pick what fits, add your own)" for w, c in zip(where, conv))
        return (f"Invent {STYLES_PER_CALL} formatting styles a user might set up, one each:\n{ideas}\n\n"
                "Write each prompt the way a user would in a settings box, in your own words: some a terse line or two, "
                "some a list of rules like the built-ins below, and about half with one to three worked examples in the "
                "built-ins' layout (\"Example 1\", the text in <transcript>…</transcript>, then the result). Each rule "
                "must be possible without adding, dropping or reordering a word. State number, date and time rules "
                f"exactly.\n\n{shown}\n\n{CHECKS_NOTE}\n\n{inputs}\n\n"
                f'Reply {{"styles": [STYLE, …]}} with {STYLES_PER_CALL} styles, STYLE = {STYLE_SCHEMA}')
    if base == "focus":
        where = r.sample([d for d in DESTINATIONS if "chat" not in d and "texts" not in d], STYLES_PER_CALL)
        conv = [", ".join(r.sample([c for c in CONVENTIONS if "lowercase" not in c and "ordinal" not in c], 2)) for _ in where]
        rules = r.sample(FOCUS_RULES, STYLES_PER_CALL)
        ideas = "\n".join(f"- for {w}: {rule}; and, for instance, {c} (pick what fits, add your own)"
                          for w, rule, c in zip(where, rules, conv))
        return (f"Invent {STYLES_PER_CALL} formatting styles a user might set up, one each:\n{ideas}\n\n"
                "Write each prompt the way a user would in a settings box, in your own words: some a terse line or two, "
                "some a list of rules like the built-ins below, and about half with one to three worked examples in the "
                "built-ins' layout (\"Example 1\", the text in <transcript>…</transcript>, then the result) that show the "
                "rules above. Each rule must be possible without adding, dropping or reordering a word. State number, "
                "date and time rules exactly. A lowercase start is the first letter of the whole text only: later "
                "sentences keep their capitals, and the style is not all lowercase. Give a style with a lowercase start "
                "the check \"lowercase_start\", and one that keeps ordinal words the check \"ordinal_words\".\n\n"
                f"{shown}\n\n{CHECKS_NOTE}\n\n{inputs}\n\n{FOCUS_INPUTS}\n\n"
                f'Reply {{"styles": [STYLE, …]}} with {STYLES_PER_CALL} styles, STYLE = {STYLE_SCHEMA}')
    if base == "edited":
        conv = r.sample(CONVENTIONS, 6)
        return (f"Here are PopTalk's built-in styles. For each of the three, invent one edit a user would make to its "
                f"prompt: add one to three rule lines, and sometimes drop a rule line it replaces. Vary what the edits touch: layout, "
                f"lists, casing, punctuation, greetings and sign-offs as much as numbers and dates, and not the same kind "
                f"for all three. Ideas: {', '.join(conv)}. "
                f"Every rule must be possible without adding, dropping or reordering a word.\n\n{shown}\n\n{CHECKS_NOTE}\n\n"
                f'{inputs}\n\nReply {{"styles": [EDIT, EDIT, EDIT]}}, one per built-in, EDIT = {EDIT_SCHEMA}')
    return (f"Here are PopTalk's built-in styles, used as they are.\n\n{shown}\n\n{inputs}\n\n"
            f'Reply {{"styles": [SHIPPED, SHIPPED, SHIPPED]}}, one per built-in, SHIPPED = {SHIPPED_SCHEMA}')


def write_calls():
    from concurrent.futures import ThreadPoolExecutor
    styles = builtin()
    (OUT / "write").mkdir(parents=True, exist_ok=True)
    (OUT / "builtin.json").write_text(json.dumps(styles, indent=1, ensure_ascii=False) + "\n")
    path = lambda p: OUT / "write" / f"{p[0]}-{p[1]:03}.json"
    todo = [p for p in call_plan() if not path(p).exists()]
    system = SYSTEM.replace("{block}", ", ".join(BLOCK + FORMAT_BLOCK))
    print(f"write: {len(call_plan())} calls planned, {len(todo)} to make", file=sys.stderr)
    stop = []

    def one(p):
        for attempt in range(2):
            if stop:
                return
            try:
                u = {}
                reply = claude_json(system, prompt(*p, styles), u)
                assert isinstance(reply.get("styles"), list)
                write(path(p), reply["styles"])
                with open(OUT / "write" / "usage.jsonl", "a") as f:
                    f.write(json.dumps({"call": path(p).stem} | u) + "\n")
                return
            except (RuntimeError, ValueError, KeyError, AttributeError, AssertionError, subprocess.TimeoutExpired) as e:
                print(f"write {p}: try {attempt + 1}: {e}", file=sys.stderr)
                if re.search(r"rate.?limit|usage limit|limit reached|\b429\b|overloaded|quota", str(e), re.I):
                    stop.append(str(e))

    with ThreadPoolExecutor(int(os.environ.get("FMT_JOBS", "6"))) as ex:
        list(ex.map(one, todo))
    left = sum(not path(p).exists() for p in call_plan())
    print(f"write: {len(call_plan()) - left}/{len(call_plan())} calls done", file=sys.stderr)
    if stop:
        raise SystemExit(f"write stopped on a limit ({stop[0][:200]}); rerun to resume")


# ---------- checks ----------

def words(s):
    return re.findall(r"[\w']+", s.lower())


def sixgrams(s):
    w = words(s)
    return {tuple(w[i:i + 6]) for i in range(len(w) - 5)}


def apply_edit(default, drop, add):
    """A built-in's prompt with `drop`'s rule lines removed and `add`'s lines after its rules (before its examples);
    None when a dropped line isn't in it."""
    lines = default.split("\n")
    for d in drop:
        if d.strip() not in [l.strip() for l in lines]:
            return None
        lines = [l for l in lines if l.strip() != d.strip()]
    added = [a for a in (add or "").strip().split("\n") if a.strip()]
    if not added and not drop:
        return None
    rules_end = next((i for i, l in enumerate(lines) if l.startswith("Example ")), len(lines))
    while rules_end > 0 and not lines[rules_end - 1].strip():
        rules_end -= 1
    return "\n".join(lines[:rules_end] + added + lines[rules_end:])


def list_lines(s):
    return len(LIST_LINE.findall(s))


def first_word(s):
    m = re.search(r"[A-Za-z][\w']*", s)
    return m.group(0) if m else ""


def capital_inside(word, s):
    """Whether `word` is written with its capital somewhere in `s` other than a sentence's start: a name."""
    return any(not re.search(r"(?:^|[.!?:\n])\W*$", s[:m.start()]) for m in re.finditer(rf"(?<![\w']){re.escape(word)}(?![\w'])", s))


def implied_checks(prompt):
    """The checks a style's prompt states (#193): a lowercase start of the whole text (not "everything lowercase",
    not list items), ordinal words that stay words (unless the prompt also turns an ordinal word into digits)."""
    found = set()
    if LOWER_START.search(prompt):
        found.add("lowercase_start")
    if ORDINALS_STAY.search(prompt) and not ORDINALS_TO_DIGITS.search(prompt):
        found.add("ordinal_words")
    return found


def row_fails(inp, out, list_, must, must_not, checks, opens_with_name=None, common=None):
    """Why the teacher's formatted `out` breaks the writer's expectations for `inp`, or None. `opens_with_name`: the
    writer's word that the text's first word is a name, product or acronym; None, not said: then a first word also
    capitalized inside the text, or never seen in lowercase (`common`, the lowercase words of all inputs), is a name."""
    had = list_lines(inp)
    if list_ and list_lines(out) < max(2, had):
        return "list missing"
    if not list_ and list_lines(out) > had:
        return "list added"
    if miss := [m for m in must if m not in out]:
        return f"must {miss[0]!r}"
    if hit := [m for m in must_not if m in out]:
        return f"must_not {hit[0]!r}"
    if "one_line" in checks and out.count("\n") > inp.count("\n"):
        return "one_line"
    if "all_lowercase" in checks and out != out.lower():
        return "all_lowercase"
    if "no_final_period" in checks and out.rstrip().endswith(".") and not out.rstrip().endswith(".."):
        return "no_final_period"
    if "no_list" in checks and list_lines(out) > had:
        return "no_list"
    if "lowercase_start" in checks and (w := first_word(inp)):
        keeps = w in I_WORDS or (len(w) > 1 and w.isupper()) or bool(opens_with_name)
        name = keeps or (opens_with_name is None and (capital_inside(w, inp[inp.index(w) + len(w):])
                                                       or common is not None and w.lower() not in common))
        letter = next((c for c in out if c.isalpha()), "")
        if (keeps and letter.islower()) or (not name and letter.isupper()):
            return "lowercase_start"
    if "ordinal_words" in checks and len(DIGIT_ORDINAL.findall(out)) > len(DIGIT_ORDINAL.findall(inp)):
        return "ordinal_words"
    return None


def strings(v):
    return [x for x in v if isinstance(x, str) and x.strip()] if isinstance(v, list) else []


def styles_of(kind, k, rows, builtins):
    """A written call's styles as {style, checks, inputs}, or skipped ones as (None, why)."""
    base_kind = kind.removeprefix("h-")
    for n, s in enumerate(rows if isinstance(rows, list) else []):
        if not isinstance(s, dict):
            yield None, "not an object"
            continue
        checks = set(strings(s.get("checks")))
        if checks - CHECKS:
            yield None, "unknown check"
            continue
        if base_kind in ("own", "focus"):
            name, text = (s.get("name") or "").strip(), (s.get("prompt") or "").strip()
            if not name or len(text) < 20:
                yield None, "no prompt"
                continue
            style, written = {"id": f"{kind}-{k:03}-{n}", "name": name, "prompt": text}, text
        else:
            b = builtins.get(s.get("base"))
            if not b:
                yield None, "unknown base"
                continue
            if base_kind == "shipped":
                style, checks, written = b, set(), ""
            else:
                written = s.get("add") if isinstance(s.get("add"), str) else ""
                text = apply_edit(b["prompt"], strings(s.get("drop")), written)
                if not text:
                    yield None, "bad edit"
                    continue
                style = {"id": b["id"], "name": b["name"], "prompt": text}
        yield {"style": style, "written": written, "checks": sorted(checks), "kind": kind, "key": f"{kind}-{k:03}-{n}",
               "inputs": s.get("inputs") if isinstance(s.get("inputs"), list) else []}, None


def blocker():
    """Whether a text has a name the benches use: contamination.BLOCK any case, the format bench's names as written."""
    any_case = re.compile("|".join(rf"(?<!\w){re.escape(b)}(?!\w)" for b in BLOCK), re.I)
    as_written = re.compile("|".join(rf"(?<!\w){re.escape(b)}(?!\w)" for b in FORMAT_BLOCK))
    return lambda t: bool(any_case.search(t) or as_written.search(t))


def bench_grams():
    """6-word runs of the format bench, and of the held-out set when it is kept as it is (FMT_HELDOUT=keep)."""
    g = set()
    for c in jl(BENCH) + (jl(HELDOUT) if KEEP_HELDOUT else []):
        g |= sixgrams(c["input"]) | sixgrams(c["expected"])
    return g


def teach():
    """out/teach.jsonl (teacher input) and out/meta.jsonl (the writer's expectations), drops in out/teach_stats.json."""
    builtins = json.loads((OUT / "builtin.json").read_text())
    personal = cc_personal()
    blocked = blocker()
    taken, drops, items, meta = bench_grams(), Counter(), [], []
    seen = set()
    held_grams = set()
    files = sorted((OUT / "write").glob("*.json"), key=lambda p: (not p.stem.startswith("h-"), p.stem))  # held-out first
    for f in files:
        kind, k = f.stem.rsplit("-", 1)
        for s, why in styles_of(kind, int(k), jl(f), builtins):
            if why:
                drops[f"style: {why}"] += 1
                continue
            # Only what the writer wrote: the built-ins' own prompts are the app's.
            if personal and personal.search(s["written"]) or blocked(s["written"]):
                drops["style: personal or blocked name"] += 1
                continue
            if sixgrams(s["written"]) & taken:
                drops["style: overlaps bench"] += 1
                continue
            for j, i in enumerate(s["inputs"]):
                text = (i.get("text") or "").strip() if isinstance(i, dict) else ""
                if not text or len(text) > 1200 or not isinstance(i.get("list"), bool):
                    drops["input: malformed"] += 1
                    continue
                if personal and personal.search(text) or blocked(text):
                    drops["input: personal or blocked name"] += 1
                    continue
                g = sixgrams(text)
                if g & taken or (not kind.startswith("h-") and g & held_grams):
                    drops["input: overlaps bench or held-out"] += 1
                    continue
                if text.lower() in seen:
                    drops["input: duplicate"] += 1
                    continue
                seen.add(text.lower())
                if kind.startswith("h-"):
                    held_grams |= g
                    if KEEP_HELDOUT:
                        continue
                rid = f"{s['key']}-{j:02}"
                items.append({"id": rid, "style": s["style"], "input": text})
                meta.append({"id": rid, "kind": kind, "styleKey": s["key"], "checks": s["checks"], "list": i["list"],
                             "must": strings(i.get("must")), "must_not": strings(i.get("must_not")),
                             "words": len(text.split()),
                             "opensWithName": i["opens_with_name"] if isinstance(i.get("opens_with_name"), bool) else None})
    write(OUT / "teach.jsonl", items)
    write(OUT / "meta.jsonl", meta)
    (OUT / "teach_stats.json").write_text(json.dumps({"items": len(items), "drops": dict(drops)}, indent=1) + "\n")
    print(f"teach: {len(items)} rows, drops {dict(drops)}", file=sys.stderr)


def build():
    """out/items.jsonl (training rows: style, input, target) and bench/format-heldout.jsonl from the teacher's output."""
    builtins = json.loads((OUT / "builtin.json").read_text())
    teach_rows = {i["id"]: i for i in jl(OUT / "teach.jsonl")}
    meta = {m["id"]: m for m in jl(OUT / "meta.jsonl")}
    personal = cc_personal()
    drops, items, held = Counter(), [], []
    common = {w for i in teach_rows.values() for w in re.findall(r"(?<![\w'])[a-z][a-z']*", i["input"])}
    for o in jl(OUT / "teach_out.jsonl"):
        it, m = teach_rows[o["id"]], meta[o["id"]]
        if o.get("passed") is None:
            drops["no reply"] += 1
        elif not o["passed"]:
            drops["word check"] += 1
        elif why := row_fails(it["input"], o["output"], m["list"], m["must"], m["must_not"],
                              set(m["checks"]) | implied_checks(it["style"]["prompt"]), m.get("opensWithName"), common):
            drops[why.split(" ")[0] if why.startswith("must") else why] += 1
        elif personal and personal.search(o["output"]):
            drops["personal"] += 1
        elif m["kind"].startswith("h-"):
            held.append((it, m, o["output"]))
        else:
            items.append(it | {"target": o["output"], "kind": m["kind"], "styleKey": m["styleKey"]})
    unchanged = [i for i in items if i["target"] == i["input"]]
    cap = len(items) // 5  # rows the style leaves as they are: at most 1 in 5
    keep_ids = {i["id"] for i in unchanged[:cap]}
    drops["unchanged over the 20% cap"] += len(unchanged) - len(keep_ids)
    items = [i for i in items if i["target"] != i["input"] or i["id"] in keep_ids]
    write(OUT / "items.jsonl", items)
    if not KEEP_HELDOUT:
        write_heldout(held, builtins)
    n = sum(1 for o in jl(OUT / "teach_out.jsonl") if not meta[o["id"]]["kind"].startswith("h-"))
    stats = {"teacherRows": n, "kept": len(items), "dropRate": round(1 - len(items) / max(n, 1), 3), "drops": dict(drops),
             "byKind": dict(Counter(i["kind"] for i in items)), "heldout": sum(1 for _ in jl(HELDOUT)),
             "unchanged": len(keep_ids)}
    (OUT / "stats.json").write_text(json.dumps(stats, indent=1) + "\n")
    print(f"build: {json.dumps(stats)}", file=sys.stderr)


def write_heldout(held, builtins):
    """bench/format-heldout.jsonl: up to HELD_PER_STYLE cases per held-out style, short to long, as FormatCase lines.
    An own style's id is its key; an edited built-in carries its whole prompt. Shipped Chat is code rules only and
    shipped Email and Prompt skip 25 words or fewer, so those cases are left out: the bench wouldn't call the model."""
    by = {}
    for it, m, out in held:
        by.setdefault(m["styleKey"], []).append((it, m, out))
    cases = []
    for key, rows in sorted(by.items()):
        style = rows[0][0]["style"]
        shipped = key.startswith("h-shipped")
        if shipped:
            rows = [r for r in rows if r[0]["style"]["id"] != "chat" and r[1]["words"] > 25]
        rows.sort(key=lambda r: r[1]["words"])
        pick = [rows[round(i * (len(rows) - 1) / (HELD_PER_STYLE - 1))] for i in range(HELD_PER_STYLE)] if len(rows) >= HELD_PER_STYLE else rows
        for it, m, out in dict((r[0]["id"], r) for r in pick).values():
            c = {"id": f"fh-{it['id'].removeprefix('h-')}", "style": style["id"], "input": it["input"], "expected": out}
            if not shipped:
                c["prompt"] = style["prompt"]
            cases.append(c)
    write(HELDOUT, cases)


def split():
    """out/data/{train,valid}.jsonl: about 5% of written styles whole in valid (shipped rows: 5% of rows); one epoch's
    iters into the set's yaml."""
    items = {i["id"]: i for i in jl(OUT / "items.jsonl")}
    rows = jl(OUT / "rendered.jsonl")
    assert all(r["messages"][-1]["content"] == items[r["id"]]["target"] and r["messages"][0]["role"] == "system"
               for r in rows), "a row didn't render as a format chat"
    keys = sorted({items[r["id"]]["styleKey"] for r in rows if items[r["id"]]["kind"] != "shipped"})
    R("format-split").shuffle(keys)
    held = set(keys[:max(1, round(len(keys) * 0.05))])
    shipped = [r["id"] for r in rows if items[r["id"]]["kind"] == "shipped"]
    R("format-split-shipped").shuffle(shipped)
    held_rows = set(shipped[:round(len(shipped) * 0.05)])
    is_valid = lambda r: items[r["id"]]["styleKey"] in held or r["id"] in held_rows
    train = [{"messages": r["messages"]} for r in rows if not is_valid(r)]
    valid = [{"messages": r["messages"]} for r in rows if is_valid(r)]
    R("format-train").shuffle(train)
    write(OUT / "data" / "train.jsonl", train)
    write(OUT / "data" / "valid.jsonl", valid)
    n = len(train)
    steps = n // 4
    text = CONFIG.read_text()
    text = re.sub(r"(?m)^iters: \d+", f"iters: {steps * 4}", text)
    text = re.sub(r"(arguments: \[1\.0e-4, )\d+", rf"\g<1>{steps}", text)
    text = re.sub(r"(?m)^steps_per_eval: \d+", f"steps_per_eval: {steps * 2}", text)
    CONFIG.write_text(text)
    longest = max(sum(len(m["content"]) for m in r["messages"]) for r in rows)
    print(f"split: train {n}, valid {len(valid)} ({len(held)} of {len(keys)} written styles whole); "
          f"iters {steps * 4}; longest row {longest} chars", file=sys.stderr)
    SAMPLES.write_text(
        "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows[:: max(1, len(rows) // 30)][:30]))


def scan():
    """Exit 1 on any built row, the held-out set or the samples with the runner's personal details."""
    personal = cc_personal()
    assert personal, "no personal strings to scan for: set git config user.name or CC_PERSONAL"
    hits = [(p, n) for p in [OUT / "items.jsonl", OUT / "data" / "train.jsonl", OUT / "data" / "valid.jsonl", HELDOUT,
                             SAMPLES] if p.exists()
            for n, line in enumerate(p.read_text().splitlines(), 1) if personal.search(cc_text(json.loads(line)))]
    if hits:
        sys.exit(f"scan: {len(hits)} rows with personal details, e.g. {hits[:3]}")
    print("scan: no personal details", file=sys.stderr)


if __name__ == "__main__":
    {"write": write_calls, "teach": teach, "build": build, "split": split, "scan": scan}.get(
        sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
