#!/usr/bin/env bash
# worktree-sweep.sh: removes agents' git worktrees whose pull request has merged, with their branches,
# so that cleanup does not wait on a session nobody wakes when the pull request merges.
#
#   worktree-sweep.sh run [--dry-run]   sweep now; print one line per worktree: REMOVED, KEPT or WOULD REMOVE
#   worktree-sweep.sh hook              Claude Code SessionStart hook: if the last sweep started more than
#                                       $WORKTREE_SWEEP_INTERVAL seconds ago (default 20 hours), start one in
#                                       the background, detached from the terminal, logging to $STATE/log.
#                                       Prints nothing; always exits 0.
#
# Looks at each linked worktree directly under $WORKTREE_SWEEP_ROOT (default ~/worktrees) or one level
# below it (~/worktrees/<repo>/<name>). It follows the cleanup steps of the git-basics rule, and removes
# a worktree only when all of these hold; otherwise it says why it kept it:
#   - a branch is checked out, and the worktree has no uncommitted or untracked changes;
#   - no agent session changed it in the last $CHECKOUT_LEASE_TTL seconds (checkout-lease.sh's records),
#     and the worktree was made, and its branch last moved, over $WORKTREE_SWEEP_SETTLE seconds ago
#     (default 2 hours: a session may make a worktree and wait on the user before its first edit);
#   - gh shows a pull request into the default branch merged at the branch's current tip, or the tip
#     is in the remote's default branch, the branch's reflog has a commit made on it, and every commit
#     its reflog names is in the default branch (nothing reset away would lose its last pointer);
#   - ignored files that are not dependencies or build output (.env, local config) fit in
#     $WORKTREE_SWEEP_MAX_BACKUP_KB (default 51200) and copy cleanly to $STATE/backup/, first.
# Then: `git worktree remove` (no --force), the local branch deleted only if still at that tip, and the
# remote branch, if still there at that tip and no open pull request has it as head, deleted with a
# lease on it, after moving any open pull request based on it to the default branch. Not in a repository
# git-policy.repos lists without `push`, where pushes wait on the user. The main checkout's working tree
# is never touched. Network calls get $WORKTREE_SWEEP_NET_TIMEOUT seconds each (default 60) where perl is.
#
# State: $WORKTREE_SWEEP_STATE (default ~/.claude/state/worktree-sweep): last-run, log, backup/, lock/.
# Needs git; gh for squash-merged pull requests (without it only the ancestor test applies).

ROOT=${WORKTREE_SWEEP_ROOT:-$HOME/worktrees}
STATE=${WORKTREE_SWEEP_STATE:-$HOME/.claude/state/worktree-sweep}
INTERVAL=${WORKTREE_SWEEP_INTERVAL:-72000}
MAX_KB=${WORKTREE_SWEEP_MAX_BACKUP_KB:-51200}
LEASE_DIR=${CHECKOUT_LEASE_DIR:-$HOME/.claude/state/checkout-leases}
TTL=${CHECKOUT_LEASE_TTL:-1200}
SETTLE=${WORKTREE_SWEEP_SETTLE:-7200}
NET_TIMEOUT=${WORKTREE_SWEEP_NET_TIMEOUT:-60}
REPOS_FILE=${GIT_POLICY_REPOS:-$HOME/.claude/hooks/git-policy.repos}
# Wholly ignored directories with these names are rebuilt, not backed up.
REGEN=" node_modules .venv venv __pycache__ dist build out _site .next .nuxt .output .cache .parcel-cache .turbo target .pytest_cache .mypy_cache .ruff_cache .eleventy-cache .wrangler .gradle \
.spago output web-ext-artifacts "

now() { date +%s; }
# GNU first: GNU `stat -f` means file system status and succeeds with other output.
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

if [ "${1:-}" = hook ]; then
  cat >/dev/null 2>&1
  mkdir -p "$STATE" 2>/dev/null || exit 0
  last=$(mtime "$STATE/last-run"); last=${last:-0}
  [ $(( $(now) - last )) -lt "$INTERVAL" ] && exit 0
  touch "$STATE/last-run"
  printf '== %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" >> "$STATE/log" 2>/dev/null
  # A new session has no terminal, so ssh and credential helpers fail instead of prompting on the user's.
  if command -v setsid >/dev/null 2>&1; then
    setsid nohup bash "$0" run >> "$STATE/log" 2>&1 < /dev/null &
  elif command -v perl >/dev/null 2>&1; then
    nohup perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' bash "$0" run >> "$STATE/log" 2>&1 < /dev/null &
  else
    nohup bash "$0" run >> "$STATE/log" 2>&1 < /dev/null &
  fi
  exit 0
fi

[ "${1:-}" = run ] || { echo "usage: worktree-sweep.sh run [--dry-run] | hook" >&2; exit 2; }
DRY=0; [ "${2:-}" = --dry-run ] && DRY=1
export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1

mkdir -p "$STATE" || exit 1
# One sweep at a time. The lock holds the sweep's pid; a lock whose process is gone is taken over,
# through a rename so that only one taker wins.
lock() {
  local p l
  if mkdir "$STATE/lock" 2>/dev/null; then echo $$ > "$STATE/lock/pid"; return 0; fi
  p=$(cat "$STATE/lock/pid" 2>/dev/null); l=$(mtime "$STATE/lock"); l=$(( $(now) - ${l:-0} ))
  # Held: a live pid (unless 6 hours old, which a reused pid after a reboot could be), or no pid yet.
  if [ -n "$p" ]; then kill -0 "$p" 2>/dev/null && [ $l -lt 21600 ] && return 1
  else [ $l -lt 60 ] && return 1
  fi
  mv "$STATE/lock" "$STATE/lock.stale.$$" 2>/dev/null || return 1
  rm -rf "$STATE/lock.stale.$$"
  mkdir "$STATE/lock" 2>/dev/null || return 1
  echo $$ > "$STATE/lock/pid"
}
lock || { echo "another sweep is running"; exit 0; }
trap '[ "$(cat "$STATE/lock/pid" 2>/dev/null)" = $$ ] && rm -rf "$STATE/lock"' EXIT
# Keep the log to its last 2000 lines.
if [ -f "$STATE/log" ] && [ "$(wc -l < "$STATE/log")" -gt 2000 ]; then
  tail -n 2000 "$STATE/log" > "$STATE/log.tmp" && cat "$STATE/log.tmp" > "$STATE/log"; rm -f "$STATE/log.tmp"
fi

# net CMD...: run with a time limit where perl can set one
if command -v perl >/dev/null 2>&1; then net() { perl -e 'alarm shift; exec @ARGV or exit 127' "$NET_TIMEOUT" "$@"; }
else net() { "$@"; }
fi
GNU_TAR=; tar --version 2>/dev/null | grep -q 'GNU tar' && GNU_TAR=--verbatim-files-from

# nopush DIR: git-policy.repos lists the repository without `push`
nopush() {
  local line path flag
  [ -f "$REPOS_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    path=${line%%$'\t'*}; flag=; [ "$path" != "$line" ] && flag=${line#*$'\t'}
    case $path in '~') path=$HOME ;; '~/'*) path=$HOME/${path#\~/} ;; esac
    path=$(cd "$path" 2>/dev/null && pwd -P) || continue
    [ "$path" = "$1" ] || continue
    [ "$flag" = push ] && return 1
    return 0
  done < "$REPOS_FILE"
  return 1
}
[ $DRY = 1 ] || touch "$STATE/last-run"

kept() { echo "KEPT    $W: $*"; }

# leased PATH: some session changed this checkout within TTL
leased() {
  local d s t
  for d in "$LEASE_DIR"/*/; do
    [ -f "$d/path" ] && [ "$(cat "$d/path")" = "$1" ] || continue
    for s in "$d"*; do
      [ "$(basename "$s")" = path ] && continue
      t=$(cat "$s" 2>/dev/null); case $t in ''|*[!0-9]*) continue ;; esac
      [ $(( $(now) - t )) -lt "$TTL" ] && return 0
    done
  done
  return 1
}

# ghrepo URL -> owner/repo for github.com, host/owner/repo for another host, nothing for a local path
ghrepo() {
  local u=${1%.git} host path
  case $u in
    git@*:*) host=${u#git@}; host=${host%%:*}; path=${u#*:} ;;
    ssh://*|https://*|http://*) u=${u#*://}; u=${u#*@}; host=${u%%/*}; path=${u#*/} ;;
    *) return ;;
  esac
  path=$(printf '%s' "$path" | awk -F/ '{ print $(NF-1) "/" $NF }')
  if [ "$host" = github.com ]; then echo "$path"; else echo "$host/$path"; fi
}

# regen ENTRY: a wholly ignored directory that is rebuilt (dependencies, build output), or .DS_Store
regen() {
  local c
  case $1 in
    .DS_Store|*/.DS_Store) return 0 ;;
    */) c=${1%/}; c=${c##*/}; case $REGEN in *" $c "*) return 0 ;; esac ;;
  esac
  return 1
}

sweep() {  # sweep WORKTREE
  W=$1
  local st M common gd B T DR0 D DR R rem merged pr_num gh_ok PUSHR ign list kb bdir listf rt made n nums
  [ "$(git -C "$W" rev-parse --show-toplevel 2>/dev/null)" = "$W" ] || return
  common=$(git -C "$W" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return
  case $common in */.git) M=${common%/.git} ;; *) kept "its repository is bare"; return ;; esac
  [ "$M" = "$W" ] && return
  [ -z "$(git -C "$W" rev-parse --show-superproject-working-tree 2>/dev/null)" ] || return
  B=$(git -C "$W" symbolic-ref --short -q HEAD) || { kept "no branch checked out"; return; }
  st=$(git -C "$W" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || { kept "git status failed"; return; }
  [ -z "$st" ] || { kept "uncommitted or untracked changes"; return; }
  leased "$W" && { kept "a session changed it in the last $((TTL / 60)) minutes"; return; }
  T=$(git -C "$M" rev-parse -q --verify "refs/heads/$B") || { kept "branch $B not found"; return; }
  # When the worktree was made (its commondir file is written then), and when the branch last moved.
  gd=$(git -C "$W" rev-parse --absolute-git-dir 2>/dev/null)
  made=$(mtime "$gd/commondir"); made=${made:-$(now)}
  rt=$(git -C "$M" reflog show -1 --date=unix --format=%gd "refs/heads/$B" 2>/dev/null | sed -n 's/.*@{\([0-9]*\)}$/\1/p')
  rt=${rt:-$made}
  [ $(( $(now) - made )) -ge "$SETTLE" ] && [ $(( $(now) - rt )) -ge "$SETTLE" ] \
    || { kept "made or moved in the last $((SETTLE / 60)) minutes"; return; }

  # The default branch and the remote it tracks.
  DR0=origin; git -C "$M" config remote.origin.url >/dev/null 2>&1 || DR0=$(git -C "$M" remote | head -1)
  [ -n "$DR0" ] || { kept "the repository has no remote"; return; }
  D=$(net git -C "$M" ls-remote --symref "$DR0" HEAD 2>/dev/null | sed -n 's|^ref: refs/heads/\(.*\)[[:space:]]HEAD$|\1|p')
  [ -n "$D" ] || { kept "could not read $DR0's default branch"; return; }
  [ "$B" = "$D" ] && { kept "it has the default branch checked out"; return; }
  DR=$(git -C "$M" config "branch.$D.remote" 2>/dev/null); DR=${DR:-$DR0}
  net git -C "$M" fetch -q "$DR" "+refs/heads/$D:refs/remotes/$DR/$D" 2>/dev/null || { kept "could not fetch $DR"; return; }
  # The raw URL (`remote get-url` applies insteadOf); empty for a local path, where there are no PRs.
  R=$(ghrepo "$(git -C "$M" config "remote.$DR.url")")

  merged= gh_ok=0
  if [ -n "$R" ]; then
    rem=$(cd "$M" && net gh pr list -R "$R" --head "$B" --state merged --limit 100 --json number,headRefOid,baseRefName \
          -q ".[] | select(.headRefOid == \"$T\" and .baseRefName == \"$D\") | .number" 2>/dev/null) && gh_ok=1
    pr_num=$(printf '%s\n' "$rem" | head -1)
    [ -n "$pr_num" ] && merged="pull request #$pr_num merged"
  fi
  if [ -z "$merged" ] && git -C "$M" merge-base --is-ancestor "$T" "refs/remotes/$DR/$D" 2>/dev/null; then
    git -C "$M" reflog show --format=%gs "refs/heads/$B" 2>/dev/null | grep -q '^commit' \
      || { kept "no commits made on it"; return; }
    n=$(git -C "$M" reflog show --format=%H "refs/heads/$B" 2>/dev/null | sort -u | tr '\n' ' ')
    # shellcheck disable=SC2086  # one word per commit
    [ -n "$n" ] && [ -z "$(git -C "$M" rev-list --max-count=1 $n --not "refs/remotes/$DR/$D" 2>/dev/null)" ] \
      || { kept "its reflog names commits not in $DR/$D (reset away?)"; return; }
    merged="in $DR/$D"
  fi
  if [ -z "$merged" ]; then
    if [ $gh_ok = 1 ]; then kept "not merged at its current tip"; else kept "not in $DR/$D, and no pull request could be asked for"; fi
    return
  fi

  # Ignored files that would be lost: back up what is not rebuilt, unless too large. NUL-separated,
  # so that names git would quote reach tar as they are.
  listf=$STATE/list.$$; : > "$listf"
  while IFS= read -r -d '' ign; do
    [ -n "$ign" ] || continue
    regen "$ign" && continue
    printf '%s\0' "$ign" >> "$listf"
  done < <(git -C "$W" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
  list=$(tr '\0' ' ' < "$listf")
  if [ -n "$list" ]; then
    kb=$(cd "$W" && xargs -0 du -sk < "$listf" 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
    [ "$kb" -le "$MAX_KB" ] || { rm -f "$listf"; kept "ignored files of ${kb} KB to copy first: $list"; return; }
  fi

  if [ $DRY = 1 ]; then rm -f "$listf"; echo "WOULD REMOVE $W ($B, $merged)${list:+; would back up: $list}"; return; fi

  bdir=
  if [ -n "$list" ]; then
    bdir="$STATE/backup/$(basename "$M")/$B-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$bdir" \
      && (cd "$W" && tar cf "$bdir.tar" --null $GNU_TAR -T "$listf" 2>/dev/null) \
      && (cd "$bdir" && tar xf "$bdir.tar" 2>/dev/null) \
      || { rm -rf "$bdir" "$bdir.tar" "$listf"; kept "could not copy its ignored files aside: $list"; return; }
    rm -f "$bdir.tar"
  fi
  rm -f "$listf"

  # Where the branch was pushed: its push ref, else the remotes git would push it to.
  PUSHR=$(git -C "$M" rev-parse --abbrev-ref "$B@{push}" 2>/dev/null)
  case $PUSHR in */"$B") PUSHR=${PUSHR%/"$B"} ;; *) PUSHR= ;; esac
  [ -n "$PUSHR" ] || PUSHR=$(git -C "$M" config "branch.$B.pushRemote" || git -C "$M" config remote.pushDefault || git -C "$M" config "branch.$B.remote" || echo "$DR")

  git -C "$M" worktree remove "$W" 2>/dev/null || { kept "git worktree remove refused"; return; }
  echo "REMOVED $W ($B, $merged)${bdir:+; ignored files copied to $bdir}"
  if git -C "$M" update-ref -d "refs/heads/$B" "$T" 2>/dev/null; then
    git -C "$M" config --remove-section "branch.$B" 2>/dev/null
    echo "        deleted branch $B (was ${T:0:7})"
  else echo "        left branch $B: it moved"; return
  fi

  nopush "$M" && { echo "        left $PUSHR/$B: git-policy.repos needs the user's consent to push here"; return; }
  net git -C "$M" fetch -q --prune "$PUSHR" 2>/dev/null
  rt=$(net git -C "$M" ls-remote "$PUSHR" "refs/heads/$B" 2>/dev/null) || { echo "        left $PUSHR/$B: could not read $PUSHR"; return; }
  rt=$(printf '%s' "$rt" | cut -f1)
  [ -n "$rt" ] || return
  [ "$rt" = "$T" ] || { echo "        left $PUSHR/$B: it is at ${rt:0:7}, not ${T:0:7}"; return; }
  R=$(ghrepo "$(git -C "$M" config "remote.$PUSHR.url")")
  if [ -n "$R" ]; then
    nums=$(cd "$M" && net gh pr list -R "$R" --head "$B" --state open --json number -q '.[].number' 2>/dev/null) \
      || { echo "        left $PUSHR/$B: could not list its open pull requests"; return; }
    [ -z "$nums" ] || { echo "        left $PUSHR/$B: open pull request #$(echo $nums | tr ' ' ',') has it as head"; return; }
    nums=$(cd "$M" && net gh pr list -R "$R" --base "$B" --state open --json number -q '.[].number' 2>/dev/null) \
      || { echo "        left $PUSHR/$B: could not list pull requests based on it"; return; }
    for n in $nums; do
      (cd "$M" && net gh pr edit "$n" -R "$R" --base "$D" >/dev/null 2>&1) \
        && echo "        moved pull request #$n onto $D" \
        || { echo "        left $PUSHR/$B: could not move pull request #$n onto $D"; return; }
    done
  fi
  net git -C "$M" push -q "--force-with-lease=refs/heads/$B:$T" "$PUSHR" --delete "$B" 2>/dev/null \
    && echo "        deleted $PUSHR/$B" || echo "        left $PUSHR/$B: the push was refused"
}

[ -d "$ROOT" ] || exit 0
for d in "$ROOT"/* "$ROOT"/*/* "$ROOT"/*/*/*; do
  [ -e "$d/.git" ] || continue
  sweep "$(cd "$d" && pwd -P)"
done
exit 0
