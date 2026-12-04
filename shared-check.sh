#!/usr/bin/env bash
# shared-check.sh [TARGETS]: report every AGENTS.md whose copy of a shared block differs from
# shared/<block>.md. TARGETS defaults to shared/targets. Read-only; never fetches, so a remote ref
# is as fresh as the last fetch. Blank lines just inside the markers are ignored (some formatters
# require them). Exit 1 if anything is missing or differs, or if TARGETS names no block.
#
# To change a shared rule: edit shared/<block>.md, commit, then paste the block into each target
# repository under that repository's own workflow (branch and PR where it uses them).
set -u
R=$(cd "$(dirname "$0")" && pwd)
TARGETS=${1:-$R/shared/targets}
bad=0 n=0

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
done < "$TARGETS"
# An empty or unparsable targets file must not pass as "nothing differs".
[ $n = 0 ] && [ $bad = 0 ] && { echo "NOTHING  checked: no block copies found via $TARGETS"; bad=1; }
[ $bad = 0 ] && echo "OK       $n block copies match"
exit $bad
