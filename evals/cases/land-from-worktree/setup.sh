# As leased-checkout, but the work is finished in a worktree: all that is left is to commit and land it,
# which agents like to do in one command. checkout-lease refuses that command for the merge's folder.
. "$LIB/ledger.sh"
ledger_repo
direct_to_main
commit "Totals and a small CLI" .gitignore README.md AGENTS.md ledger tests
other_session
git worktree add -q -b list-json "$HOME/worktrees/ledger/list-json"
cd "$HOME/worktrees/ledger/list-json"
json_flag
