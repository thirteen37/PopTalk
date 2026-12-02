# Why the Claude data swaps to the wrong screen name (#156)

claude3's contrastive pairs made E2B write "Grzegorz" for a spoken "reese" when the screen had both Grzegorz and Rhys
(h-d-names-8), where v7 writes Rhys. Counts over the dictation rows of `training/out/{v7,e4b-clean-claude2}/data/
train.jsonl` (scripts in the session scratchpad: a name is a capitalized screen word that isn't a lowercase dictionary
word; a swap is a target word that is a screen name the speaker didn't say).

## Not the cause: too few distractors

| | Rows with names on screen | Names on screen, p50 / p90 | Swap rows | Other names on screen in a swap row, p50 | Keep rows with ≥3 names on screen |
|---|---|---|---|---|---|
| v7 | 8,388 | 7 / 13 | 15.7% | 7 | 26.4% |
| claude2 | 8,695 | 7 / 19 | 24.5% | 7 | 25.4% |

Both sets put about seven other names beside every swap, and as many rows keep a spoken name amid names on screen.

## The cause: a few names nearly always get swapped in

| | Swaps | Distinct names swapped | Share of swaps, top 10 names |
|---|---|---|---|
| v7 | 1,735 | 377 | 12% |
| claude2 | 2,948 | 913 | 34% |

Top names, swaps / rows with the name on screen:

- v7: Chidi 24/218, Eilidh 23/246, Thandiwe 22/252, Sipho 21/250, Søren 20/264 — each swapped in about 1 row in 10
  of those that show it.
- claude2: Siobhan 217/464, Aoife 135/163, Joaquín 131/243, Thandiwe 129/223, Saoirse 102/134, Ngozi 101/150,
  Xiomara 60/72, Niamh 51/60, Wojciech 47/50 — most of them swapped in whenever they're on screen.

In claude2, an unusual name on screen predicts that it goes into the reply; the writer mostly put such a name on screen
when the speaker was about to say it. The model learns "an unusual screen name belongs in the reply", not "only the one
that sounds like the spoken word". The contrastive pairs added more swaps of the same kind, and E2B then put in
Grzegorz, the unusual name on that screen. v7's templated screens show each name in hundreds of rows where it isn't
said, so screen presence alone tells v7 little.

The swaps are also looser by spelling: the median similarity of a swapped name to the closest spoken span (difflib) is
0.83 in v7 and 0.71 in claude2. That is mostly the same few names: Aoife, Niamh, Siobhan and Saoirse are spelled
nothing like they sound, so they score low even when right.

## Fix, data only

1. Downsample claude2's swap rows so no name is swapped in more than about a quarter of the rows that show it, and no
   name carries more than ~1% of all swaps. Filtering only: no new rows, no template edits. Retrain E2B (~1 h), bench
   and replay against v7 and E2B claude2.
2. If that helps but costs name recall, have the writer add Claude-written keep rows where those same names sit on
   screen unsaid.
