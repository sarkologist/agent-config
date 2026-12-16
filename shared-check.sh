#!/usr/bin/env bash
# shared-check.sh [TARGETS]: report every AGENTS.md whose copy of a shared block differs from
# shared/<block>.md. TARGETS defaults to shared/targets. Read-only; never fetches, so a remote ref
# is as fresh as the last fetch (the CI warnings below do ask GitHub, over the network). Blank lines just inside the markers are ignored (some formatters
# require them). Exit 1 if anything is missing or differs, or if TARGETS names no block.
#
# Also warns, without changing the exit code, about each target repository on GitHub that has CI
# workflows (at REF) but whose default branch requires no checks, by ruleset or branch protection
# (NOCHECKS); requires a check that ran neither on its latest commit nor on its latest merged pull
# request (STALE: it blocks every merge); or shows no check running at all (IDLE). This asks GitHub
# through gh; where gh cannot answer, or the repository is exempt (private on a free plan), it says
# SKIPPED.
#
# To change a shared rule: edit shared/<block>.md and its copies in this repository. The weekly run
# (feedback/weekly.md) pastes the block into the other target repositories.
set -u
R=$(cd "$(dirname "$0")" && pwd)
TARGETS=${1:-$R/shared/targets}
bad=0 n=0 seen=
NL='
'

ci_check() {  # ci_check <repo top> <ref>: the warnings above
  local top=$1 ref=$2 remote url r br out req ran sha c fail
  if [ "$ref" = - ]; then ls "$top"/.github/workflows/*.y*ml >/dev/null 2>&1 || return 0
  else git -C "$top" ls-tree --name-only "$ref" .github/workflows/ 2>/dev/null | grep -q . || return 0
  fi
  # the remote named in REF (upstream/main or refs/remotes/upstream/main reads upstream), else origin
  remote=${ref#refs/remotes/}; remote=${remote%%/*}
  case $ref in */*) git -C "$top" remote get-url "$remote" >/dev/null 2>&1 || remote=origin ;; *) remote=origin ;; esac
  url=$(git -C "$top" remote get-url "$remote" 2>/dev/null) || return 0
  case $url in
    https://github.com/*|git@github.com:*|ssh://git@github.com/*|ssh://git@ssh.github.com:443/*)
      r=${url#https://github.com/}; r=${r#git@github.com:}; r=${r#ssh://git@github.com/}
      r=${r#ssh://git@ssh.github.com:443/}; r=${r%/}; r=${r%.git} ;;
    *) return 0 ;;   # not on github.com, or behind an ssh host alias
  esac
  command -v gh >/dev/null 2>&1 || { echo "SKIPPED  $r: has CI, but gh is not installed"; return 0; }
  br=$(gh api "repos/$r" --jq .default_branch 2>/dev/null) \
    || { echo "SKIPPED  $r: has CI, but gh could not reach GitHub to see its required checks"; return 0; }
  # required checks: rulesets, then classic branch protection
  if ! out=$(gh api "repos/$r/rules/branches/$br" \
      --jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context' 2>&1); then
    case $out in
      *"Upgrade to GitHub Pro"*) echo "SKIPPED  $r: private, and GitHub requires checks there only on a paid plan (exempt)" ;;
      *) echo "SKIPPED  $r: could not read the rules on $br" ;;
    esac
    return 0
  fi
  req=$out
  if [ -z "$req" ]; then
    req=$(gh api "repos/$r/branches/$br" --jq '.protection.required_status_checks.contexts[]?' 2>/dev/null) \
      || { echo "SKIPPED  $r: could not read the branch protection on $br"; return 0; }
  fi
  # what ran: check runs and commit statuses on the branch tip and on the head of its latest merged
  # pull request (CI that runs only on pull requests, or skips some paths, reports only there)
  sha=$(gh api "repos/$r/pulls?state=closed&base=$br&sort=updated&direction=desc&per_page=50" \
    --jq '[.[] | select(.merged_at)] | max_by(.merged_at) | .head.sha // empty' 2>/dev/null) \
    || { echo "SKIPPED  $r: could not read the merged pull requests into $br"; return 0; }
  ran= fail=0
  for c in "$br" $sha; do
    out=$(gh api "repos/$r/commits/$c/check-runs?per_page=100" --jq '.check_runs[].name' 2>/dev/null) || fail=1
    ran="$ran$NL$out"
    out=$(gh api "repos/$r/commits/$c/status" --jq '.statuses[].context' 2>/dev/null) || fail=1
    ran="$ran$NL$out"
  done
  [ $fail = 0 ] || { echo "SKIPPED  $r: could not read which checks ran on $br"; return 0; }
  if [ -z "$req" ]; then
    if printf '%s\n' "$ran" | grep -q .; then
      echo "NOCHECKS $r: has CI, but its $br requires no checks, so a failing pull request can merge"
    else
      echo "IDLE     $r: has workflow files, but no check ran on $br or its latest merged pull request (Actions off?); requiring checks there would block every merge"
    fi
    return 0
  fi
  printf '%s\n' "$req" | while IFS= read -r c; do
    printf '%s\n' "$ran" | grep -qxF -- "$c" \
      || echo "STALE    $r: $br requires the check '$c', which ran neither on its latest commit nor on its latest merged pull request; if the job was renamed or removed, every merge is blocked"
  done
}

while IFS=$'\t' read -r dir ref blocks || [ -n "$dir" ]; do   # || keeps an unterminated last line
  case $dir in ''|'#'*) continue ;; esac
  [ -n "$blocks" ] || { echo "BADLINE  $dir: want DIR<TAB>REF<TAB>BLOCKS"; bad=1; continue; }
  dir=${dir/#\~/$HOME}
  file=AGENTS.md
  if [ "$ref" = - ] && [ "${dir##*/}" = CLAUDE.md ]; then
    file=CLAUDE.md
    dir=${dir%/*}
  fi
  if [ "$ref" = - ]; then text=$(cat "$dir/$file" 2>/dev/null) || text=
  else text=$(git -C "$dir" show "$ref:AGENTS.md" 2>/dev/null) || text=
  fi
  for b in $blocks; do
    got=$(printf '%s\n' "$text" | awk -v o="<!-- shared:$b -->" -v c="<!-- /shared:$b -->" \
      '$0 == c { f = 0 } f { l[++k] = $0 } $0 == o { f = 1; n++ }
       END { if (n != 1) exit 1; a = 1; while (a <= k && l[a] == "") a++
             while (k >= a && l[k] == "") k--; for (i = a; i <= k; i++) print l[i] }') || {
      echo "MISSING  $b in $dir/$file ($ref)"; bad=1; continue; }
    n=$((n+1))
    [ "$got" = "$(cat "$R/shared/$b.md")" ] && continue
    echo "DIFFERS  $b in $dir/$file ($ref):"
    diff <(printf '%s\n' "$got") "$R/shared/$b.md" | sed 's/^/    /'
    bad=1
  done
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || continue
  printf '%s\n' "$seen" | grep -qxF -- "$top" && continue   # once per repository
  seen="$seen$NL$top"
  ci_check "$top" "$ref"
done < "$TARGETS"
# An empty or unparsable targets file must not pass as "nothing differs".
[ $n = 0 ] && [ $bad = 0 ] && { echo "NOTHING  checked: no block copies found via $TARGETS"; bad=1; }
[ $bad = 0 ] && echo "OK       $n block copies match"
exit $bad
