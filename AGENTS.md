# agent-config

Rules for working on this repository. What it holds and how it is wired up is in `README.md`.

<!-- shared:git-basics -->
- Stage explicit paths; never `git add -A`, `git add .` or `git commit -a`.
- Never fold edits you did not make into your own commit, and never discard or overwrite them. Whether to commit them separately is the repository's rule, else leave them and say so.
- When another session is working in the checkout (a hook refuses your edit saying so, or edits you did not make appear while you work), move your work to a git worktree under `~/worktrees/<repo>/`, outside any synced folder. Land it the repository's way: through its pull request, or, where it commits to the default branch directly, by rebasing onto that branch and running `git merge --ff-only` in the main checkout, which refuses rather than overwrite edits there. Resolve conflicts keeping both sides' intent and re-run the checks; if you cannot tell what the other side intended, stop and say so. Where you cannot create or remove a worktree (a Cowork folder), work in the checkout and stage only the files you changed; if one of them also holds edits you did not make, leave it and say so.
- Once the work has landed (its pull request merged, or its commits on the default branch) and the worktree has nothing uncommitted or untracked, remove the worktree and its branch. If it has not landed when you finish, leave it and say where it is.
- `AGENTS.md` is the repository's one source of agent instructions; `CLAUDE.md`, if there is one, holds only `@AGENTS.md`. Add rules to `AGENTS.md`.
<!-- /shared:git-basics -->

<!-- shared:pr-workflow -->
- Work on a feature branch, in a git worktree if the tree holds edits you did not make; never commit to the default branch.
- Land every change through a pull request; leave merging to the user unless the repository says otherwise.
- Before handing back, get a review from an independent agent, unless the repository exempts the change: a fresh, read-only session with no implementation context, pointed at the change and at what is risky in it. Verify each finding against the code, fix what holds (with a test) or record why not, report the outcome in the PR, and re-review after fixes. The repository names the reviewer command and any round limit.
<!-- /shared:pr-workflow -->

## This repository

- Reviewer: a fresh subagent (Agent tool) given only the PR number, the diff and what is risky in it, never your reasoning. At most two review rounds; if findings remain after the second, report them in the PR and to the user.
- Before opening or updating a PR, run the checks against your checkout's own files (the live hooks under `~/.claude/hooks/` are links into the main checkout, not your worktree):

  ```bash
  bash claude/hooks/git-policy-test.sh
  bash claude/hooks/checkout-lease-test.sh
  ```

  `./link.sh` checks the live links, which point into the main checkout: run it there after a merge that adds, moves or renames a linked file (in a worktree it reports the links as `OTHERLINK` and the machine-specific files as `LOCAL`).

- To change a shared rule, edit `shared/<block>.md` and its copies in this file and in `codex/AGENTS.md` in the same PR; after it merges, paste the block into the other repositories that `shared/targets` lists.
