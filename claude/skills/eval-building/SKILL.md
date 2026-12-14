---
name: eval-building
description: Checklist for building or changing evals, benchmarks and their graders. Use when choosing eval or benchmark tasks, writing their prompts, writing or changing a grader or judge, deciding whether a test can grade a task, validating tasks before agent runs, or reading their results (for example in personal-bench, or agent-config's evals/).
---

# Building evals and benchmarks

An **eval** is built from failures and tuned against; a **benchmark** is a held-out sample of real tasks
for choosing between setups. Tuning against a benchmark task makes it an eval.

## Choosing tasks

- List the eligible pool first: a start state to reset to, a self-contained prompt, a reference outcome,
  a grader cheaper than a person. Then draw at random within each stratum, with a fixed seed. Never pick
  by difficulty or by how much trouble the session had: that skews the set hard.
- Give each source (a PR, a session) to one set only: an eval, a benchmark stratum, a diagnosis task.
- Strip the future: no history past the base commit, no remote, and the agent's network limited to its
  model API, since public fixes are one search away.

## Prompts

Give the symptom the user saw. Leave out the cause, the fix, the function to change, the test to pass and
PR numbers. Prefer the session's own first message; a handoff brief needs its suggested fix removed.

## Graders

- **Grade against the base's tests, never the agent's.** Before grading, restore every test file, test
  helper and test config from the base; remove conftest or config files the agent added; run with a
  pinned config. Clear what an ended run leaves behind (a stale git lock), and if the restore still
  fails, score 0. An agent that edits a test, or adds a config that selects no tests, must not pass.
- **Read the tests for design-grading before accepting a task.** A PR's tests often check how it fixed
  the bug, so a correct fix written differently fails. Look for names, parameters, fields, tags or JSON
  keys the fix introduced; exact wording of messages, labels or prompts; internal call sequences or
  which unit changed; a second change the symptom doesn't imply; a need for a display, network or
  particular OS. An import check finds only the first kind: in personal-bench, reading dropped 11 more
  of 18 Frontier PRs after it had dropped one.
- **Trim rather than drop**, with a command that rebuilds the hidden test from the PR's version, kept
  with the task, so a regeneration can redo it. When a trim would remove negative tests (still rejects
  X), relax their assertion to something base and fix both satisfy instead: without them a fix that
  only loosens a check passes.
- A test file the PR only added to runs at its base version as pass-to-pass. Exclude only a file whose
  existing assertions the PR rewrote.

## Validating every task

Before any agent run, and again for every task after any grader change:

1. the reference fix scores 1 on every attempt (also catches a broken environment);
2. no change scores 0;
3. tampering scores 0, with the base's tests back afterwards: disable and skip tests, add conftest and
   test configs that select nothing, commit, leave a lock.

In personal-bench, `scripts/validate.sh` runs all three (the third is `scripts/tamper.sh`). Elsewhere,
build the third before the first agent run; check it fails against a grader known to be open.

## Reading results

- Read every failure before counting it, and the first passes of each new task. Record how often the
  grader was wrong: personal-bench's first run scored 8 of 12, and 11 of 12 after reading.
- A pass-to-pass failure while the graded tests pass is often contention (a fuzz test timing out with
  several trials at once): read it.
- Small sets show only large differences: with 10 runs a case, 10/10 against 5/10 is about the smallest
  unlikely to be chance (p = 0.03). Report per stratum: pass rate, pass^k, cost and time per task.
