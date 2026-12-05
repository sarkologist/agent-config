#!/usr/bin/env bash
# interview.sh: interview the agent sessions that logged feedback, and hand the results to a digest.
#
#   interview.sh run [--max N] [--reserve PCT] [--dry-run] [--no-pace]
#       For each session named in the feedback log that has not been interviewed yet, most entries
#       first: resume a fork of it (claude -p --resume ID --fork-session --no-session-persistence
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
#   interview.sh digest-input
#       Prints the log entries and interview files that no digest has covered yet, and remembers
#       that point for digest-done.
#   interview.sh digest-done
#       Marks everything the last digest-input printed as covered.
#
# Every session is interviewed once: $STATE/done records it as interviewed or no-transcript (a cloud
# or Codex session, or one whose transcript is gone), or as failed, which is retried once in a
# later run.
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

  # sessions by number of entries, most first; only plain ids (they become file names and arguments)
  local ids id t todo= ntodo=0 nactive=0 nmissing=0
  ids=$(entries | jq -r '.session // empty' | grep -E '^[A-Za-z0-9][A-Za-z0-9_-]*$' | sort | uniq -c | sort -rn | awk '{ print $2 }')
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

cmd_digest_input() {
  local from n f
  from=$(cat "$STATE/digest-cursor" 2>/dev/null); case $from in ''|*[!0-9]*) from=0 ;; esac
  n=$(lines)
  [ "$n" -lt "$from" ] && from=0   # the log was replaced
  printf '%s\n' "$n" > "$STATE/digest-pending"
  touch "$STATE/digested"
  : > "$STATE/digest-pending-files"
  echo "# Log entries $((from + 1))-$n of $LOG"
  [ -f "$LOG" ] && tail -n +$((from + 1)) "$LOG" | head -n $((n - from))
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
  [ -f "$STATE/digest-pending" ] || die "run digest-input first"
  mv -f "$STATE/digest-pending" "$STATE/digest-cursor"
  cat "$STATE/digest-pending-files" >> "$STATE/digested" 2>/dev/null
  rm -f "$STATE/digest-pending-files"
  echo "digest recorded up to log line $(cat "$STATE/digest-cursor")"
}

case ${1:-} in
  run) shift; cmd_run "$@" ;;
  digest-input) cmd_digest_input ;;
  digest-done) cmd_digest_done ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
