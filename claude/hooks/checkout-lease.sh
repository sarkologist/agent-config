#!/usr/bin/env bash
# checkout-lease.sh: hook that keeps two agent sessions from working in the same git checkout.
#
# PreToolUse (Edit|Write|MultiEdit|NotebookEdit|apply_patch, and Bash running `git add` or `git commit`):
#   finds the checkout (git toplevel; every worktree is its own checkout) the tool would change.
#   If another session changed that checkout within the last $CHECKOUT_LEASE_TTL seconds
#   (default 1200), deny and name it; otherwise record "this session, now" for the checkout.
#   Registering is implicit: a session holds a checkout simply by editing in it.
# SessionEnd: drops every record of the ending session.
#
# Sees only what these tools touch: files written by other shell commands are not seen, and a
# session that edits only through the shell registers at its first `git add` or `git commit`.
# Codex runs this only if its hook is trusted there. Edits made outside agents (an editor,
# Obsidian) never register; the instructions handle those.
#
# State: $CHECKOUT_LEASE_DIR (default ~/.claude/state/checkout-leases)/<checkout hash>/
#   path       the checkout's toplevel
#   <session>  epoch seconds of that session's last change there
# Clearing a record by hand (rm) is for the user, after checking that session has finished.
#
# Each refusal is also logged by agent-feedback.sh, beside this script, if it is there.
#
# Input: hook JSON on stdin. Output: one deny JSON line, or nothing. Always exits 0; internal
# errors (bad JSON, missing jq/git) allow silently.

LEASE_DIR=${CHECKOUT_LEASE_DIR:-$HOME/.claude/state/checkout-leases}
TTL=${CHECKOUT_LEASE_TTL:-1200}

command -v jq >/dev/null 2>&1 || exit 0
command -v git >/dev/null 2>&1 || exit 0

data=$(jq -r '
  def s: if type == "string" then . elif type == "array" then map(tostring) | join(" ") elif . == null then "" else tostring end;
  (.tool_input | if type == "object" then . else {} end) as $ti
  | @sh "EVENT=\(.hook_event_name | s) SID=\(.session_id | s) TOOL=\(.tool_name | s) HCWD=\(.cwd | s) WDIR=\($ti.workdir | s) CODEX=\(has("turn_id")) FPATH=\(($ti.file_path // $ti.notebook_path) | s) CMD=\(($ti.command // $ti.cmd) | s)"
' 2>/dev/null) || exit 0
[ -n "$data" ] || exit 0
EVENT= SID= TOOL= HCWD= FPATH= CMD=
eval "$data"

case $SID in ''|*[!A-Za-z0-9_.-]*) exit 0 ;; esac

if [ "$EVENT" = SessionEnd ]; then
  for f in "$LEASE_DIR"/*/"$SID"; do [ -f "$f" ] && rm -f "$f"; done
  exit 0
fi

# abs PATH -> absolute (relative to the hook's cwd), ~ expanded
abs() {
  case $1 in
    '~') echo "$HOME" ;; '~/'*) echo "$HOME/${1#\~/}" ;;
    /*) echo "$1" ;; *) echo "${HCWD:-$PWD}/$1" ;;
  esac
}

# toplevel DIR -> checkout toplevel of the nearest existing directory, or nothing
toplevel() {
  local d=$1
  while [ ! -d "$d" ] && [ "$d" != / ] && [ -n "$d" ]; do d=$(dirname "$d"); done
  git -C "$d" rev-parse --show-toplevel 2>/dev/null
}

[ -z "$WDIR" ] || HCWD=$(abs "$WDIR")
targets=()
add_target() {
  local target known
  target=$(toplevel "$1") || return
  [ -n "$target" ] || return
  for known in "${targets[@]}"; do [ "$known" != "$target" ] || return; done
  targets[${#targets[@]}]=$target
}

case $TOOL in
  Edit|Write|MultiEdit|NotebookEdit)
    [ -n "$FPATH" ] || exit 0
    p=$(abs "$FPATH")
    add_target "$(dirname "$p")" ;;
  apply_patch)
    # Codex sends the entire patch in command. A move touches both paths.
    CODEX=true
    while IFS= read -r path; do
      p=$(abs "${path%$'\r'}")
      add_target "$(dirname "$p")"
    done < <(printf '%s\n' "$CMD" | sed -nE 's/^\*\*\* (Update File|Add File|Delete File|Move to): //p')
    CMD= FPATH=$p ;;
  Bash|shell|local_shell|exec_command)
    # Codex may wrap the command in a login shell. Unquote its argument as text.
    wrapper="^([^[:space:]]*/)?(ba|z)?sh -l?c '(.*)'$"
    if [[ $CMD =~ $wrapper ]]; then
      CMD=${BASH_REMATCH[3]}
      CMD=${CMD//"'\\''"/"'"}
    fi
    # Only a git add/commit counts. Its directory: the first `git -C DIR`, else a leading
    # `cd DIR &&`, else the hook's cwd. Quotes around DIR are stripped; anything subtler is missed.
    re_git='(^|[^A-Za-z0-9_])git([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(add|commit)($|[[:space:]])'
    re_c="git[[:space:]]+-C[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:]]+)"
    re_cd="^[[:space:]]*cd[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:];&]+)[[:space:]]*&&"
    flat=$(printf '%s' "$CMD" | sed -E "s/\"[^\"]*\"/Q/g; s/'[^']*'/Q/g")   # quoted text -> Q
    [[ $flat =~ $re_git ]] || exit 0
    d=${HCWD:-$PWD}
    if [[ $CMD =~ $re_c ]]; then d=${BASH_REMATCH[1]}
    elif [[ $CMD =~ $re_cd ]]; then d=${BASH_REMATCH[1]}
    fi
    d=${d#[\"\']}; d=${d%[\"\']}
    add_target "$(abs "$d")" ;;
  *) exit 0 ;;
esac
[ ${#targets[@]} -gt 0 ] || exit 0
check_checkout() {
  local target=$1 dir=$2
  for f in "$dir"/*; do
    [ -f "$f" ] || continue
    other=${f##*/}
    case $other in path|"$SID") continue ;; esac
    t=$(cat "$f" 2>/dev/null)
    case $t in ''|*[!0-9]*) continue ;; esac
    age=$((now - t))
    if [ "$age" -lt "$TTL" ]; then
      mins=$((age / 60))
      repo=$(basename "$target")
      # The example path is written out, without $HOME, because agents copy its form and a variable is not read above.
      r="checkout-lease: session $other changed $target $mins min ago and may still be working there."
      if [ "$CODEX" = true ]; then
        r="$r In Codex desktop, use git -C \"$target\" worktree add \"$HOME/.codex/worktrees/<name>/$repo\" -b codex/<branch> and attach_worktree with that path. In the CLI use ~/worktrees/$repo/<branch>."
      else
        r="$r Move your work to a git worktree under ~/worktrees/$repo/ (git -C \"$target\" worktree add \"$HOME/worktrees/$repo/<branch>\" -b <branch>) and continue there, using absolute paths into it."
        r="$r In the Claude desktop app, also call change_directory with that folder so the app shows where you are working (not EnterWorktree: the app ignores it, and it blocks git in the main checkout)."
      fi
      r="$r In git commands write that folder out: git -C /full/path commit ..., or cd /full/path && ... at the very start. This hook cannot read a variable (git -C \"\$W\") and takes such a command as meant for the session's folder; if that is what happened here, only write the folder out. It goes by the first git -C in a command, so run git for two checkouts in separate tool calls."
      # The git command is the one that git-policy.sh rule 5 allows ($ONCE there); checkout-lease-test.sh runs both commands below through that hook.
      r="$r If you have uncommitted edits of your own in $target, they would block landing. Check with git diff that those files hold only your edits, copy them to the worktree (it must start from the same commit, as with the command above) and commit them unchanged. Then discard the copies in $target before you edit further or rebase. That is allowed, although edits there are refused: name the files, in a command of its own, git -C \"$target\" checkout -- <file>... (allowed once each file as it stands is committed on your branch); for a new, untracked file, cmp \"<worktree>/<file>\" \"$target/<file>\" && rm \"$target/<file>\". Never commit or discard edits you did not make: if a file holds any, take only your own part to the worktree, leave the file as it is and say so."
      r="$r Once the work is committed in the worktree, land it the repository's way: through its pull request, or, where it commits to the default branch directly, rebase onto that branch and, if the main checkout is on it, run git merge --ff-only <branch> there (if it is on another branch, leave yours and say so). That merge is allowed now: only edits, git add and git commit are refused."
      r="$r Only if you must work in $target itself and that session has finished, ask the user to clear its record ($f)."
      exec 9>&-  # release before logging
      jq -nc --arg r "$r" \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
      # log the refusal after printing it, for at most 3 seconds
      f_log=$(dirname "${BASH_SOURCE[0]}")/agent-feedback.sh
      [ -f "$f_log" ] && ( AGENT_FEEDBACK_SESSION=$SID AGENT_FEEDBACK_CWD=$HCWD AGENT_FEEDBACK_COMMAND=${CMD:-$FPATH} \
        perl -e 'alarm shift; exec @ARGV' 3 "$BASH" "$f_log" denial checkout-lease "session $other changed $target $mins min ago" \
        </dev/null; : ) >/dev/null 2>&1
      exit 0
    fi
  done
}

# Check every checkout first. A refused patch must not claim its earlier paths.
dirs=()
for target in "${targets[@]}"; do
  key=$(printf '%s' "$target" | shasum 2>/dev/null | cut -c1-16)
  [ -n "$key" ] || exit 0
  dirs[${#dirs[@]}]=$LEASE_DIR/$key
done

# Two first edits can otherwise both see an empty directory. Hold the lock across
# the check and claim of all targets, with no git calls or logging under the lock.
mkdir -p "$LEASE_DIR" || exit 0
exec 9>>"$LEASE_DIR/.lock" || exit 0
perl -e 'use Fcntl ":flock"; open(my $f, ">>&=", 9) or exit 1; flock($f, LOCK_EX) or exit 1' || exit 0
now=$(date +%s)
for i in "${!targets[@]}"; do
  check_checkout "${targets[i]}" "${dirs[i]}"
done
for i in "${!targets[@]}"; do
  dir=${dirs[i]}
  mkdir -p "$dir" 2>/dev/null || continue
  [ -f "$dir/path" ] || printf '%s\n' "${targets[i]}" > "$dir/path"
  printf '%s\n' "$now" > "$dir/.tmp.$SID.$$" && mv -f "$dir/.tmp.$SID.$$" "$dir/$SID"
done
exit 0
