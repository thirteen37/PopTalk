#!/bin/zsh
# Renders the README's overlay screenshots (docs/images/overlay-*.png) from the real overlay layout, invented text only, and the
# Stats tab's (docs/images/settings-stats-*.png) with sample counts.
# `--render-overlay` exits before the app starts; the 60 s alarm and the check after make sure no copy keeps running.
set -e
cd "${0:A:h}/.."
swift build --product Poptalk
bin="$(swift build --show-bin-path)/Poptalk"
perl -e 'alarm 60; exec @ARGV' "$bin" --render-overlay docs/images
if pgrep -f "^$bin" >/dev/null; then echo "Poptalk from $bin still running" >&2; exit 1; fi
ls -l docs/images/overlay-*.png docs/images/settings-*.png
