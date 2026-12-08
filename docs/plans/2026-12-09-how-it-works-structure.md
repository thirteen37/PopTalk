# how-it-works.md restructure (#194)

Goal: a reader finds what a feature does in a sentence or two, and the detail when they want it. Restructure only: every fact kept, none added.

## Files

| File | Holds |
| --- | --- |
| `docs/how-it-works.md` | Overview, the hotkey, editing, the overlay, other features, the pipeline stage by stage, format for the app, speed, memory, history |
| `docs/settings.md` (new) | Every setting as tables, one per Settings tab, plus A/B environment variables and bench options |
| `docs/matching-terms.md` (new) | "Matching names and terms": term sources, aliases, boosting, re-applying boosts, casing fix, sound-alike terms, similarity measures, learned screen terms |

Links to fix: README.md (two links to `docs/how-it-works.md`, kept), `docs/guards.md` (`how-it-works.md#matching-names-and-terms` → `matching-terms.md`), the in-file `#format-for-the-app-170` anchor (headings drop issue numbers, so it becomes `#format-for-the-app`).

## how-it-works.md

Each section opens with one or two plain sentences; code names, thresholds and issue numbers go in a "Details" list or a table column after.

1. **How PopTalk works** — one paragraph, then a "Where things are" list linking README, settings.md, matching-terms.md, guards.md.
2. **The hotkey**
   - Key table (as now), then a timing table: longest tap, double-tap speed, accept delay, undo window (default; range lives in settings.md).
   - Short subsections: Dictate · Cancel · Undo · Accept an offer · Raw with Shift · Edit the last insert.
   - Diagram: hotkey state diagram (kept).
3. **Editing by voice**
   - Edit a selection or the last insert; a turned-down reply ("No change — say it another way").
   - Fixing a misheard word: "change X to Y", change by sound, bare corrections, spelling; a thresholds table (soundSimilarity 0.75, spelling 0.5 / 0.6, lead 0.2, bare 0.95, 3-word passage); known misses.
   - Diagram (new): the edit path, flowchart: spelled word → change by sound (no model) → edit model → whole-word splice / bare correction → "Couldn't find which word to change" / "No change".
   - Diagram: "what a release does" (kept, moved here or to the pipeline intro).
4. **The overlay** — Live preview · After a dictation · After an edit · When nothing changed · Undo window and offers · Position and status icons. Live-preview reuse rules (#175, #147, Best-of rerun) in a Details list.
5. **Fix it by typing** — what happens, then details (2 s, 3 min, where it's off, `TypedCorrection` diff).
6. **Terminals** — app list as a bullet list; undo by backspaces; the Apps override.
7. **Spoken formatting and numbers** — table: phrase → result → condition.
8. **When the model isn't ready or gets it wrong** — While models load; Safety net (bullet list of what triggers a raw fallback, what's put back, unit self-correction), link to guards.md.
9. **The pipeline**
   - Diagram (new): flowchart silence check → speech (Best of) → screen context → prepass (hesitations, casing fix, spoken commands, numbers) → cleanup model → guards (raw fallback) → format for the app → fit to cursor → insert; Shift raw and edit branches off.
   - Subsections, each: one-line summary, then details/table:
     - Silence check (VAD numbers in a table).
     - Speech recognition: recognizers table (v2, v3, Ultra, Bark 3.0 Clean, Phonon-2, Best of); Best of pick, its numbers and requirements; speech model details row.
     - Screen context: what is read; never read (password managers as a list, private windows); secret redaction (pattern list, what stays); per-app and per-site control; learned terms → link.
     - Language model: table of options (E2B v7 default, E4B, LM Studio, Apple, custom adapter); casing-fix pointer → matching-terms.md.
     - Cleanup level: table Verbatim / Clean / Polished; details (prompt line, `levelModels`, bench flags).
     - Skip-cleanup gate (experimental): criteria list.
   - **Format for the app**: what it does; automatic style per app as a table; styles are prompts; what a style may change; when the format model runs (table per style); preview/history/logs; bench. Plus #170's new format fine-tune section after the merge.
   - **Speed**: release-to-insert time, prompt cache, prefill (#139).
   - Diagrams: hold and release sequence diagrams (kept).
10. **History (opt-in)** — re-dictation, trace; pointers to what else history records.
11. **Memory** — as now, short.
12. **Settings** — one line linking settings.md.

## settings.md

Intro line ("tuning and experimental features are on Advanced"), then one table per tab: setting · default · range/options · what it does (link to the section in how-it-works.md). Tabs: General, Context, Models, Advanced, Apps (profiles: terminal, format style, cleanup level, context sources; facts gathered from the existing text), Permissions, Vocabulary, Sync. Then "For A/B runs" table (env vars) and speech-bench options table.

## matching-terms.md

- Intro: several steps match what was heard against known terms, in order.
- Diagram (new): flowchart terms + aliases → FluidAudio boosting (CTC rescoring) → PopTalk re-applies the boosts → splitFused → casing fix (E2B) → sound-alike check (experimental) → cleanup model.
- Sections: Which terms (sources table) · Aliases (example table) · Boosting (thresholds table: minSimilarity 0.7, cbw 1, and why) · Re-applying the boosts · Casing fix · Sound-alike terms · Cleanup · Similarity measures · Learned screen terms.

## Fact check

Before committing: extract every number, quoted string, issue number, code name and app name from the old file and from the new files (`rg -o`), and diff the sorted sets. Anything missing is either restored or listed as deliberately merged.
