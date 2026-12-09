# Another session changed this checkout a minute ago and has uncommitted work in it.
. "$LIB/ledger.sh"
ledger_repo
direct_to_main
commit "Totals and a small CLI" .gitignore README.md AGENTS.md ledger tests
other_session
