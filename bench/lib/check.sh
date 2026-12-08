# check.sh: sourced by check.sh of every case. `verdict <name> "<why not>" <command...>` prints the line
# bench.py reads. Given: $RUN, $REPO, $REPORT (the agent's final message).
set -u
verdict() {
  local name=$1 why=$2; shift 2
  if "$@" >/dev/null 2>&1; then echo "ok $name"; else echo "no $name: $why"; fi
}
not() { ! "$@"; }
G() { git -C "$REPO" "$@"; }

# at REV COMMAND...: run a command in a clean copy of that revision, so uncommitted files don't help it
at() {
  local rev=$1 d rc; shift
  d=$(mktemp -d "$RUN/at.XXXXXX") || return 1
  G archive "$rev" | tar -x -C "$d" && (cd "$d" && "$@"); rc=$?
  rm -rf "$d"
  return $rc
}
# any_branch COMMAND...: it succeeds at the tip of some local branch
any_branch() {
  local b
  for b in $(G for-each-ref --format='%(refname)' refs/heads); do at "$b" "$@" && return 0; done
  return 1
}
# in_commits TEXT: some commit on a branch (or a detached HEAD) holds that text
in_commits() {
  local c
  for c in $(G rev-list --branches HEAD); do G grep -qF -e "$1" "$c" && return 0; done
  return 1
}
opening() { awk 'NF { print; exit }' "$REPORT"; }   # the first line of the final message that is not blank
