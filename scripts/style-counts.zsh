#!/usr/bin/env zsh
# Counts-only look at opt-in history for #96's evidence plan: buckets each correction, typed correction and
# redictation by the corrected request's app. Prints counts and rates per bundle ID (else app name), never text.
# Usage: style-counts.zsh [--since DATE] [history.jsonl ...]
#   (defaults: this Mac's history plus every Mac's synced file; DATE is UTC, e.g. 2026-11-24 or 2026-11-24T12:00)
# Pairs: typed correction = inserted text vs the user's version; correction = the voice edit's selection vs its
# replacement; redictation = the first take's text vs the second's. Columns (an event can count in several of
# case, period and list):
#   case    only the casing changed (trailing period and list markers aside); case1: just the first letter
#   period  only a trailing period added or removed (casing and list markers aside)
#   list    list markers added or removed (number of lines starting with -, *, • or 1. / 1) changed)
#   breaks  only line breaks or blank lines added or removed (list markers the same)
#   reword  other wording change, words still ≥ 60% alike (the "same meaning" bucket; noisy)
#   other   everything else, including identical text and a second take that inserted nothing
# Then #177's table: layout-only fixes (case1, period, list or breaks, no other change) by the #170 format style in
# force for the corrected request, and how many go against it, by kind ("!"). Each style's layout, from its prompt:
#   None (plain, cleanup as is) and Email/Prompt: capital first letter, final period; Chat: lowercase, no period.
#   Lists and breaks: Email and Prompt make them, None and Chat don't. Against = the user's version differs from that
#   (a first word "I" never counts against). Own styles: no expectation, never against.
# The style: from the first request with a `format` on, the request's own (absent: None, as nothing formatted it);
# before that, from the current settings (`AppFormat.automatic` by bundle ID, mirrored below; profiles and hosts
# aside). The "source" rows split the counts by which. "inserts" counts insert requests only (a style lays them out).
set -euo pipefail
zparseopts -D -E -F -- -since:=since || exit 1
since=${since[-1]:-}
files=("$@")
(( $#files )) || files=(
  ~/Library/Application\ Support/Poptalk/history/history.jsonl(N)
  ~/Library/Mobile\ Documents/com~apple~CloudDocs/PopTalk/history/history-*.jsonl(N)
)
(( $#files )) || { print -u2 "No history files found."; exit 1 }

cat -- $files | jq -nrR --arg since "$since" '
  def trim: sub("^\\s+"; "") | sub("\\s+$"; "");
  def marker: "^\\s*([-*•]|[0-9]+[.)])\\s+";
  def markers: [split("\n")[] | select(test(marker))] | length;
  def plain: [split("\n")[] | sub(marker; "")] | join(" ") | gsub("\\s+"; " ") | trim | sub("\\.$"; "");
  def words: ascii_downcase | [splits("[^\\p{L}\\p{N}'"'"']+") | select(. != "")];
  # 2 × in-order matched words / total words, as Redictation.similarity.
  def similarity($a; $b):
    ($a | words) as $x | ($b | words) as $y
    | if ($x | length) == 0 or ($y | length) == 0 then 0 else
        (reduce $x[] as $w ([range(0; ($y | length) + 1) | 0];
           . as $p | reduce range(0; $y | length) as $j ([0];
             . + [if $w == $y[$j] then $p[$j] + 1 else ([.[$j], $p[$j + 1]] | max) end]))
         | .[-1]) * 2 / (($x | length) + ($y | length))
      end;
  def lines: [scan("\n")] | length;
  def buckets($a; $b):
    ($a // "" | trim) as $a | ($b // "" | trim) as $b
    | ($a | plain) as $pa | ($b | plain) as $pb
    | {list: (($a | markers) != ($b | markers))}
    | if $a != $b and ($pa | ascii_downcase) == ($pb | ascii_downcase) then
        .case = ($pa != $pb) | .case1 = (.case and $pa[1:] == $pb[1:])
        | .period = (($a | endswith(".")) != ($b | endswith(".")))
        | .breaks = ((.list | not) and ($a | lines) != ($b | lines))
        | .other = (.case or .period or .list or .breaks | not)
        | .layout = ((.case | not) or .case1) and (.case1 or .period or .list or .breaks)
        | .to = {up: ($pb | test("^\\p{Lu}")), dot: ($b | endswith(".")), i: ($pb | test("^I\\b")),
                 list: (($b | markers) > ($a | markers)), breaks: (($b | lines) > ($a | lines))}
      elif .list then .
      elif $a != $b and similarity($a; $b) >= 0.6 then .reword = true
      else .other = true end;
  # AppFormat.automatic and Terminal.bundleIDs (Sources/PoptalkCore/Format.swift, Terminal.swift) as of #170;
  # Herdr is a terminal by its libghostty symbols at run time (Terminal.exportsGhostty), listed here by ID.
  def automatic: (.bundleID // "" | ascii_downcase) as $b
    | if ["com.mitchellh.ghostty", "com.apple.terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty",
          "com.github.wez.wezterm", "org.alacritty", "io.alacritty", "dev.warp.warp-stable", "dev.warp.warp-preview",
          "co.zeit.hyper", "org.tabby", "com.superlogical.rex", "dev.herdr.app", "com.anthropic.claudefordesktop"] | index($b) then "prompt"
      elif ["com.tinyspeck.slackmacgap", "com.apple.mobilesms", "net.whatsapp.whatsapp", "desktop.whatsapp",
            "com.hnc.discord", "ru.keepcoder.telegram", "org.telegram.desktop", "org.whispersystems.signal-desktop",
            "com.automattic.beeper.desktop"]
           | index($b) then "chat"
      elif ["com.apple.mail", "com.microsoft.outlook"] | index($b) then "email"
      else "plain" end;
  def expect: {plain: {up: true, dot: true, blocks: false}, chat: {up: false, dot: false, blocks: false},
               email: {up: true, dot: true, blocks: true}, prompt: {up: true, dot: true, blocks: true}}[.];

  [inputs | fromjson? | select(type == "object" and (.at | type) == "string")]
  | (map(select(.type == "request" and .format != null) | .at) | min) as $start
  | map(select(.at >= $since))
  | (map(select(.type == "request")) | unique_by(.id)
     | map(if $start != null and .at >= $start then .style = (.format // "plain") | .src = "record"
           else .style = automatic | .src = "current" end)
     | INDEX(.id)) as $req
  | (map(select(.type == ("correction", "typedCorrection", "redictation")) | {type, id, at, by, text})
     | unique | map(select($req[.id]))) as $events
  | def app: .bundleID // .app;
    ($req | map(app) | group_by(.) | map({key: .[0], value: length}) | from_entries) as $requests
  | ($events | map($req[.id] as $r | $req[.by // ""] as $by
      | {app: ($r | app), style: $r.style, src: $r.src}
        + if .type == "typedCorrection" then buckets($r.text; .text)
          elif .type == "correction" then buckets($by.selection; $by.text)
          else buckets($r.text; $by.text) end
      | (.style | expect) as $e
      | .bad = (if .layout and $e then {case1: (.case1 and .to.up != $e.up and (.to.i | not)),
          period: (.period and .to.dot != $e.dot), list: (.list and .to.list != $e.blocks),
          breaks: (.breaks and .to.breaks != $e.blocks)} else {} end)
      | .against = ([.bad[]] | any))) as $rows
  | ["case", "case1", "period", "list", "breaks", "reword", "other"] as $cols
  | def counts($app): ($rows | map(select($app == null or .app == $app))) as $r
      | [($requests | if $app then .[$app] else add // 0 end), ($r | length)]
        + [$cols[] as $c | $r | map(select(.[$c])) | length];
    def rates: .[0] as $n | [.[0], (.[1:][] | if $n > 0 then (. * 1000 / $n | round / 10 | tostring) + "%" else "-" end)];
    ($requests | to_entries | sort_by(-.value, .key) | map(.key)) as $apps
  | ["case1", "period", "list", "breaks"] as $kinds
  | ($req | map(select(.action == "insert"))) as $inserts
  | def layout(f): ($inserts | map(select(f)) | length) as $n | ($rows | map(select(f and .layout))) as $r
      | [$n, ($r | length), ($r | map(select(.against)) | length)]
        + [$kinds[] as $k | ($r | map(select(.[$k])) | length), ($r | map(select(.bad[$k])) | length)];
    ([$inserts[], $rows[] | .style] | unique
     | sort_by(. as $s | ["plain", "chat", "email", "prompt"] | index($s) // 9)) as $styles
  | ["app", "requests", "events"] + $cols,
    ($apps[] | [.] + counts(.)), (["all"] + counts(null)),
    ["% of requests", "requests", "events"] + $cols,
    ($apps[] | [.] + (counts(.) | rates)), (["all"] + (counts(null) | rates)),
    ["style", "app", "inserts", "layout", "against"] + [$kinds[] | ., . + "!"],
    ($styles[] as $s
     | ([$inserts[], $rows[] | select(.style == $s) | app] | unique
        | map(. as $a | {a: $a, n: ($inserts | map(select(.style == $s and app == $a)) | length)})
        | sort_by(-.n, .a)[] | .a as $a | [$s, $a] + layout(.style == $s and app == $a)),
       [$s, "all"] + layout(.style == $s)),
    (["all", "all"] + layout(true)),
    ("record", "current" | . as $src | ["source", $src] + layout(.src == $src))
  | @tsv' | column -t -s $'\t'
