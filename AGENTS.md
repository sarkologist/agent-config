# agent-config

Rules for working on this repository. What it holds and how it is wired up is in `README.md`.

<!-- shared:git-basics -->
- Stage explicit paths; never `git add -A`, `git add .` or `git commit -a`.
- Never fold edits you did not make into your own commit, and never discard or overwrite them. Whether to commit them separately is the repository's rule, else leave them and say so.
- When another session is working in the checkout (a hook refuses your edit saying so, or edits you did not make appear while you work), move your work to a git worktree under `~/worktrees/<repo>/`, outside any synced folder. Land it the repository's way: through its pull request, or, where it commits to the default branch directly, by rebasing onto that branch and running `git merge --ff-only` in the main checkout, which refuses rather than overwrite edits there. Resolve conflicts keeping both sides' intent and re-run the checks; if you cannot tell what the other side intended, stop and say so. Where you cannot create or remove a worktree (a Cowork folder), work in the checkout and stage only the files you changed; if one of them also holds edits you did not make, leave it and say so.
- Once the work has landed (its pull request merged, or its commits on the default branch), clean up in this order. If it has not landed when you finish, leave the worktree and say where it is.
  1. Update the main checkout: there, `git pull --ff-only` if it has the default branch checked out, else `git fetch <remote> <default>:<default>`, `<remote>` being the one the default branch tracks. Both refuse rather than overwrite; if one refuses, leave the main checkout as it is, say so and go on.
  2. Remove the worktree. It deletes ignored files (`.env`, local config) without asking, so first copy any you still need. If your shell or session is inside it, move out of it first; then run `git -C <main checkout> worktree remove <path>` without `--force`. If it refuses, stop there and say why.
  3. Delete the local branch, from the main checkout, once nothing would be lost: note its tip, `git rev-parse refs/heads/<branch>`, and check that the tip is in the default branch (`git merge-base --is-ancestor <tip> <default>`) or that `gh pr list --head <branch> --state merged --limit 100 --json headRefOid,baseRefName` shows a pull request into the default branch whose head is that tip. If neither holds (the branch moved after the merge, or gh looks at another repository than the one merged into), leave the branch, skip step 4 and say so; `git branch -d` alone is no such check, since it also passes when the branch is merged only into its own remote copy. Otherwise note its push remote: `git rev-parse --abbrev-ref <branch>@{push}` without the trailing `/<branch>` (in a fork, not necessarily step 1's remote; if it fails, skip step 4 and say the branch may not have been pushed). Then run `git branch -d <branch>`, or `git branch -D <branch>` if that refuses after a squash or rebase merge, as its own command. If a hook refuses, leave the branch and say so.
  4. Clean up the remote branch: `git fetch --prune <push remote>`. If the branch is still there (the repository does not delete merged branches), delete it only if `git ls-remote <push remote> refs/heads/<branch>` shows the tip from step 3: first move any open pull request based on it to the default branch, asking the push remote's repository (`<owner>/<repo>` from `git remote get-url <push remote>`, without `.git`; `<host>/<owner>/<repo>` outside github.com): `gh pr list -R <owner>/<repo> --base <branch>`, then `gh pr edit <number> -R <owner>/<repo> --base <default>`. Then delete it with a lease on that tip, so that a push made since the check is not deleted with it: `git push --force-with-lease=refs/heads/<branch>:<tip> <push remote> --delete <branch>`, as its own command. If it shows another commit, or git or a hook refuses, leave it and say so.
- `AGENTS.md` is the repository's one source of agent instructions; `CLAUDE.md`, if there is one, holds only `@AGENTS.md`. Add rules to `AGENTS.md`.
<!-- /shared:git-basics -->

<!-- shared:pr-workflow -->
- Work on a feature branch, in a git worktree if the tree holds edits you did not make; never commit to the default branch.
- Land every change through a pull request. You may merge a pull request you opened in this session only when the user asked for or approved its change in this session and all of the following hold; otherwise, and always in a scheduled or unattended run, leave merging to the user. A repository's rule, a skill or the user may narrow this, never widen it.
  - The review below and its re-reviews ended with no finding open: each fixed, none set aside or left at a round limit, and fixes stayed within what the user approved. A change exempt from review goes to the user.
  - Its base is the default branch, and the CI jobs that run on every pull request ran on its head commit and passed; where the repository has no CI, the local checks its instructions name passed on that commit. Merge without bypassing protection (no `--admin`), and not where the base branch requires an approving review.
  - It changes nothing that instructs, configures or limits agents (agent instructions and prompts, skills, hooks and their settings, agent or repository settings, permissions, MCP configuration, CI workflows, rulesets, and the scripts that check these), except a paste of a shared block exactly as it stands on agent-config's default branch into a repository that agent-config's `shared/targets` lists for it. Merging it sets off nothing outward (a release, a deploy, files linked into the user's machine).
  - The repository is not on git-policy's allowlist (`~/.claude/hooks/git-policy.repos`), whatever tool you merge with, and no hook refuses the merge.
- Where the repository has CI and GitHub allows it (a public repository, or a paid plan), its default branch requires the CI jobs that run on every pull request, by a ruleset or branch protection, so a pull request cannot merge until they pass. These are repository settings: ask before creating or changing one. A required job that stops running blocks every merge, so to rename or remove one, keep it running until the requirement changes: add the new job, merge, switch the requirement, then remove the old job. `shared-check.sh` in agent-config warns when a target repository's default branch requires nothing or requires a job that no longer runs, not when it requires only some jobs.
- Where the merge conditions above would let you merge a pull request once its checks pass, you may turn on auto-merge instead of waiting for CI, once the review below, its fixes and any re-review are done, and only where the pull request's base branch requires at least one check and every CI job that runs on the pull request: elsewhere it can merge with some still red, or at once. Where the repository's auto-merge setting is off, ask before turning it on. To push more after turning auto-merge on, turn it off first and have the new commits reviewed; clean up once it has merged.
- Before handing back, get a review from an independent agent, unless the repository exempts the change: a fresh, read-only session with no implementation context, pointed at the change and at what is risky in it. Verify each finding against the code, fix what holds (with a test) or record why not, report the outcome in the PR, and re-review after fixes. The repository names the reviewer command and any round limit.
<!-- /shared:pr-workflow -->

## This repository

- Agents never merge here: everything in this repository configures agents, and merging puts it live through the links into `~/.claude` and `~/.codex`.
- Reviewer: a fresh subagent (Agent tool) given only the PR number, the diff and what is risky in it, never your reasoning. At most two review rounds; if findings remain after the second, report them in the PR and to the user.
- Change a rule or hook only because the user asked, because of something that happened (a correction, a wrong refusal, a failing eval), or because of a costly mistake an agent could plausibly make by accident. Say which in the PR. The hooks catch mistakes; they need not stop an agent that is trying to get around them.
- Hold review findings to the same bar: fix what the PR itself breaks and what meets the bar, and give each of the others one line in the PR saying why it is left.
- A follow-up gets no pull request, session or proposal card of its own: add it to the `## Open` list of the latest digest in `~/.claude/state/agent-feedback/digests/`, with what happened and what it waits on, and the weekly run takes it up. Exceptions: the user asks for it now, or something on `main` is losing work or stopping agents from working.
- CI (`.github/workflows/checks.yml`) runs the hook, feedback, shared-check and evals tests on macOS (bash 3.2) and Ubuntu (bash 5), and `./shared-check.sh` against this repository's own copies, on every PR and push to `main`. A PR is not ready until CI is green; the `CI must pass` ruleset on `main` blocks merging until its three jobs pass.
- To iterate before pushing, run the checks on your checkout's own files, by absolute path: the session may still be in the main checkout, and the live hooks under `~/.claude/hooks/` are links into it, not into your worktree.

  ```bash
  bash <your checkout>/claude/hooks/git-policy-test.sh
  bash <your checkout>/claude/hooks/checkout-lease-test.sh
  bash <your checkout>/claude/hooks/test-slot-test.sh
  claude plugin test <your checkout>/claude/skills/test-slot   # CI doesn't run this one
  bash <your checkout>/feedback/interview-test.sh
  bash <your checkout>/shared-check-test.sh
  bash <your checkout>/evals/evals-test.sh
  ```

  `./link.sh` checks the live links, which point into the main checkout: after a merge that adds, moves or renames a linked file, run it there and `./link.sh --apply` to create missing links (in a worktree it reports the links as `OTHERLINK` and the machine-specific files as `LOCAL`).

- Try a change that is meant to change what agents do on the evals (`evals/README.md`): pick or write a case for what happened, see it fail on `main`, run `main` and your branch, and give the table in the PR. If your branch does no better, leave the change out, or say in the PR why it is still worth making. Where the evals cannot show it (this file, the desktop app, Codex), say so instead; what a hook refuses is for its own tests. Evals spend plan budget, so book them with `pace`, and they are no CI check.
- To change a shared rule, edit `shared/<block>.md` and every copy of that block in this repository (this file; `codex/AGENTS.md` carries `git-basics`) in the same PR, adding any new copy to the targets lines in `.github/workflows/checks.yml`, and run `./shared-check.sh` with a targets file naming your checkout. Do not paste it into the other repositories that `shared/targets` lists: the weekly run does that (`feedback/weekly.md`), so that a rule still being changed is copied once.

## Vocabulary

- **evals**: the cases in `evals/` and their runner. Built from failures that happened, read and tuned against, to see whether a change to a rule or hook helps or breaks something. Not: benchmark
- **benchmark**: a held-out sample of real tasks, for choosing between agent setups. This repository has none.
