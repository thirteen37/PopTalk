#!/bin/zsh
# Renders the README's overlay screenshots (docs/images/overlay-*.png) from the real overlay layout, invented text only.
set -e
cd "${0:A:h}/.."
swift build --product Poptalk
"$(swift build --show-bin-path)/Poptalk" --render-overlay docs/images
ls -l docs/images/overlay-*.png
