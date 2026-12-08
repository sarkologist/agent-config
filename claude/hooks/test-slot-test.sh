#!/usr/bin/env bash
# test-slot-test.sh: self-contained tests for test-slot.sh. Builds throwaway repositories, slots and
# state under ${TMPDIR:-/tmp}; exits 1 if any case fails. The script runs under TEST_SLOT_TEST_SHELL
# (default /bin/bash, i.e. bash 3.2 on macOS). The label's script runs too where node is installed.

TOOL=$(cd "$(dirname "$0")" && pwd)/test-slot.sh
SH=${TEST_SLOT_TEST_SHELL:-/bin/bash}
TD=${TMPDIR:-/tmp}
T=$(mktemp -d "${TD%/}/test-slot-test.XXXXXX") || exit 2
T=$(cd "$T" && pwd -P)
trap 'rm -rf "${T:?}"' EXIT
export TEST_SLOT_ROOT=$T/slots TEST_SLOT_STATE=$T/state
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
unset CLAUDE_CODE_SESSION_ID TEST_SLOT_SESSION

PASS=0 FAIL=0
ok() { if [ "$2" = 0 ]; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1"; [ -n "$OUT" ] && echo "     $OUT"; fi; }
t() { local d=$1; shift; "$@" >/dev/null 2>&1; ok "$d" $?; }         # t DESC COMMAND...
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }           # has TEXT: in the last output
not() { ! "$@"; }
q() { "$@" >/dev/null 2>&1; }
slot() { OUT=$(cd "$2" && TEST_SLOT_SESSION=$1 "$SH" "$TOOL" "${@:3}" 2>&1); RC=$?; }   # slot SESSION DIR ARGS...
hook() {  # hook SESSION DIR [ACTIVE]
  OUT=$(jq -nc --arg s "$1" --arg c "$2" --argjson a "${3:-false}" '{hook_event_name:"Stop",session_id:$s,cwd:$c,stop_hook_active:$a}' | "$SH" "$TOOL" hook 2>&1); RC=$?
}
commit() { printf '%s\n' "$3" > "$1/$2"; q git -C "$1" add "$2"; q git -C "$1" commit -m "$2: $3"; }   # commit DIR FILE TEXT
short() { git -C "$1" rev-parse --short "${2:-HEAD}"; }

# An extension, its origin, and two worktrees of it.
R="$T/my ext" A=$T/a B=$T/b S="$TEST_SLOT_ROOT/my ext"
q git init -b main "$R"
cat > "$R/manifest.json" <<'J'
{"manifest_version": 2, "name": "Ext", "version": "1", "content_scripts": [{"matches": ["*://a.test/*"], "js": ["x.js"]}, {"matches": ["*://b.test/*", "*://a.test/*"], "js": ["x.js"]}]}
J
q git -C "$R" add manifest.json
commit "$R" x.js one
q git clone --bare "$R" "$T/origin.git"
q git -C "$R" remote add origin "$T/origin.git"
q git -C "$R" fetch origin
q git -C "$R" worktree add -b feat-a "$A"
q git -C "$R" worktree add -b feat-b "$B"
commit "$A" x.js from-a
commit "$B" x.js from-b

echo "== put"
slot s1 "$R" status;                    t "no slot yet" has "no test slot yet"
hook s1 "$R";                           t "the hook makes none" test -z "$OUT" -a ! -e "$S"
echo edit >> "$A/x.js"; slot s1 "$A" put; t "uncommitted changes are refused" test $RC = 1 -a ! -e "$S"
q git -C "$A" checkout x.js
slot s1 "$A" put;                       t "a branch goes in" test $RC = 0
t "its files, not the main checkout's" grep -q from-a "$S/x.js"
t "it is a copy, not a checkout" test ! -e "$S/.git"
t "it says which label to look for" has "feat-a $(short "$A")"
slot s1 "$A" status;                    t "status names the holder" has "session s1 (this one)"
q git -C "$R" commit --allow-empty -m x; echo later >> "$R/x.js"
t "work in a checkout doesn't reach it" grep -qx from-a "$S/x.js"
q git -C "$R" checkout x.js; q git -C "$R" reset --hard HEAD~1

echo "== one test at a time"
slot s2 "$B" put;                       t "another session is refused" test $RC = 1
t "told whose test it is" has 'session s1 put "feat-a'
t "the test stays" grep -q from-a "$S/x.js"
slot s2 "$B" release;                   t "it can't release it either" test $RC = 1
slot s2 "$B" put --take;                t "--take, once the user is done" test $RC = 0
t "its build is in" grep -q from-b "$S/x.js"
slot s1 "$A" put;                       t "then the first is refused" test $RC = 1
commit "$B" x.js from-b-2; slot s2 "$B" put; t "the holder may put again" grep -q from-b-2 "$S/x.js"
slot s2 "$R" put feat-a;                t "a branch by name" has "feat-a $(short "$A")"
slot s2 "$R" put no-such;               t "no such ref" test $RC = 1
t "leaves the slot as it was" grep -q from-a "$S/x.js"
slot "" "$A" put;                       t "without a session id, the checkout is the holder" test $RC = 1
mkdir -p "$TEST_SLOT_STATE/my ext/lock"; echo $$ > "$TEST_SLOT_STATE/my ext/lock/pid"
slot s2 "$R" put feat-b;                t "while another put runs: refused" has "another put or release is running"
sh -c 'echo $$' > "$TEST_SLOT_STATE/my ext/lock/pid"
slot s2 "$R" put feat-b;                t "a lock left by a dead one doesn't stop it" test $RC = 0
t "nothing is left beside the slot" test "$(ls -A "$TEST_SLOT_ROOT")" = "my ext"

echo "== the hook, during a test"
hook s2 "$B";                           t "the newest commit: silent" test -z "$OUT"
commit "$B" x.js from-b-3
hook s1 "$A";                           t "not the holder: silent" test -z "$OUT"
hook s2 "$B" true;                      t "already continuing: silent" test -z "$OUT"
hook s2 "$B";                           t "the branch moved on: the holder is told" has "behind its branch"
t "as a block" has '"decision":"block"'
hook s2 "$B";                           t "once" test -z "$OUT"
t "the test stays until it is put again" grep -q from-b-2 "$S/x.js"
slot s2 "$B" put
q git -C "$R" merge --no-ff feat-b -m merge; q git -C "$R" push origin main
hook s2 "$B";                           t "merged: the holder is told" has "is merged into origin/main"
t "still the test" grep -q "feat-b" "$S/manifest.json"

echo "== release and the default branch"
slot s2 "$B" release;                   t "back to the default branch" has "main $(short "$R" origin/main)"
slot s1 "$A" status;                    t "free" has "free"
hook s1 "$A";                           t "current: silent" test -z "$OUT"
commit "$R" x.js newer; q git -C "$R" push origin main
hook s1 "$A";                           t "the default branch moved on: the hook puts it in" grep -qx newer "$S/x.js"
t "and tells the user" has '"systemMessage"'
commit "$R" x.js unpushed
hook s1 "$A";                           t "commits not on origin don't go in" grep -qx newer "$S/x.js"
slot s1 "$A" put;                       t "free: anyone may put" test $RC = 0
hook s2 "$B";                           t "the hook leaves a test alone" grep -q from-a "$S/x.js"
q git -C "$T/origin.git" update-ref refs/heads/main "$(git -C "$R" rev-parse HEAD~1)"
hook s1 "$T";                           t "outside a repository: silent" test -z "$OUT" -a $RC = 0
OUT=$(echo nonsense | "$SH" "$TOOL" hook 2>&1); RC=$?; t "bad input: silent" test -z "$OUT" -a $RC = 0

echo "== the label on an extension"
n=$(short "$A") m=$S/manifest.json; OUT=$(cat "$m")
t "in its name" test "$(jq -r .name "$m")" = "Ext [feat-a $n]"
t "on every page it runs on" test "$(jq -c '.content_scripts[-1].matches' "$m")" = '["*://a.test/*","*://b.test/*"]'
t "its own scripts first" test "$(jq -r '.content_scripts[0].js[0]' "$m")" = x.js
if command -v node >/dev/null 2>&1; then
  shown() {  # shown MANIFEST-LABEL STYLE-LABEL -> what the page shows
    node -e '
      const [file, manifest, style] = process.argv.slice(1);
      let tag = null;
      globalThis.browser = { runtime: { getManifest: () => ({ name: `Ext [${manifest}]` }) } };
      globalThis.getComputedStyle = () => ({ getPropertyValue: () => ` "${style}"` });
      globalThis.document = { createElement: () => ({ style: {} }), documentElement: { append: (n) => (tag = n) } };
      (0, eval)(require("fs").readFileSync(file, "utf8"));
      console.log(tag ? tag.textContent : "nothing");' "$S/test-slot-label.js" "$1" "$2"
  }
  OUT=$(shown "feat-a $n" "feat-a $n"); t "a test build shows it" test "$OUT" = "feat-a $n"
  OUT=$(shown "feat-b 123" "feat-a $n"); t "an old manifest: says to reload" has "Reload the extension"
  OUT=$(shown "feat-a $n" "feat-b 123"); t "an old style: says to reload" has "Reload the extension"
  slot s1 "$A" release; l=$(cat "$TEST_SLOT_STATE/my ext/state.json" | jq -r .label)
  OUT=$(shown "$l" "$l"); t "the default branch shows nothing" test "$OUT" = nothing
  OUT=$(shown "feat-a $n" "$l"); t "unless the test is still partly loaded" has "Reload the extension"
fi

echo "== other projects"
P=$T/app; q git init -b main "$P"; commit "$P" a.txt one
slot s1 "$P" put;                       t "without a build step: the files and the label" grep -q "main $(short "$P")" "$TEST_SLOT_ROOT/app/TEST-SLOT.txt"
q git -C "$P" checkout -b old; q git -C "$P" checkout main
mkdir "$P/scripts"; printf '#!/bin/sh\necho "$TEST_SLOT_KIND $TEST_SLOT_LABEL" > built.txt\n' > "$P/scripts/test-slot-build"
q git -C "$P" add scripts/test-slot-build; q git -C "$P" commit -m build
slot s1 "$P" put;                       t "its build step runs in the copy" grep -q "test main $(short "$P")" "$TEST_SLOT_ROOT/app/built.txt"
t "not in the checkout" test ! -e "$P/built.txt"
slot s1 "$P" put old;                   t "a branch from before it: the default branch's is used" grep -q "test old $(short "$P" old)" "$TEST_SLOT_ROOT/app/built.txt"
q git -C "$P" checkout -b broken; printf '#!/bin/sh\necho oops; exit 1\n' > "$P/scripts/test-slot-build"
q git -C "$P" add scripts/test-slot-build; q git -C "$P" commit -m broken
slot s1 "$P" put;                       t "a build that fails is refused" test $RC = 1
t "and leaves the slot as it was" grep -q "test old" "$TEST_SLOT_ROOT/app/built.txt"
t "and nothing beside it" test "$(ls -A "$TEST_SLOT_ROOT" | wc -l | tr -d ' ')" = 2
mkdir "$T/other"; P2=$T/other/app; q git init -b main "$P2"; commit "$P2" a.txt two
slot s1 "$P2" put --take;               t "another project of the same name is refused" has "another project of the same name"
P3=$T/taken; q git init -b main "$P3"; commit "$P3" a.txt three; mkdir "$TEST_SLOT_ROOT/taken"; echo mine > "$TEST_SLOT_ROOT/taken/file"
slot s1 "$P3" put;                      t "a folder that isn't a slot is refused" test $RC = 1 -a -f "$TEST_SLOT_ROOT/taken/file"

echo; echo "$PASS passed, $FAIL failed"
[ $FAIL = 0 ]
