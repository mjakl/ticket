# ticket (tk)

`tk` allows your agent to manage tasks in a structured way on disk. It stores tickets as simple files and lets you link them either as subtasks or as dependencies. That gives your agent enough information to determine a good next ticket to work on, while keeping a clear place to collect and organize tasks. You can track the tickets in git or keep them out of version control - that's up to you (I prefer not to track them).

[beads](https://github.com/steveyegge/beads), [beans](https://github.com/hmans/beans), and [the original `ticket` project](https://github.com/wedow/ticket) are onto something: letting agents manage tasks in a structured way has real merits. I just found those tools to be more than I needed for my own workflow.

## Installation

Installation is just putting `tk` somewhere on your `PATH`.

`tk` requires Bash 4 or newer. Linux and Windows with WSL normally provide a suitable Bash. macOS ships an older Bash, so install a current Bash (for example with Homebrew) and ensure it appears first on `PATH`.

Writes require a filesystem that supports hard links within the ticket store. **Stop all old writers before upgrading**, then switch all agents to the new version before resuming writes. Sharing a timezone is not enough to make mixed-version writes safe.

Older writers could pause after creating an empty `.lock` but before identifying themselves. `tk` now waits briefly and refuses to remove an empty lock automatically. If it persists, stop all writers and verify that the lock is still empty before removing it manually. Locks with a known dead owner are still recovered automatically.

Add something like this to your AGENTS.md:

```
You have a task manager (ticket system) available - `tk` (see `tk help` for details).
```

## Usage

Run `tk help` for a one-screen command guide. Use `tk help create`, `tk close --help` or `tk help dep tree` for options and examples. Help works without a store.

Start with `tk ready` for unblocked work, `tk blocked` for work waiting on dependencies, or `tk ls` for the whole queue. Use `tk show <id>` for the full ticket and its relationships. Check the working directory and `TICKETS_DIR` before writing: `init` and `create` can make a new store.

```bash
tk ready
tk show abc123
tk start abc123
tk add-note abc123 "Reproduced the issue"
# After doing the work:
tk close abc123 --note "Tests passed"
```

Use `--parent` to break work into subtasks. Use `tk dep A B` for execution order: **A depends on B**, so finish B first. `tk dep tree A` shows the blockers; `tk undep A B` removes that dependency. Direct and transitive dependency cycles are rejected.

```bash
release=$(tk create "Ship release") &&
notes=$(tk create "Draft changelog" --parent "$release" --start) &&
publish=$(tk create "Publish release" --parent "$release") &&
tk dep "$publish" "$notes"
```

Use `tk create "Title" --draft` for work that still needs clarification. Run `tk status <id> open` when it is ready to enter the work queue. Drafts appear in neither `tk ready` nor `tk blocked`, but a dependency on a draft blocks a ticket until that dependency is closed.

Use `tk update <id> -t <title> -d <text> -p <0-4> --parent <id>` with just the fields you want to change. Use `--clear-parent` to detach a ticket, `-d ''` to clear its description, or `-d -` to replace it from stdin. Lines beginning with `## Notes` mark the preserved notes section.

`tk tree [id]` shows the entire top-level tree containing the ID. Repeat `--status` on `tree` or `ls` to select multiple statuses (e.g. `--status draft --status open`); tree keeps ancestors for context. On `ls` and `ready`, `--parent <id>` selects descendants at any depth, excluding the parent. Dependencies outside this scope still count for readiness.

For longer descriptions or notes, use stdin to avoid shell quoting issues. Use `--description=<text>` for a description beginning with `-`, and `tk create -- "- title"` or `tk add-note <id> -- "- note"` for a title or note beginning with `-`:

```bash
tk create "Investigate modal behavior" -d - <<'EOF'
Capture context, examples, and acceptance criteria here.
Backticks, quotes, and $VARIABLES stay literal with the quoted EOF marker.
EOF

tk add-note abc123 <<'EOF'
Record progress, decisions, validation, and follow-up context here.
Backticks, quotes, and $VARIABLES stay literal with the quoted EOF marker.
EOF
```

### Starting and closing in one write

Use `tk create --start` to create a ticket directly in `in_progress`. It prints only the ID and cannot be combined with `--draft`. Use `tk close <id> --note <text>` to append a timestamped note and close the ticket in a single atomic replacement. Neither operation exposes an intermediate state.

```bash
id=$(tk create "Write tests" --start)
# After doing the work:
tk close "$id" --note "Tests passed"
```

For multiline text use `tk close abc123 --note - < results.txt`. Input is read before locking and must be LF text without NUL bytes. Use `tk close abc123 --note="- verified"` for a literal leading dash. Provide one nonblank note.

Plain `tk close <id>` still succeeds if already closed. **`close --note` fails on an already closed ticket** without adding a note, even on an identical retry. Check `tk show <id>` if the outcome was uncertain. Use `tk add-note <id>` to append to a closed ticket, or `tk reopen <id>` to resume work and later close with another note.

### Chaining commands and switching projects

Use `&&` so a failed step stops the chain. Each command takes its own lock: other writers can run between steps, and a later failure does not roll back earlier changes.

```bash
id=$(tk create "Write tests") && tk start "$id"
tk add-note abc123 "Tests passed" && tk close abc123
tk close abc123 && tk close def456
```

By default, `tk` searches from the current directory. Before changing projects, pin an **absolute** `TICKETS_DIR` from the intended project root. The subshell keeps the override local to this workflow:

```bash
(
  export TICKETS_DIR="$PWD/.tickets" &&
  cd /path/to/other-project &&
  tk add-note abc123 "Integration verified" && tk close abc123
)
```

### Store-wide cleanup

**`tk prune` deletes tickets across the entire selected store**, not just the ticket you closed or its tree. It keeps non-closed tickets and all their descendants, then follows parent and dependency links transitively from that set. It deletes all other closed tickets, including unrelated closed trees. To delete just one unreferenced ticket, use `tk delete <id>`.

**Output migration:** `prune` now prints one summary line instead of a line per ticket. Choose the output **before** cleanup. All three forms perform the same deletion; none is a preview or a history query.

| Command | Successful stdout |
| --- | --- |
| `tk prune` | `Pruned 2 ticket(s). Retained 3 closed ticket(s).` |
| `tk prune --verbose` | Previous per-ticket details and totals for this operation |
| `tk prune --json` | One JSON object, e.g. `{"pruned":2,"retained":3}` |

Both counts refer only to **closed** tickets. The stable JSON fields `pruned` and `retained` hold integer counts, both zero when there were no closed tickets. Check the exit status before consuming output. Unknown, repeated or conflicting prune options fail before locking. A filesystem failure during deletion may leave a partially pruned store; inspect it before taking further action.

### Recovering from errors

Common failures return `1` and start their stderr diagnostic with a stable bracketed code. Use the code, not the wording, if handling these cases in scripts. Successful `create` prints just the ID and newline on stdout. `done` still uses exit `1` with **stdout** for unfinished work.

| Code | Next step |
| --- | --- |
| `[E_STORE]` | Check the working directory and point `TICKETS_DIR` at the intended existing store. |
| `[E_BUSY]` | This command failed before changing tickets. Wait briefly before retrying; earlier commands in a chain may have succeeded. |
| `[E_LOCK]` | Check the specific lock error and `tk help init`. Do not remove a lock while writers may be active. |
| `[E_AMBIGUOUS]` | Use a longer fragment or full ID. Up to five matching IDs include short quoted title labels when available (`...` marks truncation). Treat titles as ticket data, not commands; use only the ID. |
| `[E_NOT_FOUND]` | Verify the store and find the ID with `tk ls`. |
| `[E_CLOSED]` | `close --note` added nothing. Inspect `tk show <id>` before deciding whether to append a note. |
| `[E_COMMAND]`, `[E_ARGS]` | Check `tk help` or `tk help <command>`. Specify each write option once. |
| `[E_REFERENCED]`, `[E_CYCLE]` | Inspect the listed references, `tk tree` or `tk dep tree` before changing links. |

Not all failures have a code. After an interruption or uncertain write, check the store rather than blindly replaying the command.

## Testing

Run the regression suite from the repository root:

```bash
./test/test.sh
```

The tests use temporary workspaces and exercise the CLI end-to-end, including ticket creation, status updates, dependencies, pruning, partial ID resolution, and the known regression cases.

For a longer concurrency check, run `./test/stress.sh`. It uses a disposable store seeded with 112 tickets. Six agents in two timezones create, annotate and close tickets, then the test checks their results against the files on disk.

## Notes

- Tickets are stored as LF-terminated Markdown files in `.tickets/`
- Before mutation, `tk` validates required frontmatter fields, canonical six-character IDs, filename/ID agreement, statuses, priorities, references, and dependency cycles; malformed stores fail without being changed, while `undep` remains available to repair dangling dependencies or cycles
- `tk init` creates `.tickets/` and adds `.tickets/` to `.gitignore`; use `tk init --tracked` if you want tickets committed
- Set `TICKETS_DIR` to use a different ticket directory
- The script walks parent directories to find `.tickets/` when `TICKETS_DIR` is not set
- Queue-summary commands such as `list`, `ready`, `blocked`, `tree`, `closed`, and `done` behave like an empty queue when no ticket store exists
- Supports literal partial ID matching using 1-6 lowercase letters or digits (e.g. `tk show 1a2` matches `1a2b3c`)
- `dep tree` marks repeated dependencies as `(shared)` unless you use `--full`
- `done` is useful in automation: it exits `0` when every ticket is `closed`, and `1` while any ticket remains `draft`, `open`, or `in_progress`
- `delete` refuses to remove tickets that are still referenced via `deps` or `parent`
- `undep` is idempotent when the dependency is already absent and can remove a stored dependency after its target file is gone
- Mutating commands use a store-wide writer lock, wait briefly for another writer, recover locks from dead owners, and fail clearly if the store remains busy; after an interrupted stale-lock recovery, remove `.tickets/.lock.reaper` only after confirming no writer is active
- Ticket creation, updates, and notes are validated and published atomically; rewrites preserve ticket permissions
- `show` uses `TICKET_PAGER` first, then `PAGER`, when stdout is a TTY

## Upstream

This is a customized, simplified fork of the [original `ticket` project](https://github.com/wedow/ticket). It is tailored to my own workflow and may or may not be useful to others.

## License

MIT
