#!/usr/bin/env sh
set -eu

moon run src/main.lua play partiture.lua
test -f dist/ballad/file-graph.json
test -f dist/ballad/bin/ballad
