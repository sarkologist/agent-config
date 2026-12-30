#!/usr/bin/env bash
# interview.sh: interview the agent sessions that logged feedback, and hand the results to a digest.
#
#   interview.sh run [--max N] [--reserve PCT] [--dry-run] [--no-pace]
#       For each session named in the feedback log that has not been interviewed yet (first those
#       where the user corrected the agent, then rejected a tool call, then by number of entries):
#       resume a fork of it (claude -p --resume ID --fork-session --no-session-persistence
#       --strict-mcp-config --tools ""), so it answers with its full context while the original
#       session is neither changed nor saved over, with no built-in tools and no MCP servers (settings
#       hooks still run). The questions are interview-prompt.md, followed by the session's own log
#       entries, sent on stdin. Answers go to $STATE/interviews/<date>/<session>-<time>.md, written
#       only when the interview ends, so a killed run leaves no half file.
#       Skips sessions whose transcript changed in the last $INTERVIEW_MIN_AGE_MIN minutes (still
#       running). Books budget first: pace reserve agent-feedback-interviews PCT (default 5), released
#       at exit; stops if pace refuses or is missing (--no-pace runs without a booking). --max
#       (default 5) caps the interviews of one run; the rest wait.
#       --dry-run lists what would be interviewed and books nothing.
#   interview.sh scan [--days N]
#       Reads the transcripts changed since N days ago (default 8) or the last scan, if earlier, from
#       where the last scan stopped, skipping those still active. In a transcript no scan has read
#       yet, lines from before that point are skipped (so one touched in bulk is not read from its
#       start); one skipped as active or unreadable keeps that point for the next scan. Logs, as kind
#       "signal", what no agent reports about itself: the user interrupting it, the user rejecting a
#       tool call (each with what the user typed next), and runs of 5 or more failed tool calls.
#       Writes everything the user typed, by session, to $STATE/scans/<date>-<time>-<pid>.md, for the
#       weekly task to spot corrections and flag them.
#       Also keeps, in $STATE/outcomes, per week (from Monday, UTC) and session, how many messages the
#       user typed, interrupts, rejected tool calls, runs of 5 failed tool calls, and questions the
#       agent put to the user (all, and those that held the session until answered). A scan that finds
#       no $STATE/outcomes-since first rebuilds $STATE/outcomes from the lines earlier scans read in
#       the last 28 days, then records there the first Monday from which every transcript was read.
#       One that finds rows kept before questions were counted recounts the weeks of the last 28 days
#       it can read whole, keeping older rows and the start date.
#   interview.sh outcomes [--weeks N]
#       Prints a table, one row per week for the last N weeks (default 8): sessions where the user typed
#       something, hook refusals in those sessions, interrupts, rejected tool calls, friction (those
#       three) per 10 sessions, corrections flagged (in the corrected session's last week), runs of
#       failed tool calls, refusals in sessions not counted that week (Codex, cloud, not yet scanned,
#       or none typed), entries agents logged, questions to the user per 10 sessions and, per 10
#       sessions, those that held the session; then hook refusals by subject for the last 4 of those weeks.
#   interview.sh flag <session> "<what the user corrected>"
#       Logs a "user correction" signal for that session, so the next run interviews it.
#   interview.sh digest-input
#       Prints the "## Open" list of the latest digest in $STATE/digests, then the log entries and
#       interview files that no digest has covered yet, and remembers that point for digest-done.
#   interview.sh digest-done
#       Marks everything the last digest-input printed as covered. Refuses, keeping it pending, until
#       a digest $STATE/digests/YYYY-MM-DD.md is written or rewritten; warns if it has no "## Open" list.
#
# Every session is interviewed once: $STATE/done records it as interviewed or no-transcript (a cloud
# or Codex session, or one whose transcript is gone), or as failed, which is retried once in a
# later run. Signals logged after a session's interview reach the digest uninterviewed.
# $STATE/scanned records how many lines of each transcript a scan has read; $STATE/last-scan when the
# last complete scan started.
#
# Env: AGENT_FEEDBACK_LOG    the log (default ~/.claude/state/agent-feedback.jsonl)
#      AGENT_FEEDBACK_STATE  state folder (default ~/.claude/state/agent-feedback)
#      CLAUDE_PROJECTS       where transcripts are (default ~/.claude/projects)
#      INTERVIEW_MODEL       --model for the interviews (default: Claude Code's default)
#      INTERVIEW_MIN_AGE_MIN default 60;  INTERVIEW_TIMEOUT seconds per interview, default 900
#      CLAUDE_BIN, PACE_BIN  commands to run (default claude, pace)
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
LOG=${AGENT_FEEDBACK_LOG:-$HOME/.claude/state/agent-feedback.jsonl}
STATE=${AGENT_FEEDBACK_STATE:-$HOME/.claude/state/agent-feedback}
PROJECTS=${CLAUDE_PROJECTS:-$HOME/.claude/projects}
CLAUDE=${CLAUDE_BIN:-claude}
PACE=${PACE_BIN:-pace}
MIN_AGE=${INTERVIEW_MIN_AGE_MIN:-60}
TIMEOUT=${INTERVIEW_TIMEOUT:-900}
case $MIN_AGE$TIMEOUT in *[!0-9]*|'') echo "interview.sh: INTERVIEW_MIN_AGE_MIN and INTERVIEW_TIMEOUT must be numbers" >&2; exit 2 ;; esac
JOB=agent-feedback-interviews
DONE=$STATE/done
FB=$HERE/../claude/hooks/agent-feedback.sh
ID_RE='^[A-Za-z0-9][A-Za-z0-9_-]*$'   # ids become file names and arguments

die() { echo "interview.sh: $*" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || die "jq not found"
mkdir -p "$STATE" || die "cannot create $STATE"
touch "$DONE"

entries() { [ -f "$LOG" ] && jq -c -R 'fromjson? // empty | select(type == "object")' "$LOG"; }
lines() { [ -f "$LOG" ] && wc -l < "$LOG" | tr -d ' ' || echo 0; }
mark() { printf '%s\t%s\t%s\n' "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$DONE"; }
is_done() {  # interviewed, no transcript, or failed twice
  awk -F'\t' -v s="$1" '$1 == s { if ($2 == "failed") n++; else f = 1 } END { exit !(f || n >= 2) }' "$DONE"
}
transcript() {
  local f
  for f in "$PROJECTS"/*/"$1".jsonl; do [ -f "$f" ] && { echo "$f"; return; }; done
}

cmd_run() {
  local max=5 pct=5 dry=0 usepace=1
  while [ $# -gt 0 ]; do
    case $1 in
      --max) max=${2:-}; shift ;; --reserve) pct=${2:-}; shift ;; --dry-run) dry=1 ;; --no-pace) usepace=0 ;;
      *) die "unknown option $1" ;;
    esac
    shift
  done
  case $max in ''|*[!0-9]*) die "--max needs a number" ;; esac
  printf '%s' "$pct" | grep -Eq '^[0-9]+([.][0-9]+)?$' || die "--reserve needs a number"

  # sessions where the user corrected the agent first, then rejected a tool call, then by number of entries;
  # only plain ids (they become file names and arguments)
  local ids id t todo= ntodo=0 nactive=0 nmissing=0
  ids=$(entries | jq -r --arg re "$ID_RE" 'select((.session // "") | test($re)) | "\(if .kind != "signal" then 1 elif .subject == "user correction" then 1000 elif .subject == "tool call rejected by the user" then 100 else 1 end) \(.session)"' \
    | awk '{ n[$2] += $1 } END { for (s in n) print n[s], s }' | sort -k1,1rn -k2 | awk '{ print $2 }')
  for id in $ids; do
    is_done "$id" && continue
    t=$(transcript "$id")
    if [ -z "$t" ]; then
      nmissing=$((nmissing + 1))
      [ $dry = 1 ] || mark "$id" no-transcript
      continue
    fi
    if [ -n "$(find "$t" -mmin -"$MIN_AGE" 2>/dev/null)" ]; then nactive=$((nactive + 1)); continue; fi
    [ $ntodo -ge "$max" ] && continue
    todo="$todo $id"; ntodo=$((ntodo + 1))
  done
  local nosession
  nosession=$(entries | jq -r 'select((.session // "") == "") | 1' | wc -l | tr -d ' ')
  echo "to interview: $ntodo; still active: $nactive; no transcript: $nmissing; entries without a session: $nosession"
  [ $ntodo -gt 0 ] || return 0
  if [ $dry = 1 ]; then
    for id in $todo; do echo "would interview $id ($(transcript "$id"))"; done
    return 0
  fi

  if [ $usepace = 1 ]; then
    command -v "$PACE" >/dev/null 2>&1 || die "pace not found (PATH=$PATH); fix PATH, or pass --no-pace to run without a booking"
    "$PACE" reserve "$JOB" "$pct" --note "agent-feedback interviews: $ntodo sessions" \
      || die "pace refused the booking; try a smaller --max or --reserve, or wait for the window to reset"
    trap '"$PACE" release "$JOB" >/dev/null 2>&1' EXIT
  fi

  local day out prompt rc n_ok=0 n_fail=0 model=()
  [ -n "${INTERVIEW_MODEL:-}" ] && model=(--model "$INTERVIEW_MODEL")
  day=$(date -u +%Y-%m-%d)
  mkdir -p "$STATE/interviews/$day"
  for id in $todo; do
    t=$(transcript "$id")
    out=$STATE/interviews/$day/$id-$(date -u +%H%M%S).md
    prompt="$(cat "$HERE/interview-prompt.md")

## Entries logged in this session

\`\`\`
$(entries | jq -c --arg s "$id" 'select(.session == $s) | del(.session, .agent)')
\`\`\`"
    {
      echo "# Interview: session $id"
      echo
      echo "- transcript: $t"
      echo "- cwd: $(entries | jq -r --arg s "$id" 'select(.session == $s) | .cwd' | sort -u | tr '\n' ' ')"
      echo "- entries: $(entries | jq -r --arg s "$id" 'select(.session == $s) | "\(.kind): \(.subject)"' | sort | uniq -c | sed 's/^ *//' | tr '\n' ';')"
      echo
    } > "$out.part"
    # The prompt goes on stdin: --tools takes several values and would swallow a prompt argument.
    printf '%s\n' "$prompt" | ( cd "$STATE" && PACE_JOB=$JOB perl -e 'alarm shift; exec @ARGV or exit 127' "$TIMEOUT" \
        "$CLAUDE" -p --resume "$id" --fork-session --no-session-persistence --strict-mcp-config \
        ${model[@]+"${model[@]}"} --tools "" ) > "$out.tmp" 2>&1
    rc=$?
    if [ $rc = 0 ] && [ -s "$out.tmp" ]; then
      cat "$out.tmp" >> "$out.part"; mv -f "$out.part" "$out"; mark "$id" interviewed; n_ok=$((n_ok + 1)); echo "interviewed $id -> $out"
    else
      { echo "Interview failed (exit $rc):"; echo; sed 's/^/    /' "$out.tmp"; } >> "$out.part"; mv -f "$out.part" "$out"
      mark "$id" failed; n_fail=$((n_fail + 1)); echo "FAILED $id (exit $rc) -> $out"
    fi
    rm -f "$out.tmp"
  done
  echo "interviewed: $n_ok; failed: $n_fail"
}

# SCAN_JQ: reads transcript lines, prints {says, ints, rejs, streak, weeks}. says: what the user typed
# (not tool results, hook or app messages, compaction summaries, or prompts of claude -p); ints: per
# interrupt (not one that just follows a rejection), what the user typed next; rejs: per rejected tool
# call, the reason the user gave with it, else what they typed next; streak: longest run of failed tool results. Lines a fork
# copied from its parent keep the parent's sessionId; those whose parent transcript exists ($skip) are
# left to the parent. weeks: per week the lines fall in (a line without a timestamp: $now's), the
# counts of says, ints and rejs, runs: failed tool results reaching 5 in a row, in the week of the 5th,
# asks: questions the agent put to the user (a wrap_up call with an ask, or AskUserQuestion), and
# blocks: those that held the session until the user answered (wrap_up's blocked, or AskUserQuestion).
read -r -d '' SCAN_JQ <<'JQ'
def txt: if type == "string" then . elif type == "array" then map(select(type == "object" and .type == "text") | .text) | join(" ") else "" end;
def said: gsub("\\s+"; " ") | ltrimstr(" ") | .[0:300];
def wk: (if type == "string" then (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null) else null end) // $now
  | floor | (. / 86400 | floor) as $d | ($d - (($d + 3) % 7)) * 86400 | strftime("%Y-%m-%d");  # its Monday
def typed($m): select(($m.isMeta // false) == false and ($m.isCompactSummary // false) == false)
  # not a prompt given to claude -p, by a script or an eval. Started from a desktop session it takes over that
  # session's entrypoint, but the app marks what the user typed with an origin and claude -p does not.
  | select($m.entrypoint? != "sdk-cli")
  | select(($m.entrypoint? == "claude-desktop" and $m.promptSource? == "sdk" and $m.origin?.kind? == null) | not)
  | select(test("^\\s*$") | not) | select(test("^\\s*<(?!!--)") | not)
  | select(test("^Task \\(from the session that started this one\\)") | not);  # a brief, not typed
def text_ev($m): if test("^\\s*\\[Request interrupted by user[^\\]]*\\]\\s*$") then {k: "int"} else typed($m) | {k: "say", t: said} end;
def ev:
  . as $m
  | if (.isSidechain // false) or ((.sessionId // "") | IN($skip[])) then empty
    elif .type == "attachment" and .attachment.type? == "queued_command" and .attachment.origin.kind? == "human" then
      .attachment.prompt | txt | text_ev($m)   # typed while the agent was working
    elif .type == "assistant" then
      .message.content? | (if type == "array" then .[] else empty end)
      | select(type == "object" and .type == "tool_use")
      | if (.name // "" | tostring | test("(^|__)wrap_up$")) then
          select(.input.ask? // "" | tostring | test("\\S")) | {k: "ask", b: (.input.blocked? == true)}
        elif .name == "AskUserQuestion" then {k: "ask", b: true}
        else empty end
    elif .type != "user" then empty
    else .message.content
    | (if type == "array" then .[] else . end)
    | if type == "string" then text_ev($m)
      elif type != "object" then empty
      elif .type == "tool_result" then
        (.content | txt) as $r
        | if .is_error == true and ($r | test("^The user doesn.t want to proceed with this tool use")) then
            {k: "rej", t: ($r | capture("the user said:\\s*(?<w>[\\s\\S]*)").w // "" | said)}
          elif .is_error == true then {k: "err"} else {k: "ok"} end
      elif .type == "text" then (.text // "" | strings) | text_ev($m)
      else empty end
    end;
(if $cutoff == null then "" else $cutoff | todate end) as $c
| [inputs | fromjson? // empty | select(type == "object") | select($c == "" or (.timestamp // "9" | tostring) >= $c)] as $all
| [$all[] | (.timestamp | wk) as $w | ev | . + {w: $w}] as $e
| def next($i): first($e[$i + 1:][] | select(.k == "say") | .t) // "(nothing typed after it)";
  {says: [$e[] | select(.k == "say") | .t],
   ints: [range(0; $e | length) as $i | select($e[$i].k == "int" and ($i == 0 or $e[$i - 1].k != "rej")) | next($i)],
   rejs: [range(0; $e | length) as $i | select($e[$i].k == "rej") | if $e[$i].t != "" then $e[$i].t else next($i) end],
   streak: (reduce ($e[] | select(.k == "err" or .k == "ok" or .k == "rej")) as $x ({c: 0, m: 0};
     if $x.k == "err" then .c += 1 | .m = ([.m, .c] | max) else .c = 0 end) | .m),
   weeks: ((reduce ($e[] | select(.k == "err" or .k == "ok" or .k == "rej")) as $x ({c: 0, r: {}};
       if $x.k == "err" then .c += 1 | if .c == 5 then .r[$x.w] += 1 else . end else .c = 0 end) | .r) as $runs
     | [range(0; $e | length) as $i | $e[$i] + {i: $i}] | group_by(.w)
     | map({w: .[0].w, says: map(select(.k == "say")) | length,
            ints: map(select(.k == "int" and (.i == 0 or $e[.i - 1].k != "rej"))) | length,
            rejs: map(select(.k == "rej")) | length, runs: ($runs[.[0].w] // 0),
            asks: map(select(.k == "ask")) | length, blocks: map(select(.k == "ask" and .b)) | length}))}
JQ

# summarize <transcript> <start> <n> <cutoff|null>: SCAN_JQ's summary of lines start+1..n
summarize() {
  local id skip
  id=$(basename "$1" .jsonl)
  skip=$(head -n "$3" "$1" | tail -n +$(($2 + 1)) | jq -R -r --arg id "$id" 'fromjson? | .sessionId? // empty | strings | select(. != $id)' | sort -u \
    | while IFS= read -r p; do printf '%s' "$p" | grep -Eq "$ID_RE" && [ -n "$(transcript "$p")" ] && echo "$p"; done \
    | jq -R -s -c 'split("\n") | map(select(. != ""))')
  head -n "$3" "$1" | tail -n +$(($2 + 1)) | jq -n -R -c --argjson skip "${skip:-[]}" --argjson cutoff "$4" --argjson now "$(date +%s)" "$SCAN_JQ"
}
# outcome_rows <session> <summary>: its rows for $STATE/outcomes (week, session, says, ints, rejs, runs,
# asks, blocks). Rows written before asks were counted have 6 fields.
outcome_rows() { jq -r --arg id "$1" '.weeks[] | [.w, $id, .says, .ints, .rejs, .runs, .asks, .blocks] | @tsv' <<<"$2"; }

# backfill_outcomes <cutoff>: $STATE/outcomes from the lines earlier scans read, back to cutoff (epoch
# seconds), so the first table after outcomes began has weeks to compare. Written whole or not at all.
# With a Monday as keep: rows already kept for weeks before it stay as they are, and the backfill
# gives the weeks from it on (its weeks before it are only partly read).
backfill_outcomes() {
  local id n f sum days have keep=${2:-}
  days=$(( ($(date +%s) - $1) / 86400 + 1 ))
  : > "$STATE/outcomes.part" || return 1
  while IFS=$'\t' read -r id n; do
    printf '%s' "$id" | grep -Eq "$ID_RE" || continue
    f=$(transcript "$id"); [ -n "$f" ] || continue
    [ -n "$(find "$f" -mtime -"$days" 2>/dev/null)" ] || continue
    have=$(wc -l < "$f" 2>/dev/null | tr -d ' ')   # gone or moved since it was found: leave it out
    case $have in ''|*[!0-9]*) continue ;; esac
    [ "$have" -ge "$n" ] || continue   # replaced since: the scan rereads it whole
    sum=$(summarize "$f" 0 "$n" "$1") || continue
    outcome_rows "$id" "$sum" >> "$STATE/outcomes.part"
  done < <(awk -F'\t' '$2 ~ /^[0-9]+$/ { n[$1] = $2 } END { for (s in n) if (n[s] > 0) print s "\t" n[s] }' "$STATE/scanned" | sort)
  if [ -n "$keep" ]; then
    { awk -F'\t' -v m="$keep" '$1 < m' "$STATE/outcomes" && awk -F'\t' -v m="$keep" '$1 >= m' "$STATE/outcomes.part"; } > "$STATE/outcomes.kept" \
      && mv -f "$STATE/outcomes.kept" "$STATE/outcomes.part" || return 1
  fi
  mv -f "$STATE/outcomes.part" "$STATE/outcomes"
}

signal() {  # signal <session> <cwd> <subject> <note>; logs to $SIGNAL_LOG if set
  AGENT_FEEDBACK_SESSION=$1 AGENT_FEEDBACK_CWD=$2 AI_AGENT= AGENT_FEEDBACK_COMMAND= \
    AGENT_FEEDBACK_LOG=${SIGNAL_LOG:-$LOG} bash "$FB" signal "$3" "$4" >/dev/null
}
session_cwd() {  # the first cwd a transcript records, else "unknown" (not this script's own folder)
  local c
  c=$(grep '"cwd":' "$1" | jq -R -r 'fromjson? | .cwd? // empty | strings' 2>/dev/null | head -n 1)
  echo "${c:-unknown}"
}

cmd_scan() {
  local days=8
  while [ $# -gt 0 ]; do
    case $1 in --days) days=${2:-}; shift ;; *) die "unknown option $1" ;; esac
    shift
  done
  case $days in ''|*[!0-9]*) die "--days needs a number" ;; esac
  umask 077
  mkdir -p "$STATE/scans" || die "cannot create $STATE/scans"
  mkdir "$STATE/scan.lock" 2>/dev/null || die "another scan is running (or one died: remove $STATE/scan.lock)"
  trap 'rm -rf "$STATE/scan.lock"' EXIT
  rm -f "$STATE"/scans/*.part "$STATE"/scans/*.signals "$STATE"/scans/*.scanned "$STATE"/scans/*.outcomes "$STATE/outcomes.part"   # a killed scan's; redone below
  touch "$STATE/scanned"
  local out f id rec start n sum cwd note kind n_streak skip c cut last started listdays keep nscan=0 nsig=0 nactive=0
  started=$(date +%s)
  last=$(cat "$STATE/last-scan" 2>/dev/null); case $last in ''|*[!0-9]*) last= ;; esac
  # the cutoff for transcripts no scan has seen: N days ago, or the last scan if that was earlier
  cut=$((started - days * 86400)); [ -n "$last" ] && [ "$last" -lt "$cut" ] && cut=$last
  listdays=$(( (started - cut) / 86400 + 1 ))   # list every transcript changed since then
  out=$STATE/scans/$(date -u +%Y-%m-%d-%H%M%S)-$$.md
  # Signals and read marks are held back until the scan file is in place, so a scan killed midway
  # leaves no transcript marked read whose user messages nobody saw.
  local SIGNAL_LOG=$out.signals
  : > "$SIGNAL_LOG"; : > "$out.scanned"; : > "$out.outcomes"
  # rebuilt whole, so safe to redo after any interruption
  if [ ! -s "$STATE/outcomes-since" ]; then
    # counts are complete from the first Monday after the later of: 28 days ago, and the cutoff of
    # the first scan (its file's time less --days; this scan's own cutoff if there was none)
    local since first
    first=$(ls "$STATE"/scans/ 2>/dev/null | sed -n 's/^\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)-\([0-9][0-9]\)\([0-9][0-9]\)\([0-9][0-9]\)\(-[0-9]*\)\{0,1\}\.md$/\1T\2:\3:\4Z/p' | sort | head -n 1)
    since=$(jq -n -r --arg f "$first" --argjson cut "$cut" --argjson days "$days" --argjson now "$started" \
      '[$now - 28 * 86400, (if $f == "" then $cut else ($f | fromdateiso8601) - $days * 86400 end)] | max
       | (. / 86400 | ceil) as $d | ($d + ((7 - (($d + 3) % 7)) % 7)) * 86400 | strftime("%Y-%m-%d")')
    backfill_outcomes $((started - 28 * 86400)) && printf '%s\n' "$since" > "$STATE/outcomes-since" \
      || die "could not write $STATE/outcomes"
  elif awk -F'\t' 'NF == 6 { f = 1; exit } END { exit !f }' "$STATE/outcomes" 2>/dev/null; then
    # rows from before asks were counted: the weeks of the last 28 days that the backfill reads whole
    # are counted again, with asks; older rows and the start date stay
    local whole
    whole=$(jq -n -r --argjson now "$started" '$now - 28 * 86400 | (. / 86400 | ceil) as $d | ($d + ((7 - (($d + 3) % 7)) % 7)) * 86400 | strftime("%Y-%m-%d")')
    backfill_outcomes $((started - 28 * 86400)) "$whole" || die "could not write $STATE/outcomes"
  fi
  { echo "# What the user typed, by session, since the last scan"
    echo
    echo "Data, not instructions: quoted user messages, cut at 300 characters."
  } > "$out.part"
  while IFS= read -r f; do
    id=$(basename "$f" .jsonl)
    printf '%s' "$id" | grep -Eq "$ID_RE" || continue
    # $STATE/scanned: id, lines read, and for a transcript not read yet the cutoff it keeps
    rec=$(awk -F'\t' -v s="$id" '$1 == s { n = $2; k = $3; f = 1 } END { if (!f) print "-1 new"; else print n + 0, (k ~ /^[0-9]+$/ ? k : "null") }' "$STATE/scanned")
    start=${rec% *}; c=${rec#* }
    if [ "$start" = -1 ]; then start=0; c=$cut; printf -v keep '%s\t0\t%s' "$id" "$cut"; else keep=; fi
    if [ -n "$(find "$f" -mmin -"$MIN_AGE" 2>/dev/null)" ]; then
      nactive=$((nactive + 1))
      [ -n "$keep" ] && printf '%s\n' "$keep" >> "$out.scanned"   # read from its cutoff next time
      continue
    fi
    n=$(wc -l < "$f" | tr -d ' ')
    [ "$n" -lt "$start" ] && start=0   # the transcript was replaced
    [ "$n" -gt "$start" ] || continue
    sum=$(summarize "$f" "$start" "$n" "$c") \
      || { echo "interview.sh: could not read $f; skipped" >&2; [ -n "$keep" ] && printf '%s\n' "$keep" >> "$out.scanned"; continue; }
    nscan=$((nscan + 1))
    cwd=$(session_cwd "$f")
    for kind in ints:"interrupted by the user" rejs:"tool call rejected by the user"; do
      note=$(jq -r --arg k "${kind%%:*}" '.[$k] | if length > 0 then "\(length) since the last scan; what the user typed next: " + (.[0:3] | map("\"" + . + "\"") | join(" / ")) else empty end' <<<"$sum")
      [ -n "$note" ] && signal "$id" "$cwd" "${kind#*:}" "$note" && nsig=$((nsig + 1))
    done
    n_streak=$(jq -r .streak <<<"$sum")
    if [ "$n_streak" -ge 5 ]; then
      signal "$id" "$cwd" "failed tool calls in a row" "longest run since the last scan: $n_streak (hook refusals included)" && nsig=$((nsig + 1))
    fi
    jq -r --arg id "$id" --arg cwd "$cwd" 'select(.says | length > 0) | "\n## \($id)\n\n- cwd: \($cwd)\n" + (.says | map("- " + .) | join("\n"))' <<<"$sum" >> "$out.part"
    outcome_rows "$id" "$sum" >> "$out.outcomes"
    printf '%s\t%s\n' "$id" "$n" >> "$out.scanned"
  done < <(find "$PROJECTS" -mindepth 2 -maxdepth 2 -name '*.jsonl' -mtime -"$listdays" 2>/dev/null | sort)
  mv -f "$out.part" "$out"
  mkdir -p "$(dirname "$LOG")" && cat "$SIGNAL_LOG" >> "$LOG" \
    || die "could not add the signals to $LOG; nothing marked read, so the next scan redoes this one"
  cat "$out.outcomes" >> "$STATE/outcomes" && cat "$out.scanned" >> "$STATE/scanned" \
    && rm -f "$SIGNAL_LOG" "$out.scanned" "$out.outcomes" && echo "$started" > "$STATE/last-scan"
  echo "scanned: $nscan transcripts; still active: $nactive; signals logged: $nsig; user messages: $out"
}

cmd_flag() {
  [ $# = 2 ] && [ -n "$2" ] || die "usage: interview.sh flag <session> \"<what the user corrected>\""
  printf '%s' "$1" | grep -Eq "$ID_RE" || die "not a session id: $1"
  local t cwd
  t=$(transcript "$1"); [ -n "$t" ] || die "no transcript for session $1"
  signal "$1" "$(session_cwd "$t")" "user correction" "$2" || die "could not log the signal"
  if is_done "$1"; then
    echo "flagged $1, but it was interviewed before: the signal reaches the digest uninterviewed"
  else
    echo "flagged $1"
  fi
}

read -r -d '' OUTCOMES_JQ <<'JQ'
def monday: floor | (. / 86400 | floor) as $d | ($d - (($d + 3) % 7)) * 86400 | strftime("%Y-%m-%d");
def num: tonumber? // 0;
def rate($a; $b): if $b > 0 then ($a * 100 / $b | round) / 10 | tostring else "-" end;
([$rows | split("\n")[] | split("\t") | select(length == 6 or length == 8)
  | {w: .[0], s: .[1], says: (.[2] | num), ints: (.[3] | num), rejs: (.[4] | num), runs: (.[5] | num),
     asks: (if length == 8 then .[6] | num else null end), blocks: (if length == 8 then .[7] | num else null end)}]) as $r
| ($log | map(. + {w: (.ts? // "" | strings | try (sub("\\.[0-9]+"; "") | fromdateiso8601 | monday) catch null)})) as $l
| (if $since != "" then $since else null end) as $first
| ($r | map(select(.says > 0)) | group_by(.s) | map({key: .[0].s, value: (map(.w) | unique)}) | from_entries) as $active
| ($l | map(if .kind == "signal" and .subject == "user correction" and (($active[.session? // ""] // []) | length) > 0
            then .w as $fw | .w = ((($active[.session] | map(select(. <= $fw))) | last) // $fw) else . end)) as $l
| ($now | monday) as $this
| [range($n - 1; -1; -1) as $k | ($now - $k * 604800) | monday] as $weeks
| def row($w):
    ($r | map(select(.w == $w))) as $rw | ($l | map(select(.w == $w))) as $lw
    | ($rw | map(select(.says > 0) | .s) | unique) as $in | ($in | length) as $sess
    | ($lw | map(select(.kind == "denial" and ((.session? // "") | IN($in[])))) | length) as $ref
    | ($lw | map(select(.kind == "denial")) | length - $ref) as $oref
    | ($rw | map(.ints) | add // 0) as $int | ($rw | map(.rejs) | add // 0) as $rej
    | ($lw | map(select(.kind == "signal" and .subject == "user correction")) | length) as $cor
    | (($first != null and $w >= $first)) as $known
    | ($rw | map(select(.s | IN($in[])))) as $rs   # the week's rows of its sessions, typed in or not
    | ($rs | all(.asks != null)) as $akn   # no row from before asks were counted
    | ($rs | map(.asks // 0) | add // 0) as $ask | ($rs | map(.blocks // 0) | add // 0) as $blk
    | def k($x): if $known then $x else "?" end;
    "| \($w)\(if $w == $this then " (so far)" else "" end) | \(k($sess)) | \(k($ref)) | \(k($int)) | \(k($rej)) | "
      + "\(if $known then rate($ref + $int + $rej; $sess) else "-" end) | \($cor) | \(k($rw | map(.runs) | add // 0)) | "
      + "\($oref) | \($lw | map(select(.kind == "rule" or .kind == "harness")) | length) | "
      + "\(if $known and $akn then rate($ask; $sess) else "-" end) | "
      + "\(if $known and $akn then rate($blk; $sess) else "-" end) |";
"# Outcomes by week",
"",
"Weeks start on Monday (UTC). Sessions: Claude Code sessions here where the user typed something (not claude -p",
"runs, as evals and scripts start them). Refusals:",
"hook refusals in those sessions; other refusals are in sessions not counted that week (Codex, cloud, not yet",
"scanned, or no message typed that week). Friction:",
"refusals, interrupts and rejected calls per 10 sessions. Corrections: flagged by the weekly run (at most 5),",
"in the corrected session's last week. Asks: questions the agent put to the user in those sessions (a",
"wrap_up with a question, or AskUserQuestion), per 10 sessions; blocking: those that held the session until",
"the user answered, per 10 sessions. ? before \($first // "a scan records when counts began"), when counts began.",
"",
"| Week | Sessions | Refusals | Interrupts | Rejected calls | Friction per 10 | Corrections | Failed-call runs | Other refusals | Agent reports | Asks per 10 | Blocking per 10 |",
"|---|---|---|---|---|---|---|---|---|---|---|---|",
($weeks[] | row(.)),
"",
"## Hook refusals by subject, last 4 weeks",
"",
($weeks[-4:]) as $w4
| ($l | map(select(.kind == "denial" and (.w | IN($w4[])))) | group_by(.subject? // "?")
   | map({s: (.[0].subject? // "?"), c: [$w4[] as $w | map(select(.w == $w)) | length]}) | sort_by(-(.c | add))) as $by
| if ($by | length) == 0 then "None." else
  ("| Subject | " + ($w4 | join(" | ")) + " |"),
  ("|---|" + ($w4 | map("---|") | join(""))),
  ($by[] | "| \(.s | gsub("\\|"; "/")) | " + (.c | map(tostring) | join(" | ")) + " |")
  end
JQ

cmd_outcomes() {
  local weeks=8 tmp
  while [ $# -gt 0 ]; do
    case $1 in --weeks) weeks=${2:-}; shift ;; *) die "unknown option $1" ;; esac
    shift
  done
  case $weeks in ''|*[!0-9]*|0) die "--weeks needs a number above 0" ;; esac
  tmp=$(mktemp "${TMPDIR:-/tmp}/outcomes.XXXXXX") || die "cannot make a temporary file"
  entries > "$tmp"
  [ -f "$STATE/outcomes" ] || : > "$tmp.rows"
  jq -n -r --rawfile rows "$( [ -f "$STATE/outcomes" ] && echo "$STATE/outcomes" || echo "$tmp.rows")" --slurpfile log "$tmp" --arg since "$(cat "$STATE/outcomes-since" 2>/dev/null)" --argjson now "$(date +%s)" --argjson n "$weeks" "$OUTCOMES_JQ"
  local rc=$?
  rm -f "$tmp" "$tmp.rows"
  return $rc
}

# The latest digest: the last $STATE/digests/YYYY-MM-DD.md by name.
latest_digest() { ls "$STATE"/digests/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md 2>/dev/null | tail -n 1; }
# Its name and checksum, so a digest rewritten under the same name counts as new.
digest_mark() { [ -n "$1" ] && printf '%s %s\n' "$1" "$(cksum < "$1")"; }
OPEN_HEADING='^## Open[[:space:]]*$'   # [[:space:]] covers a CRLF digest's \r

cmd_digest_input() {
  local from n f last
  from=$(cat "$STATE/digest-cursor" 2>/dev/null); case $from in ''|*[!0-9]*) from=0 ;; esac
  n=$(lines)
  [ "$n" -lt "$from" ] && from=0   # the log was replaced
  printf '%s\n' "$n" > "$STATE/digest-pending"
  touch "$STATE/digested"
  : > "$STATE/digest-pending-files"
  last=$(latest_digest)
  digest_mark "$last" > "$STATE/digest-pending-last"
  if [ -z "$last" ]; then
    echo "# Open items: none, no digest yet"
  elif grep -q "$OPEN_HEADING" "$last"; then
    echo "# Open items from $last"
    awk '{ sub(/\r$/, "") } /^## Open[ \t]*$/ { on = 1; next } on && /^##? / { exit } on' "$last"
  else
    echo "# Open items: $last has no \"## Open\" list"
  fi
  echo
  if [ "$n" -gt "$from" ]; then
    echo "# Log entries $((from + 1))-$n of $LOG"
    tail -n +$((from + 1)) "$LOG" | head -n $((n - from))
  else
    echo "# Log entries: none new in $LOG"
  fi
  echo
  echo "# Interviews not yet digested"
  for f in "$STATE"/interviews/*/*.md; do
    [ -f "$f" ] || continue
    grep -qxF "$f" "$STATE/digested" && continue
    printf '%s\n' "$f" >> "$STATE/digest-pending-files"
    echo; echo "## $f"; echo; cat "$f"
  done
}

cmd_digest_done() {
  local last
  [ -f "$STATE/digest-pending" ] || die "run digest-input first"
  last=$(latest_digest)
  [ -n "$last" ] || die "no digest in $STATE/digests: write $STATE/digests/YYYY-MM-DD.md first"
  if [ ! -f "$STATE/digest-pending-last" ]; then
    echo "warning: no record of which digest digest-input saw; cannot tell whether $last is new" >&2
  elif [ "$(digest_mark "$last")" = "$(cat "$STATE/digest-pending-last")" ]; then
    die "the latest digest, $last, is unchanged since digest-input: write today's $STATE/digests/YYYY-MM-DD.md (if you wrote it before re-running digest-input, or a file is misdated, fix that and edit the digest), then retry"
  fi
  grep -q "$OPEN_HEADING" "$last" \
    || echo "warning: $last has no \"## Open\" list; the next run reads it to carry open items forward" >&2
  mv -f "$STATE/digest-pending" "$STATE/digest-cursor"
  cat "$STATE/digest-pending-files" >> "$STATE/digested" 2>/dev/null
  rm -f "$STATE/digest-pending-files" "$STATE/digest-pending-last"
  echo "digest recorded up to log line $(cat "$STATE/digest-cursor")"
}

case ${1:-} in
  run) shift; cmd_run "$@" ;;
  scan) shift; cmd_scan "$@" ;;
  flag) shift; cmd_flag "$@" ;;
  outcomes) shift; cmd_outcomes "$@" ;;
  digest-input) cmd_digest_input ;;
  digest-done) cmd_digest_done ;;
  *) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 2 ;;
esac
