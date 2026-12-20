#!/usr/bin/env bash
# chrome-window-test.sh: self-contained tests for chrome-window.sh. Chrome is a stand-in: uname,
# pgrep, osascript, open and lsappinfo are stubs on PATH whose state lives under ${TMPDIR:-/tmp}, so
# no real Chrome window is opened, closed or counted, and no app is activated. Exits 1 if any case fails.
# The hook runs under CHROME_WINDOW_TEST_SHELL (default /bin/bash, i.e. bash 3.2 on macOS).

HOOK=$(cd "$(dirname "$0")" && pwd)/chrome-window.sh
SH=${CHROME_WINDOW_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/chrome-window-test.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
B=$T/bin S=$T/state
mkdir -p "$B" "$S"
export STUB=$S CHROME_WINDOW_WAIT=2 CHROME_WINDOW_ASK=1

# State: $S/os (uname output), $S/running (exists while "Chrome" runs), $S/windows (count),
# $S/ask (ok|fail|hang), $S/open (ok|fail|nowindow|slow), $S/front (pid of the front app; Chrome is
# 222), $S/steal or $S/switch (exists: open brings Chrome, or app 300, to the front), $S/latesteal
# (Chrome takes the front half a second after open), $S/jxahang (the JXA activate call hangs);
# calls are appended to $S/log.
cat > "$B/uname" <<'EOF'
#!/bin/sh
cat "$STUB/os"
EOF
cat > "$B/pgrep" <<'EOF'
#!/bin/sh
echo "pgrep $*" >> "$STUB/log"
[ "$*" = "-x -U $(id -u) Google Chrome" ] && [ -e "$STUB/running" ] && echo 222
EOF
cat > "$B/osascript" <<'EOF'
#!/bin/sh
echo "osascript $*" >> "$STUB/log"
if [ "$1 $2" = "-l JavaScript" ]; then
  [ -e "$STUB/jxahang" ] && exec sleep 30
  pid=$(printf '%s' "$4" | sed -n 's/.*ProcessIdentifier(\([0-9]*\)).*/\1/p')
  echo "activate $pid" >> "$STUB/log"; echo "$pid" > "$STUB/front"; echo true; exit 0
fi
case $(cat "$STUB/ask") in
  fail) echo "execution error: Not authorized to send Apple events to Google Chrome. (-1743)" >&2; exit 1 ;;
  hang) exec sleep 30 ;;
esac
cat "$STUB/windows"
EOF
cat > "$B/open" <<'EOF'
#!/bin/sh
echo "open $*" >> "$STUB/log"
case $(cat "$STUB/open") in
  fail) echo "Unable to find application named 'Google Chrome'" >&2; exit 1 ;;
  nowindow) touch "$STUB/running" ;;
  slow) touch "$STUB/running"; ( sleep 1; echo 1 > "$STUB/windows" ) >/dev/null 2>&1 & ;;
  *) touch "$STUB/running"; echo 1 > "$STUB/windows" ;;
esac
[ -e "$STUB/steal" ] && echo 222 > "$STUB/front"
[ -e "$STUB/switch" ] && echo 300 > "$STUB/front"
[ -e "$STUB/latesteal" ] && ( sleep 0.5; echo 222 > "$STUB/front" ) >/dev/null 2>&1 &
exit 0
EOF
cat > "$B/lsappinfo" <<'EOF'
#!/bin/sh
[ -s "$STUB/front" ] || exit 1
case $1 in
  front) echo "ASN:0x0-0x1:" ;;
  info) printf '    pid = %s !cgsConnection\n' "$(cat "$STUB/front")" ;;
esac
EOF
chmod +x "$B"/*
export PATH="$B:$PATH"

# state OS RUNNING(0|1) WINDOWS ASK OPEN
state() {
  rm -f "$S"/*
  echo "$1" > "$S/os"; [ "$2" = 1 ] && touch "$S/running"
  echo "$3" > "$S/windows"; echo "$4" > "$S/ask"; echo "$5" > "$S/open"; : > "$S/log"
  echo 100 > "$S/front"
}
front_is() { [ "$(cat "$S/front")" = "$1" ]; }
logline() { tr '\n' '|' < "$S/log"; }
call() { jq -nc --arg t "$1" '{hook_event_name:"PreToolUse",session_id:"s",tool_name:$t,tool_input:{}}'; }
NAV=mcp__claude-in-chrome__navigate

PASS=0 FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; }
# run DESC JSON: runs the hook, sets OUT, RC, SECS
run() {
  local t0=$SECONDS
  OUT=$(printf '%s' "$2" | "$SH" "$HOOK" 2>"$T/err"); RC=$?; SECS=$((SECONDS - t0))
}
opened() { grep -qx 'open -g -a Google Chrome' "$S/log"; }
# expect DESC OPENED(0|1) OUTPUT(none|context) [MAXSECS]
expect() {
  local why=""
  [ $RC = 0 ] || why="exit $RC"
  if [ "$2" = 1 ]; then opened || why="$why; did not run open -g -a"; else ! grep -q '^open' "$S/log" || why="$why; ran open"; fi
  case $3 in
    none) [ -z "$OUT" ] || why="$why; printed output" ;;
    context) printf '%s' "$OUT" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and (.hookSpecificOutput.additionalContext | test("retry"))' >/dev/null 2>&1 \
               || why="$why; no additionalContext JSON" ;;
  esac
  [ -s "$T/err" ] && why="$why; wrote to stderr"
  [ -n "${4:-}" ] && [ "$SECS" -gt "$4" ] && why="$why; took ${SECS}s (max $4)"
  if [ -z "$why" ]; then ok "$1"; else bad "$1" "${why#; }" "out=$OUT" "log: $(tr '\n' '|' < "$S/log")"; fi
}

echo "== does nothing"
state Darwin 1 0 ok ok; run "" "$(call Bash)"
expect "another tool, even with Chrome windowless" 0 none 1
[ ! -s "$S/log" ] && ok "another tool: no pgrep or osascript at all" || bad "another tool: no pgrep or osascript at all" "log: $(cat "$S/log")"
state Darwin 1 0 ok ok; run "" "$(call mcp__Claude_Browser__navigate)"
expect "the built-in browser's tools" 0 none 1
state Linux 1 0 ok ok; run "" "$(call $NAV)"
expect "not macOS" 0 none 1
state Darwin 1 2 ok ok; run "" "$(call $NAV)"
expect "Chrome has windows" 0 none 1
state Darwin 1 1 ok ok; run "" '{"tool_name": "mcp__claude-in-chrome__tabs_context_mcp", "tool_input": {}}'
expect "Chrome has a window (JSON with spaces)" 0 none 1

echo "== opens Chrome"
state Darwin 1 0 ok ok; run "" "$(call $NAV)"
expect "running with no window: opens it in the background" 1 context 4
printf '%s' "$OUT" | grep -q 'no window open' && ok "message says it had no window" || bad "message says it had no window" "out=$OUT"
state Darwin 1 0 ok ok; run "" '{"tool_name": "mcp__claude-in-chrome__computer"}'
expect "running with no window (JSON with spaces)" 1 context 4
state Darwin 0 0 ok ok; run "" "$(call $NAV)"
expect "not running: starts it in the background" 1 context 4
printf '%s' "$OUT" | grep -q 'was not running' && ok "message says it was not running" || bad "message says it was not running" "out=$OUT"
first=$(grep -m1 -E '^(osascript|open)' "$S/log")
case $first in open*) ok "not running: no osascript before open (it would launch Chrome)" ;;
  *) bad "not running: no osascript before open (it would launch Chrome)" "first: $first" ;; esac
state Darwin 1 0 ok slow; run "" "$(call $NAV)"
expect "window appears after a second: waits for it" 1 context 4
[ "$(grep -c '^osascript' "$S/log")" -ge 3 ] && ok "polled the window count while waiting" || bad "polled the window count while waiting" "log: $(tr '\n' '|' < "$S/log")"
[ "$SECS" -ge 1 ] && ok "did not return before the window appeared" || bad "did not return before the window appeared" "took ${SECS}s"
state Darwin 1 0 ok ok; CHROME_WINDOW_WAIT=10 run "" "$(call $NAV)"
expect "window there at once: does not wait out CHROME_WINDOW_WAIT" 1 context 3

echo "== focus"
state Darwin 1 0 ok ok; touch "$S/steal"; run "" "$(call $NAV)"
expect "Chrome takes the front: opens it" 1 context 4
grep -qx 'activate 100' "$S/log" && front_is 100 && ok "gives the front back to the app that had it" \
  || bad "gives the front back to the app that had it" "front=$(cat "$S/front")" "log: $(logline)"
state Darwin 0 0 ok ok; touch "$S/steal"; run "" "$(call $NAV)"
grep -qx 'activate 100' "$S/log" && front_is 100 && ok "not running, Chrome takes the front: gives it back" \
  || bad "not running, Chrome takes the front: gives it back" "front=$(cat "$S/front")" "log: $(logline)"
state Darwin 1 0 ok ok; run "" "$(call $NAV)"
! grep -q '^activate' "$S/log" && ok "Chrome stays behind: activates nothing" || bad "Chrome stays behind: activates nothing" "log: $(logline)"
state Darwin 1 0 ok ok; touch "$S/switch"; run "" "$(call $NAV)"
! grep -q '^activate' "$S/log" && front_is 300 && ok "user switched to another app meanwhile: left alone" \
  || bad "user switched to another app meanwhile: left alone" "log: $(logline)"
state Darwin 1 0 ok ok; touch "$S/latesteal"; run "" "$(call $NAV)"
grep -qx 'activate 100' "$S/log" && front_is 100 && ok "Chrome takes the front after the first check: second check gives it back" \
  || bad "Chrome takes the front after the first check: second check gives it back" "front=$(cat "$S/front")" "log: $(logline)"
state Darwin 1 0 ok ok; echo 222 > "$S/front"; touch "$S/steal"; run "" "$(call $NAV)"
! grep -q '^activate' "$S/log" && front_is 222 && ok "user was already in Chrome: left alone" \
  || bad "user was already in Chrome: left alone" "log: $(logline)"
state Darwin 1 0 ok ok; touch "$S/steal" "$S/jxahang"; run "" "$(call $NAV)"
expect "activating the previous app hangs: gives up, still answers" 1 context 6
state Darwin 1 0 ok ok; : > "$S/front"; run "" "$(call $NAV)"
expect "front app unknown (lsappinfo fails): opens" 1 context 4
! grep -q '^activate' "$S/log" && ok "front app unknown: activates nothing" || bad "front app unknown: activates nothing" "log: $(logline)"

echo "== never blocks, never fails"
state Darwin 1 0 fail ok; run "" "$(call $NAV)"
expect "osascript refused (Automation): does not open (a reopen raises Chrome), silent" 0 none 1
state Darwin 1 0 hang ok; run "" "$(call $NAV)"
expect "osascript hangs: gives up after CHROME_WINDOW_ASK, does not open, silent" 0 none 3
state Darwin 0 0 fail ok; run "" "$(call $NAV)"
expect "not running, then osascript refused: starts it, stops waiting" 1 context 3
state Darwin 0 0 hang ok; run "" "$(call $NAV)"
expect "not running, then osascript hangs: starts it, gives up after CHROME_WINDOW_ASK" 1 context 4
state Darwin 0 0 ok fail; run "" "$(call $NAV)"
expect "Chrome not installed: open fails, silent" 1 none 1
state Darwin 1 0 ok nowindow; run "" "$(call $NAV)"
expect "no window ever appears: gives up after CHROME_WINDOW_WAIT" 1 context 5
state Darwin 1 0 ok ok; run "" ""
expect "empty input" 0 none 1
state Darwin 1 0 ok ok; run "" "not json"
expect "input that is not JSON" 0 none 1

echo
echo "$PASS passed, $FAIL failed"
[ $FAIL = 0 ]
