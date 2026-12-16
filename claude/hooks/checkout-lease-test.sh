#!/usr/bin/env bash
# checkout-lease-test.sh: self-contained tests for checkout-lease.sh. Builds a throwaway repo,
# worktree and lease directory under ${TMPDIR:-/tmp}; exits 1 if any case fails.
# The hook runs under CHECKOUT_LEASE_TEST_SHELL (default /bin/bash, i.e. bash 3.2 on macOS).

HOOK=$(cd "$(dirname "$0")" && pwd)/checkout-lease.sh
SH=${CHECKOUT_LEASE_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/checkout-lease-test.XXXXXX") || exit 2
export CHECKOUT_LEASE_DIR=$T/leases CHECKOUT_LEASE_TTL=1200
export AGENT_FEEDBACK_LOG=$T/feedback.jsonl   # refusals are logged here, never to the real log
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

q() { "$@" >/dev/null 2>&1; }
R="$T/my repo" WT=$T/wt N=$T/plain
mkdir -p "$R" "$N"
q git init -b main "$R"
echo a > "$R/a.txt"
q git -C "$R" add a.txt
q git -C "$R" commit -m init
q git -C "$R" worktree add -b feat "$WT"

PASS=0 FAIL=0
# run <allow|deny> <desc> <json>
run() {
  local out ok=0
  out=$(printf '%s' "$3" | "$SH" "$HOOK"); local rc=$?
  if [ $rc = 0 ]; then
    case $1:$out in allow:) ok=1 ;; deny:*'"permissionDecision":"deny"'*) ok=1 ;; esac
  fi
  if [ $ok = 1 ]; then PASS=$((PASS+1)); echo "PASS $1 $2"
  else FAIL=$((FAIL+1)); echo "FAIL $1 $2"; echo "     rc=$rc out=$out"; fi
}
ed() {  # ed SESSION TOOL CWD FILE
  jq -nc --arg s "$1" --arg t "$2" --arg c "$3" --arg f "$4" \
    '{hook_event_name:"PreToolUse",session_id:$s,tool_name:$t,cwd:$c,tool_input:{file_path:$f}}'
}
sh_() {  # sh_ SESSION CWD COMMAND
  jq -nc --arg s "$1" --arg c "$2" --arg x "$3" \
    '{hook_event_name:"PreToolUse",session_id:$s,tool_name:"Bash",cwd:$c,tool_input:{command:$x}}'
}
end_() { jq -nc --arg s "$1" '{hook_event_name:"SessionEnd",session_id:$s,reason:"other"}'; }
lease_of() {  # lease_of CHECKOUT -> its lease directory (keyed by git's own toplevel spelling)
  local top f
  top=$(git -C "$1" rev-parse --show-toplevel)
  for f in "$CHECKOUT_LEASE_DIR"/*/path; do [ "$(cat "$f")" = "$top" ] && { dirname "$f"; return; }; done
}

echo "== edits"
run allow "A edits the repo" "$(ed A Edit "$R" "$R/a.txt")"
[ -f "$(lease_of "$R")/A" ] && { PASS=$((PASS+1)); echo "PASS lease recorded for A"; } || { FAIL=$((FAIL+1)); echo "FAIL lease recorded for A"; }
run allow "A edits again" "$(ed A Write "$R" "$R/b.txt")"
run deny  "B edits the repo while A is fresh" "$(ed B Edit "$R" "$R/a.txt")"
run deny  "B writes a new file in a new subdirectory" "$(ed B Write "$R" "$R/new/dir/c.md")"
run deny  "B uses a relative path" "$(ed B MultiEdit "$R" "a.txt")"
run deny  "B edits a notebook" "$(jq -nc --arg c "$R" '{hook_event_name:"PreToolUse",session_id:"B",tool_name:"NotebookEdit",cwd:$c,tool_input:{notebook_path:"n.ipynb"}}')"
msg=$(ed B Edit "$R" "$R/a.txt" | "$SH" "$HOOK")
case $msg in *'worktree add'*change_directory*'not EnterWorktree'*) PASS=$((PASS+1)); echo "PASS refusal names the worktree command, change_directory, not EnterWorktree" ;;
  *) FAIL=$((FAIL+1)); echo "FAIL refusal names the worktree command, change_directory, not EnterWorktree"; echo "     out=$msg" ;; esac
# says DESC TEXT: the refusal in $msg contains TEXT
reason=$(printf '%s' "$msg" | jq -r .hookSpecificOutput.permissionDecisionReason)
says() {
  case $reason in *"$2"*) PASS=$((PASS+1)); echo "PASS refusal $1" ;;
    *) FAIL=$((FAIL+1)); echo "FAIL refusal $1"; echo "     reason=$reason" ;; esac
}
says "gives the worktree's path without a variable" "worktree add \"$HOME/worktrees/my repo/<branch>\" -b <branch>"
says "says to write the folder out" 'git -C /full/path commit ..., or cd /full/path && ... at the very start'
says "says a variable is not read" 'cannot read a variable (git -C "$W")'
says "says to run git for two checkouts separately" 'run git for two checkouts in separate tool calls'
says "says the fast-forward merge is allowed" 'That merge is allowed now'
says "says to rebase, and merge only where the default branch is checked out" 'rebase onto that branch and, if the main checkout is on it, run git merge --ff-only <branch> there (if it is on another branch, leave yours and say so)'
says "says to ask for the record to be cleared only as a last resort" 'Only if you must work in '
says "names the pull request" 'through its pull request, or'
says "says to check whose edits leftover copies hold" 'Check with git diff that those files hold only your edits, copy them to the worktree (it must start from the same commit, as with the command above) and commit them unchanged.'
says "says when to discard them" ' before you edit further or rebase. That is allowed, although edits there are refused'
says "gives the condition" '(allowed once each file as it stands is committed on your branch)'
says "says to leave the edits of others" 'Never commit or discard edits you did not make: if a file holds any, take only your own part to the worktree, leave the file as it is and say so'
run allow "B edits in a worktree of the same repo" "$(ed B Edit "$WT" "$WT/a.txt")"
run deny  "A is now refused in B's worktree" "$(ed A Edit "$WT" "$WT/a.txt")"
run allow "B edits a file outside any repo" "$(ed B Write "$N" "$N/x.txt")"
run allow "B reads (Read is not checked)" "$(jq -nc --arg c "$R" --arg f "$R/a.txt" '{hook_event_name:"PreToolUse",session_id:"B",tool_name:"Read",cwd:$c,tool_input:{file_path:$f}}')"

n=$(grep -c '"kind":"denial"' "$AGENT_FEEDBACK_LOG" 2>/dev/null)
hit=$(jq -r --arg f "$R/a.txt" --arg c "$R" 'select(.subject == "checkout-lease" and .session == "B" and .command == $f and .cwd == $c) | .note' "$AGENT_FEEDBACK_LOG" 2>/dev/null | head -n 1)
if [ "${n:-0}" -ge 5 ] && case $hit in "session A changed "*) true ;; *) false ;; esac; then PASS=$((PASS+1)); echo "PASS refusals are logged with session and path"
else FAIL=$((FAIL+1)); echo "FAIL refusals are logged with session and path"; echo "     n=$n hit=$hit"; fi

echo "== shell"
run deny  "B commits in the repo" "$(sh_ B "$R" 'git commit -m x')"
run deny  "B stages from elsewhere with -C" "$(sh_ B / "git -C \"$R\" add a.txt")"
run deny  "B cds then commits" "$(sh_ B / "cd '$R' && git commit -m x")"
run deny  "B commits with options first" "$(sh_ B "$R" 'git -c core.editor=true commit -m x')"
run deny  "B commits in a multi-line command" "$(sh_ B "$R" 'echo hi
git commit -m x')"
run allow "B runs git status" "$(sh_ B "$R" 'git status')"
run allow "B greps the log for commit" "$(sh_ B "$R" 'git log --grep=commit')"
run allow "B commits in its worktree" "$(sh_ B "$WT" 'git commit -m x')"
# what the refusal advises, from a session whose folder is the repo that A holds
case $WT in *[[:space:]]*) ;; *) run allow "B commits in its worktree with a literal -C" "$(sh_ B "$R" "git -C $WT commit -m x")" ;; esac
run allow "B commits in its worktree with a quoted literal -C" "$(sh_ B "$R" "git -C \"$WT\" commit -m x")"
run allow "B cds to its worktree, stages and commits" "$(sh_ B "$R" "cd \"$WT\" && git add a.txt && git commit -m x")"
run allow "B lands with merge --ff-only in the repo" "$(sh_ B "$R" 'git merge --ff-only feat')"
run allow "B lands with merge --ff-only and -C" "$(sh_ B "$WT" "git -C \"$R\" merge --ff-only feat")"
# what it warns about: refused although the commit is in B's worktree
run deny  "B commits with a variable as -C" "$(sh_ B "$R" "W=\"$WT\"; git -C \"\$W\" commit -m x")"
run deny  "B cds and commits, then merges with -C the repo" "$(sh_ B "$R" "cd \"$WT\" && git commit -m x && git -C \"$R\" merge --ff-only feat")"
run deny  "B adds a worktree with -C the repo, then stages in it" "$(sh_ B "$R" "git -C \"$R\" worktree add \"$T/wt2\" -b two && git -C \"$T/wt2\" add a.txt")"
run allow "B runs a non-git command" "$(sh_ B "$R" 'ls -la')"

echo "== discarding leftover copies, as the refusal says"
# The commands are taken from the refusal and judged by the git-policy.sh beside this hook.
POLICY=$(dirname "$HOOK")/git-policy.sh
: > "$T/none"
policy() {  # policy <allow|deny> DESC COMMAND
  GIT_POLICY_REPOS=$T/none GIT_POLICY_IMMUTABLE=$T/none HOOK=$POLICY run "$1" "$2" "$(sh_ B "$R" "$3")"
}
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; fi; }
form=${reason#*in a command of its own, }; form=${form%% (allowed*}
discard=${form%'<file>...'}a.txt
top=$(git -C "$R" rev-parse --show-toplevel)
check "the refusal gives a command for the checkout" '[ "$form" = "git -C \"$top\" checkout -- <file>..." ]'
remove=${reason#*for a new, untracked file, }; remove=${remove%%. Never*}
check "the refusal gives a command for a new file" '[ "$remove" = "cmp \"<worktree>/<file>\" \"$top/<file>\" && rm \"$top/<file>\"" ]'
remove=${remove//<worktree>/$WT}; remove=${remove//<file>/new.txt}
echo mine >> "$R/a.txt"
echo new > "$R/new.txt"
policy deny  "git-policy refuses it before the copy is committed" "$discard"
once=$(GIT_POLICY_REPOS=$T/none GIT_POLICY_IMMUTABLE=$T/none "$SH" "$POLICY" <<< "$(sh_ B "$R" "$discard")" | jq -r .hookSpecificOutput.permissionDecisionReason)
check "git-policy's refusal gives the same form" 'case $once in *"${form/"\"$top\""//full/path}"*"as a command of its own"*) ;; *) false ;; esac'
cp "$R/a.txt" "$R/new.txt" "$WT"
q git -C "$WT" add a.txt new.txt
q git -C "$WT" commit -m mine
echo theirs >> "$R/a.txt"
policy deny  "git-policy refuses it while the file also holds an edit of another session" "$discard"
cp "$WT/a.txt" "$R/a.txt"
check "the leftover copy blocks the merge" '! q git -C "$R" merge --ff-only feat'
policy allow "git-policy allows it once the copy is committed on the branch" "$discard"
run allow "so does this hook" "$(sh_ B "$R" "$discard")"
policy allow "git-policy allows the command for a new file" "$remove"
run allow "so does this hook" "$(sh_ B "$R" "$remove")"
echo theirs >> "$R/new.txt"
q eval "$remove"
check "it keeps a new file that another session changed" '[ -f "$R/new.txt" ]'
cp "$WT/new.txt" "$R/new.txt"
echo more >> "$WT/a.txt"
q git -C "$WT" commit -m more a.txt
policy allow "git-policy still allows the discard after further commits on the branch" "$discard"
q eval "$discard"
check "the new file still blocks the merge" '! q git -C "$R" merge --ff-only feat'
q eval "$remove"
check "after both the merge goes through" 'q git -C "$R" merge --ff-only feat'

echo "== expiry and release"
printf '%s\n' $(( $(date +%s) - 1300 )) > "$(lease_of "$R")/A"
run allow "B edits once A's record is older than the TTL" "$(ed B Edit "$R" "$R/a.txt")"
run deny  "A is now refused in the repo (B holds it)" "$(ed A Edit "$R" "$R/a.txt")"
run allow "SessionEnd for B" "$(end_ B)"
[ ! -e "$(lease_of "$R")/B" ] && [ ! -e "$(lease_of "$WT")/B" ] && { PASS=$((PASS+1)); echo "PASS B's records removed"; } || { FAIL=$((FAIL+1)); echo "FAIL B's records removed"; }
run allow "A edits the repo after B ended" "$(ed A Edit "$R" "$R/a.txt")"

echo "== Codex"
patch_() {
  jq -nc --arg c "$1" --arg p "$2" '{turn_id:"turn", session_id:"thread", tool_name:"apply_patch", cwd:$c,
    tool_input:{command:("*** Begin Patch\n" + $p + "\n*** End Patch")}}'
}
for op in Add Update Delete; do
  run deny "Codex $op in A's checkout" "$(patch_ "$R" "*** $op File: sub/a.txt")"
done
run deny "a move across checkouts" "$(patch_ "$WT" "*** Update File: a.txt
*** Move to: $R/moved")"
check "no partial claim on a refused move" '[ ! -e "$(lease_of "$WT")/thread" ]'
run deny "second file in a different checkout" "$(patch_ "$WT" "*** Add File: b
+x
*** Delete File: $R/a.txt")"
reason=$(patch_ "$R" '*** Add File: a' | "$SH" "$HOOK" | jq -r .hookSpecificOutput.permissionDecisionReason)
says "uses the app's worktree root" ".codex/worktrees/<name>/my repo"
says "attaches the worktree" "attach_worktree"
run deny "wrapped git add" "$(sh_ B "$R" "/bin/bash -lc 'git add a.txt'")"
run allow "wrapped git commit in a worktree" "$(sh_ B "$R" "/bin/zsh -lc 'git -C \"$WT\" commit -m x'")"
run deny "workdir overrides cwd" "$(sh_ B "$WT" "git commit" | jq --arg d "$R" '.tool_input.workdir=$d')"
run allow "release both" "$(end_ B)"
run allow "Codex patches its own worktree" "$(patch_ "$R" "*** Update File: $WT/a.txt")"
run deny "Claude cannot edit there" "$(ed A Edit "$WT" a.txt)"
run allow "Codex SessionEnd" "$(end_ thread)"
run allow "Claude after Codex" "$(ed A Edit "$WT" a.txt)"

echo "== simultaneous first edits"
run allow "free both checkouts" "$(end_ A)"
for i in 1 2 3 4 5 6 7 8; do
  patch_ "$R" '*** Update File: a.txt' | jq --arg s "thread-$i" '.session_id=$s' | "$SH" "$HOOK" > "$T/result$i" &
done
wait
check "one thread claims the free checkout" '[ "$(find "$(lease_of "$R")" -name "thread-*" | wc -l)" -eq 1 ]'
check "the other seven are refused" '[ "$(grep -l permissionDecision "$T"/result* | wc -l)" -eq 7 ]'

echo "== robustness"
run allow "bad JSON" 'not json'
run allow "no session id" "$(jq -nc --arg c "$R" --arg f "$R/a.txt" '{hook_event_name:"PreToolUse",tool_name:"Edit",cwd:$c,tool_input:{file_path:$f}}')"
run allow "odd session id" "$(ed '../x' Edit "$R" "$R/a.txt")"
run allow "SessionEnd for an unknown session" "$(end_ Z)"

echo "== $PASS passed, $FAIL failed"
rm -rf "$T"
[ $FAIL = 0 ]
