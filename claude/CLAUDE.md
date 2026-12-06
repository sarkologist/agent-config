@~/.codex/AGENTS.md

- If you are Fable 5.1, delegate substantial implementation work (writing/editing code beyond a few small edits) to subagents with `model: "opus"` (Opus 5.5). Small edits, design, planning, and review stay on Fable.
- After creating a git worktree to work in, if a `change_directory` tool is available (the desktop app's `mcp__ccd_directory__change_directory`, possibly deferred: load it with ToolSearch), call it with the worktree so the app shows its folder and branch. It moves the session at the end of the turn; use absolute paths until then. In the desktop app, don't use EnterWorktree for this: the app ignores it, and it refuses git commands in other checkouts, which landing and cleanup need.
- When I ask for a new session, call `start_session` with `initiation: "offer"` (the card with Options / Do it here / Start) so I pick the options, not `"user_asked"`, unless I say otherwise (e.g. "just start it").
- In the main session (not as a subagent), where `mark_chapter` is available (the desktop app's `mcp__ccd_session__mark_chapter`, possibly deferred: load it with ToolSearch), mark a chapter each time the conversation's subject changes, not at phases of work on one subject (exploration, implementation, verification) as the tool's own description suggests, however many or few chapters that makes. A detour that serves the current subject, or an unrelated aside settled in a reply or two, is not a change unless it becomes the work itself; returning to an earlier subject is, marked again with its title (for the first subject, which has no chapter, a title naming it). Title it by the subject, specific enough to find later ("Transcript scrubber history", not "Research"). I find my way back through a long session by the chapter list.

## Usage budget (pace)
Concurrent sessions share one plan budget, tracked by `pace` (`pace --help`). Before any eval, benchmark, bulk or fan-out run (many subagents, workflows, repeated `claude -p`), book budget: `pace reserve <job> <pct-of-5h-window> --note "<what, how many samples>"`. Ordinary interactive work needs no booking.
- No past data for this kind of job: reserve a small pilot (2–5%), run ~5% of the samples, check `pace status`, extrapolate, then `pace topup <job> <pct>`.
- DENIED: shrink the job to what's free (fewer samples, cheaper model, lower effort) or stop and tell me when the window resets. Never work around it.
- Headless runs for the job: prefix them with `PACE_JOB=<job>` so their spend counts against it.
- A tool call denied with "pace:": follow the reason (top up, or save progress and stop).
- When done: `pace release <job>`, so the unused part is freed and the actual cost is kept for future estimates.
- When pace says the reading is stale (desktop app): call `get_usage` and run `pace record --five-hour <pct> --five-hour-reset <resetsAt> --seven-day <pct> --seven-day-reset <resetsAt>`.
