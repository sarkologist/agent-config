#!/usr/bin/env bash
# test-slot.sh: one folder per project that the user's browser or app loads, holding one build at a
# time, so that parallel sessions can't swap what the user is testing and the user can see what it is.
#
#   test-slot.sh put [--take] [<ref>]   put a commit in the slot for the user to test (default: the
#                                       checkout's HEAD). The slot is then this session's until released.
#   test-slot.sh release [--take]       the user is done testing: back to the default branch, as on origin
#   test-slot.sh release --of <id>      the same, if the slot still holds that test (id: from status --json),
#                                       whoever's it is: for a button the user presses
#   test-slot.sh status                 what the slot holds, for whom, since when
#   test-slot.sh status --json          every project's test, and this project's slot if it is free, for the mod
#                                       that shows them (claude/skills/test-slot)
#   test-slot.sh hook                   Stop hook (below); reads the hook's JSON on stdin
#
# Run it in any checkout or worktree of the project. The slot is $TEST_SLOT_ROOT (default
# ~/test-slots)/<name of the project's main checkout>: a copy of the commit, never a checkout, so
# nothing anyone does in a checkout reaches it. A project has a slot once something was put there
# (`release` alone makes one holding the default branch). .test-slot-owner in it names the project;
# a folder without it is never replaced. To give the slot up, delete the folder.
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
#   Free, and the default branch has moved on (as last fetched): puts it there and tells the user. Each
#   commit is tried once; if it fails, the user is told, and `release` tries again.
#   Holding this session's test, and its branch has moved on, was merged or is gone: tells the session, once.
#
# State: $TEST_SLOT_STATE (default ~/.claude/state/test-slots)/<name>/state.json:
#   {repo, kind, ref, commit, label, session, at}

ROOT=${TEST_SLOT_ROOT:-$HOME/test-slots}
STATE=${TEST_SLOT_STATE:-$HOME/.claude/state/test-slots}
BUILD=scripts/test-slot-build

die() { echo "test-slot: $*" >&2; exit 1; }
for c in jq git tar perl; do command -v $c >/dev/null 2>&1 || die "$c not found"; done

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

# The slot is there, and this project's.
owned() { [ -d "$SLOT" ] && [ ! -L "$SLOT" ] && [ ! -e "$SLOT/.git" ] && [ "$(cat "$SLOT/.test-slot-owner" 2>/dev/null)" = "$MAIN" ]; }

# One at a time: a put and the hook's refresh would otherwise swap the folder under each other. The
# lock is on the open file, so it goes with this process, however that ends.
lock() {
  mkdir -p "$DIR_" "$ROOT" || return 1
  exec 9>>"$DIR_/lock" || return 1
  perl -e 'use Fcntl ":flock"; open(my $f, ">>&=", 9) or exit 1; flock($f, LOCK_EX | LOCK_NB) or exit 1' || return 1
  trap 'rm -rf "${ROOT:?}/.work/${NAME:?}"' EXIT   # (names don't start with a dot)
}

# label_extension DIR LABEL KIND: the label in an extension's name and on the pages it runs on
label_extension() {
  local m=$1/manifest.json
  jq --arg l "$2" '
    .name = "\(.name) [\($l)]"
    | .content_scripts as $own
    | if ($own // []) == [] then . else
        .content_scripts += ([$own[] | with_entries(select(.key | IN("matches", "exclude_matches", "include_globs", "exclude_globs")))] | unique
          | map(. + {js: ["test-slot-label.js"], css: ["test-slot-label.css"], run_at: "document_end"}))
      end' "$m" > "$m.new" && mv "$m.new" "$m" || return 1
  printf ':root { --test-slot-label: %s; }\n' "$(jq -n --arg l "$2" '$l')" > "$1/test-slot-label.css"
  {
    printf 'var testSlot = %s;\n' "$(jq -nc --arg l "$2" --arg k "$3" '{label: $l, kind: $k}')"
    cat <<'JS'
// Which build this is (test-slot.sh in agent-config), in a corner of the page.
(() => {
  if (document.getElementById('test-slot-label')) return;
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

# fill KIND REF COMMIT SESSION: build COMMIT and swap it into the slot; the caller holds the lock.
# Sets LABEL, and WHERE the user sees it.
fill() {
  local kind=$1 ref=$2 commit=$3 session=$4 label short def work new
  short=$(g rev-parse --short "$commit") || return 1
  label=${ref:+${ref#origin/} }$short
  if [ -e "$SLOT" ] || [ -L "$SLOT" ]; then
    owned || { echo "test-slot: $SLOT isn't a test slot of $MAIN (perhaps another project of the same name has it); not touching it" >&2; return 1; }
  fi
  work=${ROOT:?}/.work/${NAME:?} new=$work/new
  rm -rf "$work" && mkdir -p "$new" || return 1
  ( set -o pipefail; g archive "$commit" | tar -x -f - -C "$new" ) || { echo "test-slot: could not copy $label" >&2; return 1; }
  if [ ! -f "$new/$BUILD" ] && def=$(default_ref) && g cat-file -e "$def:$BUILD" 2>/dev/null; then
    mkdir -p "$new/${BUILD%/*}" && g show "$def:$BUILD" > "$new/$BUILD" || return 1
  fi
  if [ -f "$new/$BUILD" ]; then
    chmod +x "$new/$BUILD"
    ( cd "$new" && TEST_SLOT_LABEL=$label TEST_SLOT_KIND=$kind "./$BUILD" </dev/null 9>&- ) || {
      echo "test-slot: $BUILD failed for $label; the slot is as it was" >&2; return 1; }
    WHERE="where $BUILD shows it"
  elif [ -f "$new/manifest.json" ] && ! jq -e . "$new/manifest.json" >/dev/null 2>&1; then
    echo "test-slot: can't read manifest.json of $label (comments in it?), so can't label it; the slot is as it was. $BUILD could build it." >&2; return 1
  elif jq -e 'type == "object" and .manifest_version and .name' "$new/manifest.json" >/dev/null 2>&1; then
    label_extension "$new" "$label" "$kind" || { echo "test-slot: could not label $label" >&2; return 1; }
    WHERE="in the extension's name"
    jq -e '(.content_scripts // []) != []' "$new/manifest.json" >/dev/null && WHERE="in the bottom left corner of the pages it runs on"
  else
    printf '%s\n' "$label" > "$new/TEST-SLOT.txt" || return 1
    WHERE="only in TEST-SLOT.txt, nowhere on screen"
  fi
  printf '%s\n' "$MAIN" > "$new/.test-slot-owner" || return 1
  jq -n --arg repo "$MAIN" --arg kind "$kind" --arg ref "$ref" --arg commit "$commit" --arg label "$label" --arg session "$session" \
    --argjson at "$(date +%s)" '$ARGS.named' > "$FILE.new" || return 1
  # The slot and its state change together, or neither does.
  FIRST=1
  if [ -e "$SLOT" ]; then FIRST=0; mv "$SLOT" "$work/old" || return 1; fi
  if ! mv "$new" "$SLOT"; then
    [ $FIRST = 1 ] || mv "$work/old" "$SLOT"
    return 1
  fi
  if ! mv -f "$FILE.new" "$FILE"; then
    mv "$SLOT" "$work/undone"; [ $FIRST = 1 ] || mv "$work/old" "$SLOT"
    echo "test-slot: could not write $FILE; the slot is as it was" >&2; return 1
  fi
  rm -f "$DIR_/tried"
  LABEL=$label
}

ago() {
  local m=$((($(date +%s) - ${1:-0}) / 60))
  if [ $m -lt 120 ]; then echo "$m min ago"; elif [ $m -lt 2880 ]; then echo "$((m / 60)) hours ago"; else echo "$((m / 1440)) days ago"; fi
}

# The time of day, with the day if it isn't today.
since() { perl -MPOSIX=strftime -e '@t = localtime $ARGV[0]; @n = localtime; print strftime("$t[7] $t[5]" eq "$n[7] $n[5]" ? "%H:%M" : "%d %b %H:%M", @t)' "${1:-0}"; }

# Another session's test is in the slot.
held() { owned && [ -f "$FILE" ] && [ "$(get kind)" = test ] && [ "$(get session)" != "$ME" ]; }
refuse_held() {
  die "session $(get session) put \"$(get label)\" in $SLOT $(ago "$(get at)") and the user may still be testing it. Ask the user. Once they say they are done with it, run this again with --take."
}

# The hook stays silent, and lets the session stop, whatever goes wrong.
hook() {
  local data cwd def tip now ref commit why stamp tried
  data=$(cat)
  cwd=$(printf '%s' "$data" | jq -r '.cwd // ""' 2>/dev/null)
  ME=$(printf '%s' "$data" | jq -r '.session_id // ""' 2>/dev/null)
  [ -n "$cwd" ] && [ -n "$ME" ] && project "$cwd" && [ -f "$FILE" ] && owned || exit 0
  def=$(default_ref) && tip=$(g rev-parse "$def^{commit}" 2>/dev/null) || exit 0
  commit=$(get commit) ref=$(get ref)

  if [ "$(get kind)" = default ]; then
    tried=$(cat "$DIR_/tried" 2>/dev/null)
    [ "$commit" != "$tip" ] && [ "$tried" != "$tip told" ] || exit 0
    lock || exit 0
    [ "$(get kind)" = default ] && [ "$(get commit)" != "$tip" ] || exit 0   # (a put or another hook came first)
    if [ "$(cat "$DIR_/tried" 2>/dev/null)" = "$tip" ]; then echo "It was cut short (the hook's timeout?)." > "$DIR_/log"
    else
      echo "$tip" > "$DIR_/tried" || exit 0
      if fill default "$def" "$tip" "" > "$DIR_/log" 2>&1; then
        jq -nc --arg m "The test slot $SLOT now holds $LABEL. Reload it where you use it." '{systemMessage: $m}'
        exit 0
      fi
    fi
    echo "$tip told" > "$DIR_/tried"
    jq -nc --arg m "The test slot $SLOT still holds $(get label): updating it to $def failed. $(tail -n 3 "$DIR_/log")" '{systemMessage: $m}'
    exit 0
  fi

  [ "$(get session)" = "$ME" ] || exit 0
  [ "$(printf '%s' "$data" | jq -r '.stop_hook_active // false')" = true ] && exit 0
  if g merge-base --is-ancestor "$commit" "$tip" 2>/dev/null; then
    now=merged why="is merged into $def. If the user is done testing it, run \`test-slot.sh release\`"
  elif [ -z "$ref" ]; then exit 0
  elif ! now=$(g rev-parse -q --verify "refs/heads/$ref^{commit}"); then
    now=gone why="is of a branch that is gone, merged perhaps. If the user is done testing it, run \`test-slot.sh release\`"
  elif [ "$now" != "$commit" ]; then
    why="is behind its branch. If the user is to test the new commits, run \`test-slot.sh put $ref\` and tell them to reload"
  else exit 0
  fi
  stamp=$DIR_/told
  [ "$(cat "$stamp" 2>/dev/null)" = "$ME $commit $now" ] && exit 0
  echo "$ME $commit $now" > "$stamp" || exit 0
  jq -nc --arg r "test-slot: $(get label), which you put in $SLOT, $why. Otherwise leave it." '{decision: "block", reason: $r}'
  exit 0
}

# A session's title, from its transcript: the one it was given, else the generated one, else nothing.
title() {
  local f
  for f in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/projects/*/"$1.jsonl"; do
    [ -f "$f" ] || continue
    grep -hE '"type":"(custom|ai)-title"' "$f" 2>/dev/null | jq -rs '(map(.customTitle // empty) | last) // (map(.aiTitle // empty) | last) // ""' 2>/dev/null
    return
  done
}

# What a commit brought: its subject or, for GitHub's merge of a pull request, that one's title and number.
# No control characters, for which Claude Code refuses to draw a mod's row, and not too long for an argument.
brought() {
  local s n b
  s=$(g log -1 --format=%s "$1" 2>/dev/null)
  case $s in "Merge pull request #"*)
    n=${s#Merge pull request } b=$(g log -1 --format=%b "$1" | sed -n 1p)
    [ -z "$b" ] || s="$b (${n%% *})" ;;
  esac
  printf '%s' "$s" | jq -Rrs '.[:200] | gsub("\\p{Cc}+"; " ")'
}

# {dir, repo, tests, free}: where the state files are, the project of this folder ("" if none), each project's
# test (`here`: in that project), and that project's slot if it is free, else null.
slots_json() {
  local here= free= f def
  if project "$PWD"; then
    here=$MAIN
    [ -f "$FILE" ] && [ "$(get kind)" = default ] && owned &&
      free=$(jq -c --arg name "$NAME" --arg since "$(since "$(get at)")" --arg latest "$(brought "$(get commit)")" --arg slot "$SLOT" \
        '{name: $name, repo, slot: $slot, commit, label, since: $since, latest: $latest}' "$FILE")
  fi
  for f in "$STATE"/*/state.json; do
    [ -f "$f" ] && [ "$(jq -r '.kind' "$f" 2>/dev/null)" = test ] && project "$(jq -r '.repo' "$f")" && [ "$FILE" = "$f" ] && owned || continue
    def=$(default_ref) || def=
    jq -c --arg name "$NAME" --arg slot "$SLOT" --arg here "$here" --arg me "$ME" --arg base "$def" \
      --arg title "$(title "$(get session)")" --arg since "$(since "$(get at)")" \
      '{id: "\(.at) \(.commit) \(.session)", name: $name, repo, slot: $slot, label, since: $since, title: $title,
        here: (.repo == $here), mine: (.session == $me), base: $base}' "$f"
  done | jq -sc --arg dir "$STATE" --arg repo "$here" --argjson free "${free:-null}" '{dir: $dir, repo: $repo, tests: ., free: $free}'
}

LABEL= WHERE= FIRST=0
first_time() { [ $FIRST = 0 ] || echo "The slot is new: the user has to load $SLOT, once, in the browser or app they test in, in place of the folder it loads now."; }
cmd=${1:-}; [ $# -gt 0 ] && shift
[ "$cmd" = hook ] && hook

take=0 arg= of= json=0
while [ $# -gt 0 ]; do
  case $cmd:$1 in
    put:--take|release:--take) take=1 ;;
    release:--of) [ -n "${2:-}" ] || die "--of needs a test's id"; of=$2; shift ;;
    status:--json) json=1 ;;
    *:-*) die "unknown option $1" ;;
    *) [ -z "$arg" ] || die "one ref at most"; arg=$1 ;;
  esac
  shift
done
case $cmd in put) ;; release|status) [ -z "$arg" ] || die "$cmd takes no ref" ;; *) die "usage: test-slot.sh put [--take] [<ref>] | release [--take | --of <id>] | status [--json]" ;; esac
# Without a session id (a terminal, another agent), whoever works in this checkout.
ME=${TEST_SLOT_SESSION:-${CLAUDE_CODE_SESSION_ID:-${CODEX_THREAD_ID:-$(git rev-parse --show-toplevel 2>/dev/null)}}}
[ $json = 0 ] || { slots_json; exit; }
project "$PWD" || die "run this in a git checkout of the project"

case $cmd in
  status)
    owned && [ -f "$FILE" ] || { echo "$NAME has no test slot yet"; exit 0; }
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
    first_time
    echo "Tell the user to reload it, the label they should see ($LABEL, $WHERE), and what to try. When they are done: test-slot.sh release" ;;

  release)
    lock || die "another put or release is running; try again"
    if [ -n "$of" ]; then
      owned && [ "$(get kind)" = test ] && [ "$(get at) $(get commit) $(get session)" = "$of" ] || die "that test is no longer in $SLOT"
    else held && [ $take = 0 ] && refuse_held; fi
    g remote get-url origin >/dev/null 2>&1 && { g fetch -q origin || echo "test-slot: could not fetch; using origin as last fetched" >&2; }
    def=$(default_ref) || die "can't tell the default branch"
    fill default "$def" "$(g rev-parse "$def^{commit}")" "" || exit 1
    echo "$SLOT is free and holds $LABEL. Tell the user to reload it."
    first_time ;;
esac
