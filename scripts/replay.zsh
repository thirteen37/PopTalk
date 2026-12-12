#!/usr/bin/env zsh
# Ship check for prompt, model and guard changes: replays real history dictations through Pipeline
# (`PoptalkBench --replay`) for each config, back to back, and prints counts only. Run outside the sandbox.
# Usage: scripts/replay.zsh [--model ID] [--timeout S] [--subset REGEX] [--guards -NAME,...] [--skip-gate on|off]
#          [--fidelity on|shadow|off] [--format on|off|base|e4b|DIR] [--history FILE]... [--words] [--edits | --commands] [--keep] [CONFIG ...]
#   CONFIG: `current` (the built prompt; the default) or a dictation system prompt file (--dictation-prompt-file).
#   --model defaults to the shipped E2B v7 fine-tune, --timeout to the app's 4 s; --history to this Mac's file plus every Mac's synced file.
#   --subset adds rows for dictations whose transcript matches REGEX (jq regex, case-insensitive).
#   --guards turns off the named Pipeline guards for every config (PoptalkBench --guards, #108).
#   --skip-gate turns the skip gate on or off for every config (PoptalkBench --skip-gate, #122; default off).
#   --fidelity: the fidelity probe (PoptalkBench --fidelity, #75 step 2), `on` by default like the app: scores every
#     reply and rejects; `shadow` only counts; `off` skips it. Adds a second table: replies the probe would reject, overlap with the deterministic rejects
#     (guard), replies it rejected (acted), and its own ms per reply. Of the probe-only rejects: po-same have the
#     transcript's words exactly (casing and punctuation only: likely false rejects), po-new add a word it lacks.
#   --format: "Format for the app" (#170, PoptalkBench --format), off by default like the app: each dictation gets its
#     app's automatic style by bundle ID. `on` runs the app's default format model (the format fine-tune, swapped in
#     on --model); `base` the cleanup model with LoRA off, `e4b` base E4B, a DIR that format adapter (#193), for comparison. Adds a table per config and style: dictations, format model calls, word-check
#     passes and rejects, errors (timeouts), and the call's ms (p50, p90). `stray` then counts its lists too.
#   --words adds training/word_changes.py tables per config (#126): word changes from the transcript the model saw to
#     its reply and to the inserted text, by transcript length; "other" counts grammar and content rewrites.
# Input: opt-in history dictations (no selection) that called a model, deduped by id; app, window, screen text and
#   vocabulary are read back from the recorded prompt, the transcript is the one Pipeline got. Older prompt formats
#   that don't parse are skipped and counted.
#   `audio` (the saved recording's file name) and `boost` ride along for scripts/replay-audio.zsh (#164); `at` and `text`
#   (inserted) for the history lexicon (#206). Vocabulary is the saved terms only: the lexicon terms a prompt
#   listed after them (the trace's `lexicon` count) are dropped, since each config picks its own.
# The history lexicon (#206): `current` gets it as the app does, built from the same history files up to each dictation's
#   time (PoptalkBench --lexicon); `off:lexicon` is `current` without it. `replay.zsh off:lexicon current` is the ship
#   check: its lexicon table, after the fired table, counts per config the dictations whose prompt listed lexicon terms
#   (given) and the terms, outputs that differ from the first config's (diff), and dictations where a listed term is in
#   this output (whole word, as spelled) but not in the first config's (lex+: a possible false swap).
#   --lexicon-count runs no model: what the lexicon would list and boost per dictation (PoptalkBench --lexicon-count).
# Columns:
#   raw      raw transcript inserted ("(raw)" label) though the model replied: a guard rejected the reply
#   len content correct protect echo notext swap   raw split by the guard that rejected the reply: maxCleanupLength,
#            dropsContent, dropsCorrection (#173), dropsProtected, echoesContext, nothing left after stripping chatter,
#            or swapsScreenTerm (#190)
#   chatter marks cue opener spoken   replies (used or not) that stripChatter, restoreMarks, openingCue, opener or
#            restoreSpoken changed (#117, #171, #190)
#   timeout  "(raw)" with no reply: the model timed out or failed
#   stray    output has a list line ("- ", "* ", "1. ") and the transcript has none (spoken lists count too)
#   empty    Nothing inserted, or blank output
#   diff     output differs from the first config's for the same dictation
#   raw+ raw-  raw or timeout here but not in the first config, and the reverse
#   mean/p50/p90  seconds per dictation
# After the columns, when outputs carry `fired` (#182): a table of how many dictations each named rule
#   (`Pipeline.rules`) changed or decided something in, per config.
#   A CONFIG `off:NAME[,NAME]` (#182) is `current` with those guards off (PoptalkBench --guards), in place of
#     --guards: `replay.zsh off:spokenMarks current` shows in `diff` what the step changes.
#   A CONFIG `conventions:FILE` (#199) is `current` with the writing-conventions postpass, FILE (conventions.json format)
#     pinning the forms: `replay.zsh current conventions:bench/conventions-fixture.json` is its ship check. `diff` then
#     counts the dictations the postpass changed, and the fired table's `conventions` row the ones it rewrote: equal
#     unless the model itself varied.
#   After the fired table, a cue table (#182 step 3): per layout command said ("question mark", "new line", ...), how
#     many times it read as a command, unclear or a mention.
#   --edits (#182) replays history edits instead (a selection, or a tap-then-hold edit of the last insert), with
#     CONFIG `current` or an edit system prompt file. Columns: shortcut (answered in code: literally, spelledWord,
#     replaceWith), model (the edit model's reply parsed), replaced / corrected / edited / inserted (the outcome),
#     nothing, error, override (an insert turned into a replace), spliced (spliceChange changed the reply),
#     doubled (doublesSelection held), diff, then seconds. The fired table follows.
#   --commands (#182) runs no model: counts the dictations that say a phrase of the command table (Commands.table),
#     per kind and per phrase, and how many today's prepass executes one in.
# Inputs and outputs are history content: they live in a private temp dir, deleted at exit, and are never printed.
#   --keep (#210) keeps them instead, inside the opt-in history folder (a wipe deletes them):
#     ~/Library/Application Support/Poptalk/history/replays/<timestamp>/, mode 0700, with `configs` (the config names,
#     in order: out-0.jsonl is the first). Only the last `keep_runs` runs stay. scripts/replay-diff.zsh compares two configs.
# Internal, for scripts/test-replay.zsh: `replay.zsh build HISTORY...`, `replay.zsh counts IN OUT...`,
#   `replay.zsh build-edits HISTORY...`, `replay.zsh counts-edits OUT...` and `replay.zsh keep-dir ROOT`.
set -euo pipefail
umask 077

build() {
  cat -- "$@" | jq -cnR '
    def unesc: gsub("&quot;"; "\"") | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&amp;"; "&");
    # Pipeline joins OCR and field text with "\n" and clips them to 3000 and 4000 characters: split back at a
    # newline that keeps both within budget, so the replayed prompt is the recorded one.
    def split_screen: . as $b
      | if length <= 4000 then {ocr: "", ax: .} else
          ([indices("\n")[] | select(. <= 3000 and ($b | length) - . - 1 <= 4000)] | first) as $p
          | if $p then {ocr: .[:$p], ax: .[$p + 1:]} else {ocr: "", ax: .} end
        end;
    [inputs | fromjson? | select(type == "object" and .type == "request" and (.selection // "") == ""
                                 and (.messages | type) == "array")]
    | unique_by(.id) | sort_by(.at)[]
    | .id as $id | .transcript as $t
    | ([.trace[]? | select(.name == "lexicon") | .note // "0" | tonumber] | first // 0) as $lex
    | ([.messages[] | select(.role == "user")] | last | .content // ""
       | capture("^<screen app=\"(?<app>[^\"]*)\" window=\"(?<window>[^\"]*)\">\n(?<screen>.*)\n</screen>(\n<vocabulary>(?<vocab>.*)</vocabulary>)?\n<transcript>"; "p")
         // null) as $m
    | if $m == null then {skipped: true} else
        {id: $id, transcript: $t, app: ($m.app | unesc), window: ($m.window | unesc),
         bundleID: .bundleID, vocabulary: ([($m.vocab // "") | split(", ")[] | select(. != "") | unesc] | .[:length - $lex]),
         audio: .audio, boost: (.boost // []), at: .at, text: .text}
        + ($m.screen | unesc | split_screen)
      end'
}

# History edits (#182): requests with a selection. One a shortcut answered made no model call: it replays with no screen.
build_edits() {
  cat -- "$@" | jq -cnR '
    def unesc: gsub("&quot;"; "\"") | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&amp;"; "&");
    def split_screen: . as $b
      | if length <= 4000 then {ocr: "", ax: .} else
          ([indices("\n")[] | select(. <= 3000 and ($b | length) - . - 1 <= 4000)] | first) as $p
          | if $p then {ocr: .[:$p], ax: .[$p + 1:]} else {ocr: "", ax: .} end
        end;
    [inputs | fromjson? | select(type == "object" and .type == "request" and (.selection // "") != "")]
    | unique_by(.id) | sort_by(.at)[]
    | ([(.messages // [])[] | select(.role == "user")] | last | .content // ""
       | capture("^<screen app=\"(?<app>[^\"]*)\" window=\"(?<window>[^\"]*)\">\n(?<screen>.*)\n</screen>(\n<vocabulary>(?<vocab>.*)</vocabulary>)?\n<selection>"; "p")
         // {app: "", window: "", screen: "", vocab: null}) as $m
    | {id, transcript, selection, app: ($m.app | unesc), window: ($m.window | unesc),
       vocabulary: [($m.vocab // "") | split(", ")[] | select(. != "") | unesc]}
      + ($m.screen | unesc | split_screen)'
}

# How many requests each named rule fired in, per config; nothing unless an output carries `fired`.
fired() {
  local -a names=(${@[1,$# / 2]}) outs=(${@[$# / 2 + 1,-1]})
  jq -se 'any(.[]; .fired != null)' $outs > /dev/null 2>&1 || return 0
  integer k=0
  local f
  print
  for f in $outs; do jq -c --argjson k $((k++)) '{cfg: $k, fired: (.fired // [])}' $f; done | jq -nr '
    $ARGS.positional as $names | [inputs] as $all
    | ([$all[].fired[]] | unique) as $rules
    | (["rule"] + $names),
      ($rules[] as $r | [$r] + [range($names | length) as $k | $all | map(select(.cfg == $k and (.fired | index($r)))) | length])
    | @tsv' --args $names | column -t -s $'\t'
}

# The cue table (#182 step 3): per layout command said, how many times it read as a command, a mention or unclear
# (`Commands.cue`), whether or not a prepass step then executed it.
cues() {
  local -a names=(${@[1,$# / 2]}) outs=(${@[$# / 2 + 1,-1]})
  jq -se 'any(.[]; .cues != null)' $outs > /dev/null 2>&1 || return 0
  integer k
  print
  { print "config\tact\tsaid\tcommand\tunclear\tmention"
    for k in {1..$#outs}; do jq -sr --arg name $names[$k] '
      [.[] | .cues // empty | split(",")[] | select(. != "") | split(":") | {act: .[0], cue: .[1]}]
      | group_by(.act)[] | . as $g
      | [$name, .[0].act, length] + [("command", "unclear", "mention") as $c | $g | map(select(.cue == $c)) | length] | @tsv' $outs[$k]; done
  } | column -t -s $'\t'
}

counts_edits() {
  local f
  integer k=0
  for f; do jq -c --argjson k $((k++)) '.cfg = $k' $f; done | jq -nr '
    def pct($p): if length == 0 then 0 else .[(length * $p | ceil) - 1] end;
    def r2: . * 100 | round / 100;
    $ARGS.positional as $names
    | [inputs] as $all | [range($names | length) as $k | $all | map(select(.cfg == $k))] as $runs
    | ($runs[0] | map({key: .id, value: .output}) | from_entries) as $first
    | def has($g): map(select(.fired | index($g))) | length;
      def lab($l): map(select(.label == $l)) | length;
      ["config", "n", "shortcut", "model", "replaced", "corrected", "edited", "inserted", "nothing", "error", "override", "spliced", "doubled", "diff", "mean", "p50", "p90"],
      ($runs | to_entries[] | .key as $k | .value as $r | ($r | map(.seconds) | sort) as $s
       | [$names[$k], ($r | length),
          ($r | map(select(.fired | any(. == "literally" or . == "spelledWord" or . == "replaceWith"))) | length),
          ($r | has("editModel")), ($r | lab("Replaced")), ($r | lab("Corrected")), ($r | lab("Edited")), ($r | lab("Inserted")),
          ($r | map(select(.action == "nothing")) | length), ($r | map(select(.action == "error")) | length),
          ($r | has("asksToInsert")), ($r | has("spliceChange")), ($r | has("doublesSelection")),
          ($r | map(select(.output != $first[.id])) | length),
          (if $s == [] then 0 else $s | add / length | r2 end), ($s | pct(0.5) | r2), ($s | pct(0.9) | r2)])
    | @tsv' --args $names | column -t -s $'\t'
  fired $names $@
}

counts() {
  local input=$1 f; shift
  integer k=0
  for f; do jq -c --argjson k $((k++)) '.cfg = $k' $f; done | jq -nr --arg subset "$subset" --slurpfile in $input '
    def lists: [split("\n")[] | select(test("^\\s*([-*]|[0-9]+\\.) "))] | length > 0;
    def pct($p): if length == 0 then 0 else .[(length * $p | ceil) - 1] end;
    def r2: . * 100 | round / 100;
    ($in | map({key: .id, value: .transcript}) | from_entries) as $t
    | $ARGS.positional as $names
    | [inputs] as $all | [range($names | length) as $k | $all | map(select(.cfg == $k))] as $runs
    | ($runs[0] | map({key: .id, value: .output}) | from_entries) as $first
    | def raws: map(select(.label | contains("(raw)")) | .id);
      ($runs[0] | raws) as $firstRaw
    | def by($g): map(select(.rejectedBy == $g)) | length;
      def fixed($g): map(select(.repaired // [] | index($g))) | length;
      ["config", "set", "n", "raw", "len", "content", "correct", "protect", "echo", "notext", "swap", "chatter", "marks", "cue", "opener", "spoken", "timeout", "stray", "empty", "diff", "raw+", "raw-", "mean", "p50", "p90"],
      ($runs | to_entries[] | .key as $k | .value
       | (["all", .], (if $subset == "" then empty else ["subset", map(select($t[.id] // "" | test($subset; "i")))] end))
       | .[1] as $r | ($r | map(.seconds) | sort) as $s
       | [$names[$k], .[0], ($r | length),
          ($r | map(select((.label | contains("(raw)")) and .reply != null)) | length),
          ($r | by("length")), ($r | by("dropsContent")), ($r | by("dropsCorrection")), ($r | by("dropsProtected")), ($r | by("echoesContext")),
          ($r | by("empty")), ($r | by("swapsScreenTerm")), ($r | fixed("stripChatter")), ($r | fixed("restoreMarks")), ($r | fixed("openingCue")), ($r | fixed("opener")), ($r | fixed("restoreSpoken")),
          ($r | map(select((.label | contains("(raw)")) and .reply == null)) | length),
          ($r | map(select((.output | lists) and ($t[.id] // "" | lists | not))) | length),
          ($r | map(select(.label == "Nothing" or (.output | test("^\\s*$")))) | length),
          ($r | map(select(.output != $first[.id])) | length),
          ($r | raws - $firstRaw | length), ($r | map(.id) - ($r | raws) | map(select(IN($firstRaw[]))) | length),
          (if $s == [] then 0 else $s | add / length | r2 end), ($s | pct(0.5) | r2), ($s | pct(0.9) | r2)])
    | @tsv' --args $names | column -t -s $'\t'
  fidelity $names $@
  formats $names $@
  fired $names $@
  cues $names $@
  lexicon $names $@
}

# The lexicon table (#206), when an output carries `lexicon` (a config with the history lexicon).
lexicon() {
  local -a names=(${@[1,$# / 2]}) outs=(${@[$# / 2 + 1,-1]})
  jq -se 'any(.[]; .lexicon != null)' $outs > /dev/null 2>&1 || return 0
  integer k
  print
  { print "config\tn\tgiven\tterms\tdiff\tlex+"
    for k in {1..$#outs}; do jq -nr --arg name $names[$k] --slurpfile first $outs[1] --slurpfile this $outs[$k] '
      def esc: gsub("(?<c>[\\\\.^$|?*+()\\[\\]{}/-])"; "\\\(.c)");
      def has($t): test("(?<![\\p{L}\\p{N}])" + ($t | esc) + "(?![\\p{L}\\p{N}])");
      ($first | map({key: .id, value: .output}) | from_entries) as $f
      | $this | map(. as $r | $r + {plus: any($r.lexicon // [] | .[]; . as $t | ($r.output | has($t)) and (($f[$r.id] // "") | has($t) | not))})
      | [$name, length, (map(select(.lexicon // [] | length > 0)) | length), (map(.lexicon // [] | length) | add // 0),
         (map(select(.output != $f[.id])) | length), (map(select(.plus)) | length)] | @tsv'; done
  } | column -t -s $'\t'
}

# The format step's table (#170), for configs whose outputs carry `format` (--format on).
formats() {
  local -a names=(${@[1,$# / 2]}) outs=(${@[$# / 2 + 1,-1]})
  jq -se 'any(.[]; .format != null)' $outs > /dev/null 2>&1 || return 0
  integer k
  print
  { print "config\tstyle\tn\tcalled\tpassed\trejected\terror\tp50ms\tp90ms"
    for k in {1..$#outs}; do jq -sr --arg name $names[$k] '
      def pct($p): if length == 0 then 0 else .[(length * $p | ceil) - 1] end;
      map(select(.format != null and .format != "plain")) | group_by(.format)[]
      | (map(.formatSeconds // empty | . * 1000) | sort) as $ms
      | [$name, .[0].format, length, (map(select(.formatCalled)) | length),
         (map(select(.formatPassed == true)) | length), (map(select(.formatPassed == false)) | length),
         (map(select(.formatCalled and .formatPassed == null)) | length),
         ($ms | pct(0.5) | round), ($ms | pct(0.9) | round)] | @tsv' $outs[$k]; done
  } | column -t -s $'\t'
}

# The fidelity probe table (#75 step 2), for configs whose outputs carry `fidelity` (--fidelity on|shadow); over
# replies (timeouts excluded). guard: a deterministic reject. probe: the score is below Pipeline.fidelityProbeThreshold.
fidelity() {
  local -a names=(${@[1,$# / 2]}) outs=(${@[$# / 2 + 1,-1]})
  jq -se 'any(.[]; .fidelity != null)' $outs > /dev/null 2>&1 || return 0
  integer k
  print
  { print "config\treplies\tscored\tprobe\tboth\tprobe-only\tpo-same\tpo-new\tguard-only\tacted\tp50ms\tp90ms"
    for k in {1..$#outs}; do jq -sr --arg name $names[$k] '
      def pct($p): if length == 0 then 0 else .[(length * $p | ceil) - 1] end;
      def words: ascii_downcase | [scan("[a-z0-9]+")] | unique;
      map(select(.reply != null)) as $r
      | ($r | map(. + {g: (.rejectedBy != null and .rejectedBy != "fidelityProbe"), p: (.fidelityRejects == true),
                       said: ((.user // "") | capture("<transcript>(?<t>[\\s\\S]*)</transcript>").t // "" | words),
                       wrote: (.reply | words)})) as $x
      | ($x | map(select(.p and (.g | not)))) as $po
      | ($r | map(.fidelitySeconds // empty | . * 1000) | sort) as $ms
      | [$name, ($r | length), ($r | map(select(.fidelity != null)) | length), ($x | map(select(.p)) | length),
         ($x | map(select(.p and .g)) | length), ($po | length), ($po | map(select(.said == .wrote)) | length),
         ($po | map(select(.wrote - .said | length > 0)) | length),
         ($x | map(select(.g and (.p | not))) | length), ($r | map(select(.rejectedBy == "fidelityProbe")) | length),
         ($ms | pct(0.5) | round), ($ms | pct(0.9) | round)] | @tsv' $outs[$k]; done
  } | column -t -s $'\t'
}

# A new run folder under ROOT for --keep (#210), mode 0700, printed; older runs past the newest `keep_runs` are deleted.
keep_runs=3
keep_dir() {
  local root=$1 d
  mkdir -p -m 700 -- $root
  d=$root/$(date +%Y%m%d-%H%M%S)
  mkdir -m 700 -- $d
  local -a runs=($root/*(N/On))
  (( $#runs > keep_runs )) && rm -rf -- ${runs[keep_runs + 1,-1]}
  print -r -- $d
}

subset=""
names=()
if [[ ${1:-} == build ]]; then shift; build "$@"; exit; fi
if [[ ${1:-} == keep-dir ]]; then keep_dir $2; exit; fi
if [[ ${1:-} == build-edits ]]; then shift; build_edits "$@"; exit; fi
if [[ ${1:-} == counts-edits ]]; then shift; names=(${@:t}); counts_edits "$@"; exit; fi
if [[ ${1:-} == counts ]]; then
  shift; zparseopts -D -E -F -- -subset:=s || exit 1; subset=${s[-1]:-}
  names=(${@[2,-1]:t}); counts "$@"; exit
fi

zparseopts -D -E -F -- -model:=model -timeout:=timeout -subset:=s -guards:=guards -skip-gate:=gate -fidelity:=fid -format:=fmt -history+:=hist -words=words -edits=edits -commands=cmdcount -lexicon-count=lexcount -keep=keep || exit 1
model=${model[-1]:-adapters/gemma-4-e2b-poptalk-v10} timeout=${timeout[-1]:-4} subset=${s[-1]:-}
[[ ${gate[-1]:-off} == (on|off) ]] || { print -u2 -- "--skip-gate takes on or off"; exit 1 }
[[ ${fid[-1]:-on} == (on|shadow|off) ]] || { print -u2 -- "--fidelity takes on, shadow or off"; exit 1 }
[[ ${fmt[-1]:-off} == (on|off|base|e4b) || -d ${fmt[-1]} ]] || { print -u2 -- "--format takes on, off, base, e4b or an adapter dir"; exit 1 }
case ${fmt[-1]:-} in base|e4b) fmt=(--format on --format-model base-${fmt[-1]/base/e2b}) ;; (on|off|'') ;; *) fmt=(--format on --format-adapter ${fmt[-1]:A}) ;; esac
files=(${^${hist:#--history}}(:A))
(( $#files )) || files=(
  ~/Library/Application\ Support/Poptalk/history/history.jsonl(N)
  ~/Library/Mobile\ Documents/com~apple~CloudDocs/PopTalk/history/history-*.jsonl(N)
)
(( $#files )) || { print -u2 "No history files found."; exit 1 }
configs=() convs=()
for c in ${@:-current}; do
  if [[ $c == conventions:* ]]; then
    [[ -r ${c#conventions:} ]] || { print -u2 "Can't read conventions file ${c#conventions:}"; exit 1 }
    configs+=("") convs+=(${${c#conventions:}:A}) names+=conventions:${${c#conventions:}:t}
    continue
  fi
  [[ $c == current || $c == off:* || -r $c ]] || { print -u2 "Can't read prompt file $c"; exit 1 }
  if [[ $c == current || $c == off:* ]]; then configs+=(""); else configs+=(${c:A}); fi
  convs+=("") names+=${c:t}
done

cd "${0:A:h:h}"
mkdir -p .build
swift build -c release --product PoptalkBench > .build/replay-build.log 2>&1 || { print -u2 "Build failed: .build/replay-build.log"; exit 1 }
if (( $#keep )); then
  dir=$(keep_dir ~/Library/Application\ Support/Poptalk/history/replays)
  print -l -- $names > $dir/configs
  trap 'rm -f -- $dir/history.jsonl' EXIT  # a copy of the history files, not needed to inspect the run
  print "keeping this run in $dir"
else
  dir=$(mktemp -d "${TMPDIR:-/tmp}/poptalk-replay.XXXXXX")
  trap 'rm -rf -- $dir' EXIT
fi
if (( $#edits )); then
  build_edits $files > $dir/in.jsonl
  print "history files: $#files; edits: $(jq -s length $dir/in.jsonl)"
  outs=()
  for c in "${configs[@]}"; do
    scripts/wait-idle.zsh
    outs+=$dir/out-$#outs.jsonl
    print "== ${names[$#outs]}"
    .build/release/PoptalkBench --replay-edits $dir/in.jsonl $outs[-1] --edit-model $model ${c:+--edit-prompt-file} $c
  done
  counts_edits $outs
  exit 0
fi
build $files > $dir/all.jsonl
jq -c 'select(.skipped | not)' $dir/all.jsonl > $dir/in.jsonl
print "history files: $#files; dictations: $(jq -s length $dir/all.jsonl), replayed: $(jq -s length $dir/in.jsonl)"
if (( $#cmdcount )); then .build/release/PoptalkBench --command-count $dir/in.jsonl | column -t -s $'\t'; exit 0; fi
cat -- $files > $dir/history.jsonl  # the history lexicon's source (#206)
if (( $#lexcount )); then .build/release/PoptalkBench --lexicon-count $dir/in.jsonl --lexicon $dir/history.jsonl | column -t -s $'\t'; exit 0; fi

outs=()
for c in "${configs[@]}"; do
  scripts/wait-idle.zsh
  outs+=$dir/out-$#outs.jsonl
  print "== ${names[$#outs]}"
  off=""; [[ ${names[$#outs]} == off:* ]] && off=${names[$#outs]#off:}
  lex=(--lexicon $dir/history.jsonl)
  if [[ ,$off, == *,lexicon,* ]]; then lex=(); off=${(j:,:)${${(s:,:)off}:#lexicon}}; fi
  conv=${convs[$#outs]}
  .build/release/PoptalkBench --replay $dir/in.jsonl $outs[-1] --cleanup-model $model --cleanup-timeout $timeout $guards $gate $fid $fmt ${off:+--guards} ${off:+-${off//,/,-}} \
    $lex ${conv:+--conventions} $conv ${c:+--dictation-prompt-file} $c
done
counts $dir/in.jsonl $outs
(( $#words )) || exit 0
for k in {1..$#outs}; do
  print "== words: ${names[$k]}, model reply"
  jq -c 'select(.user != null and .reply != null) | {user, output: .reply}' $outs[$k] | uv run --script training/word_changes.py --by len
  print "== words: ${names[$k]}, inserted"
  jq -c 'select(.user != null) | {user, output}' $outs[$k] | uv run --script training/word_changes.py --by len
done
