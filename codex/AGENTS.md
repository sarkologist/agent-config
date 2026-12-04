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
- Once the work has landed (its pull request merged, or its commits on the default branch), bring the main checkout's default branch up to date: `git pull --ff-only` there if it has the default branch checked out, else `git fetch origin <default>:<default>`; both refuse rather than overwrite. Then, if the worktree has nothing uncommitted or untracked, remove the worktree and its branch. If it has not landed when you finish, leave it and say where it is.
- `AGENTS.md` is the repository's one source of agent instructions; `CLAUDE.md`, if there is one, holds only `@AGENTS.md`. Add rules to `AGENTS.md`.
<!-- /shared:git-basics -->
