"""Can a model read a spoken edit into steps ("change | 3 | red | blue"), so that code only finds the place and never
has to understand the wording? Base Gemma, no adapter, greedy. Cases are invented (edit_ops_cases.jsonl).
  uv run --project training python training/edit_ops.py e2b|e4b [--text] [--set dev|held|all] [--cases FILE] [--show]
  python3 training/edit_ops.py test      the applying code alone, no model
--text: the model sees the text being edited too, not only what was said. A step that doesn't fit the text voids the
reply. Prints, per kind, cases right, and how the wrong ones went: `void` and `none` would leave the text to the edit
model, `wrong` would damage it."""
import argparse, json, re, sys, time
from collections import Counter, defaultdict
from difflib import SequenceMatcher
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))

TASK = """\
Someone edits a text by voice. Turn what they said into steps, one per line:
change | which | words in the text | new words
remove | which | words in the text
"which" says which one is meant when the words are there more than once: 1 for the first, 2 for the second, -1 for the \
last, -2 for the one before the last, 1,2 for the first two, all for every one, or ? when they don't say.
Copy the words as said, without the words that only say which one, that point ("the word", "where it says"), or that \
are polite. Two changes are two lines. If it isn't about changing or removing particular words (make it shorter, fix \
the grammar, translate it), reply NONE."""
SHOTS = [  # said, text, steps
    ("change the third lamp to candle", "A lamp, a lamp, a lamp and a lamp.", "change | 3 | lamp | candle"),
    ("make it friendlier", "Send me the files.", "NONE"),
    ("change Monday to Tuesday", "See you on Monday.", "change | ? | Monday | Tuesday"),
    ("take out the last very", "It was very, very late.", "remove | -1 | very"),
    ("the second goat should be sheep, please", "One goat and another goat.", "change | 2 | goat | sheep"),
    ("change the first tea to coffee and the second one to juice", "Some tea, more tea, no tea.", "change | 1 | tea | coffee\nchange | 2 | tea | juice"),
    ("change the second act to the final act", "The second act was long, the first act was not.", "change | ? | second act | final act"),
    ("replace every boat with ship", "The boat passed a boat.", "change | all | boat | ship"),
    ("translate this to Spanish", "Good morning.", "NONE"),
    ("swap north for south in the next to last place", "Go north, then north, then north.", "change | -2 | north | south"),
    ("change the first two apples to pears", "Apples, apples and apples.", "change | 1,2 | apples | pears"),
    ("change cat to dog and bird to fish", "The cat saw the bird.", "change | ? | cat | dog\nchange | ? | bird | fish"),
    ("add a line about parking", "The show starts at eight.", "NONE"),
    ("change the last green to a pale green", "The green door and the green gate.", "change | -1 | green | a pale green"),
]


def chat(said, text, with_text):
    ask = lambda s, t: f"Text: {t}\nSaid: {s}" if with_text else s
    m = []
    for i, (s, t, r) in enumerate(SHOTS):
        m += [{"role": "user", "content": (TASK + "\n\n" if i == 0 else "") + ask(s, t)}, {"role": "assistant", "content": r}]
    return m + [{"role": "user", "content": ask(said, text)}]


ARTICLES = ("the", "a", "an")
WORD = re.compile(r"[\w'’]+")


def low(s): return [w.lower().replace("’", "'") for w in WORD.findall(s)]


def places(x, text): return [m.span() for m in re.finditer(rf"(?<!\w){re.escape(x)}(?!\w)", text, re.I)]


def spelled(m):
    """The letters as one word; the same word said just before them ("braai B R A A I") goes."""
    word, said = "".join(re.findall(r"\w", m[2])).lower(), m[1] or ""
    return word if not said or SequenceMatcher(None, said.lower(), word).ratio() >= 0.6 else m[0][:m.start(2) - m.start()] + word


def step(line, text):
    """The (start, end, new) swaps of one line, or None when it doesn't fit the text."""
    parts = [p.strip() for p in line.split("|")]
    if len(parts) != {"change": 4, "remove": 3}.get(parts[0].lower(), 0): return None
    which, x = parts[1], parts[2]
    y = parts[3] if len(parts) == 4 else ""
    # Letters said one by one are the word, which the app's own spelling code joins and cases.
    y = re.sub(r"(?:(?<![\w'’])([\w'’]{2,})[ ,-]+)?(?<![\w'’])(\w(?:[ ,-]+\w(?![\w'’])){2,})", spelled, y)
    if not x or parts[0].lower() == "change" and not y: return None
    # "the red" to "blue": the article only pointed.
    if low(x)[:1] and low(x)[0] in ARTICLES and len(low(x)) > 1 and y and low(y)[0] not in ARTICLES: x = x.split(None, 1)[1]
    at = places(x, text)
    if not at: return None
    if which in ("?", "all"): picked = at
    else:
        but = which.startswith("not ")
        try: ns = [int(n) for n in which.removeprefix("not ").split(",")]
        except ValueError: return None
        if any(n == 0 or abs(n) > len(at) for n in ns): return None
        picked = [at[n - 1 if n > 0 else n] for n in ns]
        if but: picked = [p for p in at if p not in picked]
    out = []
    for s, e in picked:
        new = y
        if not y:
            # A removed word takes one space with it.
            if text[e:e + 1] == " ": e += 1
            elif text[s - 1:s] == " ": s -= 1
        else:
            before, after, yw = low(re.search(r"(?:[\w'’]+[ \t]+)*$", text[:s])[0]), low(re.match(r"(?:[ \t]+[\w'’]+)*", text[e:])[0]), low(y)
            if len(yw) > 1 and yw[0] in ARTICLES and before[-1:] and before[-1] in ARTICLES and before[-1] != yw[0]:
                s = text[:s].rstrip().rfind(" ") + 1
                before = before[:-1]
            p = max(k for k in range(len(yw)) if before[len(before) - k:] == yw[:k])
            q = max(k for k in range(len(yw) - p) if after[:k] == yw[len(yw) - k:])
            spans = [m.span() for m in WORD.finditer(y)]
            if p + q: new = y[spans[p][0]:spans[len(yw) - q - 1][1]]
            if text[s].isupper() and (s == 0 or text[:s].rstrip()[-1:] in ".!?"): new = new[0].upper() + new[1:]
        out.append((s, e, new))
    return out


def applied(reply, text):
    """(text, how): how is ok, none or void."""
    lines = [l for l in reply.strip().splitlines() if l.strip()]
    if not lines or lines[0].strip().rstrip(".").upper() == "NONE": return text, "none"
    swaps = []
    for line in lines:
        got = step(line, text)
        if got is None: return text, "void"
        swaps += got
    swaps.sort()
    if any(a[1] > b[0] for a, b in zip(swaps, swaps[1:])): return text, "void"
    for s, e, new in reversed(swaps): text = text[:s] + new + text[e:]
    return text, "ok"


def norm(s): return re.sub(r"\s+", " ", s).strip().rstrip(".")


def verdict(r, reply):
    got, how = applied(reply, r["text"])
    if r["want"] is None: return "right" if how != "ok" else "wrong"
    if how != "ok": return how
    return "right" if any(norm(got) == norm(w) for w in r["want"]) else "wrong"


def test():
    cups = "The red cup, the red plate and the red bowl."
    for steps, want in [
        ("change | 3 | red | blue", "The red cup, the red plate and the blue bowl."),
        ("change | -2 | red | a blue", "The red cup, a blue plate and the red bowl."),
        ("change | 3 | red | blue bowl", "The red cup, the red plate and the blue bowl."),
        ("change | 1 | the red | the blue", "The blue cup, the red plate and the red bowl."),
        ("remove | 2 | red", "The red cup, the plate and the red bowl."),
        ("change | 1,2 | red | blue", "The blue cup, the blue plate and the red bowl."),
        ("change | 2 | red | blue\nchange | 3 | red | green", "The red cup, the blue plate and the green bowl."),
        ("change | ? | red | blue", "The blue cup, the blue plate and the blue bowl."),
        ("change | 3 | red | teal, T E A L", "The red cup, the red plate and the teal bowl."),
        ("change | 3 | red | dark T E A L", "The red cup, the red plate and the dark teal bowl."),
    ]: assert applied(steps, cups) == (want, "ok"), (steps, applied(steps, cups))
    for steps in ["change | 5 | red | blue", "change | 1 | green | blue", "change red to blue", "change | x | red | blue"]:
        assert applied(steps, cups) == (cups, "void"), steps
    assert applied("NONE", cups) == (cups, "none")
    for s, t, r in SHOTS: assert applied(r, t)[1] == ("none" if r == "NONE" else "ok"), s
    rows = [json.loads(l) for l in (Path(__file__).parent / "edit_ops_cases.jsonl").read_text().splitlines()]
    assert len({r["id"] for r in rows}) == len(rows)
    for r in rows:
        assert r["set"] in ("dev", "held") and (r["want"] is None or r["text"] not in r["want"]), r["id"]
        if r["steps"]: assert verdict(r, r["steps"]) == "right", (r["id"], applied(r["steps"], r["text"]))
    print("ok,", len(rows), "cases", dict(Counter((r["set"], r["kind"]) for r in rows)))


if __name__ == "__main__":
    if sys.argv[1:] == ["test"]: sys.exit(test())
    ap = argparse.ArgumentParser()
    ap.add_argument("model", choices=["e2b", "e4b"])
    ap.add_argument("--text", action="store_true")
    ap.add_argument("--set", default="all", choices=["dev", "held", "all"])
    ap.add_argument("--cases", default=str(Path(__file__).parent / "edit_ops_cases.jsonl"))
    ap.add_argument("--adapter", help="an ops_data.py adapter: its own prompt, no examples, the text always shown")
    ap.add_argument("--show", action="store_true", help="print the misses (invented text)")
    a = ap.parse_args()
    import mlx.core as mx
    from decider_features import copy_cache, load, prefill
    from mlx_lm import generate
    from mlx_lm.tokenizer_utils import TokenizerWrapper
    model, tok = load(a.model)
    if a.adapter:
        from decider_request import MODELS
        from mlx_lm.tuner.utils import load_adapters
        from mlx_lm.utils import load_model
        from ops_data import chat as trained
        model = load_adapters(load_model(MODELS[a.model])[0], a.adapter).language_model
    ask = (lambda s, t: trained({"said": s, "text": t})) if a.adapter else (lambda s, t: chat(s, t, a.text))
    enc = lambda s, t: tok.encode(tok.apply_chat_template(ask(s, t), add_generation_prompt=True, tokenize=False, enable_thinking=False), add_special_tokens=False)
    x, y = enc("alpha one", "Kite."), enc("zulu two", "Moon.")
    head = x[:next(i for i, (u, v) in enumerate(zip(x, y)) if u != v)]
    cache = prefill(model, head)
    ends = {tok.convert_tokens_to_ids(t) for t in ("<turn|>", "<end_of_turn>", tok.eos_token)} - {None, tok.unk_token_id}
    gen = TokenizerWrapper(tok, eos_token_ids=ends)
    rows = [json.loads(l) for l in Path(a.cases).read_text().splitlines() if l.strip()]
    rows = [r for r in rows if a.set == "all" or r.get("set") == a.set]
    generate(model, gen, enc("warm up", "Warm."), max_tokens=4)
    tally, ms = defaultdict(Counter), []
    for r in rows:
        full = enc(r["said"], r["text"]); assert full[:len(head)] == head
        t = time.perf_counter()
        reply = generate(model, gen, full[len(head):], max_tokens=100, prompt_cache=copy_cache(cache))
        ms.append((time.perf_counter() - t) * 1000)
        reply = re.split(r"<turn\|>|<end_of_turn>", reply)[0].strip()
        v = verdict(r, reply)
        tally[(r.get("set", "-"), r["kind"])][v] += 1
        if a.show and v != "right": print(f"  {v} {r['id']}: {r['said']!r} -> {reply!r}")
    ms.sort()
    total = Counter()
    for k, c in sorted(tally.items()): print(" ".join(k), dict(c)); total += c
    print(f"{a.model}{' ' + a.adapter if a.adapter else ''} text={a.text or bool(a.adapter)} {a.set}: right {total['right']}/{sum(total.values())}, {dict(total)}, "
          f"ms p50 {ms[len(ms) // 2]:.0f} p90 {ms[len(ms) * 9 // 10]:.0f}, head {len(head)} tok, peak {mx.get_peak_memory() / 1e9:.1f} GB")
