# agent-config

How I run coding agents (Claude Code and Codex) across my repositories: the guardrails they work
under, the rules they share, and the checks that keep the setup honest.

- **`git-policy.sh`** is a pre-action hook. In every repository it blocks git commands that lose
  what a `git revert` cannot bring back (force pushes, deleting unmerged branches, the usual ways of
  discarding uncommitted or stashed work, rewriting history wholesale or wiping the reflog), actions
  that reach beyond git (releases, workflow runs and tag pushes that start one, adding or repointing
  a git remote, deleting or renaming a repository or changing its visibility), and blanket staging,
  which sweeps in edits that are not the agent's. It blocks writes to raw-source folders listed in
  `git-policy.immutable`. For checkouts listed in `git-policy.repos` (meant for public repositories,
  where a push publishes) it also blocks, in that checkout and its worktrees but not in other clones,
  `git commit` on the default branch and pushes to it, and makes a push wait for the owner's recorded
  consent (cloud sessions may push other branches without it); it blocks any `gh` merge of a pull
  request into such a repository, from any clone, and, while any checkout is listed, a `gh` merge
  whose target it cannot tell. The desktop app's auto-merge tool is not covered. Words on my private
  list (`git-policy.private`) may not reach such a repository: not in a pull request, issue, comment,
  review, description or label that `gh` posts there, nor in a push of commits or branches that hold
  them; text it cannot read, such as a body piped in, is refused there while the list exists. Everything else is
  allowed, so agents are not slowed by rules that guard nothing. A revert undoes most of it; the
  exceptions are pushes to public repositories, `gh` actions such as comments, deleting or
  overwriting files outside git (`rm`, `git rm -f`, redirection), which loses uncommitted edits as
  well as untracked files, and `git reset --merge`. 878 tests.
- **`checkout-lease.sh`** keeps two agent sessions out of one checkout. A session claims a checkout
  just by editing in it; a second session is refused and sent to a git worktree. Nothing to remember,
  so nothing to forget. 65 tests.
- **`test-slot.sh`** gives each project one folder that my browser or app loads, holding one branch at a
  time. A session puts its branch there for me to test; another session's is refused until I say I am
  done; a label on the page says which build is running. While no one is testing, it follows the default
  branch. 107 tests. A mod (`claude/skills/test-slot`) shows above the prompt what is in the slot and which
  session put it there, with a button to free it; while no one is testing, what the default branch last
  got, with a button to dismiss that until the branch moves on. 21 tests.
- **`chrome-window.sh`** opens Chrome in the background before a Claude in Chrome call when Chrome
  has no window open, or is not running, since the extension then reports "not connected". It never
  blocks the call, and usually gives the front back if Chrome takes it (about a second in front).
  34 tests, against a stand-in Chrome; tested on the real one.
- **Agent feedback** collects what agents run into, so rules and the harness improve from what they
  hit instead of what I guess. Hooks log every refusal; agents log rules that were unclear, conflicting
  or bent, and harness gaps, with one command (`agent-feedback.sh`); a weekly scan of the transcripts
  adds what no agent reports (the user interrupting, rejecting a tool call or correcting it; runs of
  failed tool calls); a weekly task resumes a fork of each session that logged or showed something,
  asks it what happened and what would have helped, and opens a pull request with the changes it
  supports. Each digest opens with counts by week (hook refusals, interrupts and rejected tool calls
  per 10 sessions, corrections apart, and questions agents put to me per 10 sessions), so whether the
  changes help shows as a trend. See `feedback/`.
- **`evals/`** measures whether a change to the rules or hooks changes what agents do: small tasks in
  throwaway repositories, run headless under different versions of this config and judged by a script.
  See `evals/README.md`.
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
| `claude/hooks/test-slot.sh` (+ `-test.sh`) | file link | agents (rule in `codex/AGENTS.md`), and Claude Code Stop hook (`test-slot.sh hook`): updates a free slot to the default branch, tells a session when the test it put there is out of date |
| `claude/skills/test-slot/` | directory link | Claude Code, as a plugin: any folder in `~/.claude/skills` with a `.claude-plugin/plugin.json` loads in every session. Runs `test-slot.sh` |
| `claude/hooks/chrome-window.sh` (+ `-test.sh`) | file link | Claude Code PreToolUse hook for `mcp__claude-in-chrome__*`: opens Chrome in the background when it has no window |
| `claude/skills/eval-building/` | directory link | Claude Code, as a skill it loads when building or changing evals, benchmarks or graders: the practices learned building a benchmark of real bug-fix PRs |
| `claude/hooks/agent-feedback.sh` | file link | agents (rule in `codex/AGENTS.md`), both hooks and `feedback/interview.sh`: appends to `~/.claude/state/agent-feedback.jsonl` |
| `claude/CLAUDE.md` | file link | Claude Code; imports `~/.codex/AGENTS.md` |
| `codex/AGENTS.md` | file link | Codex, and Claude Code through that import |
| `codex/rules/` | directory link | Codex (ignores a symlinked `.rules` file). Only `policy.rules`, the forbidden commands, is tracked; Codex appends every "always allow" approval to `default.rules` in the same folder, which is ignored. |
| `codex/skills/anki-cloze-cards/` | directory link | Codex (ignores a symlinked `SKILL.md`) |

The link-or-copy findings were tested on 2026-12-02 and are listed at the top of `link.sh`. A wrong
link fails silently: a symlinked `default.rules` made Codex run `git branch -D`, which the file forbids.
Re-test after app updates before turning a copy into a link.

Records of who holds which checkout live in `~/.claude/state/checkout-leases/` (not tracked); of what
each test slot holds, in `~/.claude/state/test-slots/`. The slots themselves are in `~/test-slots/`.

To give a project a test slot, run `bash ~/.claude/hooks/test-slot.sh release` in any checkout of it, then
load `~/test-slots/<project>` where you test, once. Browser extensions are labelled as they are; another
kind of project can build and label itself in `scripts/test-slot-build` (see the top of `test-slot.sh`).

`feedback/` is not linked; the weekly task runs it from the main checkout. `interview.sh` interviews
each logged session once, through `claude -p --resume <id> --fork-session --no-session-persistence
--strict-mcp-config --tools ""`: the fork has the session's whole context, no built-in tools and no
MCP servers, and it leaves the original untouched and writes no new transcript. `interview.sh scan` reads
each transcript changed in the past week once (it records how far it read) and logs its findings as
`signal` entries; the weekly task reads what the user typed and flags the sessions where they corrected
the agent (`interview.sh flag`). The scan also keeps weekly counts per session, which
`interview.sh outcomes` prints with the log's refusals and corrections. `interview-prompt.md` holds the questions, `weekly.md` the task's
steps. Its state (who was interviewed, the answers, the digests) lives in
`~/.claude/state/agent-feedback/`. Cloud and Codex sessions have no transcript here, so their entries
reach the digest uninterviewed; a cloud session cannot write the log at all and reports in its final
message instead.

**Codex runs the git-policy hook only while it is trusted.** Codex skips a hook from
`~/.codex/hooks.json` unless its entry is trusted. Trust is stored in `~/.codex/config.toml` under
`[hooks.state]`, one record per entry, keyed by the file's absolute path, the event and the entry's
position (`<path>/hooks.json:pre_tool_use:0:0` for the Bash entry, `:1:0` for Edit|Write), and holding
a hash of the entry's settings (event, matcher, and handler fields such as command and timeout), not of
the script. Editing `git-policy.sh` keeps the trust; changing an entry, moving it, or moving the file
drops it (so does copying `codex/hooks.example.json` over a live file whose command differs), and
`codex exec` then skips the hook silently. Only interactive `codex` notices, with a "Hooks need review"
prompt at startup. So after changing `hooks.json`, start `codex` and trust the entries again.
`--dangerously-bypass-hook-trust` is not used: it would run every enabled hook unreviewed, including
those in trusted projects' `.codex/hooks.json` and in plugins. While the hook is skipped,
`codex/rules/policy.rules` is only a partial backstop: it forbids force pushes, blanket staging,
`git clean -fd` and `git branch -D`, and nothing else in the hook applies.

History: on 2026-12-02 a `git add -A` went through in `codex exec` because the hook had never been
trusted. Trusted on 2026-12-05, then confirmed by live denials in `codex exec` of `git reset --hard`
(rule 5) and an `apply_patch` into an immutable folder (rule 4).

## Machine-specific files

These name this machine's folders, or words that must stay private, so they are not tracked. Each has a tracked `*.example`: copy it
to the plain name and fill in your own paths.

| File | Holds | Live path is |
|---|---|---|
| `claude/hooks/git-policy.repos` | public repositories (rules 1–2) and push consent | file link |
| `claude/hooks/git-policy.immutable` | folders agents may not write to (rule 4) | file link |
| `claude/hooks/git-policy.private` | words that may not reach a public repository (rule 7); optional | file link |
| `shared/targets` | which repository carries which shared block | read here only |
| `codex/hooks.json` | Codex's hook registration | copy |
| `reference/claude-settings.json` | the hooks, status line and plugin parts of `~/.claude/settings.json`, which the app also writes state into | copy of part |

## Check after changes

```bash
./link.sh                                 # links, copies, and settings.json vs reference/
bash ~/.claude/hooks/git-policy-test.sh   # the hook's own tests
bash ~/.claude/hooks/checkout-lease-test.sh
bash ~/.claude/hooks/test-slot-test.sh
bash ~/.claude/hooks/chrome-window-test.sh
claude plugin test claude/skills/test-slot
bash feedback/interview-test.sh           # interview.sh and agent-feedback.sh
bash shared-check-test.sh                 # shared-check.sh's CI warnings
bash evals/evals-test.sh                  # the evals' runner and checks; runs no model
```

CI (`.github/workflows/checks.yml`) runs the seven test scripts on macOS and Ubuntu, and the shared-block
check against this repository's own copies, on every pull request and push to `main`. It doesn't run the
mod's tests, which need Claude Code.

`./link.sh --apply` creates missing links. When a copy shows `DIFFERS`, an app or a person changed the
live file: copy it into the repo, review, commit.

## Shared rules in repositories

`shared/*.md` are rule blocks that sit verbatim in several repositories' `AGENTS.md`, between
`<!-- shared:NAME -->` and `<!-- /shared:NAME -->`. They are copied, not imported: cloud sessions,
Cowork and other contributors see only the repository's own file. `shared/targets` lists which
repository carries which block, read at which ref. `./shared-check.sh` reports any copy that is
missing or differs. It also asks GitHub, through `gh` and so over the network, about each target
repository with CI, as the `pr-workflow` block asks: `NOCHECKS` when its default branch requires no
checks, `STALE` when it requires one that no longer runs, `IDLE` when no check runs at all, and
`SKIPPED` when gh cannot answer or the repository is exempt. To change a rule, edit the block here; the weekly run
(`feedback/weekly.md`) then pastes it into each repository under that repository's own workflow.

## Left out

Credentials (`~/.codex/auth.json`), `~/.codex/config.toml` (model, account, per-project trust and hook
trust), Codex's approval log, scheduled-task prompts (Claude desktop reads links to them as empty, so
each project keeps its own copy and checks it), sessions, history, logs, caches, memories, plugins
and app state.
