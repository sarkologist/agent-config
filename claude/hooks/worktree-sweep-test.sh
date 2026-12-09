#!/usr/bin/env bash
# worktree-sweep-test.sh: self-contained tests for worktree-sweep.sh. Builds throwaway repositories, a
# fake gh and state under ${TMPDIR:-/tmp}; exits 1 if any case fails. The script runs under
# WORKTREE_SWEEP_TEST_SHELL (default /bin/bash, i.e. bash 3.2 on macOS).

TOOL=$(cd "$(dirname "$0")" && pwd)/worktree-sweep.sh
SH=${WORKTREE_SWEEP_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/worktree-sweep-test.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap 'rm -rf "${T:?}"' EXIT
export WORKTREE_SWEEP_ROOT=$T/worktrees WORKTREE_SWEEP_STATE=$T/state CHECKOUT_LEASE_DIR=$T/leases
export WORKTREE_SWEEP_SETTLE=0
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# Fake gh: `pr list --head B --state merged` prints $T/gh/merged-B (JSON, filtered with -q by jq);
# `pr list --base B` prints $T/gh/based-B; `pr edit N --base D` is recorded; GH_FAIL=1 fails.
mkdir -p "$T/bin" "$T/gh"
cat > "$T/bin/gh" <<'G'
#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_GH/calls"
[ -n "${GH_FAIL:-}" ] && exit 1
head= base= q= state=
while [ $# -gt 0 ]; do
  case $1 in --head) head=$2; shift ;; --base) base=$2; shift ;; -q) q=$2; shift ;; --state) state=$2; shift ;; -R|--json|--limit) shift ;; esac
  shift
done
if [ "$*" = "" ] && [ -n "$head" ]; then f=$FAKE_GH/merged-$head
elif [ -n "$base" ] && [ -n "$q" ]; then f=$FAKE_GH/based-$base
else exit 0
fi
[ -f "$f" ] && j=$(cat "$f") || j='[]'
printf '%s' "$j" | jq -r "$q"
G
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" FAKE_GH=$T/gh

PASS=0 FAIL=0
ok() { if [ "$2" = 0 ]; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; [ -n "$OUT" ] && printf '     %s\n' "$OUT"; fi; }
t() { local d=$1; shift; "$@" >/dev/null 2>&1; ok "$d" $?; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
not() { ! "$@"; }
q() { "$@" >/dev/null 2>&1; }
sweep() { OUT=$("$SH" "$TOOL" run "$@" 2>&1); RC=$?; }
commit() { printf '%s\n' "$3" > "$1/$2"; q git -C "$1" add "$2"; q git -C "$1" commit -m "$2: $3"; }   # commit DIR FILE TEXT
tip() { git -C "$M" rev-parse "$1"; }
remote_has() { git -C "$T/origin.git" rev-parse -q --verify "refs/heads/$1" >/dev/null; }
merged_pr() { printf '[{"number":%s,"headRefOid":"%s","baseRefName":"%s"}]' "$2" "$3" "${4:-main}" > "$T/gh/merged-$1"; }   # merged_pr BRANCH NUM SHA [BASE]
# wt NAME: a worktree on branch NAME with one commit, pushed with upstream set
wt() {
  q git -C "$M" worktree add -b "$1" "$WT/$1" origin/main
  q git -C "$WT/$1" config "branch.$1.remote" origin
  q git -C "$WT/$1" config "branch.$1.merge" "refs/heads/$1"
  commit "$WT/$1" "$1.txt" "$1"
  q git -C "$WT/$1" push -q origin "$1"
}
# land BRANCH: merge it into origin's main with a merge commit
land() {
  q git -C "$T/land" fetch -q origin
  q git -C "$T/land" checkout -q main; q git -C "$T/land" reset -q --hard origin/main
  q git -C "$T/land" merge -q --no-ff "origin/$1" -m "merge $1"
  q git -C "$T/land" push -q origin main
}
# squash BRANCH: land its changes as one new commit
squash() {
  q git -C "$T/land" fetch -q origin
  q git -C "$T/land" checkout -q main; q git -C "$T/land" reset -q --hard origin/main
  q git -C "$T/land" merge -q --squash "origin/$1"; q git -C "$T/land" commit -q -m "squash $1"
  q git -C "$T/land" push -q origin main
}

M=$T/repo WT=$WORKTREE_SWEEP_ROOT/repo
q git init -q -b main "$M"
commit "$M" README one
q git clone -q --bare "$M" "$T/origin.git"
q git -C "$M" remote add origin "$T/origin.git"
q git -C "$M" fetch -q origin
q git -C "$M" branch -u origin/main main
q git -C "$T/origin.git" symbolic-ref HEAD refs/heads/main
q git clone -q "$T/origin.git" "$T/land"
mkdir -p "$WT"

echo "== merged, clean"
wt merged; land merged; S=$(tip merged)
sweep --dry-run
t "dry run says it would remove" has "WOULD REMOVE $WT/merged (merged, in origin/main)"
t "dry run removes nothing" test -d "$WT/merged"
sweep
t "removed" has "REMOVED $WT/merged"
t "worktree gone" test ! -e "$WT/merged"
t "local branch gone" not git -C "$M" rev-parse -q --verify refs/heads/merged
t "remote branch gone" not remote_has merged
t "says so" has "deleted origin/merged"

echo "== squash-merged: gh shows the pull request at the tip"
wt squashed; squash squashed; merged_pr squashed 7 "$(tip squashed)"
sweep
t "removed" has "REMOVED $WT/squashed (squashed, pull request #7 merged)"
t "worktree gone" test ! -e "$WT/squashed"
t "remote branch gone" not remote_has squashed

echo "== squash-merged, then moved"
wt moved; squash moved; merged_pr moved 8 "$(tip moved)"
commit "$WT/moved" more.txt later
sweep
t "kept" has "KEPT    $WT/moved: not merged at its current tip"
t "worktree stays" test -d "$WT/moved"

echo "== merged into another base"
wt stacked; merged_pr stacked 9 "$(tip stacked)" other
sweep
t "kept" has "KEPT    $WT/stacked: not merged at its current tip"

echo "== open pull request"
wt open
sweep
t "kept" has "KEPT    $WT/open: not merged at its current tip"
t "remote branch stays" remote_has open

echo "== uncommitted, untracked"
wt dirty; land dirty; echo x >> "$WT/dirty/dirty.txt"
wt untracked; land untracked; echo x > "$WT/untracked/new.txt"
sweep
t "uncommitted kept" has "KEPT    $WT/dirty: uncommitted or untracked changes"
t "untracked kept" has "KEPT    $WT/untracked: uncommitted or untracked changes"
t "both stay" test -f "$WT/dirty/dirty.txt" -a -f "$WT/untracked/new.txt"

echo "== in use by a session"
wt leased; land leased
mkdir -p "$CHECKOUT_LEASE_DIR/abc"; echo "$WT/leased" > "$CHECKOUT_LEASE_DIR/abc/path"
date +%s > "$CHECKOUT_LEASE_DIR/abc/s1"
sweep
t "kept" has "KEPT    $WT/leased: a session changed it in the last 20 minutes"
echo $(( $(date +%s) - 5000 )) > "$CHECKOUT_LEASE_DIR/abc/s1"
sweep
t "removed once the lease is old" has "REMOVED $WT/leased"

echo "== just made: no commits of its own"
q git -C "$M" worktree add -b fresh "$WT/fresh" origin/main
sweep
t "kept" has "KEPT    $WT/fresh: no commits of its own yet"
t "stays" test -d "$WT/fresh"

echo "== moved within the settle time"
wt recent; land recent
OUT=$(WORKTREE_SWEEP_SETTLE=3600 "$SH" "$TOOL" run 2>&1)
t "kept" has "KEPT    $WT/recent: it moved in the last 60 minutes"
sweep; t "removed without it" has "REMOVED $WT/recent"

echo "== detached"
q git -C "$M" worktree add --detach "$WT/detached" origin/main
sweep
t "kept" has "KEPT    $WT/detached: no branch checked out"

echo "== ignored files"
q git -C "$T/land" fetch -q origin; q git -C "$T/land" checkout -q main; q git -C "$T/land" reset -q --hard origin/main
printf '.env\nnode_modules/\n' > "$T/land/.gitignore"; q git -C "$T/land" add .gitignore; q git -C "$T/land" commit -m ignore; q git -C "$T/land" push -q origin main
q git -C "$M" fetch -q origin
wt envfile; land envfile; echo SECRET=1 > "$WT/envfile/.env"; mkdir -p "$WT/envfile/node_modules/x"; echo y > "$WT/envfile/node_modules/x/y"
wt deps; land deps; mkdir -p "$WT/deps/node_modules/x"; echo y > "$WT/deps/node_modules/x/y"
wt big; land big; head -c 40000 /dev/zero > "$WT/big/.env"
OUT=$(WORKTREE_SWEEP_MAX_BACKUP_KB=8 "$SH" "$TOOL" run 2>&1)
t "too large: kept" has "KEPT    $WT/big: ignored files of"
t "and names them" has ".env"
t "under the limit: removed" has "REMOVED $WT/envfile"
t "says where it copied them" has "ignored files copied to $WORKTREE_SWEEP_STATE/backup/repo/envfile-"
b=$(ls -d "$WORKTREE_SWEEP_STATE"/backup/repo/envfile-* 2>/dev/null | head -1)
t ".env copied" grep -qx SECRET=1 "$b/.env"
t "node_modules not copied" test ! -e "$b/node_modules"
t "only dependencies: removed, nothing copied" has "REMOVED $WT/deps (deps, in origin/main)"
t "no backup for it" test ! -e "$WORKTREE_SWEEP_STATE/backup/repo/deps-"*

echo "== remote branch moved on"
wt remmoved; land remmoved; S=$(tip remmoved)
q git -C "$T/land" fetch -q origin; q git -C "$T/land" checkout -q -B remmoved origin/remmoved
commit "$T/land" other.txt pushed-later; q git -C "$T/land" push -q origin remmoved
sweep
t "worktree removed" has "REMOVED $WT/remmoved"
t "remote branch left" has "left origin/remmoved: it is at"
t "remote branch still there" remote_has remmoved

echo "== a pull request based on the branch"
wt base; land base
printf '[{"number":12}]' > "$T/gh/based-base"
: > "$T/gh/calls"
sweep
t "moved onto main" has "moved pull request #12 onto main"
t "gh edit called" grep -q "gh pr edit 12 --base main" "$T/gh/calls"
t "then deleted" not remote_has base

echo "== gh unavailable"
wt nogh; squash nogh
OUT=$(GH_FAIL=1 "$SH" "$TOOL" run 2>&1)
t "kept" has "KEPT    $WT/nogh: not in origin/main, and gh could not be asked"
wt noghland; land noghland
OUT=$(GH_FAIL=1 "$SH" "$TOOL" run 2>&1)
t "ancestor test still works" has "REMOVED $WT/noghland"

echo "== a worktree directly under the root"
q git -C "$M" worktree add -b top "$WORKTREE_SWEEP_ROOT/top" origin/main
commit "$WORKTREE_SWEEP_ROOT/top" top.txt top; q git -C "$WORKTREE_SWEEP_ROOT/top" push -q origin top; land top
sweep
t "found and removed" has "REMOVED $WORKTREE_SWEEP_ROOT/top"
t "the main checkout is not swept" not has "$M:"

echo "== lock"
mkdir "$WORKTREE_SWEEP_STATE/lock"
sweep; t "a second sweep stops" has "another sweep is running"
rmdir "$WORKTREE_SWEEP_STATE/lock"

echo "== hook"
rm -f "$WORKTREE_SWEEP_STATE/last-run" "$WORKTREE_SWEEP_STATE/log"
wt viahook; land viahook
OUT=$(echo '{"hook_event_name":"SessionStart"}' | "$SH" "$TOOL" hook 2>&1); RC=$?
t "prints nothing, exits 0" test -z "$OUT" -a $RC = 0
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$WT/viahook" ] || break; sleep 0.5; done
t "sweeps in the background" test ! -e "$WT/viahook"
t "logs it" grep -q "REMOVED $WT/viahook" "$WORKTREE_SWEEP_STATE/log"
wt again; land again
OUT=$(echo '{}' | "$SH" "$TOOL" hook 2>&1); sleep 1
t "not again within the interval" test -d "$WT/again"
OUT=$(echo '{}' | WORKTREE_SWEEP_INTERVAL=0 "$SH" "$TOOL" hook 2>&1)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -e "$WT/again" ] || break; sleep 0.5; done
t "again once due" test ! -e "$WT/again"

echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
