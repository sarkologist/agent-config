# agent-config

How I run coding agents (Claude Code and Codex) across my repositories: the guardrails they work
under, the rules they share, and the checks that keep the setup honest.

- **`git-policy.sh`** is a pre-action hook. In every repository it blocks what a `git revert`
  cannot undo (force pushes, deleting unmerged branches, discarding uncommitted or stashed work,
  rewriting history wholesale or wiping the reflog), actions that reach beyond git (releases,
  workflow runs and tag pushes that start one, adding or repointing a git remote, deleting, renaming
  or publicising a repository), and blanket staging, which sweeps in edits that are not the agent's.
  It blocks writes to raw-source folders listed in `git-policy.immutable`. In public repositories
  listed in `git-policy.repos` it also blocks commits and pushes to the default branch and any pull
  request merge, and a push waits for the owner's recorded consent (cloud sessions may push other
  branches without it). Everything else is allowed, so agents are not slowed by rules that guard
  nothing. A revert undoes most of it; the exceptions are pushes to public repositories, `gh` actions
  such as comments, and deleting untracked files with `rm`. 250 tests.
- **`checkout-lease.sh`** keeps two agent sessions out of one checkout. A session claims a checkout
  just by editing in it; a second session is refused and sent to a git worktree. Nothing to remember,
  so nothing to forget. 30 tests.
- **`shared/`** holds rule blocks that several repositories' `AGENTS.md` carry verbatim, with a drift
  check, because cloud sessions read only the repository's own file.
- **`link.sh`** links each file into place where the reading app follows symlinks and keeps a checked
  copy where it does not. Which is which was tested, since a wrong link fails silently.

Global configuration for Claude Code and Codex, under version control. `claude/X` belongs at
`~/.claude/X` and `codex/X` at `~/.codex/X`. Where the reader follows symlinks, the live path is a
link into this repo. Where it does not, the live file stays a real file and this repo holds a copy
that `./link.sh` checks against it.

| Repo path | Live path is | Read by |
|---|---|---|
| `claude/hooks/git-policy.sh` | file link | Claude Code PreToolUse hook, via `~/.claude/settings.json` |
| `claude/hooks/git-policy-test.sh` | file link | run by hand |
| `claude/hooks/checkout-lease.sh` (+ `-test.sh`) | file link | Claude Code PreToolUse and SessionEnd hook: refuses a second session's edits in a checkout another session changed in the last 20 minutes |
| `claude/CLAUDE.md` | file link | Claude Code; imports `~/.codex/AGENTS.md` |
| `codex/AGENTS.md` | file link | Codex, and Claude Code through that import |
| `codex/rules/` | directory link | Codex (ignores a symlinked `.rules` file). Only `policy.rules`, the forbidden commands, is tracked; Codex appends every "always allow" approval to `default.rules` in the same folder, which is ignored. |
| `codex/skills/anki-cloze-cards/` | directory link | Codex (ignores a symlinked `SKILL.md`) |

The link-or-copy findings were tested on 2026-12-02 and are listed at the top of `link.sh`. A wrong
link fails silently: a symlinked `default.rules` made Codex run `git branch -D`, which the file forbids.
Re-test after app updates before turning a copy into a link.

Records of who holds which checkout live in `~/.claude/state/checkout-leases/` (not tracked).

**Codex does not run the git-policy hook.** `~/.codex/hooks.json` points at it, yet in `codex exec` on
2026-12-02 a `git add -A` went through, with the real file as well as the link, and no Codex session log
contains a git-policy denial. Likely cause, not confirmed: `[hooks.state]` in `~/.codex/config.toml`
records a trusted hash for one project hook only, not this one, so Codex may be waiting for it to be
reviewed and trusted. `codex/rules/policy.rules` forbids force pushes, blanket staging,
`git clean -fd` and `git branch -D`; nothing else in the hook applies there.

## Machine-specific files

These name this machine's folders, so they are not tracked. Each has a tracked `*.example`: copy it
to the plain name and fill in your own paths.

| File | Holds | Live path is |
|---|---|---|
| `claude/hooks/git-policy.repos` | public repositories (rules 1–2) and push consent | file link |
| `claude/hooks/git-policy.immutable` | folders agents may not write to (rule 4) | file link |
| `shared/targets` | which repository carries which shared block | read here only |
| `codex/hooks.json` | Codex's hook registration | copy |
| `reference/claude-settings.json` | the hooks, status line and plugin parts of `~/.claude/settings.json`, which the app also writes state into | copy of part |

## Check after changes

```bash
./link.sh                                 # links, copies, and settings.json vs reference/
bash ~/.claude/hooks/git-policy-test.sh   # the hook's own tests
bash ~/.claude/hooks/checkout-lease-test.sh
```

CI (`.github/workflows/checks.yml`) runs the two test scripts on macOS and Ubuntu, and the shared-block
check against this repository's own copies, on every pull request and push to `main`.

`./link.sh --apply` creates missing links. When a copy shows `DIFFERS`, an app or a person changed the
live file: copy it into the repo, review, commit.

## Shared rules in repositories

`shared/*.md` are rule blocks that sit verbatim in several repositories' `AGENTS.md`, between
`<!-- shared:NAME -->` and `<!-- /shared:NAME -->`. They are copied, not imported: cloud sessions,
Cowork and other contributors see only the repository's own file. `shared/targets` lists which
repository carries which block, read at which ref. `./shared-check.sh` reports any copy that is
missing or differs. To change a rule, edit the block here first, then paste it into each repository
under that repository's own workflow.

## Left out

Credentials (`~/.codex/auth.json`), `~/.codex/config.toml` (model, account, per-project trust and hook
trust), Codex's approval log, scheduled-task prompts (Claude desktop reads links to them as empty, so
each project keeps its own copy and checks it), sessions, history, logs, caches, memories, plugins
and app state.
