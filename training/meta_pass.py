"""Can a separate LLM pass carry out what a speaker says about the text ("colon", "put that in quotes", "no, Saturday"),
and leave ordinary sentences alone? Base Gemma, no adapter, greedy. Cases are invented (meta_cases.jsonl).
  uv run --project training python training/meta_pass.py e2b|e4b [--form rewrite|edits] [--set dev|held|all] [--show]
rewrite: the reply is the whole text. edits: the reply is "as heard => as written" lines or NONE; an edit whose left side
isn't in the text exactly once voids the reply (text left as heard), so the model can't reword anything it doesn't name.
Prints, per kind, cases right, plain sentences changed, and ms per call with the prompt's shared head cached."""
import argparse, json, re, time
from collections import defaultdict
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("model", choices=["e2b", "e4b"])
ap.add_argument("--form", choices=["rewrite", "edits"], default="edits")
ap.add_argument("--set", default="dev")
ap.add_argument("--show", action="store_true", help="print the misses (invented text)")
a = ap.parse_args()

TASK = """\
Someone is dictating. Most of what they say is the text itself. Sometimes they say something ABOUT the text instead: \
the name of a punctuation mark or symbol they want written, how to write or spell a word, a line break, or a correction \
of what they just said. Decide from the meaning of the sentence. A word such as "colon", "slash", "dash", "period" or \
"star" that belongs to the sentence itself is text. Requests addressed to other people ("make the soup less salty", \
"delete the old photos") are text too. Never fix grammar, casing or wording."""
SHOTS = [
    ("shopping list colon eggs and rice", "shopping list colon eggs => shopping list: eggs", "shopping list: eggs and rice"),
    ("he works as a cook slash driver", "cook slash driver => cook/driver", "he works as a cook/driver"),
    ("stores slash prices after new year", "NONE", "stores slash prices after new year"),
    ("the scan showed a healthy colon", "NONE", "the scan showed a healthy colon"),
    ("look at http colon slash slash fernhill dot net slash map", "http colon slash slash fernhill dot net slash map => http://fernhill.net/map", "look at http://fernhill.net/map"),
    ("write to joan that's j o a n", "joan that's j o a n => joan", "write to joan"),
    ("the play is winter sun put that in quotes", 'winter sun put that in quotes => "winter sun"', 'the play is "winter sun"'),
    ("we meet on monday no sorry tuesday", "monday no sorry tuesday => tuesday", "we meet on tuesday"),
    ("see you soon new line lena", "soon new line lena => soon\\nlena", "see you soon\nlena"),
    ("ask tom to replace the old lamp", "NONE", "ask tom to replace the old lamp"),
    ("i walked to the market and bought some bread", "NONE", "i walked to the market and bought some bread"),
]
if a.form == "edits":
    HOW = 'Reply with one line per change, "words as heard => as written" (copy the words exactly; \\n is a line break), or NONE.'
else:
    HOW = "Reply with the text only, those requests carried out and everything else exactly as heard."


def chat(said):
    m = []
    for i, (s, e, r) in enumerate(SHOTS):
        m += [{"role": "user", "content": (TASK + "\n" + HOW + "\n\n" if i == 0 else "") + s}, {"role": "assistant", "content": e if a.form == "edits" else r}]
    return m + [{"role": "user", "content": said}]


def applied(said, reply):
    """(text, how): the edits put in, or the text as heard when any edit doesn't fit it."""
    if a.form == "rewrite": return reply.strip(), "ok"
    if reply.strip().upper().rstrip(".") == "NONE": return said, "none"
    out = said
    for line in reply.strip().splitlines():
        x, sep, y = line.partition("=>")
        x, y = x.strip(), y.strip().replace("\\n", "\n")
        if not sep or not x or len(re.findall(rf"(?<!\w){re.escape(x)}(?!\w)", out)) != 1: return said, "void"
        out = re.sub(rf"(?<!\w){re.escape(x)}(?!\w)", lambda _: y, out)
    return out, "ok"


def norm(s):
    s = re.sub(r"[ \t]+", " ", s.replace("“", '"').replace("”", '"')).strip()
    return re.sub(r" *\n *", "\n", s.rstrip(".").rstrip())


def same(got, wants, caps):
    f = (lambda s: norm(s)) if caps else (lambda s: norm(s).lower())
    return any(f(got) == f(w) for w in wants)


if __name__ == "__main__":
    import sys
    sys.path.insert(0, str(Path(__file__).parent))
    import mlx.core as mx
    from decider_features import copy_cache, load, prefill
    from mlx_lm import generate
    from mlx_lm.tokenizer_utils import TokenizerWrapper
    model, tok = load(a.model)
    enc = lambda s: tok.encode(tok.apply_chat_template(chat(s), add_generation_prompt=True, tokenize=False, enable_thinking=False), add_special_tokens=False)
    x, y = enc("alpha one"), enc("zulu two")
    head = x[:next(i for i, (u, v) in enumerate(zip(x, y)) if u != v)]
    cache = prefill(model, head)
    ends = {tok.convert_tokens_to_ids(t) for t in ("<turn|>", "<end_of_turn>", tok.eos_token)} - {None, tok.unk_token_id}
    gen = TokenizerWrapper(tok, eos_token_ids=ends)
    rows = [json.loads(l) for l in (Path(__file__).parent / "meta_cases.jsonl").read_text().splitlines()]
    rows = [r for r in rows if a.set in ("all", r["set"])]
    right, total, ms, void = defaultdict(int), defaultdict(int), [], 0
    generate(model, gen, enc("warm up"), max_tokens=4)
    for r in rows:
        full = enc(r["said"]); assert full[:len(head)] == head
        t = time.perf_counter()
        reply = generate(model, gen, full[len(head):], max_tokens=len(full) - len(head) + 60, prompt_cache=copy_cache(cache))
        ms.append((time.perf_counter() - t) * 1000)
        reply = re.split(r"<turn\|>|<end_of_turn>", reply)[0]
        got, how = applied(r["said"], reply)
        caps = any(w.isupper() and len(w) > 1 for x in r["want"] for w in x.split())
        ok = same(got, r["want"], caps); void += how == "void"
        total[r["kind"]] += 1; right[r["kind"]] += ok
        if a.show and not ok: print(f"  {r['id']} {r['kind']}: {r['said']!r} -> {got!r} (reply {reply.strip()!r})")
    ms.sort()
    print(f"{a.model} {a.form} {a.set}: " + ", ".join(f"{k} {right[k]}/{total[k]}" for k in total)
          + f", void {void}, ms p50 {ms[len(ms)//2]:.0f} p90 {ms[len(ms)*9//10]:.0f}, head {len(head)} tok")
