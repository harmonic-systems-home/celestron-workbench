#!/usr/bin/env bash
# Copies Moon Mosaic runs from the capture laptop into the data folder, and
# with --free deletes from the laptop the runs whose copies check out.
#
#   scripts/moon-mosaic-pull.sh <data folder> [--small] [--free] [--older-than HOURS]
#
# --small copies everything but the videos (tile-*.ser): the laptop's
# stacks, mosaic, logs and session, in about a minute, enough to stitch,
# finish and publish. Run it first, then again without it (in the
# background) for the videos; only that pass checks and frees.
#
# The laptop is $AUX_LISTENER_HOST (ssh); its save folder is read from the
# app's settings there. Nothing in the data folder is overwritten: files
# already there are kept as they are (a run's files may have been moved
# into captures/ by moon_finish.py, which this follows). Then each run on
# the laptop is compared, file by file by checksum, with its copy.
#
# --free deletes a laptop run only when every file of it is in the data
# folder with the same checksum, and nothing in it changed in the last
# HOURS (default 12), so a run still open in the app is never touched.
# Setup folders, logs and mount traces are copied but never deleted (they
# are small). 2026-11-25: 16 tiles needed 8 GB with 5.7 GB free.
set -euo pipefail

data="" free=0 older=12 small=0
while [ $# -gt 0 ]; do
  case "$1" in
    --free) free=1 ;;
    --small) small=1 ;;
    --older-than) older="$2"; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) data="$1" ;;
  esac
  shift
done
[ -n "$data" ] && [ -d "$data" ] || { echo "usage: $0 <data folder> [--small] [--free] [--older-than HOURS]" >&2; exit 2; }
[ "$small" = 1 ] && [ "$free" = 1 ] && { echo "--small never frees: the videos aren't copied." >&2; exit 2; }
host="${AUX_LISTENER_HOST:?set AUX_LISTENER_HOST to the capture laptop (ssh)}"

# Host names never reach the output.
quiet() { sed -E 's/[A-Za-z0-9._-]+@[A-Za-z0-9._-]+/<laptop>/g; s/[A-Za-z0-9._-]+\.local/<laptop>/g'; }

remote="$(ssh -o ConnectTimeout=8 "$host" \
  'plutil -extract folder raw "$HOME/Library/Application Support/MoonMosaic/settings.json"' 2>/dev/null)" || {
  echo "Couldn't read the app's save folder on the laptop." >&2; exit 1; }
[ -n "$remote" ] || { echo "The app has no save folder set on the laptop." >&2; exit 1; }

# Each entry: name, newest file's age in minutes.
listing="$(ssh -n "$host" "cd $(printf %q "$remote") && for d in */; do d=\${d%/}; \
  n=\$(find \"\$d\" -type f -mmin -$((older * 60)) | head -1); echo \"\$d|\${n:+recent}\"; done")"

# Where a laptop entry's files are in the data folder.
dest_of() {
  local name="$1"
  if [ -d "$data/$name/captures" ]; then echo "$data/$name/captures"
  elif [ -d "$data/$name (no capture)" ]; then echo "$data/$name (no capture)"
  else echo "$data/$name"
  fi
}

freed=0 kept=0
# The listing on fd 3: ssh and rsync in the loop read stdin.
while IFS='|' read -r name recent <&3; do
  [ -n "$name" ] || continue
  dest="$(dest_of "$name")"
  mkdir -p "$dest"
  if [ "$small" = 1 ]; then
    rsync -a --ignore-existing --exclude 'tile-*.ser' "$host:$remote/$name/" "$dest/" 2>&1 | quiet
    echo "$name: all but the videos copied"
    continue
  fi
  rsync -a --ignore-existing "$host:$remote/$name/" "$dest/" 2>&1 | quiet
  # Anything the copy lacks or holds differently (by checksum).
  # (Lines starting "." are times or permissions only: the same contents.)
  diff="$(rsync -a --checksum --dry-run --itemize-changes "$host:$remote/$name/" "$dest/" 2>&1 | grep -v '^\.' | quiet || true)"
  size="$(ssh -n "$host" "du -sh $(printf %q "$remote/$name") | cut -f1")"
  if [ -n "$diff" ]; then
    echo "$name ($size): NOT the same in the data folder; kept on the laptop:"
    echo "$diff" | head -5 | sed 's/^/    /'
    kept=$((kept + 1))
    continue
  fi
  case "$name" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_*) ;;
    *) echo "$name ($size): copied and checked"; continue ;;
  esac
  if [ "$free" = 1 ] && [ -z "$recent" ]; then
    ssh -n "$host" "rm -rf -- $(printf %q "$remote/$name")"
    echo "$name ($size): copied and checked; deleted from the laptop"
    freed=$((freed + 1))
  elif [ -n "$recent" ]; then
    echo "$name ($size): copied and checked; changed in the last $older h, so kept on the laptop"
  else
    echo "$name ($size): copied and checked; --free would delete it from the laptop"
  fi
done 3<<< "$listing"

echo "Laptop: $(ssh -n "$host" "df -h $(printf %q "$remote") | tail -1 | awk '{print \$4}'") free; $freed run(s) deleted, $kept not matching."
