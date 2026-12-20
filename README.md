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

```bash
tk - minimal ticket system with dependency tracking

Usage: tk <command> [args]

Commands:
  init [--tracked]         Initialize .tickets/ and ignore it by default
  create [title] [options] Create ticket, prints ID
    -d, --description      Description text, or '-' to read from stdin
    -p, --priority         Priority 0-4, 0=highest [default: 2]
    --draft                Create a draft instead of an open ticket
    --start                Create in progress (incompatible with --draft)
    --parent               Parent ticket ID
    --                     End options (for titles starting with '-')
  update <id> [options]    Replace title, description, priority, or parent; keep status and notes
  start <id>               Set status to in_progress
  close <id> [--note text] Close and optionally append a note atomically
  reopen <id>              Set status to open
  status <id> <status>     Update status (draft|open|in_progress|closed)
  dep <id> <dep-id>        Add dependency (id depends on dep-id)
  dep tree [--full] [id]   Show dependency tree, optionally for one ticket
  undep <id> <dep-id>      Remove dependency
  ls|list [--status X]... [--parent ID]  List tickets, optionally just descendants of ID
  tree [id] [--status X]...              Show matching tickets and their ancestors
  ready [--parent ID]      List open/in-progress tickets with deps resolved
  blocked                  List open/in-progress tickets with unresolved deps
  done                     Exit 0 when all tickets are closed, 1 otherwise
  closed [--limit N]       List recently closed tickets (default 20, by mtime)
  prune                    Remove unreachable closed tickets across the entire store
  delete <id>              Delete one unreferenced ticket
  show <id>                Display ticket
  add-note <id> [text]     Append timestamped note (or pipe via stdin)

Create work with 'tk create "Title"' and optionally group it under a larger task with '--parent <id>' to model a subtask. Use 'tk dep <id> <dep-id>' when one ticket is blocked by another ticket and cannot be completed first. In other words, A -> B means ticket A depends on B. Use parent/child links to describe breakdown of work, and dependency links to describe execution order or blocking relationships. Dependencies that would introduce a direct or transitive cycle are rejected.

Examples:
  tk init
  tk create "Ship release notes"
  tk create "Draft changelog" --parent abc123
  tk create "Publish GitHub release" --parent abc123
  tk dep publish-id changelog-id   # publish is blocked by changelog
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

Use `tk close abc123 && tk prune` only when you want **global cleanup of the selected store**, not just the last ticket or its tree. Prune keeps non-closed tickets and all their descendants, then follows parent and dependency links transitively from that set. It deletes all other closed tickets, including unrelated closed trees.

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
