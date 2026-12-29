# Edit choices prototype

When a spoken "change X to Y" gives up, find X in the selection by sound, rank candidates for Y, and offer up to four
results. Offline prototype; nothing here runs in the app. The data (history edits, a hand-made answer key, hearings,
log-probabilities) is private and never in the repo: it lives in `training/out/edit-choices` or `$EDIT_CHOICES_DATA`.

- `bench-modes.swift`, `transcriber-logprobs.swift`: the scratch `PoptalkBench` modes that made the hearings
  (`--lab-hear`), the altered clips (`--lab-perturb`) and the CTC log-probabilities (`--lab-lp`).
- `sound.py`: CTC forward score, sound similarity, parsing "change X to Y", joining spelled letters.
- `features.py`: spans, candidates and their features. `rank.py`: weights and ranking. `policy.py`, `ablate.py`: counts.

Weights are learnt on odd edits; odd edits are scored leaving each one out, even edits are never learnt from.

    cd training/edit_choices
    export DROP=beam,lex,sel,slow,fast,silence   # the slim version; empty: everything
    u=(uv run --with numpy --with numba --with wordfreq --with 'tokenizers<0.23' python)
    $u features.py && $u ablate.py slim weights

`DROP` parts: `plain` (hearings without the vocabulary boost), `slow`, `fast`, `silence`, `xv2` `xv3` `xultra`
(an engine's extra hearings), `beam` (CTC beam), `ctc` (the sound score), `tile` (one copy of the clip instead of
repeats), `ctx` (all surroundings), `vocab`, `screen`, `sel` (parts of it), `lex` (sound-alikes from the word list).
