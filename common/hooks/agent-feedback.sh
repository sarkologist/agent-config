#!/usr/bin/env bash
# agent-feedback.sh: append one line of agent feedback to the feedback log.
#
#   bash ~/.claude/hooks/agent-feedback.sh <rule|harness> "<which rule or part>" "<what happened>" ["<what would help>"]
#
# Kinds:
#   rule     a rule was unclear, conflicted with another rule or with the task, or you worked around it
#   harness  a hook, tool, prompt, app behaviour, or missing context or check cost you effort
#   denial   written by git-policy.sh and checkout-lease.sh when they refuse a tool call
#   signal   written by agent-config's feedback/interview.sh: friction a transcript scan found (the
#            user interrupting, rejecting a tool call or correcting the agent; failed tool calls)
#
# Log: $AGENT_FEEDBACK_LOG (default ~/.claude/state/agent-feedback.jsonl), one JSON object a line:
#   {ts, kind, subject, note, suggestion, command?, session, agent, cwd}
# session: $AGENT_FEEDBACK_SESSION, else $CLAUDE_CODE_SESSION_ID or $CODEX_THREAD_ID. cwd: $AGENT_FEEDBACK_CWD, else $PWD.
# command: $AGENT_FEEDBACK_COMMAND, set by the hooks to the refused command or path.
# Credentials (in URLs, key=value, --password VALUE, -u user:pass, Bearer, JWTs, known token
# prefixes) are replaced by REDACTED, and the log is readable by its owner only; still, the log is private: never paste raw
# entries anywhere public.
# feedback/interview.sh in agent-config reads the log and interviews the sessions it names.
#
# Prints "logged" and exits 0, or prints why not and exits 1 (then mention the feedback in your reply).

LOG=${AGENT_FEEDBACK_LOG:-$HOME/.claude/state/agent-feedback.jsonl}

usage() { echo "usage: agent-feedback.sh <rule|harness> \"<which rule or part>\" \"<what happened>\" [\"<what would help>\"]" >&2; exit 1; }

[ $# -ge 3 ] || usage
case $1 in rule|harness|denial|signal) ;; *) usage ;; esac
command -v jq >/dev/null 2>&1 || { echo "agent-feedback: jq not found; not logged" >&2; exit 1; }

# red: the redactions, in order: URL credentials (up to the last @ before the path), key=value and
# "key": "value" secrets whose key contains token/password/secret/api key/access key, the same as
# --flag value, curl -u user:pass, Bearer/Basic credentials, JWTs, and known token prefixes.
read -r -d '' PROG <<'JQ'
def red:
  gsub("://[^/\\s]+@"; "://REDACTED@")
  | gsub("(?<k>[A-Za-z0-9_-]*(token|password|passwd|secret|api[_-]?key|access[_-]?key)[A-Za-z0-9_-]*[\"']?\\s*[=:]\\s*[\"']?)[^\\s&\"',;}]+"; "\(.k)REDACTED"; "i")
  | gsub("(?<k>--(password|passwd|token|secret|api[_-]?key)\\s+)[^\\s-]\\S*"; "\(.k)REDACTED"; "i")
  | gsub("(?<k>(^|\\s)-u\\s*[^\\s:]+:)\\S+"; "\(.k)REDACTED")
  | gsub("(?<k>(bearer|basic)\\s+)[A-Za-z0-9._~+/=-]{6,}"; "\(.k)REDACTED"; "i")
  | gsub("eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"; "REDACTED")
  | gsub("(?<![A-Za-z0-9])(gh[pousr]_|github_pat_|xox[abprs]-|sk-|AKIA|AIza)[A-Za-z0-9_-]{8,}"; "REDACTED");
{ts: $ts, kind: $kind, subject: ($subject | red)[0:300], note: ($note | red)[0:1500],
 suggestion: ($suggestion | red)[0:1000]}
+ (if $command == "" then {} else {command: ($command | red)[0:500]} end)
+ {session: $session, agent: $agent, cwd: $cwd}
JQ

line=$(jq -nc \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg kind "$1" --arg subject "$2" --arg note "$3" \
  --arg suggestion "${4:-}" --arg command "${AGENT_FEEDBACK_COMMAND:-}" \
  --arg session "${AGENT_FEEDBACK_SESSION:-${CLAUDE_CODE_SESSION_ID:-${CODEX_THREAD_ID:-}}}" \
  --arg agent "${AI_AGENT:-}" --arg cwd "${AGENT_FEEDBACK_CWD:-$PWD}" "$PROG") \
  || { echo "agent-feedback: could not build the entry; not logged" >&2; exit 1; }

umask 077
mkdir -p "$(dirname "$LOG")" 2>/dev/null
printf '%s\n' "$line" >> "$LOG" 2>/dev/null || { echo "agent-feedback: cannot write $LOG; not logged" >&2; exit 1; }
echo logged
