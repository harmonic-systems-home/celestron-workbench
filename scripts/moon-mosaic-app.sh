#!/usr/bin/env bash
# Builds the Moon Mosaic app (ADR 0019) as macos/MoonMosaic/build/Moon Mosaic.app
# for Apple silicon and Intel, signed ad hoc: first the Rust mount library,
# then the Swift app linked against it.
#   --install           copies it to ~/Applications on this Mac
#   --deploy [HOST]     copies it to ~/Applications on another Mac over SSH,
#                       installs ZWO's camera library there if missing, and
#                       opens it; HOST defaults to AUX_LISTENER_HOST.
set -euo pipefail

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
pkg="$root/macos/MoonMosaic"
app="$pkg/build/Moon Mosaic.app"
prefix="${CWB_BUNDLE_ID_PREFIX:-com.popperbiz}"

"$root/scripts/mount-ffi-lib.sh"
build=(swift build --package-path "$pkg" -c release --arch arm64 --arch x86_64)
"${build[@]}" --product MoonMosaic
bin="$("${build[@]}" --show-bin-path)/MoonMosaic"
# The stacker, stitcher and finisher, run by the app as programs (ADR 0028).
tools=(cwb-moon-stack cwb-moon-stitch cwb-moon-finish)
for target in aarch64-apple-darwin x86_64-apple-darwin; do
  (cd "$root/rust" && cargo build --release --locked --target "$target" "${tools[@]/#/--package=}")
done

# The commit it was built from, "-modified" when the app's sources had
# uncommitted changes: run records and logs name it, so a run's issues can
# be matched to the version that fixed them.
commit="$(git -C "$root" rev-parse --short HEAD)"
if ! git -C "$root" diff --quiet HEAD -- macos/MoonMosaic/Sources macos/MoonMosaic/Package.swift rust; then
  commit="$commit-modified"
fi

rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin" "$app/Contents/MacOS/MoonMosaic"
for t in "${tools[@]}"; do
  lipo -create "$root/rust/target/aarch64-apple-darwin/release/$t" \
    "$root/rust/target/x86_64-apple-darwin/release/$t" -output "$app/Contents/MacOS/$t"
done
mkdir -p "$app/Contents/Resources"
cp "$pkg/Icon/AppIcon.icns" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>MoonMosaic</string>
  <key>CFBundleIdentifier</key><string>$prefix.MoonMosaic</string>
  <key>CFBundleName</key><string>Moon Mosaic</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>$commit</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# Signed with an Apple Development identity when there is one (the
# APPLE_TEAM_ID team's if that is set), so macOS keeps its permissions (removable volumes) across
# builds; an ad-hoc signature is new each build and asks again.
ident=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" \
  | grep -F "${APPLE_TEAM_ID:+($APPLE_TEAM_ID)}" | head -1 | awk '{print $2}')
for t in "${tools[@]}"; do codesign --force --sign "${ident:--}" "$app/Contents/MacOS/$t"; done
codesign --force --sign "${ident:--}" "$app"
echo "Built $app"

case "${1:-}" in
  --install)
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Moon Mosaic.app"
    cp -R "$app" "$HOME/Applications/"
    echo "Installed in ~/Applications"
    ;;
  --deploy)
    host="${2:-${AUX_LISTENER_HOST:-}}"
    if [ -z "$host" ]; then
      echo "Give the other Mac as --deploy user@host, or set AUX_LISTENER_HOST." >&2
      exit 1
    fi
    if ! ssh "$host" 'test -f ~/Library/Application\ Support/MoonMosaic/lib/libASICamera2.dylib'; then
      echo "Installing ZWO's camera library on $host"
      ssh "$host" 'zsh -lc "bash -s"' < "$root/scripts/zwo-camera-lib.sh"
    fi
    ssh "$host" 'osascript -e "quit app \"Moon Mosaic\"" 2>/dev/null; mkdir -p ~/Applications'
    rsync -a --delete "$app/" "$host:Applications/Moon Mosaic.app/"
    ssh "$host" 'open ~/Applications/"Moon Mosaic.app"'
    echo "Installed and opened on $host"
    ;;
esac
