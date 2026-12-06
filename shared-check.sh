#!/usr/bin/env bash
# shared-check.sh [TARGETS]: report every AGENTS.md whose copy of a shared block differs from
# shared/<block>.md. TARGETS defaults to shared/targets. Read-only; never fetches, so a remote ref
# is as fresh as the last fetch. Blank lines just inside the markers are ignored (some formatters
# require them). Exit 1 if anything is missing or differs, or if TARGETS names no block.
#
# Also warns, without changing the exit code, about each target repository on GitHub that has CI
# workflows (at REF) but whose default branch requires no checks (NOCHECKS), or requires a check that
# did not run on its latest commit (STALE: it blocks every merge). This asks GitHub through gh;
# without a signed-in gh it says SKIPPED.
#
# To change a shared rule: edit shared/<block>.md, commit, then paste the block into each target
# repository under that repository's own workflow (branch and PR where it uses them).
set -u
R=$(cd "$(dirname "$0")" && pwd)
TARGETS=${1:-$R/shared/targets}
bad=0 n=0 seen=
NL='
'

ci_check() {  # ci_check <repo top> <ref>: the warnings above
  local top=$1 ref=$2 remote url r br out req ran c
  if [ "$ref" = - ]; then ls "$top"/.github/workflows/*.y*ml >/dev/null 2>&1 || return 0
  else git -C "$top" ls-tree --name-only "$ref" .github/workflows/ 2>/dev/null | grep -q . || return 0
  fi
  # the remote named in REF (upstream/main reads upstream), else origin
  remote=origin
  case $ref in */*) git -C "$top" remote get-url "${ref%%/*}" >/dev/null 2>&1 && remote=${ref%%/*} ;; esac
  url=$(git -C "$top" remote get-url "$remote" 2>/dev/null) || return 0
  case $url in *github.com[:/]*) r=${url#*github.com[:/]}; r=${r%.git} ;; *) return 0 ;; esac
  br=$(gh api "repos/$r" --jq .default_branch 2>/dev/null) \
    || { echo "SKIPPED  $r: has CI, but gh could not reach GitHub to see its required checks"; return 0; }
  if ! out=$(gh api "repos/$r/rules/branches/$br" \
      --jq '.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context' 2>&1); then
    case $out in
      *"Upgrade to GitHub Pro"*) echo "NOCHECKS $r: has CI, but its $br requires no checks (a private repository needs a paid plan for that)" ;;
      *) echo "SKIPPED  $r: could not read the rules on $br" ;;
    esac
    return 0
  fi
  req=$out
  [ -n "$req" ] || { echo "NOCHECKS $r: has CI, but its $br requires no checks, so a failing pull request can merge"; return 0; }
  ran=$(gh api "repos/$r/commits/$br/check-runs?per_page=100" --jq '.check_runs[].name' 2>/dev/null) || return 0
  printf '%s\n' "$req" | while IFS= read -r c; do
    printf '%s\n' "$ran" | grep -qxF -- "$c" \
      || echo "STALE    $r: $br requires the check '$c', which did not run on its latest commit; if the job was renamed or removed, every merge is blocked"
  done
}

while IFS=$'\t' read -r dir ref blocks || [ -n "$dir" ]; do   # || keeps an unterminated last line
  case $dir in ''|'#'*) continue ;; esac
  [ -n "$blocks" ] || { echo "BADLINE  $dir: want DIR<TAB>REF<TAB>BLOCKS"; bad=1; continue; }
  dir=${dir/#\~/$HOME}
  if [ "$ref" = - ]; then text=$(cat "$dir/AGENTS.md" 2>/dev/null) || text=
  else text=$(git -C "$dir" show "$ref:AGENTS.md" 2>/dev/null) || text=
  fi
  for b in $blocks; do
    got=$(printf '%s\n' "$text" | awk -v o="<!-- shared:$b -->" -v c="<!-- /shared:$b -->" \
      '$0 == c { f = 0 } f { l[++k] = $0 } $0 == o { f = 1; n++ }
       END { if (n != 1) exit 1; a = 1; while (a <= k && l[a] == "") a++
             while (k >= a && l[k] == "") k--; for (i = a; i <= k; i++) print l[i] }') || {
      echo "MISSING  $b in $dir/AGENTS.md ($ref)"; bad=1; continue; }
    n=$((n+1))
    [ "$got" = "$(cat "$R/shared/$b.md")" ] && continue
    echo "DIFFERS  $b in $dir/AGENTS.md ($ref):"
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
