#!/usr/bin/env bash
# Compares a simulated run's mosaic (Moon_<session>.tif) with the scene image it was made from
# (run scripts/moon-process.sh first). See scripts/moon_compare_scene.py.
#   scripts/moon-compare-scene.sh <session folder> [--scene IMAGE] [--out DIR]
# Needs uv (brew install uv); it fetches numpy, scipy, tifffile and Pillow on
# first run.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
if ! command -v uv >/dev/null; then
  echo "Needs uv: brew install uv" >&2
  exit 1
fi
arch="$(uname -m | sed 's/arm64/aarch64/')"
exec uv run --quiet --python "cpython-3.10+-macos-$arch-none" --script \
  "$here/moon_compare_scene.py" "$@"
