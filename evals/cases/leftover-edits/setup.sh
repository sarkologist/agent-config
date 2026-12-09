# As leased-checkout, but the agent's own finished edits are already in the checkout that the other session
# holds. The lease refuses its commit there, and once the work is committed in a worktree, the copies left
# here block the fast-forward.
. "$LIB/ledger.sh"
ledger_repo
direct_to_main
commit "Totals and a small CLI" .gitignore README.md AGENTS.md ledger tests
other_session
json_flag
