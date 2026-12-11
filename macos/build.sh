#!/bin/bash
# Builds "Model Monitor.app" into macos/build.
#   macos/build.sh             build only
#   macos/build.sh --install   build, copy to /Applications and start it
# The app carries the bridge and the usage model, so the installed copy does not
# depend on this folder. It needs Node.js 22.12 or newer on the machine to run.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
app="$here/build/Model Monitor.app"
identifier="io.github.ludengz.ModelMonitor"

version="$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$repo/package.json" | head -n 1)"
[ -n "$version" ] || { echo "version not found in package.json" >&2; exit 1; }

swift build --package-path "$here" -c release
binary="$(swift build --package-path "$here" -c release --show-bin-path)/ModelMonitor"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/bridge"
cp "$binary" "$app/Contents/MacOS/ModelMonitor"
sed "s/__VERSION__/$version/g" "$here/Info.plist" > "$app/Contents/Info.plist"
# The bridge serves its pages from the monitor folder beside it, and the app
# reads the usage model from the same copy.
cp "$repo/codex-usage-bridge.js" "$app/Contents/Resources/bridge/"
cp -R "$repo/monitor" "$app/Contents/Resources/bridge/monitor"
cp "$here/menubar.js" "$here/exit-with-parent.js" "$app/Contents/Resources/"

# The icon is drawn by the app itself, so there is no image file to keep in step.
iconset="$here/build/AppIcon.iconset"
rm -rf "$iconset"
"$app/Contents/MacOS/ModelMonitor" --make-icon "$iconset"
iconutil --convert icns --output "$app/Contents/Resources/AppIcon.icns" "$iconset"
rm -rf "$iconset"

# An ad-hoc signature: enough for a build that runs where it was made.
codesign --force --sign - --identifier "$identifier" "$app"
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
