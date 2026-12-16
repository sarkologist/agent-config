#!/usr/bin/env bash
# chrome-window.sh: Claude Code PreToolUse hook for Claude in Chrome (mcp__claude-in-chrome__*).
#
# Claude in Chrome reports "not connected" while Chrome runs with no window open (seen many times;
# observed 2026-12-14: windows 0, every call "not connected"; `open -g -a "Google Chrome"` made a
# window, the next call still failed, the one after connected). So before such a call: if Chrome has
# no window, or is not running, open it with `open -g`, wait a few seconds for a window, and tell
# the agent to retry once if this call still says "not connected".
#
# Focus: `open -g` keeps LaunchServices from activating Chrome, but Chrome activates itself when it
# shows the window it creates (tested 2026-12-14). So the hook notes the front app before `open` and,
# if Chrome is in front afterwards, activates that app again through AppKit (NSRunningApplication,
# from JXA): no Apple event, so no Automation permission. It checks once the window is up and
# again a second later. It cannot tell Chrome taking the front from the user clicking Chrome in that
# second; a switch to any other app is left alone. When the window count cannot be read, the checks
# may come before a cold-started Chrome shows its window, and Chrome then keeps the front.
#
# Never blocks or fails the call: always exits 0, prints nothing unless it opened Chrome.
# Window count comes from AppleScript, which needs the Automation permission for Chrome (granted to
# the app Claude Code runs under). If osascript errors or hangs (permission refused, a pending
# prompt) while Chrome runs, the count is unknown and the hook does nothing: Chrome handles the
# reopen event that `open` sends to a running Chrome by raising its windows and taking focus, which
# on every call would cost more than the rare windowless case it fixes.
#
# Assumes Claude in Chrome runs in this Mac's Google Chrome; with the extension in another browser,
# a Google Chrome that is not running would be started on each call. Remove the hook then.
#
# Registration: reference/claude-settings.example.json, matcher "mcp__claude-in-chrome__.*".
# Env (for tests): CHROME_WINDOW_APP (default "Google Chrome"), CHROME_WINDOW_WAIT (seconds to wait
# for a window, default 6), CHROME_WINDOW_ASK (seconds osascript may take, default 2).
# Worst case about 12 s plus `open`, under the 15 s timeout in settings: the focus checks are skipped
# past DEADLINE.

APP=${CHROME_WINDOW_APP:-Google Chrome}
WAIT=${CHROME_WINDOW_WAIT:-6}
ASK=${CHROME_WINDOW_ASK:-2}
DEADLINE=12

input=$(cat)
printf '%s' "$input" | grep -Eq '"tool_name"[[:space:]]*:[[:space:]]*"mcp__claude-in-chrome__' || exit 0
[ "$(uname 2>/dev/null)" = Darwin ] || exit 0

# bounded CMD...: run CMD for at most $LIMIT (default $ASK) seconds; print its output if it
# succeeded in time.
bounded() {
  local out=$TMPDIR_/out pid i=0 limit=${LIMIT:-$ASK}
  : > "$out"
  "$@" > "$out" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    [ $i -ge $((limit * 10)) ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 1; }
    sleep 0.1; i=$((i+1))
  done
  wait "$pid" || return 1
  cat "$out"
}

# windows: print Chrome's window count, or nothing if osascript fails or takes longer than $ASK.
# Only call it while this user's Chrome runs: `tell application` would launch it.
windows() {
  bounded osascript -e "tell application \"$APP\" to count windows" | tr -d '[:space:]' | grep -E '^[0-9]+$'
}

# frontpid: print the pid of the front app, or nothing.
frontpid() {
  local asn
  asn=$(LIMIT=1 bounded lsappinfo front | tr -d '[:space:]')
  [ -n "$asn" ] || return
  LIMIT=1 bounded lsappinfo info -only pid "$asn" | sed -nE 's/.*"?pid"? *= *([0-9]+).*/\1/p' | head -1
}

TMPDIR_=$(mktemp -d "${TMPDIR:-/tmp}/chrome-window.XXXXXX" 2>/dev/null) || exit 0
trap 'rm -rf "$TMPDIR_"' EXIT

running=0
ME=$(id -u)
pgrep -x -U "$ME" "$APP" >/dev/null 2>&1 && running=1
if [ $running = 1 ]; then
  n=$(windows)
  [ -z "$n" ] && exit 0
  [ "$n" -gt 0 ] && exit 0
fi

before=$(frontpid)
open -g -a "$APP" >/dev/null 2>&1 || exit 0

# Wait for a window (or, if the count cannot be read, for Chrome to run), then a moment more.
end=$((SECONDS + WAIT)) seen=0
while [ $SECONDS -lt $end ]; do
  if pgrep -x -U "$ME" "$APP" >/dev/null 2>&1; then
    n=$(windows)
    if [ -z "$n" ] || [ "$n" -gt 0 ]; then seen=1; break; fi
  fi
  sleep 0.25
done

# giveback: if Chrome is in front and was not before `open`, activate the app that was.
giveback() {
  local now
  [ -n "$before" ] && [ $SECONDS -lt $DEADLINE ] || return
  now=$(frontpid)
  [ -n "$now" ] && [ "$now" != "$before" ] || return
  pgrep -x -U "$ME" "$APP" 2>/dev/null | grep -qx "$now" || return
  LIMIT=1 bounded osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($before).activateWithOptions(\$.NSApplicationActivateIgnoringOtherApps)" >/dev/null
}

# Once the window is up, and again after a moment in case Chrome activates late.
giveback
[ $seen = 1 ] && [ $SECONDS -lt $((DEADLINE - 1)) ] && { sleep 1; giveback; }

if [ $running = 1 ]; then what="Chrome was running with no window open"; else what="Chrome was not running"; fi
msg="$what, so a hook opened it in the background (chrome-window.sh). If this Claude in Chrome call says it is not connected, retry it once or twice before telling the user to fix the extension."
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}\n' "$msg"
exit 0
