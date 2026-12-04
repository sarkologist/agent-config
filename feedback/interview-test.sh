#!/usr/bin/env bash
# interview-test.sh: self-contained tests for interview.sh and claude/hooks/agent-feedback.sh, with
# stand-ins for claude and pace. Works under ${TMPDIR:-/tmp}; exits 1 if any case fails.

HERE=$(cd "$(dirname "$0")" && pwd)
IV=$HERE/interview.sh
FB=$HERE/../claude/hooks/agent-feedback.sh
SH=${INTERVIEW_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/interview-test.XXXXXX") || exit 2

export AGENT_FEEDBACK_LOG=$T/feedback.jsonl AGENT_FEEDBACK_STATE=$T/state CLAUDE_PROJECTS=$T/projects
export CLAUDE_BIN=$T/fake-claude PACE_BIN=$T/fake-pace
unset INTERVIEW_MODEL CLAUDE_CODE_SESSION_ID AGENT_FEEDBACK_SESSION AGENT_FEEDBACK_CWD AGENT_FEEDBACK_COMMAND

# fake claude: records its arguments, cwd and PACE_JOB; answers, or fails if $T/claude-fails exists
cat > "$T/fake-claude" <<EOF
#!/bin/sh
{ echo "CALL cwd=\$(pwd -P) job=\$PACE_JOB"; for a in "\$@"; do printf 'ARG[%s]\n' "\$a"; done; echo "STDIN:"; cat; } >> "$T/claude-calls"
# like claude, --tools takes every following word up to the next option: a prompt after it is swallowed
seen=0; for a in "\$@"; do
  case \$seen in
    1) seen=2 ;;
    2) case \$a in -*) seen=0 ;; *) echo "prompt swallowed by --tools" >&2; exit 1 ;; esac ;;
    *) [ "\$a" = --tools ] && seen=1 ;;
  esac
done
[ -f "$T/claude-fails" ] && { echo "boom" >&2; exit 1; }
echo "ANSWER from the fork"
EOF
# fake pace: records calls; refuses a reservation if $T/pace-refuses exists
cat > "$T/fake-pace" <<EOF
#!/bin/sh
echo "\$*" >> "$T/pace-calls"
[ "\$1" = reserve ] && [ -f "$T/pace-refuses" ] && { echo "DENIED" >&2; exit 1; }
exit 0
EOF
chmod +x "$T/fake-claude" "$T/fake-pace"

PASS=0 FAIL=0
check() {  # check <desc> <command...>
  if "${@:2}"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi
}
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
hasnt() { ! grep -qF -- "$2" "$1" 2>/dev/null; }
fb() { (cd "$T" && "$SH" "$FB" "$@"); }
transcript() {  # transcript ID old|fresh
  mkdir -p "$T/projects/-proj"
  echo '{}' > "$T/projects/-proj/$1.jsonl"
  [ "$2" = old ] && touch -t 202001010000 "$T/projects/-proj/$1.jsonl"
}

echo "== agent-feedback.sh"
out=$(AGENT_FEEDBACK_SESSION=s1 fb rule "AGENTS.md: stage explicit paths" "had to list 40 files" "allow a pathspec file")
check "logs and says so" [ "$out" = logged ]
check "entry has kind, subject, note, suggestion, session, cwd" \
  [ "$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq -r '[.kind, .subject, .note, .suggestion, .session, .cwd] | join("|")')" \
    = "rule|AGENTS.md: stage explicit paths|had to list 40 files|allow a pathspec file|s1|$T" ]
out=$(AGENT_FEEDBACK_SESSION=s0 fb rule s "set-url https://x-access-token:ghp_abcdefghijklmnop1234@github.com/a/b; api_key=XYZ987 password: hunter2 sk-ant-api03-aaaaaaaaaaaa")
red=$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq -r .note)
check "credentials are redacted" sh -c "case \"\$1\" in *ghp_*|*XYZ987*|*hunter2*|*api03*|*x-access-token*) false ;; *://REDACTED@*api_key=REDACTED*) true ;; *) false ;; esac" _ "$red"
fb rule s '{"token": "abc123x"} password='"'"'hunter2'"'"' AWS_SECRET_ACCESS_KEY=wJalrXU Bearer eyJhbGciOi1234 --password hunter4 -u admin:s3cretpw https://u:p@ss@host/x' >/dev/null
red=$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq -r .note)
check "quoted, flag, Bearer and -u credentials are redacted" sh -c "case \"\$1\" in *abc123x*|*hunter*|*wJalr*|*eyJ*|*s3cret*|*ss@host*) false ;; *) true ;; esac" _ "$red"
fb rule s "task-runner-fix risk-assessment ask-before-merge secret-scanning" >/dev/null
check "ordinary words are left alone" [ "$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq -r .note)" = "task-runner-fix risk-assessment ask-before-merge secret-scanning" ]
sed -i.bak '$d' "$AGENT_FEEDBACK_LOG" && sed -i.bak '$d' "$AGENT_FEEDBACK_LOG" && rm -f "$AGENT_FEEDBACK_LOG.bak"
check "the log is readable by its owner only" sh -c "ls -l '$AGENT_FEEDBACK_LOG' | grep -q '^-rw-------'"
sed -i.bak '$d' "$AGENT_FEEDBACK_LOG" && rm -f "$AGENT_FEEDBACK_LOG.bak"
check "no command field unless a hook sets it" [ "$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq 'has("command")')" = false ]
out=$(CLAUDE_CODE_SESSION_ID=s1 fb harness "Bash tool" "cd does not persist" 2>&1)
check "session falls back to CLAUDE_CODE_SESSION_ID; suggestion optional" \
  [ "$out|$(tail -n 1 "$AGENT_FEEDBACK_LOG" | jq -r '.session + "|" + .suggestion')" = "logged|s1|" ]
check "rejects an unknown kind" sh -c "! '$SH' '$FB' opinion a b 2>/dev/null"
check "rejects too few arguments" sh -c "! '$SH' '$FB' rule a 2>/dev/null"
check "fails, and says so, when the log cannot be written" \
  sh -c "out=\$(AGENT_FEEDBACK_LOG=/dev/null/x '$SH' '$FB' rule a b 2>&1); [ \$? = 1 ] && case \$out in *'not logged'*) true ;; *) false ;; esac"

# the log: s1 (2 entries, transcript old), s2 (fresh transcript: still active), s3 (no transcript),
# one entry without a session, one with an unsafe id, one malformed line
AGENT_FEEDBACK_SESSION=s2 fb harness "x" "s2 note" >/dev/null
AGENT_FEEDBACK_SESSION=s3 fb rule "y" "s3 note" >/dev/null
fb rule "z" "no session" >/dev/null
AGENT_FEEDBACK_SESSION=../evil fb rule "w" "unsafe" >/dev/null
echo 'not json {' >> "$AGENT_FEEDBACK_LOG"
transcript s1 old; transcript s2 fresh

echo "== run --dry-run"
out=$("$SH" "$IV" run --dry-run)
check "counts sessions by state" has <(echo "$out") "to interview: 1; still active: 1; no transcript: 1; entries without a session: 1"
check "names the session it would interview" has <(echo "$out") "would interview s1"
check "books nothing, runs nothing, marks nothing" \
  [ ! -e "$T/pace-calls" -a ! -e "$T/claude-calls" -a ! -s "$T/state/done" ]

echo "== run"
out=$("$SH" "$IV" run 2>&1)
f=$(ls "$T"/state/interviews/*/s1-*.md 2>/dev/null)
check "interviews s1 into a file" [ -n "$f" ]
check "the file holds the answer and the entries summary" sh -c "grep -q 'ANSWER from the fork' '$f' && grep -q '1 rule: AGENTS.md: stage explicit paths' '$f'"
check "claude resumed a fork, unsaved, without tools or MCP servers" \
  sh -c "tr '\n' ' ' < '$T/claude-calls' | grep -qF 'ARG[-p] ARG[--resume] ARG[s1] ARG[--fork-session] ARG[--no-session-persistence] ARG[--strict-mcp-config] ARG[--tools] ARG[] STDIN:'"
check "ran in the state folder under the pace job" has "$T/claude-calls" "CALL cwd=$(cd "$T/state" && pwd -P) job=agent-feedback-interviews"
check "the prompt, on stdin, carries the questions and s1's entries only" \
  sh -c "sed -n '/^STDIN:/,\$p' '$T/claude-calls' > '$T/stdin' && grep -qF '## Harness' '$T/stdin' && grep -qF 'had to list 40 files' '$T/stdin' && ! grep -qF 's2 note' '$T/stdin'"
rm -f "$T/claude-calls"; AGENT_FEEDBACK_SESSION=s7 fb rule r "s7 note" >/dev/null; transcript s7 old
INTERVIEW_MODEL=haiku "$SH" "$IV" run >/dev/null 2>&1
check "with a model set, the arguments still end in --tools ''" \
  sh -c "tr '\n' ' ' < '$T/claude-calls' | grep -qF 'ARG[--model] ARG[haiku] ARG[--tools] ARG[] STDIN:' && grep -q '^s7	interviewed' '$T/state/done'"
check "pace was booked and released" sh -c "grep -q '^reserve agent-feedback-interviews 5 ' '$T/pace-calls' && grep -q '^release agent-feedback-interviews' '$T/pace-calls'"
check "done records s1 interviewed and s3 without transcript" \
  sh -c "grep -q '^s1	interviewed	' '$T/state/done' && grep -q '^s3	no-transcript	' '$T/state/done' && ! grep -q '^s2	' '$T/state/done'"
check "the unsafe id is never used" hasnt "$T/state/done" "evil"
AGENT_FEEDBACK_SESSION=-x fb rule r "dash id" >/dev/null; transcript -x old
"$SH" "$IV" run >/dev/null 2>&1
check "an id starting with - is never used" sh -c "! grep -q '^-x' '$T/state/done' && ! grep -qF 'ARG[-x]' '$T/claude-calls'"

echo "== run again"
rm -f "$T/claude-calls"
out=$("$SH" "$IV" run 2>&1)
check "nothing left to interview; claude not called" sh -c "echo \"\$1\" | grep -q 'to interview: 0' && [ ! -e '$T/claude-calls' ]" _ "$out"

echo "== --max, failure, refusal"
for s in s4 s5; do AGENT_FEEDBACK_SESSION=$s fb rule r "$s note" >/dev/null; transcript $s old; done
touch "$T/pace-refuses"
"$SH" "$IV" run >/dev/null 2>&1; rc=$?
check "pace refusing stops the run before any interview" sh -c "[ $rc = 2 ] && [ ! -e '$T/claude-calls' ] && ! grep -q '^s[45]	' '$T/state/done'"
rm -f "$T/pace-refuses"; touch "$T/claude-fails"
"$SH" "$IV" run --max 1 >/dev/null 2>&1
check "--max 1 interviews one session" [ "$(grep -c '^CALL' "$T/claude-calls")" = 1 ]
check "a failed interview is marked failed with its output" \
  sh -c "grep -qE '^s[45]	failed	' '$T/state/done' && grep -l 'Interview failed (exit 1)' '$T'/state/interviews/*/s[45]-*.md | grep -q . && grep -q boom '$T'/state/interviews/*/s[45]-*.md && ! ls '$T'/state/interviews/*/*.part '$T'/state/interviews/*/*.tmp >/dev/null 2>&1"
"$SH" "$IV" run --max 5 >/dev/null 2>&1
check "a failed session is retried once" [ "$(grep -cE '^s[45]	failed' "$T/state/done")" = 3 ]
rm -f "$T/claude-fails" "$T/claude-calls"
"$SH" "$IV" run --max 5 >/dev/null 2>&1
check "after two failures a session is not retried; after one it is" \
  sh -c "[ \$(grep -c '^CALL' '$T/claude-calls') = 1 ] && [ \$(grep -cE '^s[45]	interviewed' '$T/state/done') = 1 ]"
AGENT_FEEDBACK_SESSION=s8 fb rule r "s8 note" >/dev/null; transcript s8 old
out=$(PACE_BIN=$T/no-such-pace "$SH" "$IV" run 2>&1); rc=$?
check "missing pace stops the run" sh -c "[ $rc = 2 ] && echo \"\$1\" | grep -q 'pace not found' && ! grep -q '^s8	' '$T/state/done'" _ "$out"
PACE_BIN=$T/no-such-pace "$SH" "$IV" run --no-pace >/dev/null 2>&1
check "--no-pace runs without a booking" grep -q '^s8	interviewed' "$T/state/done"
check "--reserve must be a number" sh -c "! '$SH' '$IV' run --reserve lots 2>/dev/null && ! '$SH' '$IV' run --reserve 1.2.3 2>/dev/null"
check "INTERVIEW_MIN_AGE_MIN must be a number" sh -c "! INTERVIEW_MIN_AGE_MIN=soon '$SH' '$IV' run --dry-run 2>/dev/null"

echo "== digest"
out=$("$SH" "$IV" digest-input)
check "first digest shows every log line and every interview" \
  sh -c "echo \"\$1\" | grep -q 'Log entries 1-$(wc -l < "$AGENT_FEEDBACK_LOG" | tr -d ' ')' && [ \$(echo \"\$1\" | grep -c '^## .*/interviews/') = $(ls "$T"/state/interviews/*/*.md | wc -l | tr -d ' ') ]" _ "$out"
"$SH" "$IV" digest-done >/dev/null
AGENT_FEEDBACK_SESSION=s6 fb harness h "after the digest" >/dev/null
out=$("$SH" "$IV" digest-input)
check "next digest shows only what came after" \
  sh -c "echo \"\$1\" | grep -q 'after the digest' && ! echo \"\$1\" | grep -q 'had to list' && ! echo \"\$1\" | grep -q '^## '" _ "$out"
"$SH" "$IV" digest-done >/dev/null
check "digest-done without digest-input refuses" sh -c "! '$SH' '$IV' digest-done 2>/dev/null"

echo "== $PASS passed, $FAIL failed"
rm -rf "$T"
[ $FAIL = 0 ]
