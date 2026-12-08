#!/usr/bin/env bash
# test-slot.sh: one folder per project that the user's browser or app loads, holding one build at a
# time, so that parallel sessions can't swap what the user is testing and the user can see what it is.
#
#   test-slot.sh put [--take] [<ref>]   put a commit in the slot for the user to test (default: the
#                                       checkout's HEAD). The slot is then this session's until released.
#   test-slot.sh release [--take]       the user is done testing: back to the default branch, as on origin
#   test-slot.sh status                 what the slot holds, for whom, since when
#   test-slot.sh hook                   Stop hook (below); reads the hook's JSON on stdin
#
# Run it in any checkout or worktree of the project. The slot is $TEST_SLOT_ROOT (default
# ~/test-slots)/<name of the project's main checkout>: a copy of the commit, never a checkout, so
# nothing anyone does in a checkout reaches it. A project has a slot once something was put there
# (`release` alone makes one holding the default branch).
#
# While one session's test is in the slot, another session's put or release is refused. It ends only
# when the user says so, not after a time: --take is for then, when the session that put it is gone.
#
# What a build is: the commit's files, then
#   scripts/test-slot-build, if the commit (else the default branch) has it: run in the copy, with
#     TEST_SLOT_LABEL ("<branch> <commit>") and TEST_SLOT_KIND (test or default) set, to build and to
#     show the label somewhere the user sees. If it fails, the slot stays as it was.
#   else, for a browser extension (manifest.json at the top), the label is added to its name and, on the
#     pages it runs on, shown in a corner. The browser may go on running some of the files it loaded
#     before: the label says to reload when the manifest, script and style it comes from are not of one
#     build. A default-branch build shows nothing unless so. No label at all: reload too.
#
# Stop hook: keeps the slot current, for sessions in a project that has one.
#   Free, and the default branch has moved on (as last fetched): puts it there and tells the user.
#   Holding this session's test, and its branch has moved on or was merged: tells the session, once.
#
# State: $TEST_SLOT_STATE (default ~/.claude/state/test-slots)/<name>/state.json:
#   {repo, kind, ref, commit, label, session, at}

ROOT=${TEST_SLOT_ROOT:-$HOME/test-slots}
STATE=${TEST_SLOT_STATE:-$HOME/.claude/state/test-slots}
BUILD=scripts/test-slot-build

die() { echo "test-slot: $*" >&2; exit 1; }
for c in jq git tar; do command -v $c >/dev/null 2>&1 || die "$c not found"; done

# project DIR -> sets MAIN (the main checkout), NAME, SLOT, DIR_, FILE; fails outside a repository
project() {
  local common
  common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "${common##*/}" = .git ] || return 1
  MAIN=${common%/.git}
  NAME=${MAIN##*/}
  case $NAME in ''|.*) return 1 ;; esac
  SLOT=$ROOT/$NAME DIR_=$STATE/$NAME FILE=$STATE/$NAME/state.json
}
g() { git -C "$MAIN" "$@"; }
get() { jq -r --arg k "$1" '.[$k] // ""' "$FILE" 2>/dev/null; }

# The default branch as on origin, or the local one without a remote.
default_ref() {
  local r
  r=$(g symbolic-ref -q --short refs/remotes/origin/HEAD) && g rev-parse -q --verify "$r^{commit}" >/dev/null && { echo "$r"; return; }
  for r in origin/main origin/master main master; do
    g rev-parse -q --verify "$r^{commit}" >/dev/null && { echo "$r"; return; }
  done
  return 1
}

# One at a time: a put and the hook's refresh would otherwise swap the folder under each other.
lock() {
  local pid
  mkdir -p "$DIR_" "$ROOT" || return 1
  if ! mkdir "$DIR_/lock" 2>/dev/null; then
    pid=$(cat "$DIR_/lock/pid" 2>/dev/null)
    [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null || return 1
    rm -f "$DIR_/lock/pid"; rmdir "$DIR_/lock" 2>/dev/null; mkdir "$DIR_/lock" 2>/dev/null || return 1
  fi
  echo $$ > "$DIR_/lock/pid"
  trap 'rm -f "$DIR_/lock/pid"; rmdir "$DIR_/lock" 2>/dev/null; [ -n "$NEW" ] && rm -rf "${NEW:?}"' EXIT
}

# label_extension DIR LABEL KIND: the label in an extension's name and on its pages
label_extension() {
  local m=$1/manifest.json
  jq --arg l "$2" '
    .name = "\(.name) [\($l)]"
    | if (.content_scripts // []) == [] then . else
        .content_scripts += [{matches: ([.content_scripts[].matches[]?] | unique), js: ["test-slot-label.js"], css: ["test-slot-label.css"], run_at: "document_end"}]
      end' "$m" > "$m.new" && mv "$m.new" "$m" || return 1
  printf ':root { --test-slot-label: %s; }\n' "$(jq -n --arg l "$2" '$l')" > "$1/test-slot-label.css"
  {
    printf 'const testSlot = %s;\n' "$(jq -nc --arg l "$2" --arg k "$3" '{label: $l, kind: $k}')"
    cat <<'JS'
// Which build this is (test-slot.sh in agent-config), in a corner of the page.
(() => {
  const { label, kind } = testSlot;
  const api = typeof browser === 'object' ? browser : chrome;
  const manifest = (api.runtime.getManifest().name.match(/\[([^\]]*)\]$/) || [])[1];
  const style = getComputedStyle(document.documentElement).getPropertyValue('--test-slot-label').trim().replace(/^(["'])(.*)\1$/, '$2');
  const mixed = manifest !== label || style !== label;
  if (kind !== 'test' && !mixed) return;
  const tag = document.createElement('div');
  tag.id = 'test-slot-label';
  tag.textContent = mixed ? `Reload the extension: ${label} is only partly loaded` : label;
  tag.style.cssText = `all: initial; position: fixed; left: 8px; bottom: 8px; z-index: 2147483647; padding: 3px 7px; border-radius: 4px; pointer-events: none; font: 12px/1.3 ui-monospace, monospace; color: #fff; background: ${mixed ? '#b00020' : '#1a56b0'};`;
  document.documentElement.append(tag);
})();
JS
  } > "$1/test-slot-label.js"
}

# fill KIND REF COMMIT SESSION: build COMMIT and swap it into the slot; the caller holds the lock
fill() {
  local kind=$1 ref=$2 commit=$3 session=$4 label short def script old
  short=$(g rev-parse --short "$commit") || return 1
  label=${ref:+${ref#origin/} }$short
  if [ -e "$SLOT" ] && [ ! -f "$FILE" ]; then echo "test-slot: $SLOT exists but isn't a slot; move it away" >&2; return 1; fi
  if [ -f "$FILE" ] && [ "$(get repo)" != "$MAIN" ]; then
    echo "test-slot: $SLOT is the slot of $(get repo), another project of the same name" >&2; return 1
  fi
  NEW=$(mktemp -d "$ROOT/.$NAME.XXXXXX") || return 1
  chmod 755 "$NEW"
  ( set -o pipefail; g archive "$commit" | tar -x -f - -C "$NEW" ) || { echo "test-slot: could not copy $label" >&2; return 1; }
  def=$(default_ref)
  script=$DIR_/build
  if g show "$commit:$BUILD" > "$script" 2>/dev/null || { [ -n "$def" ] && g show "$def:$BUILD" > "$script" 2>/dev/null; }; then
    chmod +x "$script"
    ( cd "$NEW" && TEST_SLOT_LABEL=$label TEST_SLOT_KIND=$kind "$script" </dev/null ) || {
      echo "test-slot: $BUILD failed for $label; the slot is as it was" >&2; return 1; }
  elif jq -e '.manifest_version and .name' "$NEW/manifest.json" >/dev/null 2>&1; then
    label_extension "$NEW" "$label" "$kind" || { echo "test-slot: could not label $label" >&2; return 1; }
  else
    printf '%s\n' "$label" > "$NEW/TEST-SLOT.txt"
  fi
  old=$ROOT/.$NAME.old.$$
  if [ -e "$SLOT" ]; then mv "$SLOT" "$old" || return 1; fi
  if ! mv "$NEW" "$SLOT"; then [ -e "$old" ] && mv "$old" "$SLOT"; return 1; fi
  NEW=
  rm -rf "${old:?}"
  jq -n --arg repo "$MAIN" --arg kind "$kind" --arg ref "$ref" --arg commit "$commit" --arg label "$label" --arg session "$session" \
    --argjson at "$(date +%s)" '$ARGS.named' > "$FILE.new" && mv "$FILE.new" "$FILE" || return 1
  LABEL=$label
}

ago() {
  local m=$((($(date +%s) - ${1:-0}) / 60))
  if [ $m -lt 120 ]; then echo "$m min ago"; elif [ $m -lt 2880 ]; then echo "$((m / 60)) hours ago"; else echo "$((m / 1440)) days ago"; fi
}

# Another session's test is in the slot.
held() { [ -f "$FILE" ] && [ "$(get kind)" = test ] && [ "$(get session)" != "$ME" ]; }
refuse_held() {
  die "session $(get session) put \"$(get label)\" in $SLOT $(ago "$(get at)") and the user may still be testing it. Ask the user. Once they say they are done with it, run this again with --take."
}

# The hook stays silent, and lets the session stop, whatever goes wrong.
hook() {
  local data cwd def tip ref commit why stamp
  data=$(cat)
  cwd=$(printf '%s' "$data" | jq -r '.cwd // ""' 2>/dev/null)
  ME=$(printf '%s' "$data" | jq -r '.session_id // ""' 2>/dev/null)
  [ -n "$cwd" ] && [ -n "$ME" ] && project "$cwd" && [ -f "$FILE" ] && [ "$(get repo)" = "$MAIN" ] || exit 0
  def=$(default_ref) && tip=$(g rev-parse "$def^{commit}" 2>/dev/null) || exit 0
  commit=$(get commit) ref=$(get ref)

  if [ "$(get kind)" = default ]; then
    [ "$commit" != "$tip" ] || exit 0
    lock || exit 0
    [ "$(get kind)" = default ] || exit 0   # (a put came first)
    if fill default "$def" "$tip" "" > "$DIR_/log" 2>&1; then
      jq -nc --arg m "The test slot $SLOT now holds $(get label). Reload it where you use it." '{systemMessage: $m}'
    elif [ "$(cat "$DIR_/failed" 2>/dev/null)" != "$tip" ]; then   # once per commit
      echo "$tip" > "$DIR_/failed"
      jq -nc --arg m "The test slot $SLOT still holds $(get label): updating it to $def failed. $(tail -n 3 "$DIR_/log")" '{systemMessage: $m}'
    fi
    exit 0
  fi

  [ "$(get session)" = "$ME" ] || exit 0
  [ "$(printf '%s' "$data" | jq -r '.stop_hook_active // false')" = true ] && exit 0
  why=
  if g merge-base --is-ancestor "$commit" "$tip" 2>/dev/null; then
    why="is merged into $def. If the user is done testing it, run \`test-slot.sh release\`"
  elif [ -n "$ref" ] && tip=$(g rev-parse -q --verify "refs/heads/$ref^{commit}") && [ "$tip" != "$commit" ]; then
    why="is behind its branch. If the user is to test the new commits, run \`test-slot.sh put $ref\` and tell them to reload"
  fi
  [ -n "$why" ] || exit 0
  stamp=$DIR_/told
  [ "$(cat "$stamp" 2>/dev/null)" = "$ME $commit $tip" ] && exit 0
  echo "$ME $commit $tip" > "$stamp"
  jq -nc --arg r "test-slot: $(get label), which you put in $SLOT, $why. Otherwise leave it." '{decision: "block", reason: $r}'
  exit 0
}

NEW= LABEL=
cmd=${1:-}; [ $# -gt 0 ] && shift
[ "$cmd" = hook ] && hook

take=0 arg=
for a in "$@"; do
  case $a in
    --take) take=1 ;;
    -*) die "unknown option $a" ;;
    *) [ -z "$arg" ] || die "one ref at most"; arg=$a ;;
  esac
done
case $cmd in put) ;; release|status) [ -z "$arg" ] || die "$cmd takes no ref" ;; *) die "usage: test-slot.sh put [--take] [<ref>] | release [--take] | status" ;; esac
project "$PWD" || die "run this in a git checkout of the project"
# Without a session id (a terminal, another agent), whoever works in this checkout.
ME=${TEST_SLOT_SESSION:-${CLAUDE_CODE_SESSION_ID:-$(git rev-parse --show-toplevel)}}

case $cmd in
  status)
    [ -f "$FILE" ] || { echo "$NAME has no test slot yet"; exit 0; }
    if [ "$(get kind)" = test ]; then who="being tested, put there by session $(get session)"; [ "$(get session)" = "$ME" ] && who="$who (this one)"
    else who="free"; fi
    echo "$SLOT: $(get label), $who, $(ago "$(get at)")" ;;

  put)
    if [ -n "$arg" ]; then
      commit=$(git rev-parse -q --verify "$arg^{commit}") || die "no commit $arg"
      ref=; g show-ref -q --verify "refs/heads/$arg" && ref=$arg
    else
      [ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes: commit them first, so that the label says exactly what the user tests"
      commit=$(git rev-parse -q --verify 'HEAD^{commit}') || die "no commit yet"
      ref=$(git symbolic-ref -q --short HEAD)
    fi
    lock || die "another put or release is running; try again"
    held && [ $take = 0 ] && refuse_held
    fill test "$ref" "$commit" "$ME" || exit 1
    echo "$SLOT now holds $LABEL, for this session's test."
    echo "Tell the user to reload it, the label they should see ($LABEL), and what to try. When they are done: test-slot.sh release" ;;

  release)
    lock || die "another put or release is running; try again"
    held && [ $take = 0 ] && refuse_held
    g remote get-url origin >/dev/null 2>&1 && { g fetch -q origin || echo "test-slot: could not fetch; using origin as last fetched" >&2; }
    def=$(default_ref) || die "can't tell the default branch"
    fill default "$def" "$(g rev-parse "$def^{commit}")" "" || exit 1
    echo "$SLOT is free and holds $LABEL. Tell the user to reload it." ;;
esac
