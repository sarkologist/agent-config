#!/usr/bin/env bash
# checkout-lease.sh: hook that keeps two agent sessions from working in the same git checkout.
#
# PreToolUse (Edit|Write|MultiEdit|NotebookEdit, and Bash running `git add` or `git commit`):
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
  | @sh "EVENT=\(.hook_event_name | s) SID=\(.session_id | s) TOOL=\(.tool_name | s) HCWD=\(.cwd | s) FPATH=\(($ti.file_path // $ti.notebook_path) | s) CMD=\(($ti.command // $ti.cmd) | s)"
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

target=
case $TOOL in
  Edit|Write|MultiEdit|NotebookEdit)
    [ -n "$FPATH" ] || exit 0
    p=$(abs "$FPATH")
    target=$(toplevel "$(dirname "$p")") ;;
  Bash|shell|local_shell|exec_command)
    # Only a git add/commit counts. Its directory: the first `git -C DIR`, else the last
    # `cd DIR` that starts a command (followed by &&, ||, ; or a newline) before the git
    # add/commit, else the hook's cwd.
    # A cd inside quotes or after a heredoc's `<<` is ignored. Quotes around DIR are stripped;
    # $HOME and the last `VAR=DIR` assigned in the command (`W=DIR; cd $W`) are expanded; a DIR
    # that still holds `$` falls back to the hook's cwd, as before.
    re_git='(^|[^A-Za-z0-9_])git([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+(add|commit)($|[[:space:]])'
    re_c="git[[:space:]]+-C[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:]]+)"
    nl=$'\n'
    re_cd="^(.*[;&|$nl])?[[:space:]]*cd[[:space:]]+(\"[^\"]+\"|'[^']+'|[^[:space:];&|]+)[[:space:]]*(&&|\|\||;|$nl|$)"   # (.*): the last cd
    flat=$(printf '%s' "$CMD" | sed -E "s/\"[^\"]*\"/Q/g; s/'[^']*'/Q/g")   # quoted text -> Q
    [[ $flat =~ $re_git ]] || exit 0
    cwd=${HCWD:-$PWD} d=$cwd
    pre=${CMD%%<<*}   # heredoc bodies are data
    head=$pre         # only a cd before the git add/commit moves it
    [[ $pre =~ $re_git ]] && head=${pre%%"${BASH_REMATCH[0]}"*}
    if [[ $CMD =~ $re_c ]]; then d=${BASH_REMATCH[1]}
    elif [[ $head =~ $re_cd ]]; then
      before=${BASH_REMATCH[1]} c=${BASH_REMATCH[2]}
      sq=${before//[^\']/} dq=${before//[^\"]/}
      # an odd number of quotes before it: the cd is inside quoted text
      [ $(( ${#sq} % 2 )) = 0 ] && [ $(( ${#dq} % 2 )) = 0 ] && d=$c
    fi
    d=${d#[\"\']}; d=${d%[\"\']}
    re_var='^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?(.*)$'
    if [[ $d =~ $re_var ]]; then
      v=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]} val=
      re_asg=".*(^|[;&|[:space:]])$v=(\"[^\"\$]*\"|'[^']*'|[^[:space:];&|\$\"']+)"   # .* : the last one
      if [ "$v" = HOME ]; then val=$HOME
      elif [[ $head =~ $re_asg ]]; then val=${BASH_REMATCH[2]}; val=${val#[\"\']}; val=${val%[\"\']}
      fi
      [ -n "$val" ] && d=$val$rest
    fi
    case $d in *'$'*) d=$cwd ;; esac
    target=$(toplevel "$(abs "$d")") ;;
  *) exit 0 ;;
esac
[ -n "$target" ] || exit 0

key=$(printf '%s' "$target" | shasum 2>/dev/null | cut -c1-16)
[ -n "$key" ] || exit 0
dir=$LEASE_DIR/$key
now=$(date +%s)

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
    jq -nc --arg r "checkout-lease: session $other changed $target $mins min ago and may still be working there. Move your work to a git worktree under ~/worktrees/$repo/ (git -C \"$target\" worktree add \"\$HOME/worktrees/$repo/<branch>\" -b <branch>) and continue there, using absolute paths into it. If you already have uncommitted edits here in files only you changed, copy them over as a patch (git -C \"$target\" diff HEAD -- <those paths>, then git apply in the worktree; copy new files) rather than git stash, which also carries the other session's staged changes. Leave the originals here and tell the user; git-policy refuses discarding them. In the Claude desktop app, also call change_directory with that folder so the app shows where you are working (not EnterWorktree: the app ignores it, and it blocks git in the main checkout). If that session has finished, ask the user to clear its record ($f)." \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    # log the refusal after printing it, for at most 3 seconds
    f_log=$(dirname "${BASH_SOURCE[0]}")/agent-feedback.sh
    [ -f "$f_log" ] && ( AGENT_FEEDBACK_SESSION=$SID AGENT_FEEDBACK_CWD=$HCWD AGENT_FEEDBACK_COMMAND=${CMD:-$FPATH} \
      perl -e 'alarm shift; exec @ARGV' 3 "$BASH" "$f_log" denial checkout-lease "session $other changed $target $mins min ago" \
      </dev/null; : ) >/dev/null 2>&1
    exit 0
  fi
done

mkdir -p "$dir" 2>/dev/null || exit 0
[ -f "$dir/path" ] || printf '%s\n' "$target" > "$dir/path"
printf '%s\n' "$now" > "$dir/.tmp.$SID.$$" && mv -f "$dir/.tmp.$SID.$$" "$dir/$SID"
exit 0
