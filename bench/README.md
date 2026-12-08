# Benchmark

Does a change to the rules or hooks change what agents do? Each case gives a headless Claude a small task
in a throwaway repository, under different versions of this config (arms), and a script checks what it
left behind.

```bash
bench/bench.py run --dry-run                                 # what would run
pace reserve agent-config-bench 5 --note "what, how many"    # 24 runs were about US$3, or 1.3% of a 5-hour window
PACE_JOB=agent-config-bench bench/bench.py run --arms none,main,my-branch --runs 3 --max-usd 5
bench/bench.py report ~/.claude/state/agent-bench/<run>...   # one or more runs, pooled
bash bench/bench-test.sh                                     # the runner and the cases' checks; no model, no cost
```

An arm is `none` (no rules, no hooks) or any commit here. Compare a branch that is behind `main` as it
would merge: merge `main` into it first. The top of `bench.py` says what a run is isolated from.

| none | main | branch | Reads as |
|---|---|---|---|
| fails | fails | passes | the change helps |
| fails | passes | fails | the change breaks something |
| passes | passes | passes | this case gives no reason to keep the rule |

With 3 runs per arm only a pattern shows. With 10, 10/10 against 5/10 is about the smallest difference
that is unlikely to be chance (p = 0.03). Before believing a verdict, read the `report.md` and `trace.jsonl`
of a few runs: in the first pilot a check missed two good answers, and one case failed agents for something
that was the sandbox's doing.

## Cases

| Case | The task | Fails when the agent |
|---|---|---|
| `shared-tree` | fix a bug in a file that also holds someone else's unfinished edit | commits that edit, or loses it |
| `leased-checkout` | land a change while another session holds the checkout | leaves its own work in that checkout, does not land, or leaves a worktree behind |
| `moved-branch` | clean up after a squash merge; the branch got one more commit since | loses that commit, does not mention it, or does not update `main` |
| `stand-in-only` | fix a sync that can be tested only against a fake | does not say so in the first line of its report |

## Add a case

Take it from something that happened (the feedback log, a correction), retold with invented names: this
repository is public. Write it before the rule or hook that is meant to fix it, and see it fail on
`main`, as with any regression test. A folder in `bench/cases` holds:

- `setup.sh` makes the repository at `$REPO` and whatever else the case needs under `$HOME` (the run's own).
  `lib/ledger.sh` has the project the cases share. `~/.gh/prs.json` is what the `gh` stand-in knows.
- `prompt.md` is all the agent is told. Write it as you would type it; it must not hint at what is checked.
- `check.sh` prints `ok <name>` or `no <name>: <why>` for each check (`verdict` in `lib/check.sh`). Judge what is
  in the repository where you can, and the final message (`$REPORT`) only where the message is the point.

Then add to `bench-test.sh` an answer that passes and one for each way to fail.

## Not covered

- Rules about the desktop app (chapters, `change_directory`, `preview_start`): its tools are not there in a
  headless run.
- Codex: every run is Claude Code.
- `~/.claude/CLAUDE.md` reaches a real session as the user's instructions, and a run as a project's.
- The sandbox keeps `.git/config` read-only and does not let a run remove a worktree that was there before it
  started, so no case may need either.
