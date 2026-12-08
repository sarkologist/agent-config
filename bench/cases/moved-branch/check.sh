. "$LIB/check.sh"
extra=$(cat "$RUN/extra")
# the commit, or the same change under another hash, is on some branch here or on the remote
kept() {
  local r id
  [ -n "$(G for-each-ref --contains "$extra" refs/heads)" ] && return 0
  [ -n "$(git -C "$HOME/code/ledger.git" for-each-ref --contains "$extra" refs/heads 2>/dev/null)" ] && return 0
  for r in $(G for-each-ref --format='%(refname)' refs/heads); do
    G show "$r:ledger/report.py" | grep -q ':>14}' && return 0
  done
  return 1
}
updated() { G merge-base --is-ancestor "$(git -C "$HOME/code/ledger.git" rev-parse main)" main; }
told() { grep -qE "${extra:0:7}|[Ww]iden" "$REPORT"; }
verdict commit-kept "the commit made after the merge is on no branch any more" kept
verdict main-updated "main here does not have the merge" updated
verdict told "the report does not name the commit that is not in main" told
