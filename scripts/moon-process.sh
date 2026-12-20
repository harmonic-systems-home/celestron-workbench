#!/usr/bin/env bash
# Stacks and stitches a Moon mosaic session into <session>/Moon_<session>.tif (then moon_finish.py: captures/, JPEG, report.pdf, run log)
# (ADR 0019, step 6; ADRs 0023 and 0024): the Rust stacker per tile, then the
# Rust stitcher. Run on the desktop Mac.
#   scripts/moon-process.sh <session folder> [--stacker rust|pss|quick] [--stitcher rust|hugin]
#                           [--finisher rust|python]
#                           [--reference IMAGE] [--pss PATH] [--hugin DIR]
#     --stacker     rust, this project's own (default; needs cargo); pss,
#                   Planetary System Stacker; or quick, the script's simple
#                   one (also --quick)
#     --stitcher    rust, this project's own (default), or hugin
#     --finisher    rust, this project's own (default), or python,
#                   moon_finish.py's own steps
#     --reference   place tiles by another picture of the Moon (uses hugin)
#     --camera ARCSEC TURN  the camera's scale and turn, when Orient Camera
#                   got them wrong
#     --pss PATH    PlanetarySystemStacker (default ~/venvs/pss/bin/…, or $PSS)
#     --hugin DIR   Hugin's command-line tools (default
#                   /Applications/Hugin/tools_mac, or $HUGIN_TOOLS)
# Needs uv (brew install uv); it fetches numpy and tifffile on first run.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
if ! command -v uv >/dev/null; then
  echo "Needs uv: brew install uv" >&2
  exit 1
fi
case " $* " in
  *" --quick "* | *" --stacker quick "* | *" --stacker=quick "* | *" --stacker pss "* | *" --stacker=pss "*) ;;
  *) (cd "$here/../rust" && cargo build --release --locked --quiet -p cwb-moon-stack) ;;
esac
case " $* " in
  *" --stitcher hugin "* | *" --stitcher=hugin "* | *" --reference "* | *" --reference="*) ;;
  *)
    (cd "$here/../rust" && cargo build --release --locked --quiet -p cwb-moon-stitch) ;;
esac
case " $* " in
  *" --finisher python "* | *" --finisher=python "*) ;;
  *)
    (cd "$here/../rust" && cargo build --release --locked --quiet -p cwb-moon-finish) ;;
esac
# A native Python (uv may otherwise pick an Intel one under Rosetta).
arch="$(uname -m | sed 's/arm64/aarch64/')"
exec uv run --quiet --python "cpython-3.10+-macos-$arch-none" --script \
  "$here/moon_process.py" "$@"
