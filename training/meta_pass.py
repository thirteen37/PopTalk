"""Can a separate LLM pass carry out what a speaker says about the text ("colon", "put that in quotes", "no, Saturday"),
and leave ordinary sentences alone? Base Gemma, no adapter, greedy. Cases are invented (meta_cases.jsonl).
  uv run --project training python training/meta_pass.py e2b|e4b [--form rewrite|edits] [--set dev|held|all] [--show]
rewrite: the reply is the whole text. edits: the reply is "as heard => as written" lines or NONE; an edit whose left side
isn't in the text exactly once voids the reply (text left as heard), so the model can't reword anything it doesn't name.
Prints, per kind, cases right, plain sentences changed, and ms per call with the prompt's shared head cached."""
import argparse, json, re, sys, time
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from meta_data import PROMPT, applied as trained_edits

ap = argparse.ArgumentParser()
ap.add_argument("model", choices=["e2b", "e4b"])
ap.add_argument("--form", choices=["rewrite", "edits"], default="edits")
ap.add_argument("--set", default="dev")
ap.add_argument("--show", action="store_true", help="print the misses (invented text)")
ap.add_argument("--adapter", help="a meta_data.py adapter: its own prompt, no examples, edits form")
ap.add_argument("--cases", default=str(Path(__file__).parent / "meta_cases.jsonl"))
a = ap.parse_args()
if a.adapter: a.form = "edits"

TASK = """\
Someone is dictating. Nearly always, what they say is the text itself and nothing changes. Sometimes a few words are \
ABOUT the text instead: the name of a punctuation mark or symbol they want written there, how to write or spell a word, \
a line break, or a correction of what they just said. Those words are replaced by what they ask for.
Test: read the sentence with the words kept. If it makes sense as an ordinary sentence ("slash" as a verb or a cut, \
"colon" as a body part, "period" as a time, "dash" as a bit, a mark being talked about), it is text: keep it. Requests \
to other people are text. Never fix grammar, casing, spelling or wording, and never add commas, turn number words into digits unasked, or drop words."""
SHOTS = [
    ("the ferry was full so they took the bridge", "NONE", "the ferry was full so they took the bridge"),
    ("shopping list colon eggs and rice", "list colon eggs => list: eggs", "shopping list: eggs and rice"),
    ("the scan showed a healthy colon", "NONE", "the scan showed a healthy colon"),
    ("he works as a cook slash driver", "cook slash driver => cook/driver", "he works as a cook/driver"),
    ("the council wants to slash the budget again", "NONE", "the council wants to slash the budget again"),
    ("guests bring colon towels soap and a torch", "bring colon towels => bring: towels", "guests bring: towels soap and a torch"),
    ("Look at http colon slash slash fernhill dot net slash map.", "http colon slash slash fernhill dot net slash map => http://fernhill.net/map", "Look at http://fernhill.net/map."),
    ("airlines slash fares when seats are empty", "NONE", "airlines slash fares when seats are empty"),
    ("some farms slash water use by half", "NONE", "some farms slash water use by half"),
    ("there was a long slash across the sail", "NONE", "there was a long slash across the sail"),
    ("she shouted open quote come back close quote from the door", 'open quote come back close quote => "come back"', 'she shouted "come back" from the door'),
    ("the sign needs a comma before the last word", "NONE", "the sign needs a comma before the last word"),
    ("did the parcel arrive question mark call me", "arrive question mark call => arrive? call", "did the parcel arrive? call me"),
    ("add a dash of vinegar and stir", "NONE", "add a dash of vinegar and stir"),
    ("post it under hashtag garden", "hashtag garden => #garden", "post it under #garden"),
    ("it was a quiet period for the shop", "NONE", "it was a quiet period for the shop"),
    ("smith ampersand sons", "smith ampersand sons => smith & sons", "smith & sons"),
    ("colon surgery takes about three hours", "NONE", "colon surgery takes about three hours"),
    ("the train leaves at six colon fifteen", "six colon fifteen => 6:15", "the train leaves at 6:15"),
    ("Could you tell Marek to cut the grass before noon?", "NONE", "Could you tell Marek to cut the grass before noon?"),
    ("write to joan that's j o a n", "joan that's j o a n => joan", "write to joan"),
    ("the play is winter sun put that in quotes", 'winter sun put that in quotes => "winter sun"', 'the play is "winter sun"'),
    ("we meet on monday no sorry tuesday", "monday no sorry tuesday => tuesday", "we meet on tuesday"),
    ("the class starts at nine scratch that it starts at ten", "the class starts at nine scratch that it starts at ten => it starts at ten", "it starts at ten"),
    ("take the small bag actually the big bag", "small bag actually the big bag => big bag", "take the big bag"),
    ("two dogs and seven cats live there", "NONE", "two dogs and seven cats live there"),
    ("her name is katherine katherine with a k", "katherine katherine with a k => katherine", "her name is katherine"),
    ("the shop opened a new line of shoes", "NONE", "the shop opened a new line of shoes"),
    ("see you soon new line lena", "soon new line lena => soon\\nlena", "see you soon\nlena"),
    ("the label should say fragile in capital letters", "fragile in capital letters => FRAGILE", "the label should say FRAGILE"),
    ("change the sheets and take the old lamp to the attic", "NONE", "change the sheets and take the old lamp to the attic"),
    ("the room is four one nine in digits", "four one nine in digits => 419", "the room is 419"),
    ("I walked to the market, bought some bread, and then came home because it started to rain.", "NONE", "I walked to the market, bought some bread, and then came home because it started to rain."),
]
if a.form == "edits":
    HOW = 'Reply with one line per change, "words as heard => as written" (copy the words exactly; \\n is a line break), or NONE.'
else:
    HOW = "Reply with the text only, those requests carried out and everything else exactly as heard."


def chat(said):
    if a.adapter: return [{"role": "system", "content": PROMPT}, {"role": "user", "content": said}]
    m = []
    for i, (s, e, r) in enumerate(SHOTS):
        m += [{"role": "user", "content": (TASK + "\n" + HOW + "\n\n" if i == 0 else "") + s}, {"role": "assistant", "content": e if a.form == "edits" else r}]
    return m + [{"role": "user", "content": said}]


def applied(said, reply):
    """(text, how): the edits put in, or the text as heard when any edit doesn't fit it."""
    if a.form == "rewrite": return reply.strip(), "ok"
    if a.adapter:
        out = trained_edits(said, reply.strip(), check=True)
        return (said, "void") if out is None else (out, "none" if out == said else "ok")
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
    import mlx.core as mx
    from decider_features import copy_cache, load, prefill
    from mlx_lm import generate
    from mlx_lm.tokenizer_utils import TokenizerWrapper
    model, tok = load(a.model)
    if a.adapter:
        from decider_request import MODELS
        from mlx_lm.tuner.utils import load_adapters
        from mlx_lm.utils import load_model
        model = load_adapters(load_model(MODELS[a.model])[0], a.adapter).language_model
    enc = lambda s: tok.encode(tok.apply_chat_template(chat(s), add_generation_prompt=True, tokenize=False, enable_thinking=False), add_special_tokens=False)
    x, y = enc("alpha one"), enc("zulu two")
    head = x[:next(i for i, (u, v) in enumerate(zip(x, y)) if u != v)]
    cache = prefill(model, head)
    ends = {tok.convert_tokens_to_ids(t) for t in ("<turn|>", "<end_of_turn>", tok.eos_token)} - {None, tok.unk_token_id}
    gen = TokenizerWrapper(tok, eos_token_ids=ends)
    rows = [json.loads(l) for l in Path(a.cases).read_text().splitlines()]
    rows = [r for r in rows if a.set in ("all", r["set"]) or not a.cases.endswith("meta_cases.jsonl")]
    right, total, cost, gain, ms, void = defaultdict(int), defaultdict(int), defaultdict(int), defaultdict(int), [], 0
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
        if a.adapter: raw = same(trained_edits(r["said"], reply.strip()) or r["said"], r["want"], caps); cost[r["kind"]] += raw and not ok; gain[r["kind"]] += ok and not raw
        total[r["kind"]] += 1; right[r["kind"]] += ok
        if a.show and not ok: print(f"  {r['id']} {r['kind']}: {r['said']!r} -> {got!r} (reply {reply.strip()!r})")
    ms.sort()
    print(f"{a.model} {a.form} {a.set}: " + ", ".join(f"{k} {right[k]}/{total[k]}" for k in total)
          + f", void {void}, ms p50 {ms[len(ms)//2]:.0f} p90 {ms[len(ms)*9//10]:.0f}, head {len(head)} tok, peak {mx.get_peak_memory() / 1e9:.1f} GB")
    if a.adapter: print("rows right only without the fits check:", {k: v for k, v in cost.items() if v}, "only with it:", {k: v for k, v in gain.items() if v})
