#!/bin/bash
# Runs the built app, as it ships, beside whatever is installed: another bundle
# identifier, port and data folder, a home folder of its own, synthetic readings and a
# stand-in for the codex CLI. A sandbox keeps it off the network and away from the
# Keychain and Node.js. Its item is in the menu bar for about a minute.
#   npm run mac:build && scripts/cargo.sh build --example fake-codex
#   macos/test-packaged-app.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
built="$here/build/Model Monitor.app"
fake="${CARGO_TARGET_DIR:-$repo/bridge/target}/debug/examples/fake-codex"
[ -d "$built" ] || { echo "Build the app first: npm run mac:build" >&2; exit 1; }
[ -x "$fake" ] || { echo "Build the stand-in first: scripts/cargo.sh build --example fake-codex" >&2; exit 1; }

work="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/model-monitor-packaged.XXXXXX")" && pwd -P)"
app="$work/Model Monitor.app"
home="$work/home"
data="$work/data"
identifier="io.github.ludengz.ModelMonitor.PackagedTest"
started=()

cleanup() {
  for pid in ${started[@]+"${started[@]}"}; do kill -9 "$pid" 2>/dev/null || true; done
  defaults delete "$identifier" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() { echo "FAILED: $1" >&2; tail -n 20 "$work/app.log" >&2 2>/dev/null || true; exit 1; }
pass() { echo "ok   $1"; }
# until <seconds> <what> <command...>
until_true() {
  local tries=$(( $1 * 10 )) what="$2"
  shift 2
  while ! "$@" >/dev/null 2>&1; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || fail "timed out waiting for $what"
    sleep 0.1
  done
}

cp -R "$built" "$app"
plutil -replace CFBundleIdentifier -string "$identifier" "$app/Contents/Info.plist"
codesign --force --sign - --identifier "$identifier" "$app" 2>/dev/null
codesign --verify --deep --strict "$app" || fail "the signature of the copy"

mkdir -p "$home/.local/bin" "$data"
# Where a terminal would find it and an app started from Finder would not.
cat > "$home/.local/bin/codex" <<SCRIPT
#!/bin/sh
export FAKE_CODEX_RESULT='$work/codex.json' FAKE_CODEX_TRACE='$work/codex-trace'
exec '$fake' "\$@"
SCRIPT
chmod +x "$home/.local/bin/codex"
now="$(date +%s)"
cat > "$work/codex.json" <<JSON
{"rateLimits":{"limitId":"codex","planType":"pro","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":$((now + 9000))},"secondary":{"usedPercent":34,"windowDurationMins":10080,"resetsAt":$((now + 300000))}}}
JSON
# Claude's reading is fresh, so that it is carried on and not asked for; the login holds
# no token, so that a request could not be made either.
echo '{}' > "$work/claude.json"
cat > "$data/usage.json" <<JSON
{"schemaVersion":1,"status":"ok","fetchedAt":"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)","claude":{"status":"ok","fetchedAt":"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)","weekly":{"usedPercent":56,"resetsAt":$((now + 200000))}}}
JSON
cat > "$work/profile.sb" <<'PROFILE'
(version 1)
(allow default)
(deny network-outbound (remote ip))
(allow network-outbound (remote ip "localhost:*"))
(deny process-exec (literal "/usr/bin/security"))
(deny process-exec (regex #"/node$"))
PROFILE

port=""
for candidate in $(seq 18701 18740); do
  nc -z 127.0.0.1 "$candidate" 2>/dev/null || { port="$candidate"; break; }
done
[ -n "$port" ] || fail "no free port"

launch() {
  # The environment of an app started from Finder, apart from the paths of the test.
  env -i HOME="$home" USER="$USER" SHELL=/bin/zsh TMPDIR="$work" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    CLAUDE_CREDENTIALS_PATH="$work/claude.json" \
    /usr/bin/sandbox-exec -f "$work/profile.sb" "$app/Contents/MacOS/ModelMonitor" --verbose "$@" >>"$work/app.log" 2>&1 &
  pid=$!
  started+=("$pid")
}
usage() { curl -fsS -m 2 "http://127.0.0.1:$port/usage.json"; }
# By the end of its path: the system leaves /private off the start of it.
bridge_pid() { pgrep -f "${work##*/}/Model Monitor.app/Contents/Helpers/model-monitor-bridge "; }
codex_pid() { pgrep -f "^$fake app-server"; }
healthy() { usage | grep -q '"codex":{"status":"ok"'; }
gone() { ! bridge_pid && ! nc -z 127.0.0.1 "$port"; }
ended() { ! kill -0 "$pid" 2>/dev/null; }
shown() { grep -q 'Model Monitor: .*limits=3' "$work/app.log"; }
restarted() { local next; next="$(bridge_pid)" && [ "$next" != "$first" ]; }

own=(--bridge-port "$port" --data-dir "$data")
launch "${own[@]}"
until_true 15 "a reading from Codex" healthy
pass "the app starts its bridge, which finds codex outside the PATH of a Finder launch"
usage | grep -q '"usedPercent":56' || fail "Claude's reading was not carried on"
until_true 10 "three limits in the menu bar" shown
pass "the menu bar app reads the bridge's output"
if ps -axo command | grep -F "$work" | grep -v grep | grep -q -E '(^|/)node( |$)'; then fail "Node.js is running"; fi
pass "no Node.js, no Keychain and no network were needed"

first="$(bridge_pid)"
kill -9 "$first"
# The app notices at its next poll, which is every 30 seconds.
until_true 40 "a new bridge" restarted
until_true 15 "a reading from the new bridge" healthy
pass "a bridge that dies is started again"

codex="$(codex_pid)"
kill -9 "$pid"
until_true 5 "the bridge to follow the app" gone
until_true 5 "codex to follow the bridge" sh -c "! kill -0 $codex"
[ ! -e "$data/bridge.lock" ] || fail "the lock was left behind"
pass "an app that is killed takes its bridge and codex along"

launch "${own[@]}" --exit-after 5
until_true 15 "a reading on the same port" healthy
until_true 15 "the app to quit" ended
gone || fail "the bridge outlived an app that quit"
[ ! -e "$data/bridge.lock" ] || fail "the lock was left behind"
pass "an app that quits has stopped its bridge, and the port was reused"

launch --url "http://127.0.0.1:$port" --exit-after 3
until_true 10 "the preview to quit" ended
gone || fail "a preview started a bridge"
pass "a preview starts no bridge"

launch --bridge-port "$port"
until_true 5 "the refusal" ended
pass "half of the test switches is refused"
echo "The packaged app passed."
