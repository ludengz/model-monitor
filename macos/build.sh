#!/bin/bash
# Builds "Model Monitor.app" into macos/build.
#   macos/build.sh             build only
#   macos/build.sh --install   build, copy to /Applications and start it
# The app carries the bridge and the usage model, so the installed copy does not
# depend on this folder, nor on Rust or Node.js. Building it needs Rust; with
# RUST_BOOTSTRAP=1 a missing toolchain is downloaded into .tools/rust.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
app="$here/build/Model Monitor.app"
identifier="io.github.ludengz.ModelMonitor"

version="$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$repo/package.json" | head -n 1)"
[ -n "$version" ] || { echo "version not found in package.json" >&2; exit 1; }

# As old as the app's own LSMinimumSystemVersion.
MACOSX_DEPLOYMENT_TARGET=13.0 "$repo/scripts/cargo.sh" build --release --locked --bin model-monitor-bridge
bridge="${CARGO_TARGET_DIR:-$repo/bridge/target}/release/model-monitor-bridge"

swift build --package-path "$here" -c release
binary="$(swift build --package-path "$here" -c release --show-bin-path)/ModelMonitor"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/ModelMonitor"
sed "s/__VERSION__/$version/g" "$here/Info.plist" > "$app/Contents/Info.plist"
# The bridge has its pages inside it. Their font's license goes along.
cp "$bridge" "$app/Contents/Helpers/model-monitor-bridge"
cp "$repo/monitor/model.js" "$here/menubar.js" "$app/Contents/Resources/"
cp "$repo/monitor/fonts/OFL.txt" "$app/Contents/Resources/Lexend-OFL.txt"

# The icon is drawn by the app itself, so there is no image file to keep in step.
iconset="$here/build/AppIcon.iconset"
rm -rf "$iconset"
"$app/Contents/MacOS/ModelMonitor" --make-icon "$iconset"
iconutil --convert icns --output "$app/Contents/Resources/AppIcon.icns" "$iconset"
rm -rf "$iconset"

# An ad-hoc signature: enough for a build that runs where it was made. The bridge is
# signed first, because the app's signature covers it.
codesign --force --sign - --identifier "$identifier.bridge" "$app/Contents/Helpers/model-monitor-bridge"
codesign --force --sign - --identifier "$identifier" "$app"
codesign --verify --deep --strict "$app"
echo "Built $app"

if [ "${1:-}" = "--install" ]; then
  # The app has to live in /Applications. macOS 27's menu bar host cannot tell which
  # app an item belongs to when the app sits in the home folder, and a menu bar
  # manager that hides items by giving macOS a list of allowed apps (Thaw) then
  # hides the item with no way to show it again.
  folder="/Applications"
  if [ ! -w "$folder" ]; then
    folder="$HOME/Applications"
    mkdir -p "$folder"
    echo "warning: /Applications is not writable for this account, installing to $folder." >&2
    echo "         A menu bar manager may keep the item hidden there; move the app to /Applications to fix that." >&2
  fi
  target="$folder/Model Monitor.app"
  # Earlier versions of this script installed into the home folder.
  previous="$HOME/Applications/Model Monitor.app"
  # A copy still running, from here or from an earlier install, would make the new one
  # step aside. Stopping it needs no permission to script other apps, and its bridge
  # ends with it.
  if pkill -x ModelMonitor 2>/dev/null; then
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      pgrep -x ModelMonitor >/dev/null 2>&1 || break
      sleep 0.5
    done
    sleep 1
  fi
  rm -rf "$target"
  [ "$previous" = "$target" ] || rm -rf "$previous"
  cp -R "$app" "$target"
  open "$target"
  echo "Installed and started $target"
fi
