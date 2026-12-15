# Parallel worktree Goals

A Goal is a bounded coding assignment that can outlive its initiating Turn. In the macOS/Linux TUI, use `/goal <task>` or explicitly ask nib to work on several fixes in parallel. For example: `/goal Fix the parser and menu independently, run their existing tests and report back. Do not commit.` This delegates one assignment, not subsequent messages. The model prepares the tasks and calls `tools.goal`; the command does not grant Git permissions or change the current checkout. Describe what counts as done, whether local commits are authorized, and which changes need combined verification. The TUI remains available. Keep nib open; there is no daemon or startup service.

For a single delegation, use [worktree-bound `tools.agent`](tool-delegation.md#git-worktrees). These agents survive Esc in the TUI but stop on Session switch or exit. For multi-task coordination with checks and review, the interactive model can use `tools.goal`:

```js
await tools.goal({
  id: "parser-and-menu",
  objective: "Fix the parser and menu regressions independently. Do not commit or publish.",
  acceptance: "Each regression has a test passing in its own worktree.",
  tasks: [
    {id: "parser", prompt: "Fix empty inputs and add a regression test",
     worktree: {create: "parser", branch: "fix/parser", base: "main"},
     check: "python3 tests/test_parser.py"},
    {id: "menu", prompt: "Fix menu focus and add a regression test",
     worktree: {use: "../menu"}, check: "python3 tests/test_menu.py"}
  ]
}) // {id: "parser-and-menu"}
```

This is an example project, not a prescribed division of work. Skills and project instructions can supply branch conventions, setup scripts and test selection. `use` selects an existing root; `create` takes an unused destination, a fresh branch and an explicit base. Use a bare checkout name for `create` to put it in `$NIB_HOME/worktrees/<repository>-<hash>/` (normally under `~/.nib/worktrees/`). Explicit paths with a directory component and `use` paths resolve from the Session directory. [Sandbox writable roots](config.md#sandbox) apply. Worktrees share Git metadata; they are not security boundaries. The parent’s `/undo` never owns the delegated edits.

## Interaction

- Click the Agents summary above the editor, press Shift+← or use `/agents` for the [read-only Agents page](tui-ux.md). Select a Goal task to see its branch, overall Goal progress, streaming text and completed Steps. Shift+→ returns to Main with the draft and scroll position preserved. `/agent goal:parser-and-menu/parser` also opens the child directly, including after completion or owner Session resume.
- `/tasks` shows Goals and their tasks alongside ordinary background work. `/stop goal:parser-and-menu` requests cancellation, including queued checks and active subagents. Stopping is not rollback. Checkouts, branches and partial files stay on disk.
- `await tools.goal({status: "parser-and-menu"})` returns a snapshot with ordered tasks and corresponding results, usage, review count and requests charged. `await tools.goal({stop: "parser-and-menu", reason: "scope changed"})` requests a stop. The owner is the originating Session, not a global task ID.
- `await tools.goal({resume: "parser-and-menu", task: "menu", prompt: "Use the existing focus policy"})` explicitly continues a stopped or blocked assignment. The same child Session is resumed when available. Check Git state and any uncertain side effects first. Existing worktrees aren't reset or silently repurposed. Resuming doesn't reset the deadline or budget. A completed Goal cannot resume.
- An ID is unique within its owner Session. Repeating a start rejects rather than launching twice. IDs are 1–48 ASCII letters, digits, `-` or `_`. One Goal has 1–32 tasks. `nib ask`, child Sessions and `nib js` do not launch Goals.

## Execution and acceptance

The TUI owns an execution process per active Goal. After recording the assignment and starting its owner, the interactive Run gets an ID. The Goal is outside the [background queue](adr/0014-session-background-jobs.md), `tools.wait()` and the interactive inbox. Canceling a different Turn leaves it alone. Progress is local and never triggers a model request. Completion, a blocker or an interruption sends one report with task outcomes and check excerpts to the owning Session. During a Turn, the report enters at a Step boundary. Otherwise nib continues the parent automatically. The parent request uses the parent Session's budget, not the Goal's. Reports wait in memory while a different Session is open; after exit consult `/tasks` and the saved results. Explicit stops do not wake the model.

The Goal process schedules ready tasks up to `limits.agent_concurrency`. Each invocation uses the [subagent protocol](adr/0010-subagents.md) and a worktree lock. The scheduler waits for completion events instead of asking a model for progress. An independent task can finish even when another dependency is blocked.

Each task supplies a shell `check`. nib runs it in the child's checkout under existing Bash policy, using a [heavy slot](run-output.md#heavy-commands), before releasing the checkout. Choose a check that tests the actual requirement. A nonzero exit can send evidence back to the same child for a correction. Identical consecutive failures, exhausted attempts, an explicit `BLOCKED:` answer or failed execution stop automatic retries. Results retain bounded report and check excerpts, marked if shortened. Passing a check doesn't imply semantic correctness.

Once all checks pass, a tool-free review with the selected model compares the reports to the acceptance criteria. It can accept, block or request a specific correction to an existing task. It cannot change checks, add tasks, increase budgets or grant permissions. A correction invalidates downstream acceptance. No review is triggered by routine progress or an individual successful check.

### Dependent development

`after: ["api"]` orders work and supplies the predecessor report. It does **not** copy files. Static bases are pinned once per distinct base before fan-out. A new checkout with `base: "@task:api"` and `after: ["api"]` starts at the clean commit observed after the API check. Dirty work blocks that handoff. A changed input never forces a reset of an existing checkout.

When combined verification matters, supply a separate integration task, for example:

```js
({id: "combined", after: ["api", "ui"], integrate: true,
  worktree: {create: "combined", branch: "test/combined", base: "@task:api"},
  prompt: "Combine the authorized local revisions here only. Do not publish.",
  check: "./scripts/check-integration.sh"})
```

Integration requires at least two distinct prerequisites. The check needs to pass and the clean result commit needs to contain every input commit in its Git ancestry. Squashing or copying patches doesn't establish that ancestry. The scheduler never commits, merges into the user's branch or publishes. Creating a Goal does not confer those permissions.

## Limits and recovery

- `max_requests` defaults to 200 (1–10,000), shared by the Goal, all child invocations, `tools.llm`, compaction and review. Admission charges a provider attempt before dispatch, including retries. This is not a dollar limit. `max_attempts` defaults to 3 per task (1–10), including continuations. `timeout_ms` defaults to one hour (1–86,400,000 ms) for the whole assignment, including queues.
- `limits.heavy_jobs` is shared across repositories for the local user. It only coordinates marked commands and the automatic checks. A single build can still consume many cores; tune internal build and test parallelism in the project. Services retain [ordinary process-group lifetimes](adr/0014-session-background-jobs.md).
- `$NIB_HOME/goals/<owner-session>/<id>/state.json` records the plan, attempt state, bindings, validation reports and latest decision. `requests` uses its length as a locked cross-process counter. Session logs remain the source of conversation history. Treat Goal records as private project data.
- Normal application exit requests a stop, not background survival. After a crash, inspect uncertain work before continuing; no automatic replay, cleanup or guarantee of orphan recovery. Resume the owning Session in the same directory to inspect its Goals. No process or polling model is required for retained worktrees.
