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
unset CODEX_THREAD_ID CLAUDE_CODE_SESSION_ID TEST_SLOT_SESSION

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
beside() { ls -A "$TEST_SLOT_ROOT/.work" 2>/dev/null; ls "$TEST_SLOT_ROOT"; }   # the slots, and any build left over
short() { git -C "$1" rev-parse --short "${2:-HEAD}"; }

# An extension, its origin, and two worktrees of it.
R="$T/my ext" A=$T/a B=$T/b S="$TEST_SLOT_ROOT/my ext"
q git init -b main "$R"
cat > "$R/manifest.json" <<'J'
{"manifest_version": 2, "name": "Ext", "version": "1", "content_scripts": [{"matches": ["*://a.test/*"], "js": ["x.js"]}, {"matches": ["*://b.test/*", "*://a.test/*"], "exclude_matches": ["*://b.test/not/*"], "js": ["x.js"]}]}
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

echo "== Codex ownership"
CODEX_THREAD_ID=one slot "" "$A" put; t "first thread puts a build" test $RC = 0
CODEX_THREAD_ID=two slot "" "$A" put; t "another thread in the same checkout cannot replace it" test $RC = 1
CODEX_THREAD_ID=two slot "" "$A" release; t "or release it" test $RC = 1
CODEX_THREAD_ID=one slot "" "$R" status; t "the same thread owns it across worktrees" has "session one (this one)"
CODEX_THREAD_ID=one slot "" "$R" release; t "owner can release" test $RC = 0
rm -rf "$S" "$TEST_SLOT_STATE/my ext"

echo "== put"
slot s1 "$R" status;                    t "no slot yet" has "no test slot yet"
hook s1 "$R";                           t "the hook makes none" test -z "$OUT" -a ! -e "$S"
echo edit >> "$A/x.js"; slot s1 "$A" put; t "uncommitted changes are refused" test $RC = 1 -a ! -e "$S"
q git -C "$A" checkout x.js
slot s1 "$A" put;                       t "a branch goes in" test $RC = 0
t "its files, not the main checkout's" grep -q from-a "$S/x.js"
t "it is a copy, not a checkout" test ! -e "$S/.git"
t "it says which label to look for" has "feat-a $(short "$A"), in the bottom left corner"
t "and that the slot is new" has "has to load $S, once"
slot s1 "$A" put;                       t "only the first time" not has "once"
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
perl -e 'use Fcntl ":flock"; open(my $f, ">>", shift) or die; flock($f, LOCK_EX) or die; open(my $r, ">", shift); close $r; sleep 60' "$TEST_SLOT_STATE/my ext/lock" "$T/locked" &
other=$!; for i in 1 2 3 4 5 6 7 8 9 10; do [ -e "$T/locked" ] && break; sleep 0.2; done
slot s2 "$R" put feat-b;                t "while another put runs: refused" has "another put or release is running"
kill -9 $other; wait $other 2>/dev/null
slot s2 "$R" put feat-b;                t "a killed one leaves no lock behind" test $RC = 0
t "nothing is left beside the slot" test "$(beside)" = "my ext"
for i in 1 2 3 4 5 6 7 8; do q git -C "$R" branch p$i main; (cd "$R" && TEST_SLOT_SESSION=s2 "$SH" "$TOOL" put p$i >/dev/null 2>&1) & done; wait
t "puts at once: the slot and its state agree" test "$(jq -r .name "$S/manifest.json")" = "Ext [$(jq -r .label "$TEST_SLOT_STATE/my ext/state.json")]"
t "and none is inside another" test ! -e "$S/new" -a "$(beside)" = "my ext"
slot s2 "$R" put feat-b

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
commit "$R" y.js another; q git -C "$R" push origin main
hook s2 "$B";                           t "once, though the default branch moves on" test -z "$OUT"
t "still the test" grep -q "feat-b" "$S/manifest.json"
q git -C "$R" branch squashed feat-a; slot s2 "$R" put squashed; q git -C "$R" branch -D squashed
hook s2 "$B";                           t "its branch is gone (a squash merge): the holder is told" has "branch that is gone"
hook s2 "$B";                           t "once" test -z "$OUT"

echo "== for the mod"
j() { [ "$(printf '%s' "$OUT" | jq -r "$1")" = "$2" ]; }
export CLAUDE_CONFIG_DIR=$T/config; mkdir -p "$CLAUDE_CONFIG_DIR/projects/p"
slot s2 "$B" put
printf '%s\n' '{"type":"custom-title","customTitle":"Old"}' '{"type":"user"}' '{"type":"custom-title","customTitle":"Dots \"x\""}' > "$CLAUDE_CONFIG_DIR/projects/p/s2.jsonl"
slot s2 "$B" status --json;             t "the test, this session's, in this project" j '.tests[0] | "\(.name) \(.label) \(.here) \(.mine) \(.base)"' "my ext feat-b $(short "$B") true true origin/main"
t "where the state is" j .dir "$TEST_SLOT_STATE"
t "the session's last title" j '.tests[0].title' 'Dots "x"'
printf '%s\n' '{"type":"ai-title","aiTitle":"Made up"}' > "$CLAUDE_CONFIG_DIR/projects/p/s2.jsonl"
slot s2 "$B" status --json;             t "else the generated one" j '.tests[0].title' 'Made up'
ID=$(printf '%s' "$OUT" | jq -r '.tests[0].id')
slot s1 "$T" status --json;             t "outside a project too" j '.tests[0] | "\(.here) \(.mine)"' "false false"
slot s1 "$A" put --take; slot s1 "$A" release --of "$ID"
t "--of another test than the one there: refused" test $RC = 1
t "that one stays" grep -q "feat-a" "$S/manifest.json"
slot s1 "$A" status --json; ID=$(printf '%s' "$OUT" | jq -r '.tests[0].id'); t "no title: none" j '.tests[0].title' ""
slot s2 "$B" release --of "$ID";        t "--of the one there: freed, whoever's it is" test $RC = 0
slot s2 "$B" status --json;             t "a free slot isn't among the tests" j '.tests | length' 0
t "this project's free slot: the default branch and what its last commit brought" j '.free | "\(.name) \(.repo) \(.label): \(.latest)"' "my ext $R main $(short "$R" origin/main): $(git -C "$R" log -1 --format=%s origin/main)"
t "its commit" j .free.commit "$(git -C "$R" rev-parse origin/main)"
t "its folder, and the project's" j '"\(.free.slot) \(.repo)"' "$S $R"
slot s2 "$T" status --json;             t "outside its project: none" j '"\(.free) \(.repo)"' "null "
slot s2 "$B" put --of x;                t "--of is release's" test $RC = 1
slot s2 "$B" put
slot s2 "$B" status --json;             t "a slot with a test isn't free" j .free null
PR=$T/merged; q git init -b main "$PR"; commit "$PR" a.txt one
q git -C "$PR" commit --allow-empty -m 'Merge pull request #12 from me/dots' -m 'A "blue" dot' -m 'More.'
slot s1 "$PR" status --json;            t "no slot yet: none free" j .free null
slot s1 "$PR" release; slot s1 "$PR" status --json
t "a merged pull request: its title and number" j .free.latest 'A "blue" dot (#12)'
q git -C "$PR" commit --allow-empty -m 'Merge pull request #13 from me/x'; slot s1 "$PR" release; slot s1 "$PR" status --json
t "without a title: the subject" j .free.latest 'Merge pull request #13 from me/x'
printf 'a \033[31mred\033[0m \302\233 one\a' | q git -C "$PR" commit --allow-empty -F -; slot s1 "$PR" release; slot s1 "$PR" status --json
t "control characters are left out" j .free.latest 'a  [31mred [0m   one '
perl -e 'print "\"" x 600000' | q git -C "$PR" commit --allow-empty -F -; slot s1 "$PR" release; slot s1 "$PR" status --json
t "a huge subject is cut" j '.free.latest | length' 200
rm -rf "${TEST_SLOT_ROOT:?}/merged" "${TEST_SLOT_STATE:?}/merged"
unset CLAUDE_CONFIG_DIR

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
t "on the pages it runs on" test "$(jq -c '[.content_scripts[2:][].matches] | sort' "$m")" = '[["*://a.test/*"],["*://b.test/*","*://a.test/*"]]'
t "not on those it leaves out" test "$(jq -c '[.content_scripts[2:][] | select(.exclude_matches == ["*://b.test/not/*"])] | length' "$m")" = 1
t "its own scripts first" test "$(jq -r '.content_scripts[0].js[0]' "$m")" = x.js
if command -v node >/dev/null 2>&1; then
  shown() {  # shown MANIFEST-LABEL STYLE-LABEL -> what the page shows
    node -e '
      const [file, manifest, style] = process.argv.slice(1);
      let tag = null, count = 0;
      globalThis.browser = { runtime: { getManifest: () => ({ name: `Ext [${manifest}]` }) } };
      globalThis.getComputedStyle = () => ({ getPropertyValue: () => ` "${style}"` });
      globalThis.document = { getElementById: () => tag, createElement: () => ({ style: {} }), documentElement: { append: (n) => { tag = n; count++; } } };
      for (const again of [0, 1]) (0, eval)(require("fs").readFileSync(file, "utf8")); // (two entries match the page)
      console.log(tag ? tag.textContent : "nothing", count > 1 ? "twice" : "");' "$S/test-slot-label.js" "$1" "$2"
  }
  shown1() { shown "$@" | sed 's/ $//'; }
  OUT=$(shown1 "feat-a $n" "feat-a $n"); t "a test build shows it" test "$OUT" = "feat-a $n"
  OUT=$(shown "feat-b 123" "feat-a $n"); t "an old manifest: says to reload" has "Reload the extension"
  OUT=$(shown "feat-a $n" "feat-b 123"); t "an old style: says to reload" has "Reload the extension"
  slot s1 "$A" release; l=$(cat "$TEST_SLOT_STATE/my ext/state.json" | jq -r .label)
  OUT=$(shown1 "$l" "$l"); t "the default branch shows nothing" test "$OUT" = nothing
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
t "and nothing beside it" test "$(beside | wc -l | tr -d ' ')" = 2
q git -C "$P" checkout -b own-dir main; printf '#!/bin/sh\ncd "$(dirname "$0")/.." && echo here > where.txt\n' > "$P/scripts/test-slot-build"
q git -C "$P" add scripts/test-slot-build; q git -C "$P" commit -m own-dir
slot s1 "$P" put;                       t "a build step that goes by its own path is in the copy too" test -f "$TEST_SLOT_ROOT/app/where.txt"
printf '{\n  // a comment\n  "manifest_version": 3, "name": "X"\n}\n' > "$T/commented"
P4=$T/commented-ext; q git init -b main "$P4"; commit "$P4" manifest.json "$(cat "$T/commented")"
slot s1 "$P4" put;                      t "a manifest it can't read is refused, not left unlabelled" has "can't read manifest.json"
t "no slot comes of it" test ! -e "$TEST_SLOT_ROOT/commented-ext"
mkdir "$T/other"; P2=$T/other/app; q git init -b main "$P2"; commit "$P2" a.txt two
slot s1 "$P2" put --take;               t "another project of the same name is refused" has "isn't a test slot of $P2"
P3=$T/taken; q git init -b main "$P3"; commit "$P3" a.txt three; mkdir "$TEST_SLOT_ROOT/taken"; echo mine > "$TEST_SLOT_ROOT/taken/file"
slot s1 "$P3" put;                      t "a folder that isn't a slot is refused" test $RC = 1 -a -f "$TEST_SLOT_ROOT/taken/file"

echo "== a default branch that doesn't build"
D=$T/flaky; q git init -b main "$D"; commit "$D" a.txt one; mkdir "$D/scripts"
printf '#!/bin/sh\necho run >> "%s/runs"\n[ ! -e fail ]\n' "$T" > "$D/scripts/test-slot-build"
q git -C "$D" add scripts/test-slot-build; q git -C "$D" commit -m build
slot s1 "$D" release; commit "$D" fail yes; : > "$T/runs"
hook s1 "$D";                           t "the user is told" has "updating it to main failed"
hook s1 "$D"; hook s2 "$D";             t "it isn't built again at every stop" test "$(wc -l < "$T/runs" | tr -d ' ')" = 1
t "nor told again" test -z "$OUT"
t "the slot is as it was" test ! -e "$TEST_SLOT_ROOT/flaky/fail"
q git -C "$D" rm fail; q git -C "$D" commit -m fixed
hook s1 "$D";                           t "the next commit is tried" has "now holds main $(short "$D")"
commit "$D" a.txt two; git -C "$D" rev-parse HEAD > "$TEST_SLOT_STATE/flaky/tried"; : > "$T/runs"
hook s1 "$D";                           t "one cut short is not tried again" test ! -s "$T/runs"
t "and the user is told" has "cut short"
slot s1 "$D" release;                   t "release tries again" grep -qx two "$TEST_SLOT_ROOT/flaky/a.txt"

echo "== what isn't its own"
before=$(cat "$TEST_SLOT_STATE/flaky/state.json"); commit "$D" a.txt three
chmod 555 "$TEST_SLOT_STATE/flaky"; slot s1 "$D" put; chmod 755 "$TEST_SLOT_STATE/flaky"
t "state that can't be written: refused" test $RC = 1
t "the slot and its state are as they were" test "$(cat "$TEST_SLOT_ROOT/flaky/a.txt")$(cat "$TEST_SLOT_STATE/flaky/state.json")" = "two$before"
rm -rf "${TEST_SLOT_ROOT:?}/flaky"; mkdir "$TEST_SLOT_ROOT/flaky"; echo mine > "$TEST_SLOT_ROOT/flaky/notes"
slot s1 "$D" put;                       t "a folder put where the slot was: refused" test $RC = 1
hook s1 "$D";                           t "the hook leaves it too" test -z "$OUT" -a -f "$TEST_SLOT_ROOT/flaky/notes"
OUT=$(cd "$D" && TEST_SLOT_ROOT=$T TEST_SLOT_SESSION=s1 "$SH" "$TOOL" put 2>&1); RC=$?
t "a slot that would be the checkout itself: refused" test $RC = 1 -a -d "$D/.git"
rm -rf "${TEST_SLOT_ROOT:?}/flaky"; ln -s "$D" "$TEST_SLOT_ROOT/flaky"
slot s1 "$D" put;                       t "a link: refused" test $RC = 1 -a -d "$D/.git"
rm "$TEST_SLOT_ROOT/flaky"; hook s1 "$D"; t "a slot the user deleted stays deleted" test ! -e "$TEST_SLOT_ROOT/flaky"

echo; echo "$PASS passed, $FAIL failed"
[ $FAIL = 0 ]
