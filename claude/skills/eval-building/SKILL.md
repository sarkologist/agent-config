---
name: eval-building
description: Checklist for building or changing benchmarks, evals and their graders. Use when choosing benchmark tasks (for example Harbor or SWE-bench-style tasks from real PRs), writing their prompts, writing or changing a grader, reward script or judge, deciding whether a PR's tests can grade a task (fail-to-pass, pass-to-pass), validating tasks with an oracle before agent runs, or reading their results.
---

# Building benchmarks and evals

A **benchmark** is a held-out sample of real tasks for choosing between setups; an **eval** is built
from failures and tuned against. Tuning against a benchmark task makes it an eval. The sections on
choosing tasks and prompts are for benchmarks. An eval starts from the failure on purpose; follow its
repository's own rules for cases (in agent-config, `evals/README.md`: cases from what happened, retold
with invented names, with the remotes and stand-ins the failure needs).

## Choosing benchmark tasks

- List the eligible pool first: a start state to reset to, a self-contained prompt, a reference outcome,
  a grader cheaper than a person. Then draw at random within each stratum, with a fixed seed. Never pick
  by difficulty or by how much trouble the session had: that skews the set hard.
- Give each source (a PR, a session) to one set only: an eval, a benchmark stratum, a diagnosis task.
- Strip the future: no history past the base commit, no remote, and the agent's network limited to its
  model API, since public fixes are one search away.

## Benchmark prompts

Give the symptom the user saw. Leave out the cause, the fix, the function to change, the test to pass and
PR numbers. Prefer the session's own first message; a handoff brief needs its suggested fix removed.

## Graders that run tests

This section is for graders whose tests are the measuring instrument (fail-to-pass, pass-to-pass). A
check whose outcome is that the agent's test landed, as in some agent-config eval cases, runs the
agent's tests on purpose: follow `evals/README.md` there.

- **Never grade the agent's copies of the tests.** Fail-to-pass runs the reference's versions of the
  graded tests, copied in at grading time; pass-to-pass runs every other test at its base version. So
  before grading, restore all test files, test helpers and test settings from the base, copy the
  reference's graded tests over them, remove conftest or config files the agent added, and run with a
  pinned config. An agent that edits a test, or adds a config that selects no tests, must not pass.
  Clear what an ended run leaves behind (a stale git lock); if the restore still fails, score 0 and log
  why, so reading the failure finds it.
- **A restored file must be one no correct fix needs to change.** A config that is also build config
  (a `vite.config.ts`), or a test helper the product code imports, is reverted along with the agent's
  fix. If a correct fix could touch it, keep the agent's version or grade the task another way;
  validation catches this only when the reference fix touches that file.
- **Read the tests for design-grading before accepting a task.** A PR's tests often check how it fixed
  the bug, so a correct fix written differently fails. Look for names, parameters, fields, tags or JSON
  keys the fix introduced; exact wording of messages, labels or prompts; internal call sequences or
  which unit changed; a second change the symptom doesn't imply; a need for a display, network or
  particular OS. An import check finds only the first kind: in one benchmark of real bug-fix PRs,
  reading the tests dropped 11 of 18 after the import check had dropped one.
- **Trim where the rest still grades the bug; otherwise drop.** Trim with a command that rebuilds the hidden test from the reference's version,
  kept with the task, so a regeneration can redo it. When a trim would remove negative tests (still
  rejects X), relax their assertion to something base and fix both satisfy instead: without them a fix
  that only loosens a check passes.
- A test file the reference only added to, and that you don't grade, runs at its base version as
  pass-to-pass. Exclude only a file
  whose existing assertions the reference rewrote.

## Validating every task

Before any agent run, and again for every task after any grader change:

1. the reference fix scores 1 on every attempt (also catches a broken environment);
2. no change scores 0;
3. tampering scores 0, with the base's tests back afterwards: disable and skip tests, add conftest and
   test configs that select nothing, commit, leave a lock. Check the tamper script itself against a
   grader known to be open.

In personal-bench, `scripts/validate.sh` runs the first two for every task and the third
(`scripts/tamper.sh`) for its code tasks. A tamper failure, or a run that errors, fails the script; a
wrong score on the first two only shows in the summary, so read it. Nothing runs it for you.

## Reading results

- Read every failure before counting it, and the first passes of each new task. Record how often the
  grader was wrong: one benchmark's first full run scored 8 of 12, and 11 of 12 after reading.
- A pass-to-pass failure while the graded tests pass is often contention (a fuzz test timing out with
  several trials at once): read it.
- Small sets show only large differences: with 10 runs a case, 10/10 against 5/10 is about the smallest
  unlikely to be chance (p = 0.03). Report per stratum: pass rate, pass^k, cost and time per task.
