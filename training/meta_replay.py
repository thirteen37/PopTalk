"""The spoken-instruction adapter over real history (raw transcripts, before the prepass), and its delay on invented text.
  uv run --project training python training/meta_replay.py history ADAPTER [DAYS]   counts and masked shapes only
  uv run --project training python training/meta_replay.py delay ADAPTER            ms for 15, 30, 60 words, no instruction
  uv run --project training python training/meta_replay.py test                     the mask, no model
History text stays in memory: nothing is written, and what is printed goes through mask()."""
import json, re, sys, time
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from meta_data import PROMPT, SYMBOLS, applied, fits

NAMES = {w for s in SYMBOLS for w in s.split()} - {"in", "or", "and", "file", "names", "domains", "than", "at"}
KNOWN = re.compile(r"\b(colon|slash)\b", re.I)
SHOW = 80


def mask(s, src=None):
    """Words → w (n when `src` is given and lacks the word), digits → 9; symbol names, punctuation and breaks stay."""
    have = None if src is None else set(re.findall(r"\w+", src.lower()))
    def one(m):
        t = m[0].lower()
        return t if t in NAMES else "9" * len(t) if t.isdigit() else "w" if have is None or t in have else "n"
    return re.sub(r"\w+", one, s).replace("\n", "\\n")


INSTR = re.compile(r"\b(caps?|capitals?|capitali[sz]ed?|(lower|upper) ?case|quotes?|unquote|quotation|hyphen\w*|one word|new (line|paragraph)|spel\w+|letters?|digits?|"
                   r"numerals?|figures|numbers?|paren\w*|brackets?|with an? \w\b)", re.I)
NUMBER = re.compile(r"\b(zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|\w+teen|(twen|thir|for|fif|six|seven|eigh|nine)ty|hundred|thousand|million|point)\b", re.I)
FIXES = {"no", "sorry", "wait", "actually", "mean", "scratch", "rather", "um", "uh", "er", "like", "okay", "so", "well", "yeah"}


def label(said, x, y, typed):
    """What an edit did, as a word: says nothing of the text. `typed`: what PopTalk inserted."""
    words = lambda t: re.findall(r"\w+", t.lower())
    a, b = words(x), words(y)
    at = max(said.find(x), 0)
    asked = bool(INSTR.search(x)) or sum(len(w) == 1 and w not in "ai" for w in a) > 1
    near = bool(INSTR.search(said[max(0, at - 40):at + len(x) + 40]))
    rest = iter(a)
    if any(w in NAMES and w not in b for w in a) and re.sub(r"[\w\s]", "", y): kind = "symbol"
    elif asked: kind = "how"
    elif x == y: kind = "none"
    elif "".join(a) == "".join(b): kind = "joined" if a != b else "case-or-punctuation"
    elif re.search(r"\d", y) and NUMBER.search(x): kind = "number"
    elif all(w in rest for w in b):
        gone = Counter(a) - Counter(b)
        kind = "drop-repeat" if set(gone) <= set(b) else "drop-correction-or-filler" if set(gone) & FIXES else "drop-word"
    else: kind = "reworded"
    same = " ".join(b) in " ".join(words(typed)) and " ".join(a) not in " ".join(words(typed))
    return kind + ("+instruction-near" if near and kind not in ("symbol", "how") else "") + ("=app" if same else "")


def verdict(tags, shape):
    """A guess from labels and masked shape: no one has read the text."""
    real = [t for t in tags if t != "none"]
    if not real: return "no change"
    if re.search(r"\$|> *$|•|^w mark", shape) or all("case" in t for t in real): return "unclear"
    if any(re.match("drop-word|reworded|number|drop-corr", t) and "=app" not in t for t in real): return "likely wrong"
    if all(re.match("symbol|how", t) for t in real): return "right, app " + ("did the same" if all("=app" in t for t in real) else "didn't")
    return "no instruction, app did the same"


def runner(adapter):
    import mlx.core as mx
    from decider_features import copy_cache, load, prefill
    from decider_request import MODELS
    from mlx_lm import generate
    from mlx_lm.tokenizer_utils import TokenizerWrapper
    from mlx_lm.tuner.utils import load_adapters
    from mlx_lm.utils import load_model
    _, tok = load("e2b")
    model = load_adapters(load_model(MODELS["e2b"])[0], adapter).language_model
    enc = lambda s: tok.encode(tok.apply_chat_template([{"role": "system", "content": PROMPT}, {"role": "user", "content": s}],
                               add_generation_prompt=True, tokenize=False, enable_thinking=False), add_special_tokens=False)
    x, y = enc("alpha one"), enc("zulu two")
    head = x[:next(i for i, (u, v) in enumerate(zip(x, y)) if u != v)]
    cache = prefill(model, head)
    gen = TokenizerWrapper(tok, eos_token_ids={tok.convert_tokens_to_ids(t) for t in ("<turn|>", "<end_of_turn>", tok.eos_token)} - {None, tok.unk_token_id})
    def run(said):
        full = enc(said)
        t = time.perf_counter()
        reply = generate(model, gen, full[len(head):], max_tokens=len(full) - len(head) + 60, prompt_cache=copy_cache(cache))
        return re.split(r"<turn\|>|<end_of_turn>", reply)[0].strip(), (time.perf_counter() - t) * 1000
    run("warm up"); run("a few more words to warm it up")
    return run


def pct(ms): ms = sorted(ms); return f"p50 {ms[len(ms) // 2]:.0f} p90 {ms[len(ms) * 9 // 10]:.0f} n {len(ms)}"


def history(adapter, days=30):
    home, rows = Path.home(), {}
    for d in ("Library/Application Support/Poptalk/history", "Library/Mobile Documents/com~apple~CloudDocs/PopTalk/history"):
        for f in (home / d).glob("*.jsonl"):
            for l in f.read_text().splitlines():
                try: r = json.loads(l)
                except ValueError: continue
                if r.get("type") == "request" and r.get("rawTranscript", "").strip(): rows[r["id"]] = r
    since = (datetime.now(timezone.utc) - timedelta(days=int(days))).strftime("%Y-%m-%dT%H:%M:%SZ")
    rows = sorted((r for r in rows.values() if r["at"] >= since), key=lambda r: r["at"])
    run, ms, none_ms, shapes = runner(adapter), [], [], []
    count, passed, left, moves = Counter(), Counter(), Counter(), Counter()
    for r in rows:
        said, known, edit = " ".join(r["rawTranscript"].split()), bool(KNOWN.search(r["rawTranscript"])), bool(r.get("selection"))
        if edit and not known: continue
        reply, t = run(said)
        out = applied(said, reply, check=True)
        how = "void" if out is None else "unchanged" if out == said else "changed"
        pairs = [(x, y.replace("\\n", "\n")) for x, _, y in (l.partition(" => ") for l in reply.split("\n") if l.strip() != "NONE")]
        tagged = [(label(said, x, y, r.get("text") or ""), f"{mask(x)} => {mask(y, x)}", fits(x, y)) for x, y in pairs]
        def show(some): return " ".join(t[0] for t in some) + f" [{len(said.split())} words] " + " | ".join(t[1] for t in some)
        def judge(some): return verdict([t[0] for t in some], " | ".join(t[1] for t in some))
        kept = [t for t in tagged if t[2]]
        if known: print(f"known {r['at'][:10]} {'edit' if edit else 'dictation'}: {how} {show(kept if how == 'changed' else tagged)[:300]}")
        if edit: continue
        count[how] += 1; ms.append(t)
        if how == "void": print("void", show(tagged)[:300])
        else:
            if how == "unchanged": none_ms.append(t)
            if applied(said, reply) != said: moves[judge(tagged), judge(kept) if how == "changed" else "left as heard"] += 1
            passed.update(t[0] for t in kept); left.update(t[0] for t in tagged if not t[2])
            if how == "changed": shapes.append(f"{judge(kept)}: {show(kept)[:300]}")
    print(f"dictations {sum(count.values())}: {dict(count)}, ms {pct(ms)}, unchanged ms {pct(none_ms)}")
    print("edits that passed fits, by label:", dict(passed.most_common()), "\nedits left out, by label:", dict(left.most_common()))
    for (was, now), n in sorted(moves.items()): print(f"  {n:3} without the check: {was} -> with it: {now}")
    print("\n".join(sorted(shapes)[:SHOW]))
    if len(shapes) > SHOW: print(f"... {len(shapes) - SHOW} more")


def delay(adapter):
    run = runner(adapter)
    rows = [json.loads(l)["said"] for l in Path("training/meta_dev.jsonl").read_text().splitlines() if '"kind": "plain"' in l]
    words = " ".join(rows).split()
    for n in (15, 30, 60):
        got = [run(" ".join(words[i:i + n])) for i in range(0, min(len(words) - n, 30 * n), n)]
        print(f"{n} words: NONE {sum(g[0] == 'NONE' for g in got)}/{len(got)}, ms of the NONE replies {pct([g[1] for g in got if g[0] == 'NONE'])}")


def test():
    assert mask("Tell Zed, colon, 42 eggs\nnow") == "w w, colon, 99 w\\nw"
    assert mask("zed: Egg", "zed colon") == "w: n"
    assert not re.search(r"[a-z]{2,}", re.sub("|".join(NAMES), "", mask("secret don't-say naïve_x at in the file names")))
    assert label("to lee slash kim", "lee slash kim", "lee/kim", "") == "symbol" and label("put stop in caps", "stop in caps", "STOP", "") == "how"
    assert label("the the cat", "the the", "the", "The cat") == "drop-repeat=app" and label("ten cats", "ten", "10", "ten cats") == "number"
    assert verdict(["symbol", "none"], "") == "right, app didn't" and verdict(["symbol=app", "drop-word"], "") == "likely wrong"
    print("ok")


if __name__ == "__main__":
    {"history": history, "delay": delay, "test": test}[sys.argv[1]](*sys.argv[2:])
