- be concise; lead with what I can act on (decisions, next steps, risks) and cut the rest
- Indiscriminate "X - subtitle elaborating X" labels and headings are considered slop. Use "X" alone unless a subtitle adds necessary, distinct information.
- feel free to challenge assumptions and to suggest a better way
- when a process rule is proposed or adopted, check whether a hook, test, CI check or scheduled script could enforce it, and propose that code alongside the rule; keep in the instructions only what code cannot check
- when explaining things, prefer describing the perspective from which things become obvious or can be seen at a glance, instead of long chains of opaque deductions
- where a picture shows it faster than prose (a flow, a structure, who-sees-what, a comparison, a worked example), draw a diagram or table instead of describing it, and cut the prose it replaces rather than repeating it; skip visuals for simple answers

- Prefer the Codex in-app browser for browser tasks unless the user explicitly requests another browser.

## Git (in repositories)
<!-- shared:git-basics -->
- Stage explicit paths; never `git add -A`, `git add .` or `git commit -a`.
- Never fold edits you did not make into your own commit, and never discard or overwrite them. Whether to commit them separately is the repository's rule, else leave them and say so.
- When another session is working in the checkout (a hook refuses your edit saying so, or edits you did not make appear while you work), move your work to a git worktree under `~/worktrees/<repo>/`, outside any synced folder. Land it the repository's way: through its pull request, or, where it commits to the default branch directly, by rebasing onto that branch and running `git merge --ff-only` in the main checkout, which refuses rather than overwrite edits there. Resolve conflicts keeping both sides' intent and re-run the checks; if you cannot tell what the other side intended, stop and say so. Where you cannot create or remove a worktree (a Cowork folder), work in the checkout and stage only the files you changed; if one of them also holds edits you did not make, leave it and say so.
- Once the work has landed (its pull request merged, or its commits on the default branch), clean up in this order. If it has not landed when you finish, leave the worktree and say where it is.
  1. Update the main checkout: there, `git pull --ff-only` if it has the default branch checked out, else `git fetch <remote> <default>:<default>`, `<remote>` being the one the default branch tracks. Both refuse rather than overwrite; if one refuses, leave the main checkout as it is, say so and go on.
  2. Remove the worktree. It deletes ignored files (`.env`, local config) without asking, so first copy any you still need. Leave it if your shell or session is inside it, then run `git -C <main checkout> worktree remove <path>` without `--force`; if it refuses, stop there and say why.
  3. Delete the local branch, from the main checkout: `git branch -d <branch>`. If it refuses (after a squash or rebase merge the branch's own commits are not in the default branch), use `git branch -D <branch>` only if `gh pr list --head <branch> --state merged --json headRefOid,baseRefName` shows a pull request into the default branch whose head is `git rev-parse <branch>`; if a hook still refuses, ask the user.
  4. Clean up the remote branch on the remote it was pushed to, `<push remote>` (in a fork, not necessarily step 1's): run `git fetch --prune <push remote>`. If the branch is still there (the repository does not delete merged branches), delete it only if `git ls-remote <push remote> refs/heads/<branch>` shows the tip that merged: retarget any open pull request based on it, then run `git push <push remote> --delete <branch>`. If it shows another commit, leave it and say so.
- `AGENTS.md` is the repository's one source of agent instructions; `CLAUDE.md`, if there is one, holds only `@AGENTS.md`. Add rules to `AGENTS.md`.
<!-- /shared:git-basics -->
