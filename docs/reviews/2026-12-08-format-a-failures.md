# #170 approach A: the formatter's failing cases

Base E2B (LoRA off), one prompt per style, format bench run 2026-12-08 (`--runs 3`). Scores: chat 10/10 cases, email 8/12, prompt 8/11. When the word check rejects a reply (`reworded`) the unformatted text goes in instead, so those are safe failures. `wrongList` is a list where none was wanted.

## f-e-greeting-paragraphs (email): wrongList in 3/3 runs

**Input**

```
Hi Marta, thanks for getting back to me so quickly about the lease. I've signed the renewal and put it in the post this morning. On a separate note, the kitchen tap has started dripping again, so could someone take a look when they're next in the building? Best, Leo
```

**Expected**

```
Hi Marta,

Thanks for getting back to me so quickly about the lease. I've signed the renewal and put it in the post this morning.

On a separate note, the kitchen tap has started dripping again, so could someone take a look when they're next in the building?

Best,
Leo
```

**Formatter reply (run 1)**

```
Hi Marta,

Thanks for getting back to me so quickly about the lease. I've signed the renewal and put it in the post this morning.

On a separate note:
- the kitchen tap has started dripping again

so could someone take a look when they're next in the building?

Best,
Leo
```

## f-e-meeting-notes (email): reworded in 3/3 runs

**Input**

```
Hi everyone, a few notes from today's meeting. The launch date is still the third of next month, and design will share final mockups by Wednesday. Engineering flagged that the payment flow needs another round of testing, so we've added a week of buffer. Finally, the holiday party is on the twentieth at the usual place, and partners are welcome. Thanks, Lena
```

**Expected**

```
Hi everyone,

A few notes from today's meeting.

The launch date is still the third of next month, and design will share final mockups by Wednesday.

Engineering flagged that the payment flow needs another round of testing, so we've added a week of buffer.

Finally, the holiday party is on the twentieth at the usual place, and partners are welcome.

Thanks,
Lena
```

**Formatter reply (run 1)**

```
Hi everyone,

a few notes from today's meeting.

The launch date is still the third of next month, and design will share final mockups by Wednesday.

Engineering flagged that the payment flow needs another round of testing, so we've added a week of buffer.

Finally, the holiday party is on the twentieth at the usual place, partners are welcome.

Thanks,
Lena
```

## f-e-no-greeting (email): reworded in 3/3 runs

**Input**

```
Just a quick update on the quarterly report. The sales figures are in and they look better than we expected, mostly thanks to the new region. I still need the marketing numbers before I can finish the summary, so please send them over when you can.
```

**Expected**

```
Just a quick update on the quarterly report. The sales figures are in and they look better than we expected, mostly thanks to the new region.

I still need the marketing numbers before I can finish the summary, so please send them over when you can.
```

**Formatter reply (run 1)**

```
Just a quick update on the quarterly report.

The sales figures are in and they look better than we expected, mostly thanks to the new region.

I still need the marketing numbers before I can finish the summary, so please send them over when you can.

Thanks,
Sam
```

## f-e-two-lists (email): reworded in 3/3 runs

**Input**

```
Hi Priyanka, for the workshop we'll provide the projector, the whiteboard, and lunch for everyone. Could your team bring the printed handouts, the name badges, and a spare laptop in case one fails? Thanks so much, Theo
```

**Expected**

```
Hi Priyanka,

For the workshop we'll provide:
- the projector
- the whiteboard
- lunch for everyone

Could your team bring:
- the printed handouts
- the name badges
- a spare laptop in case one fails?

Thanks so much,
Theo
```

**Formatter reply (run 1)**

```
Hi Priyanka,

for the workshop we'll provide the projector, the whiteboard, lunch for everyone.

Could your team bring:
- the printed handouts
- the name badges
- a spare laptop in case one fails?

Thanks so much,
Theo
```

## f-p-context-then-list (prompt): reworded in 3/3 runs

**Input**

```
I'm adding dark mode to the dashboard. The colors are defined in one theme file, but some components still use hard-coded values. Please find every hard-coded color in the components folder, replace each one with the matching theme variable, and list any color that has no match so I can add it.
```

**Expected**

```
I'm adding dark mode to the dashboard. The colors are defined in one theme file, but some components still use hard-coded values.

Please:
- find every hard-coded color in the components folder
- replace each one with the matching theme variable
- list any color that has no match so I can add it
```

**Formatter reply (run 1)**

```
I'm adding dark mode to the dashboard. The colors are defined in one theme file, but some components still use hard-coded values. Please find every hard-coded color in the components folder, replace each one with the matching theme variable, list any color that has no match so I can add it.
```

## f-p-requirements (prompt): reworded in 3/3 runs

**Input**

```
Write a small script that reads the CSV export, drops rows where the status is cancelled, groups the rest by customer, and prints the total per customer sorted from highest to lowest. Use only the standard library.
```

**Expected**

```
Write a small script that:
- reads the CSV export
- drops rows where the status is cancelled
- groups the rest by customer
- prints the total per customer sorted from highest to lowest

Use only the standard library.
```

**Formatter reply (run 1)**

```
Write a small script that reads the CSV export, drops rows where the status is cancelled, groups the rest by customer, and prints the total per customer sorted from highest to lowest. Use only the standard library.
```

## f-p-steps (prompt): reworded in 3/3 runs

**Input**

```
To cut a release, first run the full test suite, then bump the version in the package manifest, tag the commit with the new version, and finally push the tag so the build pipeline starts.
```

**Expected**

```
To cut a release:
1. first run the full test suite
2. then bump the version in the package manifest
3. tag the commit with the new version
4. finally push the tag so the build pipeline starts
```

**Formatter reply (run 1)**

```
To cut a release, first run the full test suite, then bump the version in the package manifest, tag the commit with the new version, finally push the tag so the build pipeline starts.
```

