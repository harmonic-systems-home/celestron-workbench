#!/usr/bin/env bash
# Measures whether a drive can take Moon Mosaic's capture: writes tile-sized
# files of random data (as incompressible as video) to <folder>, as a
# capture does, and reports each file's write speed and the sustained rate.
# The files are deleted afterwards.
#
#   scripts/drive-speed.sh <folder on the drive> [tiles] [MB per tile]
#   ssh <laptop> bash -s -- /Volumes/<drive> < scripts/drive-speed.sh
#
# Defaults: 16 tiles of 190 MB (3 s of 1920×1080 at ~80 fps, the sharpest
# 40% saved). A capture writes one tile about every 7 s, so a drive keeps up
# if it sustains at least the tile size / 7 s (about 27 MB/s here; 70 MB/s
# if every frame is saved, 460 MB a tile).
set -euo pipefail

dir="${1:?usage: drive-speed.sh <folder> [tiles] [MB per tile]}"
tiles="${2:-16}"
mb="${3:-190}"
test -d "$dir" && test -w "$dir" || { echo "Can't write to $dir" >&2; exit 1; }
work="$dir/.drive-speed-$$"
mkdir "$work"
trap 'rm -rf "$work"' EXIT
free_mb=$(df -m "$dir" | awk 'NR==2 {print $4}')
[ "$free_mb" -gt $((tiles * mb + 500)) ] || { echo "Only $free_mb MB free there; need $((tiles * mb + 500))." >&2; exit 1; }

# One tile's worth of random data, in memory's file cache.
src="${TMPDIR:-/tmp}/drive-speed-src-$$"
trap 'rm -rf "$work" "$src"' EXIT
dd if=/dev/urandom of="$src" bs=1m count="$mb" 2>/dev/null
cat "$src" > /dev/null

echo "Writing $tiles tiles of $mb MB to $dir"
start=$(python3 -c 'import time; print(time.time())')
slow=0
for i in $(seq 1 "$tiles"); do
  t0=$(python3 -c 'import time; print(time.time())')
  # F_FULLFSYNC-like: the copy isn't done until it's on the drive.
  python3 - "$src" "$work/tile-$i.ser" <<'EOF'
import os, sys, shutil
with open(sys.argv[1], "rb") as a, open(sys.argv[2], "wb") as b:
    shutil.copyfileobj(a, b, 8 << 20)
    b.flush()
    os.fsync(b.fileno())
EOF
  t1=$(python3 -c 'import time; print(time.time())')
  s=$(python3 -c "print(f'{$t1 - $t0:.1f}')")
  rate=$(python3 -c "print(round($mb / max($t1 - $t0, 0.001)))")
  over=$(python3 -c "print(int($t1 - $t0 > 7))")
  slow=$((slow + over))
  echo "  tile $i: $s s ($rate MB/s)$([ "$over" = 1 ] && echo '  slower than a capture')"
done
end=$(python3 -c 'import time; print(time.time())')
python3 -c "
t = $end - $start
print(f'Sustained: {round($tiles * $mb / t)} MB/s; {t / $tiles:.1f} s a tile against about 7 s between tiles.')
print('Keeps up.' if t / $tiles <= 7 and $slow == 0 else 'Falls behind: $slow tile(s) took longer than a capture leaves.')
"
