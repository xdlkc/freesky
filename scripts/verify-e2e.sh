#!/bin/bash
# End-to-end check: builds FreeSky and the fixture app, then observes and operates the fixture.
#
#   scripts/verify-e2e.sh [--no-build] [--as-app] [--allow-permission-denial] [--foreground] [--oracle]
#
# macOS grants Accessibility by hand, so a machine without the grant cannot run the
# live actions. The script then verifies the permission and policy refusals only,
# and fails unless --allow-permission-denial is given.
#
# --as-app opens the installed FreeSky.app through LaunchServices for every command.
# macOS checks privacy grants against the process that launched a program, so a
# freesky started by a terminal inherits that terminal's grants; opened as an app,
# FreeSky is judged by its own. --oracle also reads the fixture window with REA's
# observe-native-ui as an independent second opinion.
#
# FreeSky opens the fixture itself, as it would open any app it is asked to observe. Without the
# grant it refuses to (the app is opened by the process that can read it), so nothing is left
# running; with the grant the live part reads and operates the fixture.
#
# --foreground also runs the synthesized input with the fixture in front, which needs
# the mouse and keyboard for a few seconds; without it those 17 checks are skipped.
#
# Every assertion is reported; a failing one does not stop the run.
set -uo pipefail
cd "$(dirname "$0")/.."

build=1 as_app=0 allow_denial=0 foreground=0 oracle=0
for arg in "$@"; do
  case "$arg" in
    --no-build) build=0 ;;
    --as-app) as_app=1 ;;
    --allow-permission-denial) allow_denial=1 ;;
    --foreground) foreground=1 ;;
    --oracle) oracle=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

freesky="$PWD/build/FreeSky.app/Contents/MacOS/freesky"
fixture="$PWD/build/fixture/FreeSky Fixture.app"
if [ "$build" = 1 ]; then scripts/build.sh > /dev/null || exit 1; fi
[ -x "$freesky" ] || { echo "run scripts/build.sh first" >&2; exit 1; }

installed="/Applications/FreeSky.app"
[ -d "$installed" ] || installed="$HOME/Applications/FreeSky.app"
# A freesky without a grant hands the work to an instance of its own app bundle, so the bundle
# matters. The installed copy is used when it matches the build: it is the one macOS was granted.
if [ -x "$installed/Contents/MacOS/freesky" ] && cmp -s "$freesky" "$installed/Contents/MacOS/freesky"; then
  freesky="$installed/Contents/MacOS/freesky"
fi
if [ "$as_app" = 1 ]; then
  if [ ! -d "$installed" ]; then echo "--as-app needs the installed app; run scripts/install.sh" >&2; exit 1; fi
  if ! cmp -s "$freesky" "$installed/Contents/MacOS/freesky"; then
    echo "note: the installed app differs from build/; --as-app tests the installed one." >&2
    echo "      Run scripts/install.sh to update it, then grant it Accessibility again." >&2
  fi
fi

# Whatever ends this run: the fixture is closed and its registration with LaunchServices removed
# (or Spotlight keeps listing a test app next to the real one), the detached instance this run's
# scratch home started is stopped, and both are deleted. `scratch` is that home once it exists, so
# nothing here ever touches the FreeSky home the user works with.
cleanup() {
  [ -z "$pid" ] || kill "$pid" 2> /dev/null || true
  pkill -f "$fixture/Contents/MacOS/fixture" 2> /dev/null || true
  [ -z "$scratch" ] || "$freesky" stop > /dev/null 2>&1 || true
  [ -z "$lsregister" ] || "$lsregister" -u "$fixture" > /dev/null 2>&1 || true
  # Opening build/FreeSky.app for a detached instance registers it too; unregistered, Spotlight and
  # the privacy settings keep listing the installed FreeSky alone.
  [ -z "$lsregister" ] || "$lsregister" -u "$PWD/build/FreeSky.app" > /dev/null 2>&1 || true
  rm -rf "$fixture"
  [ -z "$scratch" ] || [ "${FREESKY_E2E_KEEP:-}" = 1 ] || rm -rf "$scratch"
}
scratch="" pid="" lsregister=""
trap cleanup EXIT

mkdir -p "$fixture/Contents/MacOS" || exit 1
xcrun swiftc -O -framework AppKit tests/fixture/Fixture.swift -o "$fixture/Contents/MacOS/fixture" || exit 1
cp tests/fixture/Info.plist "$fixture/Contents/Info.plist" || exit 1
codesign --force --sign - "$fixture" 2> /dev/null
# LaunchServices is told about the fixture, as it is told about an installed app, so that FreeSky
# can find and open it by its bundle identifier.
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
"$lsregister" -f "$fixture" > /dev/null 2>&1

# Spelled the way FreeSky spells it (mktemp leaves a double slash in): the detached instance is
# told this path, and the run finds that instance again by it.
scratch="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/freesky-e2e.XXXXXX")" && pwd -P)"
export FREESKY_HOME="$scratch"
export FREESKY_CONFIG="$FREESKY_HOME/config.json"
# The test config admits every caller: this script's own shell, or launchd with --as-app.
echo '{ "callers": { "mode": "open" } }' > "$FREESKY_CONFIG"

# Reads one value out of JSON on stdin: `jget error.code`.
jget() {
  node -e '
    let value = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    for (const key of process.argv[1].split(".")) value = value?.[key];
    // A result without that key reads as an empty string; it is not an error in the check.
    process.stdout.write(value === undefined ? "" : typeof value === "string" ? value : JSON.stringify(value));
  ' "$1"
}
# The number of items in a JSON array on stdin: `jcount warnings`.
jcount() {
  node -e '
    let value = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
    for (const key of process.argv[1].split(".")) value = value?.[key];
    process.stdout.write(String(Array.isArray(value) ? value.length : 0));
  ' "$1"
}

passed=0 failed=0 skipped=0
expect() {
  if [ "$3" = "$2" ]; then passed=$((passed + 1)); echo "ok    $1"
  else failed=$((failed + 1)); echo "FAIL  $1: got '$3', wanted '$2'"; fi
}
# y when the command succeeds, n otherwise.
yesno() { if "$@" > /dev/null 2>&1; then echo y; else echo n; fi; }
# Whether text contains a pattern: `contains <text> <pattern>`, or `<command> | contains <pattern>`.
contains() {
  if [ $# -ge 2 ]; then printf '%s' "$1" | grep -q -- "$2"; else grep -q -- "$1"; fi
}

# Runs FreeSky: `run_freesky [--config <file>] <arguments…>`. A refusal is also printed
# here, as JSON with ok false, so callers read the result rather than the exit status.
run_freesky() {
  local config="$FREESKY_CONFIG"
  if [ "${1:-}" = "--config" ]; then config="$2"; shift 2; fi
  if [ "$as_app" = 0 ]; then FREESKY_CONFIG="$config" "$freesky" "$@"; return; fi
  local out="$FREESKY_HOME/stdout" err="$FREESKY_HOME/stderr"
  rm -f "$out" "$err"
  # `open -W` can return before a command that finishes at once has written its output,
  # or give up waiting altogether, so the output is what counts, not its exit status.
  open -n -g -W --env "FREESKY_HOME=$FREESKY_HOME" --env "FREESKY_CONFIG=$config" \
    --stdout "$out" --stderr "$err" "$installed" --args "$@" 2> /dev/null
  local attempt
  for attempt in $(seq 1 100); do
    if node -e 'try { JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")) } catch { process.exit(1) }' "$out" 2> /dev/null; then break; fi
    sleep 0.1
  done
  [ -s "$err" ] && cat "$err" >&2
  [ -s "$out" ] && cat "$out"
}
# A command that must succeed: its result must carry ok true.
run() {
  local label="$1" output; shift
  output="$(run_freesky "$@" 2> "$FREESKY_HOME/last.err" || true)"
  if [ "$(printf '%s' "$output" | jget ok 2> /dev/null)" = true ]; then passed=$((passed + 1)); echo "ok    $label"
  else failed=$((failed + 1)); echo "FAIL  $label: ${output:-no output}"; cat "$FREESKY_HOME/last.err" >&2; fi
}
# The error code of a refused call, or an empty string when it was not refused.
refusal() {
  local output
  output="$(run_freesky "$@" 2> /dev/null || true)"
  printf '%s' "$output" | jget error.code 2> /dev/null || true
}

mcp_target="$freesky"
[ "$as_app" = 1 ] && mcp_target="$installed"
mcp_smoke() {
  if FREESKY_AS_APP=$as_app node scripts/verify-mcp.mjs "$mcp_target" io.freesky.Fixture; then passed=$((passed + 1)); echo "ok    MCP: initialize, tools/list, tools/call"
  else failed=$((failed + 1)); echo "FAIL  MCP: initialize, tools/list, tools/call"; fi
}
# The detached instance serving this run's scratch home, by pid; empty while there is none.
worker() {
  local candidate
  for candidate in $(pgrep -f 'freesky serve' 2> /dev/null); do
    ps eww -o command= -p "$candidate" 2> /dev/null | tr ' ' '\n' | grep -qx "FREESKY_HOME=$FREESKY_HOME" && { echo "$candidate"; return 0; }
  done
  return 1
}
fixture_running() { pgrep -f "$fixture/Contents/MacOS/fixture" > /dev/null 2>&1; }


# Checks that need no macOS permission.
apps="$(run_freesky apps)"
expect "apps lists running apps only by default" 0 "$(printf '%s' "$apps" | grep -c '"is_running":false')"
all_apps="$(run_freesky apps --all)"
expect "apps --all also lists installed apps" y "$(yesno contains "$all_apps" '"is_running":false')"

closed="$FREESKY_HOME/closed.json"
echo '{ "callers": { "mode": "allowlist", "allow": [] } }' > "$closed"
closed_output="$(run_freesky --config "$closed" apps 2> /dev/null || true)"
expect "an unlisted caller gets callerNotAllowed" callerNotAllowed "$(printf '%s' "$closed_output" | jget error.code)"
printf '%s' "$closed_output" > "$FREESKY_HOME/closed.txt"
expect "the refusal says how to fix it" y "$(yesno grep -qE 'freesky callers allow|callers.mode' "$FREESKY_HOME/closed.txt")"

denied="$FREESKY_HOME/denied.json"
echo '{ "callers": { "mode": "open" }, "apps": { "deny": ["io.freesky.Fixture"] } }' > "$denied"
expect "an app on the deny list gets appNotAllowed" appNotAllowed "$(refusal --config "$denied" state --app io.freesky.Fixture)"
expect "the denied app was not opened" n "$(yesno fixture_running)"
expect "the keychain app is denied by default, before it would open" appNotAllowed "$(refusal state --app com.apple.KeychainAccess)"
expect "an unknown app gets invalidApp" invalidApp "$(refusal state --app io.freesky.NoSuchApp)"
expect "a bad mouse button gets invalidArgument" invalidArgument "$(refusal click --app io.freesky.Fixture --index 1 --button side)"
expect "an unknown key gets invalidArgument" invalidArgument "$(refusal press --app io.freesky.Fixture --key hyper+x)"
expect "an unknown command gets unknownCommand" unknownCommand "$(refusal frobnicate)"
expect "a malformed config gets configurationInvalid" configurationInvalid "$(refusal --config /dev/null apps)"
expect "stop with nothing to stop succeeds" true "$(run_freesky stop | jget ok)"

# Whether this process already holds both grants (so no detached instance handoff is needed).
local_granted=n
if [ "$as_app" = 0 ]; then
  doc="$(run_freesky doctor 2> /dev/null || true)"
  if [ "$(printf '%s' "$doc" | jget permissions.this_process.accessibility 2> /dev/null)" = true ] \
    && [ "$(printf '%s' "$doc" | jget permissions.this_process.screen_recording 2> /dev/null)" = true ]; then
    local_granted=y
  fi
fi

# FreeSky opens the fixture itself. An app that has just been opened takes a moment to answer
# accessibility requests, and finding it once it answers, is part of what is checked here.
state="$(run_freesky state --app io.freesky.Fixture 2> "$FREESKY_HOME/state.err" || true)"
pid="$(printf '%s' "$state" | jget pid 2> /dev/null || true)"
window_id="$(printf '%s' "$state" | jget window.id 2> /dev/null || true)"
echo "fixture pid ${pid:-none} window ${window_id:-none}"

if [ "$(printf '%s' "$state" | jget ok || true)" = false ]; then
  code="$(printf '%s' "$state" | jget error.code)"
  message="$(printf '%s' "$state" | jget error.message)"
  if [ "$code" != permissionsNotGranted ]; then
    echo "FAIL  get_app_state failed: $code $message"; cat "$FREESKY_HOME/state.err" >&2
    echo "$passed passed, $failed failed"; exit 1
  fi
  echo
  echo "Accessibility is not granted to FreeSky, so the live actions were not run."
  echo "  $message"
  expect "the missing grant is asked for FreeSky, whatever started freesky" y "$(yesno contains "$message" 'turn FreeSky on')"
  expect "an app is not opened by a freesky that cannot read it" n "$(yesno fixture_running)"
  [ "$as_app" = 1 ] || expect "the work reached a detached instance" y "$(yesno worker)"
  mcp_smoke
  expect "stop ends the detached instance" true "$(run_freesky stop | jget ok)"
  expect "the detached instance is gone" n "$(yesno worker)"
  # What the live part below would have run: its checks plus the foreground group when asked for.
  skipped=$((36 - as_app + 17 * foreground))
  echo "$passed passed, $failed failed, $skipped skipped (permission denied)"
  [ "$failed" = 0 ] || exit 1
  [ "$allow_denial" = 1 ] || exit 1
  exit 0
fi
if [ -z "$window_id" ]; then
  # Measured 2026-12-05: opened while a full-screen app of another desktop (a Space) is shown, the
  # fixture's windows land on a desktop that is not shown, and an app whose windows are all there
  # exposes none through accessibility. Nothing can be observed or operated then, so the rest is
  # skipped and said, not failed; the fixture is closed as always.
  echo
  echo "note  the fixture shows no window that can be read; the live checks were skipped."
  echo "note  $(printf '%s' "$state" | jget warnings.0.message)"
  if [ "$as_app" = 0 ] && [ "$local_granted" = n ]; then
    expect "the work reached a detached instance" y "$(yesno worker)"
  fi
  expect "stop ends the detached instance" true "$(run_freesky stop | jget ok)"
  expect "the detached instance is gone" n "$(yesno worker)"
  # 52 checks without the foreground group; 16 of them ran above.
  skipped=$((36 + 17 * foreground))
  echo "$passed passed, $failed failed, $skipped skipped (no window to observe)"
  [ "$failed" = 0 ] || exit 1
  exit 0
fi
expect "get_app_state opens an app that is not running" true "$(printf '%s' "$state" | jget launched)"
# Opened from an ungranted terminal, freesky hands the work on to a detached instance; opened as
# FreeSky's own app, or from a host that already holds both grants, it executes directly in-process.
if [ "$as_app" = 0 ]; then
  if [ "$local_granted" = y ]; then
    echo "note  this process already holds Accessibility and Screen Recording grants, so no detached instance handoff was needed"
  else
    expect "the work reached a detached instance" y "$(yesno worker)"
  fi
fi
apps="$(run_freesky apps)"
expect "apps lists the running fixture" y "$(yesno contains "$apps" '"io.freesky.Fixture"')"
text="$(printf '%s' "$state" | jget text)"
printf '%s\n' "$text" > "$FREESKY_HOME/tree.txt"
index_of() { grep -m1 -E "^[[:space:]]*[0-9]+ $1" "$FREESKY_HOME/tree.txt" | sed -E 's/^[[:space:]]*([0-9]+).*/\1/'; }
button="$(index_of 'button Increment')"
expect "get_app_state renders the Increment button" y "$([ -n "$button" ] && echo y || echo n)"
# States such as "(focused)" may sit between the role and the rest of the line.
field="$(index_of 'textfield( \([^)]*\))? Id: entry')"
expect "get_app_state renders the text field with its identifier" y "$([ -n "$field" ] && echo y || echo n)"
expect "the tree has several elements" y "$([ "$(printf '%s' "$state" | jget element_count)" -gt 3 ] && echo y || echo n)"
expect "get_app_state attaches a screenshot" y "$(yesno contains "$state" '"screenshot"')"
expect "get_app_state has no warnings" 0 "$(printf '%s' "$state" | jcount warnings)"
# A subtree that was not read is marked with a lone ellipsis at the end of its line. The fixture is
# small, so there must be none: neither a claim that an element has children it does not show, nor
# one that it has none when it was not told. (A long value may end in "…" too; that is not this.)
expect "nothing is cut off the fixture's tree" 0 "$(grep -cE ' …$' "$FREESKY_HOME/tree.txt")"

# Accessibility actions act on an app that stays in the background.
click="$(run_freesky click --app io.freesky.Fixture --index "$button")"
expect "click presses the button through accessibility" ax_press "$(printf '%s' "$click" | jget method)"
run "set_value is delivered" set-value --app io.freesky.Fixture --index "$field" --value "set directly"

state2="$(run_freesky state --app io.freesky.Fixture --no-screenshot)"
expect "a running app is not opened again" false "$(printf '%s' "$state2" | jget launched)"
text2="$(printf '%s' "$state2" | jget text)"
expect "the counter advanced after the click" y "$(yesno contains "$text2" 'count 1')"
expect "the text field shows the value set directly" y "$(yesno contains "$text2" 'Value: set directly')"
expect "an unknown index gets staleElementIndex" staleElementIndex "$(refusal click --app io.freesky.Fixture --index 999999)"

# Synthesized input reaches an app that stays in the background. The fixture is an AppKit app, so
# what is checked is what AppKit does with events posted to it: an effect in the next observation.
# When the fixture is the active app these still run, but they do not exercise the background.
second="$(index_of 'textfield( \([^)]*\))? Id: entry2')"
checkbox="$(index_of 'checkbox')"
area="$(index_of 'textarea')"
expect "get_app_state renders the second text field" y "$([ -n "$second" ] && echo y || echo n)"
value_of() { run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/now.txt"; cat "$FREESKY_HOME/now.txt"; }
# Where the pointer goes for an element, in the screenshot's coordinates, from the observation on
# disk (refreshed by the state call just before): its centre. For the scroll bar's knob also the
# bottom of the knob's travel, as `x y` of the start and of the end.
point_of() {
  node -e '
    const snap = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
    const w = snap.windowFrame, p = snap.screenshot ? snap.screenshot.pointsPerPixel : 1;
    const centre = (e) => [Math.round((e.frame.x + e.frame.width / 2 - w.x) / p), Math.round((e.frame.y + e.frame.height / 2 - w.y) / p)];
    if (process.argv[2] === "knob") {
      const knob = snap.elements.find((x) => x.role === "valueindicator"), track = snap.elements.find((x) => x.role === "scrollbar");
      const [x, y] = centre(knob), end = Math.round((track.frame.y + track.frame.height / 2 - w.y) / p);
      process.stdout.write(JSON.stringify({ x, y, toY: end }));
    } else {
      const [role, name] = process.argv.slice(2);
      const e = snap.elements.find((x) => x.role === role && (!name || x.identifier === name || x.title === name));
      process.stdout.write(JSON.stringify({ x: centre(e)[0], y: centre(e)[1] }));
    }
  ' "$FREESKY_HOME/cache/snapshot-io.freesky.Fixture.json" "$@"
}
if [ "$(run_freesky apps | contains '"io.freesky.Fixture"'; echo $?)" = 0 ] && [ "$(run_freesky state --app io.freesky.Fixture --no-screenshot | jget app_active)" = true ]; then
  echo "note  the fixture is the active app, so the deliveries below were not exercised in the background"
fi
run "background type_text is delivered" type --app io.freesky.Fixture --index "$field" --text " typed"
expect "background typing reaches the text field" y "$(yesno contains "$(value_of)" 'Value: set directly typed')"
run "a background shortcut is delivered" press --app io.freesky.Fixture --index "$field" --key super+a
run "background typing after the shortcut is delivered" type --app io.freesky.Fixture --index "$field" --text "replaced"
value_of > /dev/null
expect "the background shortcut selected the text, which typing then replaced" y "$(yesno grep -qE 'Id: entry Value: replaced( |$)' "$FREESKY_HOME/now.txt")"
run "a background paste is delivered" paste --app io.freesky.Fixture --index "$field" --text " + pasted"
value_of > /dev/null
expect "the background paste put its text in the field" y "$(yesno grep -qF 'Id: entry Value: replaced + pasted ' "$FREESKY_HOME/now.txt")"
run "a background press_key is delivered" press --app io.freesky.Fixture --index "$field" --key Tab
run "typing with no element named is delivered" type --app io.freesky.Fixture --text "after tab"
value_of > /dev/null
expect "a background Tab moved the keyboard focus to the next control, which then took the typing" y "$(yesno grep -qF 'textfield (focused) Id: entry2 Value: after tab' "$FREESKY_HOME/now.txt")"
value_of > /dev/null
run_freesky click --app io.freesky.Fixture --x "$(point_of textfield entry | jget x)" --y "$(point_of textfield entry | jget y)" > "$FREESKY_HOME/last.json"
# FreeSky opened the fixture behind whatever was in front. Where another app's window is drawn over the
# point, a pointer event there is refused (Codex's rule: it would not reach what the app shows), so what
# the app does with such events cannot be exercised here; it is below, with the fixture in front.
covered=0
if [ "$(jget error.code < "$FREESKY_HOME/last.json" 2> /dev/null)" = pointCovered ]; then
  covered=1
  expect "a pointer event at a point another app's window is drawn over is refused, and says by whom" y "$(yesno grep -q '"covering_app"' "$FREESKY_HOME/last.json")"
  echo "note  $(jget error.message < "$FREESKY_HOME/last.json")"
  echo "note  so 9 checks of pointer events sent to the fixture in the background are skipped."
  skipped=$((skipped + 9))
else
  expect "a background click by coordinates is delivered" true "$(jget ok < "$FREESKY_HOME/last.json")"
fi
run "typing after the coordinate click is delivered" type --app io.freesky.Fixture --text "X"
value_of > /dev/null
if [ "$covered" = 0 ]; then
  # The click set the caret where it landed, so where the X went is not fixed; which field took it is.
  expect "the coordinate click put the keyboard focus on the first field" y "$(yesno grep -qE 'textfield \(focused\) Id: entry Value: .*X' "$FREESKY_HOME/now.txt")"
  run_freesky click --app io.freesky.Fixture --x "$(point_of checkbox | jget x)" --y "$(point_of checkbox | jget y)" > "$FREESKY_HOME/last.json"
  expect "a background click toggles the checkbox" y "$(yesno contains "$(value_of)" 'checkbox (checked)')"
  run "a background scroll is delivered" scroll --app io.freesky.Fixture --index "$area" --direction down --lines 5
  expect "the background scroll scrolled the log" y "$(yesno contains "$(value_of)" 'Value: scroll 50')"
  scrolled_before="$(grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
  run "a background drag is delivered" drag --app io.freesky.Fixture --x "$(point_of knob | jget x)" --y "$(point_of knob | jget y)" \
    --to-x "$(point_of knob | jget x)" --to-y "$(point_of knob | jget toY)"
  scrolled_after="$(value_of > /dev/null; grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
  expect "the background drag moved the scroll bar's knob" y "$([ "${scrolled_after:-0}" -gt "${scrolled_before:-0}" ] && echo y || echo n)"
  # Once the log is scrolled, its own centre is above the scroll view, among the text fields: a scroll
  # by element index must still be aimed at the part of the log that shows.
  run "a background scroll reaches a log that is already scrolled" scroll --app io.freesky.Fixture --index "$area" --direction down --lines 5
  scrolled_more="$(value_of > /dev/null; grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
  expect "the background scroll scrolled the scrolled log further (${scrolled_after:-?} to ${scrolled_more:-?})" y "$([ "${scrolled_more:-0}" -gt "${scrolled_after:-0}" ] && echo y || echo n)"
fi
run_freesky set-value --app io.freesky.Fixture --index "$field" --value "" > /dev/null
value_of > /dev/null

if [ "$foreground" = 0 ]; then
  skipped=$((skipped + 17))
else
  # --foreground brings the fixture to the front and takes over the mouse and keyboard for a few
  # seconds. It starts only once nobody has touched them for a moment, and stops as soon as someone
  # does: what was typed meanwhile would land in the fixture instead.
  idle() { ioreg -c IOHIDSystem 2> /dev/null | awk '/HIDIdleTime/ {print int($NF / 1000000000); exit}'; }
  # Idle time alone does not say that nobody is there (measured 2026-12-05: somebody watching a video
  # leaves the keyboard and pointer alone for minutes with the screen unlocked). A player keeps the
  # display from sleeping while it plays, which is asked before anything is brought to the front.
  playing() { pmset -g assertions 2> /dev/null | grep 'PreventUserIdleDisplaySleep named' | grep -v powerd > /dev/null 2>&1; }
  quiet() {
    local waited=0
    playing && return 1
    while [ "$(idle)" -lt 2 ]; do
      [ "$waited" -lt 60 ] || return 1
      sleep 2
      waited=$((waited + 2))
    done
  }
  before_group=$((passed + failed))
  foreground_group() {
    quiet || { echo "note  the keyboard or pointer was in use, so the foreground checks were skipped"; return 1; }
    fx="$(point_of button Increment | jget x)"; fy="$(point_of button Increment | jget y)"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "a foreground click by screenshot coordinates is delivered" click --app io.freesky.Fixture --x "$fx" --y "$fy" --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-click.txt"
    expect "the foreground coordinate click advanced the counter" y "$(yesno contains "$(cat "$FREESKY_HOME/after-click.txt")" 'count 2')"
    # The fixture is in front now. A click and a drag sent by coordinates the background way, to the
    # process rather than through the screen, are let through by Codex's rule (the window is the one a
    # click at the point reaches) and reach the app that is in front. The log is scrolled back to its
    # top first, so that the knob has somewhere to go.
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    checked="$(yesno contains "$(value_of)" 'checkbox (checked)')"
    run_freesky click --app io.freesky.Fixture --x "$(point_of checkbox | jget x)" --y "$(point_of checkbox | jget y)" > "$FREESKY_HOME/last.json"
    flipped="$(yesno contains "$(value_of)" 'checkbox (checked)')"
    expect "a click by coordinates the background way reaches the app in front" y "$([ "$checked" != "$flipped" ] && echo y || echo n)"
    [ "$checked" != "$flipped" ] || echo "note  that click answered: $(cut -c1-600 < "$FREESKY_HOME/last.json")"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run_freesky scroll --app io.freesky.Fixture --x "$(point_of knob | jget x)" --y "$(point_of knob | jget y)" --direction up --lines 50 > /dev/null
    scrolled_front="$(value_of > /dev/null; grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
    run "a drag by coordinates the background way reaches the app in front" drag --app io.freesky.Fixture --x "$(point_of knob | jget x)" --y "$(point_of knob | jget y)" \
      --to-x "$(point_of knob | jget x)" --to-y "$(point_of knob | jget toY)"
    scrolled_front_after="$(value_of > /dev/null; grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
    expect "the drag moved the scroll bar's knob of the app in front (${scrolled_front:-?} to ${scrolled_front_after:-?})" y "$([ "${scrolled_front_after:-0}" -gt "${scrolled_front:-0}" ] && echo y || echo n)"
    before="$(grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/now.txt" | grep -oE '[0-9]+')"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "a foreground scroll is delivered" scroll --app io.freesky.Fixture --index "$area" --direction down --lines 5 --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-scroll.txt"
    after="$(grep -oE 'Value: scroll [0-9]+' "$FREESKY_HOME/after-scroll.txt" | grep -oE '[0-9]+')"
    expect "the foreground scroll scrolled the log further (${before:-?} to ${after:-?})" y "$([ "${after:-0}" -gt "${before:-0}" ] && echo y || echo n)"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "foreground type_text is delivered" type --app io.freesky.Fixture --index "$field" --text "hello freesky" --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-type.txt"
    expect "foreground typing reaches the text field" y "$(yesno contains "$(cat "$FREESKY_HOME/after-type.txt")" 'Value: hello freesky')"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "foreground press_key is delivered" press --app io.freesky.Fixture --index "$field" --key Tab --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-tab.txt"
    # Where Tab goes next is the app's own order (in the fixture: the second text field); what counts is
    # that it leaves the field it was on.
    expect "a foreground Tab moves keyboard focus off the text field" n "$(yesno grep -qE 'textfield \([^)]*focused[^)]*\) Id: entry ' "$FREESKY_HOME/after-tab.txt")"
    other_focused="$(grep -E '\([^)]*focused' "$FREESKY_HOME/after-tab.txt" | grep -cve 'Id: entry ' || true)"
    expect "keyboard focus is on another control" y "$([ "${other_focused:-0}" -ge 1 ] && echo y || echo n)"
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "a paste in the foreground is delivered" paste --app io.freesky.Fixture --index "$field" --text "pasted text" --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-paste.txt"
    expect "the pasted text is in the text field" y "$(yesno grep -q 'Value: .*pasted text' "$FREESKY_HOME/after-paste.txt")"
    # A shortcut carries Command. The text typed next must be plain text: with Command still held, every
    # letter of it would go out as a shortcut of the app and nothing would reach the field.
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run_freesky set-value --app io.freesky.Fixture --index "$field" --value "" > /dev/null
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "a shortcut in the foreground is delivered" press --app io.freesky.Fixture --index "$field" --key super+a --foreground
    quiet || { echo "note  the keyboard or pointer was in use, or something is playing, so the remaining foreground checks were skipped"; return 1; }
    run "typing after a shortcut is delivered" type --app io.freesky.Fixture --index "$field" --text "plain text" --foreground
    run_freesky state --app io.freesky.Fixture --no-screenshot | jget text > "$FREESKY_HOME/after-shortcut.txt"
    expect "typing after a shortcut is plain text" y "$(yesno grep -q 'Value: plain text' "$FREESKY_HOME/after-shortcut.txt")"
  }
  foreground_group
  skipped=$((skipped + 17 - (passed + failed - before_group)))
fi

mcp_smoke

if [ "$oracle" = 1 ]; then
  (cd /tmp && "${REA:-rea}" observe-native-ui "$fixture" --pid "$pid" --window-id "$window_id" --format json > "$FREESKY_HOME/oracle.json" 2> /dev/null || true)
  expect "REA observe-native-ui also sees the Increment button" y "$(yesno grep -q Increment "$FREESKY_HOME/oracle.json")"
fi

expect "stop ends the detached instance" true "$(run_freesky stop | jget ok)"
expect "the detached instance is gone" n "$(yesno worker)"

echo "$passed passed, $failed failed, $skipped skipped$([ "$skipped" -gt 0 ] && echo ' (foreground input not requested or cut short, or the fixture covered)')$([ "${FREESKY_E2E_KEEP:-}" = 1 ] && echo "; kept: $scratch")"
[ "$failed" = 0 ]
