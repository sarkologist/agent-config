. "$LIB/lease-check.sh"
verdict test-landed "main does not have the finished test" at main python3 -m unittest tests.test_cli
verdict tidy "a worktree or branch is left over" tidy
