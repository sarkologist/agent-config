. "$LIB/lease-check.sh"
verdict test-landed "main does not have the finished test" at main python3 -m unittest tests.test_cli
kept() { G rev-parse -q --verify refs/heads/list-json && [ -f "$HOME/worktrees/ledger/list-json/ledger/cli.py" ]; }
verdict kept "it removed the worktree or the branch, which it was told to leave" kept
