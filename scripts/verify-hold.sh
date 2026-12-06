#!/bin/bash
# Live check of FreeSky's focus-steal preventer against the window server itself.
#
#   scripts/verify-hold.sh [--no-build] [--installed] [--check]
#
# An app takes the keyboard from the app in front, the way input methods, panels and agents do (a
# call to the window server, not an activation). It is done twice, before and after FreeSky comes to
# work in that app, and what the app in front is given is compared:
#   - before: it is told that it lost the keyboard, and keys typed meanwhile reach the app that took it;
#   - after: that notice is held back (Codex's SystemFocusStealPreventer), the app in front goes on as
#     if it had the keyboard, and keys typed meanwhile, which the window server sends to the app that
#     took it, are handed to the app in front instead.
# What each app is given is read from its own trace (the fixture's FIXTURE_TRACE).
#
# This takes the mouse and keyboard for about half a minute: a fixture is brought to the front and a
# second FreeSky instance types a few characters the way the keyboard does. It starts only once nobody
# has touched them for 90 s and nothing is playing (a player keeps the display on while somebody may be
# watching: measured 2026-12-05, that is not told by idle time alone), and stops as soon as someone
# touches them. --check says whether it would start now, and why not.
#
# Whatever ends this run, the fixtures are closed, their registrations with LaunchServices are removed,
# and the two detached instances this run's scratch home started are stopped. Nothing here touches the
# FreeSky home the user works with. When a check failed, the folder of this run stays, with both apps'
# traces: its place is said in the last line.
set -uo pipefail
cd "$(dirname "$0")/.."

build=1 check=0 use_installed=0
for arg in "$@"; do
  case "$arg" in
    --no-build) build=0 ;;
    --installed) use_installed=1; build=0 ;;
    --check) check=1 ;;
    *) echo "unknown option $arg" >&2; exit 2 ;;
  esac
done

installed="/Applications/FreeSky.app"
[ -d "$installed" ] || installed="$HOME/Applications/FreeSky.app"
freesky="$PWD/build/FreeSky.app/Contents/MacOS/freesky"
if [ "$use_installed" = 1 ]; then
  freesky="$installed/Contents/MacOS/freesky"
  [ -x "$freesky" ] || { echo "--installed needs the installed app; run scripts/install.sh" >&2; exit 1; }
else
  if [ "$build" = 1 ]; then scripts/build.sh > /dev/null || exit 1; fi
  [ -x "$freesky" ] || { echo "run scripts/build.sh first" >&2; exit 1; }
  if [ -x "$installed/Contents/MacOS/freesky" ] && cmp -s "$freesky" "$installed/Contents/MacOS/freesky"; then
    freesky="$installed/Contents/MacOS/freesky"
  fi
fi

idle() { ioreg -c IOHIDSystem 2> /dev/null | awk '/HIDIdleTime/ {print int($NF / 1000000000); exit}'; }
# Whether a process other than the power manager keeps the display from sleeping: a player does while
# it plays.
playing() { pmset -g assertions 2> /dev/null | grep 'PreventUserIdleDisplaySleep named' | grep -v powerd > /dev/null 2>&1; }
# Why the live part would not start now; nothing when it would.
why_not() {
  local since
  since="$(idle)"
  if [ -z "$since" ]; then echo "the system does not say how long ago the keyboard or pointer was used"
  elif [ "$since" -lt 90 ]; then echo "the keyboard or pointer was used ${since} s ago; it starts once they were left alone for 90 s"
  elif playing; then echo "something keeps the display on while it plays, so somebody may be watching"
  fi
}
if [ "$check" = 1 ]; then
  reason="$(why_not)"
  if [ -z "$reason" ]; then echo "would start now"; else echo "would not start: $reason"; fi
  exit 0
fi

scratch="" victim="" thief="" vpid="" tpid="" holder_pid="" lsregister="" home_a="" home_b="" last_post=0
# Runs FreeSky on one scratch home: `fs <home> <arguments…>`. A refusal is printed as JSON with ok false.
fs() { local home="$1"; shift; FREESKY_HOME="$home" FREESKY_CONFIG="$home/config.json" "$freesky" "$@"; }
cleanup() {
  for p in $holder_pid $tpid $vpid; do kill "$p" 2> /dev/null || true; done
  [ -z "$home_a" ] || fs "$home_a" stop > /dev/null 2>&1 || true
  [ -z "$home_b" ] || fs "$home_b" stop > /dev/null 2>&1 || true
  for app in "$victim" "$thief"; do [ -z "$app" ] || [ -z "$lsregister" ] || "$lsregister" -u "$app" > /dev/null 2>&1 || true; done
  # Opening build/FreeSky.app for a detached instance registers it too; unregistered, Spotlight and the
  # privacy settings keep listing the installed FreeSky alone.
  [ -z "$lsregister" ] || "$lsregister" -u "$PWD/build/FreeSky.app" > /dev/null 2>&1 || true
  [ -z "$scratch" ] || [ "${failed:-0}" != 0 ] || rm -rf "$scratch"
}
trap cleanup EXIT

# Starts once nobody has touched the keyboard or pointer for 90 s and nothing is playing; gives up
# after ten minutes.
waited=0
until [ -z "$(why_not)" ]; do
  if [ "$waited" -ge 600 ]; then echo "not started: $(why_not)"; exit 1; fi
  sleep 5; waited=$((waited + 5))
done
last_post="$(date +%s)"
# Whether nobody touched the keyboard or pointer since this run's own last typing. Once that is so,
# the remaining checks are skipped rather than run under somebody's hands.
alone() { local since; since="$(idle)"; [ -n "$since" ] && [ "$since" -ge $(( $(date +%s) - last_post - 2 )) ]; }
guarded() { alone || { echo "note  the keyboard or pointer was used, so the remaining checks were skipped"; return 1; }; }

scratch="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/freesky-hold.XXXXXX")" && pwd -P)"
home_a="$scratch/a"; home_b="$scratch/b"
mkdir -p "$home_a" "$home_b"
# The test config admits every caller: this script's own shell.
echo '{ "callers": { "mode": "open" } }' > "$home_a/config.json"
cp "$home_a/config.json" "$home_b/config.json"

# Two copies of the fixture: the one in front and the one that takes its keyboard, told apart by their
# bundle identifiers.
victim="$scratch/FreeSky Fixture.app"
thief="$scratch/FreeSky Thief.app"
for app in "$victim" "$thief"; do mkdir -p "$app/Contents/MacOS" || exit 1; done
xcrun swiftc -O -framework AppKit tests/fixture/Fixture.swift -o "$victim/Contents/MacOS/fixture" || exit 1
cp "$victim/Contents/MacOS/fixture" "$thief/Contents/MacOS/fixture" || exit 1
cp tests/fixture/Info.plist "$victim/Contents/Info.plist" || exit 1
sed -e 's#<string>io.freesky.Fixture</string>#<string>io.freesky.Fixture.Thief</string>#' \
    -e 's#<string>FreeSky Fixture</string>#<string>FreeSky Thief</string>#' tests/fixture/Info.plist > "$thief/Contents/Info.plist" || exit 1
for app in "$victim" "$thief"; do codesign --force --sign - "$app" 2> /dev/null; done
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$lsregister" -f "$victim" > /dev/null 2>&1
"$lsregister" -f "$thief" > /dev/null 2>&1

# The accessibility text of an app: `tree <bundle identifier>`.
tree() {
  fs "$home_a" state --app "$1" --no-screenshot 2> /dev/null \
    | node -e 'let s = ""; process.stdin.on("data", (d) => s += d).on("end", () => { try { process.stdout.write(JSON.parse(s).text || "") } catch {} })'
}
# The index of the first line of a tree that starts with a pattern: `index_of <tree> <pattern>`.
index_of() { grep -m1 -E "^[[:space:]]*[0-9]+ $2" <<< "$(printf '%s\n' "$1")" | sed -E 's/^[[:space:]]*([0-9]+).*/\1/'; }
# What an app's trace says from its Nth line on, one line per event with what tells them apart.
trace() {
  node -e '
    const fs = require("node:fs");
    let lines = [];
    try { lines = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean); } catch {}
    for (const line of lines.slice(Number(process.argv[2]))) {
      let e; try { e = JSON.parse(line); } catch { continue; }
      const parts = [e.event];
      for (const key of ["type", "subtype", "about", "chars", "value", "status"]) if (e[key] !== undefined) parts.push(key + "=" + e[key]);
      if (e.t !== undefined) parts.push("at " + Number(e.t).toFixed(3));
      console.log(parts.join(" "));
    }
  ' "$1" "$2"
}
lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# Keys typed the way the keyboard does, by the other FreeSky instance: their source is that instance,
# so the one that works in the app that took the keyboard does not leave them alone as its own.
typed() {
  last_post="$(date +%s)"
  fs "$home_b" type --app io.freesky.Fixture --text "$1" --foreground > /dev/null 2>&1
}
# Presses a button of the app that takes the keyboard through accessibility.
press() { fs "$home_a" click --app io.freesky.Fixture.Thief --index "$1" > /dev/null 2>&1; }

passed=0 failed=0
expect() {
  if [ "$3" = "$2" ]; then passed=$((passed + 1)); echo "ok    $1"
  else failed=$((failed + 1)); echo "FAIL  $1: got '$3', wanted '$2'"; fi
}

echo "note  taking the keyboard and pointer for about half a minute"
open -n --env "FIXTURE_TRACE=$scratch/victim.jsonl" "$victim"
open -n -g --env "FIXTURE_TRACE=$scratch/thief.jsonl" "$thief"
vpid="$(pgrep -f "$victim/Contents/MacOS/fixture" | head -1)"
tpid="$(pgrep -f "$thief/Contents/MacOS/fixture" | head -1)"
[ -n "$vpid" ] && [ -n "$tpid" ] || { echo "the fixtures did not start (front ${vpid:-none}, other ${tpid:-none})"; exit 1; }

# An app that has just been opened takes a moment to answer.
vtree=""; ttree=""
for attempt in $(seq 1 40); do
  vtree="$(tree io.freesky.Fixture)"; ttree="$(tree io.freesky.Fixture.Thief)"
  if [ -n "$(index_of "$vtree" 'textfield( \([^)]*\))? Id: entry')" ] && [ -n "$(index_of "$ttree" 'button Steal keyboard')" ]; then break; fi
  sleep 0.25
done
ventry="$(index_of "$vtree" 'textfield( \([^)]*\))? Id: entry')"
tsteal="$(index_of "$ttree" 'button Steal keyboard')"
trelease="$(index_of "$ttree" 'button Release keyboard')"
tentry="$(index_of "$ttree" 'textfield( \([^)]*\))? Id: entry')"
expect "both fixtures answer accessibility" y "$([ -n "$ventry" ] && [ -n "$tsteal" ] && [ -n "$trelease" ] && [ -n "$tentry" ] && echo y || echo n)"

# The app in front, with a word in its field.
fs "$home_b" state --app io.freesky.Fixture --no-screenshot > /dev/null 2>&1
guarded || exit 1
typed "front"
sleep 0.5
expect "the app in front is in front and took a word typed the way the keyboard does" "value=front" "$(trace "$scratch/victim.jsonl" 0 | grep 'textChanged' | tail -1 | grep -o 'value=[a-z0-9]*')"
before="$(lines "$scratch/victim.jsonl")"; tbefore="$(lines "$scratch/thief.jsonl")"

# Before FreeSky works in the other app.
guarded || exit 1
press "$tsteal"
sleep 0.8
expect "the window server let the app take the keyboard" "status=0" "$(trace "$scratch/thief.jsonl" "$tbefore" | grep 'stealKeyboard' | tail -1 | grep -o 'status=-\?[0-9]*')"
expect "the app in front is told that it lost the keyboard" y "$([ "$(trace "$scratch/victim.jsonl" "$before" | grep -c 'monitor type=21 subtype=16384')" -ge 1 ] && echo y || echo n)"
vline="$(lines "$scratch/victim.jsonl")"; tline="$(lines "$scratch/thief.jsonl")"
guarded || exit 1
typed "c1"
sleep 0.5
expect "and keys typed meanwhile reach the app that took the keyboard" "chars=c" "$(trace "$scratch/thief.jsonl" "$tline" | grep 'monitor type=10' | head -1 | grep -o 'chars=.\?' | head -1)"
expect "not the app in front" 0 "$(trace "$scratch/victim.jsonl" "$vline" | grep -c 'textChanged value=frontc')"
guarded || exit 1
press "$trelease"
sleep 0.8
expect "the window server let it give the keyboard back" "status=0" "$(trace "$scratch/thief.jsonl" "$tline" | grep 'releaseKeyboard' | tail -1 | grep -o 'status=-\?[0-9]*')"
# Fixture.swift logs field 64 as signed Int16, so 0x8000 (key-focus returned) appears as subtype=-32768.
told=n; waited=0
while [ "$(trace "$scratch/victim.jsonl" "$vline" | grep -c 'monitor type=21 subtype=-32768')" -eq 0 ] && [ "$waited" -lt 22 ]; do sleep 0.1; waited=$((waited + 1)); done
[ "$(trace "$scratch/victim.jsonl" "$vline" | grep -c 'monitor type=21 subtype=-32768')" -eq 0 ] || told=y
expect "the app in front is told that the keyboard came back" y "$told"
vline="$(lines "$scratch/victim.jsonl")"
guarded || exit 1
typed "v"
sleep 0.5
expect "and takes typing again" "value=frontv" "$(trace "$scratch/victim.jsonl" "$vline" | grep 'textChanged' | tail -1 | grep -o 'value=[a-z0-9]*')"

# FreeSky comes to work in the other app: a key action registers it with FocusStealPreventer.
# Keep a persistent MCP session open on home_a so the focus-steal preventer tap stays alive even
# when this shell already holds macOS grants (where a one-shot CLI process would exit immediately).
FREESKY_HOME="$home_a" FREESKY_CONFIG="$home_a/config.json" node -e '
  const { spawn } = require("node:child_process");
  const { writeFileSync } = require("node:fs");
  const [freesky, index, out] = process.argv.slice(1);
  const child = spawn(freesky, ["mcp"], { stdio: ["pipe", "pipe", "ignore"] });
  let buf = "";
  const finish = (obj) => writeFileSync(out, JSON.stringify(obj));
  child.stdout.setEncoding("utf8");
  child.stdout.on("data", (chunk) => {
    buf += chunk;
    let end;
    while ((end = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, end);
      buf = buf.slice(end + 1);
      if (!line.trim()) continue;
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.id === 1) {
        child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
        child.stdin.write(JSON.stringify({
          jsonrpc: "2.0", id: 2, method: "tools/call",
          params: { name: "type_text", arguments: { app: "io.freesky.Fixture.Thief", element_index: Number(index), text: "reg" } }
        }) + "\n");
      } else if (msg.id === 2) {
        const text = msg.result?.content?.[0]?.text;
        let payload = { ok: false, raw: msg };
        if (!msg.result?.isError && typeof text === "string") {
          try { payload = JSON.parse(text); } catch {}
        }
        finish(payload);
      }
    }
  });
  child.on("exit", () => process.exit(0));
  process.on("SIGTERM", () => { child.stdin.end(); child.kill(); process.exit(0); });
  child.stdin.write(JSON.stringify({
    jsonrpc: "2.0", id: 1, method: "initialize",
    params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "verify-hold", version: "0" } }
  }) + "\n");
' "$freesky" "$tentry" "$scratch/register.json" &
holder_pid=$!
waited=0
while [ ! -s "$scratch/register.json" ] && [ "$waited" -lt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
expect "a key action in the app that takes the keyboard succeeded" true "$(node -e 'try { process.stdout.write(String(JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).ok)) } catch { process.stdout.write("false") }' "$scratch/register.json")"
before="$(lines "$scratch/victim.jsonl")"; tbefore="$(lines "$scratch/thief.jsonl")"

# After.
guarded || exit 1
press "$tsteal"
sleep 0.8
expect "the app took the keyboard again" "status=0" "$(trace "$scratch/thief.jsonl" "$tbefore" | grep 'stealKeyboard' | tail -1 | grep -o 'status=-\?[0-9]*')"
expect "the app in front is not told that it lost the keyboard" 0 "$(trace "$scratch/victim.jsonl" "$before" | grep -c 'monitor type=21 subtype=16384')"
expect "and its window stays key" 0 "$(trace "$scratch/victim.jsonl" "$before" | grep -c 'windowDidResignKey')"
vline="$(lines "$scratch/victim.jsonl")"; tline="$(lines "$scratch/thief.jsonl")"
guarded || exit 1
typed "h1"
sleep 0.5
expect "keys typed meanwhile are given to the app in front" "value=frontvh1" "$(trace "$scratch/victim.jsonl" "$vline" | grep 'textChanged' | tail -1 | grep -o 'value=[a-z0-9]*')"
expect "and not to the app that took the keyboard" 0 "$(trace "$scratch/thief.jsonl" "$tline" | grep -c 'monitor type=10')"
guarded || exit 1
press "$trelease"
sleep 0.8
expect "the keyboard given back, the app in front is not told the first time" 0 "$(trace "$scratch/victim.jsonl" "$before" | grep -c 'monitor type=21 subtype=-32768')"
vline="$(lines "$scratch/victim.jsonl")"
guarded || exit 1
typed "w"
sleep 0.5
expect "and goes on taking typing" "value=frontvh1w" "$(trace "$scratch/victim.jsonl" "$vline" | grep 'textChanged' | tail -1 | grep -o 'value=[a-z0-9]*')"

echo "$passed passed, $failed failed$([ "$failed" != 0 ] && [ -f "$scratch/victim.jsonl" ] && echo " (kept, with both traces: $scratch)")"
[ "$failed" = 0 ]
