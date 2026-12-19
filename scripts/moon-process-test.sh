#!/usr/bin/env bash
# Tests scripts/moon-process.sh on a synthetic session (ADR 0019, step 6):
# MoonMosaicSynth writes SER tiles of the fake camera's Moon (aiming errors,
# drift, jitter, noise), the session log and the truth; the script stacks and
# stitches them; moon_process_check.py scores the mosaic against the truth.
#   scripts/moon-process-test.sh [--pss]   (--pss also runs the PSS route)
set -euo pipefail

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
pkg="$root/macos/MoonMosaic"
arch="$(uname -m | sed 's/arm64/aarch64/')"
work="$(mktemp -d "${TMPDIR:-/tmp}/moon-process-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

"$root/scripts/mount-ffi-lib.sh" >/dev/null
swift build --package-path "$pkg" -c release --product MoonMosaicSynth >/dev/null
"$(swift build --package-path "$pkg" -c release --show-bin-path)/MoonMosaicSynth" "$work/session"

check() {
  uv run --quiet --python "cpython-3.10+-macos-$arch-none" --script \
    "$root/scripts/moon_process_check.py" "$work/session"
}

echo "== Quick stack, Hugin"
"$root/scripts/moon-process.sh" "$work/session" --quick --stitcher hugin --finisher python
check

again() {
  rm -rf "$work/session/processing" "$work/session"/Moon_*.tif "$work/session"/Moon_*.jpg "$work/session/report.pdf"
  mv "$work/session/captures/"* "$work/session/" 2>/dev/null || true
  "$root/scripts/moon-process.sh" "$work/session" "$@"
  check
}

echo "== Rust stacker, Hugin"
again --stitcher hugin

echo "== Rust stacker, stitcher and finisher (the defaults)"
again
test -s "$work/session/Moon_session.jpg"

if [ "${1:-}" = "--pss" ]; then
  echo "== Planetary System Stacker"
  again --stacker pss --stitcher hugin
fi
