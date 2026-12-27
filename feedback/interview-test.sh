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
unset CODEX_THREAD_ID INTERVIEW_MODEL CLAUDE_CODE_SESSION_ID AGENT_FEEDBACK_SESSION AGENT_FEEDBACK_CWD AGENT_FEEDBACK_COMMAND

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
CODEX_THREAD_ID=thread AGENT_FEEDBACK_LOG=$T/codex fb harness x y >/dev/null
check "feedback uses the Codex thread" [ "$(jq -r .session "$T/codex")" = thread ]
CODEX_THREAD_ID=thread AGENT_FEEDBACK_SESSION=override AGENT_FEEDBACK_LOG=$T/override fb rule x y >/dev/null
check "explicit session still wins" [ "$(jq -r .session "$T/override")" = override ]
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
check "with no digest yet, says so" sh -c "echo \"\$1\" | grep -qx '# Open items: none, no digest yet'" _ "$out"
check "first digest shows every log line and every interview" \
  sh -c "echo \"\$1\" | grep -q 'Log entries 1-$(wc -l < "$AGENT_FEEDBACK_LOG" | tr -d ' ')' && [ \$(echo \"\$1\" | grep -c '^## .*/interviews/') = $(ls "$T"/state/interviews/*/*.md | wc -l | tr -d ' ') ]" _ "$out"
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null); rc=$?
check "digest-done refuses while there is no digest, saying so, and records nothing" \
  sh -c "[ $rc != 0 ] && echo \"\$1\" | grep -q 'no digest in' && [ -f '$T/state/digest-pending' ] && [ ! -f '$T/state/digest-cursor' ] && [ ! -s '$T/state/digested' ]" _ "$err"
mkdir -p "$T/state/digests"
printf 'not a digest\n' > "$T/state/digests/notes.md"
printf '# Digest\n\n## Groups\nx\n' > "$T/state/digests/2026-01-04.md"
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null)
check "digest-done warns when the digest has no Open list" sh -c "echo \"\$1\" | grep -q 'has no \"## Open\" list'" _ "$err"
out=$("$SH" "$IV" digest-input)
check "a digest without an Open list is named, and other .md files are not digests" sh -c "echo \"\$1\" | grep -q '2026-01-04.md has no'" _ "$out"
cur=$(cat "$T/state/digest-cursor"); dig=$(cksum < "$T/state/digested")
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null); rc=$?
check "digest-done refuses, naming the digest and recording nothing, when no digest was written since" \
  sh -c "[ $rc != 0 ] && echo \"\$1\" | grep -q '2026-01-04.md, is unchanged' && [ -f '$T/state/digest-pending' ] && [ \"\$(cat '$T/state/digest-cursor')\" = '$cur' ] && [ \"\$(cksum < '$T/state/digested')\" = '$dig' ]" _ "$err"
printf '# Digest\n\n## Open questions\n- a question\n\n## Groups\n- g\n\n## Open\n- item one: waits on merge\n- item two\n\n## Notes\nnot open\n' > "$T/state/digests/2026-01-11.md"
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null); rc=$?
check "digest-done succeeds quietly for a new digest with an Open list" [ "$rc" = 0 ] && [ -z "$err" ]
AGENT_FEEDBACK_SESSION=s6 fb harness h "after the digest" >/dev/null
out=$("$SH" "$IV" digest-input)
check "the latest digest's Open list is printed, not a heading that starts with Open, and nothing after it" \
  sh -c "echo \"\$1\" | grep -q '^# Open items from .*2026-01-11.md' && echo \"\$1\" | grep -qx -- '- item two' && ! echo \"\$1\" | grep -q 'a question' && ! echo \"\$1\" | grep -q 'not open'" _ "$out"
check "next digest shows only what came after" \
  sh -c "echo \"\$1\" | grep -q 'after the digest' && ! echo \"\$1\" | grep -q 'had to list' && ! echo \"\$1\" | grep -q '^## '" _ "$out"
printf '# Digest\n\n## Open questions\n- q\n' > "$T/state/digests/2026-01-11.md"
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null); rc=$?
check "a digest rewritten under the same name counts as new; Open questions is not an Open list" \
  sh -c "[ $rc = 0 ] && echo \"\$1\" | grep -q 'has no \"## Open\" list'" _ "$err"
out=$("$SH" "$IV" digest-input 2>&1)
check "no new log lines: says so, no head error" sh -c "echo \"\$1\" | grep -q 'Log entries: none new' && ! echo \"\$1\" | grep -q 'illegal'" _ "$out"
printf '# Digest\r\n\r\n## Open\r\n- crlf item\r\n## Notes\r\nx\r\n' > "$T/state/digests/2026-01-18.md"
"$SH" "$IV" digest-done >/dev/null 2>&1
out=$("$SH" "$IV" digest-input 2>&1)
check "a digest with CRLF line endings still shows its Open list" sh -c "echo \"\$1\" | grep -q '^- crlf item'" _ "$out"
rm -f "$T/state/digest-pending-last"
err=$("$SH" "$IV" digest-done 2>&1 >/dev/null); rc=$?
check "without digest-input's record, digest-done goes ahead and says it cannot tell" \
  sh -c "[ $rc = 0 ] && echo \"\$1\" | grep -q 'cannot tell'" _ "$err"
check "digest-done without digest-input refuses" sh -c "! '$SH' '$IV' digest-done 2>/dev/null"

echo "== scan"
P=$T/projects/-proj
hours_ago() { perl -e '$t = time - 3600 * shift; utime $t, $t, @ARGV' "$@"; }
scan() { "$SH" "$IV" scan 2>&1 | sed -n 's/.*user messages: //p'; }   # prints the scan file
cat > "$P/sc1.jsonl" <<'EOF'
{"type":"user","cwd":"/work/a","message":{"content":"please fix the bug"}}
{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"err1"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"err2"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"err2b"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"err2c"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":[{"type":"text","text":"err3"}]}]}}
{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}
{"type":"user","message":{"content":"no, I said the other file"}}
{"type":"user","isMeta":true,"message":{"content":"meta stuff"}}
{"type":"user","message":{"content":"<command-name>/x</command-name>"}}
{"type":"user","message":{"content":"<!-- reply --> quoted reply"}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"The user doesn't want to proceed with this tool use. The tool use was rejected. To tell you how to proceed, the user said:\nuse the worktree"}]}}
{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}
{"type":"user","isSidechain":true,"message":{"content":"sidechain text"}}
{"type":"user","message":{"content":"Task (from the session that started this one): a brief"}}
not json {
EOF
printf '%s\n' '{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}' > "$P/sc2.jsonl"
cp "$P/sc2.jsonl" "$P/sc3.jsonl"
hours_ago 2 "$P/sc1.jsonl"; touch -t 202001010000 "$P/sc3.jsonl"   # sc2 is active, sc3 too old
n0=$(wc -l < "$AGENT_FEEDBACK_LOG")
out=$("$SH" "$IV" scan 2>&1)
sig() { tail -n +$((n0 + 1)) "$AGENT_FEEDBACK_LOG" | jq -r --arg s "$1" 'select(.kind == "signal" and .subject == $s) | "\(.session)|\(.cwd)|\(.note)"'; }
check "scans the old enough, recent transcript only" has <(echo "$out") "scanned: 1 transcripts; still active: 2; signals logged: 3"
check "logs one interrupt, with what the user typed next" \
  [ "$(sig "interrupted by the user")" = 'sc1|/work/a|1 since the last scan; what the user typed next: "no, I said the other file"' ]
check "logs the rejected tool call with the user's reason" \
  [ "$(sig "tool call rejected by the user")" = 'sc1|/work/a|1 since the last scan; what the user typed next: "use the worktree"' ]
check "logs the run of failed tool calls" [ "$(sig "failed tool calls in a row")" = 'sc1|/work/a|longest run since the last scan: 5 (hook refusals included)' ]
f=$(ls "$T"/state/scans/*.md)
check "writes what the user typed, by session" sh -c "grep -qx '## sc1' '$f' && grep -qx -- '- please fix the bug' '$f' && grep -qx -- '- <!-- reply --> quoted reply' '$f'"
check "leaves out meta, tags, sidechains, briefs and interrupt markers" \
  sh -c "! grep -qE 'meta stuff|command-name|sidechain|Task \\(from|Request interrupted|sc2|sc3' '$f'"
check "the scan file is readable by its owner only" sh -c "ls -l '$f' | grep -q '^-rw-------'"
n0=$(wc -l < "$AGENT_FEEDBACK_LOG")
out=$("$SH" "$IV" scan 2>&1)
check "a second scan reads nothing it has read" sh -c "echo \"\$1\" | grep -q 'scanned: 0 transcripts' && [ $(wc -l < "$AGENT_FEEDBACK_LOG") = $n0 ]" _ "$out"
printf '%s\n' '{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}' \
  '{"type":"user","message":{"content":"later words"}}' >> "$P/sc1.jsonl"
hours_ago 2 "$P/sc1.jsonl"
f=$(scan)
check "a later scan reads only the new lines" \
  sh -c "[ \"\$(tail -n +$((n0 + 1)) '$AGENT_FEEDBACK_LOG' | jq -r .note)\" = '1 since the last scan; what the user typed next: \"later words\"' ] && grep -qx -- '- later words' '$f' && ! grep -q 'please fix' '$f'"
check "--days must be a number" sh -c "! '$SH' '$IV' scan --days week 2>/dev/null"

echo "== flag"
out=$("$SH" "$IV" flag sc1 "wanted the summary first" 2>&1)
check "flag logs a user correction with the session's cwd" \
  sh -c "[ \"\$1\" = 'flagged sc1' ] && [ \"\$(tail -n 1 '$AGENT_FEEDBACK_LOG' | jq -r '[.kind, .subject, .session, .cwd, .note] | join(\"|\")')\" = 'signal|user correction|sc1|/work/a|wanted the summary first' ]" _ "$out"
check "flag refuses a session without a transcript, an unsafe id, or no note" \
  sh -c "! '$SH' '$IV' flag nosuch x 2>/dev/null && ! '$SH' '$IV' flag ../x x 2>/dev/null && ! '$SH' '$IV' flag sc1 2>/dev/null"
out=$("$SH" "$IV" run --dry-run)
check "a flagged session waits for an interview" has <(echo "$out") "would interview sc1"
for i in 1 2 3 4 5 6 7 8; do AGENT_FEEDBACK_SESSION=many fb harness h "n$i" >/dev/null; done; transcript many old
out=$("$SH" "$IV" run --dry-run --max 1)
check "a flagged session is interviewed before one with more entries" has <(echo "$out") "would interview sc1"
out=$("$SH" "$IV" flag s1 "late correction" 2>&1)
check "flagging an interviewed session says it will not be interviewed again" has <(echo "$out") "interviewed before"

echo "== scan edge cases"
e='{"type":"user","sessionId":"sc4","message":{"content":[{"type":"tool_result","is_error":true,"content":"e"}]}}'
k='{"type":"user","sessionId":"sc4","message":{"content":[{"type":"tool_result","content":"fine"}]}}'
{ echo '{"type":"user","sessionId":"parent","cwd":"/work/p","message":{"content":"copied from the parent"}}'
  echo '{"type":"user","sessionId":"parent","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}'
  echo "$e"; echo "$e"; echo "$e"; echo "$k"; echo "$e"; echo "$e"; echo "$e"; echo "$e"
  echo '{"type":"user","sessionId":"sc4","message":{"content":[{"type":"tool_result","content":"a file quoting: The user doesn'"'"'t want to proceed with this tool use. the user said: SECRET"}]}}'
  echo '{"type":"user","sessionId":"sc4","message":{"content":"how does [Request interrupted by user] get written?"}}'
  echo '{"type":"user","sessionId":"sc4","message":{"content":[{"type":"tool_result","is_error":true,"content":"The user doesn'"'"'t want to proceed with this tool use. The tool use was rejected."}]}}'
  echo '{"type":"user","sessionId":"sc4","message":{"content":"try the other approach"}}'
} > "$P/sc4.jsonl"
hours_ago 2 "$P/sc4.jsonl"
transcript parent old   # the parent's own transcript exists, so its copied lines are its own
n0=$(wc -l < "$AGENT_FEEDBACK_LOG")
f=$(scan)
check "a success ends a run of failures; a run of 4 logs nothing" [ -z "$(sig "failed tool calls in a row")" ]
check "a rejection without a reason shows what the user typed next" \
  [ "$(sig "tool call rejected by the user")" = 'sc4|/work/p|1 since the last scan; what the user typed next: "try the other approach"' ]
check "the rejection phrase inside a tool's output is not a rejection" sh -c "! grep -q SECRET '$AGENT_FEEDBACK_LOG'"
check "lines copied from a parent session are left to the parent" \
  sh -c "[ -z \"\$1\" ] && ! grep -q 'copied from the parent' '$f'" _ "$(sig "interrupted by the user")"
check "a message that mentions the interrupt marker is what the user typed" grep -qF -- '- how does [Request interrupted by user] get written?' "$f"
printf '%s\n' '{"type":"user","message":{"content":"a fresh start"}}' > "$P/sc4.jsonl"; hours_ago 2 "$P/sc4.jsonl"
f=$(scan)
check "a shorter, replaced transcript is read from the start; no cwd is unknown" \
  sh -c "grep -qx -- '- a fresh start' '$f' && grep -qx -- '- cwd: unknown' '$f'"
r='{"type":"user","sessionId":"sc5","message":{"content":[{"type":"tool_result","is_error":true,"content":"The user doesn'"'"'t want to proceed with this tool use."}]}}'
e5='{"type":"user","sessionId":"sc5","message":{"content":[{"type":"tool_result","is_error":true,"content":"e"}]}}'
day_ago=$(jq -n -r 'now - 86400 | todate')
{ echo '{"type":"user","sessionId":"sc5","timestamp":"2020-01-01T00:00:00.000Z","message":{"content":"a message from long ago"}}'
  echo '{"type":"user","sessionId":"sc5","timestamp":"'"$day_ago"'","message":{"content":"a message from yesterday"}}'
  echo '{"type":"user","sessionId":"gone","cwd":"/work/g","message":{"content":"copied from a parent with no transcript"}}'
  echo '{"type":"user","sessionId":"sc5","isCompactSummary":true,"message":{"content":"This session is being continued"}}'
  echo '{"type":"attachment","sessionId":"sc5","attachment":{"type":"queued_command","origin":{"kind":"human"},"prompt":"typed while you worked"}}'
  echo '{"type":"attachment","sessionId":"sc5","attachment":{"type":"queued_command","origin":{"kind":"human"},"prompt":[{"type":"text","text":"typed as blocks"}]}}'
  echo '{"type":"attachment","sessionId":"sc5","attachment":{"type":"queued_command","origin":{"kind":"peer"},"prompt":"from another agent"}}'
  echo "$e5"; echo "$e5"; echo "$e5"; echo "$r"; echo "$e5"; echo "$e5"; echo "$e5"
} > "$P/sc5.jsonl"
hours_ago 2 "$P/sc5.jsonl"
n0=$(wc -l < "$AGENT_FEEDBACK_LOG")
f=$(scan)
check "lines copied from a parent without a transcript are kept" grep -qx -- '- copied from a parent with no transcript' "$f"
check "what the user typed while the agent worked is read; other agents' messages are not" \
  sh -c "grep -qx -- '- typed while you worked' '$f' && grep -qx -- '- typed as blocks' '$f' && ! grep -q 'from another agent' '$f'"
check "in a new transcript, lines older than the window are left out, recent ones kept" \
  sh -c "! grep -q 'from long ago' '$f' && grep -qx -- '- a message from yesterday' '$f'"
check "compaction summaries are left out" sh -c "! grep -q 'being continued' '$f'"
check "a rejection ends a run of failures" [ -z "$(sig "failed tool calls in a row")" ]
printf '%s\n' '{"type":"user","message":{"content":"one more"}}' >> "$P/sc5.jsonl"; hours_ago 2 "$P/sc5.jsonl"
cp "$T/state/scanned" "$T/scanned-before"; cp "$T/state/last-scan" "$T/last-before"
out=$(AGENT_FEEDBACK_LOG=/dev/null/x "$SH" "$IV" scan 2>&1); rc=$?
check "a scan whose signals cannot be logged fails and marks nothing read" \
  sh -c "[ $rc = 2 ] && echo \"\$1\" | grep -q 'nothing marked read' && cmp -s '$T/scanned-before' '$T/state/scanned' && cmp -s '$T/last-before' '$T/state/last-scan'" _ "$out"
mkdir "$T/state/scan.lock"
check "a second scan at once refuses" sh -c "! '$SH' '$IV' scan 2>/dev/null"
rmdir "$T/state/scan.lock"
check "the next scan reads what the failed one did not" grep -qx -- '- one more' "$(scan)"
printf '%s\n' '{"ts":"t","kind":"rule","subject":"x","note":"y","session":"abc def","cwd":"/"}' >> "$AGENT_FEEDBACK_LOG"; transcript abc old
for i in 1 2 3; do AGENT_FEEDBACK_SESSION=sc4 fb harness h "sc4 n$i" >/dev/null; done
"$SH" "$IV" flag parent "a correction" >/dev/null
out=$("$SH" "$IV" run --dry-run --max 2)
check "a correction outranks a rejection with more entries" sh -c "echo \"\$1\" | grep -q 'would interview parent' && ! echo \"\$1\" | grep -q 'would interview sc4'" _ "$out"
out=$("$SH" "$IV" run --dry-run --max 50 | grep 'would interview' | sed 's/ (.*//')
check "a rejection outranks a session with a few more ordinary entries" \
  sh -c "[ \$(echo \"\$1\" | grep -n 'interview sc4\$' | cut -d: -f1) -lt \$(echo \"\$1\" | grep -n 'interview many\$' | cut -d: -f1) ]" _ "$out"
old=$(jq -n -r 'now - 10 * 86400 | todate')
printf '%s\n' '{"type":"user","timestamp":"'"$old"'","message":{"content":"old line in a seen transcript"}}' >> "$P/sc5.jsonl"; hours_ago 2 "$P/sc5.jsonl"
printf '%s\n' '{"type":"user","timestamp":"'"$(jq -n -r 'now - 15 * 86400 | todate')"'","message":{"content":"too old even for the kept cutoff"}}' \
  '{"type":"user","timestamp":"'"$old"'","message":{"content":"said while still active"}}' > "$P/sc6.jsonl"
touch "$P/sc1.jsonl"   # seen before, active now
"$SH" "$IV" scan >/dev/null 2>&1
check "a seen transcript that is active keeps its place" sh -c "[ \$(awk -F'\t' '\$1 == \"sc1\" { n = \$2 } END { print n }' '$T/state/scanned') -gt 0 ]"
check "a new transcript skipped as active keeps this scan's cutoff" grep -qE '^sc6	0	[0-9]+$' "$T/state/scanned"
# move sc6's kept cutoff back 12 days: the next scan must use it, so the 10-day-old line is read
printf 'sc6\t0\t%s\n' "$(jq -n 'now - 12 * 86400 | floor')" >> "$T/state/scanned"
hours_ago 2 "$P/sc6.jsonl" "$P/sc1.jsonl"; "$SH" "$IV" scan >/dev/null 2>&1
check "a transcript already seen is read from where the last scan stopped, however old" sh -c "cat '$T'/state/scans/*.md | grep -qx -- '- old line in a seen transcript'"
check "a transcript skipped as active is read from its kept cutoff once it is not" \
  sh -c "cat '$T'/state/scans/*.md | grep -qx -- '- said while still active' && ! cat '$T'/state/scans/*.md | grep -q 'too old even'"
jq -n -r 'now - 20 * 86400 | floor' > "$T/state/last-scan"
printf '%s\n' '{"type":"user","timestamp":"'"$(jq -n -r 'now - 12 * 86400 | todate')"'","message":{"content":"from before a missed scan"}}' > "$P/sc7.jsonl"; hours_ago 288 "$P/sc7.jsonl"
check "after a missed scan, a transcript last changed before the window is read back to the last scan" grep -qx -- '- from before a missed scan' "$(scan)"
check "a complete scan records when it started" sh -c "[ \$(cat '$T/state/last-scan') -gt \$(jq -n 'now - 3600 | floor') ]"
check "a session id with a space is never used" sh -c "! '$SH' '$IV' run --dry-run --max 50 | grep -q 'would interview abc'"
check "no scan leaves pending files behind" sh -c "! ls '$T'/state/scans/*.signals '$T'/state/scans/*.scanned '$T'/state/scans/*.outcomes '$T'/state/scans/*.part '$T'/state/outcomes.part >/dev/null 2>&1"

echo "== outcomes"
# a fresh state and projects folder: one transcript over two weeks, log entries in both
O=$T/out; mkdir -p "$O/projects/-p"
OV="AGENT_FEEDBACK_STATE=$O/state AGENT_FEEDBACK_LOG=$O/log.jsonl CLAUDE_PROJECTS=$O/projects"
ov() { env AGENT_FEEDBACK_STATE="$O/state" AGENT_FEEDBACK_LOG="$O/log.jsonl" CLAUDE_PROJECTS="$O/projects" "$SH" "$IV" "$@" 2>&1; }
ts() { jq -n -r --argjson d "$1" 'now - $d * 86400 | floor | todate'; }
monday() { jq -n -r --argjson d "$1" 'now - $d * 86400 | floor | (. / 86400 | floor) as $x | ($x - (($x + 3) % 7)) * 86400 | strftime("%Y-%m-%d")'; }
W1=$(monday 7); W0=$(monday 0)
err='"message":{"content":[{"type":"tool_result","is_error":true,"content":"e"}]}}'
{ echo '{"type":"user","timestamp":"'"$(ts 7)"'","message":{"content":"first ask"}}'
  echo '{"type":"user","timestamp":"'"$(ts 7)"'","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}'
  echo '{"type":"user","timestamp":"'"$(ts 7)"'","message":{"content":"not that"}}'
  echo '{"type":"user","timestamp":"'"$(ts 0)"'","message":{"content":"next ask"}}'
  echo '{"type":"user","timestamp":"'"$(ts 0)"'","message":{"content":[{"type":"tool_result","is_error":true,"content":"The user doesn'"'"'t want to proceed with this tool use. The tool use was rejected."}]}}'
  for i in 1 2 3 4 5 6; do echo '{"type":"user","timestamp":"'"$(ts 0)"'",'"$err"; done
  # questions to the user: last week one wrap_up ask; this week a blocking one, an AskUserQuestion, and
  # three that are not asks (an empty ask, a recap alone, a subagent's AskUserQuestion)
  wu() { echo '{"type":"assistant","timestamp":"'"$(ts $1)"'"'"$3"',"message":{"content":[{"type":"tool_use","name":"mcp__ccd_turn__wrap_up","input":'"$2"'}]}}'; }
  wu 7 '{"recap":"r","ask":"Merge it?"}'
  wu 0 '{"recap":"r","ask":"Which one?","blocked":true}'
  echo '{"type":"assistant","timestamp":"'"$(ts 0)"'","message":{"content":[{"type":"text","text":"q"},{"type":"tool_use","name":"AskUserQuestion","input":{"questions":[]}}]}}'
  wu 0 '{"recap":"r","ask":"  "}'
  wu 0 '{"recap":"r"}'
  echo '{"type":"assistant","isSidechain":true,"timestamp":"'"$(ts 0)"'","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","input":{}}]}}'
} > "$O/projects/-p/o1.jsonl"
echo '{"type":"user","timestamp":"'"$(ts 7)"'","message":{"content":"only last week"}}' > "$O/projects/-p/o2.jsonl"
hours_ago 2 "$O/projects/-p/o1.jsonl" "$O/projects/-p/o2.jsonl"
# refusals in o1 (a session with a transcript here) and one with no session (as from Codex);
# a correction flagged this week for o2, which was last active last week
{ for d in 7 7 0; do echo '{"ts":"'"$(ts $d)"'","kind":"denial","subject":"git-policy rule 5 (destructive)","session":"o1"}'; done
  echo '{"ts":"'"$(ts 0)"'","kind":"denial","subject":"checkout-lease"}'
  echo '{"ts":"'"$(ts 0)"'","kind":"denial","subject":"git-policy rule 3 (blanket-staging)","session":"o2"}'   # o2 typed nothing this week
  echo '{"ts":"'"$(ts 0)"'","kind":"signal","subject":"user correction","note":"x","session":"o2"}'
  echo '{"ts":"'"$(ts 0)"'","kind":"signal","subject":"interrupted by the user","note":"x"}'
  echo '{"ts":"'"$(ts 7)"'","kind":"harness","subject":"h","note":"x"}'
  echo 'not json'
} > "$O/log.jsonl"
ov scan --days 15 >/dev/null
check "a scan keeps per-week counts by session" \
  [ "$(sort "$O/state/outcomes" | tr '\t' ' ')" = "$(printf '%s o1 2 1 0 0 1 0\n%s o1 1 0 1 1 2 2\n%s o2 1 0 0 0 0 0' "$W1" "$W0" "$W1" | sort)" ]
out=$(ov outcomes --weeks 4)
check "the table has a row per week, oldest first, the current one marked" \
  sh -c "echo \"\$1\" | grep -c '^| [0-9]' | grep -qx 4 && echo \"\$1\" | grep '^| [0-9]' | tail -n 1 | grep -q '(so far)'" _ "$out"
check "a week's row: sessions, refusals, interrupts, rejections, friction per 10, a correction in its session's week, runs, reports, asks and blocking asks per 10" \
  has <(echo "$out") "| $W1 | 2 | 2 | 1 | 0 | 15 | 1 | 0 | 0 | 1 | 5 | 0 |"
check "the current week: scan signals not counted twice; refusals outside the week's sessions are apart, out of friction" \
  has <(echo "$out") "| $W0 (so far) | 1 | 1 | 0 | 1 | 20 | 0 | 1 | 2 | 0 | 20 | 20 |"
# a claude -p run, as an eval starts it: its prompt is not something the user typed
{ echo '{"type":"user","entrypoint":"sdk-cli","timestamp":"'"$(ts 0)"'","message":{"content":"prompt of a script"}}'; wu 0 '{"recap":"r","ask":"Go on?"}'; } > "$O/projects/-p/o3.jsonl"
# the same, started from a desktop session: it says claude-desktop, but has no origin
sed 's/"sdk-cli"/"claude-desktop","promptSource":"sdk"/' "$O/projects/-p/o3.jsonl" > "$O/projects/-p/o4.jsonl"
hours_ago 2 "$O/projects/-p/o3.jsonl" "$O/projects/-p/o4.jsonl"; ov scan >/dev/null
check "a claude -p run counts neither as a session nor its questions as asked" \
  has <(ov outcomes --weeks 4) "| $W0 (so far) | 1 | 1 | 0 | 1 | 20 | 0 | 1 | 2 | 0 | 20 | 20 |"
check "its prompt is not listed as typed by the user" sh -c "! grep -rq 'prompt of a script' '$O/state/scans'"
printf '%s\n' '{"type":"user","entrypoint":"claude-desktop","promptSource":"sdk","origin":{"kind":"human"},"message":{"content":"typed in the app"}}' \
  '{"type":"user","entrypoint":"sdk-ts","promptSource":"sdk","message":{"content":"typed in an editor plugin"}}' > "$P/sc8.jsonl"; hours_ago 2 "$P/sc8.jsonl"
out2=$(scan)
check "what the user types in the app or an editor plugin still counts" \
  sh -c "grep -qx -- '- typed in the app' '$out2' && grep -qx -- '- typed in an editor plugin' '$out2'"
check "a week before counts were complete shows ?" has <(echo "$out") "| $(monday 21) | ? | ? | ? | ? | - | 0 | ? | 0 | 0 | - | - |"
check "a fresh state counts from the first Monday after the first scan's cutoff" [ "$(cat "$O/state/outcomes-since")" = "$(jq -n -r 'now - 15 * 86400 | (. / 86400 | ceil) as $d | ($d + ((7 - (($d + 3) % 7)) % 7)) * 86400 | strftime("%Y-%m-%d")')" ]
check "refusals by subject, per week" sh -c "echo \"\$1\" | grep -qF '| git-policy rule 5 (destructive) | 0 | 0 | 2 | 1 |' && echo \"\$1\" | grep -qF '| checkout-lease | 0 | 0 | 0 | 1 |'" _ "$out"
sort "$O/state/outcomes" > "$O/before"; rm "$O/state/outcomes" "$O/state/outcomes-since"
ov outcomes > "$O/early"   # run before the next scan: must not stop that scan from rebuilding
check "with no start date, every week shows ?" sh -c "! grep '^| [0-9]' '$O/early' | grep -qv '| ? |'"
printf 'gone\t5\n' >> "$O/state/scanned"   # read once, transcript since deleted
ov scan >/dev/null
check "with no start date, a scan first rebuilds the counts from the lines earlier scans read" \
  sh -c "sort '$O/state/outcomes' | cmp -s '$O/before' - && [ -s '$O/state/outcomes-since' ]"
rm "$O/state/outcomes" "$O/state/outcomes-since"; ls "$O"/state/scans/*.md | xargs rm -f
touch "$O/state/scans/$(jq -n -r 'now - 3 * 86400 | strftime("%Y-%m-%d-%H%M%S")').md"   # the first scan, named the older way
ov scan >/dev/null
check "counts are complete from the first Monday after the first scan's file less --days" [ "$(cat "$O/state/outcomes-since")" = "$(jq -n -r 'now - 11 * 86400 | floor | (. / 86400 | ceil) as $d | ($d + ((7 - (($d + 3) % 7)) % 7)) * 86400 | strftime("%Y-%m-%d")')" ]
# The 11-day cutoff above can leave last week incomplete late in the week.
# These checks need both fixture weeks to have complete counts.
echo "$W1" > "$O/state/outcomes-since"
# rows kept before asks were counted (6 fields): the table shows no asks for their week, and the
# next scan rebuilds them with asks, keeping the start date
sort "$O/state/outcomes" > "$O/before"; cp "$O/state/outcomes-since" "$O/since-before"
awk -F'\t' -v OFS='\t' '{ NF = 6; print }' "$O/before" > "$O/state/outcomes"
out=$(ov outcomes --weeks 4)
check "rows from before asks were counted show no asks" has <(echo "$out") "| $W1 | 2 | 2 | 1 | 0 | 15 | 1 | 0 | 0 | 1 | - | - |"
# a session read twice in one week, the second time with nothing typed (woken by the app): its asks count
printf '%s\to1\t0\t0\t0\t0\t3\t1\n' "$W1" >> "$O/before"
cp "$O/before" "$O/state/outcomes"
check "asks from a later scan of a session that typed nothing then still count" \
  has <(ov outcomes --weeks 4) "| $W1 | 2 | 2 | 1 | 0 | 15 | 1 | 0 | 0 | 1 | 20 | 5 |"
grep -v "^$W1	o1	0	" "$O/before" > "$O/before.x"; mv "$O/before.x" "$O/before"
awk -F'\t' -v OFS='\t' '{ NF = 6; print }' "$O/before" > "$O/state/outcomes"
ov scan >/dev/null
check "a scan rebuilds rows from before asks were counted" \
  sh -c "sort '$O/state/outcomes' | cmp -s '$O/before' - && cmp -s '$O/since-before' '$O/state/outcomes-since'"
# an older start date and a row from before the last 28 days both outlive the recount
OLD=$(monday 42); echo "$OLD" > "$O/state/outcomes-since"
{ printf '%s\told\t1\t0\t0\t0\n' "$OLD"; awk -F'\t' -v OFS='\t' '{ NF = 6; print }' "$O/before"; } > "$O/state/outcomes"
ov scan >/dev/null
check "the recount keeps older rows and the start date" \
  sh -c "[ \"\$(cat '$O/state/outcomes-since')\" = '$OLD' ] && grep -qx '$OLD	old	1	0	0	0' '$O/state/outcomes' && grep -v '^$OLD	' '$O/state/outcomes' | sort | cmp -s '$O/before' -"
check "--weeks must be a number above 0" sh -c "! env $OV '$SH' '$IV' outcomes --weeks x 2>/dev/null && ! env $OV '$SH' '$IV' outcomes --weeks 0 2>/dev/null"
rm -rf "$O/state"; mkdir -p "$O/state"
check "outcomes with nothing kept and an empty log still prints a table" sh -c "env $OV AGENT_FEEDBACK_LOG='$O/none.jsonl' '$SH' '$IV' outcomes | grep -q '^| Week'"

echo "== $PASS passed, $FAIL failed"
rm -rf "$T"
[ $FAIL = 0 ]
