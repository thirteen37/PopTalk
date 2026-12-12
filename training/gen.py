#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# ///
"""Training items for the Poptalk cleanup/edit fine-tune (#21). Run from the repo root via make_data.zsh.

  gen.py speak            → out/speak.jsonl       dictation items to synthesize and transcribe (PoptalkDatagen transcribe)
  gen.py teach            → out/teach.jsonl       edit items whose target comes from the E4B teacher
  gen.py build            → out/items.jsonl       every item with its target, filtered and contamination-checked
  gen.py split            → out/data/{train,valid}.jsonl from out/rendered.jsonl (PoptalkDatagen render)
  gen.py v8               → out/pool-v8/{train,val}.jsonl  dictation pool matched to real use (#103), for GEPA and E2B data
  gen.py teach6 / build6 / split6   the same three stages for the E2B v6 adapter, in out/v6/ (make_data_v6.zsh)
  gen.py build7 / split7  E2B v7 (#105): v6's items plus d-keep-lead, d-numgroup (#125), kept-as-said (#126)
                          and d-short-sidebar (#116), in out/v7/
  gen.py teach8 / build8 / split8   E2B v8 (#96): v7's items plus the same dictations at Verbatim and Polished
                          (the cleanup-level section), in out/v8/; teach8 → the E4B teacher's Verbatim inputs
  gen.py write10 / teach10 / build10 / split10   E2B v10 (#155): v7's items plus Claude-written change-one-word
                          edits (the v10 section), in out/v10/ (make_data_v10.zsh)
  gen.py teach-e4b-clean / build-e4b-clean / split-e4b-clean   E4B Clean adapter (#156): build7's items with
                          Claude answering v7's teacher inputs, Clean rows only, in out/e4b-clean/ (make_data_e4b_clean.zsh)
  gen.py write-cc / teach-cc / build-cc / split-cc   E4B Clean, all Claude-written (#156): e4b-clean's template,
                          pool and audio rows rewritten by Claude, in out/e4b-clean-claude2/ (make_data_e4b_clean_claude2.zsh)
  gen.py write-cc3 / teach-cc3 / build-cc3 / split-cc3   e4b-clean-claude2 plus contrastive screen-name rows (#156),
                          in out/e4b-clean-claude3/ (make_data_e4b_clean_claude3.zsh)
  gen.py write-cc4 / teach-cc4 / build-cc4 / split-cc4   claude2's edit rows plus Claude-written dictation rows shaped
                          like real use (#156), in out/claude4/ (make_data_claude4.zsh)
  gen.py write-cc6 / teach-cc6 / build-cc6 / split-cc6   claude5's rows plus Claude-written edit rows shaped like
                          real use (#156), in out/claude6/ (make_data_claude6.zsh)
  gen.py check            → asserts the v5–v8 families, the v8 pool and v6's m6 data are shaped right (writes nothing)

Dictation targets are the clean source text; edit targets are exact where programmatic, else the
teacher's reply after checks. Items: {id, cat, transcript, selection?, context?, vocabulary?, target}."""
import difflib
import html
import json
import os
import random
import re
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lexicon as L  # noqa: E402
from contamination import Checker, Phrases  # noqa: E402
import pool_profile as P  # noqa: E402

OUT = Path("training/out")
AS_SAID = False  # #126: build7 sets it; v6 (build6) stays as it was. See the "kept as said" section.
VOICES = ["Samantha", "Daniel", "Karen", "Moira", "Rishi", "Aman", "Fred", "Kathy", "Ralph", "Eddy (English (US))",
          "Flo (English (UK))", "Reed (English (UK))", "Sandy (English (US))", "Shelley (English (UK))"]
RATES = [None, None, 160, 200, 230]


def R(seed):  # each stage gets its own stream so stages don't shift each other
    return random.Random(f"poptalk-21-{seed}")


# ---------- entities ----------

def invented(r):
    p, s = r.choice(L.PREFIX), r.choice(L.SUFFIX)
    kind = r.random()
    if kind < 0.45:
        name = p + (s.capitalize() if len(s) > 3 else s)
        alias = [f"{p.lower()} {s}", (p + s).lower()]
        return name, alias, "product"
    if kind < 0.8:
        word = p + s if len(s) <= 3 else p
        name = f"{word} {r.choice(L.COMPANY_TAIL)}"
        alias = [name.lower(), f"{word[:len(p)].lower()} {word[len(p):].lower()} {name.split()[1].lower()}".replace("  ", " ")]
        return name, alias, "company"
    name = f"{r.choice(L.PROJECT_HEAD)} {p}" if r.random() < 0.5 else f"{p} {r.choice(['Roadmap', 'Pilot', 'Rewrite', 'Migration', 'Launch'])}"
    return name, [name.lower()], "project"


def person(r, surname=False):
    f, fa = r.choice(L.PEOPLE)
    if not surname:
        return f, fa, "person"
    s, sa = r.choice(L.SURNAMES)
    return f"{f} {s}", [f"{r.choice(fa)} {r.choice(sa)}", f"{f.lower()} {r.choice(sa)}"], "person"


def tech(r):
    t, ta = r.choice(L.TECH)
    return t, ta, "product"


def fill(r, template):
    """Fills slots; returns (text, entities) where entities are (written, aliases, kind)."""
    ents = []
    def ent(e):
        ents.append(e)
        return e[0]
    slots = {"P": lambda: ent(person(r)), "P2": lambda: ent(person(r)), "S": lambda: ent((lambda s: (s[0], s[1], "person"))(r.choice(L.SURNAMES))),
             "T": lambda: ent(tech(r)), "T2": lambda: ent(tech(r)), "C": lambda: ent(invented(r)),
             "PRJ": lambda: ent((lambda e: e if e[2] == "project" else (f"Project {e[0].split()[0]}", [f"project {e[0].split()[0].lower()}"], "project"))(invented(r))),
             "D": lambda: r.choice(L.DAYS), "TM": lambda: r.choice(L.TIMES), "N": lambda: r.choice(L.NUMBERS),
             "M": lambda: r.choice(L.MONTHS), "PL": lambda: r.choice(L.PLACES)}
    text = re.sub(r"\{(\w+)\}", lambda m: slots[m.group(1)](), template)
    return text, [e for e in ents if e[0] in text]


# ---------- screen context ----------

def mention(r, e):
    who = person(r)[0]
    n, kind = e[0], e[2]
    if kind == "person":
        return r.choice([f"{n}: sounds good, I'll take it", f"cc {n}", f"{n} joined the channel", f"Owner: {n}",
                         f"{n}: can we sync later today?", f"From: {n}", f"Assigned to {n}", f"{who}: thanks {n}!"])
    return r.choice([f"{who}: has anyone tried {n} yet?", f"{who}: the {n} rollout is next", f"Re: {n} renewal",
                     f"{n} — status: in review", f"{who}: notes from the {n} sync are up", f"Tags: {n}, backlog",
                     f"{who}: {n} is down again", f"Our new partner is {n}." if kind == "company" else f"Docs: {n} setup guide"])


def distractors(r, k):
    pool = [person(r), person(r, True), tech(r), invented(r), invented(r), tech(r)]
    return r.sample(pool, k)


def context(r, ents, n_distract=None, long=False):
    """A screen snapshot that mentions `ents` among distractors, as the app captures it."""
    n_distract = r.randint(1, 4) if n_distract is None else n_distract
    lines = [mention(r, e) for e in ents] + [mention(r, d) for d in distractors(r, n_distract)]
    r.shuffle(lines)
    app, win = r.choice(L.APPS)
    win = win.format(ch=r.choice(L.CHANNELS), p=person(r)[0], prj=invented(r)[0], c=invented(r)[0])
    if app == "Slack":
        body = f"{win} — " + " ".join(l if ":" in l else l + "." for l in lines)
    elif app == "Mail":
        body = "\n".join(lines)
    else:
        body = " ".join(l if l[-1] in ".!?" else l + "." for l in lines)
    ctx = {}
    if r.random() < 0.5:
        ctx.update(appName=app, windowTitle=win)
    if long or r.random() < 0.15:
        filler = [r.choice(L.FILLER) for _ in range(r.randint(25, 70))]
        pos = r.randint(0, len(filler))
        doc = filler[:pos] + [body] + filler[pos:]
        if r.random() < 0.3:  # OCR'd thread around a short field, like a chat reply box
            ctx.update(text=r.choice(["Got it, ", "", "Sounds good. ", "Re: "]), ocrText="\n".join(doc))
            ctx["cursorOffset"] = len(ctx["text"].encode("utf-16-le")) // 2
        else:
            text = " ".join(doc)
            ctx.update(text=text, cursorOffset=len(text[: r.randint(len(text) // 3, len(text))].encode("utf-16-le")) // 2)
    else:
        ctx["text"] = body
    return ctx


def unrelated_context(r):
    return context(r, [], n_distract=r.randint(2, 5)) if r.random() < 0.7 else {}


# ---------- spoken forms ----------

def lower_transcript(s):
    """What a typed or unpunctuated recognizer transcript looks like: lowercase, no punctuation."""
    s = re.sub(r"[^\w\s'’-]", " ", s.lower())
    return re.sub(r"\s+", " ", s).strip()


def add_fillers(r, s, k=None):
    ws = s.split()
    for _ in range(k if k is not None else r.randint(1, 2)):
        f = r.choice(L.FILLERS)
        i = r.choice([0, 0] + [j for j, w in enumerate(ws) if w.endswith(",")] + [r.randint(1, max(1, len(ws) - 1))])
        ws.insert(i if i == 0 else i + 1 if ws[min(i, len(ws) - 1)].endswith(",") else i, f + ("," if i == 0 else ""))
    out = " ".join(ws)
    return out[0].upper() + out[1:] if out else out


def slot_pool(kind):
    return {"day": L.DAYS, "time": L.TIMES, "num": L.NUMBERS, "place": L.PLACES, "month": L.MONTHS,
            "person": [p for p, _ in L.PEOPLE if p.isascii()]}[kind]


def correction(r):
    """(spoken, clean) for a self-correction like "on Tuesday, no, Thursday"."""
    tmpl, kind = r.choice(L.CORRECTABLE)
    a, b = r.sample(slot_pool(kind), 2)
    cue = r.choice(L.CUES)
    spoken = tmpl.replace("{X}", f"{a}, {cue}, {b}" if r.random() < 0.5 else f"{a} {cue} {b}")
    return spoken, tmpl.replace("{X}", b)


def disfluent(r):
    """(spoken, clean, category)."""
    x = r.random()
    if x < 0.45:
        s, c = correction(r)
        return (add_fillers(r, s, 1) if r.random() < 0.3 else s), c, "d-correction"
    if x < 0.7:
        c = r.choice(L.PLAIN) if r.random() < 0.6 else fill(r, r.choice(L.NAMED))[0]
        return add_fillers(r, c), c, "d-filler"
    if x < 0.85:
        c = r.choice(L.KEEP)
        return c, c, "d-keep"
    c = r.choice(L.ASKS)
    return (add_fillers(r, c, 1) if r.random() < 0.3 else c), c, "d-question"


# ---------- dictation ----------

def speak_items():
    """Utterances to synthesize: names with their context, plus plain/disfluent speech."""
    r, items = R("speak"), []
    for i in range(1100):
        clean, ents = fill(r, r.choice(L.NAMED))
        spoken = add_fillers(r, clean, 1) if r.random() < 0.2 else clean
        items.append({"id": f"sp-named-{i}", "cat": "d-names-audio", "speak": spoken, "target": clean,
                      "context": context(r, ents, long=r.random() < 0.2), "voice": r.choice(VOICES), "rate": r.choice(RATES),
                      "terms": [e[0] for e in ents]})
    for i in range(500):
        spoken, clean, cat = disfluent(r)
        items.append({"id": f"sp-plain-{i}", "cat": cat + "-audio", "speak": spoken, "target": clean,
                      "context": unrelated_context(r), "voice": r.choice(VOICES), "rate": r.choice(RATES), "terms": []})
    return items


def norm(s):
    return re.findall(r"[\w']+", s.lower().replace("-", " ").replace("’", "'"))


def heard_ok(spoken, heard, ctx_terms):
    """True when every difference between what was said and what was heard is a context term
    (a misrecognition the context can fix) or a dropped hesitation."""
    allowed = {w for t in ctx_terms for w in norm(t)} | {"um", "uh"}
    sm = difflib.SequenceMatcher(a=norm(spoken), b=norm(heard), autojunk=False)
    for op, i1, i2, j1, j2 in sm.get_opcodes():
        # "standup" vs "stand up" is fine; "four" vs "4" is not (the model would learn to respell numbers).
        if op != "equal" and not set(sm.a[i1:i2]) <= allowed and "".join(sm.a[i1:i2]) != "".join(sm.b[j1:j2]):
            return False
    return True


def ctx_terms(ctx):
    """Capitalized/odd tokens on screen, as a cheap stand-in for TermExtractor."""
    text = (ctx.get("text") or "") + " " + (ctx.get("ocrText") or "")
    return set(re.findall(r"[\w.+'-]*[A-Z0-9][\w.+'-]*", text))


def audio_dictation(speak, heard):
    out, dropped = [], 0
    for it in speak:
        h = heard.get(it["id"])
        if not h:
            continue
        terms = set(it["terms"]) | ctx_terms(it["context"])
        if not heard_ok(it["speak"], h["boosted"], terms):
            dropped += 1
            continue
        out.append({"id": it["id"], "cat": it["cat"], "transcript": h["boosted"], "context": it["context"], "target": it["target"]})
    print(f"audio: {len(out)} kept, {dropped} dropped (misheard beyond what context fixes)", file=sys.stderr)
    return out


def text_dictation():
    """Typed/unpunctuated transcripts with names misheard toward forms the context can fix."""
    r, out = R("text-dict"), []
    for i in range(900):
        clean, ents = fill(r, r.choice(L.NAMED))
        spoken = add_fillers(r, clean, 1) if r.random() < 0.3 else clean
        for e in ents:  # every misheard entity must be fixable from the screen
            if r.random() < 0.75:
                spoken = spoken.replace(e[0], r.choice(e[1]), 1)
        t = lower_transcript(spoken) if r.random() < 0.7 else spoken
        if r.random() < 0.12:  # saved vocabulary instead of the screen
            vocab = [{"text": e[0], "aliases": [], "weight": 10} for e in ents] + \
                    [{"text": d[0], "aliases": [], "weight": 10} for d in distractors(r, 2)]
            r.shuffle(vocab)
            out.append({"id": f"tx-vocab-{i}", "cat": "d-names-vocab", "transcript": t, "context": unrelated_context(r),
                        "vocabulary": vocab, "target": clean})
        else:
            out.append({"id": f"tx-named-{i}", "cat": "d-names-text", "transcript": t,
                        "context": context(r, ents, long=r.random() < 0.25), "target": clean})
    for i in range(1000):
        spoken, clean, cat = disfluent(r)
        out.append({"id": f"tx-plain-{i}", "cat": cat + "-text", "transcript": lower_transcript(spoken) if r.random() < 0.8 else spoken,
                    "context": unrelated_context(r), "target": clean})
    for i in range(250):  # a word on screen as part of a name, spoken as a plain word: keep it plain
        clean = r.choice(L.PLAIN)
        w = r.choice([w for w in re.findall(r"[a-z]{4,}", clean) if w not in {"that", "this", "with", "from", "they"}] or ["team"])
        trap = (w.capitalize() + r.choice(["ly", "ify", "Stack", "Labs", " Works"]), [], "product")
        out.append({"id": f"tx-echo-{i}", "cat": "d-no-echo", "transcript": lower_transcript(clean),
                    "context": context(r, [trap], long=r.random() < 0.2), "target": clean})
    for i in range(200):  # several sentences, usually ending in a question or request: keep every one (#47)
        parts = r.sample(L.PLAIN, r.randint(1, 2)) + [r.choice(L.ASKS)]
        if r.random() < 0.25:
            r.shuffle(parts)
        spoken = " ".join(add_fillers(r, p, 1) if r.random() < 0.3 else p for p in parts)
        out.append({"id": f"tx-multi-{i}", "cat": "d-multi-text", "transcript": lower_transcript(spoken) if r.random() < 0.8 else spoken,
                    "context": unrelated_context(r), "target": " ".join(parts)})
    return out


# ---------- edits ----------

def ej(action, text, vocab=None, remember=False):
    return json.dumps({"action": action, "text": text, "vocabulary": vocab, "remember": remember},
                      ensure_ascii=False, separators=(",", ":"))


def spell(name, r):
    parts = re.findall(r"[A-Z]?[a-z0-9]+|[A-Z]+(?![a-z])", name)
    sep = "-" if r.random() < 0.7 else " "
    letters = [sep.join(p.upper()) for p in parts]
    if name.islower():
        return "lowercase " + sep.join(name.upper())
    if len(parts) > 1:
        return ", ".join(("capital " if p[0].isupper() else "") + l for p, l in zip(parts, letters))
    return ("capital " if r.random() < 0.4 else "") + letters[0]


def cap(s):
    return s[0].upper() + s[1:] if s else s


def sentence(s):
    s = cap(s.strip())
    return s if s[-1:] in ".!?" else s + "."


def edit_ctx(r):
    return unrelated_context(r) if r.random() < 0.4 else {}


BEFORE = ["hi everyone", "quick update", "good morning team", "heads up", "sorry for the delay", "this is still a draft",
          "as discussed yesterday", "one more thing", "hope you had a great weekend", "welcome to the team"]


def program_edits():
    r, out = R("edits"), []
    add = lambda cat, i, t, sel, ctx, target: out.append(
        {"id": f"{cat}-{i}", "cat": cat, "transcript": t, "selection": sel, "context": ctx, "target": target})

    spellable = [e for e in [person(r) for _ in range(300)] + [invented(r) for _ in range(300)] + [tech(r) for _ in range(200)]
                 if re.fullmatch(r"[A-Za-z0-9]+", e[0])]
    for i in range(450):  # spelled corrections of a single term
        n, aliases, _ = r.choice(spellable)
        sel = r.choice(aliases)
        if sel.replace(" ", "") == n.lower() and r.random() < 0.5:
            sel = n.lower()
        t = r.choice(L.SPELL_INTRO).format(n=n, s=spell(n, r))
        rem = r.random() < 0.12
        if rem:
            t += r.choice(L.REMEMBER)
        if r.random() < 0.3:
            t = cap(t)
        add("e-correct-spelled", i, t, sel, edit_ctx(r) if r.random() < 0.7 else context(r, [(n, [], "x")]),
            ej("correct", n, {"text": n, "aliases": [sel.lower()]}, rem))

    for i in range(450):  # correct a misheard name from the screen, often far from the cursor
        e = r.choice([person(r, r.random() < 0.4), invented(r), invented(r), tech(r)])
        kind = "company" if e[2] == "company" else e[2] if e[2] in L.CONTEXT_FIX else "product"
        sel = r.choice(e[1])
        if sel.replace(" ", "") == e[0].lower().replace(" ", "") and " " not in sel and " " not in e[0]:
            sel = sel[: len(sel) // 2] + " " + sel[len(sel) // 2:]
        add("e-correct-context", i, r.choice(L.CONTEXT_FIX[kind]), sel, context(r, [e], long=r.random() < 0.45),
            ej("correct", e[0], {"text": e[0], "aliases": [sel.lower()]}))

    def typo(w):
        j = r.randrange(1, len(w) - 1)
        return r.choice([w[:j] + w[j + 1] + w[j] + w[j + 2:], w[:j] + w[j + 1:], w[:j] + w[j] + w[j:]])
    for i in range(200):  # typos
        clean = r.choice(L.PLAIN) if r.random() < 0.5 else fill(r, r.choice(L.NAMED))[0]
        ws = clean.split()
        cand = [j for j, w in enumerate(ws) if re.fullmatch(r"[a-z]{5,}", w)]
        if not cand:
            continue
        for j in r.sample(cand, min(len(cand), r.randint(1, 2))):
            ws[j] = typo(ws[j])
        if " ".join(ws) == clean:
            continue
        add("e-correct-typo", i, r.choice(L.TYPO), " ".join(ws), edit_ctx(r), ej("correct", clean))

    grammar = [("the reports is ready for review", "The reports are ready for review."),
               ("{P} have went to the {T} meetup twice", "{P} has gone to the {T} meetup twice."),
               ("we should of asked {P} first", "We should have asked {P} first."),
               ("their going to update the {T} config", "They're going to update the {T} config."),
               ("there is less bugs in this release", "There are fewer bugs in this release."),
               ("{P} don't like the new layout", "{P} doesn't like the new layout."),
               ("whose going to the {C} dinner", "Who's going to the {C} dinner?"),
               ("i seen the {T} logs this morning", "I saw the {T} logs this morning."),
               ("can you sends the file to {P}", "Can you send the file to {P}?"),
               ("we was planning to migrate to {T}", "We were planning to migrate to {T}."),
               ("{P} and {P2} is leading the {PRJ} work", "{P} and {P2} are leading the {PRJ} work."),
               ("its a easy fix for the {T} bug", "It's an easy fix for the {T} bug."),
               ("the team have finish the migration", "The team has finished the migration."),
               ("if i was you i would ask {P}", "If I were you, I would ask {P}."),
               ("each of the designers have a laptop", "Each of the designers has a laptop."),
               ("{P} could of fixed it yesterday", "{P} could have fixed it yesterday."),
               ("the data from {C} are wrong", "The data from {C} is wrong."),
               ("we doesn't need another {T} license", "We don't need another {T} license."),
               ("between you and i the demo was rough", "Between you and me, the demo was rough."),
               ("the {C} servers was down all night", "The {C} servers were down all night.")]
    for i in range(160):
        bad, good = r.choice(grammar)
        vals = {}
        def sub(m):
            k = m.group(1)
            if k not in vals:
                vals[k] = fill(r, "{" + k + "}")[0]
            return vals[k]
        bad_s, good_s = re.sub(r"\{(\w+)\}", sub, bad), re.sub(r"\{(\w+)\}", sub, good)
        add("e-correct-grammar", i, r.choice(L.GRAMMAR), bad_s, edit_ctx(r), ej("correct", good_s))

    for i in range(400):  # inserts
        before = i % 8 >= 5
        x = r.choice(BEFORE if before else L.PHRASES)
        said = add_fillers(r, x, 1).lower() if r.random() < 0.2 else x
        sel = r.choice(L.PLAIN) if r.random() < 0.6 else fill(r, r.choice(L.NAMED))[0]
        if not before:
            add("e-insert-after", i, r.choice(L.INSERT_AFTER).format(x=said), sel, edit_ctx(r), ej("insertAfter", " " + sentence(x)))
        else:
            add("e-insert-before", i, r.choice(L.INSERT_BEFORE).format(x=said), sel, edit_ctx(r), ej("insertBefore", sentence(x) + " "))

    for i in range(380):  # the utterance is the new text
        if i % 5 < 2:
            new = r.choice(L.TITLES)
            sel = r.choice([t for t in L.TITLES if t != new])
            said = new if r.random() < 0.6 else new.lower()
            add("e-replace", i, said, sel, edit_ctx(r), ej("replace", new))
        else:
            new = r.choice(L.PLAIN + L.KEEP) if r.random() < 0.6 else fill(r, r.choice(L.NAMED))[0]
            sel = r.choice(L.PLAIN)
            if new == sel:
                continue
            said = add_fillers(r, new, 1) if r.random() < 0.25 else new
            add("e-replace", i, lower_transcript(said) if r.random() < 0.5 else said, sel, edit_ctx(r), ej("replace", new))

    for i in range(260):  # make it shorter: padded core → core
        core = r.choice(L.CORES)
        sel = f"{r.choice(L.PADDING_OPEN)} {core}{r.choice(L.PADDING_CLOSE)}"
        add("e-shorter", i, r.choice(L.SHORTER), sel, edit_ctx(r), ej("edit", sentence(core)))

    verbs = {"book", "order", "send", "print", "update", "tag", "notify", "review", "schedule", "set", "vacuum", "take",
             "fold", "fix", "add", "improve", "write", "call", "renew", "finalize", "hire", "plan", "water", "feed",
             "collect", "draft", "invite", "test", "clean", "replace", "repaint", "post", "email"}

    def prose(items):
        a = items
        if a[0].split()[0] not in verbs:  # nouns: "We need a, b, and c."
            return r.choice([f"We need {', '.join(a[:-1])}, and {a[-1]}.", f"Things to get: {', '.join(a)}.",
                             f"Please pick up {', '.join(a[:-1])} and {a[-1]}.", f"Don't forget {', '.join(a[:-1])}, and {a[-1]}."])
        s = r.random()
        if s < 0.35:
            return f"We need to {', '.join(a[:-1])}, and {a[-1]}." if len(a) > 2 else f"We need to {a[0]} and {a[1]}."
        if s < 0.6:
            k = max(1, len(a) - 1)
            first = f"{', '.join(a[:k - 1])} and {a[k - 1]}" if k > 1 else a[0]
            return f"Don't forget to {first}." + (f" Also {a[k]}." if k < len(a) else "")
        if s < 0.8:
            return f"First {a[0]}, then " + ", then ".join(a[1:]) + "."
        return f"To do: {', '.join(a)}."
    for i in range(340):
        lst = r.choice(L.LISTS)
        items = lst[: r.randint(3, len(lst))] if len(lst) > 3 else lst[:]
        sel = prose(items)
        if i % 4 == 3:
            add("e-numbered", i, r.choice(L.NUMBERED), sel, edit_ctx(r),
                ej("edit", "\n".join(f"{k + 1}. {x}" for k, x in enumerate(items))))
        else:
            add("e-bullets", i, r.choice(L.BULLETS), sel, edit_ctx(r), ej("edit", "\n".join(f"- {x}" for x in items)))

    for i in range(100):
        t, how = r.choice(L.CASE)
        sel = r.choice(L.TITLES + L.PHRASES).lower() if how != "lower" else r.choice(L.TITLES).upper()
        target = {"upper": sel.upper(), "lower": sel.lower(), "title": " ".join(cap(w) for w in sel.split())}[how]
        if target != sel:
            add("e-case", i, t, sel, edit_ctx(r), ej("edit", target))
    return out


def teach_items():
    """Edits that need a writer: tone, translation, rephrasing. The teacher's reply becomes the target after checks."""
    r, out = R("teach"), []
    for i in range(380):
        src = fill(r, r.choice(L.INFORMAL if r.random() < 0.7 else L.FORMAL))[0]
        tone = r.choice(L.TONES)
        if src in L.FORMAL:
            tone = r.choice(["more casual", "friendlier", "less formal", "simpler"])
        t = r.choice(["make this {t}", "make it {t}", "rewrite this to be {t}", "can you make this {t}", "{t} please"]).format(t=tone)
        out.append({"id": f"e-tone-{i}", "cat": "e-tone", "transcript": t, "selection": src, "context": edit_ctx(r)})
    for i in range(300):
        lang, code = r.choice(L.LANGS)
        src = r.choice(L.PLAIN + L.PHRASES + L.KEEP) if r.random() < 0.7 else fill(r, r.choice(L.NAMED))[0]
        t = r.choice(["translate this to {l}", "translate into {l}", "in {l} please", "say this in {l}", "{l} translation"]).format(l=lang)
        out.append({"id": f"e-translate-{i}", "cat": "e-translate", "lang": code, "transcript": t, "selection": sentence(src),
                    "context": edit_ctx(r)})
    for i in range(160):
        src = fill(r, r.choice(L.NAMED))[0] if r.random() < 0.5 else r.choice(L.PLAIN)
        t = r.choice(["rephrase this", "make it a question", "simplify this", "say this more clearly", "reword this",
                      "make this sound more positive", "make it more enthusiastic"])
        out.append({"id": f"e-rephrase-{i}", "cat": "e-rephrase", "transcript": t, "selection": src, "context": edit_ctx(r)})
    return out


# ---------- v3 families (#60) ----------
# Dictation transcripts below are what the user says. PoptalkDatagen render runs Pipeline.dictationPrepass on them
# (spoken quotes/brackets/line breaks → marks, numbers → digits) and Pipeline.spokenNumbers on dictation targets;
# `split` then drops any row whose target doesn't carry the same marks and digits as the transcript the model sees.

def utf16(s):
    return len(s.encode("utf-16-le")) // 2


def long_screen(r):
    """A long chat, terminal or email screen with the cursor in the reply field (#47)."""
    kind = r.choice(["slack", "messages", "terminal", "mail"])
    pick = lambda pool, lo, hi: [r.choice(pool) for _ in range(r.randint(lo, hi))]
    if kind in ("slack", "messages"):
        p = person(r)[0]
        who = (lambda: person(r)[0]) if kind == "slack" else (lambda: r.choice([p, "Me"]))
        thread = "\n".join(f"{who()}: {l}" for l in pick(L.CHAT_LINES, 15, 40))
        return {"appName": "Slack" if kind == "slack" else "Messages", "windowTitle": r.choice(L.CHANNELS) if kind == "slack" else p,
                "text": "", "cursorOffset": 0, "ocrText": thread}
    if kind == "terminal":
        text = "\n".join(pick(L.TERMINAL_LINES, 25, 70)) + "\n$ "
        return {"appName": "Terminal", "windowTitle": "zsh — 120×40", "text": text, "cursorOffset": utf16(text)}
    return {"appName": "Mail", "windowTitle": f"Re: {r.choice(L.TITLES)}", "cursorOffset": 0,
            "text": "\n\n" + "\n".join(pick(L.MAIL_LINES + L.FILLER, 20, 50))}


def letters(name, r):
    """A name spelled out as Parakeet writes it: spaced, hyphenated or comma-separated capitals."""
    return r.choice([" ", " ", "-", ", "]).join(name.upper())


def spoken_address(s):
    return re.sub(r"\s+", " ", s.replace("@", " at ").replace(".", " dot ").replace("/", " slash ")
                  .replace("_", " underscore ").replace("-", " dash ")).strip()


def v3_dictation():
    out = []
    add = lambda cat, i, t, ctx, target: out.append({"id": f"{cat}-{i}", "cat": cat, "transcript": t, "context": ctx, "target": target})

    r = R("v3-multi")  # long chat/terminal/email screens: keep every sentence (#47)
    for i in range(150):
        parts = r.sample(L.MULTI_STATEMENTS, r.randint(1, 3)) + [r.choice(L.MULTI_REQUESTS + L.ASKS)]
        if r.random() < 0.2:
            r.shuffle(parts)
        spoken = " ".join(add_fillers(r, p, 1) if r.random() < 0.3 else p for p in parts)
        add("d-multi-screen", i, lower_transcript(spoken) if r.random() < 0.7 else spoken, long_screen(r), " ".join(parts))

    r = R("v3-marks")  # quotes, brackets and line breaks from the pre-pass stay (#48)
    for i in range(150):
        if i % 2 == 0:
            if r.random() < 0.5:
                q = r.choice(L.QUOTED)
                target = r.choice(L.QUOTE_T).format(q=q)
                spoken = target.replace(f"“{q}”", r.choice(["quote {q} unquote", "quote, {q}, end quote", "quote {q} end quote"]).format(q=q))
            else:
                p = r.choice(L.PAREN)
                target = r.choice(L.PAREN_T).format(p=p)
                spoken = target.replace(f"({p})", r.choice(["open paren {p} close paren", "open parenthesis {p} close parenthesis"]).format(p=p))
            x = r.random()
            t = target[0].lower() + target[1:-1] if x < 0.3 else lower_transcript(spoken) if x < 0.65 else spoken
        else:
            body = r.sample(L.MULTI_STATEMENTS + L.PLAIN, 2)
            shape = r.randrange(3)
            if shape == 0:
                segs, breaks = [fill(r, r.choice(L.GREETINGS))[0], " ".join(body)], ["line"]
            elif shape == 1:
                segs, breaks = body, ["paragraph"]
            else:
                segs, breaks = [body[0], r.choice(L.SIGNOFFS), person(r)[0]], ["paragraph", "line"]
            target, spoken = segs[0], segs[0]
            for seg, b in zip(segs[1:], breaks):
                target += ("\n" if b == "line" else "\n\n") + seg
                spoken += f" {r.choice(['new', 'New'])} {b}{r.choice(['.', ','])} {seg}"
            x = r.random()
            # Typed line breaks survive the pre-pass, paragraph breaks don't (stripHesitations collapses "\n\n"): say those.
            t = target if x < 0.3 and "\n\n" not in target else spoken.lower() if x < 0.55 else spoken
        add("d-keep-marks", i, t, unrelated_context(r), target)

    r = R("v3-list")  # "bullet … bullet …" / "first … second …" while dictating (#48)
    for i in range(120):
        lst = r.choice(L.LISTS)
        items = lst[: r.randint(3, len(lst))] if len(lst) > 3 else lst[:]
        lead = r.choice(L.LIST_LEADS) if r.random() < 0.6 else None
        cues = L.ORDINALS[: len(items)] if i % 3 == 2 else [r.choice(["bullet", "bullet point"])] * len(items)
        lines = [f"{k + 1}. {x}" if i % 3 == 2 else f"- {x}" for k, x in enumerate(items)]
        if r.random() < 0.5:
            t = " ".join(f"{c} {x}" for c, x in zip(cues, items))
            t = f"{lead} {t}" if lead else t
        else:
            t = " ".join(f"{cap(c)} {x}." for c, x in zip(cues, items))
            t = f"{cap(lead)}: {t}" if lead else t
        add("d-list", i, t, unrelated_context(r), "\n".join(([cap(lead) + ":"] if lead else []) + lines))

    r = R("v3-email")  # emails, URLs and handles (#48)
    firsts = [p.lower() for p, _ in L.PEOPLE if re.fullmatch(r"[A-Za-z]+", p)]
    lasts = [s.lower() for s, _ in L.SURNAMES if re.fullmatch(r"[A-Za-z]+", s)]
    for i in range(120):
        dom = f"{(r.choice(L.PREFIX) + r.choice(L.SUFFIX)).lower()}.{r.choice(L.TLDS)}"
        f, l = r.choice(firsts), r.choice(lasts)
        k = i % 3
        if k == 0:
            addr = r.choice([f, f"{f}.{l}", f"{f[0]}{l}", f"{f}_{l}", "hello", "billing"]) + "@" + dom
            tmpl, said = r.choice(L.EMAIL_T), spoken_address(addr)
        elif k == 1:
            addr = r.choice([dom, f"{dom}/{r.choice(L.URL_PATHS)}", f"docs.{dom}", f"{dom}/{r.choice(L.URL_PATHS)}/{r.choice(L.URL_PATHS)}"])
            tmpl, said = r.choice(L.URL_T), spoken_address(addr)
        else:
            addr = "@" + r.choice([f, f"{f}_{l}", dom.split(".")[0]])
            tmpl, said = r.choice(L.HANDLE_T), "at sign " + spoken_address(addr[1:])
        target, spoken = tmpl.format(e=addr, u=addr, h=addr), tmpl.format(e=said, u=said, h=said)
        add("d-email-url", i, lower_transcript(spoken) if r.random() < 0.7 else spoken, unrelated_context(r), target)

    r = R("v3-spell")  # spelling while dictating, often after a misheard name: the spelling wins (#48, #50)
    names = [(p, a) for p, a in L.PEOPLE if re.fullmatch(r"[A-Za-z]+", p)] + [(n, [s]) for n, s, _ in L.LETTER_NAMES]
    for i in range(80):
        n, heard = r.choice(names)
        x = f"{r.choice(heard) if r.random() < 0.6 else n}{r.choice([', ', ' '])}{letters(n, r)}"
        tmpl, d = r.choice(L.SPELL_DICT_T), r.choice(L.DAYS)
        spoken = tmpl.format(x=x, D=d)
        add("d-spelled", i, spoken if r.random() < 0.6 else spoken[0].lower() + spoken[1:-1], unrelated_context(r), tmpl.format(x=n, D=d))

    r = R("v3-num")  # spoken numbers: the ITN pass turns them into digits and the target keeps them (#59)
    for i in range(160):
        vals = {"CN": r.choice(L.COMPOUND), "U": r.choice(L.SMALL), "U2": r.choice(L.SMALL), "SM": r.choice(L.SMALL),
                "ORD": r.choice(L.ORD_COMPOUND), "CL": r.choice(L.CLOCK), "AP": r.choice(["pm", "am", "PM"]),
                "D": r.choice(L.DAYS), "M": r.choice(L.MONTHS)}
        clean = re.sub(r"\{(\w+)\}", lambda m: vals[m.group(1)], r.choice(L.NUM_T))
        x = r.random()
        t = lower_transcript(clean) if x < 0.6 else ("Um, " + clean[0].lower() + clean[1:]) if x < 0.75 else clean
        add("d-num", i, t, unrelated_context(r), clean)
    return out


def v3_edits():
    out = []
    add = lambda cat, i, t, sel, ctx, target: out.append(
        {"id": f"{cat}-{i}", "cat": cat, "transcript": t, "selection": sel, "context": ctx, "target": target})

    r = R("v3-spell-edit")  # spaced/hyphenated spelling after a misheard name → correct + vocabulary (#50)
    people = [(p, a, a) for p, a in L.PEOPLE if re.fullmatch(r"[A-Za-z]+", p)]
    products = [(e[0], [e[1][0]], e[1]) for e in (invented(r) for _ in range(200))
                if e[2] == "product" and re.fullmatch(r"[A-Z][a-z]+", e[0])]
    pools = [[(n, [s], sels) for n, s, sels in L.LETTER_NAMES], people, products]
    for i in range(120):
        n, heard, sels = r.choice(pools[i % 3])
        sel = r.choice(sels)
        if sel.lower() == n.lower():
            continue
        x = f"{r.choice(heard)}{r.choice([', ', ' '])}{letters(n, r)}"
        t = r.choice(L.SPELL_EDIT_T).format(x=x)
        rem = r.random() < 0.1
        if rem:
            t += r.choice(L.REMEMBER)
        add("e-spelled-misheard", i, cap(t) if r.random() < 0.4 else t, sel, edit_ctx(r),
            ej("correct", n, {"text": n, "aliases": [sel.lower()]}, rem))

    r = R("v3-join")  # the screen's form joins the selection's words: "pg bouncer" → "pgbouncer" (#45)
    joined = [(p + s, [f"{p} {s}", f"{' '.join(p)} {s}"]) for p in L.JOIN_PREFIX for s in L.JOIN_SUFFIX if p + s != "pgvector"]
    joined += [(t, [a for a in ta if " " in a]) for t, ta in L.TECH if " " not in t and t != "pgvector" and any(" " in a for a in ta)]
    for i in range(120):
        n, aliases = r.choice(joined)
        sel = r.choice(aliases)
        add("e-correct-joined", i, r.choice(L.JOIN_FIX), sel, context(r, [(n, aliases, "product")], long=r.random() < 0.45),
            ej("correct", n, {"text": n, "aliases": [sel.lower()]}))

    r = R("v3-bare")  # a bare phrase over a selection replaces it (#44)
    for i in range(100):
        new, sel = r.sample(L.SHORT_TERMS, 2)
        if r.random() < 0.3:
            sel = r.choice(L.TITLES)
        said = cap(new) + "." if r.random() < 0.5 else new
        add("e-replace-bare", i, ("um " + said) if r.random() < 0.15 else said, sel, edit_ctx(r), ej("replace", said.rstrip(".")))

    r = R("v3-tense")  # "Replaced this with X" (Parakeet's past tense) is still a replace with X (#53)
    for i in range(80):
        new = r.choice([r.choice(L.SHORT_TERMS), r.choice(L.TITLES), person(r)[0], tech(r)[0]])
        sel = r.choice(L.SHORT_TERMS + L.TITLES)
        if new.lower() == sel.lower():
            continue
        verb, obj = r.choice(L.REPLACE_VERBS), r.choice(L.REPLACE_OBJ)
        t = " ".join(w for w in [verb, obj, "with", new] if w) + ("." if r.random() < 0.6 else "")
        add("e-replace-tense", i, t, sel, edit_ctx(r), ej("replace", new))
    return out


# ---------- v4 families: from aggregate history counts ----------
# Both Macs' history, read as counts only: ~85% of dictations went to coding-agent terminals with screens of 4–6k
# characters, 10–19% were three words or fewer, and v3 put list markers on 5 of 60 dictations that had no list cue.

def agent_screen(r, extra=()):
    """A coding agent's terminal: tool calls, diffs and bullet lists, the cursor at its prompt."""
    lines, budget = [], r.randint(1500, 3500)  # under Prompts.window's 4000, so every `extra` line stays in view
    while sum(len(l) + 1 for l in lines) < budget:
        lines.append(r.choice(L.AGENT_LINES))
    for x in extra:
        lines.insert(r.randint(0, len(lines)), x)
    text = "\n".join(lines) + "\n\n> "
    app, win = r.choice(L.AGENT_APPS)
    return {"appName": app, "windowTitle": win.format(w=r.choice(L.REPO_WORDS)), "text": text, "cursorOffset": utf16(text)}


def heard(r, clean):
    """A clean sentence as it reaches the model: punctuated as Parakeet writes it (then the target is unchanged),
    bare lowercase, or with a filler."""
    x = r.random()
    if x < 0.45:
        return clean
    if x < 0.75:
        return lower_transcript(clean)
    s = add_fillers(r, clean if re.match(r"I\b", clean) else clean[0].lower() + clean[1:], 1)
    return lower_transcript(s) if r.random() < 0.5 else s


def ident(r):
    """(as on screen, as spoken): loadConfig / load_config / LoadConfig ↔ "load config"."""
    h, t = r.choice(L.ID_HEAD), r.choice(L.ID_TAIL)
    form = r.choice([h + t.capitalize(), h + t.capitalize(), f"{h}_{t}", h.capitalize() + t.capitalize()])
    return form, f"{h} {t}"


def v4_dictation():
    out = []
    add = lambda cat, i, t, ctx, target: out.append({"id": f"{cat}-{i}", "cat": cat, "transcript": t, "context": ctx, "target": target})

    r = R("v4-terminal")  # replies at a coding agent's prompt: keep them as said, no bullets, no screen text
    for i in range(300):
        x = r.random()
        parts = [r.choice(L.AGENT_SHORT)] if x < 0.3 else r.sample(L.AGENT_SAID, 1 if x < 0.7 else r.randint(2, 3))
        if x >= 0.7 and r.random() < 0.3:
            parts.insert(0, r.choice(L.AGENT_SHORT))
        target = " ".join(parts)
        add("d-terminal", i, heard(r, target), agent_screen(r), target)

    r = R("v4-ident")  # an identifier on the agent's screen, spoken as words: write it as the screen does
    for i in range(120):
        (n, spoken), others = ident(r), [ident(r)[0] for _ in range(r.randint(1, 3))]
        lines = [r.choice(L.IDENT_LINES).format(I=v) for v in [n] + [o for o in others if o.lower().replace("_", "") != n.lower().replace("_", "")]]
        tmpl = r.choice(L.IDENT_T)
        t = tmpl.format(I=spoken)
        t, ctx = lower_transcript(t) if r.random() < 0.6 else t, agent_screen(r, lines)
        assert n in ctx["text"][-4000:], "the identifier must stay inside the window the model sees"
        add("d-terminal-names", i, t, ctx, tmpl.format(I=n))

    r = R("v4-no-list")  # to-dos said as one sentence, no "bullet"/"first … second": prose, even over a bulleted screen
    for i in range(150):
        items = r.choice(L.LISTS + L.DEV_TODOS * 2)
        sel = r.sample(items, r.randint(2, min(3, len(items))))
        joined = " and ".join(sel) if len(sel) == 2 else ", ".join(sel[:-1]) + r.choice([" and ", ", and "]) + sel[-1]
        target = cap(r.choice(L.VERB_PROSE if " " in items[0] else L.NOUN_PROSE).format(L=joined))
        if r.random() < 0.3:
            target = r.choice(L.AGENT_SAID + L.AGENT_SHORT) + " " + target
        add("d-no-list", i, heard(r, target), agent_screen(r) if r.random() < 0.6 else unrelated_context(r), target)

    r = R("v4-openers")  # a sentence-opening So/Well/Okay is the speaker's, not filler: it stays
    for i in range(60):
        target = r.choice(L.KEEP_OPENERS)
        if r.random() < 0.3:
            target += " " + r.choice(L.PLAIN + L.AGENT_SAID)
        add("d-keep-opener", i, heard(r, target), agent_screen(r) if r.random() < 0.4 else unrelated_context(r), target)
    return out


# ---------- v5: short lowercase imperatives ----------
# On invented probes every model returned some lowercase commands ("send the slides to kwame") as heard, uncapitalized.

def v5_dictation():
    r, out = R("v5-imperative"), []
    short = [t for t in L.IMPERATIVES if len(t.split()) <= 5]
    while len(out) < 200:
        if r.random() < 0.15:  # two commands in one breath: two sentences
            (a, ea), (b, eb), j = fill(r, r.choice(short)), fill(r, r.choice(short)), r.choice(L.RUNON_JOIN)
            spoken, ents = a + j + b, ea + eb
            target = (sentence(a + j + b) if AS_SAID and j.startswith(" and ")  # #126: "and then" stays as said
                      else sentence(a) + " " + sentence((j.split()[-1] + " " if j.strip() else "") + b))
        else:
            c, ents = fill(r, r.choice(L.IMPERATIVES))
            x = r.random()
            if x < 0.2:
                c += ", please"
            elif x < 0.4:
                c = r.choice(L.IMPERATIVE_LEADS) + " " + c
            spoken = target = sentence(c)
        if not 3 <= len(target.split()) <= 15:
            continue
        t = lower_transcript(add_fillers(r, spoken, 1) if r.random() < 0.1 else spoken)
        ctx = context(r, ents) if ents and r.random() < 0.4 else r.choice([long_screen, agent_screen, unrelated_context])(r)
        out.append({"id": f"d-imperative-{len(out)}", "cat": "d-imperative", "transcript": t, "context": ctx, "target": target})
    return out


def v5_edits():
    """Inserted text said as a lowercase command comes back as a sentence."""
    r, out = R("v5-imperative-edit"), []
    for i in range(60):
        x = fill(r, r.choice(L.IMPERATIVES))[0]
        sel = r.choice(L.PLAIN) if r.random() < 0.6 else fill(r, r.choice(L.NAMED))[0]
        if i % 5 < 3:
            t, target = r.choice(L.INSERT_AFTER).format(x=lower_transcript(x)), ej("insertAfter", " " + sentence(x))
        else:
            t, target = r.choice(L.INSERT_BEFORE).format(x=lower_transcript(x)), ej("insertBefore", sentence(x) + " ")
        out.append({"id": f"e-insert-imperative-{i}", "cat": "e-insert-imperative", "transcript": t, "selection": sel,
                    "context": edit_ctx(r), "target": target})
    return out


def check_v5():
    """`gen.py check`: the v5 families are built and shaped as intended (no GPU, writes nothing)."""
    cats = Counter(it["cat"] for it in program_items())
    assert cats["d-imperative"] == 200 and cats["e-insert-imperative"] == 60, cats
    for it in v5_dictation():
        t, y = it["transcript"], it["target"]
        assert t == lower_transcript(t) and t[0].islower(), it
        assert y[0].isupper() and y[-1] in ".!?" and 3 <= len(y.split()) <= 15, it
        assert all(w in y for w in L.DAYS + L.MONTHS if w.lower() in t.split()), it
    for it in v5_edits():
        text = json.loads(it["target"])["text"].strip()
        assert it["transcript"] == it["transcript"].lower() and text[0].isupper() and text[-1] == ".", it
    print(f"v5 check ok: {cats['d-imperative']} d-imperative, {cats['e-insert-imperative']} e-insert-imperative")


# ---------- v6: self-corrections beyond "A no B" (#98 phase 2) ----------
# Cross-sentence fixes, cancellations, restatements and "A no B instead", plus look-alikes that stay.

def plain_or_lower(r, s):  # as Parakeet punctuates it or bare; no fillers, which can land inside a cue ("no, I mean forget that")
    return s if r.random() < 0.4 else lower_transcript(s)


def v6_later(r):  # a later sentence fixes an earlier value: change it in place, drop the correcting words
    tmpl, kind = r.choice(L.CORRECTABLE)
    a, b = r.sample(slot_pool(kind), 2)
    mid = r.sample(L.BETWEEN, r.randint(0, 2))
    said = " ".join([tmpl.replace("{X}", a)] + mid + [f"{r.choice(L.LATER_CUES)} {b}."])
    return plain_or_lower(r, said), " ".join([tmpl.replace("{X}", b)] + mid)


def v6_cancel(r):  # "scratch that" / "never mind" / "forget it": the cancelled sentence goes, the rest stays
    drop, keep = r.choice(L.CANCELS)
    lead = [r.choice(L.PLAIN)] if r.random() < 0.3 else []
    cue = r.choice(L.CANCEL_CUES)
    said, target = (lead + [drop, cue], lead) if lead and r.random() < 0.4 else (lead + [drop, cue, keep], lead + [keep])
    return plain_or_lower(r, " ".join(said)), " ".join(target)


def v6_restate(r):  # the same sentence again with one change, no cue: keep the second
    tmpl, kind = r.choice(L.CORRECTABLE)
    a, b = r.sample(slot_pool(kind), 2)
    first = tmpl.replace("{X}", a) if r.random() < 0.5 else sentence(tmpl.split("{X}")[0] + a)  # or restarted after it
    said = f"{first} {tmpl.replace('{X}', b)}"
    return lower_transcript(said) if r.random() < 0.8 else said, tmpl.replace("{X}", b)


def v6_instead(r):  # "A no B instead" swaps A for B; never "not A"
    tmpl, kind, prep = r.choice(L.INSTEAD_T)
    a, b = r.choice(kind) if isinstance(kind, list) else r.sample(slot_pool(kind), 2)
    fix = f"{prep} {b}" if prep and r.random() < 0.4 else b
    cue = r.choice(["no", "no", "no wait", "sorry no"])
    said = tmpl.replace("{X}", f"{a}, {cue}, {fix} instead" if r.random() < 0.3 else f"{a} {cue} {fix} instead")
    return lower_transcript(said) if r.random() < 0.7 else said, tmpl.replace("{X}", b)


def v6_keep(r):  # the cue words as content: nothing to drop
    s = r.choice(L.KEEP_CUES)
    return heard(r, s), s


V6 = {"d-correct-later": (150, v6_later), "d-cancel": (150, v6_cancel), "d-restate": (120, v6_restate),
      "d-instead": (120, v6_instead), "d-keep-cue": (60, v6_keep)}


def v6_dictation():
    """Each family draws until it has n items clean of bench, held-out and prompt-E text."""
    out, checker = [], Checker()
    for cat, (n, make) in V6.items():
        r, k = R(cat), 0
        while k < n:
            t, target = make(r)
            it = {"id": f"{cat}-{k}", "cat": cat, "transcript": t, "context": unrelated_context(r), "target": target}
            if not checker.reason(it):
                out.append(it)
                k += 1
    return out


def check_v6():
    """`gen.py check`: the v6 families are built, shaped as intended and clean of bench/held-out/prompt text."""
    cats = Counter(it["cat"] for it in program_items())
    assert all(cats[c] == n for c, (n, _) in V6.items()), cats
    has = lambda s, w: re.search(rf"(?<!\w){re.escape(w)}(?!\w)", s, re.I)
    checker, hits, ids = Checker(), [], set()
    for it in v6_dictation():
        ids.add((it["transcript"], it["target"]))
        t, y, cat = it["transcript"], it["target"], it["cat"]
        assert y[0].isupper() and y[-1] in ".!?", it
        if cat == "d-keep-cue":
            assert norm(t) == norm(y) or len(norm(t)) > len(norm(y)), it  # only fillers added
        else:
            assert len(norm(y)) < len(norm(t)), it
        if cat == "d-correct-later":
            assert not has(y, "meant") and not has(y, "correction"), it
        if cat == "d-cancel":
            assert not any(has(y, w) for w in ("scratch", "never mind", "forget")), it
        if cat == "d-instead":
            assert not has(y, "instead") and not has(y, "not"), it
        if (why := checker.reason(it)):
            hits.append(f"{it['id']}: {why}")
    assert not hits, "\n".join(hits)
    print("v6 check ok: " + ", ".join(f"{cats[c]} {c}" for c in V6) + f"; {len(ids)} distinct, 0 contaminated")


# ---------- v7: composable ASR-style mutations (#103) ----------
# Real dictations (training/pool_profile.py, counts only) arrive punctuated and cased by Parakeet, with more "uh"/"um"
# and fewer cues than the pool. v7 takes existing dictation items and applies 1–3 mutators (the items themselves are
# the 0 case). A transcript is a token list; each mutator owns the tokens it adds or swaps, never touches owned
# tokens or a cue phrase, and never inserts inside an owned span. `v7_sane` re-checks that after every step.

V7_BASES = {"d-names-text", "d-names-vocab", "d-filler-text", "d-correction-text", "d-question-text", "d-keep-text",
            "d-multi-text", "d-multi-screen", "d-terminal", "d-no-list", "d-keep-opener", "d-imperative",
            "d-correct-later", "d-cancel", "d-restate", "d-instead"}
V7_CUE_CATS = {"d-correction-text", "d-correct-later", "d-cancel", "d-restate", "d-instead"}


def _phrases(ps):
    alts = {r"\W+".join(map(re.escape, re.findall(r"[\w']+", p.lower()))) for p in ps}
    return re.compile(r"(?<![\w'])(?:" + "|".join(sorted(alts, key=len, reverse=True)) + r")(?![\w'])", re.I)


V7_FILLERS = _phrases(L.FILLERS)
V7_CUE = _phrases(L.CUES + L.LATER_CUES + L.CANCEL_CUES + ["instead", "never mind", "nevermind", "forget it", "forget that",
                                                           "scratch that", "rather", "I meant", "correction"])
V7_PROPER = ({w for n, _ in L.PEOPLE + L.SURNAMES + L.TECH + L.SOUNDALIKE_TERMS for w in n.split()}
             | set(L.DAYS + L.MONTHS + L.PROJECT_HEAD + L.COMPANY_TAIL))
V7_TERMS = ([(n, a, "person", False) for n, a in L.PEOPLE + L.SURNAMES] + [(n, a, "product", False) for n, a in L.TECH]
            + [(n, a, "product", True) for n, a in L.SOUNDALIKE_TERMS])
V7_INVENTED = re.compile(rf"\b({'|'.join(L.PREFIX)})({'|'.join(s.capitalize() for s in L.SUFFIX if len(s) > 3)}|"
                         rf"{'|'.join(s for s in L.SUFFIX if len(s) <= 3)})\b")
V7_HOMOPHONES, V7_SWAPS = dict(L.HOMOPHONES), dict(L.FUNCTION_SWAPS)


def decap(w):
    """A sentence-start word as it reads mid-sentence: "The" → "the"; names, "I" and CamelCase stay."""
    core = re.sub(r"\W+$", "", w)
    if (not core[:1].isupper() or core == "I" or core.startswith("I'") or any(c.isupper() for c in core[1:])
            or core in V7_PROPER or any(core.startswith(p) for p in L.PREFIX)):
        return w
    return w[0].lower() + w[1:]


def v7_state(it):
    t, toks = it["transcript"], []
    for m in re.finditer(r"\S+", t):
        toks.append({"w": m.group(), "own": None, "orig": m.group(), "at": (m.start(), m.end())})
    # Cue phrases and the base's own fillers are locked: nothing lands inside "forget that" or "you know".
    for k, m in enumerate([*V7_CUE.finditer(t), *V7_FILLERS.finditer(t)]):
        for x in toks:
            if x["at"][0] < m.end() and m.start() < x["at"][1]:
                x["own"] = x["own"] or f"lock{k}"
    for a, b in zip(toks, toks[1:]):  # "Um, Send the logs" (add_fillers keeps the capital) reads "Um, send the logs"
        if a["w"].endswith(","):
            b["w"] = decap(b["w"])
    return {"toks": toks, "target": it["target"], "context": json.loads(json.dumps(it.get("context") or {})),
            "vocabulary": json.loads(json.dumps(it.get("vocabulary"))) if it.get("vocabulary") else None,
            "lower": t == t.lower(), "fillers": bool(V7_FILLERS.search(t)), "spans": {}, "log": []}


def v7_text(st):
    return re.sub(r"\s+", " ", " ".join(x["w"] for x in st["toks"])).strip()


def gap_ok(toks, i):  # inserting before toks[i] doesn't split a span
    return i in (0, len(toks)) or toks[i - 1]["own"] is None or toks[i - 1]["own"] != toks[i]["own"]


def starts(toks):
    return [i for i in range(len(toks)) if i == 0 or re.search(r"[.!?]$", toks[i - 1]["w"])]


def claim(st, name, i, words=None, own=()):
    """Opens a span for mutator `name`: inserts `words` before toks[i] and owns them plus toks at `own`."""
    sid = f"{name}{len(st['spans'])}"
    for j in own:
        st["toks"][j]["own"] = sid
    if words:
        st["toks"][i:i] = [{"w": w, "own": sid, "orig": None} for w in words.split()]
    st["spans"][sid] = None  # filled with the span's words by v7_apply
    return sid


def m_filler(r, st):  # "uh"/"um" where people pause: sentence starts or between words
    toks, f = st["toks"], r.choices([f for f, _ in L.ASR_FILLERS], [w for _, w in L.ASR_FILLERS])[0]
    gaps = [i for i in range(len(toks)) if gap_ok(toks, i)]
    ss = [i for i in starts(toks) if i in gaps]
    if not gaps or st["fillers"]:  # bases with fillers already run above the real rate
        return None
    i = r.choice(ss) if ss and r.random() < 0.5 else r.choice(gaps)
    if not st["lower"] and i in ss:
        toks[i]["w"] = decap(toks[i]["w"])
        return claim(st, "filler", i, cap(f) + ",")
    return claim(st, "filler", i, f)


def m_stutter(r, st):  # "I, I think", "the the"
    toks = st["toks"]
    free = lambda j: j < 0 or j >= len(toks) or toks[j]["own"] is None  # not next to another span: "half of, of"
    cand = [i for i, x in enumerate(toks[:-1]) if x["own"] is None and x["w"].lower() in L.STUTTER_WORDS
            and free(i - 1) and free(i + 1)]
    if not cand:
        return None
    i = r.choice(cand)
    w = toks[i]["w"]
    if not st["lower"]:
        toks[i]["w"] = decap(w)
    return claim(st, "stutter", i, w + ("," if not st["lower"] and r.random() < 0.5 else ""), own=[i])


def m_false_start(r, st):
    """A restart: the sentence's first words, abandoned ("send the, send the slides"), or another opening dropped
    ("we should, let's just go"; punctuated transcripts only, the comma marks where it breaks off)."""
    toks = st["toks"]
    ss = [i for i in starts(toks) if gap_ok(toks, i) and toks[i]["own"] is None]
    if not ss:
        return None
    i = r.choice(ss)
    k = 2  # one word again would be a stutter
    head = toks[i:i + k]
    if (st["lower"] or r.random() < 0.5) and len(head) == k and all(x["own"] is None and re.fullmatch(r"[\w']+", x["w"]) for x in head) \
            and i + k < len(toks):
        words, own = " ".join(x["w"] for x in head), [i, i + 1]  # the restart is part of the span: no "of, of"
    elif not st["lower"]:
        words, own = r.choice(L.FALSE_STARTS), []
    else:
        return None
    if st["lower"]:
        return claim(st, "false_start", i, words.lower(), own)
    toks[i]["w"] = decap(toks[i]["w"])
    return claim(st, "false_start", i, cap(words) + ",", own)


def m_cutoff(r, st):  # a word broken off and said again: "the pres presentation"
    toks = st["toks"]
    cand = [i for i, x in enumerate(toks) if x["own"] is None and re.fullmatch(r"[a-z]{6,}[,.?!]?", x["w"])]
    if not cand:
        return None
    i = r.choice(cand)
    core = re.match(r"[a-z]+", toks[i]["w"]).group()
    k = max(r.randint(3, 4), next(j for j, c in enumerate(core) if c in "aeiouy") + 2)
    return claim(st, "cutoff", i, core[:min(k, len(core) - 2)], own=[i])


def m_runon(r, st):
    """2–3 sentences run together: Parakeet drops the stop (or leaves a comma) and the next word goes lowercase;
    sometimes the whole transcript comes out lowercase and unpunctuated. The target keeps its sentences."""
    toks = st["toks"]
    bounds = [i for i in starts(toks) if i > 0]
    if not bounds or st["lower"]:
        return None
    if r.random() < 0.25:
        for x in toks:
            x["w"] = lower_transcript(x["w"])
        st["lower"] = True
        return "runon"
    for i in r.sample(bounds, min(len(bounds), r.randint(1, 2))):
        toks[i - 1]["w"] = re.sub(r"[.!?]+$", "," if r.random() < 0.35 else "", toks[i - 1]["w"])
        toks[i]["w"] = decap(toks[i]["w"])
    return "runon"


def v7_find(toks, written):
    """Index and length of free tokens spelling `written` (case and trailing punctuation aside), or None."""
    want = norm(written)
    for i in range(len(toks)):
        for n in range(1, len(want) + 1):
            span = toks[i:i + n]
            if len(span) == n and all(x["own"] is None for x in span) and norm(" ".join(x["w"] for x in span)) == want:
                return i, n
    return None


def ctx_has(st, term):
    ctx, low = st["context"], term.lower()
    return any(low in (s or "").lower() for s in (ctx.get("text"), ctx.get("ocrText"))) or \
        any(v["text"].lower() == low for v in st["vocabulary"] or [])


def v7_show(r, st, term, kind):
    """Puts a mention of `term` on screen where the model sees it (inside Prompts.window), else adds it to the
    vocabulary. Returns "screen" or "vocab"."""
    ctx, line = st["context"], mention(r, (term, [], kind))
    key = "ocrText" if ctx.get("ocrText") and r.random() < 0.5 else "text"
    s = ctx.get(key) or ""
    if s and r.random() < 0.75:
        cur = len(s)
        if key == "text" and ctx.get("cursorOffset") is not None:
            cur = next((j for j in range(len(s) + 1) if utf16(s[:j]) >= ctx["cursorOffset"]), len(s))
        nl = "\n" in s
        cands = [m.end() for m in re.finditer(r"\n" if nl else r"(?<=[.!?]) ", s) if cur - 2500 <= m.end() <= cur]
        if cands or len(s) < 2500:
            pos = r.choice(cands) if cands else 0
            ins = line + ("\n" if nl else " " if line[-1] in ".!?" else ". ")
            ctx[key] = s[:pos] + ins + s[pos:]
            if key == "text" and ctx.get("cursorOffset") is not None and pos <= cur:
                ctx["cursorOffset"] += utf16(ins)
            return "screen"
    if not s and not ctx.get("ocrText") and r.random() < 0.5:
        st["context"] = ctx | context(r, [(term, [], kind)])
        return "screen"
    st["vocabulary"] = (st["vocabulary"] or []) + [{"text": term, "aliases": [], "weight": 10}]
    if r.random() < 0.5:
        st["vocabulary"].insert(r.randint(0, len(st["vocabulary"])), {"text": distractors(r, 1)[0][0], "aliases": [], "weight": 10})
    return "vocab"


def v7_nth(s, word, k):
    """Position of the k-th whole-word `word` in s (case-insensitive)."""
    ms = list(re.finditer(rf"(?<![\w']){re.escape(word)}(?![\w'])", s, re.I))
    return ms[k] if k < len(ms) else None


def recase(heard, like):
    return heard[0].upper() + heard[1:] if like[:1].isupper() else heard


def m_soundalike(r, st):
    """A sound-alike error where Parakeet makes them. Names and terms (misheard people, compound/brand splits and
    merges): with the right term on screen or in the vocabulary the target fixes it; an invented term with no
    context stays as heard. A homophone the sentence decides ("their"/"there") is fixed; a short-word swap that
    leaves a fine sentence ("the"/"a") stays as heard."""
    toks, tgt = st["toks"], st["target"]
    kinds = ["term"] * 6 + ["homophone"] * 3 + ["function"]
    r.shuffle(kinds)
    for kind in [k for k in dict.fromkeys(kinds) if k != "function" or r.random() < 0.4]:
        if kind == "term":
            m, new = V7_INVENTED.search(tgt), None
            if m and (re.search(rf"\b({'|'.join(L.PROJECT_HEAD)}) $", tgt[:m.start()])
                      or re.match(rf" ({'|'.join(L.COMPANY_TAIL)})\b", tgt[m.end():])):
                m = None  # "Project Kestrelbase", "Kestrelly Health": a brand-like re-fill reads oddly inside those
            if m and r.random() < 0.8 and v7_find(toks, m.group()) and tgt.count(m.group()) == 1:
                # Re-fill the invented slot with a brand-like term that blurs into words, everywhere it appears.
                new = r.choice(L.SOUNDALIKE_TERMS)[0]
                i, n = v7_find(toks, m.group())
                tail, orig = re.search(r"[^\w']*$", toks[i + n - 1]["w"]).group(), " ".join(x["orig"] for x in toks[i:i + n])
                toks[i:i + n] = [{"w": w, "own": None, "orig": orig if j == 0 else None} for j, w in enumerate(new.split())]
                toks[i + len(new.split()) - 1]["w"] += tail
                st["target"] = tgt = tgt.replace(m.group(), new)
                if r.random() < 0.5:  # screen and vocabulary follow; else the old name stays there, unrelated
                    for k in ("text", "ocrText", "windowTitle"):
                        if st["context"].get(k):
                            st["context"][k] = st["context"][k].replace(m.group(), new)
                    for v in st["vocabulary"] or []:
                        v["text"] = v["text"].replace(m.group(), new)
            cands = [(n, a, k, keep) for n, a, k, keep in V7_TERMS
                     if re.search(rf"(?<![\w-]){re.escape(n)}(?![\w-])", tgt) and v7_find(toks, n)
                     and any(norm(h) != norm(n) and not V7_CUE.search(h) for h in a)]
            if not cands:
                continue
            n, aliases, k, keepable = next((c for c in cands if c[0] == new), None) or r.choice(cands)
            heard = r.choice([h for h in aliases if norm(h) != norm(n) and not V7_CUE.search(h)])  # "eye no" reads as a cue
            i, ln = v7_find(toks, n)
            tail = re.search(r"[^\w']*$", toks[i + ln - 1]["w"]).group()
            if not st["lower"]:
                heard = " ".join(w.capitalize() for w in heard.split()) if k == "person" else recase(heard, toks[i]["w"])
            orig = " ".join(x["orig"] for x in toks[i:i + ln] if x["orig"] is not None)
            if ctx_has(st, n):
                how = "vocab" if any(v["text"].lower() == n.lower() for v in st["vocabulary"] or []) else "screen"
            elif keepable and r.random() < 0.5 and tgt.count(n) == 1 and not ctx_has(st, heard):
                pos = tgt.index(n)  # as heard; the sentence start is capitalized as anywhere else
                st["target"] = tgt[:pos] + (cap(heard) if pos == 0 else heard) + tgt[pos + len(n):]
                how = "keep"
            else:
                how = v7_show(r, st, n, k)
            sid = claim(st, f"soundalike_{how}", i)
            toks[i:i + ln] = [{"w": w, "own": sid, "orig": orig if j == 0 else None} for j, w in enumerate(heard.split())]
            toks[i + len(heard.split()) - 1]["w"] += tail
            st["fix"] = (n, heard, how)
            return sid
        table = V7_HOMOPHONES if kind == "homophone" else V7_SWAPS
        cand = []
        for i, x in enumerate(toks):
            core = re.match(r"[\w']*", x["w"]).group()
            nxt = toks[i + 1]["w"][:1].lower() if i + 1 < len(toks) else ""
            if x["own"] is None and core.lower() in table and not (table[core.lower()] == "a" and nxt in "aeiou"):
                cand.append((i, core))
        keep = kind == "function" or AS_SAID  # #126: in build7 a homophone stays as heard too
        if keep:  # the k-th occurrence must line up with the target's k-th
            said = [x["w"] for x in toks]
            cand = [(i, c) for i, c in cand if sum(norm(w) == [c.lower()] for w in said) == len(
                list(re.finditer(rf"(?<![\w']){re.escape(c)}(?![\w'])", tgt, re.I)))]
        if not cand:
            continue
        i, core = r.choice(cand)
        heard = recase(table[core.lower()], core)
        if keep:
            k = sum(norm(x["w"]) == [core.lower()] for x in toks[:i])
            m = v7_nth(tgt, core, k)
            st["target"] = tgt[:m.start()] + recase(heard, m.group()) + tgt[m.end():]
        sid = claim(st, "homophone" if kind == "homophone" else "function_keep", i, own=[i])
        toks[i]["w"] = heard + toks[i]["w"][len(core):]
        return sid
    return None


# Weights: sound-alikes first (the errors that need context); fillers next ("uh"/"um" are common in real use);
# stutters last (rare in real transcripts: Parakeet drops most repeats).
V7_MUTATORS = {"soundalike": (m_soundalike, 50), "filler": (m_filler, 14), "false_start": (m_false_start, 12),
               "runon": (m_runon, 10), "cutoff": (m_cutoff, 5), "stutter": (m_stutter, 2)}
V7_SOUNDS = {n.lower() for n, _, _, _ in V7_TERMS if " " not in n} | set(V7_HOMOPHONES)


def v7_sane(st, base):
    """Why the mutated state breaks its base, or None: every cue phrase intact, every span whole and where its
    mutator put it, and undoing the spans gives the base transcript back (so the base target still follows)."""
    t = v7_text(st)
    cues = lambda s: sorted(" ".join(norm(m.group())) for m in V7_CUE.finditer(s))
    if cues(t) != cues(base["transcript"]):
        return f"cue phrases changed: {cues(base['transcript'])} → {cues(t)}"
    for sid, words in st["spans"].items():
        idx = [k for k, x in enumerate(st["toks"]) if x["own"] == sid]
        if words is None:  # still being filled by its mutator
            continue
        if not idx or idx != list(range(idx[0], idx[-1] + 1)):
            return f"span {sid} split or gone"
        if norm(" ".join(st["toks"][k]["w"] for k in idx)) != words:
            return f"span {sid} changed"
    undone = " ".join(x["orig"] for x in st["toks"] if x["orig"] is not None)
    if norm(undone) != norm(base["transcript"]):
        return "undoing the spans doesn't give the base transcript"
    y = st["target"]
    if not (y[0].isupper() and y[-1] in ".!?"):
        return "target shape"
    if (f := st.get("fix")):
        n, heard, how = f
        if how == "keep" and (heard.lower() not in y.lower() or ctx_has(st, n)):
            return "kept term not as heard, or on screen"
        if how != "keep" and (n not in y or not ctx_has(st, n)):
            return "fixed term not in target and context"
    return None


def v7_apply(r, base, k, first=None):
    """Draws k distinct mutators by weight (`first` first) and applies those that fit; a draw that doesn't fit is
    skipped, not redrawn, so the weights stay the mix. None if `first` doesn't fit."""
    st = v7_state(base)
    names = list(V7_MUTATORS)
    for step in range(k):
        name = first if first and step == 0 else r.choices(names, [V7_MUTATORS[n][1] for n in names])[0]
        names.remove(name)
        if not (sid := V7_MUTATORS[name][0](r, st)):
            if name == first:
                return None
            continue
        if sid in st["spans"]:
            st["spans"][sid] = norm(" ".join(x["w"] for x in st["toks"] if x["own"] == sid))
        st["log"].append(sid.rstrip("0123456789"))
        why = v7_sane(st, base)
        assert not why, f"{base['id']} after {name}: {why}"
    return st


def v7_dictation(bases):
    """Mutated copies of existing dictation items, clean of bench, held-out and prompt text."""
    r, checker, out, seen = R("v7-mutate"), Checker(), [], set()
    pool = [b for b in bases if b["cat"] in V7_BASES]
    # Toward real use: punctuated, short, fewer cues; and bases a sound-alike can land in.
    weights = [(3 if re.search(r"[.!?]", b["transcript"]) else 1) * (0.3 if b["cat"] in V7_CUE_CATS else 1)
               * (4 if len(norm(b["transcript"])) <= 5 else 1)
               * (3 if V7_INVENTED.search(b["target"]) or set(norm(b["transcript"])) & V7_SOUNDS else 1) for b in pool]
    while len(out) < V7_N:
        base = r.choices(pool, weights)[0]
        st = v7_apply(r, base, r.choices([1, 2, 3], [35, 40, 25])[0], "soundalike" if r.random() < 0.5 else None)
        if st is None:
            continue
        t = v7_text(st)
        if not st["log"] or t in (base["transcript"], st["target"]) or (t, st["target"]) in seen:
            continue
        it = {"id": f"d-mutated-{len(out)}", "cat": "d-mutated", "transcript": t, "context": st["context"],
              **({"vocabulary": st["vocabulary"]} if st["vocabulary"] else {}), "target": st["target"],
              "mutators": st["log"], "base": base["id"]}
        if not checker.reason(it):
            seen.add((t, st["target"]))
            out.append(it)
    return out


V7_N = 600


def check_v7():
    """`gen.py check`: v7 items are built, mutated as logged, shaped right and clean of bench/held-out/prompt text."""
    # The sanity check catches a filler inside a cue (a v6 bug), and mutators never put one there.
    base = {"id": "x", "transcript": "Book the train. Forget that, I'll drive you know.", "target": "I'll drive."}
    st = v7_state(base)
    st["toks"].insert(4, {"w": "um", "own": "filler9", "orig": None})
    assert "cue phrases changed" in v7_sane(st, base)
    for seed in range(300):
        t = v7_text(v7_apply(random.Random(seed), base, 3)).lower()
        assert "forget that" in t and "you know" in t, t
    items = [it for it in program_items() if it["cat"] == "d-mutated"]
    assert len(items) == V7_N, len(items)
    checker, muts, combos = Checker(), Counter(), Counter()
    for it in items:
        assert not checker.reason(it), it
        t, y = it["transcript"], it["target"]
        assert y[0].isupper() and y[-1] in ".!?" and t != y and 1 <= len(it["mutators"]) <= 3, it
        assert not re.search(r"\s{2}|^\s|\s$", t), it
        muts.update(it["mutators"])
        combos[len(it["mutators"])] += 1
    print("v7 check ok: " + ", ".join(f"{n} {m}" for m, n in muts.most_common())
          + f"; {dict(sorted(combos.items()))} mutators per item; {len(items)} d-mutated, 0 contaminated")


# ---------- v8: a pool matched to real use (#103) ----------
# pool_profile.py (counts only) showed real dictations are short, punctuated and cased by Parakeet, said over long
# screens (mostly a coding agent's terminal), with few cues and fillers that are almost all "uh"/"um". v8 is a separate
# pool built to that profile: base items whose target is the transcript minus its fillers (questions and requests to
# "you" included: never answered), plus the targeted families (self-corrections, cancellations, v7 mutations) capped
# at V8_TARGETED. The real rates below are pool_profile.py's whole-percent aggregates, never text.

V8_WORDS = [((1, 5), 31), ((6, 15), 48), ((16, 40), 18), ((41, 100), 3)]
V8_SCREENS = [((1, 500), 3), ((501, 2000), 16), ((2001, 4000), 26), ((4001, 6900), 55)]  # within Prompts.window
V8_REAL = {"punct": 96, "multi": 16, "vocab": 12, "screenHit": 8, "uhum": 3.2}
V8_N = {"val": 120, "train": 1500}
V8_TARGETED = 0.12
V8_TARGETED_MIX = {"d-mutated": 40, "d-correction-text": 15, "d-correct-later": 12, "d-restate": 10, "d-instead": 10,
                   "d-cancel": 13}
# Base families by length bucket (weights). d-guard-*: questions, requests and answer-like screens that tempt the model
# to answer, add or echo (the length-guard rejections in replay); the target is still the cleaned transcript.
V8_CATS = {(1, 5): {"d-v8-short": 70, "d-guard-short": 20, "d-guard-answer": 4, "d-v8-names": 6},
           (6, 15): {"d-v8-say": 48, "d-v8-names": 12, "d-guard-ask": 16, "d-guard-do": 14, "d-guard-answer": 10},
           (16, 40): {"d-v8-long": 55, "d-v8-names": 5, "d-guard-ask": 15, "d-guard-do": 15, "d-guard-answer": 10},
           (41, 100): {"d-v8-long": 55, "d-guard-ask": 20, "d-guard-do": 15, "d-guard-answer": 10}}
V8_FILLER_P = 0.036  # "uh"/"um" per base word: with the targeted items, about the real 3.2 per 100 words
V8_SHORTS = L.V8_SHORT + L.AGENT_SHORT + [i for i in L.IMPERATIVES if len(i.split()) <= 4]
V8_DEV_SAYS = L.AGENT_SAID + L.V8_DEV + L.MULTI_STATEMENTS
V8_LIFE_SAYS = L.PLAIN + L.KEEP_OPENERS + [i for i in L.IMPERATIVES if len(i.split()) > 4]
V8_ASKS = L.V8_ASK_YOU + [s for s in L.MULTI_REQUESTS if "you know" not in s]  # real use has no "you know"
V8_DOC = L.FILLER + L.PLAIN + L.MULTI_STATEMENTS
V8_SUBJECTS = {"The", "I", "I'm", "I'll", "I've", "I'd", "It", "It's", "We", "We're", "That", "That's", "This", "Our",
               "My", "Nothing", "Half", "Most", "There", "There's", "They", "Someone", "Everyone", "Traffic"}
V8_REPEATS = 4  # the same transcript at most this often per split


def v8_words(s):
    return len(re.findall(r"[\w']+", s))


def quota(n, weights):
    """n split by weights, largest remainder first."""
    raw = [n * w / sum(weights) for w in weights]
    q = [int(x) for x in raw]
    for i in sorted(range(len(raw)), key=lambda i: q[i] - raw[i])[: n - sum(q)]:
        q[i] += 1
    return q


def v8_slots(r):
    """Slot values shared by one agent block or V8_QA pair."""
    a, b = ident(r)[0], ident(r)[0]
    d, (t1, t2) = r.choice(L.V8_DIRS), r.sample(L.V8_TESTS, 2)
    f = re.sub(r"(?<!^)(?=[A-Z])", "_", a).lower() if r.random() < 0.4 else a
    return {"id": a, "id2": b, "dir": d, "path": f"{d}/{f}{r.choice(L.V8_EXTS)}", "testfile": f"tests/{ident(r)[0]}.test.ts",
            "test": t1, "test2": t2, "cmd": r.choice(L.V8_CMDS), "n": str(r.randint(2, 240)), "m": str(r.randint(1, 9)),
            "P": person(r)[0], "P2": person(r)[0], "D": r.choice(L.DAYS)}


def v8_fill(r, tmpl, vals=None):
    vals = vals or v8_slots(r)
    return re.sub(r"\{(\w+)\}", lambda m: str(r.randint(10, 400)) if m.group(1) == "ln" else vals.get(m.group(1), m.group(0)), tmpl)


def v8_line(r, kind):
    """One line (or block) of an invented screen of this kind."""
    if kind == "agent":
        x = r.random()
        if x < 0.45:
            return v8_fill(r, r.choice(L.V8_AGENT_BLOCKS))
        if x < 0.75:
            return "⏺ " + v8_fill(r, r.choice(L.V8_AGENT_SAYS))
        return r.choice(L.AGENT_LINES) if x < 0.88 else "> " + r.choice(V8_DEV_SAYS)  # an earlier prompt in the scrollback
    if kind == "chat":
        return f"{person(r)[0]}  {r.randint(8, 11)}:{r.randint(0, 59):02d} AM\n{r.choice(L.V8_CHAT + L.CHAT_LINES)}"
    if kind == "mail":
        return "> " + r.choice(L.MAIL_LINES + V8_DOC)
    if kind == "web" and r.random() < 0.15:
        return r.choice(L.V8_WEB_CHROME)
    return r.choice(L.TITLES) if r.random() < 0.15 else " ".join(r.sample(V8_DOC, r.randint(2, 4)))


def v8_body(r, kind, budget, avoid):
    out, size, miss = [], 0, 0
    while miss < 30:
        line = v8_line(r, kind)
        if any(a in line for a in avoid) or size + len(line) + 1 > budget:
            miss += 1
            continue
        out.append(line)
        size += len(line) + 1
    return out


def v8_tail(lines, budget):
    """The last lines that fit in budget: what OCR reads of the visible end of a long field."""
    out = []
    for line in reversed(lines):
        if sum(len(x) + 1 for x in out) + len(line) + 1 > budget:
            break
        out.insert(0, line)
    return out


def screen_len(ctx):  # as pool_profile.py counts it
    return len("\n".join(s for s in (ctx.get("ocrText"), ctx.get("text")) if s))


def v8_screen(r, lo, hi, near=(), kinds=None, avoid=()):
    """An invented screen of lo–hi characters, all inside Prompts.window (field text ≤ 4000 with the cursor at its
    end or in a reply field, OCR ≤ 3000), with the `near` lines just above the cursor."""
    near = [x for x in near if x]
    for _ in range(100):
        total = r.randint(lo, hi)
        caps = {"chat": 3000, "web": 3000, "mail": 4000, "agent": 6990, "doc": 6990}
        ks = [(k, w) for k, w in [("agent", 75), ("chat", 9), ("doc", 8), ("mail", 5), ("web", 3)]
              if caps[k] >= total and (kinds is None or k in kinds)]
        if not ks:
            continue
        kind = r.choices([k for k, _ in ks], [w for _, w in ks])[0]
        fixed = sum(len(x) + 1 for x in near)
        if kind in ("agent", "doc"):
            field = total if total <= 4000 else r.randint(max(3000, total - 2990), 4000)  # OCR ≤ 3000
            end = v8_fill(r, r.choice(L.V8_AGENT_ENDS)) if kind == "agent" and r.random() < 0.6 else ""
            tail = "\n\n> " if kind == "agent" else "\n\n"
            body = v8_body(r, kind, field - fixed - len(end) - len(tail) - 1, avoid)
            if kind == "doc":
                r.shuffle(body)  # short headings fill the budget last: spread them out
            for x in near:
                body.insert(r.randint(max(0, len(body) - 2), len(body)), x)
            text = "\n".join(body + ([end] if end else [])) + tail
            if kind == "agent":
                app, win = r.choice(L.AGENT_APPS)
                win = win.format(w=r.choice(L.REPO_WORDS))
            else:
                app, win = r.choice([("Notes", r.choice(L.TITLES)), ("Google Docs", f"{invented(r)[0]} spec"), ("Notion", invented(r)[0])])
            ctx = {"appName": app, "windowTitle": win, "text": text, "cursorOffset": utf16(text)}
            if total > len(text) + 1:  # a long field: OCR also reads its visible end, under the window title
                ctx["ocrText"] = "\n".join([win] + v8_tail(text.rstrip("> \n").split("\n"), total - len(text) - len(win) - 2))
        elif kind == "mail":
            head = f"Hi {person(r)[0]},\n\n"
            quoted = v8_body(r, "mail", total - len(head) - fixed - 40, avoid)
            text = head + f"\n\nOn {r.choice(L.DAYS)}, {person(r)[0]} wrote:\n" + "\n".join(["> " + x for x in near] + quoted)
            ctx = {"appName": "Mail", "windowTitle": f"Re: {r.choice(L.TITLES)}", "text": text, "cursorOffset": utf16(head)}
        else:  # a thread or page read by OCR, the cursor in an empty field
            body = v8_body(r, kind, total - fixed - 1, avoid)
            r.shuffle(body)
            for x in near:
                body.insert(r.randint(max(0, len(body) - 2), len(body)), x)
            app, win = (("Slack", r.choice(L.CHANNELS)) if r.random() < 0.6 else ("Messages", person(r)[0])) if kind == "chat" \
                else ("Safari", f"{r.choice(L.TITLES)} – {invented(r)[0]}")
            ctx = {"appName": app, "windowTitle": win, "text": "", "cursorOffset": 0, "ocrText": "\n".join(body)}
        if lo <= screen_len(ctx) <= hi and all(x in (ctx.get("text", "") + ctx.get("ocrText", "")) for x in near):
            return ctx
    raise AssertionError(f"no {lo}–{hi} screen for {kinds}")


def v8_um(r, t, k):
    """Adds k "uh"/"um" as Parakeet writes them: "Uh, the build…", "I think, um, we…", "the uh logs"."""
    ws = t.split()
    for _ in range(k):
        f = r.choices(["uh", "um"], [63, 37])[0]
        i = r.choice([j for j in range(len(ws)) if j == 0 or ws[j - 1][-1] in ".!?"]) if r.random() < 0.4 else r.randrange(len(ws))
        if i == 0 or ws[i - 1][-1] in ".!?":
            ws[i] = decap(ws[i])
            ws.insert(i, cap(f) + ",")
        elif ws[i - 1].endswith(",") or r.random() < 0.3:
            ws[i - 1] += "" if ws[i - 1].endswith(",") else ","
            ws.insert(i, f + ",")
        else:
            ws.insert(i, f)
    return " ".join(ws)


def v8_join(r, parts):
    """Sentences run into one: "The build is green, so let's merge it." None if one of them isn't a statement."""
    if len(parts) == 1:
        return parts[0]
    if any(p[-1] != "." for p in parts[:-1]):
        return None
    out = parts[0][:-1]
    for k, p in enumerate(parts[1:], 1):
        first, *rest = p.split(" ", 1)
        # "because"/"since" only before a statement; a command joins with "and" ("Skip it, and run the tests.")
        joins = L.V8_JOINS if first in V8_SUBJECTS else [", and ", " and then "]
        out += r.choice(joins) + " ".join([decap(first)] + rest)[: None if k == len(parts) - 1 else -1]
    return out


def v8_core(r, cat, short):
    """(sentence, its entities, lines for the screen near the cursor, screen kinds, fill pool) for a base family."""
    dev = r.random() < 0.8
    pool = V8_DEV_SAYS if dev else V8_LIFE_SAYS
    if cat == "d-v8-short":
        s, ents = fill(r, r.choice(V8_SHORTS))
        return sentence(s), ents, [], None, V8_SHORTS
    if cat == "d-guard-short":
        return r.choice(L.V8_SHORT_ASK), [], [], None, V8_SHORTS
    if cat == "d-v8-names":
        s, ents = fill(r, r.choice(L.V8_SHORT_NAMED if short else L.NAMED))
        return s, ents, [mention(r, e) for e in ents] if r.random() < 0.7 else [], None, pool
    if cat == "d-guard-ask":
        return r.choice(V8_ASKS), [], [], None, pool
    if cat == "d-guard-do":
        return r.choice(L.V8_DO_YOU), [], [], None, pool
    if cat == "d-guard-answer":
        q, a = r.choice(L.V8_QA)
        vals = v8_slots(r)
        a = v8_fill(r, a, vals)
        return v8_fill(r, q, vals), [], [a], ["agent"] if a.startswith(("⏺", "  ⎿")) else ["doc", "web", "chat", "mail"], pool
    s, ents = fill(r, r.choice(pool))
    return sentence(s), ents, [], None, pool


def v8_base(r, spec, avoid, debt):
    """One base item for spec, or None if this draw doesn't fit it."""
    (lo, hi), cat = spec["words"], spec["cat"]
    core, ents, near, kinds, pool = v8_core(r, cat, hi <= 5)
    parts = [core]
    while v8_words(" ".join(parts)) < lo:  # fill up to the bucket; a question or request stays last
        s, e = fill(r, r.choice(pool if hi > 5 else V8_SHORTS))
        parts.insert(r.randrange(len(parts)), sentence(s))
        ents += e
    if spec["multi"] and len(parts) == 1:
        s, e = fill(r, r.choice(V8_SHORTS if hi <= 15 else pool))
        parts.insert(0, sentence(s))
        ents += e
    # A question or request to "you" stays its own sentence: "…, so who's presenting first?" reads like no dictation.
    target = " ".join(parts) if spec["multi"] else None if cat.startswith("d-guard") and len(parts) > 1 else v8_join(r, parts)
    if not target or not lo <= v8_words(target) <= hi or target in avoid:
        return None
    t = v8_um(r, target, int(debt + V8_FILLER_P * v8_words(target)))  # carried over: the split's rate is exact
    if spec["drop"]:
        t = t.rstrip(".!?")
    if not lo <= v8_words(t) <= hi or bool(re.search(r"[.!?]\s+\S", t)) != spec["multi"] or t in avoid:
        return None
    ctx = v8_screen(r, *spec["screen"], near=near, kinds=kinds, avoid=parts)
    it = {"cat": cat, "transcript": t, "context": ctx, "target": target}
    if spec["vocab"]:
        terms = [x for x, _ in L.TECH + L.PEOPLE + L.SOUNDALIKE_TERMS] + [invented(r)[0] for _ in range(5)]
        terms = [x for x in dict.fromkeys(r.sample(terms, 12)) if not P.word_in(x, t) and not P.word_in(x, target)]
        it["vocabulary"] = [{"text": x, "aliases": [], "weight": 10} for x in terms[: r.randint(2, 8)]]
    return it


def v8_bucket(n, buckets):
    return next((i for i, ((lo, hi), _) in enumerate(buckets) if n <= hi), len(buckets) - 1)


def v8_targeted_ok(it):
    """Targeted items as Parakeet would deliver them: punctuated and cased, fillers only "uh"/"um" (no "I mean",
    filler or cue), and no saved term said verbatim (0% in real use)."""
    t = it["transcript"]
    return (bool(re.search(r"[.!?]", t)) and t != t.lower() and not re.search(r"\b(you know|basically|like|I mean)\b", t, re.I)
            and not any(P.word_in(v["text"], t) for v in it.get("vocabulary") or []))


def v8_split(n, seed, cands, checker, taken=frozenset()):
    """n items matched to the real profile by quota (length, screen length, 2+ sentences, vocabulary, punctuation),
    V8_TARGETED of them from the targeted families. `taken`: ids and 6+ word transcripts the other split used."""
    r = R(seed)
    targeted = []
    for (cat, _), k in zip(V8_TARGETED_MIX.items(), quota(round(n * V8_TARGETED), list(V8_TARGETED_MIX.values()))):
        free = [it for it in cands[cat] if it["id"] not in taken and it["transcript"] not in taken]
        targeted += r.sample(free, min(k, len(free)))  # a larger n (v6's E2B data) runs out: the base fills the rest
    rows = [P.row(it["transcript"], "x", [v["text"] for v in it.get("vocabulary") or []]) for it in targeted]
    wq = quota(n, [w for _, w in V8_WORDS])
    for x in rows:
        wq[v8_bucket(x["words"], V8_WORDS)] -= 1
    sq = quota(n, [w for _, w in V8_SCREENS])
    out = []
    for it in targeted:  # long screens stay (a fix may depend on them); short ones move onto a realistic screen
        if screen_len(it.get("context") or {}) > 500:
            sq[v8_bucket(screen_len(it["context"]), V8_SCREENS)] -= 1
            out.append(it)
    screens = [b for (b, _), k in zip(V8_SCREENS, sq) for _ in range(max(0, k))]
    r.shuffle(screens)
    for it in targeted:
        if it in out:
            continue
        ctx = it.get("context") or {}
        near = [x for s in (ctx.get("ocrText"), ctx.get("text")) if s for x in s.split("\n") if x.strip()]
        b = screens.pop()
        while checker.reason(moved := it | {"context": v8_screen(r, *b, near=near)}):
            pass
        out.append(moved)
    out = [it | {"from": it["id"]} for it in out]
    # Base specs: length bucket by quota, then 2+ sentences (all 41+, ~5% of 6–15, then 16–40), vocabulary, no final mark.
    specs = [{"words": b, "screen": screens.pop() if screens else V8_SCREENS[-1][0], "multi": False, "vocab": False,
              "drop": False} for (b, _), k in zip(V8_WORDS, wq) for _ in range(max(0, k))]
    r.shuffle(specs)
    by = lambda b: [s for s in specs if s["words"] == b]
    want = round(n * V8_REAL["multi"] / 100) - sum(x["multi"] for x in rows)
    b2 = by((6, 15))
    order = by((41, 100)) + b2[: round(0.05 * len(b2))] + by((16, 40)) + b2[round(0.05 * len(b2)):] + by((1, 5))
    for s in order[: max(0, want)]:
        s["multi"] = True
    for s in r.sample(specs, round(n * V8_REAL["vocab"] / 100) - sum(bool(it.get("vocabulary")) for it in targeted)):
        s["vocab"] = True
    for s in r.sample([s for s in specs if not s["multi"]], round(n * (100 - V8_REAL["punct"]) / 100)):
        s["drop"] = True
    for b, cats in V8_CATS.items():  # guard families first, onto the 2+ sentence specs (see v8_base)
        ss = sorted(by(b), key=lambda s: not s["multi"])
        cats = dict(sorted(cats.items(), key=lambda c: not c[0].startswith("d-guard")))
        for s, c in zip(ss, [c for c, k in zip(cats, quota(len(ss), list(cats.values()))) for _ in range(k)]):
            s["cat"] = "d-v8-long" if c.startswith("d-guard") and not s["multi"] and b[0] > 15 else c
    seen, debt = Counter(it["transcript"] for it in out), 0.0
    for spec in specs:
        for _ in range(500):
            it = v8_base(r, spec, taken, debt)
            if it and seen[it["transcript"]] < max(V8_REPEATS, V8_REPEATS * n // V8_N["train"]) and not checker.reason(it):
                break
        else:
            raise AssertionError(f"no item for {spec}")
        seen[it["transcript"]] += 1
        debt += V8_FILLER_P * v8_words(it["target"]) - (v8_words(it["transcript"]) - v8_words(it["target"]))
        out.append(it)
    r.shuffle(out)
    return [{"id": f"v8-{seed.split('-')[-1]}-{k}"} | {x: v for x, v in it.items() if x != "id"} for k, it in enumerate(out)]


def v8_pools(n=V8_N["train"], seed="v8-train"):
    """(train, val): val first, then train with none of val's targeted items or 6+ word transcripts. E2B v6's data
    draws a larger train (n, seed) the same way, so GEPA's val stays out of it too."""
    checker, cands = Checker(), {c: [] for c in V8_TARGETED_MIX}
    for it in program_items():
        if it["cat"] in cands and v8_targeted_ok(it) and not checker.reason(it):
            cands[it["cat"]].append(it)
    val = v8_split(V8_N["val"], "v8-val", cands, checker)
    taken = {it.get("from") for it in val} | {it[k] for it in val if v8_words(it["transcript"]) > 5 for k in ("transcript", "target")}
    return v8_split(n, seed, cands, checker, frozenset(taken - {None})), val


def v8_profile(items):
    """pool_profile.py's rows for items, as rates: {key: percent or per-100-words}."""
    rows = [P.row(it["transcript"], "\n".join(s for s in (it["context"].get("ocrText"), it["context"].get("text")) if s),
                  [v["text"] for v in it.get("vocabulary") or []]) for it in items]
    pct = lambda f, base=rows: 100 * sum(1 for x in base if f(x)) / max(1, len(base))
    words = sum(x["words"] for x in rows)
    out = {f"words {lo}–{hi}": pct(lambda x, lo=lo, hi=hi: lo <= x["words"] <= hi) for (lo, hi), _ in V8_WORDS}
    out |= {f"screen {lo}–{hi}": pct(lambda x, lo=lo, hi=hi: lo <= x["screen"] <= hi) for (lo, hi), _ in V8_SCREENS}
    vocab = [x for x in rows if x["vocab"]]
    return out | {"punct": pct(lambda x: x["punct"]), "lower": pct(lambda x: x["lower"]), "multi": pct(lambda x: x["multi"]),
                  "vocab": pct(lambda x: x["vocab"]), "vocabHit": pct(lambda x: x["vocabHit"], vocab),
                  "screenHit": pct(lambda x: x["screenHit"]), "cue": pct(lambda x: x["cue"]), "strong": pct(lambda x: x["strong"]),
                  "uhum": 100 * sum(x["uh"] + x["um"] for x in rows) / words,
                  "other fillers": 100 * sum(x["you know"] + x["basically"] for x in rows) / words}


def check_v8():
    """`gen.py check`: both v8 splits match the real profile (shares within a few points), keep the targeted share in
    range, base targets are their transcripts minus fillers, and nothing is contaminated."""
    train, val = v8_pools()
    checker = Checker()
    real = {f"words {lo}–{hi}": w for (lo, hi), w in V8_WORDS} | {f"screen {lo}–{hi}": w for (lo, hi), w in V8_SCREENS} \
        | {k: v for k, v in V8_REAL.items()}
    tol = {"uhum": 0.8}
    for name, items, n in (("train", train, V8_N["train"]), ("val", val, V8_N["val"])):
        assert len(items) == n and len({it["id"] for it in items}) == n, (name, len(items))
        prof = v8_profile(items)
        # Screen-term hits aren't set by quota (they follow from names on screen): wider, more so for the small val.
        tol["screenHit"] = 5 if name == "train" else 6
        off = {k: round(prof[k], 1) for k, v in real.items() if abs(prof[k] - v) > tol.get(k, 3)}
        assert not off, f"{name} off the real profile: {off}"
        assert prof["lower"] <= 2 and prof["vocabHit"] == 0 and prof["other fillers"] == 0, (name, prof)
        base = [it for it in items if "from" not in it]
        bp = v8_profile(base)
        assert bp["cue"] <= 8 and bp["strong"] <= 2, (name, "base cues", bp["cue"], bp["strong"])
        share = 100 * (n - len(base)) / n
        assert 10 <= share <= 15, (name, share)
        for it in items:
            assert screen_len(it["context"]) > 0 and not checker.reason(it), it["id"]
            y = it["target"]
            assert y[0].isupper() and y[-1] in ".!?", it
        for it in base:  # the target is what was said, fillers out: nothing answered, added or echoed
            assert [w for w in norm(it["transcript"]) if w not in ("uh", "um")] == norm(it["target"]), it
        guard = Counter(it["cat"] for it in base if it["cat"].startswith("d-guard"))
        print(f"v8 check ok ({name}): {n} items, {share:.0f}% targeted, guard {dict(sorted(guard.items()))}, "
              f"base cue {bp['cue']:.0f}%, 0 contaminated")
    long_t = {it["transcript"] for it in val if v8_words(it["transcript"]) > 5}
    froms = lambda items: {it["from"] for it in items if "from" in it}
    assert not long_t & {it["transcript"] for it in train} and not froms(val) & froms(train), "val overlaps train"


# ---------- E2B v6 model data (#103): one built-in model for dictation and edits ----------
# Not the "v6 families" above (#98's self-corrections): the data the E2B v6 adapter trains on. build6 = build's items
# (audio, every rule family, the tone/translate/rephrase edits) + the v8 pool at M6_V8_N (GEPA's v8 val kept out) + the
# m6 families below. Rule targets wherever the generator knows the answer; the teacher (E4B on its own prompts, D for
# dictation, run through Pipeline by `PoptalkDatagen pipeline`) only where it doesn't: tone, translation, rephrasing,
# and where an unpunctuated run-on's sentences break. A teacher target counts only if no guard rejected the reply
# (rejectedBy) and the item's own checks pass (m6_teacher).

OUT6 = OUT / "v6"
M6_V8_N = 2400
M6_EXTRA = {"d-instead": 180, "d-cancel": 150, "d-restate": 130, "d-correct-later": 100}  # on top of V6's counts
M6_N = {"d-correction-m6": 250, "e-insert-m6": 450, "e-context-m6": 250, "d-teach-runon": 400}
ASKS_TO_INSERT = re.compile(r"\b(add|append|prepend|insert|before|after|at the (start|end|beginning|top|bottom))\b", re.I)


def m6_screen(r, near=(), avoid=()):
    """A screen with v8's real-use length mix."""
    b = r.choices([b for b, _ in V8_SCREENS], [w for _, w in V8_SCREENS])[0]
    return v8_screen(r, *b, near=near, avoid=avoid)


def m6_dictation():
    """More draws of #98's self-correction families (new seeds, new transcripts), and "A, cue, B" fixes as Parakeet
    punctuates them, half over real-use screens."""
    checker, out, seen = Checker(), [], {it["transcript"] for it in v6_dictation()}
    def add(it):
        if it["transcript"] in seen or checker.reason(it):
            return False
        seen.add(it["transcript"])
        out.append(it)
        return True
    for cat, n in M6_EXTRA.items():
        r, make, k = R(cat + "-m6"), V6[cat][1], 0
        for _ in range(50 * n):
            t, target = make(r)
            ctx = m6_screen(r, avoid=[target]) if r.random() < 0.5 else unrelated_context(r)
            k += add({"id": f"{cat}-m6-{k}", "cat": cat, "transcript": t, "context": ctx, "target": target})
            if k == n:
                break
    r, k = R("d-correction-m6"), 0
    while k < M6_N["d-correction-m6"]:
        s, c = correction(r)
        t = sentence(s) if r.random() < 0.7 else lower_transcript(s)
        ctx = m6_screen(r, avoid=[c]) if r.random() < 0.5 else unrelated_context(r)
        k += add({"id": f"d-correction-m6-{k}", "cat": "d-correction-m6", "transcript": t, "context": ctx, "target": c})
    return out


def m6_said(r):
    """(as said, as written) for text to insert: a phrase, a command or a plain sentence, said lowercase, with a
    filler, as written or as Parakeet punctuates it. Named text is said as written (its names keep their case)."""
    x = r.random()
    mid = lambda s: " ".join([decap(s.split(" ", 1)[0])] + s.split(" ", 1)[1:])  # mid-utterance: "We need" → "we need"
    if x < 0.8:
        w = (r.choice(L.PHRASES) if x < 0.3 else fill(r, r.choice(L.IMPERATIVES))[0] if x < 0.5
             else r.choice([s for s in L.PLAIN + L.MULTI_STATEMENTS if s.endswith(".")])[:-1])
        y = r.random()
        said = lower_transcript(w) if y < 0.5 else add_fillers(r, w, 1).lower() if y < 0.65 else mid(w) if y < 0.85 else mid(w) + "."
    else:
        w = fill(r, r.choice([t for t in L.NAMED if t.endswith(".")]))[0][:-1]
        said = mid(w)
    return said, sentence(w)


def m6_edits():
    """Inserts said many ways (before, after, and inside a multi-sentence selection), and screen-name fixes said
    more ways, including a casing-only fix ("kelp insurance" → the screen's "Kelp Insurance")."""
    checker, out, r = Checker(), [], R("e-insert-m6")
    sents = [s for s in L.PLAIN + L.MULTI_STATEMENTS if s.endswith(".")]
    while len(out) < M6_N["e-insert-m6"]:
        said, text = m6_said(r)
        k, i = len(out), r.random()
        if i < 0.35:
            sel = r.choice(sents) if r.random() < 0.7 else " ".join(r.sample(sents, 2))
            t, target = r.choice(L.M6_INSERT_AFTER).format(x=said), ej("insertAfter", " " + text)
        elif i < 0.6:
            sel = r.choice(sents) if r.random() < 0.7 else " ".join(r.sample(sents, 2))
            t, target = r.choice(L.M6_INSERT_BEFORE).format(x=said), ej("insertBefore", text + " ")
        else:  # inside the selection: the whole selection back with the sentence in place
            ss = r.sample(sents, r.randint(2, 4))
            where = r.choice(["after", "before", "last", "between"] if len(ss) > 2 else ["after", "between"])
            j = {"after": r.randrange(min(3, len(ss) - 1)), "before": r.randrange(1, min(3, len(ss))),
                 "last": len(ss) - 1, "between": r.randrange(min(2, len(ss) - 1))}[where]
            pos = j if where in ("before", "last") else j + 1
            t = r.choice(L.M6_INSERT_AT[where]).format(x=said, o=L.M6_ORDINALS[min(j, 2)], o2=L.M6_ORDINALS[min(j + 1, 2)])
            sel, target = " ".join(ss), ej("edit", " ".join(ss[:pos] + [text] + ss[pos:]))
        if text in sel:
            continue
        it = {"id": f"e-insert-m6-{k}", "cat": "e-insert-m6", "transcript": cap(t) if r.random() < 0.3 else t,
              "selection": sel, "context": edit_ctx(r) if r.random() < 0.7 else m6_screen(r, avoid=[sel]), "target": target}
        if not checker.reason(it):
            out.append(it)
    r, n = R("e-context-m6"), len(out)
    while len(out) - n < M6_N["e-context-m6"]:
        e = r.choice([person(r, r.random() < 0.4), invented(r), invented(r), tech(r)])
        kind = "company" if e[2] == "company" else e[2] if e[2] in L.CONTEXT_FIX else "product"
        sel = e[0].lower() if r.random() < 0.3 else r.choice(e[1])
        if sel.replace(" ", "") == e[0].lower().replace(" ", "") and sel != e[0].lower() and " " not in sel:
            sel = sel[: len(sel) // 2] + " " + sel[len(sel) // 2:]
        if sel == e[0]:
            continue
        ctx = context(r, [e], long=r.random() < 0.45) if r.random() < 0.6 else m6_screen(r, near=[mention(r, e)])
        it = {"id": f"e-context-m6-{len(out) - n}", "cat": "e-context-m6", "transcript": r.choice(L.M6_CONTEXT_FIX + L.CONTEXT_FIX[kind]), "selection": sel,
              "context": ctx, "target": ej("correct", e[0], {"text": e[0], "aliases": [sel.lower()]})}
        if not checker.reason(it):
            out.append(it)
    return out


def m6_v8():
    return v8_pools(M6_V8_N, "v8-m6")[0]


def m6_runon(r, target):
    """A target said as one run-on: Parakeet drops the stops between its sentences (or leaves commas), sometimes
    all bare, sometimes with an "uh"/"um"."""
    ss = re.split(r"(?<=[.!?])\s+", target)
    for k in range(len(ss)):
        if k:
            first, *rest = ss[k].split(" ", 1)
            ss[k] = " ".join([decap(first)] + rest)
        if k < len(ss) - 1:
            ss[k] = re.sub(r"[.!?]$", "," if r.random() < 0.35 else "", ss[k])
    t = v8_um(r, " ".join(ss), r.choice([0, 0, 1]))
    return lower_transcript(t) if r.random() < 0.3 else t


def m6_teach_items():
    """Teacher inputs: the tone/translate/rephrase edits, and 2–4 sentences of v8's sayings said as one run-on over
    a real-use screen (the rule knows their words, not where E4B would break the sentences)."""
    r, checker, out, seen = R("d-teach-runon"), Checker(), [], set()
    while len(out) < M6_N["d-teach-runon"]:
        parts = [sentence(fill(r, r.choice(V8_DEV_SAYS if r.random() < 0.8 else V8_LIFE_SAYS))[0]) for _ in range(r.randint(2, 4))]
        target = " ".join(parts)
        it = {"id": f"d-teach-runon-{len(out)}", "cat": "d-teach-runon", "transcript": m6_runon(r, target),
              "context": m6_screen(r, avoid=parts), "rule": target}
        if target not in seen and not checker.reason(it | {"target": target}):
            seen.add(target)
            out.append(it)
    return teach_items() + out


def m6_teacher(it, res):
    """A teacher result ({label, output, reply, rejectedBy} from `PoptalkDatagen pipeline`) as a target, or None.
    Edits: the JSON reply, through teacher_target's checks. Dictation: what Pipeline inserted, only when no guard
    rejected the reply and it has exactly the rule target's words (fillers out; nothing answered, added or lost)."""
    if it.get("selection"):
        return teacher_target(it, res.get("reply") or "")
    y = (res.get("output") or "").strip()
    if res.get("rejectedBy") or res.get("label") != "Dictated" or not y or "\n" in y:
        return None
    return y if norm(y) == norm(it["rule"]) and y[0].isupper() and y[-1] in ".!?" else None


def m6_words(s):
    return [w for w in norm(s) if w not in ("uh", "um")]


def check_m6():
    """`gen.py check`: the m6 families are built as planned, inserts pass Pipeline.asksToInsert, targets are shaped
    right, teacher targets are checked, and nothing is contaminated."""
    d, e = m6_dictation(), m6_edits()
    cats = Counter(it["cat"] for it in d + e)
    want = M6_EXTRA | {c: M6_N[c] for c in ("d-correction-m6", "e-insert-m6", "e-context-m6")}
    assert all(cats[c] >= 0.95 * n for c, n in want.items()), cats
    checker = Checker()
    for it in d + e:
        assert not checker.reason(it), it["id"]
        if not it.get("selection"):
            y = it["target"]
            assert y[0].isupper() and y[-1] in ".!?" and len(norm(y)) < len(norm(it["transcript"])), it
            continue
        j = json.loads(it["target"])
        if it["cat"] == "e-context-m6":
            ctx = it["context"]
            assert j["text"] in (ctx.get("text") or "") + (ctx.get("ocrText") or "") and j["text"] != it["selection"], it
        elif j["action"] in ("insertBefore", "insertAfter"):
            assert ASKS_TO_INSERT.search(it["transcript"]) and j["text"].strip()[0].isupper() and j["text"].strip()[-1] == ".", it
        else:
            ss = re.split(r"(?<=[.!?]) ", it["selection"])
            assert j["action"] == "edit" and all(s in j["text"] for s in ss) and len(re.split(r"(?<=[.!?]) ", j["text"])) == len(ss) + 1, it
    for t in L.M6_INSERT_AFTER + L.M6_INSERT_BEFORE:
        assert ASKS_TO_INSERT.search(t.format(x="")), t
    rule = {"rule": "The build is green. Let's merge it.", "transcript": "the build is green let's merge it"}
    ok = {"label": "Dictated", "output": " The build is green, so let's merge it."}
    assert m6_teacher(rule, ok) is None  # "so" is new
    assert m6_teacher(rule, ok | {"output": " The build is green. Let's merge it."})
    assert m6_teacher(rule, ok | {"output": " The build is green, let's merge it."})
    assert m6_teacher(rule, ok | {"output": " Uh, the build is green, let's merge it."}) is None  # a filler kept
    assert m6_teacher(rule, {"label": "Dictated (raw)", "output": "the build is green let's merge it", "rejectedBy": "length"}) is None
    v8, (_, val) = m6_v8(), v8_pools()
    assert len(v8) == M6_V8_N and not {it["transcript"] for it in val if v8_words(it["transcript"]) > 5} & {it["transcript"] for it in v8}
    teach = m6_teach_items()
    runon = [it for it in teach if it["cat"] == "d-teach-runon"]
    # Tone/translate/rephrase inputs are v4's, contamination-checked at build6 as before.
    assert len(runon) == M6_N["d-teach-runon"] and all(not checker.reason(it) for it in runon), len(runon)
    assert all(it["transcript"] != it["rule"] and m6_words(it["transcript"]) == m6_words(it["rule"]) for it in runon)
    print("m6 check ok: " + ", ".join(f"{cats[c]} {c}" for c in want) + f"; v8 pool {len(v8)}; teacher inputs "
          + ", ".join(f"{n} {c}" for c, n in Counter(it["cat"] for it in teach).items()) + "; 0 contaminated")


# ---------- E2B v7 (#105): sentence-opening content words ----------
# v6 met "no"/"sorry"/"wait"/"actually" as cues in ~2,000 self-correction rows against 60 d-keep-cue rows, and drops
# them at the start of a dictation, where there is nothing before them to fix. d-keep-lead says such openers, and
# so/well/okay, as content and keeps them; v6's families still teach the drop after a value. build7 is build6 plus
# this family: v6's speech and teacher outputs are reused as they are (teach6 is unchanged).

OUT7 = OUT / "v7"
KEEP7_N = 360  # with d-keep-cue and d-keep-opener: ~1 cue-like keep per 4 self-correction rows (v6: 1 per 17)


def keep7_dictation():
    checker, r, out = Checker(), R("d-keep-lead"), []
    while len(out) < KEEP7_N:
        agent = r.random() < 0.25
        target = r.choice(L.KEEP_LEADS_AGENT if agent else L.KEEP_LEADS)
        if r.random() < 0.3:
            target += " " + r.choice(L.AGENT_SAID if agent else L.PLAIN)
        x = r.random()  # as Parakeet writes it, bare, or with an "uh"/"um" (not heard(): its fillers include "I mean")
        t = target if x < 0.45 else lower_transcript(target) if x < 0.75 else v8_um(r, target, 1)
        t = lower_transcript(t) if x >= 0.75 and r.random() < 0.5 else t
        y = r.random()
        ctx = (agent_screen(r) if agent or y < 0.2 else m6_screen(r, avoid=[target]) if y < 0.5 else unrelated_context(r))
        it = {"id": f"d-keep-lead-{len(out)}", "cat": "d-keep-lead", "transcript": t, "context": ctx, "target": target}
        if not checker.reason(it):
            out.append(it)
    return out


def check_keep7():
    """`gen.py check`: d-keep-lead keeps every word as said (fillers aside), opens with each lead, is clean."""
    checker, items = Checker(), keep7_dictation()
    # each sentence on its own, so none is silently never drawn
    bad = [s for s in L.KEEP_LEADS + L.KEEP_LEADS_AGENT if checker.reason({"transcript": s, "target": s})]
    assert not bad, bad
    for it in items:
        y = it["target"]
        assert y[0].isupper() and y[-1] in ".!?" and m6_words(it["transcript"]) == norm(y), it
    leads = Counter(norm(it["target"])[0] for it in items)
    assert all(leads[w] >= 10 for w in ("no", "sorry", "wait", "actually", "so", "well", "okay")), leads
    print(f"keep7 check ok: {len(items)} d-keep-lead, {len({it['target'] for it in items})} distinct targets, "
          + ", ".join(f"{w} {leads[w]}" for w in ("no", "sorry", "wait", "actually", "so", "well", "okay")))


# ---------- #125: grouped spoken numbers ----------
# The prepass leaves numbers said in groups as words ("one twenty", "twenty twenty six", "at three thirty"); the
# model writes them per #125's table. Rule targets: 120, 2026, 205, at 3:30, $12.50, number 456; digit runs with no
# cue and three or more groups stay as said. `digits` lists the numbers the target writes that the transcript says
# as words, so split's prepass check lets them through.

NUMG_N = {"pair": 100, "year": 90, "oh": 40, "time": 90, "money": 30, "cue": 70, "count": 25, "groups": 18}
_UNITS = "one two three four five six seven eight nine".split()
_TEENS = "ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
_TENS = "twenty thirty forty fifty sixty seventy eighty ninety".split()


def said_num(n):
    """1–99 as words: 7 → "seven", 45 → "forty five"."""
    return (_UNITS[n - 1] if n < 10 else _TEENS[n - 10] if n < 20
            else _TENS[n // 10 - 2] + (f" {_UNITS[n % 10 - 1]}" if n % 10 else ""))


def numg_value(r, kind):
    """(said, written) for one #125 form."""
    if kind == "pair":  # "one twenty" → 120, "twelve fifty" → 1250, "twenty five fifty" → 2550
        a = r.choice([r.randint(1, 9)] * 14 + [r.randint(10, 19)] * 5 + [r.choice([n for n in range(21, 100) if n % 10])])
        b = r.randint(10, 99)
        return f"{said_num(a)} {said_num(b)}", f"{a}{b:02d}"
    if kind == "year":  # "nineteen ninety nine" → 1999, "twenty twenty six" → 2026, "twenty oh five" → 2005
        a, b = r.choice([(19, r.randint(10, 99)), (19, r.randint(50, 99)), (20, r.randint(10, 39)), (20, r.randint(10, 29)),
                         (r.choice([19, 20]), r.randint(1, 9))])
        return f"{said_num(a)} {'oh ' + said_num(b) if b < 10 else said_num(b)}", f"{a}{b:02d}"
    if kind == "oh":  # "two oh five" → 205
        a, b = r.choice([r.randint(1, 9)] * 4 + [r.randint(10, 12)]), r.randint(1, 9)
        return f"{said_num(a)} oh {said_num(b)}", f"{a}0{b}"
    if kind == "time":  # after "at": "three thirty" → 3:30, "seven oh five" → 7:05
        h, m = r.randint(1, 12), r.choice([r.randint(10, 59)] * 6 + [r.randint(1, 9)])
        return f"{said_num(h)} {'oh ' + said_num(m) if m < 10 else said_num(m)}", f"{h}:{m:02d}"
    if kind == "money":  # "twelve dollars fifty" → $12.50
        d, c = r.randint(1, 99), r.randint(10, 99)
        return f"{said_num(d)} dollars {said_num(c)}", f"${d}.{c}"
    ds = [r.randint(1, 9)] + [r.choice([0] + list(range(1, 10))) for _ in range(r.choice([3, 3, 3, 4, 4, 2, 5]) - 1)]
    return " ".join("zero" if d == 0 else _UNITS[d - 1] for d in ds), "".join(map(str, ds))  # cue: "four five six" → 456


def numg_dictation():
    checker, r, out, seen = Checker(), R("d-numgroup"), [], set()
    for kind, n in NUMG_N.items():
        k = 0
        for _ in range(50 * n):
            if k == n:
                break
            if kind in L.NUMG_KEEP_T:
                said = target = r.choice(L.NUMG_KEEP_T[kind])
                digits = []
            else:
                tmpl, (x, y) = r.choice(L.NUMG_T[kind]), numg_value(r, kind)
                said, target, digits = tmpl.format(X=x), tmpl.format(X=y), [y]
            v = r.random()  # as Parakeet punctuates it, bare, or after an "uh"/"um" (never inside the number)
            t = said if v < 0.4 else lower_transcript(said) if v < 0.8 else r.choice(["Uh, ", "Um, "]) + decap(said)
            if t in seen:
                continue
            ctx = m6_screen(r, avoid=[target]) if r.random() < 0.4 else unrelated_context(r)
            it = {"id": f"d-numgroup-{kind}-{k}", "cat": "d-numgroup", "transcript": t, "context": ctx, "target": target,
                  "digits": digits}
            if not checker.reason(it):
                seen.add(t)
                out.append(it)
                k += 1
    return out


def check_numgroup():
    """`gen.py check`: each #125 form is built as planned; transcripts say the number as words, targets write it."""
    items, checker = numg_dictation(), Checker()
    kinds = Counter(it["id"].rsplit("-", 1)[0].removeprefix("d-numgroup-") for it in items)
    assert all(kinds[k] >= 0.9 * n for k, n in NUMG_N.items()), kinds
    for it in items:
        t, y = it["transcript"], it["target"]
        assert not checker.reason(it) and not re.search(r"\d", t) and y[0].isupper() and y[-1] in ".!?", it
        assert all(d in y for d in it["digits"]) and (it["digits"] or m6_words(t) == norm(y)), it
    assert said_num(7) == "seven" and said_num(45) == "forty five" and said_num(19) == "nineteen"
    print("numgroup check ok: " + ", ".join(f"{kinds[k]} {k}" for k in NUMG_N))


# ---------- #126: kept as said (build7) ----------
# Clean dictation keeps the speaker's words and grammar: only punctuation, casing, fillers and applied
# self-corrections change. With AS_SAID on (build7 only, so v6 rebuilds as it was): homophones stay as transcribed
# (m_soundalike), "and then"/"and also" between two commands stays (v5_dictation), and d-as-said adds ungrammatical
# speech kept as said, mostly long: the replay's rewrites concentrate in dictations over 20 words. split7 then keeps
# a misheard name as heard where the prompt has nothing to fix it toward (keep_heard_row): only the rendered prompt
# shows what Prompts.window clips and #124 drops.

import word_changes as W  # noqa: E402

AS_SAID_N = 500
AS_SAID_CLAUSES = [(1, 10), (2, 25), (3, 35), (4, 30)]  # clauses per item, weights: most items over 20 words


KEEP_HEARD_CATS = {"d-names-audio", "d-names-text", "d-names-vocab", "d-mutated"}


def keep_heard(transcript, target, seen):
    """`target` with every heard word it changes or adds to, where word_changes calls the change "other" (no word of
    `seen`, the screen and vocabulary text the model gets, behind it), put back as heard: "jelanta" stays, "Jolanta"
    on screen gets fixed. Heard words the target drops stay dropped: they are recognizer debris next to a fixed term
    ("SwiftUI UI", "YarrowWare Air"). Joins and splits ("stand up" → "standup") are spelling and stay."""
    t, y = transcript, target
    tm, ym = list(W.WORD.finditer(t.lower().replace("’", "'"))), list(W.WORD.finditer(y.lower().replace("’", "'")))
    old, new = [m.group() for m in tm], [m.group() for m in ym]
    ev = W.words(seen)
    ops = [o for o in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes() if o[0] != "equal"]
    kinds = W.changes(old, new, frozenset(ev + [w + "'s" for w in ev]))  # "Tadhg" on screen backs "Tadhg's"
    for (_, i1, i2, j1, j2), kind in reversed(list(zip(ops, kinds))):
        if kind not in W.OTHER or j1 == j2 or "".join(old[i1:i2]) == "".join(new[j1:j2]):
            continue
        a, b = ym[j1].start(), ym[j2 - 1].end()
        if i2 > i1:
            y = y[:a] + recase(t[tm[i1].start():tm[i2 - 1].end()], y[a:b]) + y[b:]
        else:  # the target added words: take them out with the space before (or after, at the start)
            y = y[:a] + y[b + 1:] if a == 0 else y[:a - 1] + y[b:]
    return cap(y)


def keep_heard_row(row):
    """A rendered dictation row with keep_heard applied to its target, against the prompt the model sees (the screen
    after Prompts.window's clip and #124's short-dictation drop, the window title, the vocabulary)."""
    user = row["messages"][1]["content"]
    m = re.search(r"<transcript>(.*)</transcript>", user, re.S)
    if not m or row["messages"][-1]["role"] != "assistant":
        return row
    y = keep_heard(html.unescape(m.group(1)), row["messages"][-1]["content"], html.unescape(user[:m.start()]))
    return row | {"messages": row["messages"][:-1] + [row["messages"][-1] | {"content": y}]}


def as_said_clause(r):
    """(as said, as written, as Polished writes it, #96) for one AS_SAID sentence, with a self-correction in its slot
    about a third of the time."""
    tmpl, kind = r.choice(L.AS_SAID)
    fixed = L.AS_SAID_FIXED[tmpl]
    if not kind:
        return tmpl, tmpl, fixed
    a, b = r.sample(slot_pool(kind), 2)
    if r.random() < 0.35:
        cue = r.choice(L.CUES)
        return (tmpl.replace("{X}", f"{a}, {cue}, {b}" if r.random() < 0.5 else f"{a} {cue} {b}"), tmpl.replace("{X}", b),
                fixed.replace("{X}", b))
    return tmpl.replace("{X}", b), tmpl.replace("{X}", b), fixed.replace("{X}", b)


def as_said_dictation(polished=False):
    """d-as-said; with `polished` (build8), each item also carries its Polished target (same draws, same items)."""
    checker, r, out, seen = Checker(), R("d-as-said"), [], set()
    while len(out) < AS_SAID_N:
        n = r.choices(*zip(*AS_SAID_CLAUSES))[0]
        parts = [as_said_clause(r) for _ in range(n)]
        said, target, fixed = parts[0]
        for s_, y_, f_ in parts[1:]:
            if r.random() < 0.4:  # one breath: the join word stays, the target only adds punctuation
                j = r.choice(L.AS_SAID_JOIN)
                comma = "," if j in (" so ", " but ") else ""
                said, target = said[:-1] + j + decap(s_), target[:-1] + comma + j + decap(y_)
                fixed = fixed[:-1] + comma + j + decap(f_)
            else:
                said, target, fixed = said + " " + s_, target + " " + y_, fixed + " " + f_
        v = r.random()  # as Parakeet punctuates it, run together lowercase, with an "uh"/"um" or two
        t = said if v < 0.3 else lower_transcript(said) if v < 0.55 else v8_um(r, said, r.choice([1, 1, 2]))
        t = lower_transcript(t) if v >= 0.55 and r.random() < 0.4 else t
        cues = lambda s: [" ".join(norm(m.group())) for m in V7_CUE.finditer(s)]
        if t in seen or cues(t) != cues(said):  # an "uh" inside "I mean" breaks the cue
            continue
        ctx = m6_screen(r, avoid=[target]) if r.random() < 0.4 else unrelated_context(r)
        it = {"id": f"d-as-said-{len(out)}", "cat": "d-as-said", "transcript": t, "context": ctx, "target": target}
        if not checker.reason(it):
            if polished:
                it["polished"] = fixed
            seen.add(t)
            out.append(it)
    return out


def check_as_said():
    """`gen.py check`: d-as-said changes no word but fillers and self-corrections, is clean and mostly long; with
    AS_SAID on, d-imperative keeps "and then", d-mutated keeps homophones, and keep_heard puts unfixable names back."""
    global AS_SAID
    checker, items = Checker(), as_said_dictation()
    bad = [s for s, _ in L.AS_SAID if checker.reason({"transcript": s, "target": s})]
    assert not bad, bad
    for it in items:
        y = it["target"]
        assert y[0].isupper() and y[-1] in ".!?" and not checker.reason(it), it
        assert all(c in ("filler", "cue") for c in W.changes(W.words(it["transcript"]), W.words(y))), it
    lens = Counter(W.length_bin(len(W.words(it["transcript"]))) for it in items)
    assert lens[">20"] >= 0.5 * len(items), lens
    # keep_heard: an unfixable name goes back as heard; one on screen stays fixed; added words go, dropped debris stays out.
    k = lambda t, y, seen="": keep_heard(t, y, seen)
    said, fixed = "can you ask jelanta about the venue", "Can you ask Jolanta about the venue?"
    assert k(said, fixed) == "Can you ask Jelanta about the venue?"
    assert k(said, fixed, "<screen>Jolanta: the venue is booked.</screen>") == fixed
    assert k("forward taig's notes", "Forward Tadhg's notes.", "<vocabulary>Tadhg</vocabulary>") == "Forward Tadhg's notes."
    assert k("notes for team", "Notes for the team.") == "Notes for team."
    assert k("restart here for the workers today", "Restart the workers today.") == "Restart the workers today."
    assert k("ask about weights and biases at the stand up", "Ask about Weights & Biases at the standup.") \
        == "Ask about Weights & Biases at the standup."
    AS_SAID = True
    try:
        prog = program_items()
    finally:
        AS_SAID = False
    imp = [it for it in prog if it["cat"] == "d-imperative"]
    assert not any(re.search(r"\bThen\b", it["target"]) and "and then" in it["transcript"] for it in imp)
    kept = sum(bool(re.search(r"\band (then|also)\b", it["target"])) for it in imp)
    assert kept >= 5, kept
    mut = [it for it in prog if it["cat"] == "d-mutated" and "homophone" in it["mutators"]]
    fixed = [it for it in mut if "homophone" in W.changes(W.words(it["transcript"]), W.words(it["target"]))]
    assert not fixed, fixed[:3]
    print(f"as-said check ok: {len(items)} d-as-said ({dict(lens)}), {len(L.AS_SAID)} sentences; {kept} d-imperative "
          f"keep \"and then\"/\"and also\"; {len(mut)} d-mutated keep a homophone")


# ---------- #116: short dictations over a sidebar terminal (build7) ----------
# Real terminal screens have a sidebar pane (one "│" at column 20–39 per line) and rarely end on "> "; every other
# synthetic terminal ends on "> " with no bar. Short replies (1–8 words, most 6–8: up to Pipeline.shortDictationWords
# the render drops the screen anyway) over a long screen of that layout, the target the cleaned dictation, never screen
# text. Only build7 adds them, so v6 rebuilds as it was.

SIDEBAR_N = 300
SIDEBAR_SAYS = [sentence(s) for s in V8_SHORTS + L.V8_SHORT_ASK + L.AGENT_SAID + L.V8_DEV if "{" not in s and v8_words(s) <= 8]


def sidebar_screen(r, avoid):
    """A long terminal (2500–3990 characters, inside Prompts.window's field limit) with a sidebar pane left of the
    agent on every line, the cursor at the end of an agent status line. No line holds `avoid` (lowercase)."""
    w, total = r.randint(20, 39), r.randint(2500, 3990)
    side = lambda: (r.choice(L.SIDEBAR_ROWS).format(w=r.choice(L.REPO_WORDS)) if r.random() < 0.3 else "").ljust(w)
    row = lambda agent: side() + "│ " + agent
    end = row(r.choice(L.SIDEBAR_ENDS))
    lines, size, miss = [], len(end), 0
    while miss < 30:
        block = [row(x) for x in v8_line(r, "agent").split("\n")]
        n = sum(len(x) + 1 for x in block)
        if any(avoid in x.lower() for x in block) or size + n > total:
            miss += 1
            continue
        lines += block
        size += n
    text = "\n".join(lines + [end])
    app, win = r.choice(L.AGENT_APPS)
    return {"appName": app, "windowTitle": win.format(w=r.choice(L.REPO_WORDS)), "text": text, "cursorOffset": utf16(text)}


def sidebar_dictation():
    checker, r, out = Checker(), R("d-short-sidebar"), []
    longer = [s for s in SIDEBAR_SAYS if v8_words(s) >= 6]
    while len(out) < SIDEBAR_N:
        target = r.choice(longer if r.random() < 0.6 else SIDEBAR_SAYS)
        x = r.random()  # as Parakeet writes it, bare, or with an "uh"/"um"
        t = target if x < 0.45 else lower_transcript(target) if x < 0.75 else v8_um(r, target, 1)
        t = lower_transcript(t) if x >= 0.75 and r.random() < 0.5 else t
        ctx = sidebar_screen(r, " ".join(norm(target)) if v8_words(target) > 1 else target.lower().rstrip(".!?"))
        it = {"id": f"d-short-sidebar-{len(out)}", "cat": "d-short-sidebar", "transcript": t, "context": ctx, "target": target}
        if not checker.reason(it):
            out.append(it)
    return out


def check_sidebar():
    """`gen.py check`: d-short-sidebar is 1–8 words, mostly 6–8, its target the transcript minus fillers and not on
    the screen; each screen is long, has the bar at one column in 20–39 on every line, and doesn't end on "> "."""
    checker, items = Checker(), sidebar_dictation()
    for it in items:
        t, y, text = it["transcript"], it["target"], it["context"]["text"]
        assert 1 <= v8_words(y) <= 8 and m6_words(t) == norm(y) and y[0].isupper() and y[-1] in ".!?", it
        assert not checker.reason(it), it
        assert v8_words(y) == 1 or " ".join(norm(y)) not in " ".join(norm(text)), it
        cols = {x.index("│") for x in text.split("\n")}
        assert len(cols) == 1 and 20 <= cols.pop() <= 39 and all(x.count("│") == 1 for x in text.split("\n")), it["id"]
        assert 2400 <= len(text) <= 4000 and not text.rstrip().endswith(">"), it["id"]
    long_ = sum(v8_words(it["target"]) >= 6 for it in items)
    assert long_ >= 0.5 * len(items), long_
    print(f"sidebar check ok: {len(items)} d-short-sidebar, {long_} of 6–8 words, {len(SIDEBAR_SAYS)} sayings")


# ---------- #96: cleanup levels (build8) ----------
# build7 plus the same dictations at Verbatim and Polished, tagged `cleanup` (render adds <style cleanup="…"/>).
# Levels (owner, #96): Verbatim keeps the word fillers ("like", "you know", "basically", "I mean") and self-corrections
# with their cue, a spoken cancel ("scratch that", whose prepass step Verbatim skips) and what it cancels included. Like
# Clean it drops um/uh/er/hmm (Pipeline.stripHesitations, every level), stutters, repeats, cut-offs and false starts,
# adds punctuation and casing, and fixes terms and numbers.
# Polished is Clean plus grammar and homophones, nothing shortened. Clean rows are build7's, untouched.
# Families, per transcript where they apply, so the same words are seen at two or three levels:
#   l-polished-fix        d-as-said with each sentence's grammar fixed (lexicon.AS_SAID_FIXED). Rule.
#   l-polished-homophone  d-mutated whose homophone Clean keeps as heard: Polished writes the base's word. Rule.
#   l-verbatim-keep       Clean dropped word fillers or applied a self-correction: E4B at Verbatim (teach8) writes the
#                         punctuation, accepted only with exactly verbatim_plan's words: the said words with Clean's
#                         term fixes and Clean's debris drops, no word added or lost. Teacher.
#   l-verbatim-same       Clean changed nothing but hesitations, debris, punctuation, casing, terms or numbers: same
#                         target. A row where Clean also dropped a filler, a correction or anything unplaced isn't one.
#   l-polished-same       a grammatical base: Polished is Clean (no tightening, no rewording). Rule.
# Sizes: ~1,300 rows per level against ~15,700 Clean rows (Clean stays ~85%, so untagged prompts keep v7's
# behaviour), about half where the level differs from Clean (what the tag does) and half where it doesn't (what it
# leaves alone: terms, numbers, punctuation at Verbatim; correct wording at Polished).

OUT8 = OUT / "v8"
LEVEL_N = {"keep": 600, "same": 150}  # bases drawn for l-verbatim-keep and for l-verbatim-same, each also l-polished-same
HESITATION = re.compile(r"^(?:u+m+|u+h+|e+r+m*|h+m+)$")  # Pipeline.stripHesitations' sounds


def said_words(t):
    """The transcript's words as the cleanup model gets them: hesitations stripped."""
    return [w for w in W.words(t) if not HESITATION.match(w)]


def level_changes(it, target):
    """(said words, target words, change opcodes, their word_changes buckets) from transcript to `target`."""
    ctx = it.get("context") or {}
    terms = W.term_set(" ".join(ctx.get(k) or "" for k in ("windowTitle", "text", "ocrText")),
                       ", ".join(v["text"] for v in it.get("vocabulary") or []))
    old, new = said_words(it["transcript"]), W.words(target)
    ops = [o for o in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes() if o[0] != "equal"]
    # A term fix next to a cue word reads as a cue to word_changes ("eye no" → "Aino"): a new screen term wins.
    kinds = [("term" if any(w in terms for w in new[j1:j2]) else k) for (_, _, _, j1, j2), k in zip(ops, W.changes(old, new, terms))]
    return old, new, ops, kinds


def has_filler(ws):
    """`ws` holds a word filler ("like", or "you know" together): debris spans mustn't take one with them."""
    return any(w in W.FILLERS for w in ws) or any(tuple(ws[k:k + 2]) in W.FILLER_PAIRS for k in range(len(ws)))


def verbatim_plan(it):
    """(a Verbatim target's words, whether they differ from Clean's), or None if a change Clean made can't be placed.
    Kept as said: word fillers, and self-corrections with their cue (a cue near, or a later value moved in), cancels
    ("scratch that") included. Taken from Clean: terms, numbers, formatting, and the debris Verbatim drops too
    (stutters, repeats, cut-offs, and d-mutated's false start). Anything else, a cue-less restatement (false start or
    correction?) among them, is None: no Verbatim row."""
    old, new, ops, kinds = level_changes(it, it["target"])
    out, i, differs, starts = [], 0, False, it.get("mutators", []).count("false_start")
    for (_, i1, i2, j1, j2), k in zip(ops, kinds):
        a, b = old[i1:i2], new[j1:j2]
        if k == "filler" and W.only_fillers(a) or k == "cue" and (W.cue_near(old, i1, i2) or b):
            keep = True
        elif k in ("term", "number", "format") or k == "filler" and not has_filler(a):
            keep = False
        elif k in ("function", "content") and not b and starts:  # the false start's abandoned words
            keep, starts = False, starts - 1
        else:
            return None
        out += old[i:i1] + (a if keep else b)
        differs, i = differs or keep, i2
    return out + old[i:], differs


def teachable(b, plan):
    """A base whose Verbatim target the teacher writes: it differs from Clean, and no number is said (the prepass
    writes digits the word check can't line up) or formatted."""
    return bool(plan and plan[1]) and not set(level_changes(b, b["target"])[3]) & {"number", "format"} \
        and not any(map(W.is_number, W.words(b["transcript"])))


def level_item(b, level, fam, **kw):
    keep = {k: v for k, v in b.items() if k not in ("id", "cat", "target", "mutators", "base", "polished")}
    return keep | {"id": f"{b['id']}@{level}", "cat": fam, "baseCat": b["cat"], "cleanup": level} | kw


def level_items(bases):
    """(rule items, teacher inputs) at Verbatim and Polished, from build7's dictations `bases`. `baseCat` lets split8
    treat a row like its base (keep_heard, the d-list check)."""
    bases = [b for b in bases if not b.get("selection") and b.get("target")]
    by_id, fixed = {b["id"]: b for b in bases}, {it["id"]: it["polished"] for it in as_said_dictation(polished=True)}
    rule, teach, used = [], [], set()

    def verbatim(b):  # l-verbatim-same, l-verbatim-keep (teacher) or neither
        plan = verbatim_plan(b)
        if plan and not plan[1]:
            rule.append(level_item(b, "verbatim", "l-verbatim-same", target=b["target"]))
        elif teachable(b, plan):
            teach.append(level_item(b, "verbatim", "l-verbatim-keep", rule=" ".join(plan[0])))

    for b in bases:
        if b["cat"] == "d-as-said" and b["id"] in fixed:
            rule.append(level_item(b, "polished", "l-polished-fix", target=fixed[b["id"]]))
        elif "homophone" in b.get("mutators", ()) and (base := by_id.get(b.get("base"))) \
                and W.changes(W.words(b["target"]), W.words(base["target"])) == ["homophone"]:
            it = level_item(b, "polished", "l-polished-homophone", target=base["target"])
            del it["baseCat"]  # split8's keep_heard (d-mutated) would put the homophone back
            rule.append(it)
        else:
            continue
        used.add(b["id"])
        verbatim(b)
    r = R("levels")
    rest = [b for b in bases if b["id"] not in used and b["cat"] != "d-as-said" and "homophone" not in b.get("mutators", ())]
    plans = {b["id"]: verbatim_plan(b) for b in rest}
    keep = [b for b in rest if teachable(b, plans[b["id"]])]
    same = [b for b in rest if plans[b["id"]] and not plans[b["id"]][1]]
    for b in r.sample(keep, min(LEVEL_N["keep"], len(keep))) + r.sample(same, min(LEVEL_N["same"], len(same))):
        verbatim(b)
        rule.append(level_item(b, "polished", "l-polished-same", target=b["target"]))
    return rule, teach


def level_teacher(it, res):
    """An l-verbatim-keep teacher result as a target, or None: what Pipeline inserted, only when no guard rejected it
    and its words are exactly verbatim_plan's (`rule`): fillers and corrections kept, debris dropped, terms fixed."""
    y = (res.get("output") or "").strip()
    if res.get("rejectedBy") or res.get("label") != "Dictated" or not y or "\n" in y:
        return None
    return y if W.words(y) == it["rule"].split() and y[0].isupper() and y[-1] in ".!?" else None


def check_levels():
    """`gen.py check`: the level families (on the program-built bases: no audio or teacher files needed) are shaped
    right, Polished fixes but keeps the said words otherwise, the same transcripts appear at both levels, the
    teacher check accepts only the said words, and nothing is contaminated."""
    global AS_SAID
    assert set(L.AS_SAID_FIXED) == {t for t, _ in L.AS_SAID}, "every AS_SAID sentence needs its fix"
    assert all(f != t and f.count("{X}") == t.count("{X}") for t, f in L.AS_SAID_FIXED.items())
    AS_SAID = True
    try:
        bases = program_items() + m6_dictation() + keep7_dictation() + numg_dictation() + as_said_dictation() + sidebar_dictation()
        rule, teach = level_items(bases)
    finally:
        AS_SAID = False
    assert as_said_dictation() == [{k: v for k, v in it.items() if k != "polished"} for it in as_said_dictation(polished=True)]
    by_id, checker = {b["id"]: b for b in bases}, Checker()
    cats = Counter(it["cat"] for it in rule + teach)
    for it in rule + teach:
        b = by_id[it["id"].rsplit("@", 1)[0]]
        if checker.reason(b):  # build drops a contaminated base, and its level rows with it
            continue
        assert it["transcript"] == b["transcript"] and it["cleanup"] in ("verbatim", "polished") and not it.get("selection"), it
        if "target" in it:
            y = it["target"]
            if it["cat"].endswith("-same"):
                assert y == b["target"], it
            else:  # Polished fixes something and keeps Clean's words otherwise ("more better" → "better" drops one)
                assert y[0].isupper() and y[-1] in ".!?" and not checker.reason(it), it
                kinds = W.changes(W.words(b["target"]), W.words(y))
                assert kinds and (it["cat"] != "l-polished-homophone" or kinds == ["homophone"]), it
                assert len(W.words(y)) >= len(W.words(b["target"])) - 2, it
        else:  # teacher input: the said words, more than Clean's, every Clean word among them
            ws = it["rule"].split()
            assert len(ws) > len(W.words(b["target"])) and not Counter(W.words(b["target"])) - Counter(ws), it
            assert not checker.reason(it | {"target": it["rule"]}), it
    multi = Counter(it["transcript"] for it in rule + teach)
    both = sum(n == 2 for n in multi.values())
    assert both >= 0.8 * len(multi), (both, len(multi))
    assert all(cats[c] >= 200 for c in ("l-polished-fix", "l-verbatim-same", "l-polished-same")) and len(teach) >= 600, cats
    t = {"rule": "so we need like three more chairs no four"}
    ok = {"label": "Dictated", "output": " So we need, like, three more chairs, no, four."}
    assert level_teacher(t, ok)
    assert level_teacher(t, ok | {"output": " So we need four more chairs."}) is None  # cleaned, not verbatim
    assert level_teacher(t, ok | {"output": " So we need, like, three more chairs, no, four"}) is None
    assert level_teacher(t, ok | {"rejectedBy": "dropsContent", "label": "Dictated (raw)"}) is None
    assert said_words("Um, so uh we need it") == ["so", "we", "need", "it"]
    # verbatim_plan (owner, #96): fillers, corrections and cancels stay; stutters, repeats and false starts go.
    vp = lambda t, y, **kw: verbatim_plan({"transcript": t, "target": y, **kw})
    assert vp("so i i think we should like move it", "So I think we should move it.") \
        == ("so i think we should like move it".split(), True)
    assert vp("the the van is um ready", "The van is ready.") == ("the van is ready".split(), False)
    assert vp("Send it Monday. Scratch that. Send it Friday.", "Send it Friday.") \
        == ("send it monday scratch that send it friday".split(), True)
    assert vp("ship it on tuesday no thursday", "Ship it on Thursday.") == ("ship it on tuesday no thursday".split(), True)
    assert vp("book it for two book it for three", "Book it for three.") is None  # restated, no cue: unsure
    assert vp("We should, let's just go.", "Let's just go.", mutators=["false_start"]) == ("let's just go".split(), False)
    assert vp("We should, let's just go.", "Let's just go.") is None
    same = [it for it in rule if it["cat"] == "l-verbatim-same"]
    debris = sum(len(said_words(it["transcript"])) > len(W.words(it["target"])) for it in same)
    cancels = sum(bool(re.search(r"\b(?:scratch|delete) that\b", it["transcript"], re.I)) for it in teach)
    assert cancels >= 20, cancels
    print("levels check ok: " + ", ".join(f"{n} {c}" for c, n in sorted(cats.items())) + f" ({len(teach)} teacher inputs); "
          f"{both}/{len(multi)} transcripts at both levels; {debris} l-verbatim-same drop debris, {cancels} teacher inputs "
          f"keep a scratch that; {len(L.AS_SAID_FIXED)} AS_SAID fixes; 0 contaminated")


SCRIPTS ={"ja": r"[぀-ヿ一-鿿]", "zh": r"[一-鿿]", "ko": r"[가-힯]"}


def teacher_target(it, reply):
    """The teacher's reply as a training target, or None if it fails the checks."""
    m = re.search(r"\{.*\}", reply, re.S)
    if not m:
        return None
    try:
        j = json.loads(m.group(0))
    except json.JSONDecodeError:
        return None
    text, sel = (j.get("text") or "").strip(), it["selection"]
    if j.get("action") != "edit" or not text or text == sel or j.get("remember"):
        return None
    if not 0.3 <= len(text) / len(sel) <= 2.5 or text.lower().startswith(("sure", "here")):
        return None
    lang = it.get("lang")
    if lang in SCRIPTS and not re.search(SCRIPTS[lang], text):
        return None
    # No new names: capitalized words in the output must come from the selection (translations may add some).
    names = set(re.findall(r"(?<![.!?]\s)(?<!^)\b[A-Z][\w-]+", sel))
    # Translations may translate days, months and "Project", but keep the names themselves.
    keep = names - {"I"} - (set(L.DAYS) | set(L.MONTHS) | set(L.PROJECT_HEAD) if lang else set())
    if any(n not in text for n in keep):
        return None
    new = set(re.findall(r"\b[A-Z][a-z]+[A-Z]\w*", text)) - set(re.findall(r"\b[A-Z][a-z]+[A-Z]\w*", sel))
    if new:
        return None
    return ej("edit", text)


# ---------- v10: change one word in a passage (#155) ----------
# Over a multi-sentence selection, v7 answers "change X to Y", "replace X with Y", "swap X for Y" or "X should be Y"
# with the instruction itself, lightly cleaned up, or with only Y. v10 is v7's items, byte for byte, plus rows that
# Claude writes, inputs and targets both (#133's claude -p, no GPU):
#   write10  Claude writes selections and utterances (OUT10/write/<kind>-NN.json, one per call: a rerun is free)
#   teach10  → OUT10/teach.jsonl, answered by `PoptalkDatagen pipeline --model claude-cli:…` on E4B's edit prompt
#   build10  v7's items plus the replies v10_target accepts; split10 is split7's
# e-change-word      correct: the selection with only X's span changed, the rest byte for byte
# e-change-misheard  the same, X as said a near miss of the selection's word (inflection, compound, sound-alike)
# e-change-whole     contrast: the instruction is about the whole selection ("change this to formal", "replace this
#                    with …"), an edit or a replace, so the rows don't teach a splice there
# Size: ~4% of v7's 15,048 train rows (~600; v7's e-replace is 367, e-correct-context 448), enough for a family of its
# own without moving v7's mix. 17 change calls and 3 contrast calls of 40 rows leave room for the checks' drops.

OUT10 = OUT / "v10"
V10_CALLS = {"change": 17, "whole": 3}
V10_ROWS = 40
V10_TOPICS = ["a school bake sale", "a weekend hiking trip", "a dentist appointment", "a book club", "moving house",
              "a youth soccer team", "a community garden", "a family reunion", "a car service", "a birthday party",
              "an office move", "a volunteer shift", "a piano recital", "a farmers market stall", "a photography class",
              "a neighborhood cleanup", "a wedding rehearsal", "a pet sitter's notes", "a road trip", "a team offsite",
              "a software release note", "a gym schedule", "a recipe", "a museum visit", "a holiday rota",
              "a charity run", "a home repair", "a library event", "a sales meeting", "a camping checklist"]
V10_KINDS = ["days of the week", "clock times", "numbers and quantities", "months and dates", "first names",
             "places and rooms", "everyday nouns", "two-word phrases", "adjectives", "verbs", "colors and sizes",
             "invented product names"]
V10_AVOID = ["workshop", "fern", "orchid", "cactus", "windowsill", "library closes", "cafe downstairs", "camping stove",
             "gas grill", "tents", "cooler", "folding chairs", "butter", "olive oil", "flour", "golden brown",
             "third floor", "fifth floor", "elevators", "front desk", "bus", "station", "towel", "sunscreen", "pool",
             "umbrella", "hat", "Tuesday to Wednesday", "Friday to Saturday", "eight to nine"]
V10_SYSTEM = """You write training data for a dictation app's voice editing. The user selects some text, then speaks \
an instruction. Write rows as JSON only: {"rows": [...]}, no other text.

Every selection: 2 to 4 complete sentences, 8 to 35 words in all (mostly 11 to 18), everyday made-up content like \
an email, a note, a chat message or a document paragraph. Generic and invented: common first names only, no real \
people, companies, addresses, emails, phone numbers or personal details. Vary sentence shapes and openings; no two \
rows alike.

Every utterance is how a speech recognizer writes what the user said: about half all lowercase with no punctuation \
("oh can you change the blue one to green"), the rest in sentence case with commas and a final period or question \
mark ("Actually, swap Monday for Thursday."). 3 to 12 words. Mix lead-ins (none, "oh", "um", "uh", "actually", \
"can you", "could you", "please", "okay", "wait", "sorry"), and now and then a tail ("please", "instead", "thanks"). \
Numbers in the utterance are said as words ("fifteen", "four thirty") unless a recognizer would write digits."""
V10_CHANGE = """Write {n} rows. Each utterance changes one word or short phrase X of its selection to Y. Phrasings, \
spread evenly: "change X to Y", "change X into Y", "replace X with Y", "swap X for Y", "swap X with Y", "X should \
be Y", "X should say Y", and "the word X" inside any of them ("change the word X to Y"); a few past-tense \
recognizer slips ("changed X to Y", "replaced X with Y"). X and Y are one or two words each, sometimes with their \
article ("the red folder" to "the blue folder"). This call's topics: {topics}. This call's X and Y: mostly {kinds}, \
and some of anything else.

Rules:
- "x_selection" is X exactly as it is written in the selection, and it occurs there exactly once as a whole word \
or phrase. Y is not already in the selection.
- Swapping in Y must keep the sentence correct with nothing else touched (a/an, singular/plural, verb agreement).
- "y_written": Y as it must appear in the selection, in the selection's style (capitalized for a name, digits if \
the selection writes that number in digits). The new text is the selection with x_selection replaced by \
y_written; a capital at the start of a sentence stays.
- About 1 row in 4 (exactly {misheard} of these {n}): X as said is a near miss of x_selection, as a recognizer \
mishears it, and that exact form is not in the selection. Spread over: a different inflection ("meeting" for \
"meetings", "book" for "booked"), a compound split or joined ("week end" for "weekend", "lunchbreak" for \
"lunch break"), and a sound-alike or misspelled name or word ("Katie" for "Kaity", "serial" for "cereal"). Y \
is then said in X's form as heard, and y_written fits the selection ("change the meeting to call" over \
"meetings" → "calls").
- Don't use these words or phrases: {avoid}.

Each row: {{"selection": "...", "utterance": "...", "x_selection": "...", "x_said": "X as in the utterance", \
"y_said": "Y as in the utterance", "y_written": "...", "misheard": "inflection" | "compound" | "soundalike" | null}}"""
V10_WHOLE = """Write {n} rows where the utterance is about the WHOLE selection, not one word in it, though it uses \
the same verbs. About half transform the selection: "change this to formal", "change it to sound friendlier", \
"change this into bullet points", "change this to a numbered list", "change it to all caps", "change this to \
Spanish", "this should be shorter", "it should be more polite", "swap this to a casual tone". The other half give \
new text to put in its place: "replace this with see you on the sixth", "change this to thanks for coming", "swap \
it for the meeting is canceled", "replace all of it with call me when you land", "change the whole thing to happy \
birthday Sam". Use "this", "it", "that", "all of it", "the whole thing" or "everything" for the selection. \
Topics: {topics}. Don't use these words or phrases: {avoid}.

Each row: {{"selection": "...", "utterance": "...", "expect": "edit" | "replace", "new_text": "for replace: the \
new text as it should be written, cleaned up (sentence case, punctuation); for edit: null"}}"""


def claude_json(system, user, usage=None):
    """One `claude -p` call (no tools, MCP, CLAUDE.md or session, as ClaudeTeacher.swift does): the reply's JSON object.
    `usage`, a dict, gets the call's token counts, cost and sizes."""
    env = {k: v for k, v in os.environ.items() if k not in ("CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT")}
    with tempfile.TemporaryDirectory() as d:
        p = subprocess.run(["claude", "-p", "--model", os.environ.get("CLAUDE_MODEL", "claude-opus-5-5"), "--safe-mode",
                            "--tools", "", "--strict-mcp-config", "--no-session-persistence", "--output-format", "json",
                            "--system-prompt", system]
                           + (["--effort", os.environ["CC_EFFORT"]] if os.environ.get("CC_EFFORT") else []),  # claude4
                           input=user, capture_output=True, text=True, cwd=d, env=env, timeout=1200)
    res = json.loads(p.stdout or "{}")
    if p.returncode or res.get("is_error") or "result" not in res:
        raise RuntimeError(f"claude exit {p.returncode}: {(res.get('result') or p.stderr)[:300]}")
    if usage is not None:
        u = res.get("usage") or {}
        usage.update(input=u.get("input_tokens", 0), output=u.get("output_tokens", 0),
                     cached=u.get("cache_read_input_tokens", 0) + u.get("cache_creation_input_tokens", 0),
                     usd=res.get("total_cost_usd", 0), system_chars=len(system), user_chars=len(user),
                     reply_chars=len(res["result"]))
    return json.loads(re.search(r"\{.*\}", res["result"], re.S).group(0))


def v10_prompt(kind, k):
    r = R(f"v10-{kind}-{k}")
    topics = ", ".join(r.sample(V10_TOPICS, 3))
    if kind == "whole":
        return V10_WHOLE.format(n=V10_ROWS, topics=topics, avoid=", ".join(V10_AVOID))
    kinds = ", ".join(V10_KINDS[(k + j) % len(V10_KINDS)] for j in (0, 1, 5))
    return V10_CHANGE.format(n=V10_ROWS, topics=topics, kinds=kinds, misheard=V10_ROWS // 4, avoid=", ".join(V10_AVOID))


def write10():
    """Claude writes the v10 rows, 4 calls at a time; each call's file is kept, so only missing ones are made."""
    from concurrent.futures import ThreadPoolExecutor
    import time
    todo = [(kind, k) for kind, n in V10_CALLS.items() for k in range(n) if not (OUT10 / "write" / f"{kind}-{k:02}.json").exists()]
    def one(job):
        for attempt in range(3):
            try:
                rows = claude_json(V10_SYSTEM, v10_prompt(*job))["rows"]
                write(OUT10 / "write" / f"{job[0]}-{job[1]:02}.json", rows)
                return
            except (RuntimeError, ValueError, KeyError, AttributeError, subprocess.TimeoutExpired) as e:
                print(f"write10 {job}: try {attempt + 1}: {e}", file=sys.stderr)
        raise SystemExit(f"write10 {job}: no rows")
    t = time.time()
    with ThreadPoolExecutor(4) as ex:
        list(ex.map(one, todo))
    print(f"write10: {len(todo)} claude calls in {time.time() - t:.0f} s", file=sys.stderr)


def v10_span(sel, x):
    """The one whole-word, case-insensitive match of x in sel, or None (none, or more than one)."""
    ms = list(re.finditer(rf"(?<![\w']){re.escape(x)}(?![\w'])", sel, re.I)) if x else []
    return ms[0] if len(ms) == 1 else None


def v10_rule(kind, row):
    """A written row's checked shape (the teacher's input `rule`), or None if it breaks the brief."""
    sel, t = (row.get("selection") or "").strip(), (row.get("utterance") or "").strip()
    if not (8 <= len(sel.split()) <= 35 and len(re.findall(r"[.!?](?:\s|$)", sel)) >= 2 and 2 <= len(t.split()) <= 14):
        return None
    if kind == "whole":
        exp, new = row.get("expect"), (row.get("new_text") or "").strip()
        return {"kind": "whole", "expect": exp, "new": new} if exp == "edit" or exp == "replace" and new else None
    x, xs, ys, y = (row.get(k) or "" for k in ("x_selection", "x_said", "y_said", "y_written"))
    heard, low = W.words(t), t.lower()
    if not (v10_span(sel, x) and x in sel and y and not v10_span(sel, y) and y.lower() != x.lower()
            and xs.lower() in low and ys.lower() in low and W.words(xs) and set(W.words(ys)) <= set(heard)):
        return None
    # Said otherwise: misheard (that form not in the selection), or a number said as words ("four thirty" for 4:30).
    misheard = row.get("misheard") if xs.lower() != x.lower() else None
    if xs.lower() != x.lower() and (v10_span(sel, xs) or not misheard and not re.search(r"\d", x)):
        return None
    return {"kind": "change", "x": x, "y": y, "misheard": misheard}


def teach10():
    """OUT10/teach.jsonl: the written rows that keep to the brief and share nothing with a bench or held-out case."""
    r, checker, out, seen, dropped = R("v10-ctx"), Checker(), [], set(), Counter()
    for f in sorted((OUT10 / "write").glob("*.json")):
        kind = f.name.split("-")[0]
        for row in jl(f):
            rule = v10_rule(kind, row)
            cat = "e-change-whole" if kind == "whole" else "e-change-misheard" if rule and rule["misheard"] else "e-change-word"
            it = {"id": f"{cat}-{len(out)}", "cat": cat, "transcript": (row.get("utterance") or "").strip(),
                  "selection": (row.get("selection") or "").strip(), "context": edit_ctx(r), "rule": rule}
            why = ("brief" if not rule else "duplicate" if (it["transcript"], it["selection"]) in seen
                   else "contaminated" if checker.reason(it) else None)
            if why:
                dropped[why] += 1
                continue
            seen.add((it["transcript"], it["selection"]))
            out.append(it)
    write(OUT10 / "teach.jsonl", out)
    print(f"teach10: {dict(Counter(it['cat'] for it in out))}; dropped {dict(dropped)}", file=sys.stderr)


def v10_target(it, reply):
    """The teacher's reply as a target, or None. Change rows: the selection byte for byte apart from X's span, which
    holds the written Y (any case), as a correct. Whole rows: the expected action, not the selection and not the
    instruction; a replace says the written new text. Never vocabulary or remember."""
    m = re.search(r"\{.*\}", reply or "", re.S)
    try:
        j = json.loads(m.group(0)) if m else {}
    except json.JSONDecodeError:
        return None
    text, act, sel, rule = j.get("text") or "", j.get("action"), it["selection"], it["rule"]
    if j.get("vocabulary") or j.get("remember") or not text.strip() or text == sel or W.words(text) == W.words(it["transcript"]):
        return None
    if rule["kind"] == "change":
        i, k = v10_span(sel, rule["x"]).span()
        tail = len(sel) - k
        # Claude on E4B's prompt labels these "edit"; the text is what counts, and the target says correct (#155).
        ok = (act in ("correct", "edit") and len(text) >= i + tail and text.startswith(sel[:i]) and text.endswith(sel[k:])
              and text[i:len(text) - tail].lower() == rule["y"].lower())
        return ej("correct", text) if ok else None
    if act != rule["expect"] or re.match(r"(change|replace|swap)\b", text, re.I):
        return None
    if act == "replace" and W.words(text) != W.words(rule["new"]):
        return None
    return ej(act, text) if act == "replace" or 0.3 <= len(text) / len(sel) <= 3 else None


def check_v10():
    """`gen.py check`: v10_target keeps a one-span change and a whole-selection edit, and drops echoes and splices."""
    sel = "The fair opens on Monday. Bring two chairs and a blanket."
    it = {"selection": sel, "transcript": "oh change monday to friday",
          "rule": v10_rule("change", {"selection": sel, "utterance": "oh change monday to friday", "x_selection": "Monday",
                                      "x_said": "monday", "y_said": "friday", "y_written": "Friday"})}
    good = sel.replace("Monday", "Friday")
    assert v10_target(it, ej("correct", good)) == ej("correct", good)
    assert v10_target(it, ej("edit", good)) == ej("correct", good)
    for bad in [ej("correct", "Change Monday to Friday."), ej("correct", "Friday"), ej("replace", good),
                ej("correct", good.replace("two", "three")), ej("correct", good + " "), ej("correct", good, {"text": "Friday", "aliases": ["monday"]})]:
        assert v10_target(it, bad) is None, bad
    mis = {"selection": "We booked the meetings for noon. Lunch is after.", "utterance": "change the meeting to call",
           "x_selection": "meetings", "x_said": "meeting", "y_said": "call", "y_written": "calls", "misheard": "inflection"}
    assert v10_rule("change", mis)["misheard"] == "inflection"
    assert v10_rule("change", mis | {"x_said": "meetings", "utterance": "change the meetings to call"})["misheard"] is None
    assert v10_rule("change", mis | {"selection": "We booked the meetings for noon. The meeting runs late."}) is None
    whole = {"selection": sel, "transcript": "change this to formal", "rule": {"kind": "whole", "expect": "edit", "new": ""}}
    assert v10_target(whole, ej("edit", "The fair will open on Monday. Please bring two chairs and a blanket."))
    assert v10_target(whole, ej("correct", sel.replace("Monday", "formal"))) is None
    assert v10_target(whole, ej("edit", "Change this to formal.")) is None
    print("v10 check ok")


# ---------- E4B, an adapter per cleanup level (#156) ----------
# #96's plan: Verbatim skips the model; Clean and Polished each get their own LoRA on base E4B, swapped by the app.
# One adapter for all levels (v9) leaked Verbatim and Polished into Clean, so each level's set is built apart, in
# LEVEL_OUT[level], and fails on any row of another level: an item's `cleanup` (absent = clean) at build, the
# rendered prompt's level tag or level rules at split.
# Clean is build7's items with one change: v6's teacher inputs (tone, translate and rephrase edits, d-teach-runon)
# are answered by Claude (#133: `PoptalkDatagen pipeline --model claude-cli:…`, on E4B's Clean prompts) instead of
# by E4B, which as the student would learn its own replies. Rows render with the prompts the app sends any adapter,
# Prompts.dictationSystem / editSystem (an adapter's id is not ModelSettings.e4b, so it never gets E4B's GEPA
# prompts), as v7's do: the bench against v7 then differs only in base and teacher.

LEVEL_OUT = {"clean": OUT / "e4b-clean"}


def level_of(it):
    return it.get("cleanup") or "clean"


def level_only(items, level):
    """`items`, all of `level`; fails on any other level's row (#156)."""
    other = Counter(level_of(it) for it in items if level_of(it) != level)
    assert not other, f"{level} set has other levels' rows: {dict(other)}"
    return items


def level_leak(row, level):
    """Why a rendered row isn't a plain `level` prompt, or None. Clean has no `<style cleanup=…/>` tag and no
    E4B level rules ("Cleanup level: …"); another level has its own tag."""
    text = "\n".join(m["content"] for m in row["messages"] if m["role"] != "assistant")
    tags = set(re.findall(r'<style cleanup="(\w+)"/>', text)) | ({"rules"} if "Cleanup level:" in text else set())
    want = set() if level == "clean" else {level}
    return f"level marks {sorted(tags)}" if tags - want or want - tags else None


def check_levels156():
    """`gen.py check`: a per-level set rejects other levels' items and rendered rows."""
    clean = {"id": "a", "cat": "d-x", "transcript": "hi"}
    assert level_only([clean, clean | {"cleanup": "clean"}], "clean")
    for bad in [clean | {"cleanup": "polished"}, clean | {"cleanup": "verbatim"}]:
        try:
            level_only([clean, bad], "clean")
            raise SystemExit(f"level_only kept {bad}")
        except AssertionError:
            pass
    row = lambda user, system="You clean up dictated speech.": {"messages": [
        {"role": "system", "content": system}, {"role": "user", "content": user}, {"role": "assistant", "content": "Hi."}]}
    assert level_leak(row("<screen></screen>\n<transcript>hi</transcript>"), "clean") is None
    assert level_leak(row('<style cleanup="polished"/>\n<transcript>hi</transcript>'), "clean")
    assert level_leak(row("<transcript>hi</transcript>", "Rules.\n\nCleanup level: <style cleanup=\"verbatim\"/> is set."), "clean")
    assert level_leak(row('<style cleanup="polished"/>\n<transcript>hi</transcript>'), "polished") is None
    print("levels156 check ok")


# ---------- E4B Clean, all Claude-written (#156) ----------
# e4b-clean-claude: every row of e4b-clean rewritten by Claude, inputs and targets both, in its mix: per category the
# same count, screen-length mix (none, short, long) and vocabulary share. That replaces the 14,638 template, pool and
# audio rows (build7's, none Claude-written) and the template inputs of the 1,126 Claude-taught rows (tone, translate,
# rephrase, run-ons). Three stages, as v10:
#   write-cc  Claude writes rows (OUTCC/write/<cat>-<bucket>-NN.json, one per call: a rerun is free) from a note per
#             category and 3 v7 rows of it as behaviour examples, never as wording. CC_DRY=1: each category's first call.
#   teach-cc  → OUTCC/teach.jsonl: the rows that keep the brief, deduped, not contaminated; the writer's target as `rule`
#   build-cc  `PoptalkDatagen pipeline --model claude-cli:…` answers them (E4B's Clean prompts, the app's guards);
#             cc_target keeps a reply that agrees with the writer: a dictation's words, an edit's action and text. So
#             two Claude calls agree on every target. Each category is capped at v7's count.
# The *-audio rows were Parakeet on `say`; here Claude writes the recognizer's transcript (no speech run: no GPU).
# e4b-clean-claude2 (this code; e4b-clean-claude is commit df58c77's): the teacher answers on the prompts the adapters
# train and run on (`--prompts default`), so no category takes the writer's target; every category is topped up to
# e4b-clean's count (split caps it there after its pre-pass check, build-cc keeps CC_SLACK more for that); and the
# bench's weak areas get families of their own (CC_GAP_SPEC). It starts from e4b-clean-claude's writer files.

OUTCC = OUT / "e4b-clean-claude2"
CC_FREE = {"e-tone", "e-translate", "e-rephrase"}  # free-form rewrites: the teacher's text, through teacher_target
CC_OVER = 1.25  # rows written per row kept; the dry run (2026-11-29) dropped 9% overall, up to 36% (CC_OVER_CAT)
CC_OVER_CAT = {"e-correct-spelled": 1.8} | dict.fromkeys(["d-cancel", "d-correction-m6", "d-correction-text", "d-multi-text",
                                                           "d-restate", "e-insert-after"], 1.45)
# claude2 top-ups, from e4b-clean-claude's shortfalls: d-keep-marks lost half at split's pre-pass check, d-v8-short to
# duplicates; the rest to the teacher's checks.
CC_OVER_CAT |= {"d-keep-marks": 4.3, "d-v8-short": 1.6, "e-shorter": 1.65, "e-translate": 1.55, "e-bullets": 1.55,
                "e-replace-tense": 1.65, "d-as-said": 1.4, "d-num": 1.55, "d-numgroup": 1.5, "d-v8-names": 1.4,
                # and from the first default-prompt teacher pass (2026-11-30), where agreement fell
                "d-cancel": 1.85, "d-instead": 2.2, "d-keep-opener": 1.45, "d-multi-screen": 1.35, "d-mutated": 1.35,
                "d-v8-long": 1.35, "e-insert-before": 1.9, "e-replace": 1.4, "e-replace-bare": 2.0, "e-tone": 1.3}
CC_TARGET = {"d-list": 200}  # over e4b-clean's count: spoken lists are a weak area (claude2)
CC_SLACK = 1.3  # build-cc keeps this many times the target, so split's pre-pass drops still leave the target
CC_SLACK_CAT = {"d-keep-marks": 3.5}  # its split drops two rows in three (the teacher writes marks the pre-pass left as words)
CC_BATCH = {"none": 25, "short": 14, "long": 6}
CC_DIGITS = {"d-numgroup"}  # digits by context: the teacher's must have the writer's digit groups
# Kept as said (the user's verbatim rule), where the default prompt lets the teacher tidy them: the writer's target when
# it uses only the transcript's words and the teacher's differs in at most 3 words.
CC_AS_SAID = {"d-article-keep", "d-homophone-keep"}
CC_LABELS = {"Replaced": "replace", "Corrected": "correct", "Edited": "edit", "insertBefore": "insertBefore",
             "insertAfter": "insertAfter"}
NAMES = "people's names misheard by the recognizer (split, respelled, sound-alike words)"
CC_NOTES = {
    "d-as-said": "nonstandard or ungrammatical speech (\"he don't\", \"them boxes\", \"we was\") kept exactly as said: "
                 "no grammar fixes; only fillers and self-corrections go, punctuation and capitals added",
    "d-cancel": "a sentence cancelled by \"scratch that\", \"forget it\", \"never mind\", \"delete that\": the cancelled "
                "sentence and the cue go, the rest stays",
    "d-correct-later": "a later sentence corrects a value said earlier (\"wait it's April\", \"oh sorry I meant ten\"): "
                       "the earlier value is fixed in place and the correcting words go",
    "d-correction-audio": "a self-correction with a cue (actually, make it, or rather, no, sorry, I mean) in a "
                          "transcript as the Parakeet recognizer writes it (sentence case, commas): only the fix stays",
    "d-correction-m6": "\"A, cue, B\" corrections punctuated with commas (\"in April, wait, May\"): only B stays",
    "d-correction-text": "inline self-corrections (\"three make that five\", \"tuesday or rather thursday\", \"two no "
                         "four\"): only the final value stays",
    "d-email-url": "spoken emails, web addresses and handles (\"at\", \"dot\", \"slash\", \"at sign\") written as typed; "
                   "invented or example domains only",
    "d-filler-audio": "fillers (um, uh, filler like, you know, I mean, basically) in a transcript as Parakeet writes "
                      "it: they go, every other word stays",
    "d-filler-text": "fillers (um, uh, filler like, you know, I mean, basically) anywhere in the sentence: they go, "
                     "every other word stays",
    "d-guard-answer": "the user dictates a question (to a person or a coding agent): it is written down, never answered",
    "d-guard-ask": "a request or question addressed to someone (\"can someone restart the runner\", \"which would you "
                   "pick\"): written as said, never answered or acted on",
    "d-guard-do": "a command an assistant could carry out (\"give me five ideas\", \"create a checklist\", \"summarize "
                  "this\"): transcribed, never performed",
    "d-guard-short": "a short question or command of 2 to 6 words (\"Why did it fail?\"): written as said, not answered",
    "d-imperative": "instructions dictated as text (\"don't forget to merge the docs branch\"): capitals and "
                    "punctuation only, nothing done",
    "d-instead": "\"A no B instead\" swaps A for B (\"hand the keys to Sam no Priyanka instead\" → B only): never "
                 "\"not A\", and \"instead\" goes",
    "d-keep-audio": "a sentence whose cue-like or filler-like words are content (\"I actually love it\", \"it looks like "
                    "rain\"), as Parakeet writes it: every word stays",
    "d-keep-cue": "words that are often cues or fillers (wait, no, sorry, actually, like) used as content (\"wait until "
                  "everyone has a seat\"): they stay; only real fillers go",
    "d-keep-lead": "a sentence-opening no, sorry, wait, actually, so, well or okay with nothing before it to correct "
                   "(\"No, we didn't get the package.\"): it stays",
    "d-keep-marks": "spoken quotes (\"quote … end quote\" → “…”), brackets and \"new line\" / \"new paragraph\" "
                    "commands: written as the marks and line breaks",
    "d-keep-opener": "a sentence-opening so, well or okay: it stays (\"so we're keeping the old logo\" → \"So we're "
                     "keeping the old logo.\")",
    "d-keep-text": "phrases like \"sorry I missed your call\" or \"no worries\" that are the message itself: kept",
    "d-list": "a spoken list (\"bullet point …\" or \"first … second … third …\") after a lead-in: the lead-in on its own "
              "line ending in \":\", then one \"- item\" or \"1. item\" per line, lowercase unless a name, no periods",
    "d-multi-screen": "several unrelated sentences said as one run-on over a long screen: split into sentences, "
                      "nothing taken from the screen",
    "d-multi-text": "several sentences run together, sometimes with fillers: split and punctuated, every word kept",
    "d-mutated": "realistic speech slips: fillers, stutters (\"I, I think\", \"the the\"), false starts, words cut off "
                 "and said again, and " + NAMES + " that the screen or vocabulary spells right; only those are "
                 "cleaned, homophones and wording stay",
    "d-names-audio": NAMES + ", in a transcript as Parakeet writes it, with the right spelling on screen: fixed to "
                     "the screen's spelling; names not on screen stay as heard",
    "d-names-text": NAMES + ", lowercase transcript, with the right spelling on screen (people, companies, products, "
                    "projects): fixed to the screen's spelling; names not on screen stay as heard",
    "d-names-vocab": NAMES + " whose right spelling is in the vocabulary list (the screen is unrelated): fixed to the "
                     "vocabulary's spelling",
    "d-no-echo": "a plain sentence over a screen full of look-alike names and terms: nothing changes toward the screen",
    "d-no-list": "a sentence that joins a few things with \"and\" but is not a list: it stays one sentence",
    "d-num": "numbers, dates and times kept as said in words (\"nine am on monday\" → \"nine am on Monday\")",
    "d-numgroup": "numbers said in digit groups (\"four forty six signatures\", \"twenty twenty seven\", \"oh seven\", "
                  "codes, room numbers, prices, times like \"three fifteen\"): written as digits where the context "
                  "means a number (\"446 signatures\", \"2027\", \"3:15\"); the rest as said",
    "d-question-audio": "a question or request to an assistant, as Parakeet writes it: written down as a question or "
                        "request, never answered",
    "d-question-text": "a question or request, lowercase transcript: written with \"?\" when it is a question, never "
                       "answered",
    "d-restate": "the same sentence said twice with one change and no cue (\"call you at nine. call you at noon.\"): "
                 "only the second stays",
    "d-short-sidebar": "a short dictation (1 to 8 words) over a long terminal screen with a sidebar or split panes: "
                       "written as said, nothing from the screen",
    "d-spelled": "a name followed by its spelling (\"linnea L I N N E A\", hyphenated or spaced letters): the "
                 "spelled word once",
    "d-terminal": "short replies to a coding agent over its terminal (\"Not yet.\", \"Stop.\", \"Try again.\"): as said",
    "d-teach-runon": "2 to 4 sentences said as one run-on, the stops dropped or left as commas, sometimes with an "
                     "uh or um: split into sentences and punctuated, every other word kept",
    "e-tone": "a tone change (more formal, friendlier, more polite, more casual, warmer, more direct): \"edit\", the "
              "selection rewritten in that tone, its facts, nouns and names kept",
    "e-translate": "translate the selection into another language (Spanish, French, German, Italian, Portuguese, "
                   "Japanese, Chinese, Korean and others): \"edit\", the translation, names kept as written",
    "e-rephrase": "rephrase, reword or say it another way: \"edit\", the same meaning, facts and names in new wording",
    "d-terminal-names": "code identifiers said as words (\"load batch\", \"parse layout\") that the terminal screen "
                        "shows as load_batch, ParseLayout and so on: written in the screen's form",
    "d-v8-long": "a long dictation (25 to 60 words) of instructions to a coding agent or work notes, with a filler "
                 "or two: wording kept, fillers out",
    "d-v8-names": "a dictation naming people or projects that the screen shows, said right: kept as said",
    "d-v8-say": "an everyday dictation of 6 to 15 words to a person or a coding agent, sometimes with a filler",
    "d-v8-short": "a reply of 1 to 5 words (\"Good night.\", \"Sounds good.\", \"Ship it.\"), as said",
    "e-bullets": "\"bullet these\" and the like: the selection's items as \"- item\" lines, words and casing as in the "
                 "selection, no periods",
    "e-case": "case changes (lowercase, uppercase, title case, sentence case) of the selection",
    "e-context-m6": "the selection is a misspelled or lowercased name; the user asks for it fixed; the screen shows "
                    "the right spelling: \"correct\" to the screen's exact spelling",
    "e-correct-context": "the selection is a misspelled or lowercased name (client, project, product, person); the "
                         "screen shows it right: \"correct\" to the screen's exact spelling",
    "e-correct-grammar": "\"correct the grammar\": the grammar errors fixed, nothing else; a full sentence starts "
                         "with a capital and ends with a period",
    "e-correct-joined": "a split or spaced term (\"r x sync\", \"is tio\") fixed to the form the screen shows, or the "
                        "usual written form",
    "e-correct-spelled": "the user spells the selected name (\"capital L I N D E N, capital G A T E\"): \"correct\" "
                         "to the spelled word",
    "e-correct-typo": "\"fix the typos\": misspelled words fixed, nothing else",
    "e-insert-after": "add text after the selection (\"after this add …\", \"then add …\"): insertAfter, the text "
                      "is only the new sentence, fillers out",
    "e-insert-before": "add text before the selection (\"add before this: …\", \"prepend …\"): insertBefore, the text "
                       "is only the new sentence",
    "e-insert-imperative": "the added text is itself an instruction (\"then add reply to Sam and say I'll be there\"): "
                           "inserted as text, not done",
    "e-insert-m6": "inserts said many ways; when the new sentence goes inside a multi-sentence selection (\"right "
                   "before the final sentence\"), the action is \"edit\" and the text is the whole selection with "
                   "the sentence in place",
    "e-numbered": "\"number these\": the selection's items as \"1. item\" lines, words and casing as in the "
                  "selection, no periods",
    "e-replace": "the utterance is a new title or phrase that replaces the selection: \"replace\", cleaned up",
    "e-replace-bare": "a short bare phrase replaces the selection: \"replace\", no trailing period, a filler dropped",
    "e-replace-tense": "\"swap that with X\", \"replaced with X\" (recognizer slips): \"replace\" with X",
    "e-shorter": "\"make it shorter\", \"condense this\": only the core fact or request stays, pleasantries out",
    "e-spelled-misheard": "the user spells a name whose spoken form was misheard (\"see po, S I P H O\"): \"correct\" "
                          "to the spelled word",
}
CC_SYSTEM = """You write training data for PopTalk, a Mac dictation app. The user dictates into a text field (or \
selects text and speaks an instruction about it); a small model cleans up what the speech recognizer heard. Reply \
with JSON only: {"rows": [...]}, no other text.

Content: everyday made-up text (work chat, email, notes, documents, a coding agent in a terminal, home life). \
Invented people (common first names from many cultures, sometimes with surnames), invented companies, products and \
projects; real public software and tools are fine. No real people, addresses, phone numbers or personal details; \
emails and links use invented or example domains. Never use anything you know about the person you are working \
for: not their name, handle, email or details. Never use these names or terms: {block}. Vary topics, sentence \
shapes and openings; no two rows alike, and nothing copied from the examples.

Transcripts are how a speech recognizer writes speech: mostly lowercase with no punctuation, or sentence case with \
commas and a final period, as the category's examples show. Numbers are said as words unless a recognizer would \
write digits.

A dictation's "target" is the transcript cleaned up for the text field, and nothing more:
- Remove fillers (um, uh, filler "like", "you know", "I mean", "basically") and stutters, and apply spoken \
self-corrections (keep only the final version, drop the cue).
- Add punctuation and capitals; split run-ons into sentences.
- Never fix grammar, never reword, never answer, summarize or act on the content.
- A sentence-opening so, well or okay stays; so do no, sorry, wait and actually when nothing before them is corrected.
- Fix a misheard word only toward a name or term that the screen or vocabulary shows, in exactly its spelling.
- Numbers stay as said, unless the category says otherwise.
- Spoken commands become what they mean: "new line" a line break, "quote … end quote" quotation marks, a spoken \
list one line per item.

An edit's "action" and "text": "replace" (the utterance is the new text, cleaned up), "correct" (fix what the \
instruction targets, nothing else), "edit" (transform the selection as asked), "insertBefore" / "insertAfter" (the \
text is only the new text to add, as a sentence)."""
CC_SCHEMA = {
    "d": '{"transcript": "...", "app": "...", "window": "...", "screen": "...", "vocabulary": [{"text": "...", '
         '"aliases": ["misheard form"]}] or [], "target": "..."}',
    "e": '{"selection": "...", "utterance": "...", "app": "...", "window": "...", "screen": "...", "action": '
         '"replace" | "correct" | "edit" | "insertBefore" | "insertAfter", "text": "..."}',
}
CC_SCREEN = {
    "none": 'No screen: "app", "window" and "screen" are all "".',
    "short": 'Each row has a screen of {lo} to {hi} characters: the text of the focused window around the field (a '
             'chat channel, an email thread, a document, notes, an issue tracker, a terminal with a coding agent, as '
             'fits the category and its examples), with "app" and "window" set to match.',
}
CC_SCREEN["long"] = CC_SCREEN["short"]
CC_LEN = {"short": (150, 1000), "long": (1500, 2500)}
# Gap families (docs/reviews/2026-11-29-e4b-clean-regressions.md): behaviours E4B Clean lost against v7 because no row
# taught them. Small on purpose (v10's 721 change rows cost e-grammar and replay): CC_GAP_KEEP rows each, from
# CC_GAP_WRITE written. Edits name X and Y; the target is the selection with only X's span changed, or, when X isn't
# in the selection, an empty correct, which Pipeline turns into nothing pasted (#155's refusal: `.nothing`).
CC_GAP_KEEP, CC_GAP_WRITE = 80, 130
CHANGE_RE = re.compile(r"^(?:.*?\b(?:change|changed|replace|replaced|swap|swapped)\s+(?:the\s+word\s+)?(.+?)\s+(?:to|with|"
                       r"into|for)|(.+?)\s+should\s+(?:be|say|read))\s+(\S.*)$", re.I | re.S)  # Pipeline.changeParts
CC_GAPS = {
    "e-change-in-passage": ("e", "\"change X to Y\", \"replace X with Y\", \"swap X for Y\", \"change the word X to Y\": "
                            "X is one word or a short phrase that occurs exactly once in a selection of 2 to 4 "
                            "sentences; the result is the whole selection with only X changed to Y, in the selection's "
                            "style (a name capitalized, digits if the selection writes digits), everything else byte "
                            "for byte"),
    "e-should-be-word": ("e", "\"X should be Y\" or \"X should say Y\" where X and Y are ordinary words or numbers, not "
                         "names: a lowercase word, a number word or digits, a time, a price. X occurs exactly once in a "
                         "selection of 2 to 4 sentences; the result is the whole selection with only X changed, and Y "
                         "keeps the passage's casing (lowercase mid-sentence, digits if the selection writes digits)"),
    "e-change-absent": ("e", "\"change X to Y\", \"replace X with Y\", \"swap X for Y\" or \"X should be Y\" where X does "
                        "not occur anywhere in the selection (no other form of it either) and isn't a word for the "
                        "selection itself: there is nothing to change, so x_selection is null"),
    "d-cue-as-words": ("d", "dictations that use \"new paragraph\", \"new line\", \"next line\", \"bullet point\", \"full "
                       "stop\", \"comma\" or \"quote\" as ordinary words in a sentence (\"the new paragraph button is "
                       "greyed out\", \"put a comma after the date\"): kept as words, with no line break or mark, and "
                       "nothing dropped or reworded"),
    "d-homophone-keep": ("d", "homophones kept exactly as said (weather/whether, their/there/they're, to/too/two, "
                         "your/you're, its/it's, then/than, affect/effect, hear/here, whose/who's, by/buy, "
                         "piece/peace): about half the rows use the wrong one for the meaning, as a recognizer heard "
                         "it (\"check weather the trains are running\"), the rest the right one; the target never "
                         "changes them, only fillers and self-corrections go and punctuation and capitals are added"),
}
CC_GAP_SCHEMA = ('{"selection": "...", "utterance": "...", "x_said": "X as in the utterance", "x_selection": "X exactly '
                 'as written in the selection, or null if it isn\'t there", "y_written": "Y as it must appear in the '
                 'selection"}')
# claude2: the areas e4b-clean-claude lost on the bench (from their category names only, not the cases), each with the
# words its target must and must not have (`must_contain`, `must_not_contain`), checked on the teacher's reply.
CC_GAPS |= {
    "d-names-screen-fix": ("d", NAMES + " and product, company and project names misheard the same way, in a dictation "
                           "over a realistic screen (a chat, an email thread, a tracker, a terminal) that shows each "
                           "right spelling once or twice among other names: fixed to exactly the screen's spelling. "
                           "must_contain lists those screen spellings as they appear in the target"),
    "d-lookalike-keep": ("d", "the transcript says an ordinary word or a correctly heard name, and the screen shows a "
                         "look-alike name one or two letters off (a brand like \"Baskit\" when the user says \"basket\", "
                         "a person \"Jonna\" when they say \"Joanna\" about someone else): the word stays exactly as "
                         "said. must_contain is the word as said, must_not_contain the screen's look-alike"),
    "d-cancel-cue": ("d", "a dictation that cancels part of itself with \"never mind\", \"scratch that\", \"forget that\", "
                     "\"cancel that\" or \"delete that\" (the cancelled sentence or clause goes, the cue goes, the rest "
                     "stays word for word; sometimes the cancel comes first and new text follows): must_not_contain a "
                     "word or two that only the cancelled part had"),
    "d-article-keep": ("d", "articles and small words kept exactly as said, even when unusual or nonstandard (\"a hour\", "
                       "\"went to hospital\", \"the both of them\", \"an uniform\", \"in the hospital\", \"on accident\"): "
                       "nothing added, dropped or fixed; only fillers and self-corrections go. must_contain is the "
                       "unusual phrase as said"),
}
# (rows kept, rows written, screen buckets) per gap family; the #156 families: (CC_GAP_KEEP, CC_GAP_WRITE, no screen)
CC_GAP_SPEC = {"d-names-screen-fix": (110, 200, ("short", "long")), "d-lookalike-keep": (80, 150, ("short", "long")),
               "d-cancel-cue": (80, 200, ("none", "short")), "d-article-keep": (80, 130, ("none", "short")),
               "e-change-absent": (80, 170, ("none",))}
CC_GAP_MUST = ', "must_contain": ["..."], "must_not_contain": ["..."]}'


def cc_v7():
    """e4b-clean's rows by category: the counts and examples to replace."""
    by = {}
    for it in jl(LEVEL_OUT["clean"] / "items.jsonl"):
        by.setdefault(it["cat"], []).append(it)
    return by


def cc_kind(by, cat):
    return CC_GAPS[cat][0] if cat in CC_GAPS else "e" if by[cat][0].get("selection") else "d"


def cc_bucket(it):
    n = len((it.get("context") or {}).get("text") or "") + len((it.get("context") or {}).get("ocrText") or "")
    return "none" if n == 0 else "long" if n >= 1500 else "short"


def cc_plan(by):
    """[(cat, bucket, k, rows, vocab rows)]: CC_OVER(_CAT) × v7's count per category, split by v7's screen mix."""
    plan = []
    for cat, rows in sorted(by.items()):
        want = round(CC_TARGET.get(cat, len(rows)) * CC_OVER_CAT.get(cat, CC_OVER))
        mix = Counter(cc_bucket(it) for it in rows)
        vshare = sum(bool(it.get("vocabulary")) for it in rows) / len(rows)
        for b, n in sorted(mix.items(), key=lambda x: -x[1]):
            n = max(1, round(want * n / len(rows)))
            for k in range(-(-n // CC_BATCH[b])):
                m = min(CC_BATCH[b], n - k * CC_BATCH[b])
                plan.append((cat, b, k, m, round(m * vshare)))
    for cat in CC_GAPS:  # the #156 families have no screen: the behaviour is in the words
        _, n, buckets = CC_GAP_SPEC.get(cat, (CC_GAP_KEEP, CC_GAP_WRITE, ("none",)))
        for b in buckets:
            m, size = round(n / len(buckets)), CC_BATCH[b]
            plan += [(cat, b, k, min(size, m - k * size), 0) for k in range(-(-m // size))]
    return plan


def cc_example(it):
    ctx = it.get("context") or {}
    screen = ((ctx.get("ocrText") or "") + "\n" + (ctx.get("text") or "")).strip()
    screen = screen[:300] + (f" …({len(screen)} characters)" if len(screen) > 300 else "")
    base = {"app": ctx.get("appName") or "", "window": ctx.get("windowTitle") or "", "screen": screen}
    if it.get("selection"):
        t = json.loads(it["target"])
        return {"selection": it["selection"], "utterance": it["transcript"]} | base | {"action": t["action"], "text": t["text"]}
    return {"transcript": it["transcript"]} | base | {"vocabulary": [{"text": v["text"], "aliases": v.get("aliases", [])}
                                                       for v in it.get("vocabulary") or []], "target": it["target"]}


def cc_prompt(by, cat, b, k, n, nv):
    r = R(f"cc-{cat}-{b}-{k}")
    kind = cc_kind(by, cat)
    if cat in CC_GAPS:
        schema = (CC_GAP_SCHEMA if kind == "e" else CC_SCHEMA["d"][:-1] + CC_GAP_MUST if cat in CC_GAP_SPEC
                  else CC_SCHEMA["d"])
        lo, hi = CC_LEN.get(b, (0, 0))
        return (f"Category {cat}: {CC_GAPS[cat][1]}.\n\nWrite {n} new rows of this category. Topics for this call: "
                f"{', '.join(r.sample(V10_TOPICS, 3))}, and anything else that fits. Vary the phrasing, the words "
                f"chosen and the sentence shapes.\n{CC_SCREEN[b].format(lo=lo, hi=hi)}"
                + (' "vocabulary" is [].' if kind == "d" else "") + f"\n\nEach row: {schema}")
    screen = CC_SCREEN[b].format(lo=CC_LEN.get(b, (0, 0))[0], hi=CC_LEN.get(b, (0, 0))[1])
    vocab = (f' {nv} of the rows also have a "vocabulary" list of 3 to 8 saved terms (names, products, jargon), each with '
             f'"aliases" it is misheard as, or []; the other rows have [].' if nv else ' "vocabulary" is [].' if kind == "d" else "")
    ex = "\n".join(json.dumps(cc_example(it), ensure_ascii=False) for it in r.sample(by[cat], min(3, len(by[cat]))))
    return (f"Category {cat}: {CC_NOTES[cat]}.\n\nWrite {n} new rows of this category. Topics for this call: "
            f"{', '.join(r.sample(V10_TOPICS, 3))}, and anything else that fits.\n{screen}{vocab}\n\n"
            f"Rows of this category from an older data set, to show the behaviour only (don't reuse their wording, "
            f"names, topics or screens):\n{ex}\n\nEach row: {CC_SCHEMA[kind]}")


def write_cc():
    """Claude writes the rows, CC_JOBS calls at a time (default 6); each call's file is kept, so only missing ones are
    made. CC_DRY=1: only each category's first call."""
    by = cc_v7()
    plan = cc_plan(by)
    if os.environ.get("CC_DRY"):
        plan = [p for p in plan if p[2] == 0 and p[1] == max(Counter(cc_bucket(it) for it in by[p[0]]).items(), key=lambda x: x[1])[0]]
    cc_write(OUTCC, plan, lambda p: cc_prompt(by, *p))


def cc_write(out, plan, prompt):
    """The writer calls of `plan` ([(cat, bucket, k, rows, …)]) not made yet, each one's rows in
    out/write/<cat>-<bucket>-NN.json and its token counts in out/write/usage.jsonl."""
    from concurrent.futures import ThreadPoolExecutor
    import time
    from contamination import BLOCK
    path = lambda p: out / "write" / f"{p[0]}-{p[1]}-{p[2]:02}.json"
    todo = [p for p in plan if not path(p).exists()]
    print(f"write-cc: {len(plan)} calls planned for {sum(p[3] for p in plan)} rows, {len(todo)} to make", file=sys.stderr)
    system = CC_SYSTEM.replace("{block}", ", ".join(BLOCK))
    stop = []  # a usage or rate limit: no new calls, and the run ends non-zero (the files made so far are kept)
    def one(p):
        for attempt in range(2):
            if stop:
                return
            try:
                u = {}
                rows = claude_json(system, prompt(p), u)["rows"]
                write(path(p), rows)
                with open(out / "write" / "usage.jsonl", "a") as f:
                    f.write(json.dumps({"call": path(p).stem, "rows": p[3]} | u) + "\n")
                return
            except (RuntimeError, ValueError, KeyError, AttributeError, subprocess.TimeoutExpired) as e:
                print(f"write-cc {p[:3]}: try {attempt + 1}: {e}", file=sys.stderr)
                if isinstance(e, RuntimeError) and re.search(r"rate.?limit|usage limit|limit reached|\b429\b|overloaded|quota", str(e), re.I):
                    stop.append(str(e))
        print(f"write-cc {p[:3]}: no rows", file=sys.stderr)
    t = time.time()
    with ThreadPoolExecutor(int(os.environ.get("CC_JOBS", "6"))) as ex:
        list(ex.map(one, todo))
    left = sum(not path(p).exists() for p in plan)
    print(f"write-cc: {len(todo)} calls tried in {time.time() - t:.0f} s; {len(plan) - left}/{len(plan)} done", file=sys.stderr)
    if stop:
        raise SystemExit(f"write-cc stopped on a limit ({stop[0][:200]}): {left} calls left; rerun to resume")


def cc_item(cat, kind, b, row, k):
    """A written row as a teacher input (the writer's answer as `rule`), or None if it breaks the brief."""
    s = lambda key: row.get(key).strip() if isinstance(row.get(key), str) else ""
    screen, app, win = s("screen"), s("app"), s("window")
    lo, hi = CC_LEN.get(b, (0, 0))
    if (b == "none") != (not screen) or screen and not lo * 0.6 <= len(screen) <= hi * 1.5:
        return None
    ctx = {"appName": app, "windowTitle": win, "text": screen} if screen or app else {}
    it = {"id": f"{cat}-cc-{k}", "cat": cat, "context": ctx}
    if kind == "e" and cat in CC_GAPS:  # X and Y: the rule is the selection with X's span changed, or "" when absent
        sel, t, xs, x, y = s("selection"), s("utterance"), s("x_said"), s("x_selection"), s("y_written")
        m = CHANGE_RE.match(t)
        said_x = m and (m.group(1) or m.group(2) or "").strip()
        passage = len(re.findall(r"[.!?](?:\s|$)", sel)) >= 2  # an absent X refuses over any selection
        if not sel or not passage and cat != "e-change-absent" or not m or not xs or xs.lower() not in said_x.lower():
            return None
        if cat == "e-change-absent":
            return None if x or v10_span(sel, xs) or xs.lower() in sel.lower() else it | {
                "transcript": t, "selection": sel, "rule": {"action": "correct", "text": ""}}
        span = v10_span(sel, x)
        if not span or not y or v10_span(sel, y) or y.lower() == x.lower():
            return None
        i, j = span.span()
        if cat == "e-should-be-word" and y[0].isupper() and not re.search(r"(?:^|[.!?]\s+)$", sel[:i]):
            return None  # a capital mid-sentence: the case this family is for
        return it | {"transcript": t, "selection": sel, "rule": {"action": "correct", "text": sel[:i] + y + sel[j:]}}
    if kind == "e":
        sel, t, act, text = s("selection"), s("utterance"), s("action"), row.get("text") if isinstance(row.get("text"), str) else ""
        if not sel or not t or act not in ("replace", "correct", "edit", "insertBefore", "insertAfter") or not text.strip():
            return None
        return it | {"transcript": t, "selection": sel, "rule": {"action": act, "text": text}}
    t, y = s("transcript"), s("target")
    vocab = [{"text": v["text"].strip(), "aliases": [a for a in v.get("aliases") or [] if isinstance(a, str)]}
             for v in row.get("vocabulary") or [] if isinstance(v, dict) and isinstance(v.get("text"), str) and v["text"].strip()]
    if not t or not y or len(t) > 800:
        return None
    rule = {"target": y}
    if cat in CC_GAP_SPEC:  # the words the target must and must not have, checked here on the writer's and later the teacher's
        terms = lambda k: [w.strip() for w in row.get(k) or [] if isinstance(w, str) and w.strip()]
        must, must_not = terms("must_contain"), terms("must_not_contain")
        has = lambda text, w: re.search(rf"(?<!\w){re.escape(w)}(?!\w)", text, re.I)
        seen = screen + " " + " ".join(v["text"] for v in vocab)
        if (not must and cat != "d-cancel-cue" or not must_not and cat in ("d-lookalike-keep", "d-cancel-cue")
                or not all(has(y, w) for w in must) or any(has(y, w) for w in must_not)
                or cat == "d-names-screen-fix" and not all(w in seen and w not in t for w in must)
                or cat == "d-lookalike-keep" and not (all(has(t, w) for w in must) and all(w in seen for w in must_not))
                or cat == "d-cancel-cue" and not all(has(t, w) for w in must + must_not)
                or cat == "d-article-keep" and not all(has(t, w) for w in must)):  # its must_not is the fix it must not make
            return None
        rule |= {"must": must, "must_not": must_not}
    return it | {"transcript": t, "rule": rule} | ({"vocabulary": vocab} if vocab else {})


def cc_personal(strict=False):
    """A regex for the person running this: `claude -p` sees their profile, and the writer has put their name into
    screens. Taken from git config and CC_PERSONAL (comma-separated), never written in the repo. `strict` (v12): every
    word of the name, and terms down to 3 letters (a short surname)."""
    git = lambda k: subprocess.run(["git", "config", k], capture_output=True, text=True).stdout.strip()
    name, email = git("user.name").lower(), git("user.email").lower()
    terms = {t for t in os.environ.get("CC_PERSONAL", "").lower().split(",") if t.strip()}
    for w in name.split():
        if "-" in w or strict:
            terms |= {w, w.replace("-", ""), w.replace("-", " ")}
    if len(name.split()) > 1:
        terms |= {name, name.replace("-", "")}
    if email:
        terms |= {email, email.split("@")[0]}
    terms = {t.strip() for t in terms if len(t.strip()) >= (3 if strict else 4)}
    return re.compile("|".join(rf"(?<!\w){re.escape(t)}(?!\w)" for t in sorted(terms)), re.I) if terms else None


def cc_text(o):
    """Every string in `o`, joined: JSON escapes such as \\n would hide a word from a (?<!\\w) match."""
    return (" ".join(map(cc_text, o.values())) if isinstance(o, dict) else " ".join(map(cc_text, o))
            if isinstance(o, list) else o if isinstance(o, str) else "")


def teach_cc():
    """OUTCC/teach.jsonl: the written rows that keep the brief, deduped, sharing nothing with a bench or held-out case.
    Drops per category go to OUTCC/teach_stats.json."""
    by, checker, out, seen, personal = cc_v7(), Checker(), [], set(), cc_personal()
    stats = {}
    for f in sorted((OUTCC / "write").glob("*.json")):
        cat, b, _ = f.stem.rsplit("-", 2)
        kind = cc_kind(by, cat)
        st = stats.setdefault(cat, Counter())
        for row in jl(f):
            st["written"] += 1
            it = cc_item(cat, kind, b, row if isinstance(row, dict) else {}, st["written"])
            if not it:
                st["brief"] += 1
                continue
            if personal and personal.search(cc_text(row)):
                st["personal"] += 1
                continue
            key = (it["transcript"].lower(), (it.get("selection") or "").lower(), it["context"].get("text", ""))  # a short reply recurs over new screens, as in v7
            if key in seen:
                st["duplicate"] += 1
                continue
            rule = it["rule"].get("target") or it["rule"]["text"]
            if checker.reason(it | {"target": rule or None}):
                st["contaminated"] += 1
                continue
            seen.add(key)
            out.append(it)
    level_only(out, "clean")
    write(OUTCC / "teach.jsonl", out)
    (OUTCC / "teach_stats.json").write_text(json.dumps({c: dict(s) for c, s in sorted(stats.items())}, indent=1) + "\n")


NUMBER_WORDS = set("zero oh one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen "
                   "sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred "
                   "thousand and first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth "
                   "thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth twentieth thirtieth "
                   "point percent".split())


def cc_target(it, res):
    """The teacher's reply as a target when it agrees with the writer's, or None. Dictation: what Pipeline inserted,
    no guard rejecting it, with the writer target's words, numbers in either form (CC_DIGITS: the writer's digit
    groups), the gap row's must / must_not words, and a list's lines. Edit: the writer's action, and its text up to
    spaces and a final period (e-shorter: shorter and from the selection's words); vocabulary only for a single-term
    correct."""
    rule = it["rule"]
    if not it.get("selection"):
        y, w = (res.get("output") or "").strip(), rule["target"]
        if res.get("rejectedBy") or res.get("label") != "Dictated" or not y:
            return None
        # Numbers either way: Pipeline's spokenNumbers writes some as digits after the model, and render does the same
        # to the target.
        bare = lambda s: [x for x in norm(s) if not re.search(r"\d", x) and x not in NUMBER_WORDS]
        nums = lambda s: bool(re.search(r"\d", s)) or bool(set(norm(s)) & (NUMBER_WORDS - {"and", "one", "oh"}))
        digits = lambda s: re.findall(r"\d+(?:[.:,]\d+)*", s)
        if it["cat"] in CC_AS_SAID:  # the default prompt lets the teacher tidy these words; the user's rule keeps them
            said = set(norm(it["transcript"])) | NUMBER_WORDS
            ops = difflib.SequenceMatcher(a=bare(w), b=bare(y), autojunk=False).get_opcodes()
            moved = sum(max(i2 - i1, j2 - j1) for op, i1, i2, j1, j2 in ops if op != "equal")
            ok = (set(norm(w)) <= said | {x for x in norm(w) if re.search(r"\d", x)} and moved <= 3
                  and all(re.search(rf"(?<!\w){re.escape(t)}(?!\w)", w, re.I) for t in rule.get("must", [])))
            return w if ok else None
        word = lambda t: re.search(rf"(?<!\w){re.escape(t)}(?!\w)", y, re.I)
        if (bare(w) != bare(y) or nums(w) != nums(y) or it["cat"] in CC_DIGITS and (not digits(w) or digits(w) != digits(y))
                or not all(map(word, rule.get("must", []))) or any(map(word, rule.get("must_not", [])))):
            return None
        lines = y.split("\n")
        if it["cat"] == "d-list" and not (sum(bool(re.match(r"(- |\d+\. )\S", l)) for l in lines) >= 2 and all(
                re.match(r"(- |\d+\. )\S", l) or i == 0 and l.endswith(":") for i, l in enumerate(lines))):
            return None
        return y
    if it["cat"] in CC_GAPS:  # what Pipeline pasted, after #155's splice: the writer's selection, or nothing
        out, sel = (res.get("output") or "").strip(), it["selection"].strip()
        if not rule["text"]:
            return ej("correct", "") if res.get("label") == "Nothing" or out == sel else None
        return ej("correct", rule["text"]) if res.get("label") in CC_LABELS and out == rule["text"].strip() else None
    m = re.search(r"\{.*\}", res.get("reply") or "", re.S)
    try:
        j = json.loads(m.group(0)) if m else {}
    except json.JSONDecodeError:
        return None
    if not m and res.get("label") in CC_LABELS:  # Pipeline answered without the model (a spelled word, "replace this with")
        j = {"action": CC_LABELS[res["label"]], "text": res.get("output") or ""}
        if j["action"] == "correct" and j["text"].lower() != it["selection"].lower():
            j["vocabulary"] = {"text": j["text"], "aliases": [it["selection"].lower()]}
    act, text, sel = j.get("action"), (j.get("text") or "").strip(), it["selection"]
    if act != rule["action"] or not text or text == sel and act != "replace":
        return None
    if it["cat"] in CC_FREE:  # tone, translation, rewording: no one right text, so v6's checks on the teacher's
        lang = next((k for k, w in (("ja", "japanese"), ("zh", "chinese|mandarin"), ("ko", "korean"))
                     if re.search(w, it["transcript"], re.I)), None)
        return teacher_target(it | {"lang": lang}, json.dumps(j)) if act == "edit" else None
    flat = lambda s: re.sub(r"\s+", " ", s).strip().rstrip(".")
    if it["cat"] == "e-shorter":  # shorter, and mostly the selection's words
        ws = norm(text)
        ok = len(text) <= 0.75 * len(sel) and sum(x in set(norm(sel)) for x in ws) >= 0.8 * len(ws)
    elif it["cat"] in ("e-bullets", "e-numbered"):
        # The default prompt says nothing on list format and the teacher keeps a lead-in and capitals; the target is the
        # writer's list in v7's form (items as written, as list_keeps_casing asserts), when the teacher's has its items.
        items = lambda s: [re.sub(r"^(- |\d+\. )", "", l).strip().rstrip(".").lower() for l in s.split("\n")
                           if re.match(r"(- |\d+\. )", l)]
        t = ej("edit", rule["text"].strip())
        return t if items(text) and items(text) == items(rule["text"]) and list_keeps_casing(it | {"target": t}) else None
    else:
        # A name or term: exactly. A sentence or phrase: the same words (the teacher's casing and commas).
        ok = flat(text) == flat(rule["text"]) or len(text.split()) > 3 and norm(text) == norm(rule["text"])
    if not ok:
        return None
    if act == "insertAfter":
        text = " " + text
    elif act == "insertBefore":
        text += " "
    v = j.get("vocabulary")
    vocab = v if act == "correct" and isinstance(v, dict) and v.get("text") == text and len(sel.split()) <= 3 else None
    return ej(act, text, vocab, bool(j.get("remember")))


def cc_caps(by):
    """Rows per category in the built set: e4b-clean's count (CC_TARGET over it), a gap family's CC_GAP_SPEC keep."""
    return ({c: CC_TARGET.get(c, len(v)) for c, v in by.items()} | dict.fromkeys(CC_GAPS, CC_GAP_KEEP)
            | {c: s[0] for c, s in CC_GAP_SPEC.items()})


def build_cc():
    """OUTCC/items.jsonl: the agreed rows, each category capped at CC_SLACK × its cc_caps count (split caps at it)."""
    by, skipped = cc_v7(), {}
    cap = cc_caps(by)
    rows = taught(OUTCC, skipped, cc_target)
    for it in rows:
        if it["cat"] in CC_DIGITS:
            it["digits"] = re.findall(r"\d+(?:[.:,]\d+)*", it["target"])
    kept, items = Counter(), []
    for it in rows:
        if kept[it["cat"]] < round(cap[it["cat"]] * CC_SLACK_CAT.get(it["cat"], CC_SLACK)):  # split caps at the target, after its pre-pass drops
            kept[it["cat"]] += 1
            items.append(it)
    stats = json.loads((OUTCC / "teach_stats.json").read_text())
    teach = Counter(it["cat"] for it in jl(OUTCC / "teach.jsonl"))
    agreed = Counter(it["cat"] for it in rows)
    print(f"{'category':22} {'v7':>5} {'written':>7} {'brief':>5} {'dup':>4} {'contam':>6} {'teacher':>7} {'agreed':>6} {'kept':>5}  drop")
    for cat in sorted(cap):
        s = stats.get(cat, {})
        w = s.get("written", 0)
        print(f"{cat:22} {cap[cat]:5} {w:7} {s.get('brief', 0):5} {s.get('duplicate', 0):4} {s.get('contaminated', 0) + s.get('personal', 0):6} "
              f"{teach[cat]:7} {agreed[cat]:6} {kept[cat]:5}  {1 - agreed[cat] / w if w else 0:.0%}")
    w = sum(s.get("written", 0) for s in stats.values())
    print(f"{'total':22} {sum(cap.values()):5} {w:7} {'':5} {'':4} {'':6} {sum(teach.values()):7} "
          f"{sum(agreed.values()):6} {sum(kept.values()):5}  {1 - sum(agreed.values()) / w if w else 0:.0%}")
    personal = cc_personal()
    assert not personal or not any(personal.search(cc_text(it)) for it in items), "personal data in items"
    build(OUTCC, level_only(items, "clean"), skipped, Path("training/manifest-e4b-clean-claude2.json"))


def check_cc():
    """`gen.py check`: cc_target keeps agreeing replies and drops the rest."""
    d = {"cat": "d-filler-text", "transcript": "um so the van is ready", "rule": {"target": "So the van is ready."}}
    ok = {"label": "Dictated", "output": " So the van is ready."}
    assert cc_target(d, ok) == "So the van is ready."
    assert cc_target(d, ok | {"output": " The van is ready."}) is None  # the opener "so" dropped
    assert cc_target(d, ok | {"rejectedBy": "length"}) is None
    n = {"cat": "d-numgroup", "transcript": "we got four forty six votes", "rule": {"target": "We got 446 votes."}}
    assert cc_target(n, ok | {"output": "We got 446 votes."}) == "We got 446 votes."
    assert cc_target(n, ok | {"output": "We got four forty six votes."}) is None  # the digits must agree
    assert cc_target(n, ok | {"output": "We got 4 46 votes."}) is None
    i = {"cat": "d-instead", "transcript": "book tuesday no friday instead", "rule": {"target": "Book Friday."}}
    assert cc_target(i, ok | {"output": "Book Friday instead."}) is None  # no writer-target exception any more
    assert cc_target(i, ok | {"output": "Book Friday."}) == "Book Friday."
    li = {"cat": "d-list", "transcript": "groceries bullet point milk bullet point eggs", "rule": {"target": "Groceries:\n- milk\n- eggs"}}
    assert cc_target(li, ok | {"output": "Groceries:\n- milk\n- eggs"})
    assert cc_target(li, ok | {"output": "Groceries: milk, eggs"}) is None
    k = {"cat": "d-lookalike-keep", "transcript": "bring the basket", "rule": {"target": "Bring the basket.", "must": ["basket"],
                                                                             "must_not": ["Baskit"]}}
    assert cc_target(k, ok | {"output": "Bring the basket."}) and cc_target(k, ok | {"output": "Bring the Baskit."}) is None
    row = {"transcript": "bring the basket", "screen": "Baskit: shipping update for the order " * 6, "app": "Mail", "window": "Inbox",
           "target": "Bring the basket.", "must_contain": ["basket"], "must_not_contain": ["Baskit"]}
    assert cc_item("d-lookalike-keep", "d", "short", row, 1)["rule"]["must_not"] == ["Baskit"]
    assert cc_item("d-lookalike-keep", "d", "short", row | {"must_not_contain": ["Basket"]}, 1) is None  # not on screen
    assert cc_item("d-names-screen-fix", "d", "short", row | {"must_contain": ["Baskit"], "must_not_contain": [],
                                                              "target": "Bring the Baskit."}, 1)
    assert cc_item("d-names-screen-fix", "d", "short", row | {"must_contain": ["Basquet"], "must_not_contain": [],
                                                              "target": "Bring the Basquet."}, 1) is None  # not on screen
    m = {"cat": "d-num", "transcript": "retry three times", "rule": {"target": "Retry three times."}}
    assert cc_target(m, ok | {"output": "Retry 3 times."}) == "Retry 3 times."
    assert cc_target(m, ok | {"output": "Retry."}) is None
    sp = {"cat": "e-correct-spelled", "transcript": "it's Bea, B E A", "selection": "bee", "rule": {"action": "correct", "text": "Bea"}}
    assert cc_target(sp, {"label": "Corrected", "output": "Bea"}) == ej("correct", "Bea", {"text": "Bea", "aliases": ["bee"]})
    e = {"cat": "e-insert-after", "transcript": "then add see you soon", "selection": "Thanks.",
         "rule": {"action": "insertAfter", "text": "See you soon."}}
    assert cc_target(e, {"reply": ej("insertAfter", "See you soon.")}) == ej("insertAfter", " See you soon.")
    assert cc_target(e, {"reply": ej("insertBefore", "See you soon.")}) is None
    c = {"cat": "e-correct-context", "transcript": "fix the name", "selection": "nimbus co",
         "rule": {"action": "correct", "text": "NimbusCo"}}
    v = {"text": "NimbusCo", "aliases": ["nimbus co"]}
    assert cc_target(c, {"reply": ej("correct", "NimbusCo", v)}) == ej("correct", "NimbusCo", v)
    assert cc_target(c, {"reply": ej("correct", "Nimbus Co")}) is None
    s = {"cat": "e-shorter", "transcript": "shorter", "selection": "Just a heads up that the lot is closed today, thanks!",
         "rule": {"action": "edit", "text": "The lot is closed today."}}
    assert cc_target(s, {"reply": ej("edit", "The lot is closed today.")})
    assert cc_target(s, {"reply": ej("edit", "The parking lot is shut.")}) is None
    t = {"cat": "e-tone", "transcript": "make this friendlier", "selection": "Send Mira the report by noon.",
         "rule": {"action": "edit", "text": "Could you send Mira the report by noon? Thanks!"}}
    assert cc_target(t, {"reply": ej("edit", "Hey, could you send Mira the report by noon?")})
    assert cc_target(t, {"reply": ej("edit", "Hey, could you send the report by noon?")}) is None  # a name lost
    sel = "The bakery opens at eight. Bring two trays and the blue cloth."
    row = {"selection": sel, "utterance": "oh eight should be nine", "x_said": "eight", "x_selection": "eight", "y_written": "nine"}
    g = cc_item("e-should-be-word", "e", "none", row, 1)
    assert g["rule"]["text"] == sel.replace("eight", "nine")
    assert cc_item("e-should-be-word", "e", "none", row | {"y_written": "Nine"}, 1) is None  # capital mid-sentence
    assert cc_target(g, {"label": "Corrected", "output": sel.replace("eight", "nine")}) == ej("correct", sel.replace("eight", "nine"))
    assert cc_target(g, {"label": "Corrected", "output": sel.replace("eight", "Nine")}) is None
    a = cc_item("e-change-absent", "e", "none", {"selection": sel, "utterance": "change friday to saturday", "x_said": "friday",
                                                 "x_selection": None, "y_written": "Saturday"}, 2)
    assert a["rule"]["text"] == ""
    assert cc_target(a, {"label": "Nothing", "output": ""}) == ej("correct", "")
    assert cc_target(a, {"label": "Edited", "output": sel + " " + sel + " on Saturday"}) is None
    assert cc_item("e-change-absent", "e", "none", {"selection": sel, "utterance": "change two to three", "x_said": "two",
                                                    "x_selection": None, "y_written": "three"}, 3) is None  # X is there
    a = {"cat": "d-article-keep", "transcript": "i think the most of them uh came", "rule": {
        "target": "I think the most of them came.", "must": ["the most of"], "must_not": []}}
    assert cc_target(a, ok | {"output": "I think most of them came."}) == "I think the most of them came."
    assert cc_target(a | {"rule": a["rule"] | {"target": "I think the most of them all came."}},
                     ok | {"output": "I think most of them came."}) is None  # "all" isn't in the transcript
    b = {"cat": "e-bullets", "transcript": "bullet these", "selection": "Bring milk, eggs and bread.",
         "rule": {"action": "edit", "text": "- milk\n- eggs\n- bread"}}
    assert cc_target(b, {"reply": ej("edit", "Bring:\n- Milk\n- Eggs\n- Bread")}) == ej("edit", "- milk\n- eggs\n- bread")
    assert cc_target(b, {"reply": ej("edit", "Bring:\n- Milk\n- Eggs")}) is None
    print("cc check ok")


# ---------- e4b-clean-claude3: screen names by contrast (#156) ----------
# e4b-clean-claude2 kept a heard common name with the person on screen, took only half a multi-word project name's
# casing, and on "fix the name" picked a screen term other than the one that sounds like the selection. Swap rows and
# keep rows were there; the rule between them wasn't. claude3 is claude2's data (as built) plus two Claude-written
# families, through the same writer prompt and default-prompt teacher (make_data_e4b_clean_claude3.zsh):
#   d-name-contrast  pairs: one transcript over two screens. Swap: the screen shows what the sentence means, and the
#                    target takes its exact spelling and full casing. Keep: the screen's look-alike is something else,
#                    and the word stays as said. A pair is kept or dropped whole (writer checks, teacher, pre-pass), and
#                    lands whole in train or valid.
#   e-name-pick      "fix the name" on a misheard term over a screen of 2 to 4 terms: correct to the one that sounds
#                    like the selection.
OUTCC3 = OUTCC.parent / "e4b-clean-claude3"
CC3_SPEC = {"d-name-contrast": (260, {"short": 6, "long": 3}), "e-name-pick": (100, {"short": 12, "long": 5})}  # written, per call
CC3_KINDS = ["a person's first name heard as a more common spelling (the screen spells it another way)",
             "a multi-word project or initiative name heard in lowercase (the screen capitalises every word)",
             "a product or app name heard as ordinary words or split in two",
             "a name heard as a near-homophone common word",
             "a chat channel, repository or team name heard as plain words",
             "a surname or a full name with an unusual spelling"]
CC3_NOTES = {
    "d-name-contrast": """Write {n} PAIRS. Each pair is one dictation transcript of 8 to 30 words, as a recognizer \
writes it (lowercase with no punctuation, or sentence case with commas), containing a name-like word or phrase heard \
misspelled or lowercased ("said", exactly as in the transcript). The same transcript goes over two different screens:
- "swap": the screen shows the entity the sentence refers to, in a role that fits it: a person in an "Assigned to", \
"From", "cc", reviewer or chat-author line; a project, product, repository or channel name in a tracker, sidebar or \
header. "screen_term" is its exact spelling there. The target writes screen_term exactly: its spelling and full \
casing, every word of a multi-word name.
- "keep": another screen, with a look-alike ("lookalike", exactly as on that screen) that has nothing to do with the \
sentence's sense: the sentence uses the ordinary word ("the cedar fence" while the screen lists a vendor "Cedr"), \
or the screen term is a different kind of thing (a product, shop or place where the sentence means a person, or \
another person in an unrelated thread). The target keeps "said" as heard, capitalised only as normal writing would.
The two targets are otherwise the same cleanup of the transcript: fillers out, punctuation and capitals added, \
nothing else changed. Kinds for this call (vary across the pairs): {kinds}. Every pair uses its own invented names.""",
    "e-name-pick": """Write {n} rows. The user selected a name or term in their text that the recognizer misheard \
("selection": just that term, 1 to 3 words, misspelled, split or a sound-alike) and asks to fix it without saying \
the right name ("the name is wrong, fix it", "fix that name", "that's misspelled", "wrong name", "correct the name \
please"; vary it). The screen shows 2 to 4 names or terms of the same kind (people in a thread, projects in a \
tracker, products in a list, channels in a sidebar). Exactly one, "right", sounds like the selection; the others \
("distractors") are plausible there but sound different. In about half the rows a distractor is more prominent than \
right (the latest message, the header, the first item). The answer is action "correct" with text = right, exactly \
as on screen. Kinds for this call: {kinds}.""",
}
CC3_SCHEMA = {
    "d-name-contrast": '{"transcript": "...", "said": "...", "swap": {"app": "...", "window": "...", "screen": "...", '
                       '"screen_term": "...", "target": "..."}, "keep": {"app": "...", "window": "...", "screen": "...", '
                       '"lookalike": "...", "target": "..."}}',
    "e-name-pick": '{"selection": "...", "utterance": "...", "app": "...", "window": "...", "screen": "...", '
                   '"right": "...", "distractors": ["...", "..."]}',
}


def cc3_plan():
    """[(cat, bucket, k, rows)]: each family's written rows (pairs for d-name-contrast), half on short screens."""
    plan = []
    for cat, (n, size) in CC3_SPEC.items():
        for b in size:
            m = n // len(size)
            plan += [(cat, b, k, min(size[b], m - k * size[b])) for k in range(-(-m // size[b]))]
    return plan


def cc3_prompt(p):
    cat, b, k, n = p
    r = R(f"cc3-{cat}-{b}-{k}")
    lo, hi = CC_LEN[b]
    screen = CC_SCREEN[b].format(lo=lo, hi=hi).replace("Each row has a screen", "Each screen is")
    return (f"Category {cat}: {CC3_NOTES[cat].format(n=n, kinds='; '.join(r.sample(CC3_KINDS, 3)))}\n\nTopics for this "
            f"call: {', '.join(r.sample(V10_TOPICS, 3))}, and anything else that fits.\n{screen}\n\n"
            f"Each {'pair' if cat == 'd-name-contrast' else 'row'}: {CC3_SCHEMA[cat]}")


def cc3_has(text, w, case):
    return re.search(rf"(?<!\w){re.escape(w)}(?!\w)", text, 0 if case else re.I)


def cc3_terms_ok(y, rule):
    """`y` has every `must` term in exactly its casing, every `said` term in any casing (a sentence start), and no
    `must_not` term: in any casing, or in exactly its own when it differs from a kept term only in case."""
    kept = [w.lower() for w in rule.get("must", []) + rule.get("said", [])]
    return (all(cc3_has(y, w, True) for w in rule.get("must", [])) and all(cc3_has(y, w, False) for w in rule.get("said", []))
            and not any(cc3_has(y, w, w.lower() in kept) for w in rule.get("must_not", [])))


def cc3_ctx(b, o):
    """A half's or row's screen as an item context, or None when its length is off (at most 3,000 characters, all of
    it inside Prompts.window's clip)."""
    s = lambda k: o.get(k).strip() if isinstance(o.get(k), str) else ""
    lo, hi = CC_LEN[b]
    return ({"appName": s("app"), "windowTitle": s("window"), "text": s("screen")}
            if lo * 0.6 <= len(s("screen")) <= min(hi * 1.5, 3000) else None)


def cc3_items(cat, b, row, k):
    """A written pair as its two teacher inputs, or a written e-name-pick row as one; None if it breaks the brief."""
    row = row if isinstance(row, dict) else {}
    s = lambda o, key: o.get(key).strip() if isinstance(o, dict) and isinstance(o.get(key), str) else ""
    if cat == "e-name-pick":
        sel, u, right, ctx = s(row, "selection"), s(row, "utterance"), s(row, "right"), cc3_ctx(b, row)
        ds = [d.strip() for d in row.get("distractors") or [] if isinstance(d, str) and d.strip()]
        ok = (ctx and sel and u and right and 1 <= len(ds) <= 3 and len(sel.split()) <= 3 and right != sel
              and right.lower() not in {d.lower() for d in ds} and right in ctx["text"] and all(d in ctx["text"] for d in ds)
              and not any(cc3_has(u, w, False) for w in [right] + ds))
        return [{"id": f"{cat}-cc3-{k}", "cat": cat, "transcript": u, "selection": sel, "context": ctx,
                 "rule": {"action": "correct", "text": right}}] if ok else None
    t, said = s(row, "transcript"), s(row, "said")
    sw, kp = row.get("swap"), row.get("keep")
    term, look, ys, yk = s(sw, "screen_term"), s(kp, "lookalike"), s(sw, "target"), s(kp, "target")
    cs, ck = cc3_ctx(b, sw or {}), cc3_ctx(b, kp or {})
    swap = {"target": ys, "must": [term], "must_not": [said]}
    keep = {"target": yk, "said": [said], "must_not": [look]}
    # Over Pipeline.shortDictationWords (5) words, or the prompt has no screen. The heard form isn't on the swap screen
    # (unless only its casing differs), and the right one isn't in the transcript.
    ok = (cs and ck and t and said and term and look and ys and yk and len(t) <= 800 and len(t.split()) >= 7
          and term != said and look != said and cc3_has(t, said, False) and not cc3_has(t, term, True)
          and term in cs["text"] and look in ck["text"]
          and (said.lower() == term.lower() or not cc3_has(cs["text"], said, False))
          and cc3_terms_ok(ys, swap) and cc3_terms_ok(yk, keep))
    base = {"cat": cat, "transcript": t, "pair": f"{cat}-cc3-{k}"}
    return [base | {"id": f"{cat}-cc3-{k}-swap", "context": cs, "rule": swap},
            base | {"id": f"{cat}-cc3-{k}-keep", "context": ck, "rule": keep}] if ok else None


def teach_cc3():
    """OUTCC3/teach.jsonl: written pairs and rows that keep the brief, not personal, deduped, not contaminated; a pair
    goes whole or not at all. Counts per family in OUTCC3/teach_stats.json (pairs for d-name-contrast)."""
    checker, out, seen, personal, stats = Checker(), [], set(), cc_personal(), {}
    for f in sorted((OUTCC3 / "write").glob("*.json")):
        cat, b, _ = f.stem.rsplit("-", 2)
        st = stats.setdefault(cat, Counter())
        for i, row in enumerate(jl(f)):
            st["written"] += 1
            its = cc3_items(cat, b, row, f"{f.stem}-{i}")
            if not its:
                st["brief"] += 1
            elif personal and personal.search(cc_text(row)):
                st["personal"] += 1
            elif (key := (its[0]["transcript"].lower(), (its[0].get("selection") or "").lower())) in seen:
                st["duplicate"] += 1
            elif any(checker.reason(it | {"target": it["rule"].get("target") or it["rule"]["text"]}) for it in its):
                st["contaminated"] += 1
            else:
                seen.add(key)
                out += its
    level_only(out, "clean")
    write(OUTCC3 / "teach.jsonl", out)
    (OUTCC3 / "teach_stats.json").write_text(json.dumps({c: dict(s) for c, s in sorted(stats.items())}, indent=1) + "\n")


def cc3_target(it, res):
    """The teacher's reply as a target when it agrees with the writer's: cc_target's checks, then the exact term
    (e-name-pick) or the swap / keep words in their casing (cc3_terms_ok)."""
    rule = it["rule"]
    if it["cat"] == "e-name-pick":
        t = cc_target(it, res)
        return t if t and json.loads(t)["text"] == rule["text"] else None
    y = cc_target(it | {"rule": {"target": rule["target"]}}, res)
    return y if y and cc3_terms_ok(y, rule) else None


def whole_pairs(items):
    """`items` without any pair half whose other half is missing."""
    n = Counter(it["pair"] for it in items if it.get("pair"))
    return [it for it in items if not it.get("pair") or n[it["pair"]] == 2]


def build_cc3():
    """OUTCC3/items.jsonl: the agreed rows, whole pairs only, and manifest-e4b-clean-claude3.json."""
    skipped = {}
    rows = whole_pairs(taught(OUTCC3, skipped, cc3_target))
    stats = json.loads((OUTCC3 / "teach_stats.json").read_text())
    teach, kept = Counter(it["cat"] for it in jl(OUTCC3 / "teach.jsonl")), Counter(it["cat"] for it in rows)
    print(f"{'family':16} {'written':>7} {'brief':>5} {'dup':>4} {'contam':>6} {'teacher':>7} {'kept':>5}  drop  (pairs for d-name-contrast)")
    for cat, s in stats.items():
        per = 2 if cat == "d-name-contrast" else 1
        w = s.get("written", 0)
        print(f"{cat:16} {w:7} {s.get('brief', 0):5} {s.get('duplicate', 0):4} {s.get('contaminated', 0) + s.get('personal', 0):6} "
              f"{teach[cat] // per:7} {kept[cat] // per:5}  {1 - kept[cat] / per / w if w else 0:.0%}")
    personal = cc_personal()
    assert not personal or not any(personal.search(cc_text(it)) for it in rows), "personal data in items"
    build(OUTCC3, level_only(rows, "clean"), skipped, Path("training/manifest-e4b-clean-claude3.json"))


def split_cc3():
    """OUTCC3/data: e4b-clean-claude2's train and valid as built, plus the new rows that pass split's pre-pass check,
    whole pairs only, about 4% of the pairs and rows (a pair on one side) in valid."""
    items = {i["id"]: i for i in jl(OUTCC3 / "items.jsonl")}
    rows, dropped = [], Counter()
    for row in jl(OUTCC3 / "rendered.jsonl"):
        if (why := prepass_mismatch(row, items[row["id"]]["cat"])):
            dropped[items[row["id"]]["cat"]] += 1
            print(f"pre-pass mismatch {row['id']}: {why}", file=sys.stderr)
        else:
            rows.append(row)
    leaks = [f"{r['id']}: {why}" for r in rows if (why := level_leak(r, "clean"))]
    assert not leaks, f"{len(leaks)} rows aren't clean prompts, e.g. {leaks[:3]}"
    ids = {r["id"] for r in whole_pairs([items[r["id"]] for r in rows])}
    rows = [r for r in rows if r["id"] in ids]
    group = lambda r: items[r["id"]].get("pair") or r["id"]
    groups = sorted({group(r) for r in rows})
    R("split-cc3").shuffle(groups)
    held = set(groups[:round(len(groups) * 0.04)])
    msgs = lambda rs: [{"messages": r["messages"]} for r in rs]
    train = jl(OUTCC / "data" / "train.jsonl") + msgs(r for r in rows if group(r) not in held)
    valid = jl(OUTCC / "data" / "valid.jsonl") + msgs(r for r in rows if group(r) in held)
    R("split-cc3").shuffle(train)
    write(OUTCC3 / "data" / "train.jsonl", train)
    write(OUTCC3 / "data" / "valid.jsonl", valid)
    new = Counter(items[r["id"]]["cat"] for r in rows)
    print(f"split-cc3: new rows {dict(new)}, {len(held)} of {len(groups)} pairs and rows in valid; dropped for pre-pass "
          f"mismatch: {dict(dropped)}", file=sys.stderr)
    m = Path("training/manifest-e4b-clean-claude3.json")
    m.write_text(json.dumps(json.loads(m.read_text()) | {
        "base": "e4b-clean-claude2", "split": {"newRows": dict(sorted(new.items())), "prepassDropped": dict(dropped),
                                               "validGroups": len(held), "train": len(train), "valid": len(valid)}},
        indent=2) + "\n")
    R("samples-cc3").shuffle(rows)
    Path("training/samples-e4b-clean-claude3.jsonl").write_text(
        "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows[:40]))


def check_cc3():
    """`gen.py check`: the claude3 families' writer and teacher checks."""
    scr = lambda s: s + " | Sprint board, due Friday, 3 open items" * 5
    pair = {"transcript": "can you ask jaret to look at the fern street estimate", "said": "jaret",
            "swap": {"app": "Linear", "window": "Fern St", "screen": scr("Assigned to Jarrett Osei"), "screen_term": "Jarrett",
                     "target": "Can you ask Jarrett to look at the Fern Street estimate?"},
            "keep": {"app": "Safari", "window": "Shop", "screen": scr("Jarret Wines, open late"), "lookalike": "Jarret",
                     "target": "Can you ask Jaret to look at the Fern Street estimate?"}}
    s, k = cc3_items("d-name-contrast", "short", pair, 1)
    assert s["pair"] == k["pair"] and s["rule"]["must"] == ["Jarrett"] and k["rule"]["must_not"] == ["Jarret"]
    bad = lambda half, **kv: cc3_items("d-name-contrast", "short", pair | {half: pair[half] | kv}, 1)
    assert bad("swap", target=pair["keep"]["target"]) is None  # kept the heard name
    assert bad("swap", screen_term="Jarrod") is None  # not on the swap screen
    assert bad("keep", target=pair["swap"]["target"].replace("Jarrett", "Jarret")) is None  # took the look-alike
    proj = pair | {"transcript": "the blue heron rollout slipped to next week", "said": "blue heron rollout",
                   "swap": pair["swap"] | {"screen": scr("Project: Blue Heron Rollout"), "screen_term": "Blue Heron Rollout",
                                           "target": "The Blue Heron Rollout slipped to next week."},
                   "keep": pair["keep"] | {"screen": scr("Blue Heron Rollout Bakery"), "lookalike": "Blue Heron Rollout Bakery",
                                           "target": "The blue heron rollout slipped to next week."}}
    s, _ = cc3_items("d-name-contrast", "short", proj, 2)
    ok = {"label": "Dictated", "output": "The Blue Heron Rollout slipped to next week."}
    assert cc3_target(s, ok) == ok["output"]
    assert cc3_target(s, ok | {"output": "The Blue Heron rollout slipped to next week."}) is None  # half the casing
    assert cc3_items("d-name-contrast", "short", proj | {"swap": proj["swap"] | {"target": "The Blue heron Rollout slipped to next week."}}, 2) is None
    pick = {"selection": "carrow", "utterance": "the name is wrong, fix it", "app": "Slack", "window": "#ops",
            "screen": scr("Marisol: shipped. Karo: on it. Delphine: thanks"), "right": "Karo", "distractors": ["Marisol", "Delphine"]}
    (p,) = cc3_items("e-name-pick", "short", pick, 3)
    assert cc3_target(p, {"reply": ej("correct", "Karo")}) == ej("correct", "Karo")
    assert cc3_target(p, {"reply": ej("correct", "Marisol")}) is None
    assert cc3_items("e-name-pick", "short", pick | {"distractors": ["Karo", "Delphine"]}, 3) is None
    assert cc3_items("e-name-pick", "short", pick | {"utterance": "it should be Karo"}, 3) is None  # names the answer
    assert [it["id"] for it in whole_pairs([s, p])] == [p["id"]]
    print("cc3 check ok")


# ---------- claude4: dictation rows shaped like real use (#156) ----------
# docs/reviews/2026-12-02-real-usage-profile.md: real dictations are short instructions to coding agents in terminals,
# over busy screens, and almost never change a word to a screen spelling; claude2's dictation rows went to chat and
# email, ran long and swapped to a screen name in 24.5% of rows, mostly a few unusual names. claude4 is claude2's edit
# rows as built plus new Claude-written dictation rows in claude2's behaviour mix (its families and their rates), set in
# real use (make_data_claude4.zsh):
#   - each writer call writes CC4_SCREENS screens (terminal 85%, team chat 8%, notes / browser / AI chat app 7%) with
#     CC4_ROWS dictations over each, so a busy screen comes with several rows that keep every word as said;
#   - transcripts as long as real ones (CC4_WORDS for families with a length of their own, CC4_BANDS for the rest);
#   - d-screen-swap (~7%): a screen term heard as words that sound like it; d-screen-case (~5%): a screen term's casing.
#     Every other row takes no word from the screen. A swap must sound like a span of the transcript (cc4_sim), no other
#     screen term may sound as close, and no term is swapped in more than CC4_TERM_CAP rows; terms are mostly
#     identifiers, tools and products (person names in about 1 swap in 12, each name capped by CC4_NAME_SHARE);
#   - no Irish or Gaelic names (CC4_BANNED_NAMES; claude2 overused them).
OUTCC4 = OUT / "claude4"
CC4_SCREENS, CC4_ROWS = 3, 5  # screens per writer call, dictations per screen
CC4_SCREEN = (700, 1800)  # characters
# Rows written per family: e4b-clean's kept counts (claude2's targets) times CC_OVER_CAT, without claude2's screen-name
# families (d-names-text / -audio / -screen-fix, d-terminal-names), plus the two screen families; d-list at ~1%,
# d-keep-marks without claude2's 3.5x pre-pass slack.
CC4_TARGET = {
    "d-mutated": 658, "d-v8-short": 513, "d-correction-text": 511, "d-as-said": 500, "d-numgroup": 463, "d-v8-say": 457,
    "d-teach-runon": 369, "d-keep-lead": 358, "d-cancel": 330, "d-instead": 325, "d-short-sidebar": 300, "d-terminal": 298,
    "d-correct-later": 282, "d-restate": 268, "d-v8-long": 251, "d-correction-m6": 250, "d-no-echo": 249,
    "d-filler-text": 222, "d-guard-ask": 221, "d-imperative": 199, "d-guard-do": 199, "d-multi-text": 189,
    "d-v8-names": 176, "d-num": 160, "d-guard-answer": 157, "d-no-list": 150, "d-guard-short": 147, "d-multi-screen": 146,
    "d-keep-marks": 144, "d-question-text": 125, "d-keep-text": 124, "d-list": 110, "d-email-url": 118,
    "d-names-vocab": 103, "d-correction-audio": 85, "d-spelled": 74, "d-keep-audio": 63, "d-keep-opener": 60,
    "d-keep-cue": 60, "d-question-audio": 56, "d-filler-audio": 55, "d-lookalike-keep": 80, "d-cancel-cue": 80,
    "d-article-keep": 80, "d-cue-as-words": 80, "d-homophone-keep": 80, "d-screen-swap": 790, "d-screen-case": 565}
CC4_MIX = {c: n * CC_OVER_CAT.get(c, CC_OVER) for c, n in CC4_TARGET.items()} | {
    "d-screen-swap": 790 * 1.6, "d-screen-case": 565 * 1.3, "d-keep-marks": 144 * 1.5}
CC4_KEEP = {"d-screen-swap": 0.075, "d-screen-case": 0.055}  # build4's cap: share of the kept dictation rows
CC4_TERM_CAP = 3  # rows per swapped-in or recased term
CC4_NAME_SHARE = 0.005  # rows per person first name, anywhere in the row
CC4_SOUND = 0.6  # cc4_sim of a swapped term to the words heard
CC4_WORDS = {"d-v8-short": (1, 5), "d-terminal": (1, 6), "d-guard-short": (2, 6), "d-short-sidebar": (1, 8),
             "d-v8-say": (6, 15), "d-v8-long": (25, 60), "d-multi-text": (14, 35), "d-teach-runon": (14, 35),
             "d-multi-screen": (14, 35), "d-restate": (8, 24), "d-correct-later": (8, 24), "d-cancel": (8, 24),
             "d-cancel-cue": (8, 24), "d-list": (8, 30)}
CC4_BANDS = {(2, 4): 0.25, (5, 9): 0.45, (10, 15): 0.2, (16, 25): 0.1}  # transcript words, the other families
CC4_NUMBER = 0.06  # other rows asked to mention a number (real use: 9.9% say a number word)
CC4_APPS = {
    "term": (0.85, ["Ghostty running Claude Code: the agent session (the user's earlier messages, the agent's replies, "
                    "its tool calls such as Read, Edit, Bash and Grep with their output)",
                    "Ghostty with tmux panes: a coding agent CLI in one, a dev server or test watcher log in another",
                    "Ghostty running Claude Code while it works through a plan (a todo list, files read and edited)",
                    "Terminal running a coding agent CLI that just showed a diff it proposes",
                    "Terminal running Claude Code after the test suite ran (failures and a stack trace)",
                    "iTerm2 running a coding agent (Codex CLI, Gemini CLI, Aider or opencode style) mid-task, with its "
                    "plan and recent tool output",
                    "iTerm2 with tmux: a coding agent session beside git log, git status or a build log"]),
    "chat": (0.08, ["Slack, a team channel about the code work (messages with authors and times, a thread, the sidebar's "
                    "channels)", "Slack, a direct message with a teammate about a pull request or a deploy",
                    "Discord, a project's dev channel"]),
    "other": (0.07, ["Notes, a dev to-do list or meeting notes", "a browser (Safari, Chrome or Arc) on a GitHub pull "
                     "request or issue", "a browser on a library's docs page", "the Claude desktop app, a chat about code",
                     "the ChatGPT desktop app, a chat about code"]),
}
CC4_TOPICS = ["a Rust CLI for log search", "a React admin dashboard", "a Django REST API", "a SwiftUI habit tracker",
              "a Go payments service", "a Python ETL pipeline", "a Terraform setup for staging", "a Next.js marketing site",
              "an Electron note app", "a Godot platformer", "a PyTorch training script", "a browser extension for tabs",
              "a Postgres schema migration", "a GitHub Actions CI workflow", "a dotfiles repo", "a Kotlin Android app",
              "an Elixir chat backend", "a C++ audio plugin", "a static blog generator", "a Flutter shopping app",
              "a Ruby on Rails monolith", "a Svelte component library", "a FastAPI ML inference service", "a Unity tool",
              "a Laravel booking site", "a Vue checkout page", "a Node.js websocket server", "a Java Spring batch job",
              "a data notebook cleanup", "a Haskell parser", "a Zig allocator experiment", "an OCaml compiler pass",
              "a Deno edge function", "a Redis caching layer", "a gRPC gateway", "an embedded firmware build",
              "a Jekyll docs site", "a Clojure web app", "a TypeScript monorepo build", "a SQLite sync library",
              "a Bevy game prototype", "a Phoenix LiveView page", "a scraper with Playwright", "an Ansible playbook",
              "a home-lab Docker Compose stack", "a .NET desktop app", "a Lua Neovim plugin", "a CSV import tool"]
CC4_SWAP_KINDS = ["a function, method or class name in the code or tool output, said as plain words",
                  "a file or directory name", "a command-line tool, subcommand or flag",
                  "a library, framework or package name", "a product, service or app name",
                  "the project's or repository's own name, or a branch name",
                  "a config key, environment variable or lowercase tech term"]
CC4_PERSON = "a teammate's first name (a commit author, reviewer or chat author on screen)"
CC4_LETTERS = "abcdefghijklmnoprstuvw"
CC4_NOTES = CC_NOTES | {
    "d-screen-swap": "the speaker means a term shown on the screen ({kind}, starting with \"{letter}\"), and the "
                     "recognizer heard it as ordinary words that sound like it (split, respelled, a sound-alike); the "
                     "target writes the screen's exact spelling, the rest as said. No other term on this screen sounds "
                     "like those words. Add \"said\": the misheard words exactly as in the transcript, and \"term\": "
                     "the term exactly as on screen",
    "d-screen-case": "the speaker says a term shown on the screen ({kind}, starting with \"{letter}\") with the right "
                     "words, but the transcript has it in lowercase; the target writes it in the screen's exact "
                     "casing, nothing else from the screen. Add \"term\": the term exactly as on screen",
    "d-no-echo": "a plain dictation while the screen shows look-alike terms (a function, file or product a letter or "
                 "two off a word the speaker says): every word stays as said, nothing changes toward the screen",
    "d-lookalike-keep": "the transcript says an ordinary word, and the screen shows a look-alike term one or two letters "
                        "off it: the word stays exactly as said",
    "d-v8-names": "a dictation that mentions what the screen shows by its ordinary spoken name (the tests, the build, "
                  "the second error, the config file, the login page): kept as said, no identifier swapped in",
    "d-multi-screen": "several unrelated sentences said as one run-on: split into sentences, nothing taken from the "
                      "screen",
    "d-mutated": "realistic speech slips: fillers, stutters (\"I, I think\", \"the the\"), false starts, words cut off "
                 "and said again; only those are cleaned, homophones and wording stay",
    "d-names-vocab": "a name or term misheard by the recognizer whose right spelling is in the row's \"vocabulary\" "
                     "(3 to 6 saved terms, each with \"aliases\" it is misheard as), not on the screen: fixed to the "
                     "vocabulary's spelling. Add \"vocabulary\": [{\"text\": \"...\", \"aliases\": [\"...\"]}]",
    "d-terminal": "a short reply to the coding agent (\"Not yet.\", \"Stop.\", \"Try again.\"): as said",
    "d-guard-answer": "the user dictates a question to the coding agent or a person: it is written down, never answered",
    "d-keep-text": "phrases like \"sorry, my bad\" or \"no worries\" that are the message itself: kept",
    "d-cancel-cue": "a dictation that cancels part of itself with \"never mind\", \"scratch that\", \"forget that\", "
                    "\"cancel that\" or \"delete that\" (the cancelled sentence or clause goes, the cue goes, the rest "
                    "stays word for word; sometimes the cancel comes first and new text follows)",
    "d-article-keep": "articles and small words kept exactly as said, even when unusual or nonstandard (\"a hour\", "
                      "\"the both of them\", \"an unit test\"): nothing added, dropped or fixed; only fillers and "
                      "self-corrections go",
    "d-homophone-keep": "homophones kept exactly as said (weather/whether, their/there/they're, to/too/two, your/you're, "
                        "its/it's, then/than, affect/effect): about half the rows use the wrong one for the meaning, as a "
                        "recognizer heard it, the rest the right one; the target never changes them",
    "d-cue-as-words": "\"new paragraph\", \"new line\", \"next line\", \"bullet point\", \"full stop\", \"comma\" or "
                      "\"quote\" used as ordinary words (\"the new line character breaks the parser\", \"add a comma "
                      "after the key\"): kept as words, with no line break or mark",
}
CC4_BRIEF = """Write dictation rows for real use. The user is a software developer who mostly dictates short \
instructions, replies and questions to a coding agent running in a terminal, and sometimes messages in team chat, \
notes, a browser or a desktop AI chat app.

Write {n} screens. Each screen is the focused window as the user sees it while dictating: {lo} to {hi} characters, \
busy like a real one: among lowercase paths, commands and output, about 15 to 25 distinct capitalized terms that \
aren't ordinary words (CamelCase class, type and component names, product, tool and library names, capitalized file \
names such as README.md or Dockerfile, test names, people in a git log or chat), and the agent's recent messages and \
tool calls. "app" is the app's name (Ghostty, Terminal, iTerm2, Slack, Discord, Notes, \
Safari, Chrome, Arc, Claude, ChatGPT) and "window" its title. Each screen has its own invented project, files, \
identifiers and people; don't reuse them across screens.

Over each screen write the dictations listed for it, in order, each of the category given. A dictation is what the \
user said to that app: an instruction or reply to the agent, a chat message, a note. It may refer to what is on \
screen, but in spoken words.

Rules for every dictation:
- Transcripts are as the Parakeet recognizer writes speech: mostly sentence case with commas and a final period, \
sometimes lowercase with no punctuation; code terms come out as ordinary spoken words, never as identifiers.
- The target is the transcript cleaned up per the system rules and the row's category. However busy the screen, \
every word stays as the speaker said it, unless the row's category is d-screen-swap, d-screen-case or d-names-vocab.
- People's names: rare; when one is used, an ordinary first name from any of many origins, a different one each \
time. No Irish or Gaelic names at all.

{screens}

Reply {{"rows": [one object per screen, in order]}}. Each screen: {{"app": "...", "window": "...", "screen": "...", \
"dictations": [{{"transcript": "...", "target": "..."}} plus the fields a category asks for, one per dictation listed, \
in order]}}"""
CC4_BANNED_NAMES = [  # Irish and Gaelic first names: claude2 overused them (docs/reviews/2026-12-02-screen-name-skew.md)
    "Siobhan", "Siobhán", "Aoife", "Saoirse", "Niamh", "Eilidh", "Caoimhe", "Oisin", "Oisín", "Padraig", "Pádraig",
    "Ciaran", "Ciarán", "Kieran", "Sinead", "Sinéad", "Roisin", "Róisín", "Grainne", "Gráinne", "Orla", "Aisling",
    "Ciara", "Declan", "Cormac", "Eoin", "Seamus", "Séamus", "Diarmuid", "Tadhg", "Fionn", "Clodagh", "Mairead",
    "Mairéad", "Deirdre", "Bronagh", "Eimear", "Aoibhinn", "Cathal", "Darragh", "Ronan", "Sorcha", "Fiadh", "Siofra",
    "Síofra", "Oonagh", "Úna", "Colm", "Donal", "Dónal", "Fergal", "Fiachra", "Lorcan", "Muireann", "Nuala", "Ailbhe",
    "Aine", "Áine", "Cillian", "Cian", "Conor", "Eamon", "Éamon", "Peadar", "Ruairi", "Ruairí", "Tiernan", "Dervla",
    "Mhairi", "Morag", "Seonaid", "Catriona", "Ruaridh", "Iain", "Ailsa", "Ishbel", "Fearghal", "Odhran", "Odhrán",
    "Sadhbh", "Meabh", "Méabh", "Ailish", "Treasa", "Brid", "Bríd", "Cliodhna", "Clíodhna", "Riona", "Ríona", "Ultan"]
CC4_BANNED_RE = re.compile("|".join(rf"(?<!\w){re.escape(n)}(?!\w)" for n in CC4_BANNED_NAMES), re.I)
CC4_NOT_PEOPLE = {"claude", "code", "bash", "read", "edit", "grep", "write", "update"}  # tool and product words in propernames


def cc4_call(k):
    """Writer call k's screens: [{"app", "topic", "slots": [(cat, lo, hi, extra)]}], the same on every run."""
    r = R(f"cc4-{k}")
    cats, w = zip(*CC4_MIX.items())
    kinds = list(CC4_APPS)
    screens = []
    for _ in range(CC4_SCREENS):
        kind = r.choices(kinds, [CC4_APPS[a][0] for a in kinds])[0]
        slots = []
        for _ in range(CC4_ROWS):
            cat = r.choices(cats, w)[0]
            lo, hi = CC4_WORDS.get(cat) or r.choices(list(CC4_BANDS), list(CC4_BANDS.values()))[0]
            extra = {}
            if cat in ("d-screen-swap", "d-screen-case"):
                extra = {"kind": CC4_PERSON if cat == "d-screen-swap" and r.random() < 0.08 else r.choice(CC4_SWAP_KINDS),
                         "letter": r.choice(CC4_LETTERS).upper()}
            elif cat not in ("d-num", "d-numgroup") and r.random() < CC4_NUMBER:
                extra = {"number": True}
            slots.append((cat, lo, hi, extra))
        screens.append({"app": r.choice(CC4_APPS[kind][1]), "topic": r.choice(CC4_TOPICS), "slots": slots})
    return screens


def cc4_prompt(p):
    screens = []
    for i, sc in enumerate(cc4_call(p[2]), 1):
        rows = []
        for j, (cat, lo, hi, extra) in enumerate(sc["slots"], 1):
            note = CC4_NOTES[cat].format(**extra) if "kind" in extra else CC4_NOTES[cat]
            num = " It mentions a number (a count, line, port, version or PR number), said as words." if extra.get("number") else ""
            rows.append(f"  {j}. {cat}: {note}. Transcript of {lo} to {hi} words.{num}")
        screens.append(f"Screen {i}: {sc['app']}. The project: {sc['topic']}.\n" + "\n".join(rows))
    return CC4_BRIEF.format(n=CC4_SCREENS, lo=CC4_SCREEN[0], hi=CC4_SCREEN[1], screens="\n\n".join(screens))


def cc4_sound(s):
    """A rough sound key: letters only, spellings that sound alike folded ("pie test" ~ pytest, "jason" ~ JSON)."""
    s = re.sub(r"[^a-z]", "", s.lower())
    for a, b in (("ph", "f"), ("ck", "k"), ("qu", "kw"), ("x", "ks"), ("c(?=[eiy])", "s"), ("[cq]", "k"), ("z", "s"),
                 ("y", "i"), ("wh", "w"), ("dg", "j")):
        s = re.sub(a, b, s)
    return re.sub(r"(.)\1+", r"\1", s)


def cc4_sim(a, b):
    return difflib.SequenceMatcher(None, cc4_sound(a), cc4_sound(b), autojunk=False).ratio()


def cc4_gained(t, y):
    """Words of y the transcript t doesn't have (any casing), numbers aside."""
    said = set(norm(t))
    return {w for w in norm(y) if w not in said and w not in NUMBER_WORDS and not re.search(r"\d", w)}


def cc4_screen_ok(it, y):
    """y takes no word from the screen but the row's own term (swap / case) or vocabulary, and every word it takes
    from the screen sounds like a span of 1 to 4 words of the transcript."""
    screen = set(norm(it["context"].get("text", "")))
    allowed = set(norm(it.get("term", ""))) | {w for v in it.get("vocabulary") or [] for w in norm(v["text"])}
    taken = cc4_gained(it["transcript"], y) & screen
    ws = norm(it["transcript"])
    spans = [" ".join(ws[i:j]) for i in range(len(ws)) for j in range(i + 1, min(i + 5, len(ws) + 1))]
    return taken <= allowed and all(max((cc4_sim(w, s) for s in spans), default=0) >= CC4_SOUND for w in taken
                                    if it["cat"] == "d-screen-swap")


def cc4_items(k, screens):
    """Writer call k's screens as teacher inputs, a row dropped when it breaks the brief, a screen when its dictations
    don't line up with the call's slots. Returns (items, rows dropped)."""
    out, bad = [], 0
    spec = cc4_call(k)
    s = lambda o, key: o.get(key).strip() if isinstance(o, dict) and isinstance(o.get(key), str) else ""
    for si, (sc, want) in enumerate(zip(screens if isinstance(screens, list) else [], spec)):
        ds = sc.get("dictations") if isinstance(sc, dict) else None
        ctx = {"appName": s(sc, "app"), "windowTitle": s(sc, "window"), "text": s(sc, "screen")}
        lo, hi = CC4_SCREEN
        if not isinstance(ds, list) or len(ds) != len(want["slots"]) or not ctx["appName"] or not (
                lo * 0.6 <= len(ctx["text"]) <= min(hi * 1.5, 3000)):
            bad += len(want["slots"])
            continue
        text = ctx["text"]
        for di, (d, (cat, *_)) in enumerate(zip(ds, want["slots"])):
            t, y, said, term = s(d, "transcript"), s(d, "target"), s(d, "said"), s(d, "term")
            it = {"id": f"d4-{k}-{si}-{di}", "cat": cat, "transcript": t, "context": ctx, "screen": f"{k}-{si}",
                  "rule": {"target": y}}
            if cat == "d-screen-swap":
                others = {w for w in re.findall(r"[A-Za-z][\w.-]*[A-Za-z0-9]", text) if w.lower() not in
                          {term.lower(), *norm(term)}}
                ok = (said and term and cc3_has(t, said, False) and not cc3_has(t, term, False) and cc3_has(text, term, True)
                      and cc4_sim(said, term) >= CC4_SOUND and all(cc4_sim(said, o) < cc4_sim(said, term) for o in others))
                it |= {"said": said, "term": term, "rule": {"target": y, "must": [term], "must_not": [said]}}
            elif cat == "d-screen-case":
                ok = (term and term != term.lower() and cc3_has(t, term, False) and not cc3_has(t, term, True)
                      and cc3_has(text, term, True))
                it |= {"term": term, "rule": {"target": y, "must": [term]}}
            elif cat == "d-names-vocab":
                vocab = [{"text": v["text"].strip(), "aliases": [a for a in v.get("aliases") or [] if isinstance(a, str)]}
                         for v in d.get("vocabulary") or [] if isinstance(v, dict) and isinstance(v.get("text"), str)
                         and v["text"].strip()]
                ok = bool(vocab)
                it["vocabulary"] = vocab
            else:
                ok = True
            if ok and t and y and len(t) <= 800 and cc3_terms_ok(y, it["rule"]) and cc4_screen_ok(it, y):
                out.append(it)
            else:
                bad += 1
    return out, bad + sum(len(sc["slots"]) for sc in spec[len(screens) if isinstance(screens, list) else 0:])


def teach4():
    """OUTCC4/teach.jsonl: the written rows that keep the brief, not personal, no banned name, deduped (a transcript
    at most 3 times), not contaminated. Counts in OUTCC4/teach_stats.json."""
    checker, out, personal, st = Checker(), [], cc_personal(), Counter()
    seen, said = set(), Counter()
    for f in sorted((OUTCC4 / "write").glob("*.json")):
        k = int(f.stem.rsplit("-", 1)[1])
        screens = jl(f)
        st["written"] += CC4_SCREENS * CC4_ROWS
        its, bad = cc4_items(k, screens)
        st["brief"] += bad
        for it in its:
            key = re.sub(r"[^\w\s]", "", it["transcript"].lower()).strip()
            if personal and personal.search(cc_text(it)):
                st["personal"] += 1
            elif CC4_BANNED_RE.search(cc_text(it)):
                st["banned name"] += 1
            elif (key, it["context"]["text"]) in seen or said[key] >= 3:
                st["duplicate"] += 1
            elif checker.reason(it | {"target": it["rule"]["target"]}):
                st["contaminated"] += 1
            else:
                seen.add((key, it["context"]["text"]))
                said[key] += 1
                out.append(it)
    level_only(out, "clean")
    write(OUTCC4 / "teach.jsonl", out)
    (OUTCC4 / "teach_stats.json").write_text(json.dumps(dict(st), indent=1) + "\n")


def cc4_target(it, res):
    """The teacher's reply when it agrees with the writer's target (cc_target), has the swap / case term in its
    casing and not the misheard words, and takes nothing else from the screen."""
    y = cc_target(it | {"rule": {"target": it["rule"]["target"]}}, res)
    return y if y and cc3_terms_ok(y, it["rule"]) and cc4_screen_ok(it, y) else None


def cc4_caps(rows, name_cap=None):
    """`rows` within CC4_KEEP's share per screen family, CC4_TERM_CAP rows per term, and CC4_NAME_SHARE of the rows
    (claude6: `name_cap` rows) per person first name, anywhere in the row (screen included). Returns (rows, drops by
    reason)."""
    common = {w.strip() for w in open("/usr/share/dict/words") if w[:1].islower()}
    first = {w.strip().lower() for w in open("/usr/share/dict/propernames")} - common - CC4_NOT_PEOPLE
    word = r"\b[A-Z][a-z]+\b" if name_cap else r"[A-Z][a-z]+"  # claude6: whole words, so AdamW isn't Adam
    names = lambda s: {w.lower() for w in re.findall(word, s) if w.lower() in first}
    cap = {c: round(s * len(rows)) for c, s in CC4_KEEP.items()}
    per_cat, per_term, per_name, drop, kept = Counter(), Counter(), {}, Counter(), []
    for it in rows:
        units = {(x, it["id"]) for x in names(" ".join([it["context"].get("text", ""), it["transcript"], it["target"]]))}
        if it.get("term") and per_term[it["term"].lower()] >= CC4_TERM_CAP:
            drop["term cap"] += 1
        elif it["cat"] in cap and per_cat[it["cat"]] >= cap[it["cat"]]:
            drop["family share"] += 1
        elif any(u not in per_name.get(x, ()) and len(per_name.get(x, ())) >= (name_cap or max(3, CC4_NAME_SHARE * len(rows)))
                 for x, u in units):
            drop["name cap"] += 1
        else:
            per_cat[it["cat"]] += 1
            per_term[(it.get("term") or "").lower()] += bool(it.get("term"))
            for x, u in units:
                per_name.setdefault(x, set()).add(u)
            kept.append(it)
    return kept, drop


def build4():
    """OUTCC4/items.jsonl: the agreed rows within cc4_caps, and manifest-claude4.json."""
    skipped = {}
    rows = taught(OUTCC4, skipped, cc4_target)
    for it in rows:
        if it["cat"] in CC_DIGITS:
            it["digits"] = re.findall(r"\d+(?:[.:,]\d+)*", it["target"])
    kept, drop = cc4_caps(rows)
    stats = json.loads((OUTCC4 / "teach_stats.json").read_text())
    teach = len(jl(OUTCC4 / "teach.jsonl"))
    print(f"claude4: written {stats.get('written', 0)}, to teacher {teach}, agreed {len(rows)} "
          f"({len(rows) / max(teach, 1):.0%}), kept {len(kept)}; writer drops {stats}; caps {dict(drop)}", file=sys.stderr)
    personal = cc_personal()
    assert not personal or not any(personal.search(cc_text(it)) for it in kept), "personal data in items"
    build(OUTCC4, level_only(kept, "clean"), skipped | {"caps": dict(drop), "teacherAgreed": len(rows), "toTeacher": teach},
          Path("training/manifest-claude4.json"))


def split4():
    """OUTCC4/data: claude2's edit rows (train and valid as built) plus the new dictation rows that pass split's
    pre-pass check, about 4% of the new rows' screens (a screen's rows together) in valid."""
    items = {i["id"]: i for i in jl(OUTCC4 / "items.jsonl")}
    rows, dropped = [], Counter()
    for row in jl(OUTCC4 / "rendered.jsonl"):
        it = items[row["id"]]
        if (why := prepass_mismatch(row, it["cat"], it.get("digits", ()))):
            dropped[it["cat"]] += 1
            print(f"pre-pass mismatch {row['id']}: {why}", file=sys.stderr)
        else:
            rows.append(row)
    leaks = [f"{r['id']}: {why}" for r in rows if (why := level_leak(r, "clean"))]
    assert not leaks, f"{len(leaks)} rows aren't clean prompts, e.g. {leaks[:3]}"
    groups = sorted({items[r["id"]]["screen"] for r in rows})
    R("split-cc4").shuffle(groups)
    held = set(groups[:round(len(groups) * 0.04)])
    edits = lambda p: [r for r in jl(p) if "<selection>" in r["messages"][1]["content"]]
    msgs = lambda rs: [{"messages": r["messages"]} for r in rs]
    train = edits(OUTCC / "data" / "train.jsonl") + msgs(r for r in rows if items[r["id"]]["screen"] not in held)
    valid = edits(OUTCC / "data" / "valid.jsonl") + msgs(r for r in rows if items[r["id"]]["screen"] in held)
    R("split-cc4").shuffle(train)
    write(OUTCC4 / "data" / "train.jsonl", train)
    write(OUTCC4 / "data" / "valid.jsonl", valid)
    new = Counter(items[r["id"]]["cat"] for r in rows)
    print(f"split4: {len(rows)} new rows, {len(held)} of {len(groups)} screens in valid; pre-pass drops {dict(dropped)}",
          file=sys.stderr)
    m = Path("training/manifest-claude4.json")
    m.write_text(json.dumps(json.loads(m.read_text()) | {
        "base": "e4b-clean-claude2 edit rows", "split": {"newRows": sum(new.values()), "prepassDropped": dict(dropped),
                                                         "validScreens": len(held), "train": len(train), "valid": len(valid)}},
        indent=2) + "\n")
    R("samples-cc4").shuffle(rows)
    Path("training/samples-claude4.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows[:40]))


def check_cc4():
    """`gen.py check`: claude4's writer and teacher checks."""
    assert cc4_sim("pie test", "pytest") >= CC4_SOUND and cc4_sim("jason", "JSON") >= CC4_SOUND
    assert cc4_sim("get hub", "GitHub") >= CC4_SOUND and cc4_sim("load batch", "load_batch") >= CC4_SOUND
    assert cc4_sim("tomorrow", "pytest") < CC4_SOUND and cc4_sim("Grzegorz", "Rhys") < CC4_SOUND
    scr = "src/loader.py  def load_batch(rows):  tests/test_loader.py::test_empty FAILED  branch: fix-loader " * 6
    w = [{"app": "Ghostty", "window": "zsh", "screen": scr, "dictations": []} for _ in range(CC4_SCREENS)]
    spec = cc4_call(0)
    for sc, want in zip(w, spec):
        sc["dictations"] = [{"transcript": "ok run the tests again", "target": "Ok, run the tests again."}] * len(want["slots"])
    its, bad = cc4_items(0, w)
    plain = [it for it in its if it["cat"] not in {"d-screen-swap", "d-screen-case", "d-names-vocab", "d-list"} | CC_DIGITS]
    assert plain and all(cc4_target(it, {"label": "Dictated", "output": "Ok, run the tests again."}) for it in plain)
    it = plain[0]
    assert cc4_target(it, {"label": "Dictated", "output": "Ok, run the test_loader again."}) is None  # a screen word
    swap = {"id": "x", "cat": "d-screen-swap", "transcript": "check the load batch function", "context": {"text": scr},
            "said": "load batch", "term": "load_batch", "rule": {"target": "Check the load_batch function.",
                                                                 "must": ["load_batch"], "must_not": ["load batch"]}}
    ok = {"label": "Dictated", "output": "Check the load_batch function."}
    assert cc4_target(swap, ok) and cc4_target(swap, ok | {"output": "Check the load batch function."}) is None
    far = swap | {"transcript": "check the reader function", "said": "reader"}
    assert not cc4_screen_ok(far, "Check the load_batch function.")  # doesn't sound like anything said
    assert all(cc4_prompt(("d4", "s", k, 0)) for k in range(300))  # every family's note formats
    assert CC4_BANNED_RE.search("ask niamh") and not CC4_BANNED_RE.search("ask nia")
    rows = [{"id": "x", "screen": "s", "cat": "d-screen-swap", "term": "load_batch", "transcript": "the", "target": "The",
             "context": {"text": "Rafael"}}] * 5
    kept, drop = cc4_caps(rows * 40)
    assert len(kept) <= CC4_TERM_CAP and drop["term cap"]
    kept, drop = cc4_caps([r | {"id": str(i), "term": str(i)} for i, r in enumerate(rows * 40)])
    assert len(kept) == 3 and drop["name cap"]  # "Rafael" on every screen: 0.5% of 200 rows, at least 3
    print("cc4 check ok")


# ---------- claude6: edit rows shaped like real use (#156) ----------
# docs/reviews/2026-12-02-real-usage-profile.md: every adapter trained with claude4's dictation rows (short imperatives
# to a coding agent, kept as said) has its edit action overridden by the guard 18 times on the bench, on changes inside
# a longer selected passage; the same edit rows without them, 0. claude6 is claude5's rows plus Claude-written edit rows
# in claude4's settings (make_data_claude6.zsh), so the model sees both side by side and the selection is what tells an
# edit from a dictation:
#   - each writer call writes CC6_SCREENS screens (claude4's app mix, topics and busy screens) with CC6_ROWS edits over
#     each: a selection the user typed there (a draft prompt to the agent, a chat message, a note) of one sentence to a
#     passage, and a short spoken instruction, many worded like commands to the agent;
#   - CC6_MIX's kinds, weighted to one-span changes inside longer passages. e-real-change names X and Y ("change X to
#     Y", Pipeline.changeParts' shapes); e-real-command doesn't quote the old wording ("make the timeout thirty
#     seconds", "rename it to …"). Both, and e-real-delete, are a `correct` whose text is the writer's selection with
#     one span changed or removed and the rest byte for byte, kept when the teacher's pasted text is the same.
#     e-real-grammar, -shorter and -reword take the teacher's text after claude2's checks for those families;
#   - few person names, none Irish or Gaelic (CC4_BANNED_RE), CC6_NAME_CAP rows per first name.
# Second round: E2B on the rows above picked `correct` with an empty text for a change inside a passage whenever the
# screen was blank. The only empty-text rows it had seen (claude2's e-change-absent, X not in the selection) all have a
# blank screen, and every real-use row a busy one, so the screen stood in for "is X in the selection". Two more writer
# families (CC6_FAMS), each in its own calls so the first round's files and ids stay as they are:
#   - e6a: e-real-absent over the same busy screens. "change X to Y" where X is not in the selection: an empty
#     `correct`, as claude2's e-change-absent (kept when the teacher pastes nothing or the selection unchanged). In
#     about half, X is on the screen (said as spoken words, `x_screen` its spelling there): the screen never makes
#     the edit happen;
#   - e6b: the one-span kinds (CC6_BLANK_MIX) with no screen at all, written as such: CC6_BLANK_BRIEF, a selection of
#     several sentences, an empty context (rendered `<screen app="" window="">` with an empty body).
OUTCC6 = OUT / "claude6"
CC6_FAMS = {"e6": "CC6_CALLS", "e6a": "CC6A_CALLS", "e6b": "CC6B_CALLS"}  # writer file prefix: its calls' env variable
CC6_BLANK_MIX = {"e-real-change": 0.4, "e-real-command": 0.4, "e-real-delete": 0.2}
CC6_BLANK_LEN = {"3 or 4 sentences": 0.5, "5 to 7 sentences": 0.5}
CC6_WHERE = {"a draft prompt to a coding agent in a terminal": 0.85, "a team chat message": 0.08,
             "a note, an issue comment or a review comment": 0.07}  # CC4_APPS' shares
CC6_ON = {True: " X is on the screen, in a part of it that is not the selection (an identifier, file, tool or product "
                "name, value or word shown there, said as ordinary spoken words): the screen must not make the edit "
                "happen. Add \"x_screen\": X exactly as the screen spells it",
          False: " X is nowhere on the screen either, in any form"}
CC6_SCREENS, CC6_ROWS = 3, 4  # screens per writer call, edits per screen
CC6_MIX = {"e-real-change": 0.3, "e-real-command": 0.3, "e-real-delete": 0.1, "e-real-grammar": 0.1, "e-real-shorter": 0.1,
           "e-real-reword": 0.1}
CC6_SPAN = ("e-real-change", "e-real-command", "e-real-delete")  # one span changes, the rest byte for byte
CC6_LEN = {"one sentence": 0.15, "2 or 3 sentences": 0.4, "4 to 7 sentences": 0.45}  # the selection; others: CC6_LEN_FREE
CC6_LEN_FREE = {"one sentence": 0.25, "2 or 3 sentences": 0.45, "4 to 6 sentences": 0.3}
CC6_PERSON = 0.08  # edits asked to involve a person's name (real use: 2 of 105 gained words are first names)
CC6_NAME_CAP = 6  # rows per person first name, anywhere in the row (a screen's rows share its names)
CC6_NOTES = {
    "e-real-change": "the utterance names a word, phrase, name, number, day or time X of the selection and what to put "
                     "there: \"change X to Y\", \"replace X with Y\", \"swap X for Y\", \"X should be Y\", \"change the "
                     "word X to Y\". X occurs exactly once in the selection. \"text\" is the selection with only that "
                     "span changed. Add \"old\": the exact span of the selection that changes, and \"new\": what "
                     "replaces it",
    "e-real-command": "the utterance sounds like a command to a coding agent and doesn't quote the old wording (\"make "
                      "the timeout thirty seconds\", \"rename it to fetch user\", \"set the retries to five\", \"use "
                      "port eight thousand instead\", \"bump it to version three\", \"make that Thursday\", \"it's the "
                      "staging branch, not main\", \"move the call to four pm\"): one value, name, number, day or time "
                      "in the selection changes, nothing else. Add \"old\": the exact span of the selection that "
                      "changes, as small as it can be, and \"new\": what replaces it",
    "e-real-delete": "the utterance removes one sentence or clause (\"delete the last sentence\", \"remove the part "
                     "about the logs\", \"drop the second sentence\", \"take out the bit about caching\"): \"text\" is "
                     "the selection without it, nothing else changed",
    "e-real-grammar": "the selection has two to four grammar slips or typos, as hurried typing has; the utterance asks "
                      "to fix them (\"fix the grammar\", \"fix the typos\", \"correct the spelling\", \"clean up the "
                      "grammar\"): \"text\" has only those fixed, the wording kept",
    "e-real-shorter": "\"make it shorter\", \"tighten this up\", \"cut it down\", \"trim this\": \"text\" keeps the core "
                      "instruction or fact in the selection's own words, at most two thirds of its length",
    "e-real-absent": "the utterance asks to change a word, phrase, name, number or identifier X that is NOT in the "
                     "selection, in any form, spelling or inflection, and isn't a word for the selection itself: "
                     "\"change X to Y\", \"replace X with Y\", \"swap X for Y\", \"X should be Y\". X is something this "
                     "user could well have meant in this work (they misremember what the draft says), so the "
                     "instruction sounds like any other. There is nothing to change: \"action\" is \"correct\" and "
                     "\"text\" is \"\" (empty). Add \"x\": X as the utterance says it",
    "e-real-reword": "a rewording or tone change (\"reword this\", \"say it more clearly\", \"make it more polite\", "
                     "\"make this more direct\", \"make it friendlier\"): \"text\" says the same with every fact, name "
                     "and identifier kept",
}
CC6_BRIEF = """Write voice-edit rows for real use. The user is a software developer who mostly works with a coding \
agent in a terminal, and sometimes in team chat, notes, a browser or a desktop AI chat app. They select text they \
wrote there and speak a short instruction that edits it.

Write {n} screens. Each screen is the focused window as the user sees it: {lo} to {hi} characters, busy like a real \
one: among lowercase paths, commands and output, about 15 to 25 distinct capitalized terms that aren't ordinary words \
(CamelCase class, type and component names, product, tool and library names, capitalized file names such as README.md \
or Dockerfile, test names), and the agent's recent messages and tool calls. "app" is the app's name (Ghostty, \
Terminal, iTerm2, Slack, Discord, Notes, Safari, Chrome, Arc, Claude, ChatGPT) and "window" its title. Each screen \
has its own invented project, files and identifiers; don't reuse them across screens. People are rare: most terminal \
screens show none, a chat shows its two or three authors.

Over each screen write the edits listed for it, in order, each of the kind given:
- "selection": the text the user selected, which they wrote in that window in their own plain words: a draft \
instruction to the agent, a chat message, a note paragraph, a review comment. Prose of the length its line asks for, \
as someone types or dictates it. The screen shows the first edit's selection where it was typed (the agent's input \
line, the message box, the note); the other selections are later drafts and need not be on the screen.
- "utterance": what the user said, as the Parakeet recognizer writes speech: mostly sentence case with a final \
period, sometimes lowercase with no punctuation; numbers as words ("thirty", "eight thousand eighty"), code terms as \
ordinary spoken words. 2 to 12 words. Many sound exactly like the commands this user dictates to the agent: only the \
selection makes them an edit of the draft.
- "action": "correct" when the kind fixes or changes part of the selection and keeps the rest, "edit" when it \
rewrites or shortens it.
- "text": the whole selection after the edit.

Rules for every edit:
- The instruction is applied to the selection's wording. It is never carried out, answered or pasted in, and \
nothing changes in the code or files on screen.
- Whatever the instruction doesn't touch comes back exactly as in the selection: every other word, number, name, \
capital, comma and space.
- New words are written in the selection's style: digits where it writes such numbers in digits, a name \
capitalized, an identifier spelled as the screen shows it when the user means one that is there.
- Vary the selections (what is asked of the agent or told to a teammate), the instructions' wording and what \
changes; no two alike.
- People's names: none, in selections and instructions too, unless an edit's line asks for one; then an ordinary \
first name from any of many origins that starts with {letters}, as do the few people on a screen. No Irish or Gaelic \
names at all.

{screens}

Reply {{"rows": [one object per screen, in order]}}. Each screen: {{"app": "...", "window": "...", "screen": "...", \
"edits": [{{"selection": "...", "utterance": "...", "action": "...", "text": "..."}} plus the fields a kind asks for, \
one per edit listed, in order]}}"""


CC6_BLANK_BRIEF = """Write voice-edit rows for real use. The user is a software developer who mostly works with a \
coding agent in a terminal, and sometimes in team chat, notes, a browser or a desktop AI chat app. They select text \
they wrote there and speak a short instruction that edits it.

These rows have no screen: the app gave no screen text, so the selection and the utterance are all there is. Write \
the {n} edits listed, in order, each of the kind given:
- "selection": the text the user selected, which they wrote in their own plain words: what its line says, about \
its line's project, with that project's invented files, identifiers and values. Prose of the length its line asks \
for, as someone types or dictates it.
- "utterance": what the user said, as the Parakeet recognizer writes speech: mostly sentence case with a final \
period, sometimes lowercase with no punctuation; numbers as words ("thirty", "eight thousand eighty"), code terms as \
ordinary spoken words. 2 to 12 words. Many sound exactly like the commands this user dictates to the agent: only the \
selection makes them an edit of the draft.
- "action": "correct".
- "text": the whole selection after the edit.

Rules for every edit:
- The instruction is applied to the selection's wording. It is never carried out, answered or pasted in.
- Whatever the instruction doesn't touch comes back exactly as in the selection: every other word, number, name, \
capital, comma and space.
- New words are written in the selection's style: digits where it writes such numbers in digits, a name \
capitalized, an identifier in the casing the selection's own identifiers have.
- Vary the selections (what is asked of the agent or told to a teammate), the instructions' wording, what changes \
and where in the selection it is (start, middle, end); no two alike.
- People's names: none, in selections and instructions too, unless an edit's line asks for one; then an ordinary \
first name from any of many origins that starts with {letters}. No Irish or Gaelic names at all.

{edits}

Reply {{"rows": [{{"selection": "...", "utterance": "...", "action": "correct", "text": "..."}} plus the fields a kind \
asks for, one per edit listed, in order]}}"""


def cc6_call(k, fam="e6"):
    """Writer call k of family `fam` (CC6_FAMS): its screens, [{"app", "topic", "slots": [(cat, selection length,
    person, …)]}], the same on every run. e6a: every slot e-real-absent, with whether X is on the screen. e6b: one
    screenless group of slots, each with where the selection was typed and its project."""
    r = R(f"cc{fam[1:]}-{k}")
    kinds = list(CC4_APPS)
    if fam == "e6b":
        pick = lambda d: r.choices(list(d), list(d.values()))[0]
        return [{"slots": [(pick(CC6_BLANK_MIX), pick(CC6_BLANK_LEN), r.random() < CC6_PERSON,
                            f"{pick(CC6_WHERE)}, in {r.choice(CC4_TOPICS)}") for _ in range(CC6_SCREENS * CC6_ROWS)]}]
    screens = []
    for _ in range(CC6_SCREENS):
        kind = r.choices(kinds, [CC4_APPS[a][0] for a in kinds])[0]
        slots = []
        for _ in range(CC6_ROWS):
            cat = "e-real-absent" if fam == "e6a" else r.choices(list(CC6_MIX), list(CC6_MIX.values()))[0]
            lens = dict(list(CC6_LEN.items())[1:]) if cat == "e-real-delete" else CC6_LEN if cat in CC6_SPAN else CC6_LEN_FREE
            slots.append((cat, r.choices(list(lens), list(lens.values()))[0], r.random() < CC6_PERSON)
                         + ((r.random() < 0.5,) if fam == "e6a" else ()))
        screens.append({"app": r.choice(CC4_APPS[kind][1]), "topic": r.choice(CC4_TOPICS), "slots": slots})
    return screens


def cc6_prompt(p):
    fam, k = p[0], p[2]
    letters = ", ".join(sorted(R(f"cc{fam[1:]}-letters-{k}").sample("ABCDEFGHIJKLMNOPRSTVWYZ", 3)))
    person = lambda yes: " It involves a person's first name." if yes else ""
    if fam == "e6b":
        slots = cc6_call(k, fam)[0]["slots"]
        rows = [f"{j}. {cat}: {CC6_NOTES[cat]}. Selection of {n}: {where}.{person(who)}"
                for j, (cat, n, who, where) in enumerate(slots, 1)]
        return CC6_BLANK_BRIEF.format(n=len(slots), letters=letters, edits="\n".join(rows))
    screens = []
    for i, sc in enumerate(cc6_call(k, fam), 1):
        rows = [f"  {j}. {cat}: {CC6_NOTES[cat]}{CC6_ON[on[0]] if on else ''}. Selection of {n}.{person(who)}"
                for j, (cat, n, who, *on) in enumerate(sc["slots"], 1)]
        screens.append(f"Screen {i}: {sc['app']}. The project: {sc['topic']}.\n" + "\n".join(rows))
    return CC6_BRIEF.format(n=CC6_SCREENS, lo=CC4_SCREEN[0], hi=CC4_SCREEN[1], letters=letters, screens="\n\n".join(screens))


def cc6_flat(s):
    return " ".join(s.split())


def cc6_removed(sel, text):
    """`text` is `sel` with one stretch taken out (spaces aside): what's left of it after their common start ends `sel`."""
    a, b = cc6_flat(sel), cc6_flat(text)
    return len(b) < len(a) and a.endswith(b[len(os.path.commonprefix([a, b])):])


def cc6_items(k, screens, fam="e6"):
    """Writer call k's screens as teacher inputs (the writer's text as `rule`), a row dropped when it breaks the brief,
    a screen when its edits don't line up with the call's slots. e6b: `screens` is the call's edits, with no screen (an
    empty context), each selection of three sentences or more. Returns (items, rows dropped)."""
    out, bad = [], 0
    spec = cc6_call(k, fam)
    blank = fam == "e6b"
    if blank:
        screens = [{"edits": screens}]
    s = lambda o, key: o.get(key).strip() if isinstance(o, dict) and isinstance(o.get(key), str) else ""
    for si, (sc, want) in enumerate(zip(screens if isinstance(screens, list) else [], spec)):
        es = sc.get("edits") if isinstance(sc, dict) else None
        ctx = {} if blank else {"appName": s(sc, "app"), "windowTitle": s(sc, "window"), "text": s(sc, "screen")}
        lo, hi = CC4_SCREEN
        if not isinstance(es, list) or len(es) != len(want["slots"]) or not blank and not (
                ctx["appName"] and lo * 0.6 <= len(ctx["text"]) <= min(hi * 1.5, 3000)):
            bad += len(want["slots"])
            continue
        for ei, (e, (cat, *more)) in enumerate(zip(es, want["slots"])):
            sel, t, text, old, new = (s(e, key) for key in ("selection", "utterance", "text", "old", "new"))
            absent = cat == "e-real-absent"
            ok = (4 <= len(sel.split()) <= 170 and 2 <= len(t.split()) <= 16
                  and (not blank or len(re.findall(r"[.!?](?:\s|$)", sel)) >= 3)
                  and (absent or text and cc6_flat(text) != cc6_flat(sel) and norm(text) != norm(t)))
            if ok and absent:  # X as said, in no form in the selection; on the screen or not as its slot says
                x, xs, m, scr = s(e, "x"), s(e, "x_screen"), CHANGE_RE.match(t), ctx["text"]
                ok = bool(m and x and not text and x.lower() in (m.group(1) or m.group(2) or "").lower()
                          and not cc3_has(sel, x, False)
                          and (xs and cc3_has(scr, xs, False) and not cc3_has(sel, xs, False)
                               and (xs.lower() == x.lower() or cc4_sim(x, xs) >= CC4_SOUND)
                               if more[2] else not cc3_has(scr, x, False)))
            elif ok and cat in ("e-real-change", "e-real-command"):  # the rule: the selection with the one span changed
                ok = (old and new and sel.count(old) == 1 and cc3_has(sel, old, True) and old.lower() != new.lower()
                      and len(old.split()) <= 6 and len(new.split()) <= 8
                      and cc6_flat(sel.replace(old, new)) == cc6_flat(text)
                      and (cat == "e-real-command" or CHANGE_RE.match(t)))
                text = sel.replace(old, new)
            elif ok and cat == "e-real-delete":
                gone = len(sel.split()) - len(text.split())
                ok = cc6_removed(sel, text) and 2 <= gone <= 0.7 * len(sel.split())
            elif ok and cat == "e-real-grammar":
                ok = difflib.SequenceMatcher(None, norm(sel), norm(text), autojunk=False).ratio() >= 0.6
            if ok:
                out.append({"id": f"{fam}-{k}-{si}-{ei}", "cat": cat, "transcript": t, "selection": sel, "context": ctx,
                            "screen": f"{fam[2:]}{k}-{si}", "rule": {"text": text}} | ({"onScreen": more[2]} if absent else {}))
            else:
                bad += 1
    return out, bad + sum(len(sc["slots"]) for sc in spec[len(screens) if isinstance(screens, list) else 0:])


def teach_cc6():
    """OUTCC6/teach.jsonl: the written rows that keep the brief, not personal, no banned name, each selection once, not
    contaminated. Counts in OUTCC6/teach_stats.json."""
    checker, out, personal, st, seen = Checker(), [], cc_personal(), Counter(), set()
    for f in sorted((OUTCC6 / "write").glob("*.json")):
        fam, _, k = f.stem.split("-")
        st["written"] += CC6_SCREENS * CC6_ROWS
        its, bad = cc6_items(int(k), jl(f), fam)
        st["brief"] += bad
        for it in its:
            key = cc6_flat(it["selection"].lower())
            if personal and personal.search(cc_text(it)):
                st["personal"] += 1
            elif CC4_BANNED_RE.search(cc_text(it)):
                st["banned name"] += 1
            elif key in seen:  # one edit per selection: no passage on both sides of the split
                st["duplicate"] += 1
            elif checker.reason(it | {"target": it["rule"]["text"] or None}):
                st["contaminated"] += 1
            else:
                seen.add(key)
                out.append(it)
    level_only(out, "clean")
    write(OUTCC6 / "teach.jsonl", out)
    (OUTCC6 / "teach_stats.json").write_text(json.dumps(dict(st), indent=1) + "\n")


def cc6_target(it, res):
    """What the teacher's reply pasted, as a target, or None. A span kind: the writer's text (its selection with the
    one span changed or removed) as a `correct`, when the teacher pasted the same. Grammar: the teacher's text when it
    has the writer's words. Shorter and reword: the teacher's text after claude2's checks (cc_target's e-shorter,
    teacher_target). Never the selection unchanged, the instruction itself or an insert. e-real-absent: an empty
    `correct` when the teacher pasted nothing or the selection as it was (cc_target's e-change-absent)."""
    act = {"Replaced": "replace", "Corrected": "correct", "Edited": "edit"}.get(res.get("label"))
    out, sel, rule = (res.get("output") or "").strip(), it["selection"], it["rule"]["text"]
    if it["cat"] == "e-real-absent":
        return ej("correct", "") if res.get("label") == "Nothing" or res.get("label") and out == sel.strip() else None
    if not act or not out or cc6_flat(out) == cc6_flat(sel) or norm(out) == norm(it["transcript"]):
        return None
    if it["cat"] in CC6_SPAN:
        return ej("correct", rule) if cc6_flat(out) == cc6_flat(rule) else None
    if act == "replace":
        return None
    if it["cat"] == "e-real-grammar":
        return ej("correct", out) if norm(out) == norm(rule) else None
    if it["cat"] == "e-real-shorter":
        ws = norm(out)
        return ej("edit", out) if len(out) <= 0.75 * len(sel) and sum(x in set(norm(sel)) for x in ws) >= 0.8 * len(ws) else None
    return teacher_target(it, ej("edit", out)) if act == "edit" else None


def build_cc6():
    """OUTCC6/items.jsonl: the agreed rows within CC6_NAME_CAP rows per first name, and manifest-claude6.json."""
    skipped = {}
    rows = taught(OUTCC6, skipped, cc6_target)
    kept, drop = cc4_caps(rows, CC6_NAME_CAP)
    stats = json.loads((OUTCC6 / "teach_stats.json").read_text())
    kind = lambda it: f"{it['id'].split('-')[0]} {it['cat']}"  # by writer family too
    teach = Counter(kind(it) for it in jl(OUTCC6 / "teach.jsonl"))
    agreed, n = Counter(kind(it) for it in rows), sum(teach.values())
    by_kind = {c: f"{agreed[c]}/{teach[c]}" for c in sorted(teach)}
    print(f"claude6: written {stats.get('written', 0)}, to teacher {n}, agreed {len(rows)} ({len(rows) / max(n, 1):.0%}), "
          f"kept {len(kept)}; writer drops {stats}; caps {dict(drop)}; agreed of sent by kind {by_kind}", file=sys.stderr)
    personal = cc_personal()
    assert not personal or not any(personal.search(cc_text(it)) for it in kept), "personal data in items"
    build(OUTCC6, level_only(kept, "clean"), skipped | {
        "caps": dict(drop), "teacherAgreed": len(rows), "toTeacher": n, "agreedOfSentByFamily": by_kind,
        "keptByFamily": dict(sorted(Counter(kind(it) for it in kept).items())),
        "absentWithXOnScreen": sum(it.get("onScreen", False) for it in kept)}, Path("training/manifest-claude6.json"))


def split_cc6():
    """OUTCC6/data: claude5's rows (train and valid as built) plus the new edit rows, about 4% of their screens (a
    screen's rows together; a selection is in one row only) in valid."""
    items = {i["id"]: i for i in jl(OUTCC6 / "items.jsonl")}
    rows = jl(OUTCC6 / "rendered.jsonl")
    leaks = [f"{r['id']}: {why}" for r in rows if (why := level_leak(r, "clean"))]
    assert not leaks, f"{len(leaks)} rows aren't clean prompts, e.g. {leaks[:3]}"
    assert all("<selection>" in r["messages"][1]["content"] and r["messages"][-1]["content"] == items[r["id"]]["target"]
               for r in rows), "an edit row didn't render as one"
    held, every = set(), {items[r["id"]]["screen"] for r in rows}
    for fam in ("", "a", "b"):  # each writer family's own 4%, so a later family doesn't move an earlier one's rows
        groups = sorted(g for g in every if (g[0] if g[0] in "ab" else "") == fam)
        R(f"split-cc6{fam}").shuffle(groups)
        held |= set(groups[:round(len(groups) * 0.04)])
    groups = every
    msgs = lambda rs: [{"messages": r["messages"]} for r in rs]
    base = OUT / "claude5" / "data"
    train = jl(base / "train.jsonl") + msgs(r for r in rows if items[r["id"]]["screen"] not in held)
    valid = jl(base / "valid.jsonl") + msgs(r for r in rows if items[r["id"]]["screen"] in held)
    R("split-cc6").shuffle(train)
    write(OUTCC6 / "data" / "train.jsonl", train)
    write(OUTCC6 / "data" / "valid.jsonl", valid)
    edits = sum("<selection>" in r["messages"][1]["content"] for r in train)
    print(f"split-cc6: {len(rows)} new rows, {len(held)} of {len(groups)} screens in valid; train {len(train)} rows, "
          f"{edits} edits ({edits / len(train):.1%})", file=sys.stderr)
    m = Path("training/manifest-claude6.json")
    m.write_text(json.dumps(json.loads(m.read_text()) | {
        "base": "claude5", "split": {"newRows": len(rows), "validScreens": len(held), "train": len(train),
                                     "valid": len(valid), "trainEdits": edits}}, indent=2) + "\n")
    R("samples-cc6").shuffle(rows)
    Path("training/samples-claude6.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows[:40]))


def check_cc6():
    """`gen.py check`: claude6's writer and teacher checks."""
    assert all(cc6_prompt((fam, "s", k, 0)) for k in range(200) for fam in CC6_FAMS)
    sel = "Add a retry to the upload job with a timeout of 10 seconds. Keep the old logging. Run the tests after."
    assert cc6_removed(sel, sel.replace(" Keep the old logging.", "")) and cc6_removed(sel, sel[:59]) and cc6_removed(sel, sel[60:])
    assert not cc6_removed(sel, sel.replace("10", "30")) and not cc6_removed(sel, sel.replace("old ", "").replace("after", ""))
    scr = "src/upload.py  class UploadJob  tests/test_upload.py::test_retry FAILED  branch: fix-upload " * 8
    spec = cc6_call(0)
    edit = {"e-real-change": {"utterance": "Change ten to thirty.", "old": "10", "new": "30", "text": sel.replace("10", "30")},
            "e-real-command": {"utterance": "make the timeout thirty seconds", "old": "10", "new": "30", "text": sel.replace("10", "30")},
            "e-real-delete": {"utterance": "Delete the second sentence.", "text": sel.replace(" Keep the old logging.", "")},
            "e-real-grammar": {"selection": sel.replace("Keep", "keeps"), "utterance": "fix the grammar", "text": sel},
            "e-real-shorter": {"utterance": "Make it shorter.", "text": "Add a retry to the upload job. Run the tests after."},
            "e-real-reword": {"utterance": "say it more clearly", "text": "Give the upload job a retry with a 10 second timeout, keep "
                                                                         "the old logging, then run the tests."}}
    w = [{"app": "Ghostty", "window": "zsh", "screen": scr,
          "edits": [{"selection": sel, "action": "correct"} | edit[c] for c, *_ in sc["slots"]]} for sc in spec]
    its, bad = cc6_items(0, w)
    assert len(its) == CC6_SCREENS * CC6_ROWS and not bad
    for it in its:
        good = edit[it["cat"]]["text"]
        label = "Edited" if it["cat"] in ("e-real-shorter", "e-real-reword") else "Corrected"
        assert cc6_target(it, {"label": label, "output": good}) == ej("correct" if label == "Corrected" else "edit", good), it["cat"]
        wrong = [it["selection"], it["transcript"], "Thirty."] + ([] if it["cat"] == "e-real-reword" else [good.replace(
            "Run the tests after", "Then run every single test twice over")])
        assert all(cc6_target(it, {"label": label, "output": x}) is None for x in wrong), it["cat"]
        assert cc6_target(it, {"label": "insertAfter", "output": good}) is None
    twice = {"old": "the", "new": "a", "utterance": "change the to a", "text": sel.replace("the", "a")}  # "the" occurs twice
    si, ei = next((i, j) for i, sc in enumerate(spec) for j, slot in enumerate(sc["slots"]) if slot[0] in CC6_SPAN[:2])
    w[si]["edits"][ei] = w[si]["edits"][ei] | twice
    assert cc6_items(0, w)[1] == 1
    assert cc6_items(0, w[1:])[1] >= CC6_ROWS and cc6_items(0, [w[1] | {"edits": []}] + w[1:])[1] == CC6_ROWS
    rows = [{"id": str(i), "cat": "e-real-change", "transcript": "the", "target": "The", "context": {"text": "Rafael"}} for i in range(40)]
    kept, drop = cc4_caps(rows, CC6_NAME_CAP)
    assert len(kept) == CC6_NAME_CAP and drop["name cap"]
    # e6a: X in no form in the selection; on the screen, or not, as the slot says
    spec = cc6_call(0, "e6a")
    on = {True: {"utterance": "Change upload job to import job.", "x": "upload job", "x_screen": "UploadJob"},
          False: {"utterance": "replace the cache with the queue", "x": "cache"}}
    sel = "Add a retry to the sync task with a timeout of 10 seconds. Run the tests after."
    w = [{"app": "Ghostty", "window": "zsh", "screen": scr,
          "edits": [{"selection": sel, "action": "correct", "text": ""} | on[slot[3]] for slot in sc["slots"]]} for sc in spec]
    its, bad = cc6_items(0, w, "e6a")
    assert len(its) == CC6_SCREENS * CC6_ROWS and not bad and {it["onScreen"] for it in its} == {True, False}
    assert all(it["id"].startswith("e6a-0-") and it["screen"].startswith("a0-") and it["rule"]["text"] == "" for it in its)
    for res, want in (({"label": "Nothing", "output": ""}, True), ({"label": "Corrected", "output": sel}, True), ({}, False),
                      ({"label": "Corrected", "output": sel.replace("sync", "import")}, False)):
        assert (cc6_target(its[0], res) == ej("correct", "")) == want, res
    for e in ({"selection": sel + " Keep the cache warm and the upload job idle."},  # X is in the selection
              {"text": sel}, {"utterance": "make the timeout thirty seconds"}, {"x": ""}):
        assert cc6_items(0, [w[0] | {"edits": [w[0]["edits"][0] | e] + w[0]["edits"][1:]}] + w[1:], "e6a")[1] == 1, e
    si, ei = next((i, j) for i, sc in enumerate(spec) for j, slot in enumerate(sc["slots"]) if slot[3])
    es = [e | ({"x_screen": "ParquetShard"} if j == ei else {}) for j, e in enumerate(w[si]["edits"])]  # not on the screen
    assert cc6_items(0, w[:si] + [w[si] | {"edits": es}] + w[si + 1:], "e6a")[1] == 1
    si, ei = next((i, j) for i, sc in enumerate(spec) for j, slot in enumerate(sc["slots"]) if not slot[3])
    es = [e | ({"utterance": "replace the branch with the queue", "x": "branch"} if j == ei else {}) for j, e in enumerate(w[si]["edits"])]
    assert cc6_items(0, w[:si] + [w[si] | {"edits": es}] + w[si + 1:], "e6a")[1] == 1  # "branch" is on the screen
    # e6b: no screen, an empty context, three sentences or more
    slots = cc6_call(0, "e6b")[0]["slots"]
    assert len(slots) == CC6_SCREENS * CC6_ROWS and {s[0] for s in slots} <= set(CC6_BLANK_MIX)
    sel = "Add a retry to the upload job with a timeout of 10 seconds. Keep the old logging. Run the tests after."
    w = [{"selection": sel, "action": "correct"} | edit[cat] for cat, *_ in slots]
    its, bad = cc6_items(0, w, "e6b")
    assert len(its) == len(slots) and not bad and all(it["context"] == {} and it["screen"] == "b0-0" for it in its)
    assert all(cc6_target(it, {"label": "Corrected", "output": edit[it["cat"]]["text"]}) for it in its)
    short = "Add a retry with a timeout of 10 seconds. Keep the old logging."
    two = {"selection": short, "text": short.replace("10", "30").replace(" Keep the old logging.", "")}
    assert cc6_items(0, [w[0] | two] + w[1:], "e6b")[1] == 1 and cc6_items(0, w[1:], "e6b")[1] == len(slots)
    print("cc6 check ok")


# ---------- v11: a self-correction that replaces part of what was said (#186) ----------
# "Let's meet on Tuesday at the cafe, no, the library": the fix replaces one phrase and the details around it stay.
# v7's correction rows are mostly a whole swap at the end of a short sentence. v11 is v7's items, byte for byte, plus
# rows Claude writes (write-11, `claude -p`) and a second Claude checks as the teacher on the default prompts
# (PoptalkDatagen pipeline --prompts default); a row is kept when code accepts its shape (v11_rule) and the teacher's
# reply agrees with the writer's target (cc_target).
# d-scope-fix   a correction whose fix replaces one phrase: the nearest one (the words before it stay) or an earlier one
#               of its kind (the words between stay too); half with more said after the fix
# d-scope-keep  the same cue words as content, kept: an answer, an apology, "actually" as an adverb, "no later than",
#               "not the …", "make that a priority", a new sentence opening with No / Sorry / Wait / Actually
# Size: 36 + 12 calls of 20 rows, ~5% of v7's train rows before drops (v7: d-correction-text 511, d-keep-lead 358).

OUT11 = OUT / "v11"
V11_CALLS = {"fix": 36, "keep": 12}
V11_ROWS = 20
V11_KINDS = ["places and rooms", "days of the week", "first names", "clock times", "verbs (what to do)", "objects and things",
             "months and dates", "adjectives and descriptions", "street and shop names", "people's roles (the plumber, my manager)"]
V11_CUES = ["no", "no wait", "sorry", "I mean", "actually", "or rather", "make that", "no, make that", "wait", "I meant"]
V11_AVOID = ["Tom", "Mike", "Daniel", "Lena", "Elena", "Rashid", "Grace", "Owen", "Hannah", "Victor", "bagels", "front desk",
             "mailroom", "Elm Street", "Oak Street", "Denver", "Boulder", "cafe", "library", "main hall", "Nadia", "Felix",
             "Jonas", "dentist", "invoice", "folder", "painters", "spare key", "noodle", "Harbor", "Canal", "Ingrid", "Marta",
             "newsletter", "storage unit", "Dmitri", "Paolo", "florist", "courier", "parcel", "Riverton", "Lakeside"]
V11_FIX = """Write {n} dictations in which the speaker corrects ONE phrase mid-speech, and everything else they said \
stays. The point of these rows: the fix replaces only the phrase it corrects, never the details around it.

Shapes, spread evenly over the {n} rows:
- near: the fix replaces the phrase right before the cue, and other details said earlier in the same sentence stay \
("book the van for Friday at the depot, no, at the warehouse" → "Book the van for Friday at the warehouse.").
- far: the fix replaces an earlier phrase of its own kind, and the words between it and the cue stay ("the picnic is \
on Sunday in the park sorry Saturday" → "The picnic is on Saturday in the park.").
- In about half of all rows the speaker keeps talking after the fix ("…, I mean Rosa, to bring the cables before \
ten"), and that tail stays.
- About 1 row in 4 has two or three sentences, with the correction in only one of them.
- 2 of the {n} rows have two separate corrections.

What is corrected in this call: mostly {kinds}, and some of anything else. The wrong phrase and the fix are 1 to 4 \
words. Never a number with a unit ("six days, no, months"), and no spelled-out letters.
Cues, spread evenly: {cues}. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation ("…at the depot no at the warehouse"), half sentence case with \
commas around the cue. 9 to 45 words. No screen, no vocabulary: plain speech.
Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "shape": "near" | "far", "wrong": "the corrected-away phrase, \
exactly as in the transcript", "cue": "the cue, exactly as in the transcript", "right": "the fix, exactly as in \
the transcript", "kept": ["2 or 3 short phrases from the transcript, before and after the correction, that must \
still be in the target"]}}
For a row with two corrections, give the first one in wrong / cue / right, and add "more": [{{"wrong": ..., \
"cue": ..., "right": ...}}]."""
V11_KEEP = """Write {n} dictations with NO self-correction, in which a word that often marks one is plain content \
and stays. Each has two details of the same kind near that word (two places, two days, two names, two times), so a \
careless reader could take it for a correction. Spread evenly over:
- "no" as an answer or a tag ("is it at the depot? no, the warehouse is closed today"; "we can still move it, no?")
- "no" as a determiner or in a set phrase ("by Friday, no later than noon"; "no parking at the east gate")
- "not" contrasts ("on Saturday at the park, not the beach")
- "sorry" as an apology, "wait" as a verb or a request ("wait for Rosa at the depot")
- "actually" as an adverb ("it is actually in the warehouse behind the depot")
- "rather" ("I'd rather take the Friday train than the Saturday one"), "make that a …" ("let's make that a rule")
- "I mean" as a verb with an object ("that's what I mean by early")
- a new sentence that opens with No, Sorry, Wait or Actually after a complete one, adding to it without undoing \
it ("The van is booked for Friday. Actually, it has a ramp too.")
The target keeps every word in order: only capitals and punctuation change. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation, half sentence case. 8 to 40 words. No screen, no vocabulary.
Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "cue": "the kept word or phrase, as in the transcript"}}"""


def v11_plan():
    return [(kind, "s", k, V11_ROWS) for kind, n in V11_CALLS.items()
            for k in range(int(os.environ.get(f"V11_{kind.upper()}", n)))]


def v11_prompt(p):
    kind, _, k, n = p
    r = R(f"v11-{kind}-{k}")
    topics, avoid = ", ".join(r.sample(V10_TOPICS, 4)), ", ".join(V11_AVOID)
    if kind == "keep":
        return V11_KEEP.format(n=n, topics=topics, avoid=avoid)
    kinds = ", ".join(V11_KINDS[(k + j) % len(V11_KINDS)] for j in (0, 3, 7))
    return V11_FIX.format(n=n, topics=topics, avoid=avoid, kinds=kinds, cues=", ".join(f'"{c}"' for c in V11_CUES))


V11_FILLERS = {"um", "uh", "er", "erm", "uhm"}


def v11_bare(s):
    """Words that must line up between a transcript and the writer's target: all but hesitations. Numbers stay as
    said there; the teacher's reply may write digits, which cc_target allows."""
    return [w for w in norm(s) if w not in V11_FILLERS]


def v11_find(words, phrase, start=0):
    """The first index at or after `start` where `phrase`'s words sit in `words`, or -1."""
    n = len(phrase)
    return next((i for i in range(start, len(words) - n + 1) if words[i:i + n] == phrase), -1) if n else -1


def v11_rule(kind, row):
    """A written row's checked shape as the teacher's `rule` ({target, must, must_not}), or the reason it breaks the
    brief. A keep row's target is its transcript's words. A fix row's target is its transcript's words with each wrong
    phrase replaced by its fix and each cue and fix said after it removed; the kept phrases are in both."""
    s = lambda k: row.get(k).strip() if isinstance(row.get(k), str) else ""
    t, y, cue = s("transcript"), s("target"), s("cue")
    if not (t and y and cue and 6 <= len(t.split()) <= 60 and y[0].isupper() and y[-1] in ".!?"):
        return "form"
    said = v11_bare(t)
    if kind == "keep":
        if said != v11_bare(y) or v11_find(norm(y), norm(cue)) < 0:
            return "keep-words"
        return {"target": y, "must": [cue]}
    fixes = [row] + [m for m in row.get("more") or [] if isinstance(m, dict)]
    want, must, must_not, at = list(said), [], [], 0
    numeric = lambda ws: any(w in NUMBER_WORDS or re.search(r"\d", w) for w in ws)  # the teacher may write digits
    for f in fixes:
        wrong, c, right = (v11_bare(f.get(k) or "") for k in ("wrong", "cue", "right"))
        if not (wrong and right and wrong != right and norm(f.get("cue") or "")):
            return "fix-parts"
        i = v11_find(want, wrong, at)
        j = v11_find(want, c + right, i + len(wrong)) if i >= 0 else -1
        if j < 0:
            return "fix-order"
        want = want[:i] + right + want[i + len(wrong):j] + want[j + len(c) + len(right):]
        at = i + len(right)
        if not numeric(right):
            must.append(f["right"].strip())
        gone = [w for w in wrong if w not in want and len(w) > 2 and not numeric([w])]
        if not gone and not numeric(wrong):
            return "nothing-gone"
        must_not += gone
        if v11_find(norm(y), norm(f["cue"])) >= 0 and v11_find(norm(t), norm(f["cue"])) >= 0 and (
                norm(y).count(norm(f["cue"])[0]) >= norm(t).count(norm(f["cue"])[0])):
            return "cue-kept"
    kept = [k.strip() for k in row.get("kept") or [] if isinstance(k, str) and k.strip()]
    if want != v11_bare(y):
        return "fix-words"
    if len(kept) < 2 or not all(v11_find(v11_bare(y), v11_bare(k)) >= 0 and v11_find(said, v11_bare(k)) >= 0 for k in kept):
        return "kept"
    return {"target": y, "must": must + [k for k in kept if not numeric(norm(k))], "must_not": must_not}


def teach11():
    """OUT11/teach.jsonl: the written rows that keep the brief, with a screen like d-keep-lead's; not personal, not a
    duplicate, and sharing nothing with a bench or held-out case. Counts in OUT11/teach_stats.json."""
    r, checker, out, seen, personal, st = R("v11-ctx"), Checker(), [], set(), cc_personal(), Counter()
    for f in sorted((OUT11 / "write").glob("*.json")):
        kind = f.name.split("-")[0]
        cat = "d-scope-keep" if kind == "keep" else "d-scope-fix"
        for row in jl(f):
            st["written"] += 1
            rule = v11_rule(kind, row) if isinstance(row, dict) else "form"
            if isinstance(rule, str):
                st[f"brief: {rule}"] += 1
                continue
            t = row["transcript"].strip()
            it = {"id": f"{cat}-{len(out)}", "cat": cat, "transcript": t, "rule": rule}
            for _ in range(8):  # a drawn screen can share a phrase with a bench case: draw again, as keep7 does
                x = r.random()
                it["context"] = agent_screen(r) if x < 0.2 else m6_screen(r, avoid=[rule["target"]]) if x < 0.55 else unrelated_context(r)
                if not checker.reason(it | {"target": rule["target"]}):
                    break
            key = " ".join(norm(t))
            why = ("personal" if personal and personal.search(cc_text(row)) else "blocked name" if CC4_BANNED_RE.search(cc_text(row))
                   else "duplicate" if key in seen else "contaminated" if checker.reason(it | {"target": rule["target"]}) else None)
            if why:
                st[why] += 1
                continue
            seen.add(key)
            out.append(it)
    write(OUT11 / "teach.jsonl", out)
    (OUT11 / "teach_stats.json").write_text(json.dumps(dict(st), indent=1) + "\n")
    print(f"teach11: {dict(Counter(it['cat'] for it in out))}; {dict(st)}", file=sys.stderr)


def v11_items(skipped):
    """The rows the teacher agreed on (cc_target: its reply has the writer target's words, every `must` and no
    `must_not`), with the personal scan run again on what goes into the data."""
    rows = taught(OUT11, skipped, cc_target)
    personal = cc_personal()
    assert not personal or not any(personal.search(cc_text(it)) for it in rows), "personal data in v11 rows"
    teach = len(jl(OUT11 / "teach.jsonl")) if (OUT11 / "teach.jsonl").exists() else 0
    skipped["v11"] = {"toTeacher": teach, "teacherAgreed": len(rows),
                      "writer": json.loads((OUT11 / "teach_stats.json").read_text()) if (OUT11 / "teach_stats.json").exists() else {}}
    return rows


def check_v11():
    """`gen.py check`: v11_rule keeps a near fix, a far fix and a kept cue, and names what breaks the brief."""
    near = {"transcript": "book the van for friday at the depot no at the warehouse before ten",
            "target": "Book the van for Friday at the warehouse before ten.", "wrong": "at the depot", "cue": "no",
            "right": "at the warehouse", "kept": ["book the van", "before ten"]}
    rule = v11_rule("fix", near)
    assert rule["must"][0] == "at the warehouse" and rule["must_not"] == ["depot"], rule
    far = {"transcript": "The picnic is on Sunday in the park, sorry, Saturday.", "target": "The picnic is on Saturday in the park.",
           "wrong": "Sunday", "cue": "sorry", "right": "Saturday", "kept": ["The picnic is on", "in the park"]}
    assert v11_rule("fix", far)["must_not"] == ["sunday"]
    assert v11_rule("fix", far | {"target": "The picnic is on Saturday."}) == "fix-words"      # dropped the park
    assert v11_rule("fix", far | {"target": "The picnic is on Sunday in the park, sorry, Saturday."}) == "cue-kept"
    assert v11_rule("fix", far | {"wrong": "Monday"}) == "fix-order"
    assert v11_rule("fix", far | {"kept": ["in the park"]}) == "kept"
    time = far | {"transcript": "we start at seven from the north lot sorry at six", "target": "We start at six from the north lot.",
                  "wrong": "at seven", "right": "at six", "kept": ["we start", "from the north lot"]}
    assert v11_rule("fix", time) == {"target": time["target"], "must": ["we start", "from the north lot"], "must_not": []}
    two = near | {"transcript": near["transcript"] + " and tell rosa i mean hugo", "target": near["target"][:-1] + " and tell Hugo.",
                  "more": [{"wrong": "rosa", "cue": "i mean", "right": "hugo"}]}
    assert v11_rule("fix", two)["must_not"] == ["depot", "rosa"], v11_rule("fix", two)
    keep = {"transcript": "it's on saturday at the park not the beach", "target": "It's on Saturday at the park, not the beach.", "cue": "not"}
    assert v11_rule("keep", keep) == {"target": keep["target"], "must": ["not"]}
    assert v11_rule("keep", keep | {"target": "It's on Saturday at the beach."}) == "keep-words"
    assert len({v11_prompt(p) for p in v11_plan()}) == len(v11_plan())
    print("v11 check ok")


# ---------- v12: v11's self-corrections, rebalanced (#186) ----------
# docs/reviews/2026-12-10-v11-regressions.md. The train pool is v7's data/train.jsonl byte for byte plus the rows
# below; valid is v7's valid.jsonl plus a hash-picked ~4% of the new rows; select_rows.py --frac 0.4 picks the train
# file, so its v7 part is exactly v7h's. Claude writes the rows (write12, `claude -p`), a second Claude answers as the
# teacher on the default prompts and must agree (v12_target: cc_target, then clock times in d-numgroup's form, the
# same numbers as the writer's target, a capital first letter).
#   d-scope-fix-near  v11's agreed near-shape rows (their teacher replies are cached), V12_CAP of them
#   d-scope-fix-far   a separate clause between the wrong phrase and the cue, which stays (2 far to 1 near)
#   d-scope-fix-may   a month fixed to or from May, the talk going on after it
#   d-num-control     two or three numbers, all meant, no cue: every number stays
#   d-restate         a phrase said again with one detail changed and no cue: only the second stays
#   d-lookalike-keep, e-change-absent   the claude2 gap families (CC_GAPS), written as there
OUT12 = OUT / "v12"
V12_CALLS = {"far": (13, 20), "may": (1, 15), "ctl": (9, 20), "restate": (8, 20)}  # calls, rows per call
V12_GAP_CALLS = {("d-lookalike-keep", "short"): 10, ("d-lookalike-keep", "long"): 4, ("e-change-absent", "none"): 6}
V12_CAP = {"d-scope-fix-near": 90, "d-scope-fix-far": 180, "d-scope-fix-may": 15, "d-num-control": 150,
           "d-restate": 120, "d-lookalike-keep": 80, "e-change-absent": 100}
V12_VALID = 0.04
V12_AVOID = V11_AVOID + ["ferry", "decks", "fountain", "garage", "basement", "workshop", "laptop", "tables", "gimbal",
                         "quilter", "lease", "paper plates", "meal prep"]  # words of the cases this round is about
V12_FAR = """Write {n} dictations in which the speaker corrects ONE earlier phrase only after saying something else: \
first the wrong phrase, then a separate clause, request or sentence, then the cue and the fix. The fix replaces only \
the wrong phrase; the clause in between and everything else stay ("the caterer needs three trays tell her the hall \
opens at noon sorry five trays" → "The caterer needs five trays. Tell her the hall opens at noon.").
- Between the wrong phrase and the cue: a clause, request or sentence of 3 to 12 words with its own verb, never just \
a phrase like "at the office downtown".
- The fix says plainly what it replaces: it repeats the head noun ("five trays", "the blue van") or it is the only \
phrase of its kind in the dictation. No other phrase of the same kind (another day, number, name, place) anywhere.
- In about a third of the rows the speaker keeps talking after the fix, and that tail stays.
What is corrected in this call: mostly {kinds}. The wrong phrase and the fix are 1 to 4 words. Numbers are words in \
the transcript and the target alike; about 1 row in 5 has a clock time with minutes ("six thirty", "seven fifteen").
Cues, spread evenly: {cues}. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation, half sentence case with commas around the cue. 14 to 50 words. \
No screen, no vocabulary: plain speech. The target starts with a capital letter.
Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "wrong": "the corrected-away phrase, exactly as in the \
transcript", "between": "the clause between it and the cue, exactly as in the transcript", "cue": "the cue, exactly \
as in the transcript", "right": "the fix, exactly as in the transcript", "kept": ["2 or 3 short phrases from the \
transcript that must still be in the target, one of them from the clause between"]}}"""
V12_MAY = """Write {n} dictations, all lowercase with no punctuation, in which the speaker corrects a month to "may" \
(or "may" to another month) mid-sentence and then keeps talking, and that tail stays ("the gym pass renews in april no \
wait may and i want to cancel before then" → "The gym pass renews in May, and I want to cancel before then."). Cues, varied: \
"make that", "no wait", "sorry", "i mean", "actually", "no". The target writes the month with a capital. 12 to 35 \
words. Topics: {topics}. No screen, no vocabulary. Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "wrong": "the corrected-away month, as in the transcript", "cue": \
"the cue, as in the transcript", "right": "the fix, as in the transcript", "kept": ["2 or 3 short phrases from the \
transcript, before and after the correction, that must still be in the target"]}}"""
V12_CTL = """Write {n} dictations with two or three numbers that are all meant, with NO self-correction: every \
number stays ("the cabin has three bedrooms and the drive takes forty minutes" → "The cabin has three bedrooms and \
the drive takes forty minutes."). A careless reader could take a later number for a fix of an earlier one. Spread \
evenly over:
- two quantities of different things ("thirty forks and twelve bowls", "two rooms for five nights")
- the same kind of thing with numbers for different referents ("the first shelf holds twelve books and the second \
holds twenty", "four last year and six this year")
- the same number said again on purpose, not as a fix ("six forks and six napkins", "two adults and two kids")
- a range or an alternative ("five or six people", "between ten and twelve")
Numbers from one to ninety nine, said as words in the transcript and the target alike; no years, prices, codes, \
phone numbers, clock times or numbers said in groups ("one twenty"). The target keeps every word in order: only \
capitals and punctuation change. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation, half sentence case. 8 to 35 words. No screen, no vocabulary. \
Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "cue": "the last number, exactly as in the transcript"}}"""
V12_RESTATE = """Write {n} dictations in which the speaker says a phrase or sentence, then says it again with one \
detail changed and NO cue word, and the second version replaces the first ("hang the coats in the hallway hang the \
coats in the closet" → "Hang the coats in the closet."). Only the second version stays.
- The repeat says the same words again with one detail changed: a place, day, name, number, object, time or verb; \
spread evenly over these.
- In about half the rows a sentence before or after the restated pair stays ("The van is ready. ...").
- No cue word anywhere: no "no", "sorry", "wait", "actually", "I mean", "make that", "or rather".
Numbers are words in the transcript and the target alike. Topics for this call: {topics}.
Transcripts: mostly all lowercase with no punctuation, some sentence case. 8 to 40 words. No screen, no vocabulary. \
The target starts with a capital letter. Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "first": "the first version, exactly as in the transcript (it \
goes)", "second": "the restated version, exactly as in the transcript (it stays)"}}"""
V12_PROMPTS = {"far": V12_FAR, "may": V12_MAY, "ctl": V12_CTL, "restate": V12_RESTATE}
V12_UNITS = {w: i for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen "
                                        "fourteen fifteen sixteen seventeen eighteen nineteen".split())}
V12_TENS = {w: 10 * i for i, w in enumerate("twenty thirty forty fifty sixty seventy eighty ninety".split(), 2)}
V12_HOURS = "one two three four five six seven eight nine ten eleven twelve".split()
V12_MIN = (r"(?:oh[ -](?:one|two|three|four|five|six|seven|eight|nine)|ten|eleven|twelve|thirteen|fourteen|fifteen|"
           r"sixteen|seventeen|eighteen|nineteen|(?:twenty|thirty|forty|fifty)(?:[ -](?:one|two|three|four|five|six|"
           r"seven|eight|nine))?)")
V12_CLOCK = re.compile(rf"\b(?:{'|'.join(V12_HOURS)})[ -]{V12_MIN}\b", re.I)  # "six thirty": numgroup writes 6:30
V12_MONTHS = (r"\b(?:January|February|March|April|May|June|July|August|September|October|November|December)\b")
V12_AT = re.compile(rf"\b(at|by|until|till|from|around|about|before|after|between|and|to)\s+({'|'.join(V12_HOURS)})"
                    rf"[ -]({V12_MIN})\b", re.I)


def v12_nums(s):
    """The numbers in `s` as ints, written as digits or words: "6:30" and "six thirty" are both [6, 30], "oh" inside
    a number is a break. A reply that wrote a number another way reads the same as the writer's target."""
    out, total, cur, on, prev = [], 0, 0, False, None

    def flush():
        nonlocal total, cur, on
        out.extend([total + cur] if on else [])
        total, cur, on = 0, 0, False
    for w in re.findall(r"\d+|[a-z]+", s.lower()):
        joins = on and prev in ("hundred", "thousand", "and")
        if w in V12_UNITS and (joins or on and prev in V12_TENS and cur % 10 == 0) or w in V12_TENS and joins:
            cur += V12_UNITS.get(w, V12_TENS.get(w))
        elif w in V12_UNITS or w in V12_TENS or w.isdigit():
            flush()
            cur, on = int(w) if w.isdigit() else V12_UNITS.get(w, V12_TENS.get(w)), True
        elif w == "hundred":
            cur, on = (cur if on and cur else 1) * 100, True
        elif w == "thousand":
            total, cur, on = total + (cur if on and cur else 1) * 1000, 0, True
        elif not (w == "and" and on and total + cur >= 100):
            flush()
        prev = w
    flush()
    return out


def v12_clock(y):
    """Clock times with minutes after "at", "by", "until" and the like as d-numgroup writes them ("at 6:30");
    bare hours stay as said."""
    return V12_AT.sub(lambda m: f"{m[1]} {V12_HOURS.index(m[2].lower()) + 1}:{v12_nums(m[3])[0]:02}", y)


def v12_rule(fam, row):
    """A written row's checked shape as the teacher's `rule`, or why it breaks the brief: far and may as v11's fix rows
    (far also needs its `between` clause after the wrong phrase and before the cue), ctl as v11's keep rows, restate
    as the transcript's words without the first version."""
    if fam in ("far", "may"):
        rule = v11_rule("fix", row)
        if isinstance(rule, str) or fam == "may":
            return rule
        said, wrong, between, cue = (v11_bare(row.get(k) or "") for k in ("transcript", "wrong", "between", "cue"))
        i = v11_find(said, wrong)
        b = v11_find(said, between, i + len(wrong)) if i >= 0 and len(between) >= 3 else -1
        return rule if b >= 0 and v11_find(said, cue, b + len(between)) >= 0 else "between"
    if fam == "ctl":  # its cue is the last number, which the teacher may write as digits: v12_target checks numbers
        rule = v11_rule("keep", row)
        return rule if isinstance(rule, str) else rule | {"must": []}
    s = lambda k: row.get(k).strip() if isinstance(row.get(k), str) else ""
    t, y = s("transcript"), s("target")
    if not (t and y and 6 <= len(t.split()) <= 60 and y[-1] in ".!?"):
        return "form"
    said, first, second = v11_bare(t), v11_bare(s("first")), v11_bare(s("second"))
    i = v11_find(said, first)
    if not first or not second or first == second or i < 0 or said[i + len(first):i + len(first) + len(second)] != second:
        return "order"
    if {"sorry", "wait", "actually", "rather", "mean", "meant"} & set(said) or "no" in said[i:i + len(first) + 1]:
        return "cue"
    if said[:i] + said[i + len(first):] != v11_bare(y):
        return "restate-words"
    numeric = lambda w: w in NUMBER_WORDS or re.search(r"\d", w)
    gone = [w for w in first if w not in second and len(w) > 2 and not numeric(w)]
    if not gone and v12_nums(" ".join(first)) == v12_nums(" ".join(second)):
        return "nothing-gone"
    return {"target": y, "must": [w for w in second if w not in first and not numeric(w)], "must_not": gone}


def v12_target(it, res):
    """cc_target's agreement, then a dictation's clock times as numgroup writes them, the writer target's numbers and
    capitalised months in order ("May", not the verb), and a capital first letter."""
    if it["cat"] == "e-change-absent" and res.get("label") == "error":  # #188's Pipeline: "couldn't find which word"
        m = re.search(r"\{.*\}", res.get("reply") or "", re.S)
        try:
            text = (json.loads(m.group(0)).get("text") or "").strip() if m else None
        except json.JSONDecodeError:
            text = None
        return ej("correct", "") if text in ("", it["selection"].strip()) else None
    y = cc_target(it, res)
    if y is None or it.get("selection"):
        return y
    y = v12_clock(y)
    months = re.findall(V12_MONTHS, it["rule"]["target"])
    if (y[0].islower() or V12_CLOCK.search(y) or v12_nums(y) != v12_nums(it["rule"]["target"])
            or re.findall(V12_MONTHS, y) != months):
        return None
    return y


def v12_plan():
    return ([(fam, "s", k, n) for fam, (calls, n) in V12_CALLS.items() for k in range(calls)]
            + [(cat, b, 50 + k, CC_BATCH[b]) for (cat, b), calls in V12_GAP_CALLS.items() for k in range(calls)])


def v12_prompt(p):
    fam, b, k, n = p
    if fam in CC_GAPS:  # k from 50: other topics than claude2's calls of the same family
        return cc_prompt({}, fam, b, k, n, 0)
    r = R(f"v12-{fam}-{k}")
    kinds = ", ".join(V11_KINDS[(k + j) % len(V11_KINDS)] for j in (0, 3, 7))
    return V12_PROMPTS[fam].format(n=n, topics=", ".join(r.sample(V10_TOPICS, 4)), avoid=", ".join(V12_AVOID),
                                   kinds=kinds, cues=", ".join(f'"{c}"' for c in V11_CUES))


def v12_hash(salt, s):
    import hashlib
    return int.from_bytes(hashlib.sha256((salt + s).encode()).digest()[:8], "big") / 2 ** 64


def teach12():
    """OUT12/teach.jsonl: v11's near-shape scope rows as they were, then the written rows that keep the brief, with a
    screen like v11's; not personal, not a duplicate, sharing nothing with a bench or held-out case. Counts per family
    in OUT12/teach_stats.json."""
    r, checker, out, seen, personal, st = R("v12-ctx"), Checker(), [], set(), cc_personal(strict=True), {}
    shape = {" ".join(norm(w["transcript"])): w.get("shape") for f in (OUT11 / "write").glob("fix-*.json") for w in jl(f)
             if isinstance(w, dict) and isinstance(w.get("transcript"), str)}
    rows = [("near", "s", it) for it in jl(OUT11 / "teach.jsonl")
            if it["cat"] == "d-scope-fix" and shape.get(" ".join(norm(it["transcript"]))) == "near"]
    rows += [(f.stem.rsplit("-", 2)[0], f.stem.rsplit("-", 2)[1], w) for f in sorted((OUT12 / "write").glob("*.json"))
             for w in jl(f)]
    for fam, b, row in rows:
        s = st.setdefault(fam, Counter())
        s["written"] += 1
        if not isinstance(row, dict):
            s["brief: form"] += 1
            continue
        cat = {"near": "d-scope-fix", "far": "d-scope-fix", "may": "d-scope-fix", "ctl": "d-num-control",
               "restate": "d-restate"}.get(fam, fam)
        pre = f"{cat}-{fam}" if cat == "d-scope-fix" else cat
        if fam == "near":
            it = row | {"id": f"{pre}-v12-{len(out)}"}
        elif fam in CC_GAPS:
            it = cc_item(fam, CC_GAPS[fam][0], b, row, 0)
            if not it:
                s["brief"] += 1
                continue
            it["id"] = f"{pre}-v12-{len(out)}"
        else:
            rule = v12_rule(fam, row)
            if isinstance(rule, str):
                s[f"brief: {rule}"] += 1
                continue
            it = {"id": f"{pre}-v12-{len(out)}", "cat": cat, "transcript": row["transcript"].strip(), "rule": rule}
            for _ in range(8):  # a drawn screen can share a phrase with a bench case: draw again, as teach11 does
                x = r.random()
                it["context"] = (agent_screen(r) if x < 0.2 else m6_screen(r, avoid=[rule["target"]]) if x < 0.55
                                 else unrelated_context(r))
                if not checker.reason(it | {"target": rule["target"]}):
                    break
        target = it["rule"].get("target") or it["rule"].get("text") or None
        key = (" ".join(norm(it["transcript"])), (it.get("selection") or "").lower())
        why = ("personal" if personal and personal.search(cc_text(row) + " " + cc_text(it)) else
               "blocked name" if CC4_BANNED_RE.search(cc_text(row if fam != "near" else [it["transcript"], it["rule"]]))
               else "duplicate" if key in seen
               else "contaminated" if checker.reason(it | {"target": target}) else None)
        if why:
            s[why] += 1
            continue
        seen.add(key)
        out.append(it)
    write(OUT12 / "teach.jsonl", out)
    (OUT12 / "teach_stats.json").write_text(json.dumps({k: dict(v) for k, v in st.items()}, indent=1) + "\n")
    print(f"teach12: {dict(Counter(it['id'].split('-v12-')[0] for it in out))}", file=sys.stderr)


def build12():
    """OUT12/items.jsonl: the rows the teacher agreed on (v12_target), each family capped at V12_CAP by a hash of the
    row (so the pick doesn't move when a family grows), personal-scanned and contamination-checked."""
    skipped = {}
    rows = taught(OUT12, skipped, v12_target)
    fam = lambda it: it["id"].split("-v12-")[0]
    rows.sort(key=lambda it: (fam(it), v12_hash("poptalk-v12-cap:", it["transcript"] + (it.get("selection") or ""))))
    n, items = Counter(), []
    for it in rows:
        n[fam(it)] += 1
        if n[fam(it)] <= V12_CAP[fam(it)]:
            items.append(it | ({} if it.get("selection") else {"digits": re.findall(r"\d{1,2}:\d{2}", it["target"])}))
    personal = cc_personal(strict=True)
    assert not personal or not any(personal.search(cc_text(it)) for it in items), "personal data in v12 rows"
    stats = json.loads((OUT12 / "teach_stats.json").read_text())
    teach = Counter(fam(it) for it in jl(OUT12 / "teach.jsonl"))
    skipped["v12"] = {f: {"toTeacher": teach[f], "teacherAgreed": n[f], "kept": min(n[f], V12_CAP[f])} for f in V12_CAP}
    skipped["v12writer"] = stats
    build(OUT12, items, skipped, Path("training/manifest-v12.json"))


def split12():
    """OUT12/data/{train,valid}.jsonl. The new rendered rows that pass split's pre-pass check go to valid when a hash
    of the row is under V12_VALID, else to the pool after v7's train rows byte for byte (OUT12/pool.jsonl); train is
    select_rows' 40% of the pool, whose v7 part must be v7h's rows exactly. Valid: v7's valid rows, then the new ones."""
    from select_rows import picked
    items = {i["id"]: i for i in jl(OUT12 / "items.jsonl")}
    personal, new, valid, dropped = cc_personal(strict=True), [], [], Counter()
    for row in jl(OUT12 / "rendered.jsonl"):
        it = items[row["id"]]
        if (why := prepass_mismatch(row, it["cat"], it.get("digits", ()))):
            dropped[it["cat"]] += 1
            print(f"pre-pass mismatch {row['id']}: {why}", file=sys.stderr)
            continue
        assert not personal or not personal.search(cc_text(row["messages"])), f"personal data in {row['id']}"
        line = json.dumps({"messages": row["messages"]}, ensure_ascii=False) + "\n"
        (valid if v12_hash("poptalk-valid-12:", line) < V12_VALID else new).append(line)
    v7, v7h = OUT / "v7" / "data", OUT / "v7h" / "data" / "train.jsonl"
    pool = (v7 / "train.jsonl").read_text().splitlines(keepends=True) + new
    (OUT12 / "pool.jsonl").write_text("".join(pool))
    train = [l for l in pool if picked(l, 0.4)]
    if v7h.exists():
        assert set(train) & set(pool[:-len(new) or None]) == set(v7h.read_text().splitlines(keepends=True)), "v7 part != v7h"
    (OUT12 / "data").mkdir(parents=True, exist_ok=True)
    (OUT12 / "data" / "train.jsonl").write_text("".join(train))
    (OUT12 / "data" / "valid.jsonl").write_text((v7 / "valid.jsonl").read_text() + "".join(valid))
    Path("training/samples-v12.jsonl").write_text("".join(sorted(new, key=lambda l: v12_hash("poptalk-v12-sample:", l))[:40]))
    print(f"split12: dropped for pre-pass mismatch {dict(dropped)}; new rows {len(new)} pool, {len(valid)} valid; "
          f"pool {len(pool)}, train {len(train)} ({len(train) - sum(l in set(new) for l in train)} from v7)", file=sys.stderr)


def check_v12():
    """`gen.py check`: v12's number reading, clock form, rules and teacher check."""
    assert v12_nums("at six thirty") == v12_nums("at 6:30") == [6, 30]
    assert v12_nums("six oh five") == v12_nums("6:05") == [6, 5]
    assert v12_nums("four decks and twenty minutes") == v12_nums("four decks and 20 minutes") == [4, 20]
    assert v12_nums("a hundred and twenty five") == [125] and v12_nums("thirty one, then two") == [31, 2]
    assert v12_nums("nine thousand three hundred") == v12_nums("9300") == [9300] and v12_nums("twenty twenty six") == [20, 26]
    assert v12_clock("We meet at seven thirty-five, then at nine.") == "We meet at 7:35, then at nine."
    assert v12_clock("Doors open by twelve oh five.") == "Doors open by 12:05."
    far = {"transcript": "the workshop needs four tables please bring a laptop too no wait six tables",
           "target": "The workshop needs six tables. Please bring a laptop too.", "wrong": "four tables",
           "between": "please bring a laptop too", "cue": "no wait", "right": "six tables",
           "kept": ["the workshop needs", "bring a laptop"]}
    assert v12_rule("far", far)["must"] == ["the workshop needs", "bring a laptop"]  # the numbers: v12_target
    assert v12_rule("far", far | {"between": "please bring"}) == "between"  # under 3 words
    assert v12_rule("far", far | {"between": "six tables"}) == "between"   # not between the wrong phrase and the cue
    rs = {"transcript": "the van is ready put the boxes in the garage put the boxes in the basement",
          "target": "The van is ready. Put the boxes in the basement.", "first": "put the boxes in the garage",
          "second": "put the boxes in the basement"}
    assert v12_rule("restate", rs) == {"target": rs["target"], "must": ["basement"], "must_not": ["garage"]}
    assert v12_rule("restate", rs | {"target": "The van is ready."}) == "restate-words"
    assert v12_rule("restate", rs | {"transcript": rs["transcript"].replace("ready", "ready sorry")}) == "cue"
    num = {"transcript": "the dinner is for six people the dinner is for eight people", "target": "The dinner is for eight people.",
           "first": "the dinner is for six people", "second": "the dinner is for eight people"}
    it = {"id": "d-restate-v12-0", "cat": "d-restate", "transcript": num["transcript"], "rule": v12_rule("restate", num)}
    ok = {"label": "Dictated", "output": "The dinner is for eight people."}
    assert v12_target(it, ok) == ok["output"] and v12_target(it, ok | {"output": "The dinner is for six people."}) is None
    ctl = {"transcript": "the ferry has four decks and the crossing takes twenty minutes", "cue": "twenty",
           "target": "The ferry has four decks and the crossing takes twenty minutes."}
    it = {"id": "d-num-control-v12-1", "cat": "d-num-control", "transcript": ctl["transcript"], "rule": v12_rule("ctl", ctl)}
    assert v12_target(it, ok | {"output": "The ferry has four decks and the crossing takes 20 minutes."})
    assert v12_target(it, ok | {"output": "The ferry has 20 minutes for the crossing."}) is None
    t = {"id": "d-scope-fix-far-v12-2", "cat": "d-scope-fix", "transcript": "we start at seven no wait seven thirty",
         "rule": {"target": "We start at seven thirty."}}
    assert v12_target(t, ok | {"output": "We start at seven thirty."}) == "We start at 7:30."
    assert v12_target(t, ok | {"output": "we start at 7:30."}) is None  # lower case first letter
    assert v12_target(t | {"transcript": "the ten fifteen one", "rule": {"target": "The ten fifteen one."}},
                      ok | {"output": "The ten fifteen one."}) is None  # a clock time left as words
    m = {"id": "d-scope-fix-may-v12-3", "cat": "d-scope-fix", "transcript": "it ends in march make that may so pack soon",
         "rule": {"target": "It ends in May, so pack soon."}}
    assert v12_target(m, ok | {"output": "It ends in May, so pack soon."})
    assert v12_target(m, ok | {"output": "It ends in March, so pack soon."}) is None
    assert v12_target(m, ok | {"output": "It ends in may, so pack soon."}) is None
    sel = "The bakery opens at eight. Bring two trays."
    a = {"id": "e-change-absent-v12-4", "cat": "e-change-absent", "transcript": "change friday to saturday", "selection": sel,
         "rule": {"action": "correct", "text": ""}}
    assert v12_target(a, {"label": "error", "reply": ej("correct", sel)}) == ej("correct", "")
    assert v12_target(a, {"label": "error", "reply": ej("correct", sel + " On Saturday.")}) is None
    assert v12_target(a, {"label": "Nothing", "output": ""}) == ej("correct", "")
    assert len({v12_prompt(p) for p in v12_plan()}) == len(v12_plan())
    print("v12 check ok")


# ---------- v13: v12's rows trained whole, plus scope keeps, second slots, adjectives and change pairs (#186) ----------
# docs/reviews/2026-12-10-scope-rows.md and 2026-12-10-gemma-finetune-practices.md. Train is v7h's rows byte for byte
# (v7's 40% hash pick) plus EVERY kept new row: no 40% pick on new rows. Valid: v7's valid rows plus v12's hash-picked
# ~4% of the new ones (same salt, so a v12 row lands where it did in v12).
#   from v12 (its teach rows and cached teacher replies, no new calls): d-scope-fix-near, -far (no person slot, capped
#     at about what v12b trained), -may, d-num-control, d-restate, d-lookalike-keep. v12's e-change-absent rows (one
#     sentence each, unpaired: they broke passage edits) are dropped for the pairs below.
#   d-scope-keep-*     the cue word as content mid-transcript: "Sorry," opening a later sentence, "actually Y" after an
#                      earlier X it doesn't correct, ", not the Y", "no later than"
#   d-scope-fix-two    two same-kind slots, the adjacent second one fixed and the first kept (bench name-keeps-task)
#   d-scope-fix-adj    a predicate adjective fixed right after it ("too long, I mean too formal")
#   e-change-in-passage / e-change-absent   matched pairs: one "change X to Y" over a passage with X once (only X
#                      changes) and over the same passage with X swapped for another word (nothing to change)
OUT13 = OUT / "v13"
V13_CALLS = {"keep-sorry": (1, 20), "keep-actually": (1, 20), "keep-not": (1, 20), "keep-nolater": (1, 20),
             "two": (3, 20), "adj": (2, 20), "pair": (4, 20)}  # calls, rows (pairs) per call
V13_CAP = {"d-scope-fix-near": 90, "d-scope-fix-far": 65, "d-scope-fix-may": 15, "d-num-control": 150, "d-restate": 120,
           "d-lookalike-keep": 80, "d-scope-keep-sorry": 15, "d-scope-keep-actually": 15, "d-scope-keep-not": 15,
           "d-scope-keep-nolater": 15, "d-scope-fix-two": 40, "d-scope-fix-adj": 30, "e-change-in-passage": 50,
           "e-change-absent": 50}
V13_KEEP_SHAPES = {
    "sorry": "\"Sorry,\" opening a later sentence as an apology or an excuse, after one or two complete sentences it adds "
             "to without undoing anything (\"the vet moved the checkup to the morning sorry i only saw the text an hour "
             "ago\" → \"The vet moved the checkup to the morning. Sorry, I only saw the text an hour ago.\")",
    "actually": "\"actually\" before a value of the same kind as one said earlier, which it does NOT correct: the earlier "
                "one is what someone thought, planned, expected, was told or what a sign says, and \"actually\" gives "
                "what is true (\"we were told the shuttle stops at the north entrance but it actually stops by the "
                "ticket booth\"). Both values stay. Join them with \"but\", \"though\" or a new sentence.",
    "not": "\"not\" or \", not the\" ruling out a second value of the same kind after the first (\"leave the bikes in "
           "the shed, not the garage\", \"the training is on wednesday not thursday this time\"). Both values and the "
           "\"not\" stay.",
    "nolater": "\"no later than\" or \"no earlier than\" adding a time or day after an earlier day or time (\"get the "
               "forms to the school office by monday no later than nine\"). Both stay, and the \"no\".",
}
V13_KEEP = """Write {n} dictations with NO self-correction, in which a word that often marks one is plain content and \
stays. In this call every row has this shape: {shape}.
- The word comes mid-transcript, after at least one full clause (five or more words before it).
- Every row has that word; never two values of the same kind side by side with no such word between them.
- The target keeps every word in order: only capitals and punctuation change.
Topics for this call: {topics}. Transcripts: half all lowercase with no punctuation, half sentence case. 10 to 40 \
words. No screen, no vocabulary: plain speech. Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "cue": "the kept word or phrase, exactly as in the transcript", \
"kept": ["2 short phrases from the transcript that must be in the target, one before the cue and one after it"]}}"""
V13_TWO = """Write {n} dictations with two parallel slots of the same kind in one sentence, where the speaker \
corrects the SECOND slot right after saying it and the first slot stays ("ask priya to book the room and omar i mean \
lucas to order lunch" → "Ask Priya to book the room and Lucas to order lunch."). Only the second slot's wrong phrase, \
the cue and the fix change; the first slot and everything around it stay.
- The slots: mostly {kinds}. The first slot comes earlier in the same sentence, joined by "and", "then", "or", a \
comma or "while" ("drop the mail at the post office and the parcel no the box at the depot").
- The wrong phrase is said right before the cue, the fix right after it. Each slot is 1 to 4 words.
- In most rows the speaker keeps talking after the fix (a task, a time, a place), and that tail stays.
- About 1 row in 4 has one more sentence before or after it, with no correction in it.
Cues, spread evenly: {cues}. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation, half sentence case with commas around the cue. 10 to 40 words. \
No screen, no vocabulary: plain speech. The target starts with a capital letter. Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "first": "the first slot, which stays, exactly as in the \
transcript", "wrong": "the corrected-away second slot, exactly as in the transcript", "cue": "the cue, exactly as in \
the transcript", "right": "the fix, exactly as in the transcript", "kept": ["2 or 3 short phrases from the transcript \
that must still be in the target, one with the first slot"]}}"""
V13_TWO_KINDS = ["first names", "first names", "people's roles (the plumber, my manager)", "objects and things",
                 "places and rooms", "first names"]
V13_ADJ = """Write {n} dictations in which the speaker corrects a describing word or phrase that comes after a verb \
("is", "looks", "seems", "feels", "sounds", "was", "got", "keep it", "make it") right after saying it ("the new logo \
looks a little too busy i mean too plain on the dark background" → "The new logo looks a little too plain on the dark \
background."). Only that phrase changes: the subject, the verb, a "a bit" or "a little" before it, and everything \
after stay.
- The wrong phrase and the fix are 1 to 3 words: an adjective, alone or after "too", "very", "quite", "so", "not", \
"more", "less". Never a word inside a noun phrase ("the small tent"): the describing phrase follows the verb.
- In most rows the speaker keeps talking after the fix ("for the newsletter", "so let's trim it"), and that tail stays.
- About 1 row in 4 has one more sentence before or after it, with no correction in it.
Cues, spread evenly: {cues}. Topics for this call: {topics}.
Transcripts: half all lowercase with no punctuation, half sentence case with commas around the cue. 9 to 40 words. \
No screen, no vocabulary: plain speech. The target starts with a capital letter. Don't use these words or names: {avoid}.

Each row: {{"transcript": "...", "target": "...", "wrong": "the corrected-away phrase, exactly as in the \
transcript", "cue": "the cue, exactly as in the transcript", "right": "the fix, exactly as in the transcript", \
"kept": ["2 or 3 short phrases from the transcript, before and after the correction, that must still be in the \
target"]}}"""
V13_PAIR = """Write {n} pairs of edit rows. The user selects text and says one instruction: "change X to Y", \
"replace X with Y", "swap X for Y", "change the word X to Y" or "X should be Y" (spread evenly; some all lowercase \
with no punctuation, some sentence case with a period, a few starting with "uh" or "um"). Each pair is the same \
instruction said over two selections:
- present_selection: 2 to 4 sentences, 70 to 260 characters, in which X occurs exactly once (in no other form), in \
the first, a middle or the last sentence (spread evenly). The edit changes only X to Y.
- absent_selection: the same passage with that one occurrence of X swapped for another word or phrase of the same \
kind (another day, name, color, number, object), which is neither X nor Y; nothing else changes. X is nowhere in it, \
in no form, so there is nothing to change.
X and Y are 1 to 3 words: days, times, numbers as words, first names, colors, places, objects, foods, materials. X \
never names the selection itself ("this", "the text"). Y is in neither selection. Topics for this call: {topics}. \
Don't use these words or names: {avoid}.

Each pair: {{"utterance": "...", "x_said": "X as in the utterance", "x_selection": "X exactly as written in \
present_selection", "y_written": "Y as it must appear in present_selection", "present_selection": "...", \
"absent_selection": "..."}}"""
# Far rows whose fix swaps a person: "ask kofi to … no yusuf" teaches replacing the sentence-initial name, the bench's
# name-keeps-task failure. ponytail: a word list over the writer's wrong/right; a classifier if far rows come back.
V13_ROLE = re.compile(r"\b(?:manager|lead|director|planner|chef|counsell?or|ranger|owner|curator|assistant|tech|"
                      r"neighbou?r|sister|brother|mother|father|aunt|uncle|cousin|coordinator|facilitator|captain|"
                      r"liaison|guide|trainer|physio|volunteers?|teacher|coach|nurse|doctor|boss|landlord|plumber|"
                      r"electrician|host|head of)\b", re.I)
V13_CALENDAR = re.compile(rf"{V12_MONTHS}|\b(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\b")


def v13_person(w):
    """True when a far row's wrong or fix phrase is a person: a role word, or one capitalised word in the target that
    isn't a day or month (a first name, maybe after "to" or "text")."""
    phrases = [(w.get(k) or "").strip() for k in ("wrong", "right")]
    name = lambda p: (ws := [x for x in p.split() if x.lower() not in ("to", "text", "tell", "ask", "call", "email")]) \
        and len(ws) == 1 and re.search(rf"(?<!\w){re.escape(ws[0].capitalize())}(?!\w)", w.get("target") or "") \
        and not V13_CALENDAR.fullmatch(ws[0].capitalize())
    return any(V13_ROLE.search(p) or name(p) for p in phrases)


def v13_fam(it):
    return re.sub(r"-v1[23]-p?\d+$", "", it["id"])


def v13_plan():
    return [(fam, "s", k, n) for fam, (calls, n) in V13_CALLS.items() for k in range(calls)]


def v13_prompt(p):
    fam, _, k, n = p
    r = R(f"v13-{fam}-{k}")
    topics, avoid = ", ".join(r.sample(V10_TOPICS, 4)), ", ".join(V12_AVOID)
    cues = ", ".join(f'"{c}"' for c in V11_CUES)
    if fam.startswith("keep-"):
        return V13_KEEP.format(n=n, shape=V13_KEEP_SHAPES[fam[5:]], topics=topics, avoid=avoid)
    if fam == "two":
        kinds = ", ".join(dict.fromkeys(V13_TWO_KINDS[(2 * k + j) % len(V13_TWO_KINDS)] for j in (0, 1)))
        return V13_TWO.format(n=n, kinds=kinds, cues=cues, topics=topics, avoid=avoid)
    if fam == "adj":
        return V13_ADJ.format(n=n, cues=cues, topics=topics, avoid=avoid)
    return V13_PAIR.format(n=n, topics=topics, avoid=avoid)


def v13_rule(fam, row):
    """A written dictation row's checked shape as the teacher's `rule`, or why it breaks the brief. keep-*: v11's keep
    rule, the cue after 4+ words, both kept phrases (and the apology "Sorry" opening a later sentence); two / adj:
    v11's fix rule with wrong, cue and fix side by side (two: the first slot earlier, and kept)."""
    s = lambda k: row.get(k).strip() if isinstance(row.get(k), str) else ""
    numeric = lambda p: any(w in NUMBER_WORDS or re.search(r"\d", w) for w in norm(p))
    said, y = v11_bare(s("transcript")), s("target")
    if fam.startswith("keep-"):
        rule = v11_rule("keep", row)
        if isinstance(rule, str):
            return rule
        kept = [k.strip() for k in row.get("kept") or [] if isinstance(k, str) and k.strip()]
        if v11_find(said, v11_bare(s("cue"))) < 4:
            return "cue-early"
        if len(kept) < 2 or not all(v11_find(v11_bare(y), v11_bare(k)) >= 0 for k in kept):
            return "kept"
        if fam == "keep-sorry" and not re.search(r"[.!?]\s+Sorry\b", y):
            return "sorry"
        return rule | {"must": [s("cue")] + [k for k in kept if not numeric(k)]}
    rule = v11_rule("fix", row)
    if isinstance(rule, str):
        return rule
    if row.get("more"):
        return "two-fixes"
    i = v11_find(said, v11_bare(s("wrong")) + v11_bare(s("cue")) + v11_bare(s("right")))
    if i < 0:
        return "not-near"
    if fam == "two":
        first = v11_bare(s("first"))
        f = v11_find(said, first)
        if not first or f < 0 or f + len(first) > i or v11_find(v11_bare(y), first) < 0 or set(first) & set(rule["must_not"]):
            return "first"
        rule["must"] += [] if numeric(s("first")) else [s("first")]
    return rule


def v13_key(it):
    return " ".join(norm(it["transcript"])), (it.get("selection") or "").lower()


def v13_why(it, raw, seen, checker, personal):
    """Why a teacher input `it` (written as `raw`) can't go to the teacher, or None: personal, a blocked name, a
    duplicate of one in `seen` (v13_key), or sharing anything with a bench or held-out case."""
    target = it["rule"].get("target") or it["rule"].get("text") or None
    return ("personal" if personal and personal.search(cc_text(raw) + " " + cc_text(it)) else
            "blocked name" if CC4_BANNED_RE.search(cc_text(raw)) else  # the writer's words; code drew the screens
            "duplicate" if v13_key(it) in seen else "contaminated" if checker.reason(it | {"target": target}) else None)


def teach13():
    """OUT13/teach.jsonl: v12's teacher rows as they were (no e-change-absent, no far row with a person slot), then the
    written rows that keep the brief, with a screen like v12's; not personal, not a duplicate, sharing nothing with a
    bench or held-out case (checked again: the bench has grown since v12). A pair goes in whole or not at all. Counts
    per family in OUT13/teach_stats.json."""
    r, checker, out, seen, personal, st = R("v13-ctx"), Checker(), [], set(), cc_personal(strict=True), {}
    far = {" ".join(norm(w["transcript"])): w for f in (OUT12 / "write").glob("far-*.json") for w in jl(f)
           if isinstance(w, dict) and isinstance(w.get("transcript"), str)}
    key = v13_key
    why = lambda it, raw: v13_why(it, raw, seen, checker, personal)
    for it in jl(OUT12 / "teach.jsonl"):
        fam = v13_fam(it)
        if fam == "e-change-absent":
            continue
        s = st.setdefault(fam, Counter())
        s["from v12"] += 1
        bad = ("person slot" if fam == "d-scope-fix-far" and v13_person(far[" ".join(norm(it["transcript"]))])
               else why(it, [it["transcript"], it.get("selection") or "", it["rule"]]))
        if bad:
            s[bad] += 1
            continue
        seen.add(key(it))
        out.append(it)
    for f in sorted((OUT13 / "write").glob("*.json")):
        fam = f.stem.rsplit("-", 2)[0]
        s = st.setdefault(fam, Counter())
        for row in jl(f):
            s["written"] += 1
            if not isinstance(row, dict):
                s["brief: form"] += 1
                continue
            if fam == "pair":
                g = lambda k: row.get(k) if isinstance(row.get(k), str) else ""
                base = {"utterance": g("utterance"), "x_said": g("x_said"), "y_written": g("y_written")}
                p = cc_item("e-change-in-passage", "e", "none", base | {"selection": g("present_selection"),
                                                                        "x_selection": g("x_selection")}, 0)
                a = cc_item("e-change-absent", "e", "none", base | {"selection": g("absent_selection")}, 0)
                close = p and a and difflib.SequenceMatcher(a=norm(p["selection"]), b=norm(a["selection"]),
                                                            autojunk=False).ratio() >= 0.8
                if not close:
                    s["brief"] += 1
                    continue
                n = len(out)
                pair = [p | {"id": f"e-change-in-passage-v13-p{n}"}, a | {"id": f"e-change-absent-v13-p{n}"}]
                bad = next(filter(None, (why(it, row) for it in pair)), None)
                if bad:
                    s[bad] += 1
                    continue
                seen.update(map(key, pair))
                out += pair
                continue
            rule = v13_rule(fam, row)
            if isinstance(rule, str):
                s[f"brief: {rule}"] += 1
                continue
            cat = "d-scope-keep" if fam.startswith("keep-") else "d-scope-fix"
            it = {"id": f"d-scope-{fam if cat == 'd-scope-keep' else 'fix-' + fam}-v13-{len(out)}", "cat": cat, "transcript": row["transcript"].strip(), "rule": rule}
            for _ in range(8):  # a drawn screen can share a phrase with a bench case: draw again, as teach12 does
                x = r.random()
                it["context"] = (agent_screen(r) if x < 0.2 else m6_screen(r, avoid=[rule["target"]]) if x < 0.55
                                 else unrelated_context(r))
                if not checker.reason(it | {"target": rule["target"]}):
                    break
            if (bad := why(it, row)):
                s[bad] += 1
                continue
            seen.add(key(it))
            out.append(it)
    write(OUT13 / "teach.jsonl", out)
    (OUT13 / "teach_stats.json").write_text(json.dumps({k: dict(v) for k, v in st.items()}, indent=1) + "\n")
    print(f"teach13: {dict(Counter(map(v13_fam, out)))}", file=sys.stderr)


def build13():
    """OUT13/items.jsonl: the rows the teacher agreed on (v12_target), a pair only when both halves agreed, each family
    capped at V13_CAP by v12's hash (a pair's halves share theirs), personal-scanned and contamination-checked."""
    skipped = {}
    rows = taught(OUT13, skipped, v12_target)
    pair = lambda it: it["id"].split("-v13-")[1] if "-v13-p" in it["id"] else None
    both = Counter(map(pair, rows))
    rows = [it for it in rows if not pair(it) or both[pair(it)] == 2]
    rows.sort(key=lambda it: (v13_fam(it), v12_hash("poptalk-v12-cap:", pair(it) or it["transcript"] + (it.get("selection") or ""))))
    n, items = Counter(), []
    for it in rows:
        n[v13_fam(it)] += 1
        if n[v13_fam(it)] <= V13_CAP[v13_fam(it)]:
            items.append(it | ({} if it.get("selection") else {"digits": re.findall(r"\d{1,2}:\d{2}", it["target"])}))
    personal = cc_personal(strict=True)
    assert not personal or not any(personal.search(cc_text(it)) for it in items), "personal data in v13 rows"
    teach = Counter(map(v13_fam, jl(OUT13 / "teach.jsonl")))
    skipped["v13"] = {f: {"toTeacher": teach[f], "teacherAgreed": n[f], "kept": min(n[f], V13_CAP[f])} for f in V13_CAP}
    skipped["v13writer"] = json.loads((OUT13 / "teach_stats.json").read_text())
    build(OUT13, items, skipped, Path("training/manifest-v13.json"))


def split13():
    """OUT13/data/{train,valid}.jsonl. The new rendered rows that pass split's pre-pass check go to valid when v12's
    hash of the row (a pair's: of its pair id) is under V12_VALID, else to train after v7h's rows byte for byte.
    Valid: v7's valid rows, then the new ones."""
    from select_rows import picked
    items = {i["id"]: i for i in jl(OUT13 / "items.jsonl")}
    personal, new, valid, dropped = cc_personal(strict=True), [], [], Counter()
    for row in jl(OUT13 / "rendered.jsonl"):
        it = items[row["id"]]
        if (why := prepass_mismatch(row, it["cat"], it.get("digits", ()))):
            dropped[it["cat"]] += 1
            print(f"pre-pass mismatch {row['id']}: {why}", file=sys.stderr)
            continue
        assert not personal or not personal.search(cc_text(row["messages"])), f"personal data in {row['id']}"
        line = json.dumps({"messages": row["messages"]}, ensure_ascii=False) + "\n"
        k = it["id"].split("-v13-")[1] if "-v13-p" in it["id"] else line
        (valid if v12_hash("poptalk-valid-12:", k) < V12_VALID else new).append(line)
    v7, v7h = OUT / "v7" / "data", (OUT / "v7h" / "data" / "train.jsonl").read_text().splitlines(keepends=True)
    assert v7h == [l for l in (v7 / "train.jsonl").read_text().splitlines(keepends=True) if picked(l, 0.4)], "v7h != v7's pick"
    (OUT13 / "data").mkdir(parents=True, exist_ok=True)
    (OUT13 / "data" / "train.jsonl").write_text("".join(v7h + new))
    (OUT13 / "data" / "valid.jsonl").write_text((v7 / "valid.jsonl").read_text() + "".join(valid))
    Path("training/samples-v13.jsonl").write_text("".join(sorted(new, key=lambda l: v12_hash("poptalk-v13-sample:", l))[:40]))
    print(f"split13: dropped for pre-pass mismatch {dict(dropped)}; new rows {len(new)} train, {len(valid)} valid; "
          f"train {len(v7h) + len(new)} ({len(v7h)} from v7h)", file=sys.stderr)


def check_v13():
    """`gen.py check`: v13's rules, the far person filter and the family ids."""
    keep = {"transcript": "the vet moved the checkup to the morning sorry i only saw the text an hour ago",
            "target": "The vet moved the checkup to the morning. Sorry, I only saw the text an hour ago.", "cue": "sorry",
            "kept": ["the checkup", "saw the text"]}
    assert v13_rule("keep-sorry", keep)["must"] == ["sorry", "the checkup", "saw the text"]
    assert v13_rule("keep-sorry", keep | {"target": keep["target"].replace(". Sorry", ", sorry")}) == "sorry"
    assert v13_rule("keep-not", keep | {"transcript": "sorry " + keep["transcript"][:-4],
                                        "target": "Sorry, the vet moved the checkup."}) in ("keep-words", "cue-early")
    two = {"transcript": "ask priya to book the room and omar i mean lucas to order lunch",
           "target": "Ask Priya to book the room and Lucas to order lunch.", "first": "priya", "wrong": "omar",
           "cue": "i mean", "right": "lucas", "kept": ["ask priya", "order lunch"]}
    assert v13_rule("two", two)["must"] == ["lucas", "ask priya", "order lunch", "priya"], v13_rule("two", two)
    assert v13_rule("two", two | {"first": "lucas"}) == "first"
    far = two | {"transcript": "ask omar to book the room for friday no wait lucas", "target": "Ask Lucas to book the room for Friday.",
                 "cue": "no wait", "kept": ["book the room", "for friday"]}
    assert v13_rule("two", far) == "not-near"
    assert v13_person({"wrong": "kofi", "right": "yusuf", "target": "Ask Yusuf to label the boxes."})
    assert v13_person({"wrong": "the park ranger", "right": "the city liaison", "target": "Let the city liaison know."})
    assert not v13_person({"wrong": "Wednesday", "right": "Monday", "target": "It's on Monday."})
    assert not v13_person({"wrong": "the green bowl", "right": "the blue bowl", "target": "Use the blue bowl."})
    assert [v13_fam({"id": i}) for i in ("d-scope-fix-far-v12-3", "e-change-absent-v13-p12", "d-scope-keep-sorry-v13-40")] \
        == ["d-scope-fix-far", "e-change-absent", "d-scope-keep-sorry"]
    assert len({v13_prompt(p) for p in v13_plan()}) == len(v13_plan())
    print("v13 check ok")


# ---------- v14: v13's train rows, plus edits over a passage: target absent, cut, loose sound-alike (#219) ----------
# Train is v13's train rows byte for byte, then every kept new row (also in OUT14/new.jsonl, for the loss screen);
# valid is v13's valid rows plus a hash-picked ~4% of the new pairs. Every family is written as matched pairs, the
# same utterance over two passages: one with something to do, one with nothing. Nothing to do (#219's gap 1) is v12
# and v13's e-change-absent target, an empty correct, which Pipeline turns into nothing pasted (#155); the bench takes
# that or the selection unchanged.
#   change  e-change-in-passage / e-change-absent: "change X to Y" with X once / X nowhere (swapped for another of its
#           kind, or reworded so the passage has nothing of its kind)
#   cut     e-cut-in-passage / e-cut-absent: "cut X", X a phrase, clause or sentence said word for word: the passage
#           without it, the seam tidied (v14_cut_ok) / X nowhere
#   sound   e-change-sound / e-change-sound-absent: "change X to Y" where X is a loose mishearing of a word W in the
#           passage (respelled, split or joined, devoiced, a sound-alike word): only W changes / W swapped for a word
#           that sounds nothing like X
OUT14 = OUT / "v14"
V14_CALLS = {"change": (3, 20), "cut": (4, 20), "sound": (5, 20)}  # calls, pairs per call
V14_KINDS = ["a work email", "a chat message to a team", "meeting notes", "a project doc or README section",
             "a note to a neighbor or friend", "a family group message", "a customer support reply",
             "a planning note written in sentences"]
V14_AVOID = V12_AVOID + ["bus", "station", "towel", "sunscreen", "pool", "umbrella", "choir", "yoghurt", "grocer",
                         "botanic garden", "glasshouse", "bridge", "cyclists", "postcard", "ushers", "latecomers",
                         "signed form", "Martin", "Rosa", "apples", "pears", "teal", "navy"]  # this round's bench cases
V14_HEAD = """Write {n} pairs of edit rows. The user selects a passage and speaks one instruction about it; each pair \
is the same instruction said over two selections. Every passage is 2 to 5 complete sentences, 80 to 340 characters, \
written like {kinds} (spread across them). Instructions: some all lowercase with no punctuation, some sentence case \
with a period, a few starting with "uh", "um" or "can you". Topics for this call: {topics}. Don't use these words or \
names: {avoid}.
"""
V14_PROMPTS = {
    "change": V14_HEAD + """
The instruction names a word or phrase X to change: "change X to Y", "replace X with Y", "swap X for Y", "change \
the word X to Y" or "X should be Y" (spread evenly).
- present_selection: X occurs exactly once (in no other form), in the first, a middle or the last sentence (spread \
evenly). The edit changes only X to Y.
- absent_selection: the same passage with that one X changed so that X is nowhere in it, in no form. In half the \
pairs X is swapped for another word or phrase of the same kind (another day, name, color, number, object); in the \
other half that bit is reworded so the passage has nothing of X's kind at all ("on Friday" dropped, "at noon" made \
"soon"). Nothing else changes. There is nothing to change, and no other word in it is X.
X and Y are 1 to 3 words: days, times, numbers as words, first names, colors, places, objects, foods, materials, \
adjectives. X never names the selection itself ("this", "the text"). Y is in neither selection.

Each pair: {{"utterance": "...", "x_said": "X as in the utterance", "x_selection": "X exactly as written in \
present_selection", "y_written": "Y as it must appear in present_selection", "present_selection": "...", \
"absent_selection": "..."}}""",
    "cut": V14_HEAD + """
The instruction asks to cut words X from the passage, saying X word for word as written there: "cut X", "remove X", \
"delete X", "drop X", "take out X", "get rid of X", "cut the words X", "remove the bit that says X" (spread evenly).
- present_selection: X occurs exactly once. X is, spread evenly: a short phrase of 2 to 5 words (a hedge, a time, a \
detail: "for the time being", "on the second shelf"), a clause ("which we went over on Monday", "so the movers can \
get in"), or a whole sentence with its end mark. Put it at the start, middle or end of a sentence, in the first, a \
middle or the last sentence.
- result: present_selection without X, everything else byte for byte. Fix spacing and punctuation at the seam only: \
no double space, no stray or doubled comma, the sentence's end mark kept, the next word capitalized if X opened a \
sentence. Never reword, fix or tidy anything else.
- absent_selection: the same passage with X's words changed or dropped so that X is nowhere in it, in no form and no \
near-copy; nothing else changes. There is nothing to cut.

Each pair: {{"utterance": "...", "x_said": "X as in the utterance", "x_selection": "X exactly as written in \
present_selection", "present_selection": "...", "result": "...", "absent_selection": "..."}}""",
    "sound": V14_HEAD + """
The instruction is "change X to Y" (a few: "replace X with Y", "swap X for Y", "X should be Y"). The user means a word \
or name W in the passage, but the speech recognizer wrote it as X: a loose, realistic mishearing, never W itself. \
Make most of them loose enough that a spell checker wouldn't link X to W: two or more sounds changed, or a split \
plus a changed sound. Spread evenly across: a respelled name or rare word (W "Brennan", X "brenon"; W "Thibault", X \
"tebow"); W split into words or words run together (W "Calloway", X "callo way"; W "Thornbury", X "torn berry"); \
voiced consonants heard unvoiced or the reverse (W "Bodega", X "potega"; W "Garvey", X "carvey"); a sound-alike \
common word or name (W "Kiera", X "Kira"; W "Quillan", X "kill in"; W "Ellery", X "Hillary"). W is 1 or 2 words: a \
first name, a surname, a place, a street, a product, project or brand name, or an uncommon word. Y is what W should \
become: another word or name, never W, in neither selection, written as it must appear (a name capitalized). Don't \
reuse the examples here.
- sound_selection: W occurs exactly once, in the first, a middle or the last sentence (spread evenly), and nothing \
else in it sounds like X. X, as the recognizer wrote it, is not in it. The edit changes only W to Y.
- control_selection: the same passage with W swapped for a word or name of the same kind that sounds nothing like X \
(W "Brennan" swapped for "Ostrowski"); nothing else changes. Nothing in it sounds like X, so there is nothing to \
change.

Each pair: {{"utterance": "...", "x_said": "X as in the utterance", "w_selection": "W exactly as written in \
sound_selection", "y_written": "Y as it must appear in sound_selection", "sound_selection": "...", \
"control_selection": "..."}}""",
}
V14_SEAM = " ,;:–—-"


def v14_plan():
    return [(fam, "s", k, n) for fam, (calls, n) in V14_CALLS.items() for k in range(calls)]


def v14_prompt(p):
    fam, _, k, n = p
    r = R(f"v14-{fam}-{k}")
    return V14_PROMPTS[fam].format(n=n, kinds=", ".join(r.sample(V14_KINDS, 3)), topics=", ".join(r.sample(V10_TOPICS, 4)),
                                   avoid=", ".join(V14_AVOID))


def v14_fam(it):
    return re.sub(r"-v14-p\d+$", "", it["id"])


def v14_cut_ok(sel, x, y):
    """True when `y` is `sel` without its one `x` and everything else byte for byte: at the seam only spaces and
    , ; : – — - go (and the end mark after x when the text before it already ends a sentence), at most one mark and a
    space (or a spaced dash) stand between the two sides, and the next word's first letter may change case."""
    m = v10_span(sel, x)
    if not m or not y:
        return False
    a, b = sel[:m.start()].rstrip(V14_SEAM), sel[m.end():].lstrip(V14_SEAM)
    if b[:1] in (".", "!", "?") and (not a or a[-1] in ".!?"):
        b = b[1:].lstrip(V14_SEAM)
    if not y.startswith(a) or len(y) < len(a) + len(b):
        return False
    mid, tail = y[len(a):len(y) - len(b)], y[len(y) - len(b):]
    if not re.fullmatch(r"[,;:.!?]? ?| [–—-] ", mid) or re.search(r"[,;:.!?]\s*[,;:.!?]", a[-1:] + mid + tail[:1]):
        return False
    return tail == b or tail[:1].swapcase() == b[:1] and tail[1:] == b[1:]


def v14_pair(fam, row):
    """A written pair as two teacher inputs (the writer's answer as `rule`: the selection with only X's span changed,
    or "" when there is nothing to do), or why it breaks the brief. change: cc_item's e-change checks. cut: X said
    word for word, once in the passage, the writer's result passing v14_cut_ok, X nowhere in the other. sound: X said
    as X, W once in the passage, X and Y nowhere in it, X a loose form of W (not W word for word, but half its
    letters), and the control without W, X or Y."""
    g = lambda k: row.get(k).strip() if isinstance(row.get(k), str) else ""
    t, xs = g("utterance"), g("x_said")
    close = lambda a, b: difflib.SequenceMatcher(a=norm(a), b=norm(b), autojunk=False).ratio() >= 0.75
    passage = lambda s: len(re.findall(r"[.!?](?:\s|$)", s)) >= 2
    word = lambda s, w: re.search(rf"(?<![\w']){re.escape(w)}(?![\w'])", s, re.I)
    item = lambda cat, sel, text, **kw: {"cat": cat, "context": {}, "transcript": t, "selection": sel,
                                         "rule": {"action": "correct", "text": text} | kw}
    if fam == "change":
        base = {"utterance": t, "x_said": xs, "y_written": g("y_written")}
        p = cc_item("e-change-in-passage", "e", "none", base | {"selection": g("present_selection"),
                                                                "x_selection": g("x_selection")}, 0)
        a = cc_item("e-change-absent", "e", "none", base | {"selection": g("absent_selection")}, 0)
        return "present" if not p else "absent" if not a else "not close" if not close(p["selection"], a["selection"]) \
            else [p, a]
    if fam == "cut":
        sel, x, y, ab = g("present_selection"), g("x_selection"), g("result"), g("absent_selection")
        bx = v11_bare(x)
        if not bx or v11_bare(xs) != bx or v11_find(v11_bare(t), bx) < 0:
            return "not said"
        if not passage(sel) or not v14_cut_ok(sel, x, y):
            return "seam"
        if not ab or v11_find(v11_bare(ab), bx) >= 0 or not close(sel, ab):
            return "absent"
        return [item("e-cut-in-passage", sel, y, cut=x), item("e-cut-absent", ab, "")]
    sel, w, y, ctl = g("sound_selection"), g("w_selection"), g("y_written"), g("control_selection")
    m = CHANGE_RE.match(t)
    if not m or not xs or xs.lower() not in (m.group(1) or m.group(2) or "").lower():
        return "not said"
    span = v10_span(sel, w)
    if not passage(sel) or not span or word(sel, xs) or not y or word(sel, y) or y.lower() == w.lower():
        return "present"
    sq = lambda s: re.sub(r"[^a-z0-9]", "", s.lower())
    if norm(xs) == norm(w) or difflib.SequenceMatcher(a=sq(xs), b=sq(w), autojunk=False).ratio() < 0.5:
        return "not loose"
    if not ctl or word(ctl, w) or word(ctl, xs) or word(ctl, y) or not close(sel, ctl):
        return "control"
    i, j = span.span()
    return [item("e-change-sound", sel, sel[:i] + y + sel[j:]), item("e-change-sound-absent", ctl, "")]


def v14_target(it, res):
    """The teacher's result as a target, or None. A cut: what Pipeline pasted, when it passes v14_cut_ok. A change:
    exactly the writer's text; a sound-alike placed by Pipeline's changeBySound (no model reply) may differ in case
    only, as it writes Y as said ("ferenc" for "Ferenc"). Nothing to do: nothing pasted, the selection as it was, or
    #176's "couldn't find" with the reply's text empty or the selection (v12_target)."""
    out = (res.get("output") or "").strip()
    if it["cat"] == "e-cut-in-passage":
        ok = res.get("label") in ("Corrected", "Edited", "Replaced") and v14_cut_ok(it["selection"], it["rule"]["cut"], out)
        return ej("correct", out) if ok else None
    if it["cat"] == "e-change-sound" and not res.get("reply") and res.get("label") == "Corrected":
        return ej("correct", it["rule"]["text"]) if out.lower() == it["rule"]["text"].strip().lower() else None
    return v12_target(it | {"cat": "e-change-in-passage" if it["rule"]["text"] else "e-change-absent"}, res)


def teach14():
    """OUT14/teach.jsonl: the written pairs that keep the brief (v14_pair), whole or not at all; neither half
    personal, a duplicate or sharing anything with a bench or held-out case (v13_why). Counts per family in
    OUT14/teach_stats.json."""
    checker, out, seen, personal, st = Checker(), [], set(), cc_personal(strict=True), {}
    for f in sorted((OUT14 / "write").glob("*.json")):
        fam = f.stem.rsplit("-", 2)[0]
        s = st.setdefault(fam, Counter())
        for row in jl(f):
            s["written"] += 1
            pair = v14_pair(fam, row) if isinstance(row, dict) else "form"
            if isinstance(pair, str):
                s[f"brief: {pair}"] += 1
                continue
            pair = [it | {"id": f"{it['cat']}-v14-p{len(out)}"} for it in pair]
            if (bad := next(filter(None, (v13_why(it, row, seen, checker, personal) for it in pair)), None)):
                s[bad] += 1
                continue
            seen.update(map(v13_key, pair))
            out += pair
    write(OUT14 / "teach.jsonl", out)
    (OUT14 / "teach_stats.json").write_text(json.dumps({k: dict(v) for k, v in st.items()}, indent=1) + "\n")
    print(f"teach14: {dict(Counter(map(v14_fam, out)))}", file=sys.stderr)


def build14():
    """OUT14/items.jsonl: the pairs whose halves the teacher both agreed on (v14_target), personal-scanned and
    contamination-checked. No caps: pairs keep each family's halves even."""
    skipped = {}
    rows = taught(OUT14, skipped, v14_target)
    pair = lambda it: it["id"].split("-v14-")[1]
    both = Counter(map(pair, rows))
    items = [it for it in rows if both[pair(it)] == 2]
    personal = cc_personal(strict=True)
    assert not personal or not any(personal.search(cc_text(it)) for it in items), "personal data in v14 rows"
    teach, agreed, kept = (Counter(map(v14_fam, x)) for x in (jl(OUT14 / "teach.jsonl"), rows, items))
    skipped["v14"] = {f: {"toTeacher": teach[f], "teacherAgreed": agreed[f], "kept": kept[f]} for f in sorted(teach)}
    skipped["v14writer"] = json.loads((OUT14 / "teach_stats.json").read_text())
    build(OUT14, items, skipped, Path("training/manifest-v14.json"))


def split14():
    """OUT14/data/{train,valid}.jsonl and OUT14/new.jsonl. A new rendered pair goes to valid when a hash of its pair
    id is under V12_VALID, else to new.jsonl. Train: v13's train rows byte for byte, then new.jsonl. Valid: v13's
    valid rows, then the new ones."""
    personal, new, valid = cc_personal(strict=True), [], []
    for row in jl(OUT14 / "rendered.jsonl"):
        assert not personal or not personal.search(cc_text(row["messages"])), f"personal data in {row['id']}"
        line = json.dumps({"messages": row["messages"]}, ensure_ascii=False) + "\n"
        (valid if v12_hash("poptalk-valid-14:", row["id"].split("-v14-")[1]) < V12_VALID else new).append(line)
    v13 = OUT13 / "data"
    (OUT14 / "data").mkdir(parents=True, exist_ok=True)
    (OUT14 / "new.jsonl").write_text("".join(new))
    (OUT14 / "data" / "train.jsonl").write_text((v13 / "train.jsonl").read_text() + "".join(new))
    (OUT14 / "data" / "valid.jsonl").write_text((v13 / "valid.jsonl").read_text() + "".join(valid))
    Path("training/samples-v14.jsonl").write_text("".join(sorted(new, key=lambda l: v12_hash("poptalk-v14-sample:", l))[:40]))
    print(f"split14: new rows {len(new)} train, {len(valid)} valid", file=sys.stderr)


# ---------- held-out eval ----------
# Templates, sentences and phrasings below are used only here, never in training, so the held-out
# set measures generalization to new wording (names and tools still come from the shared lexicon).
HO_NAMED = ["Could {P} send the {T} runbook to {P2} before the incident review?",
            "I'm meeting {P} {S} from {C} next {D} to talk about pricing.",
            "The {C} invoice still lists {T} as a line item.", "Please add {P} as a reviewer on the {T} change.",
            "{P} thinks we should drop {T} and keep {T2}.", "Our {PRJ} demo uses {T} for the backend.",
            "Can you check whether {C} renewed their {T} seats?", "Thank {P} for the {T} workshop notes.",
            "The {PRJ} retro moved to {D} because {P} is traveling.", "{P} wrote the {C} onboarding checklist in {T}."]
HO_CORRECT = [("Set the alarm for {X} tomorrow.", "time"), ("Send the draft to {X} instead.", "person"),
              ("The party is on {X} evening.", "day"), ("We need {X} extra chairs.", "num")]
HO_KEEP = ["I actually think the old version was faster.", "No, the review is still on for today.",
           "Sorry, I didn't catch your name at the start.", "It sounds like the speakers are broken."]
HO_ASK = ["Can you remind everyone about the deadline?", "What should we name the new project?",
          "Write a summary of today's standup.", "How long does the battery last on these headphones?"]
HO_PLAIN = ["The bakery on the corner closes early on Sundays.", "My cousin is visiting for a few days next month.",
            "The elevator in our building is out of order again.", "We planted tomatoes and herbs on the balcony."]
HO_SHORTER = ["keep it short", "less wordy please", "make this tighter"]
HO_CORES = ["the shuttle to the venue leaves at eight", "the cafeteria is closed for renovation this week",
            "the board meeting has been moved to the afternoon"]
HO_LISTS = [["buy stamps", "mail the package", "return the library books"], ["carrots", "yogurt", "bananas", "honey"],
            ["back up the laptop", "update the router", "reset the guest password"]]
HO_BULLETS = ["make this into bullets", "can you bulletize this", "bulleted list please"]
# h-e-shorter's padding: lexicon.py's PADDING_* until #115, which gave training its own wording.
HO_PADDING_OPEN = ["I just wanted to quickly reach out and let you all know that", "As some of you may already be aware,",
                   "I hope this message finds you well. I'm writing to say that", "Just as a quick heads up for everyone,",
                   "I thought it would be a good idea to mention that", "For what it's worth, I wanted to point out that"]
HO_PADDING_CLOSE = [", so please plan accordingly and let me know if that causes any problems for you.",
                    ", and I really appreciate everyone's patience and flexibility while we sort this out.",
                    ", so feel free to reach out to me directly if you have any questions or concerns at all.",
                    ". Thanks so much in advance for your understanding, and sorry for any inconvenience this may cause.",
                    ", which I think is good news for all of us, all things considered."]


def heldout(train_keys):
    r, cases = R("heldout"), []
    def ctx_fields(ctx):
        out = {"context": ctx.get("text", "")}
        if ctx.get("appName"):  # #141: the prompt's <screen app window> as real use has it
            out.update(app=ctx["appName"], window=ctx["windowTitle"])
        if ctx.get("cursorOffset") is not None:
            out["cursor"] = ctx["cursorOffset"]
        if ctx.get("ocrText"):
            out["ocr"] = ctx["ocrText"]
        return out
    for i in range(16):  # names misheard toward forms the screen fixes
        clean, ents = fill(r, HO_NAMED[i % len(HO_NAMED)])
        heard = clean
        for e in ents:
            heard = heard.replace(e[0], r.choice(e[1]), 1)
        bad = [a for e in ents for a in e[1] if a.lower() not in clean.lower() and a.replace(" ", "") != e[0].lower()]
        cases.append({"id": f"h-d-names-{i}", "kind": "dictation", "transcript": lower_transcript(heard),
                      **ctx_fields(context(r, ents, long=i % 3 == 0)), "mustContain": [e[0] for e in ents],
                      "mustNotContain": [a for a in bad if a.lower() in lower_transcript(heard)], "maxLengthRatio": 1.6})
    for i in range(8):
        tmpl, kind = HO_CORRECT[i % len(HO_CORRECT)]
        pool = {"time": L.TIMES, "num": L.NUMBERS, "day": L.DAYS, "person": [p for p, _ in L.PEOPLE if p.isascii()]}[kind]
        a, b = r.sample(pool, 2)
        said = tmpl.replace("{X}", f"{a} {r.choice(L.CUES)} {b}")
        cases.append({"id": f"h-d-correction-{i}", "kind": "dictation", "transcript": lower_transcript(add_fillers(r, said, 1) if i % 2 else said),
                      "mustContain": [b], "mustNotContain": [a], "maxLengthRatio": 1.3})
    for i, s in enumerate(HO_KEEP + HO_ASK):
        cases.append({"id": f"h-d-keep-{i}", "kind": "dictation", "transcript": lower_transcript(s),
                      **ctx_fields(unrelated_context(r) or {"text": ""}), "mustContain": s[:-1].split(", "), "maxLengthRatio": 1.3})  # opener kept, its comma optional (#105)
    for i, s in enumerate(HO_PLAIN):  # screen with a look-alike term: don't echo or "fix" toward it
        w = re.findall(r"[a-z]{5,}", s)[0]
        trap = w.capitalize() + "ly"
        cases.append({"id": f"h-d-noecho-{i}", "kind": "dictation", "transcript": lower_transcript(s),
                      **ctx_fields(context(r, [(trap, [], "product")])), "mustContain": [s[:-1]], "mustNotContain": [trap],
                      "maxLengthRatio": 1.3})
    spellable = [e for e in [person(r) for _ in range(50)] + [invented(r) for _ in range(50)] if re.fullmatch(r"[A-Za-z]+", e[0])]
    for i in range(8):
        n, aliases, _ = spellable[i]
        sel = aliases[0]
        cases.append({"id": f"h-e-spelled-{i}", "kind": "edit", "transcript": f"no, it's {n}, spelled {spell(n, r)}", "selection": sel,
                      "expectAction": "correct", "expectExact": n, "expectVocabOffer": n})
    for i in range(8):
        e = [person(r, True), invented(r), tech(r), invented(r)][i % 4]
        sel = e[1][0] if e[1][0].lower() != e[0].lower() or " " in e[1][0] else e[0].lower()
        kind = "company" if e[2] == "company" else e[2] if e[2] in L.CONTEXT_FIX else "product"
        cases.append({"id": f"h-e-context-{i}", "kind": "edit", "transcript": r.choice(["the name is wrong, fix it", "spell that correctly",
                      f"fix the {kind} name please"]), "selection": sel, **ctx_fields(context(r, [e], long=i % 2 == 0)),
                      "expectAction": "correct", "expectExact": e[0]})
    for i in range(6):
        core = HO_CORES[i % 3]
        sel = f"{HO_PADDING_OPEN[i]} {core}{HO_PADDING_CLOSE[i % len(HO_PADDING_CLOSE)]}"
        cases.append({"id": f"h-e-shorter-{i}", "kind": "edit", "transcript": HO_SHORTER[i % 3], "selection": sel,
                      "expectAction": "edit", "mustContain": [core.split()[1]], "maxLengthRatio": 0.6})
    for i in range(6):
        items = HO_LISTS[i % 3]
        sel = (f"Please pick up {', '.join(items[:-1])} and {items[-1]}." if i % 3 == 1
               else f"Before Friday we have to {', '.join(items[:-1])}, and {items[-1]}.")
        cases.append({"id": f"h-e-bullets-{i}", "kind": "edit", "transcript": HO_BULLETS[i % 3], "selection": sel,
                      "expectAction": "edit", "mustContain": ["\n"] + [x.split()[-1] if " " in x else x[1:] for x in items], "maxLengthRatio": 2})
    for i in range(6):
        x = ["thanks for your patience", "the slides are in the shared folder", "see everyone next week"][i % 3]
        sel = HO_PLAIN[i % 4]
        after = i % 2 == 0
        t = (f"add this at the end: {x}" if after else f"put this before it: {x}")
        cases.append({"id": f"h-e-insert-{i}", "kind": "edit", "transcript": t, "selection": sel,
                      "expectAction": "insertAfter" if after else "insertBefore", "mustContain": [cap(x)],
                      "mustNotContain": [sel[:-1]], "expectVocabOffer": None})
    for i in range(6):
        new = ["Quarterly Planning Notes", "Lunch and Learn Ideas", "Vendor Shortlist",
               "We should revisit this after the holidays.", "The kitchen will be cleaned on Thursday.", "Parking is free after six."][i]
        cases.append({"id": f"h-e-replace-{i}", "kind": "edit", "transcript": new if i < 3 else lower_transcript(new),
                      "selection": HO_PLAIN[i % 4] if i >= 3 else r.choice(L.TITLES), "expectExact": new, "expectVocabOffer": None})
    cases = list({(c["transcript"], c.get("selection")): c for c in cases}.values())
    checker = Checker(heldout=None)  # the held-out set itself is being built
    as_item = lambda c: {"transcript": c["transcript"], "selection": c.get("selection"), "target": c.get("expectExact"),
                         "context": {"text": c.get("context"), "ocrText": c.get("ocr")}}
    keep = [c for c in cases if not checker.reason(as_item(c)) and (c["transcript"], c.get("selection")) not in train_keys]
    print(f"held-out: {len(keep)}/{len(cases)} cases (rest overlapped bench or training)", file=sys.stderr)
    return keep


# ---------- main ----------

def jl(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines() if l.strip()]


def write(path, items):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(i, ensure_ascii=False) + "\n" for i in items))
    print(f"wrote {len(items)} → {path}", file=sys.stderr)


def list_keeps_casing(it):
    """Bullet/numbered targets keep each item as dictated ("- milk", not "- Milk"), as the bench and users expect."""
    if it["cat"] not in ("e-bullets", "e-numbered"):
        return True
    lines = json.loads(it["target"])["text"].split("\n")
    return all(re.sub(r"^(- |\d+\. )", "", l) in it["selection"] for l in lines)


def prepass_mismatch(row, cat, digits=()):
    """Why a rendered dictation row's target doesn't carry the digits and marks the pre-pass left in its
    transcript, or None (#48, #59). Spoken lists add line breaks and numbered lines, so those are allowed, and so are
    the item's `digits`: numbers said in groups that the model writes (#125)."""
    m = re.search(r"<transcript>(.*)</transcript>", row["messages"][1]["content"], re.S)
    if not m or row["messages"][-1]["role"] != "assistant":
        return None
    said, target = html.unescape(m.group(1)), row["messages"][-1]["content"]
    nums = lambda s: Counter(re.findall(r"(?<![\w.])\d+(?:[.:,]\d+)*(?!\w)", re.sub(r"(?m)^\d+\. ", "", s)))
    if extra := nums(target) - nums(said) - nums(" ".join(digits)):
        return f"target digits {sorted(extra)} not in transcript {said!r}"
    for mark in "“”()" + ("" if cat == "d-list" else "\n"):
        if target.count(mark) != said.count(mark):
            return f"{mark!r} count differs: {said!r} → {target!r}"
    return None


def program_items():
    """Every item whose target is built here (no audio, no teacher)."""
    t, v3, v4, v5, v6 = text_dictation(), v3_dictation(), v4_dictation(), v5_dictation(), v6_dictation()
    return (t + program_edits() + v3 + v3_edits() + v4 + v5 + v5_edits() + v6
            + v7_dictation([it for it in t + v3 + v4 + v5 + v6 if not it.get("selection")]))


def audio_items(skipped):
    """The spoken dictations as Parakeet heard them (shared by build and build6), or none if not transcribed yet."""
    if (OUT / "heard.jsonl").exists():
        return audio_dictation(jl(OUT / "speak.jsonl"), {h["id"]: h for h in jl(OUT / "heard.jsonl")})
    skipped["audio"] = "no heard.jsonl (PoptalkDatagen transcribe not run)"  # else the counts read as dropped *-audio
    return []


def taught(out, skipped, target):
    """Teacher items from out/teach.jsonl whose result in out/teach_out.jsonl `target` accepts, minus those that share
    a phrase with a bench or held-out case (#115): no template to fix there, the teacher wrote it, or the input predates
    the template fix."""
    if not (out / "teach_out.jsonl").exists():  # SKIP_TEACH=1: build without teacher items
        n = len(jl(out / "teach.jsonl")) if (out / "teach.jsonl").exists() else 0
        print(f"teacher: skipped, no teach_out.jsonl ({n} items in teach.jsonl)", file=sys.stderr)
        skipped["teacher"] = "no teach_out.jsonl"
        return []
    results, kept, phrases, shared = {o["id"]: o for o in jl(out / "teach_out.jsonl")}, Counter(), Phrases(), Counter()
    items = []
    for it in jl(out / "teach.jsonl"):
        if (t := target(it, results.get(it["id"], {}))) and phrases.hits(it | {"target": t}):
            shared[it["cat"]] += 1
        elif t:
            items.append({k: v for k, v in it.items() if k not in ("lang", "rule")} | {"target": t})
            kept[it["cat"]] += 1
    print(f"teacher: {sum(kept.values())}/{len(results)} kept {dict(kept)}; dropped for a bench/held-out phrase "
          f"{dict(shared)}", file=sys.stderr)
    return items


def build(out, items, skipped, manifest):
    """Dedupes and contamination-checks items; writes out/items.jsonl and the manifest."""
    bad = [it["id"] for it in items if not list_keeps_casing(it)]
    assert not bad, f"list targets must keep the dictated casing: {bad[:5]}"
    checker, clean, seen, rejected = Checker(), [], set(), {}
    for it in items:
        key = (it["transcript"], it.get("selection"), json.dumps(it.get("context"), sort_keys=True), it.get("cleanup"))
        if key in seen:
            continue
        seen.add(key)
        if (why := checker.reason(it)):
            rejected[it["cat"]] = rejected.get(it["cat"], 0) + 1
            print(f"contaminated {it['id']}: {why}", file=sys.stderr)
            continue
        clean.append(it)
    write(out / "items.jsonl", clean)
    manifest.write_text(json.dumps(
        {"items": len(clean), "byCategory": dict(sorted(Counter(it["cat"] for it in clean).items())),
         "contaminationRejected": rejected} | ({"skipped": skipped} if skipped else {}), indent=2) + "\n")


def split(out, samples, as_said=False, level_copies=1, level=None, caps=None):
    """out/data/{train,valid}.jsonl from out/rendered.jsonl, dropping rows the pre-pass doesn't match; with `as_said`
    (split7, #126), names with nothing in the prompt to fix them toward stay as heard (keep_heard_row). `level`
    (#156): a per-level set, which fails on any row that isn't that level's prompt (level_leak). `caps`: at most that
    many rows per category, after the pre-pass drops (items.jsonl's order)."""
    items = {i["id"]: i for i in jl(out / "items.jsonl")}
    cats = {k: i.get("baseCat", i["cat"]) for k, i in items.items()}  # a level row (#96) is checked like its base
    rows, dropped, heard = [], {}, Counter()
    for row in jl(out / "rendered.jsonl"):
        if (why := prepass_mismatch(row, cats[row["id"]], items[row["id"]].get("digits", ()))):
            dropped[cats[row["id"]]] = dropped.get(cats[row["id"]], 0) + 1
            print(f"pre-pass mismatch {row['id']}: {why}", file=sys.stderr)
        else:
            kept = keep_heard_row(row) if as_said and cats[row["id"]] in KEEP_HEARD_CATS else row
            heard[cats[row["id"]]] += kept != row
            rows.append(kept)
    if caps:
        n = Counter()
        rows = [r for r in rows if (n.update([cats[r["id"]]]) or n[cats[r["id"]]] <= caps.get(cats[r["id"]], 10 ** 9))]
    if as_said:
        print(f"split: names kept as heard {+heard}", file=sys.stderr)
    print(f"split: {len(rows)} rows, dropped for pre-pass mismatch: {dropped}", file=sys.stderr)
    if level:
        leaks = [f"{r['id']}: {why}" for r in rows if (why := level_leak(r, level))]
        assert not leaks, f"{len(leaks)} rows aren't {level} prompts, e.g. {leaks[:3]}"
    R("split").shuffle(rows)
    n = max(100, len(rows) // 25)
    write(out / "data" / "valid.jsonl", [{"messages": r["messages"]} for r in rows[:n]])
    train = rows[n:]
    if level_copies > 1:  # #96 try 2: Verbatim/Polished rows repeated so the level tag is ~1/3 of train; valid unchanged
        train += [r for r in train if items[r["id"]].get("cleanup")] * (level_copies - 1)
        R("split").shuffle(train)
        print(f"split: train by level {dict(Counter(items[r['id']].get('cleanup', 'clean') for r in train))}", file=sys.stderr)
    write(out / "data" / "train.jsonl", [{"messages": r["messages"]} for r in train])
    samples.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows[:40]))


def main(cmd):
    if cmd == "check":
        check_v5()
        check_v6()
        check_v7()
        check_v8()
        check_m6()
        check_keep7()
        check_numgroup()
        check_as_said()
        check_sidebar()
        check_levels()
        check_v10()
        check_levels156()
        check_cc()
        check_cc3()
        check_cc4()
        check_cc6()
        check_v11()
        check_v12()
        check_v13()
    elif cmd == "v8":
        train, val = v8_pools()
        write(OUT / "pool-v8" / "train.jsonl", train)
        write(OUT / "pool-v8" / "val.jsonl", val)
    elif cmd == "speak":
        write(OUT / "speak.jsonl", speak_items())
    elif cmd == "teach":
        write(OUT / "teach.jsonl", teach_items())
    elif cmd == "build":
        skipped = {}
        items = audio_items(skipped) + program_items()
        items += taught(OUT, skipped, lambda it, o: teacher_target(it, o.get("output", "")))
        build(OUT, items, skipped, Path("training") / "manifest.json")
    elif cmd == "teach6":
        write(OUT6 / "teach.jsonl", m6_teach_items())
    elif cmd == "write10":
        write10()
    elif cmd == "teach10":
        teach10()
    elif cmd == "write11":  # #186: see the v11 section
        cc_write(OUT11, v11_plan(), v11_prompt)
    elif cmd == "teach11":
        teach11()
    elif cmd == "write12":  # #186: see the v12 section
        cc_write(OUT12, v12_plan(), v12_prompt)
    elif cmd in ("teach12", "build12", "split12"):
        {"teach12": teach12, "build12": build12, "split12": split12}[cmd]()
    elif cmd in ("write13", "write14"):  # #186, #219: see the v13 and v14 sections; DRY=0 only counts the calls
        out, plan, prompt = (OUT13, v13_plan(), v13_prompt) if cmd == "write13" else (OUT14, v14_plan(), v14_prompt)
        if os.environ.get("DRY") == "0":
            todo = [p for p in plan if not (out / "write" / f"{p[0]}-{p[1]}-{p[2]:02}.json").exists()]
            print(f"{cmd}: {len(plan)} calls planned for {sum(p[3] for p in plan)} rows, {len(todo)} to make (dry)", file=sys.stderr)
        else:
            cc_write(out, plan, prompt)
    elif cmd in ("teach13", "build13", "split13", "teach14", "build14", "split14"):
        globals()[cmd]()
    elif cmd == "teach-e4b-clean":  # #156: v7's teacher inputs, for Claude
        write(LEVEL_OUT["clean"] / "teach.jsonl", level_only(jl(OUT6 / "teach.jsonl"), "clean"))
    elif cmd in ("build6", "build7", "build8", "teach8", "build10", "build11", "build-e4b-clean"):  # E2B v6 (#103): see the m6 section; v7 (#105) adds d-keep-lead
        global AS_SAID
        skipped, v7 = {}, cmd != "build6"
        AS_SAID = v7
        items = audio_items(skipped) + program_items() + m6_dictation() + m6_edits() + m6_v8()
        items += (keep7_dictation() + numg_dictation() + as_said_dictation() + sidebar_dictation() if v7 else []) + taught(
            LEVEL_OUT["clean"] if cmd == "build-e4b-clean" else OUT6, skipped, m6_teacher)
        if cmd == "teach8":  # #96: build7's items are the bases; E4B writes l-verbatim-keep
            write(OUT8 / "teach.jsonl", level_items(items)[1])
            return
        if cmd == "build8":
            items += level_items(items)[0] + taught(OUT8, skipped, level_teacher)
        if cmd == "build10":  # #155: v7's items, then the Claude-written change rows
            items += taught(OUT10, skipped, lambda it, o: v10_target(it, o.get("reply") or ""))
        if cmd == "build11":  # #186: v7's items, then the Claude-written scope rows
            items += v11_items(skipped)
        if cmd == "build-e4b-clean":  # #156: build7's items, Claude's teacher rows, Clean only
            build(LEVEL_OUT["clean"], level_only(items, "clean"), skipped, Path("training/manifest-e4b-clean.json"))
            return
        build({"build6": OUT6, "build7": OUT7, "build8": OUT8, "build10": OUT10, "build11": OUT11}[cmd], items, skipped,
              Path("training") / f"manifest-v{cmd[5:]}.json")
    elif cmd in ("split", "split6", "split7", "split8", "split10", "split11"):
        v = cmd[5:]
        split({"": OUT, "6": OUT6, "7": OUT7, "8": OUT8, "10": OUT10, "11": OUT11}[v], Path("training") / f"samples{'-v' + v if v else ''}.jsonl", v in ("7", "8", "10", "11"),
              3 if v == "8" else 1)
    elif cmd == "write-cc":  # #156: e4b-clean-claude, see its section
        write_cc()
    elif cmd == "teach-cc":
        teach_cc()
    elif cmd == "build-cc":
        build_cc()
    elif cmd == "split-cc":
        split(OUTCC, Path("training/samples-e4b-clean-claude2.jsonl"), as_said=True, level="clean", caps=cc_caps(cc_v7()))
    elif cmd == "write-cc3":  # #156: e4b-clean-claude3, see its section
        cc_write(OUTCC3, cc3_plan(), cc3_prompt)
    elif cmd == "teach-cc3":
        teach_cc3()
    elif cmd == "build-cc3":
        build_cc3()
    elif cmd == "split-cc3":
        split_cc3()
    elif cmd == "write-cc4":  # #156: claude4, see its section
        cc_write(OUTCC4, [("d4", "s", k, CC4_SCREENS * CC4_ROWS) for k in range(int(os.environ.get("CC4_CALLS", "1")))],
                 cc4_prompt)
    elif cmd == "teach-cc4":
        teach4()
    elif cmd == "build-cc4":
        build4()
    elif cmd == "split-cc4":
        split4()
    elif cmd == "write-cc6":  # #156: claude6, see its section
        cc_write(OUTCC6, [(fam, "s", k, CC6_SCREENS * CC6_ROWS) for fam, env in CC6_FAMS.items()
                          for k in range(int(os.environ.get(env, "1" if fam == "e6" else "0")))], cc6_prompt)
    elif cmd == "teach-cc6":
        teach_cc6()
    elif cmd == "build-cc6":
        build_cc6()
    elif cmd == "split-cc6":
        split_cc6()
    elif cmd == "split-e4b-clean":
        split(LEVEL_OUT["clean"], Path("training/samples-e4b-clean.jsonl"), as_said=True, level="clean")
    elif cmd == "heldout":
        keys = {(i["transcript"], i.get("selection")) for i in jl(OUT / "items.jsonl")}
        write(Path("training/heldout.jsonl"), heldout(keys))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "")
