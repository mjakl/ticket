#!/usr/bin/env bash
set -euo pipefail
unset TICKETS_DIR  # Never inherit a caller's pinned store.

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TK="$ROOT_DIR/tk"

PASS_COUNT=0
LAST_STATUS=0
LAST_OUTPUT=""

fail() {
    echo "FAIL: $1" >&2
    if [[ -n "$LAST_OUTPUT" ]]; then
        echo "--- output ---" >&2
        printf '%s\n' "$LAST_OUTPUT" >&2
        echo "-------------" >&2
    fi
    exit 1
}

run_in_dir() {
    local dir="$1"
    shift

    local output_file
    output_file=$(mktemp)
    if (cd "$dir" && "$@") >"$output_file" 2>&1; then
        LAST_STATUS=0
    else
        LAST_STATUS=$?
    fi
    LAST_OUTPUT=$(<"$output_file")
    rm -f "$output_file"
}

# For CLI contracts, check the two streams separately, including stray blank lines.
check_cli() {
    local dir=$1 expected=$2
    shift 2
    LAST_STATUS=0
    (cd "$dir" && "$@") >"$dir/stdout" 2>"$dir/stderr" || LAST_STATUS=$?
    LAST_OUTPUT=$(<"$dir/stderr")
    assert_status "$expected"
    if (( expected == 0 )); then
        [[ ! -s $dir/stderr ]] || fail 'unexpected stderr on success'
        LAST_OUTPUT=$(<"$dir/stdout")
    else
        [[ ! -s $dir/stdout ]] || fail 'unexpected stdout on error'
    fi
}

assert_status() {
    local expected="$1"
    [[ "$LAST_STATUS" -eq "$expected" ]] || fail "expected exit status $expected, got $LAST_STATUS"
}

assert_contains() {
    local needle="$1"
    [[ "$LAST_OUTPUT" == *"$needle"* ]] || fail "expected output to contain: $needle"
}

assert_not_contains() {
    local needle="$1"
    [[ "$LAST_OUTPUT" != *"$needle"* ]] || fail "expected output to not contain: $needle"
}

assert_equals() {
    local expected="$1"
    [[ "$LAST_OUTPUT" == "$expected" ]] || fail "expected output '$expected', got '$LAST_OUTPUT'"
}

new_workspace() {
    mktemp -d
}

assert_nonempty_lines() {
    local count
    count=$(awk 'length { n++ } END { print n+0 }' <<< "$LAST_OUTPUT")
    [[ "$count" -eq "$1" ]] || fail "expected $1 nonempty lines, got $count"
}

file_mtime() {
    local file="$1"
    if stat -c %Y "$file" >/dev/null 2>&1; then
        stat -c %Y "$file"
    else
        stat -f %m "$file"
    fi
}

file_mode() {
    local file="$1"
    if stat -c %a "$file" >/dev/null 2>&1; then
        stat -c %a "$file"
    else
        stat -f %Lp "$file"
    fi
}

process_token() {
    local pid="$1" started
    started=$(LC_ALL=C ps -p "$pid" -o lstart=)
    read -r started <<< "$started"
    printf '%s:%s\n' "$pid" "$started"
}

write_ticket_file() {
    local dir="$1"
    local id="$2"
    local status="$3"
    local title="$4"
    local deps="${5:-[]}"
    local priority="${6:-2}"
    local parent="${7:-}"

    mkdir -p "$dir/.tickets"
    {
        echo "---"
        echo "id: $id"
        echo "status: $status"
        echo "deps: $deps"
        echo "created: 2026-03-20T00:00:00Z"
        echo "priority: $priority"
        [[ -n "$parent" ]] && echo "parent: $parent"
        echo "---"
        echo "# $title"
    } > "$dir/.tickets/$id.md"
}

test_frontmatter_parser_ignores_body_hr() {
    local dir
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Parser regression"
    assert_status 0
    local id="$LAST_OUTPUT"
    local file="$dir/.tickets/$id.md"

    cat >> "$file" <<'EOF'
## Notes

---
status: closed
EOF

    run_in_dir "$dir" "$TK" ls
    assert_status 0
    assert_contains "$id"
    assert_contains "[open] - Parser regression"

    run_in_dir "$dir" "$TK" ready
    assert_status 0
    assert_contains "$id"
    assert_contains "[P2][open] - Parser regression"

    run_in_dir "$dir" "$TK" closed
    assert_status 0
    assert_not_contains "$id"

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: open"

    rm -rf "$dir"
}

test_titles_with_pipe_render_in_ready_and_blocked() {
    local dir
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "A | B"
    assert_status 0
    local ready_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" ready
    assert_status 0
    assert_contains "$ready_id"
    assert_contains "[P2][open] - A | B"

    run_in_dir "$dir" "$TK" create "Blocker"
    assert_status 0
    local blocker_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" create "Needs | Blocker"
    assert_status 0
    local blocked_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" dep "$blocked_id" "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" blocked
    assert_status 0
    assert_contains "$blocked_id"
    assert_contains "[P2][open] - Needs | Blocker <- [$blocker_id]"

    rm -rf "$dir"
}

test_closed_works_in_paths_with_spaces() {
    local base dir
    base=$(new_workspace)
    dir="$base/space dir"
    mkdir -p "$dir"

    run_in_dir "$dir" "$TK" create "Closed ticket"
    assert_status 0
    local id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0

    run_in_dir "$dir" "$TK" closed
    assert_status 0
    assert_contains "$id"
    assert_contains "[closed] - Closed ticket"

    rm -rf "$base"
}

test_create_reports_missing_option_values() {
    local dir
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Missing description" -d
    assert_status 1
    assert_contains "Error: -d requires a value"

    run_in_dir "$dir" "$TK" create "Missing priority" -p
    assert_status 1
    assert_contains "Error: -p requires a value"

    run_in_dir "$dir" "$TK" create "Missing parent" --parent
    assert_status 1
    assert_contains "Error: --parent requires a value"

    rm -rf "$dir"
}

test_create_validates_priority_range() {
    local dir
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Priority zero" -p 0
    assert_status 0

    run_in_dir "$dir" "$TK" create "Priority four" -p 4
    assert_status 0

    run_in_dir "$dir" "$TK" create "Priority five" -p 5
    assert_status 1
    assert_contains "Error: invalid priority '5'. Must be an integer from 0 to 4"

    run_in_dir "$dir" "$TK" create "Priority z" -p z
    assert_status 1
    assert_contains "Error: invalid priority 'z'. Must be an integer from 0 to 4"

    rm -rf "$dir"
}

test_create_retries_on_id_collision() {
    local dir fake_bin state_file
    dir=$(new_workspace)
    fake_bin="$dir/fake-bin"
    state_file="$dir/tr-state"
    mkdir -p "$dir/.tickets" "$fake_bin"

    cat > "$dir/.tickets/abc123.md" <<'EOF'
---
id: abc123
status: open
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
---
# Existing
EOF

    cat > "$fake_bin/tr" <<EOF
#!/usr/bin/env bash
state_file="$state_file"
if [[ ! -f "\$state_file" ]]; then
    echo 1 > "\$state_file"
    printf 'abc123'
else
    printf 'def456'
fi
EOF
    chmod +x "$fake_bin/tr"

    run_in_dir "$dir" env PATH="$fake_bin:$PATH" "$TK" create "Collision retry"
    assert_status 0
    assert_equals "def456"

    [[ -f "$dir/.tickets/abc123.md" ]] || fail "expected original ticket to remain"
    [[ -f "$dir/.tickets/def456.md" ]] || fail "expected retried ticket to be created"

    run_in_dir "$dir" "$TK" show abc123
    assert_status 0
    assert_contains "# Existing"

    run_in_dir "$dir" "$TK" show def456
    assert_status 0
    assert_contains "# Collision retry"

    rm -rf "$dir"
}

test_create_does_not_follow_dangling_symlink() {
    local dir fake_bin state_file
    dir=$(new_workspace)
    fake_bin="$dir/fake-bin"
    state_file="$dir/tr-state"
    mkdir -p "$dir/.tickets" "$fake_bin"
    ln -s ../outside-created.md "$dir/.tickets/abc123.md"

    cat > "$fake_bin/tr" <<EOF
#!/usr/bin/env bash
state_file="$state_file"
if [[ ! -f "\$state_file" ]]; then
    echo 1 > "\$state_file"
    printf 'abc123'
else
    printf 'def456'
fi
EOF
    chmod +x "$fake_bin/tr"

    run_in_dir "$dir" env PATH="$fake_bin:$PATH" "$TK" create "Safe collision"
    assert_status 1
    assert_contains "expected a regular file"
    [[ ! -e "$dir/outside-created.md" ]] || fail "create followed a dangling symlink"
    [[ -L "$dir/.tickets/abc123.md" ]] || fail "expected dangling symlink to remain"
    [[ ! -f "$dir/.tickets/def456.md" ]] || fail "create published into an invalid store"

    rm -rf "$dir"
}

test_parser_errors_are_not_suppressed() {
    local dir fake_bin id
    dir=$(new_workspace)
    fake_bin="$dir/fake-bin"
    mkdir -p "$fake_bin"

    run_in_dir "$dir" "$TK" create "Visible error"
    assert_status 0
    id="$LAST_OUTPUT"

    cat > "$fake_bin/awk" <<'EOF'
#!/usr/bin/env bash
echo "awk exploded" >&2
exit 23
EOF
    chmod +x "$fake_bin/awk"

    run_in_dir "$dir" env PATH="$fake_bin:$PATH" "$TK" ls
    assert_status 23
    assert_contains "awk exploded"

    run_in_dir "$dir" env PATH="$fake_bin:$PATH" "$TK" create "Must not publish" --parent "$id"
    assert_status 1
    assert_contains "awk exploded"
    shopt -s dotglob
    local tickets=("$dir"/.tickets/*.md)
    shopt -u dotglob
    [[ ${#tickets[@]} -eq 1 && "${tickets[0]}" == "$dir/.tickets/$id.md" ]] || fail "expected only the original ticket"

    rm -rf "$dir"
}

test_subcommand_help_does_not_need_ticket_store() {
    local dir
    dir=$(new_workspace)

    check_cli "$dir" 0 "$TK" help
    [[ $(wc -l < "$dir/stdout") -le 25 && ${#LAST_OUTPUT} -le 1400 ]] || fail 'global help is not a cheat sheet'
    assert_contains 'tk help <command>'
    assert_contains 'ready [--parent'
    assert_contains 'create "Title" [--start] [--parent'
    assert_contains 'close ID [--note'
    assert_contains 'A depends on B'
    assert_contains 'prune [--verbose | --json]'
    assert_contains 'STORE-WIDE'
    local overview=$LAST_OUTPUT
    check_cli "$dir" 0 "$TK" --help
    assert_equals "$overview"
    check_cli "$dir" 1 "$TK"
    assert_contains '[E_ARGS] Missing command'
    assert_contains 'tk help'
    check_cli "$dir" 0 "$TK" help init
    assert_contains "export TICKETS_DIR=\"\$PWD/.tickets\""
    assert_contains 'hard links'
    assert_contains 'Stop all writers'
    check_cli "$dir" 0 "$TK" help close
    assert_contains '&& tk close'
    assert_contains 'no rollback'
    check_cli "$dir" 0 "$TK" help prune
    assert_contains 'entire selected store'
    assert_contains '--verbose'
    assert_contains '{"pruned":2,"retained":0}'

    run_in_dir "$dir" "$TK" create --help
    assert_status 0
    assert_contains "Usage: tk create [title] [options]"
    assert_contains "--priority <0-4>"
    assert_contains '--start'
    assert_not_contains "closed [--limit N]"

    run_in_dir "$dir" "$TK" help close
    assert_status 0
    assert_contains '--note -'
    assert_contains 'already closed'
    assert_not_contains "closed [--limit N]"

    run_in_dir "$dir" "$TK" help create
    assert_status 0
    assert_contains "Usage: tk create [title] [options]"
    assert_not_contains "closed [--limit N]"

    run_in_dir "$dir" "$TK" help create --help
    assert_status 0
    assert_contains "Usage: tk create [title] [options]"

    run_in_dir "$dir" "$TK" create "Ignored title" --help
    assert_status 0
    assert_contains "Usage: tk create [title] [options]"
    [[ ! -d "$dir/.tickets" ]] || fail "help should not initialize a ticket store"

    run_in_dir "$dir" "$TK" dep tree missing --help
    assert_status 0
    assert_contains "Usage: tk dep tree [--full] [id]"
    [[ ! -d "$dir/.tickets" ]] || fail "nested help should not initialize a ticket store"

    run_in_dir "$dir" "$TK" dep tree --help
    assert_status 0
    assert_contains "Usage: tk dep tree [--full] [id]"
    assert_contains "--full"
    assert_not_contains "no .tickets directory found"

    run_in_dir "$dir" "$TK" help dep tree
    assert_status 0
    assert_contains "Usage: tk dep tree [--full] [id]"

    run_in_dir "$dir" "$TK" ready --help
    assert_status 0
    assert_contains "Usage: tk ready"
    assert_not_contains "create [title] [options]"

    check_cli "$dir" 0 "$TK" help undep
    assert_contains 'tk undep abc123 def456'

    run_in_dir "$dir" "$TK" help dep-tree
    assert_status 1
    assert_contains "Unknown help topic: dep-tree"

    check_cli "$dir" 1 "$TK" unknown-command
    assert_nonempty_lines 1
    assert_contains "[E_COMMAND] Unknown command: unknown-command"
    assert_contains 'tk help'
    assert_not_contains "no .tickets directory found"

    run_in_dir "$dir" "$TK" unknown-command --help
    assert_status 1
    assert_contains "Unknown command: unknown-command"
    assert_not_contains "Unknown help topic"

    rm -rf "$dir"
}

test_init_creates_store_and_gitignore() {
    local dir count tracked_dir
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" init
    assert_status 0
    assert_contains "Initialized .tickets"
    assert_contains "Ignored .tickets/"
    [[ -d "$dir/.tickets" ]] || fail "expected .tickets directory"
    grep -Eq '^\.tickets/$' "$dir/.gitignore" || fail "expected .tickets/ in .gitignore"

    run_in_dir "$dir" "$TK" init
    assert_status 0
    assert_contains ".tickets/ already ignored"
    count=$(grep -Ec '^\.tickets/$' "$dir/.gitignore")
    [[ "$count" -eq 1 ]] || fail "expected one .tickets/ entry, got $count"

    tracked_dir=$(new_workspace)
    run_in_dir "$tracked_dir" "$TK" init --tracked
    assert_status 0
    assert_contains "Leaving tickets trackable by git"
    [[ -d "$tracked_dir/.tickets" ]] || fail "expected tracked .tickets directory"
    [[ ! -f "$tracked_dir/.gitignore" ]] || fail "did not expect .gitignore for tracked init"

    rm -rf "$dir" "$tracked_dir"
}

test_read_commands_allow_missing_store() {
    local dir cmd
    dir=$(new_workspace)

    for cmd in list ready blocked tree closed; do
        run_in_dir "$dir" "$TK" "$cmd"
        assert_status 0
        assert_equals ""
    done

    run_in_dir "$dir" "$TK" dep tree
    assert_status 0
    assert_equals ""

    run_in_dir "$dir" "$TK" 'done'
    assert_status 0
    assert_contains "All tickets are closed"

    run_in_dir "$dir" "$TK" show missing
    assert_status 1
    assert_contains "Error: no .tickets directory found"

    rm -rf "$dir"
}

test_recovery_diagnostics_and_clean_streams() {
    local dir i id
    dir=$(new_workspace)
    check_cli "$dir" 1 "$TK" close abc123
    assert_contains '[E_STORE]'
    assert_contains 'working directory'
    assert_contains 'TICKETS_DIR'
    assert_not_contains 'tk init'
    assert_not_contains 'tk create'
    check_cli "$dir" 1 env TICKETS_DIR="$dir/missing" "$TK" show abc123
    assert_contains '[E_STORE]'
    assert_contains 'TICKETS_DIR'
    [[ ! -e $dir/missing && ! -e $dir/.tickets ]] || fail 'missing store was created'

    for ((i=1; i<=12; i++)); do
        printf -v id 'abc%03d' "$i"
        write_ticket_file "$dir" "$id" closed "Candidate $i"
        printf '\nNot part of error output\n' >> "$dir/.tickets/$id.md"
    done
    cp -R "$dir/.tickets" "$dir/before"
    check_cli "$dir" 1 "$TK" delete abc
    assert_contains '[E_AMBIGUOUS]'
    assert_contains 'abc001 "Candidate 1", abc002 "Candidate 2"'
    assert_contains 'abc005 "Candidate 5"'
    assert_contains '(more matches)'
    assert_contains 'full ID'
    assert_not_contains 'abc006'
    assert_not_contains 'Not part'
    [[ $(wc -c < "$dir/stderr") -le 480 ]] || fail 'unbounded ambiguity diagnostic'
    check_cli "$dir" 1 "$TK" show absent
    assert_contains "[E_NOT_FOUND] Error: ticket 'absent' not found"
    assert_contains 'tk ls'
    check_cli "$dir" 1 "$TK" close abc001 --note retry
    assert_contains '[E_CLOSED]'
    assert_contains 'tk show abc001'
    assert_contains 'tk add-note abc001'
    check_cli "$dir" 1 "$TK" dep tree --bogus
    assert_contains '[E_ARGS] Unknown option: --bogus'
    assert_contains 'tk help dep tree'
    assert_nonempty_lines 3
    check_cli "$dir" 1 "$TK" update abc001 -p 7
    assert_contains '[E_ARGS]'
    assert_contains 'tk help update'
    check_cli "$dir" 1 "$TK" close
    assert_contains '[E_ARGS]'
    assert_contains 'Usage: tk close'
    diff -r "$dir/before" "$dir/.tickets" || fail 'rejected command changed a ticket'

    check_cli "$dir" 0 "$TK" create --start 'New work'
    [[ $LAST_OUTPUT =~ ^[a-z0-9]{6}$ && $(wc -c < "$dir/stdout") -eq 7 ]] || fail 'expected exactly ID and newline'
    check_cli "$dir" 0 "$TK" ls
    assert_nonempty_lines 13
    assert_contains 'abc012'
    rm -rf "$dir"
}

test_create_reads_description_from_stdin() {
    local dir id
    dir=$(new_workspace)

    run_in_dir "$dir" bash -c 'printf "%s\n" "Line one" "\`literal selector\`" "\$VALUE stays literal" | "$1" create "Stdin description" -d -' _ "$TK"
    assert_status 0
    id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "# Stdin description"
    assert_contains "Line one"
    assert_contains "\`literal selector\`"
    assert_contains "\$VALUE stays literal"

    run_in_dir "$dir" "$TK" create "Dash description" "--description=-n"
    assert_status 0
    id="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    grep -Fx -- '-n' "$dir/.tickets/$id.md" >/dev/null || fail "expected literal -n description"

    run_in_dir "$dir" "$TK" create -- "-n"
    assert_status 0
    id="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "# -n"

    rm -rf "$dir"
}

test_list_and_closed_option_parsing() {
    local dir
    dir=$(new_workspace)

    write_ticket_file "$dir" open01 open "Open ticket"
    write_ticket_file "$dir" prog01 in_progress "Progress ticket"
    write_ticket_file "$dir" shut01 closed "Closed ticket"
    write_ticket_file "$dir" shut02 closed "Second closed ticket"

    run_in_dir "$dir" "$TK" list --status open
    assert_status 0
    assert_contains "open01"
    assert_not_contains "prog01"
    assert_not_contains "shut01"

    run_in_dir "$dir" "$TK" list --status open --status in_progress
    assert_status 0
    assert_contains "open01"
    assert_contains "prog01"
    assert_not_contains "shut01"

    run_in_dir "$dir" "$TK" list --status=closed
    assert_status 0
    assert_contains "shut01"
    assert_contains "shut02"
    assert_not_contains "open01"

    run_in_dir "$dir" "$TK" list --format json
    assert_status 1
    assert_contains "Unknown option: --format"

    run_in_dir "$dir" "$TK" list --status bogus
    assert_status 1
    assert_contains "Error: invalid status 'bogus'"

    run_in_dir "$dir" "$TK" closed --limit 1
    assert_status 0
    assert_nonempty_lines 1

    run_in_dir "$dir" "$TK" closed --limit=1
    assert_status 0
    assert_nonempty_lines 1

    run_in_dir "$dir" "$TK" closed --all
    assert_status 1
    assert_contains "Unknown option: --all"

    rm -rf "$dir"
}

test_closed_filters_before_applying_limit() {
    local dir id i
    dir=$(new_workspace)

    write_ticket_file "$dir" old001 closed "Old closed ticket"
    touch -t 202001010000 "$dir/.tickets/old001.md"

    for i in {1..101}; do
        printf -v id 'o%05d' "$i"
        write_ticket_file "$dir" "$id" open "Open $i"
    done

    run_in_dir "$dir" "$TK" closed
    assert_status 0
    assert_contains "old001"

    for i in {1..105}; do
        printf -v id 'c%05d' "$i"
        write_ticket_file "$dir" "$id" closed "Closed $i"
    done

    run_in_dir "$dir" "$TK" closed --limit 150
    assert_status 0
    assert_nonempty_lines 106

    run_in_dir "$dir" "$TK" closed --limit 2
    assert_status 0
    assert_nonempty_lines 2

    rm -rf "$dir"
}

test_commands_reject_unexpected_arguments() {
    local dir invalid_dir id other_id
    invalid_dir=$(new_workspace)

    run_in_dir "$invalid_dir" "$TK" create "First" "Second"
    assert_status 1
    assert_contains "Unexpected argument: Second"
    assert_contains "Usage: tk create [title] [options]"
    [[ ! -d "$invalid_dir/.tickets" ]] || fail "invalid create should not initialize a ticket store"

    run_in_dir "$invalid_dir" "$TK" create -d --bogus
    assert_status 1
    assert_contains "Error: -d requires a value"
    [[ ! -d "$invalid_dir/.tickets" ]] || fail "invalid description option should not initialize a ticket store"

    run_in_dir "$invalid_dir" "$TK" create "Child" --parent missing
    assert_status 1
    assert_contains "Error: ticket 'missing' not found"
    [[ ! -d "$invalid_dir/.tickets" ]] || fail "invalid parent should not initialize a ticket store"
    rm -rf "$invalid_dir"

    dir=$(new_workspace)
    run_in_dir "$dir" "$TK" create "Primary"
    assert_status 0
    id="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "Other"
    assert_status 0
    other_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" start "$id" extra
    assert_status 1
    assert_contains "Usage: tk start <id>"
    run_in_dir "$dir" "$TK" close "$id" extra
    assert_status 1
    assert_contains "Usage: tk close <id>"
    run_in_dir "$dir" "$TK" reopen "$id" extra
    assert_status 1
    assert_contains "Usage: tk reopen <id>"
    run_in_dir "$dir" "$TK" status "$id" closed extra
    assert_status 1
    assert_contains "Usage: tk status <id> <status>"

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: open"

    run_in_dir "$dir" "$TK" dep "$id" "$other_id" extra
    assert_status 1
    assert_contains "Usage: tk dep <id> <dependency-id>"
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "deps: []"

    run_in_dir "$dir" "$TK" dep "$id" "$other_id"
    assert_status 0
    run_in_dir "$dir" "$TK" undep "$id" "$other_id" extra
    assert_status 1
    assert_contains "Usage: tk undep <id> <dependency-id>"
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "deps: [$other_id]"

    run_in_dir "$dir" "$TK" dep tree --bogus
    assert_status 1
    assert_contains "Unknown option: --bogus"
    assert_contains "Usage: tk dep tree [--full] [id]"
    run_in_dir "$dir" "$TK" tree --bogus
    assert_status 1
    assert_contains "Unknown option: --bogus"
    run_in_dir "$dir" "$TK" ready extra
    assert_status 1
    assert_contains "Unexpected argument: extra"
    run_in_dir "$dir" "$TK" blocked --bogus
    assert_status 1
    assert_contains "Unknown option: --bogus"

    run_in_dir "$dir" "$TK" delete "$id" extra
    assert_status 1
    assert_contains "Usage: tk delete <id>"
    [[ -f "$dir/.tickets/$id.md" ]] || fail "invalid delete should not remove the ticket"
    run_in_dir "$dir" "$TK" show "$id" extra
    assert_status 1
    assert_contains "Usage: tk show <id>"

    cp "$dir/.tickets/$id.md" "$dir/ticket-before-option.md"
    run_in_dir "$dir" "$TK" add-note "$id" ""
    assert_status 1
    assert_contains "Error: no note provided"
    cmp -s "$dir/.tickets/$id.md" "$dir/ticket-before-option.md" || fail "empty note should not change the ticket"

    run_in_dir "$dir" bash -c ': | "$1" add-note "$2"' _ "$TK" "$id"
    assert_status 1
    assert_contains "Error: no note provided"
    cmp -s "$dir/.tickets/$id.md" "$dir/ticket-before-option.md" || fail "empty stdin note should not change the ticket"

    run_in_dir "$dir" "$TK" add-note "$id" --bogus
    assert_status 1
    assert_contains "Unknown option: --bogus"
    cmp -s "$dir/.tickets/$id.md" "$dir/ticket-before-option.md" || fail "unknown add-note option should not change the ticket"

    run_in_dir "$dir" "$TK" add-note "$id" -- "--help is literal text"
    assert_status 0
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "--help is literal text"

    cp "$dir/.tickets/$id.md" "$dir/ticket-before-help.md"
    run_in_dir "$dir" "$TK" add-note "$id" --help
    assert_status 0
    assert_contains "Usage: tk add-note <id> [note text]"
    cmp -s "$dir/.tickets/$id.md" "$dir/ticket-before-help.md" || fail "help should not append a note"

    rm -rf "$dir"
}

test_unreadable_lock_is_not_contention() {
    local dir lock
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    lock="$dir/.tickets/.lock"
    printf '%s\n' '99999999:stale process' > "$lock"
    cp -R "$dir/.tickets" "$dir/before"
    chmod 000 "$lock"
    check_cli "$dir" 1 "$TK" close task01
    assert_contains '[E_LOCK]'
    assert_contains 'cannot read'
    assert_contains 'permissions'
    assert_not_contains '[E_BUSY]'
    [[ -f $lock && ! -r $lock ]] || fail 'unreadable lock displaced or made readable'
    chmod 600 "$lock"
    diff -r "$dir/before" "$dir/.tickets" || fail 'unreadable lock did not fail closed'
    rm -rf "$dir"
}

test_writer_lock_waits_and_recovers() {
    local dir id holder
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Locked ticket"
    assert_status 0
    id="$LAST_OUTPUT"

    (
        process_token "$BASHPID" > "$dir/.tickets/.lock"
        sleep 0.3
        rm -f "$dir/.tickets/.lock"
    ) &
    holder=$!
    while [[ ! -s "$dir/.tickets/.lock" ]]; do sleep 0.01; done
    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0
    wait "$holder"

    printf '%s\n' '99999999:stale process' > "$dir/.tickets/.lock"
    run_in_dir "$dir" "$TK" reopen "$id"
    assert_status 0
    [[ ! -e "$dir/.tickets/.lock" ]] || fail "expected stale lock recovery"

    # Hold the legacy writer's descriptor open across the entire retry
    # window, then resume writing through it. The path must still refer
    # to the same file, and the contender must not have changed the ticket.
    local token
    token=$(process_token "$$")
    {
        run_in_dir "$dir" "$TK" close "$id"
        assert_status 1
        assert_contains '[E_LOCK] Error: empty ticket-store lock'
        assert_not_contains '[E_BUSY]'
        assert_contains 'stopping all writers'
        [[ -f $dir/.tickets/.lock && ! -s $dir/.tickets/.lock ]] || fail 'empty legacy lock displaced'
        printf '%s\n' "$token" >&9
    } 9> "$dir/.tickets/.lock"
    [[ $(<"$dir/.tickets/.lock") == "$token" ]] || fail 'legacy writer lost its lock'
    grep -qx 'status: open' "$dir/.tickets/$id.md" || fail 'contender wrote under an empty lock'
    rm -f "$dir/.tickets/.lock"

    printf '%s\n' '99999999:stale process' > "$dir/.tickets/.lock"
    mkdir "$dir/.tickets/.lock.reaper"
    cp -R "$dir/.tickets" "$dir/before"
    check_cli "$dir" 1 "$TK" close "$id"
    assert_contains '[E_LOCK]'
    assert_contains '.lock.reaper'
    assert_contains 'stop all writers'
    assert_not_contains '[E_BUSY]'
    diff -r "$dir/before" "$dir/.tickets" || fail 'blocked recovery changed the store or locks'
    rmdir "$dir/.tickets/.lock.reaper"
    run_in_dir "$dir" "$TK" status "$id" open
    assert_status 0
    [[ ! -e "$dir/.tickets/.lock" ]] || fail "expected stale lock recovery after removing orphaned reaper"

    mkdir "$dir/.tickets/.lock"
    run_in_dir "$dir" "$TK" close "$id"
    assert_status 1
    assert_contains "invalid ticket-store lock"
    rmdir "$dir/.tickets/.lock"

    (
        TZ=EST5 process_token "$BASHPID" > "$dir/.tickets/.lock"
        sleep 5
    ) &
    holder=$!
    while [[ ! -s "$dir/.tickets/.lock" ]]; do sleep 0.01; done
    check_cli "$dir" 1 env TZ=UTC0 "$TK" close "$id"
    assert_contains "[E_BUSY] Error: ticket store is busy"
    assert_contains 'no tickets changed by this command'
    assert_contains 'retry'
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    rm -f "$dir/.tickets/.lock"

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: open"

    rm -rf "$dir"
}

test_lock_publication_is_atomic() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task

    # Stop exactly at the token write, after shell redirections have opened
    # the file. A reaper must never be able to observe an empty public lock.
    # Let another writer complete while this one is still initializing.
    cat > "$dir/probe" <<'EOF'
printf() {
    if [[ -n ${STORE_LOCK_TOKEN:-} && ${2:-} == "$STORE_LOCK_TOKEN" ]]; then
        [[ ! -e $STORE_LOCK_PATH ]] || return 1
        BASH_ENV='' "$PROBE_TK" add-note task01 first >first.out || return 1
    fi
    builtin printf "$@"
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" PROBE_TK="$TK" "$TK" add-note task01 second
    assert_status 0
    grep -qx first "$dir/.tickets/task01.md" || fail 'lost first note during lock publication'
    grep -qx second "$dir/.tickets/task01.md" || fail 'lost second note during lock publication'

    # A symlink to a directory appearing after the preflight check must not
    # turn ln into a write inside that directory.
    mkdir "$dir/outside"
    cat > "$dir/probe" <<'EOF'
ln() {
    command ln -s ../outside .tickets/.lock || return 1
    command ln "$@"
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close task01
    assert_status 1
    [[ -L $dir/.tickets/.lock && ! -e $dir/outside/.lock ]] || fail 'lock publication followed a symlink'
    grep -qx 'status: open' "$dir/.tickets/task01.md" || fail 'wrote without owning the lock'
    rm -rf "$dir"
}

test_legacy_lock_compatibility() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    # Emulate the old writer's exact comparison while the new writer is
    # about to publish. A mismatch would authorize reaping this live lock.
    cat > "$dir/probe" <<'EOF'
mv() {
    local started
    started=$(LC_ALL=C ps -p "$$" -o lstart=) || return 1
    read -r started <<< "$started"
    [[ $(<.tickets/.lock) == "$$:$started" ]] || return 1
    command mv "$@"
}
EOF
    run_in_dir "$dir" env TZ=EST5 BASH_ENV="$dir/probe" "$TK" add-note task01 compatible
    assert_status 0
    grep -qx compatible "$dir/.tickets/task01.md" || fail 'missing note with legacy lock format'
    rm -rf "$dir"
}

test_lock_publication_failure() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    cp -R "$dir/.tickets" "$dir/before"
    cat > "$dir/probe" <<'EOF'
ln() {
    echo attempt >> attempts
    return 1
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close task01
    assert_status 1
    assert_contains 'hard link'
    assert_contains '[E_LOCK]'
    assert_not_contains '[E_BUSY]'
    assert_not_contains 'busy'
    [[ $(wc -l < "$dir/attempts") -le 3 ]] || fail 'repeated failed lock publication'
    diff -r "$dir/before" "$dir/.tickets" || fail 'failed link changed store or leaked lock files'

    # A competitor can release before the failed link is inspected.
    cat > "$dir/probe" <<'EOF'
ln() {
    if [[ ! -e raced ]]; then : > raced; return 1; fi
    command ln "$@"
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close task01
    assert_status 0
    rm -rf "$dir"
}

test_writer_lock_across_timezones() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    # Force contention after the first writer prepared its replacement. A
    # second success here would be silently overwritten by the pending mv.
    cat > "$dir/probe" <<'EOF'
mv() {
    if BASH_ENV='' TZ=EST5 "$PROBE_TK" add-note task01 competing >other.out 2>&1; then
        return 1
    fi
    command mv "$@"
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" PROBE_TK="$TK" TZ=UTC0 "$TK" add-note task01 original
    assert_status 0
    grep -q 'ticket store is busy' "$dir/other.out" || fail 'different timezone bypassed a live owner'
    run_in_dir "$dir" env TZ=EST5 "$TK" add-note task01 competing
    assert_status 0
    grep -qx original "$dir/.tickets/task01.md" || fail 'lost original note'
    grep -qx competing "$dir/.tickets/task01.md" || fail 'lost competing note'
    rm -rf "$dir"
}

test_large_store_bounded_arguments() {
    local dir store pad id i
    dir=$(new_workspace)
    printf -v pad '%0210d' 0
    store="$dir/$pad"$' space\\061\n'
    mkdir "$store"
    for ((i=0; i<650; i++)); do
        printf -v id 'a%05d' "$i"
        printf '%s\n' '---' "id: $id" 'status: closed' 'deps: []' 'created: now' 'priority: 2' '---' > "$store/$id.md"
    done
    # Linux derives ARG_MAX from the stack limit (128 KiB here). The full
    # path list exceeds that limit for both the validator and deletion.
    run_in_dir "$dir" env TICKETS_DIR="$store" bash -c '
        if [[ $OSTYPE == linux* ]]; then ulimit -s 512 || exit 1; fi
        "$1" add-note a00000 note && "$1" prune
    ' _ "$TK"
    assert_status 0
    assert_contains 'Pruned 650 ticket(s). Retained 0 closed ticket(s).'
    assert_nonempty_lines 2  # add-note and one summary, even across removal batches
    rmdir "$store" || fail 'large prune left files behind'
    rm -rf "$dir"
}

test_status_padding_is_consistent() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 'closed   ' Padded
    run_in_dir "$dir" "$TK" 'done'
    assert_status 0
    run_in_dir "$dir" "$TK" closed
    assert_status 0
    assert_contains 'task01'
    run_in_dir "$dir" "$TK" close task01
    assert_status 0
    grep -qx 'status: closed' "$dir/.tickets/task01.md" || fail 'close did not canonicalize status'
    run_in_dir "$dir" "$TK" 'done'
    assert_status 0
    run_in_dir "$dir" "$TK" prune --verbose
    assert_status 0
    assert_contains 'Pruned task01'
    rm -rf "$dir"
}

test_concurrent_writers_are_serialized() {
    local dir task dep_one dep_two p1 p2 s1 s2
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Task"
    assert_status 0
    task="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "Dependency one"
    assert_status 0
    dep_one="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "Dependency two"
    assert_status 0
    dep_two="$LAST_OUTPUT"

    (cd "$dir" && "$TK" dep "$task" "$dep_one" >dep-one.out 2>&1) & p1=$!
    (cd "$dir" && "$TK" dep "$task" "$dep_two" >dep-two.out 2>&1) & p2=$!
    if wait "$p1"; then s1=0; else s1=$?; fi
    if wait "$p2"; then s2=0; else s2=$?; fi
    [[ $s1 -eq 0 && $s2 -eq 0 ]] || fail "expected concurrent dependency updates to succeed"

    run_in_dir "$dir" "$TK" show "$task"
    assert_status 0
    assert_contains "$dep_one"
    assert_contains "$dep_two"

    (cd "$dir" && "$TK" add-note "$task" "Concurrent note one" >note-one.out 2>&1) & p1=$!
    (cd "$dir" && "$TK" add-note "$task" "Concurrent note two" >note-two.out 2>&1) & p2=$!
    if wait "$p1"; then s1=0; else s1=$?; fi
    if wait "$p2"; then s2=0; else s2=$?; fi
    [[ $s1 -eq 0 && $s2 -eq 0 ]] || fail "expected concurrent notes to succeed"

    run_in_dir "$dir" "$TK" show "$task"
    assert_status 0
    assert_contains "Concurrent note one"
    assert_contains "Concurrent note two"

    rm -rf "$dir"
}

test_concurrent_workflows_on_large_store() {
    local dir i id prev deps pid
    local -a pids=()
    dir=$(new_workspace)
    for ((i=0; i<112; i++)); do
        printf -v id 't%05d' "$i"
        deps='[]'
        if (( i > 0 )); then deps="[$prev]"; fi
        write_ticket_file "$dir" "$id" open "Task $i" "$deps"
        prev=$id
    done

    # Each agent appends to the same ticket, then closes its own task.
    for i in {1..6}; do
        (
            cd "$dir"
            "$TK" add-note t00000 "Agent $i" && "$TK" close "t0000$i"
        ) >"$dir/agent-$i" 2>&1 &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" || fail "concurrent workflow failed"; done
    for i in {1..6}; do
        [[ $(grep -Fxc "Agent $i" "$dir/.tickets/t00000.md") == 1 ]] || fail "lost or duplicated note $i"
        grep -qx 'status: closed' "$dir/.tickets/t0000$i.md" || fail "lost close $i"
    done
    run_in_dir "$dir" "$TK" dep t00000 t00111
    assert_status 1
    assert_contains 'dependency would create a cycle'
    run_in_dir "$dir" "$TK" prune
    assert_status 0
    assert_contains 'Retained 6 closed ticket(s)'
    write_ticket_file "$dir" t00000 open 'Introduce a long cycle' '[t00111]'
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains 'dependency cycle involving'
    [[ ! -e $dir/.tickets/.lock ]] || fail 'concurrent writers left the store locked'
    rm -rf "$dir"
}

test_pinned_chains_and_global_prune() {
    local dir project
    dir=$(new_workspace)
    project="$dir/project with spaces\\061"
    write_ticket_file "$project" abc123 open Task
    write_ticket_file "$project" old001 closed Unrelated
    write_ticket_file "$dir/other" abc123 open Other
    write_ticket_file "$dir/other" old001 closed Other
    cp -R "$dir/other/.tickets" "$dir/before"

    run_in_dir "$project" bash -c '
        export TICKETS_DIR="$PWD/.tickets"
        cd "$2" && "$1" add-note abc "" && "$1" close abc
    ' _ "$TK" "$dir/other"
    assert_status 1
    assert_contains 'no note provided'
    grep -qx 'status: open' "$project/.tickets/abc123.md" || fail 'failed note should stop the chain'
    run_in_dir "$project" bash -c '
        export TICKETS_DIR="$PWD/.tickets"
        cd "$2" && id=$("$1" create Next) && "$1" start "$id" &&
            "$1" add-note abc123 Done && "$1" close abc123 && "$1" prune --verbose
    ' _ "$TK" "$dir/other"
    assert_status 0
    assert_contains 'Pruned abc123'
    assert_contains 'Pruned old001'
    grep -qx 'status: in_progress' "$project"/.tickets/*.md || fail 'new task not started'
    diff -r "$dir/before" "$dir/other/.tickets" || fail 'chain changed the unpinned project'
    rm -rf "$dir"
}

test_literal_graph_ids() {
    local dir
    dir=$(new_workspace)
    # These are distinct IDs even though awk can interpret each as the number 1.
    write_ticket_file "$dir" 000001 closed One
    write_ticket_file "$dir" 1e0000 closed Two '[000001]'
    write_ticket_file "$dir" 01e000 open Three '[ 1e0000 , 000001 ]' 2 0001e0
    write_ticket_file "$dir" 0001e0 closed Ancestor
    write_ticket_file "$dir" 000008 closed Sibling '[]' 2 0001e0
    run_in_dir "$dir" "$TK" dep 000001 01e00
    assert_status 1
    assert_contains 'dependency would create a cycle'
    run_in_dir "$dir" "$TK" delete 1e0000
    assert_status 1
    assert_contains 'dependency of 01e000'
    run_in_dir "$dir" "$TK" prune --verbose
    assert_status 0
    assert_contains 'Retained 3 closed ticket(s)'
    assert_contains 'Pruned 000008'
    run_in_dir "$dir" "$TK" undep 01e00 1e0000
    assert_status 0
    grep -Fxq 'deps: [000001]' "$dir/.tickets/01e000.md" || fail 'wrong numeric dependency removed'
    run_in_dir "$dir" "$TK" delete 1e0000
    assert_status 0
    write_ticket_file "$dir" 01e000 open Three '[1e0000]'
    run_in_dir "$dir" "$TK" close 01e000
    assert_status 1
    assert_contains "missing dependency '1e0000'"
    write_ticket_file "$dir" 01e000 open Three '[000001, 000001]'
    run_in_dir "$dir" "$TK" undep 01e000 000001
    assert_status 1
    assert_contains 'duplicate dependency 000001'
    write_ticket_file "$dir" 01e000 open Three '[1e0000]' 2 1e0000
    run_in_dir "$dir" "$TK" undep 01e000 1e0000
    assert_status 1
    assert_contains "missing parent '1e0000'"
    mv "$dir/.tickets/01e000.md" "$dir/.tickets/1e0000.md"
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains 'filename does not match frontmatter id 01e000'
    rm -rf "$dir"
}

test_atomic_updates_preserve_permissions() {
    local dir task dep file
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Private ticket"
    assert_status 0
    task="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "Dependency"
    assert_status 0
    dep="$LAST_OUTPUT"
    file="$dir/.tickets/$task.md"
    chmod 600 "$file"

    run_in_dir "$dir" "$TK" start "$task"
    assert_status 0
    [[ "$(file_mode "$file")" == "600" ]] || fail "status update changed ticket permissions"
    run_in_dir "$dir" "$TK" dep "$task" "$dep"
    assert_status 0
    [[ "$(file_mode "$file")" == "600" ]] || fail "dependency update changed ticket permissions"
    run_in_dir "$dir" "$TK" undep "$task" "$dep"
    assert_status 0
    [[ "$(file_mode "$file")" == "600" ]] || fail "dependency removal changed ticket permissions"
    run_in_dir "$dir" "$TK" add-note "$task" "Private note"
    assert_status 0
    [[ "$(file_mode "$file")" == "600" ]] || fail "note update changed ticket permissions"

    chmod 444 "$file"
    run_in_dir "$dir" "$TK" close "$task"
    assert_status 0
    [[ "$(file_mode "$file")" == "444" ]] || fail "read-only status update changed ticket permissions"
    run_in_dir "$dir" "$TK" add-note "$task" "Read-only note"
    assert_status 0
    [[ "$(file_mode "$file")" == "444" ]] || fail "read-only note update changed ticket permissions"

    run_in_dir "$dir" bash -c 'umask 0777; "$1" add-note "$2" "Restrictive umask note"' _ "$TK" "$task"
    assert_status 0
    [[ "$(file_mode "$file")" == "444" ]] || fail "restrictive umask changed ticket permissions"

    [[ ! -e "$dir/.tickets/.lock" && ! -L "$dir/.tickets/.lock" ]] || fail "writer lock was not cleaned up"
    [[ ! -d "$dir/.tickets/.lock.reaper" ]] || fail "lock reaper was not cleaned up"
    shopt -s nullglob
    local temps=("$dir"/.tickets/.tk.tmp.*)
    shopt -u nullglob
    [[ ${#temps[@]} -eq 0 ]] || fail "temporary ticket files were not cleaned up"

    rm -rf "$dir"
}

test_create_show_and_status_flow() {
    local dir id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Core flow" -d "Initial body"
    assert_status 0
    id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: open"
    assert_contains "# Core flow"
    assert_contains "Initial body"

    run_in_dir "$dir" "$TK" start "$id"
    assert_status 0

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: in_progress"

    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0

    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains "status: closed"

    rm -rf "$dir"
}

test_draft_creation_and_transitions() {
    local dir id cmd expected
    dir=$(new_workspace)
    write_ticket_file "$dir" root01 open Project

    run_in_dir "$dir" "$TK" create --draft --parent root01 -d 'Needs clarification' -p 1 -- '- proposal'
    assert_status 0
    id="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains 'status: draft'
    assert_contains 'parent: root01'
    assert_contains 'priority: 1'
    assert_contains '# - proposal'
    assert_contains 'Needs clarification'

    run_in_dir "$dir" "$TK" update "$id" -t 'Revised proposal'
    assert_status 0
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains 'status: draft'
    assert_contains '# Revised proposal'

    run_in_dir "$dir" "$TK" status "$id" open
    assert_status 0
    assert_contains "Updated $id -> open"
    for cmd in reopen start close; do
        run_in_dir "$dir" "$TK" status "$id" draft
        assert_status 0
        assert_contains "Updated $id -> draft"
        run_in_dir "$dir" "$TK" "$cmd" "$id"
        assert_status 0
        case "$cmd" in
            reopen) expected=open ;;
            start) expected=in_progress ;;
            close) expected=closed ;;
        esac
        run_in_dir "$dir" "$TK" show "$id"
        assert_status 0
        assert_contains "status: $expected"
    done
    rm -rf "$dir"
}

test_draft_queue_filters_and_dependencies() {
    local dir cmd
    dir=$(new_workspace)
    write_ticket_file "$dir" idea01 draft Proposal
    write_ticket_file "$dir" idea02 draft Outline '[idea01]'
    write_ticket_file "$dir" task01 open Implement

    run_in_dir "$dir" "$TK" dep task01 idea02
    assert_status 0
    run_in_dir "$dir" "$TK" dep tree task01
    assert_status 0
    assert_contains '[draft] - Outline'
    assert_contains '[draft] - Proposal'

    for cmd in ls tree; do
        run_in_dir "$dir" "$TK" "$cmd" --status draft
        assert_status 0
        assert_nonempty_lines 2
        assert_contains '[draft] - Outline'
        assert_contains '[draft] - Proposal'
        run_in_dir "$dir" "$TK" "$cmd" --status draft --status open
        assert_status 0
        assert_nonempty_lines 3
        assert_contains '[open] - Implement'
    done
    run_in_dir "$dir" "$TK" ready
    assert_status 0
    assert_equals ''
    run_in_dir "$dir" "$TK" blocked
    assert_status 0
    assert_nonempty_lines 1
    assert_contains '[open] - Implement'
    assert_contains '[idea02]'
    rm -rf "$dir"
}

test_draft_remains_unfinished_after_prune() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" idea01 draft Proposal '[done01]'
    write_ticket_file "$dir" done01 closed Research
    write_ticket_file "$dir" done02 closed Unrelated

    run_in_dir "$dir" "$TK" prune
    assert_status 0
    run_in_dir "$dir" "$TK" closed
    assert_status 0
    assert_nonempty_lines 1
    assert_contains '[closed] - Research'
    run_in_dir "$dir" "$TK" 'done'
    assert_status 1
    assert_contains '[draft] - Proposal'
    assert_not_contains 'Research'
    rm -rf "$dir"
}

test_create_started() {
    local dir id
    dir=$(new_workspace)
    run_in_dir "$dir" "$TK" create --start --draft invalid
    assert_status 1
    assert_contains 'cannot be combined'
    run_in_dir "$dir" "$TK" create --draft invalid --start
    assert_status 1
    assert_contains 'cannot be combined'
    [[ ! -e $dir/.tickets ]] || fail 'invalid create initialized the store'

    write_ticket_file "$dir" root01 open Root
    # A two-step implementation cannot pass this pre-publication check.
    cat > "$dir/probe" <<'EOF'
mv() {
    [[ ! -e $2 ]] && grep -qx 'status: in_progress' "$1" || return 1
    command mv "$@"
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" create --start -p 1 --parent root -d Details -- '- started'
    assert_status 0
    id=$LAST_OUTPUT
    [[ $id =~ ^[a-z0-9]{6}$ ]] || fail 'create --start did not print only the ID'
    run_in_dir "$dir" "$TK" show "$id"
    assert_status 0
    assert_contains 'status: in_progress'
    assert_contains 'parent: root01'
    assert_contains 'priority: 1'
    assert_contains '# - started'
    assert_contains Details
    rm -rf "$dir"
}

test_close_with_note() {
    local dir file text
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 in_progress Task
    file="$dir/.tickets/task01.md"
    chmod 640 "$file"
    run_in_dir "$dir" "$TK" add-note task01 previous
    assert_status 0
    # Observe the public file and its replacement at the only rename.
    cat > "$dir/probe" <<'EOF'
cat() {
    [[ ! -e .tickets/.lock ]] || return 1
    command cat "$@"
}
ln() {
    [[ ! -e linked ]] || return 1
    : > linked
    command ln "$@"
}
mv() {
    [[ -s .tickets/.lock && ! -e renamed ]] || return 1
    grep -qx 'status: in_progress' "$2" && ! grep -qx 'last line' "$2" || return 1
    grep -qx 'status: closed' "$1" && grep -qx 'last line' "$1" || return 1
    : > renamed
    command mv "$@"
}
EOF
    text=$'first line: $var \\path\n\nlast line'
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close ask --note - <<< "$text"
    assert_status 0
    assert_contains 'Updated task01 -> closed'
    [[ -f $dir/renamed && -f $dir/linked ]] || fail 'expected a single locked publication'
    [[ $(file_mode "$file") == 640 ]] || fail 'close --note changed permissions'
    [[ $(grep -c '^## Notes' "$file") == 1 ]] || fail 'duplicated notes heading'
    [[ $(<"$file") == *previous*"$text" ]] || fail 'changed previous or multiline note'

    cp "$file" "$dir/closed"
    for text in "$text" conflicting; do
        run_in_dir "$dir" "$TK" close task01 --note "$text"
        assert_status 1
        assert_contains 'already closed'
        assert_contains 'note not added'
        assert_contains 'tk show task01'
        assert_contains 'tk add-note task01'
    done
    run_in_dir "$dir" "$TK" close task01
    assert_status 0
    assert_contains 'already closed'
    cmp -s "$file" "$dir/closed" || fail 'retry changed a closed ticket'
    run_in_dir "$dir" "$TK" reopen task01
    assert_status 0
    run_in_dir "$dir" "$TK" close task01 --note='- fixed again'
    assert_status 0
    grep -Fxq -- '- fixed again' "$file" || fail 'leading dash was not preserved'
    rm -rf "$dir"
}

test_close_note_stdin_integrity() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    cp -R "$dir/.tickets" "$dir/before"

    printf 'first line\nbefore\000after\n' > "$dir/input"
    run_in_dir "$dir" "$TK" close task01 --note - < "$dir/input"
    assert_status 1
    assert_contains 'NUL'
    diff -r "$dir/before" "$dir/.tickets" || fail 'NUL-contaminated note changed the store'

    # A failed reader may already have emitted nonblank text.
    echo 'cat() { printf partial; return 23; }' > "$dir/probe"
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close task01 --note - </dev/null
    assert_status 1
    diff -r "$dir/before" "$dir/.tickets" || fail 'partial stdin changed the store'

    printf 'line %06d: a large multiline closing note\n' {1..4096} > "$dir/input"
    run_in_dir "$dir" "$TK" close task01 --note - < "$dir/input"
    assert_status 0
    grep -qx 'status: closed' "$dir/.tickets/task01.md" || fail 'large note did not close ticket'
    tail -n 4096 "$dir/.tickets/task01.md" > "$dir/actual"
    cmp -s "$dir/input" "$dir/actual" || fail 'large multiline note was not preserved'
    rm -rf "$dir"
}

test_close_note_failures_are_atomic() {
    local dir
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    cp -R "$dir/.tickets" "$dir/before"
    run_in_dir "$dir" "$TK" close task01 --note
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --note ''
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --note=
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --note - </dev/null
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --note '   '
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --note --bad-flag
    assert_status 1
    run_in_dir "$dir" "$TK" close task01 --unknown
    assert_status 1
    check_cli "$dir" 1 "$TK" close task01 --note first --note=fixture-marker
    assert_contains '[E_ARGS] Duplicate --note'
    assert_not_contains 'fixture-marker'
    check_cli "$dir" 1 "$TK" close task01 --note=fixture-marker --note second
    assert_contains '[E_ARGS] Duplicate --note'
    assert_not_contains 'fixture-marker'
    check_cli "$dir" 1 "$TK" close task01 --note text fixture-marker
    assert_contains 'Unexpected argument'
    assert_not_contains 'fixture-marker'
    check_cli "$dir" 1 "$TK" close task01 --notes=fixture-marker
    assert_contains 'Unknown option: --notes'
    assert_not_contains 'fixture-marker'
    check_cli "$dir" 1 "$TK" update task01 --descripton=fixture-marker
    assert_contains 'Unknown option: --descripton'
    assert_not_contains 'fixture-marker'
    run_in_dir "$dir" "$TK" close task01 --note $'invalid\r\ntext'
    assert_status 1
    assert_contains 'CRLF'
    diff -r "$dir/before" "$dir/.tickets" || fail 'invalid note changed the store'

    # Fail after the change was staged, but before the rename can publish it.
    cat > "$dir/probe" <<'EOF'
mv() {
    grep -qx 'status: closed' "$1" && grep -qx staged "$1" && echo 'refusing publication' >&2
    return 1
}
EOF
    run_in_dir "$dir" env BASH_ENV="$dir/probe" "$TK" close task01 --note staged
    assert_status 1
    assert_contains 'refusing publication'
    diff -r "$dir/before" "$dir/.tickets" || fail 'failed rename changed the store'
    rm -rf "$dir"
}

test_competing_close_notes() {
    local dir p1 p2 s1=0 s2=0 winner loser
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Task
    (cd "$dir" && TZ=UTC0 "$TK" close task --note one >one.log 2>&1) & p1=$!
    (cd "$dir" && TZ=EST5 "$TK" close task --note two >two.log 2>&1) & p2=$!
    wait "$p1" || s1=$?
    wait "$p2" || s2=$?
    case $s1:$s2 in
        0:1) winner=one; loser=two ;;
        1:0) winner=two; loser=one ;;
        *) fail "expected exactly one closer to succeed, got $s1:$s2" ;;
    esac
    grep -q 'already closed; note not added' "$dir/$loser.log" || fail 'unexpected losing close error'
    grep -qx 'status: closed' "$dir/.tickets/task01.md" || fail 'ticket not closed'
    [[ $(grep -Fxc "$winner" "$dir/.tickets/task01.md") == 1 ]] || fail 'winning note not recorded exactly once'
    ! grep -qx "$loser" "$dir/.tickets/task01.md" || fail 'losing note was published'
    rm -rf "$dir"
}

test_status_updates_are_true_noops() {
    local dir id file before after
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Stable status"
    assert_status 0
    id="$LAST_OUTPUT"
    file="$dir/.tickets/$id.md"

    touch -t 202001010000 "$file"
    before=$(file_mtime "$file")
    run_in_dir "$dir" "$TK" status "$id" open
    assert_status 0
    assert_contains "Ticket $id is already open"
    after=$(file_mtime "$file")
    [[ "$after" == "$before" ]] || fail "expected no-op status to preserve mtime"

    run_in_dir "$dir" "$TK" reopen "$id"
    assert_status 0
    assert_contains "Ticket $id is already open"
    after=$(file_mtime "$file")
    [[ "$after" == "$before" ]] || fail "expected no-op reopen to preserve mtime"

    run_in_dir "$dir" "$TK" start "$id"
    assert_status 0
    touch -t 202001010000 "$file"
    before=$(file_mtime "$file")
    run_in_dir "$dir" "$TK" start "$id"
    assert_status 0
    assert_contains "Ticket $id is already in_progress"
    after=$(file_mtime "$file")
    [[ "$after" == "$before" ]] || fail "expected no-op start to preserve mtime"

    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0
    touch -t 202001010000 "$file"
    before=$(file_mtime "$file")
    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0
    assert_contains "Ticket $id is already closed"
    after=$(file_mtime "$file")
    [[ "$after" == "$before" ]] || fail "expected no-op close to preserve mtime"

    rm -rf "$dir"
}

test_dep_and_undep_flow() {
    local dir blocker_id task_id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Blocker"
    assert_status 0
    blocker_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" create "Task"
    assert_status 0
    task_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" dep "$task_id" "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" show "$task_id"
    assert_status 0
    assert_contains "deps: [$blocker_id]"

    run_in_dir "$dir" "$TK" undep "$task_id" "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" show "$task_id"
    assert_status 0
    assert_contains "deps: []"

    run_in_dir "$dir" "$TK" undep "$task_id" "$blocker_id"
    assert_status 0
    assert_contains "Dependency not found"

    rm -rf "$dir"
}

test_undep_repairs_dangling_dependency() {
    local dir
    dir=$(new_workspace)

    write_ticket_file "$dir" task01 open "Task" "[abc111]"
    write_ticket_file "$dir" abc222 open "Unrelated live ticket"

    run_in_dir "$dir" "$TK" undep task01 abc
    assert_status 0
    assert_contains "Removed dependency: task01 -/-> abc111"
    run_in_dir "$dir" "$TK" show task01
    assert_status 0
    assert_contains "deps: []"

    write_ticket_file "$dir" task01 open "Task" "[abc111, abc333]"
    run_in_dir "$dir" "$TK" undep task01 abc
    assert_status 1
    assert_contains "[E_AMBIGUOUS]"
    assert_contains "matches multiple stored dependencies"
    assert_contains 'abc111, abc333'
    assert_not_contains 'abc222'

    write_ticket_file "$dir" abc111 open 'Stored blocker'
    check_cli "$dir" 1 "$TK" undep task01 abc
    assert_contains 'abc111 "Stored blocker", abc333.'
    assert_not_contains 'abc222'
    grep -Fxq 'deps: [abc111, abc333]' "$dir/.tickets/task01.md" || fail 'ambiguous undep changed dependencies'

    rm -rf "$dir"
}

test_partial_id_resolution_and_ambiguity() {
    local dir
    dir=$(new_workspace)

    write_ticket_file "$dir" abc111 open "Alpha one"
    write_ticket_file "$dir" abc222 open "Alpha two"
    write_ticket_file "$dir" def333 open "Delta"

    run_in_dir "$dir" "$TK" show def
    assert_status 0
    assert_contains "# Delta"

    run_in_dir "$dir" "$TK" show abc111
    assert_status 0
    assert_contains "# Alpha one"

    run_in_dir "$dir" "$TK" show abc
    assert_status 1
    assert_contains "Error: ambiguous ID 'abc' matches multiple tickets"
    assert_contains 'abc111 "Alpha one", abc222 "Alpha two"'

    rm -rf "$dir"
}

test_ambiguous_title_labels_are_bounded_data() {
    local dir pad long output literal="\$(touch injected)"
    dir=$(new_workspace)
    printf -v pad '%042d' 0
    printf -v long '%030000d' 0
    write_ticket_file "$dir" abc001 open "$literal"' "quoted" \ %s'
    write_ticket_file "$dir" abc002 open $'A\033[31mB\tC\007D\177E\302\233F\342\200\250G\342\200\256H'
    write_ticket_file "$dir" abc003 open "${pad}界🚀tail"
    write_ticket_file "$dir" abc004 open "🚀café界$long"
    write_ticket_file "$dir" abc005 open "$long"
    write_ticket_file "$dir" abc006 open 'Skipped candidate'
    check_cli "$dir" 1 "$TK" show abc
    assert_contains '[E_AMBIGUOUS]'
    assert_contains 'abc001 "'"$literal"' \"quoted\" \\ %s"'
    assert_contains 'abc002 "A?[31mB?C?D?E?F?G?H"'
    assert_contains "abc003 \"${pad}界...\""
    assert_contains 'abc004 "🚀café界'
    assert_contains 'abc005 "000000000000000000000000000000000000000000000000..." (more matches)'
    assert_not_contains 'abc006'
    assert_not_contains 'Skipped candidate'
    [[ ! -e $dir/injected ]] || fail 'ticket data executed as code'
    [[ $(wc -l < "$dir/stderr") -eq 1 && $(wc -c < "$dir/stderr") -le 480 ]] || fail 'unbounded title labels'
    output=$LAST_OUTPUT
    check_cli "$dir" 1 env LC_ALL=C "$TK" show abc
    assert_equals "$output"
    rm -rf "$dir"
}

test_ambiguous_title_fallback() {
    local dir id file
    dir=$(new_workspace)
    for id in bad001 bad002 bad003; do
        write_ticket_file "$dir" "$id" open Title
        file="$dir/.tickets/$id.md"
        sed '$d' "$file" > "$dir/header"
        cp "$dir/header" "$file"
    done
    printf 'Description\n# Private heading\n' >> "$dir/.tickets/bad001.md"
    printf '## Notes\n# Private note\n' >> "$dir/.tickets/bad002.md"
    printf '\n# Private description\n' >> "$dir/.tickets/bad003.md"
    write_ticket_file "$dir" bad004 invalid 'Invalid metadata'
    write_ticket_file "$dir" bad005 open 'Unreadable'
    chmod 000 "$dir/.tickets/bad005.md"
    check_cli "$dir" 1 "$TK" show bad
    assert_contains '[E_AMBIGUOUS]'
    assert_contains 'bad001, bad002, bad003, bad004, bad005.'
    assert_nonempty_lines 1
    chmod 600 "$dir/.tickets/bad005.md"

    write_ticket_file "$dir" mix001 open 'Readable'
    write_ticket_file "$dir" mix002 open $'Invalid UTF-8 \xff'
    write_ticket_file "$dir" mix003 open $'Invalid\rline'
    # Missing closing delimiter followed by a horizontal rule in the notes.
    write_ticket_file "$dir" mix006 open Title
    head -n 6 "$dir/.tickets/mix006.md" > "$dir/header"
    printf '## Notes\n---\n# Private note\n' >> "$dir/header"
    mv "$dir/header" "$dir/.tickets/mix006.md"
    write_ticket_file "$dir/other" mix004 open 'External'
    ln -s "$dir/other/.tickets/mix004.md" "$dir/.tickets/mix004.md"
    mkfifo "$dir/.tickets/mix005.md"
    check_cli "$dir" 1 "$TK" show mix
    assert_contains 'mix001 "Readable", mix002, mix003, mix006.'
    assert_not_contains 'External'
    assert_not_contains 'mix004'
    assert_not_contains 'mix005'
    rm -rf "$dir"
}

test_ticket_lookup_stays_inside_store() {
    local dir id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Safe ticket"
    assert_status 0
    id="$LAST_OUTPUT"
    printf '%s\n' "outside" > "$dir/victim.md"
    cp "$dir/victim.md" "$dir/victim.before"

    local invalid
    for invalid in '../victim' '*' '?' '[' 'abc/def' ''; do
        run_in_dir "$dir" "$TK" delete "$invalid"
        assert_status 1
        assert_contains "invalid ticket ID"
    done
    [[ -f "$dir/victim.md" ]] || fail "ticket lookup escaped the store"
    cmp -s "$dir/victim.md" "$dir/victim.before" || fail "outside file changed"
    [[ -f "$dir/.tickets/$id.md" ]] || fail "invalid lookup deleted a real ticket"

    ln -s ../victim.md "$dir/.tickets/link01.md"
    run_in_dir "$dir" "$TK" list
    assert_status 0
    assert_not_contains "link01"
    run_in_dir "$dir" "$TK" show link01
    assert_status 1
    assert_contains "is a symbolic link"
    run_in_dir "$dir" "$TK" add-note link01 "unsafe"
    assert_status 1
    assert_contains "invalid ticket 'link01': expected a regular file"
    cmp -s "$dir/victim.md" "$dir/victim.before" || fail "symlink target changed"

    rm -rf "$dir"
}

test_delete_refuses_referenced_tickets() {
    local dir blocker_id task_id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Blocker"
    assert_status 0
    blocker_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" create "Task"
    assert_status 0
    task_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" dep "$task_id" "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" delete "$blocker_id"
    assert_status 1
    assert_contains "[E_REFERENCED] Error: cannot delete $blocker_id"
    assert_contains 'tk help undep'
    assert_contains "dependency of $task_id"

    rm -rf "$dir"
}

test_prune_keeps_reachable_closed_tickets() {
    local dir blocker_id active_id orphan_id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Retained blocker"
    assert_status 0
    blocker_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" create "Active task"
    assert_status 0
    active_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" dep "$active_id" "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" close "$blocker_id"
    assert_status 0

    run_in_dir "$dir" "$TK" create "Orphan closed"
    assert_status 0
    orphan_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" close "$orphan_id"
    assert_status 0

    run_in_dir "$dir" "$TK" prune --verbose
    assert_status 0
    assert_contains "Retained $blocker_id"
    assert_contains "Pruned $orphan_id"

    [[ -f "$dir/.tickets/$blocker_id.md" ]] || fail "expected reachable closed ticket to be retained"
    [[ ! -f "$dir/.tickets/$orphan_id.md" ]] || fail "expected orphan closed ticket to be pruned"

    rm -rf "$dir"
}

test_update_rewrites_fields_and_preserves_notes() {
    local dir file notes
    dir=$(new_workspace)
    write_ticket_file "$dir" task01 open Before
    write_ticket_file "$dir" root01 open First
    write_ticket_file "$dir" root02 open Second
    file="$dir/.tickets/task01.md"
    notes="$dir/notes"
    printf '\nOld description\n---\npriority: 4\n\n' >> "$file"
    printf '## Notes\n\n**timestamp**\n\n# Keep me\n---\npriority: 3\n\n  literal \\n  \n\n' > "$notes"
    cat "$notes" >> "$file"
    chmod 640 "$file"

    run_in_dir "$dir" "$TK" update task -t 'After \\ edits' -d 'Revised inline' -p 0 --parent root01
    assert_status 0
    assert_contains 'Updated task01'
    [[ $(file_mode "$file") == 640 ]] || fail 'update changed ticket permissions'
    write_ticket_file "$dir/expected" task01 open 'After \\ edits' '[]' 0 root01
    printf '\nRevised inline\n\n' >> "$dir/expected/.tickets/task01.md"
    cat "$notes" >> "$dir/expected/.tickets/task01.md"
    cmp -s "$file" "$dir/expected/.tickets/task01.md" || fail 'update did not replace only the requested fields'

    run_in_dir "$dir" "$TK" update task01 --description - --parent root02 <<< $'Line one\n# Another heading\n---\nparent: root01'
    assert_status 0
    write_ticket_file "$dir/expected" task01 open 'After \\ edits' '[]' 0 root02
    printf '\nLine one\n# Another heading\n---\nparent: root01\n\n' >> "$dir/expected/.tickets/task01.md"
    cat "$notes" >> "$dir/expected/.tickets/task01.md"
    cmp -s "$file" "$dir/expected/.tickets/task01.md" || fail 'stdin description or reparenting corrupted ticket'

    run_in_dir "$dir" "$TK" update task01 --clear-parent
    assert_status 0
    write_ticket_file "$dir/expected" task01 open 'After \\ edits' '[]' 0
    printf '\nLine one\n# Another heading\n---\nparent: root01\n\n' >> "$dir/expected/.tickets/task01.md"
    cat "$notes" >> "$dir/expected/.tickets/task01.md"
    cmp -s "$file" "$dir/expected/.tickets/task01.md" || fail 'metadata-only update changed Markdown'

    run_in_dir "$dir" "$TK" update task01 -d ''
    assert_status 0
    write_ticket_file "$dir/expected" task01 open 'After \\ edits' '[]' 0
    printf '\n' >> "$dir/expected/.tickets/task01.md"
    cat "$notes" >> "$dir/expected/.tickets/task01.md"
    cmp -s "$file" "$dir/expected/.tickets/task01.md" || fail 'clearing description damaged ticket'
    rm -rf "$dir"
}

test_update_rejects_invalid_edits_atomically() {
    local dir file
    dir=$(new_workspace)
    write_ticket_file "$dir" root01 open Root
    write_ticket_file "$dir" kid001 closed Child '[]' 2 root01
    write_ticket_file "$dir" leaf01 open Leaf '[]' 2 kid001
    file="$dir/.tickets/root01.md"
    cp "$file" "$dir/before"
    run_in_dir "$dir" "$TK" update root01
    assert_status 1
    assert_contains 'Usage: tk update'
    run_in_dir "$dir" "$TK" update root01 -t '   '
    assert_status 1
    run_in_dir "$dir" "$TK" update root01 --title=
    assert_status 1
    assert_contains 'nonblank'
    run_in_dir "$dir" "$TK" update root01 -d $'Text\n## Notes\nAmbiguous boundary'
    assert_status 1
    assert_contains 'reserved for notes'
    run_in_dir "$dir" "$TK" update root01 -d
    assert_status 1
    assert_contains '-d requires a value'
    run_in_dir "$dir" "$TK" update root01 --unknown
    assert_status 1
    assert_contains 'Unknown option: --unknown'
    run_in_dir "$dir" "$TK" update root01 -p 5
    assert_status 1
    assert_contains "invalid priority '5'"
    run_in_dir "$dir" "$TK" update root -t New --parent root01
    assert_status 1
    assert_contains 'itself'
    run_in_dir "$dir" "$TK" update root -t New --parent leaf
    assert_status 1
    assert_contains 'cycle'
    run_in_dir "$dir" "$TK" update root -p 1 --parent absent
    assert_status 1
    assert_contains "ticket 'absent' not found"
    run_in_dir "$dir" "$TK" update root -p 1 -d $'bad\r\nline'
    assert_status 1
    assert_contains 'CRLF'
    mkdir "$dir/.tickets/.lock"
    run_in_dir "$dir" "$TK" update root -t New
    assert_status 1
    assert_contains 'invalid ticket-store lock'
    cmp -s "$file" "$dir/before" || fail 'rejected update partially changed ticket'
    rm -rf "$dir"
}

test_prune_retains_descendants_and_their_references() {
    local dir status
    dir=$(new_workspace)
    for status in open in_progress; do
        write_ticket_file "$dir" old001 closed Ancestor
        write_ticket_file "$dir" root01 "$status" Root '[]' 2 old001
        write_ticket_file "$dir" kid001 closed Child '[]' 2 root01
        write_ticket_file "$dir" leaf01 closed Leaf '[dep001]' 2 kid001
        write_ticket_file "$dir" dep001 closed Dependency
        write_ticket_file "$dir" oth001 closed 'Child of retained dependency' '[]' 2 dep001
        run_in_dir "$dir" "$TK" prune --verbose
        assert_status 0
        assert_contains 'Retained 4 closed ticket(s)'
        assert_contains 'Pruned oth001'
        run_in_dir "$dir" "$TK" close root01
        assert_status 0
        run_in_dir "$dir" "$TK" prune
        assert_status 0
        assert_contains 'Pruned 5 ticket(s)'
        run_in_dir "$dir" "$TK" ls
        assert_status 0
        assert_equals ''
    done
    rm -rf "$dir"
}

test_project_queue_filters() {
    local dir cmd
    dir=$(new_workspace)
    write_ticket_file "$dir" root01 in_progress Project
    write_ticket_file "$dir" kid001 closed Child '[]' 2 root01
    write_ticket_file "$dir" leaf01 open Leaf '[ext001]' 1 kid001
    write_ticket_file "$dir" leaf02 open Blocked '[oth001]' 0 root01
    write_ticket_file "$dir" done01 closed Done '[]' 2 root01
    write_ticket_file "$dir" oth001 open Other
    write_ticket_file "$dir" ext001 closed External

    run_in_dir "$dir" "$TK" tree kid001
    assert_status 0
    assert_nonempty_lines 5
    assert_contains 'done01'
    assert_contains 'root01'
    run_in_dir "$dir" "$TK" tree --status=open leaf01 --status in_progress
    assert_status 0
    assert_nonempty_lines 4
    assert_contains 'root01'
    assert_contains '├── kid001'
    assert_contains '│   └── leaf01'
    assert_contains '└── leaf02'
    run_in_dir "$dir" "$TK" tree oth001 --status closed
    assert_status 0
    assert_equals ''
    run_in_dir "$dir" "$TK" tree absent --status open
    assert_status 1
    assert_contains "ticket 'absent' not found"
    run_in_dir "$dir" "$TK" tree --status nonsense
    assert_status 1
    assert_contains 'invalid status'

    run_in_dir "$dir" "$TK" ls --status open --parent root
    assert_status 0
    assert_nonempty_lines 2
    assert_contains 'leaf01'
    assert_contains 'leaf02'
    run_in_dir "$dir" "$TK" ls --parent kid
    assert_status 0
    assert_nonempty_lines 1
    assert_contains 'leaf01'
    run_in_dir "$dir" "$TK" ready --parent root
    assert_status 0
    assert_nonempty_lines 1
    assert_contains 'leaf01'
    run_in_dir "$dir" "$TK" ready
    assert_status 0
    assert_nonempty_lines 3
    assert_contains 'root01'
    assert_contains 'oth001'
    for cmd in ls ready; do
        run_in_dir "$dir" "$TK" "$cmd" --parent absent
        assert_status 1
        assert_contains "ticket 'absent' not found"
        run_in_dir "$dir" "$TK" "$cmd" --parent leaf
        assert_status 1
        assert_contains "ambiguous ID 'leaf'"
    done
    rm -rf "$dir"
}

test_prune_output_modes() {
    local dir id i
    dir=$(new_workspace)
    mkdir "$dir/.tickets"
    check_cli "$dir" 0 "$TK" prune
    assert_equals 'Pruned 0 ticket(s). Retained 0 closed ticket(s).'
    check_cli "$dir" 0 "$TK" prune --json
    assert_equals '{"pruned":0,"retained":0}'
    write_ticket_file "$dir" root01 open Root
    check_cli "$dir" 0 "$TK" prune --verbose
    assert_equals 'No closed tickets to prune'
    check_cli "$dir" 0 "$TK" prune
    assert_equals 'Pruned 0 ticket(s). Retained 0 closed ticket(s).'

    for ((i=1; i<=100; i++)); do
        printf -v id 'kid%03d' "$i"
        write_ticket_file "$dir" "$id" closed Child '[]' 2 root01
    done
    cp -R "$dir/.tickets" "$dir/kept"
    write_ticket_file "$dir" old001 closed Orphan
    check_cli "$dir" 0 "$TK" prune
    assert_equals 'Pruned 1 ticket(s). Retained 100 closed ticket(s).'
    [[ $(wc -l < "$dir/stdout") -eq 1 ]] || fail 'expected one summary line'
    diff -r "$dir/kept" "$dir/.tickets" || fail 'default prune retention mismatch'
    check_cli "$dir" 0 "$TK" prune
    assert_equals 'Pruned 0 ticket(s). Retained 100 closed ticket(s).'

    write_ticket_file "$dir" old001 closed Orphan
    check_cli "$dir" 0 "$TK" prune --json
    assert_equals '{"pruned":1,"retained":100}'
    [[ $(wc -l < "$dir/stdout") -eq 1 ]] || fail 'expected one JSON line'
    diff -r "$dir/kept" "$dir/.tickets" || fail 'JSON prune retention mismatch'
    write_ticket_file "$dir" old001 closed Orphan
    check_cli "$dir" 0 "$TK" prune --verbose
    assert_nonempty_lines 103
    assert_contains 'Retained kid100 (still reachable from non-closed tickets)'
    assert_contains 'Pruned old001'
    assert_contains 'Pruned 1 ticket(s)'
    assert_contains 'Retained 100 closed ticket(s) still reachable from non-closed tickets'
    diff -r "$dir/kept" "$dir/.tickets" || fail 'verbose prune retention mismatch'
    check_cli "$dir" 0 "$TK" close root01
    check_cli "$dir" 0 "$TK" prune --json
    assert_equals '{"pruned":101,"retained":0}'
    rmdir "$dir/.tickets" || fail 'all-closed JSON prune left files behind'
    rm -rf "$dir"
}

test_reject_write_flags_before_mutation() {
    local dir args
    local -a words
    dir=$(new_workspace)
    write_ticket_file "$dir" old001 closed Orphan
    write_ticket_file "$dir" root01 open Root
    # Invalid syntax must not even acquire the lock (which could reap a dead owner).
    echo '99999999:stale process' > "$dir/.tickets/.lock"
    cp -R "$dir/.tickets" "$dir/before"
    for args in 'prune --verbose --json' 'prune --json --verbose' 'prune --json --json' \
                'prune --verbose --verbose' 'prune --json extra' 'prune --verbose --bad' \
                'prune --json=true' 'prune old001' 'init --tracked --tracked' \
                'create --start --start' 'create -p 1 --priority 2' 'create -d foo --description=bar' \
                'create --parent root01 --parent old001' 'update root01 --parent old001 --clear-parent' \
                'update root01 --clear-parent --parent old001' 'update root01 -t a --title=b'; do
        read -r -a words <<< "$args"
        check_cli "$dir" 1 "$TK" "${words[@]}"
        assert_contains '[E_ARGS]'
        assert_contains "Usage: tk ${words[0]}"
        assert_contains "tk help ${words[0]}"
    done
    check_cli "$dir" 0 "$TK" prune --verbose --help
    assert_contains 'entire selected store'
    diff -r "$dir/before" "$dir/.tickets" || fail 'invalid options or help changed the store'
    rm "$dir/.tickets/.lock"
    write_ticket_file "$dir" bad001 open Invalid '[absent]'
    check_cli "$dir" 1 "$TK" prune --json
    assert_contains 'missing dependency'
    assert_not_contains '[E_BUSY]'
    [[ -f $dir/.tickets/old001.md ]] || fail 'JSON prune mutated an invalid store'
    rm -rf "$dir"
}

test_prune_all_closed_returns_success() {
    local dir id
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "Prune me"
    assert_status 0
    id="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" close "$id"
    assert_status 0
    run_in_dir "$dir" "$TK" prune
    assert_status 0
    assert_contains "Pruned 1 ticket(s)"
    [[ ! -f "$dir/.tickets/$id.md" ]] || fail "expected closed ticket to be pruned"

    rm -rf "$dir"
}

test_prune_stops_on_late_parser_failure() {
    local dir fake_bin real_awk mode
    dir=$(new_workspace)
    fake_bin="$dir/fake-bin"
    real_awk=$(command -v awk)
    mkdir -p "$fake_bin"

    write_ticket_file "$dir" act001 open "Active" "[cls001]"
    write_ticket_file "$dir" cls001 closed "Closed dependency"
    write_ticket_file "$dir" old001 closed "Would be pruned"
    cp -R "$dir/.tickets" "$dir/before"

    # Fail after emitting real metadata, or truncate a successful response.
    cat > "$fake_bin/awk" <<'EOF'
#!/usr/bin/env bash
case $FAULT in
    late) "$REAL_AWK" "$@"; echo 'late awk failure' >&2; exit 23 ;;
    interrupted) "$REAL_AWK" "$@" | head -n 1; kill -TERM "$$" ;;
    partial) "$REAL_AWK" "$@" | head -n 1 ;;
    manifest) head -n 2 | "$REAL_AWK" "$@" ;;
    cut_row) "$REAL_AWK" "$@" | sed '1s/:.*//' ;;
    extra) "$REAL_AWK" "$@"; echo 'extra' ;;
    temp) [[ ${!#} == */.tk.tmp.* ]] && exit 0; exec "$REAL_AWK" "$@" ;;
esac
EOF
    chmod +x "$fake_bin/awk"

    for mode in late interrupted partial manifest cut_row extra; do
        run_in_dir "$dir" env PATH="$fake_bin:$PATH" REAL_AWK="$real_awk" FAULT="$mode" "$TK" prune
        assert_status 1
        if [[ $mode == late ]]; then assert_contains 'late awk failure'; fi
        if [[ $mode == manifest ]]; then assert_contains 'incomplete ticket validation'; fi
        [[ -f "$dir/.tickets/cls001.md" ]] || fail "prune deleted a reachable ticket after parser failure"
        diff -r "$dir/before" "$dir/.tickets" || fail 'prune changed the store after parser failure'
        run_in_dir "$dir" env PATH="$fake_bin:$PATH" REAL_AWK="$real_awk" FAULT="$mode" "$TK" close act001
        assert_status 1
        diff -r "$dir/before" "$dir/.tickets" || fail 'close changed the store after parser failure'
    done
    run_in_dir "$dir" env PATH="$fake_bin:$PATH" REAL_AWK="$real_awk" FAULT=temp "$TK" add-note act001 no
    assert_status 1
    diff -r "$dir/before" "$dir/.tickets" || fail 'published an unvalidated temporary ticket'
    rm -rf "$dir"
}

test_validation_reads_every_file_to_eof() {
    local dir file
    dir=$(new_workspace)
    write_ticket_file "$dir" cls001 closed Closed
    file="$dir/.tickets/zzz999.md"
    : > "$file"
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "invalid ticket 'zzz999'"
    write_ticket_file "$dir" zzz999 open Active
    printf 'body\r\n' >> "$file"
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains 'CRLF'
    write_ticket_file "$dir" zzz999 open Active
    chmod 000 "$file"
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    chmod 600 "$file"
    [[ -f $dir/.tickets/cls001.md ]] || fail 'prune skipped a late invalid or unreadable ticket'
    rm -rf "$dir"
}

test_invalid_ticket_validation_blocks_mutations() {
    local dir file
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "CR input" $'--description=bad\rtext'
    assert_status 1
    assert_contains "CRLF line endings are not supported"
    shopt -s nullglob
    local created_files=("$dir"/.tickets/*.md)
    shopt -u nullglob
    [[ ${#created_files[@]} -eq 0 ]] || fail "invalid create input published a ticket"

    mkdir -p "$dir/.tickets"
    file="$dir/.tickets/abc123.md"

    cat > "$file" <<'EOF'
---
id: abc123
status: open
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
# Missing closing delimiter
EOF
    cp "$file" "$dir/before.md"
    run_in_dir "$dir" "$TK" status abc123 closed
    assert_status 1
    assert_contains "missing closing frontmatter delimiter"
    cmp -s "$file" "$dir/before.md" || fail "malformed ticket changed"

    cat > "$file" <<'EOF'
---
id: abc123
status: open
status: closed
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
---
# Duplicate status
EOF
    cp "$file" "$dir/before.md"
    run_in_dir "$dir" "$TK" add-note abc123 "Must fail"
    assert_status 1
    assert_contains "duplicate status field"
    cmp -s "$file" "$dir/before.md" || fail "duplicate-field ticket changed"

    cat > "$file" <<'EOF'
---
id: abc123
status: strange
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
---
# Invalid status
EOF
    run_in_dir "$dir" "$TK" delete abc123
    assert_status 1
    assert_contains "invalid status strange"
    [[ -f "$file" ]] || fail "invalid ticket was deleted"

    cat > "$file" <<'EOF'
---
id: abc123
status: open
deps: [bad]
created: 2026-03-20T00:00:00Z
priority: 2
---
# Invalid dependency
EOF
    run_in_dir "$dir" "$TK" status abc123 closed
    assert_status 1
    assert_contains "dependency ids must be 6 lowercase letters or digits"

    cat > "$file" <<'EOF'
---
id: abc123
status: open
deps: [abc 123]
created: 2026-03-20T00:00:00Z
priority: 2
---
# Embedded dependency space
EOF
    run_in_dir "$dir" "$TK" status abc123 closed
    assert_status 1
    assert_contains "dependency ids must be 6 lowercase letters or digits"

    printf '%s\r\n' '---' 'id: abc123' 'status: open' 'deps: []' 'created: 2026-03-20T00:00:00Z' 'priority: 2' '---' '# CRLF' > "$file"
    cp "$file" "$dir/before.md"
    run_in_dir "$dir" "$TK" status abc123 closed
    assert_status 1
    assert_contains "CRLF line endings are not supported"
    cmp -s "$file" "$dir/before.md" || fail "CRLF ticket changed"

    write_ticket_file "$dir" def456 open "Mismatched ID"
    mv "$dir/.tickets/def456.md" "$file"
    run_in_dir "$dir" "$TK" status abc123 closed
    assert_status 1
    assert_contains "filename does not match frontmatter id def456"

    write_ticket_file "$dir" abc123 open "Valid again"
    cp "$file" "$dir/before.md"
    run_in_dir "$dir" "$TK" add-note abc123 $'bad\rnote'
    assert_status 1
    assert_contains "CRLF line endings are not supported"
    cmp -s "$file" "$dir/before.md" || fail "invalid note input changed the ticket"

    [[ ! -e "$dir/.tickets/.lock" ]] || fail "validation failure left the store locked"
    rm -rf "$dir"
}

test_destructive_commands_fail_closed_on_invalid_store() {
    local dir
    dir=$(new_workspace)

    write_ticket_file "$dir" keep01 closed "Keep me"
    cat > "$dir/.tickets/bad001.md" <<'EOF'
---
id: bad001
status: open
deps: []
created: 2026-03-20T00:00:00Z
---
# Missing priority
EOF

    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "missing priority field"
    [[ -f "$dir/.tickets/keep01.md" ]] || fail "prune deleted before validating the store"

    run_in_dir "$dir" "$TK" delete keep01
    assert_status 1
    assert_contains "missing priority field"
    [[ -f "$dir/.tickets/keep01.md" ]] || fail "delete ignored invalid store state"

    rm "$dir/.tickets/bad001.md"

    cat > "$dir/.tickets/.bad.md" <<'EOF'
not a ticket
EOF
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "invalid ticket '.bad'"
    [[ -f "$dir/.tickets/keep01.md" ]] || fail "prune ignored a hidden Markdown entry"
    rm "$dir/.tickets/.bad.md"

    printf '%s\n' 'external' > "$dir/external.md"
    ln -s ../external.md "$dir/.tickets/link02.md"
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "expected a regular file"
    [[ -f "$dir/.tickets/keep01.md" ]] || fail "prune ignored a symlinked Markdown entry"
    rm "$dir/.tickets/link02.md"

    cat > "$dir/.tickets/"$'odd001\n'".md" <<'EOF'
---
id: odd001
status: open
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
---
# Newline filename
EOF
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "filename must be 6 lowercase letters or digits"
    rm "$dir/.tickets/"$'odd001\n'".md"

    cat > "$dir/.tickets/abc\\06123.md" <<'EOF'
---
id: abc123
status: open
deps: []
created: 2026-03-20T00:00:00Z
priority: 2
---
# Escaped filename
EOF
    run_in_dir "$dir" "$TK" prune
    assert_status 1
    assert_contains "filename must be 6 lowercase letters or digits"
    rm "$dir/.tickets/abc\\06123.md"

    write_ticket_file "$dir" refs01 open "References keep" "[keep01]"
    chmod 300 "$dir/.tickets"
    run_in_dir "$dir" "$TK" delete keep01
    assert_status 1
    assert_contains "cannot enumerate ticket store"
    chmod 700 "$dir/.tickets"
    [[ -f "$dir/.tickets/keep01.md" && -f "$dir/.tickets/refs01.md" ]] || fail "delete ran without enumerating the store"
    rm "$dir/.tickets/refs01.md"

    write_ticket_file "$dir" child1 open "Missing parent" "[]" 2 ghost1
    run_in_dir "$dir" "$TK" add-note child1 "Must fail"
    assert_status 1
    assert_contains "references missing parent 'ghost1'"

    rm "$dir/.tickets/child1.md"
    write_ticket_file "$dir" task01 open "Missing dependency" "[ghost1]"
    run_in_dir "$dir" "$TK" status task01 closed
    assert_status 1
    assert_contains "references missing dependency 'ghost1'"

    rm -rf "$dir"
}

test_dependency_cycles_are_rejected_and_repairable() {
    local dir a b c
    dir=$(new_workspace)

    run_in_dir "$dir" "$TK" create "A"
    assert_status 0
    a="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "B"
    assert_status 0
    b="$LAST_OUTPUT"
    run_in_dir "$dir" "$TK" create "C"
    assert_status 0
    c="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" dep "$a" "$b"
    assert_status 0
    check_cli "$dir" 1 "$TK" dep "$b" "$a"
    assert_contains "[E_CYCLE] Error: dependency would create a cycle"
    assert_contains "tk dep tree $a"
    run_in_dir "$dir" "$TK" show "$b"
    assert_status 0
    assert_contains "deps: []"

    run_in_dir "$dir" "$TK" dep "$b" "$c"
    assert_status 0
    run_in_dir "$dir" "$TK" dep "$c" "$a"
    assert_status 1
    assert_contains "dependency would create a cycle"
    run_in_dir "$dir" "$TK" show "$c"
    assert_status 0
    assert_contains "deps: []"

    rm -rf "$dir"
    dir=$(new_workspace)
    write_ticket_file "$dir" cyc001 open "Cycle one" "[cyc002]"
    write_ticket_file "$dir" cyc002 open "Cycle two" "[cyc001]"

    run_in_dir "$dir" "$TK" status cyc001 closed
    assert_status 1
    assert_contains "dependency cycle involving"
    run_in_dir "$dir" "$TK" undep cyc001 cyc002
    assert_status 0
    assert_contains "Removed dependency"
    run_in_dir "$dir" "$TK" status cyc001 closed
    assert_status 0

    rm -rf "$dir"
}

test_done_reports_completion_via_exit_status() {
    local dir open_id progress_id
    dir=$(new_workspace)
    mkdir -p "$dir/.tickets"

    run_in_dir "$dir" "$TK" 'done'
    assert_status 0
    assert_contains "All tickets are closed"

    run_in_dir "$dir" "$TK" create "Still open"
    assert_status 0
    open_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" create "In progress"
    assert_status 0
    progress_id="$LAST_OUTPUT"

    run_in_dir "$dir" "$TK" start "$progress_id"
    assert_status 0

    run_in_dir "$dir" "$TK" 'done'
    assert_status 1
    assert_contains "Unfinished tickets remain:"
    assert_contains "$open_id"
    assert_contains "[open] - Still open"
    assert_contains "$progress_id"
    assert_contains "[in_progress] - In progress"

    run_in_dir "$dir" "$TK" close "$open_id"
    assert_status 0

    run_in_dir "$dir" "$TK" close "$progress_id"
    assert_status 0

    run_in_dir "$dir" "$TK" 'done'
    assert_status 0
    assert_contains "All tickets are closed"

    rm -rf "$dir"
}

run_test() {
    local name="$1"
    echo "==> $name"
    "$name"
    PASS_COUNT=$((PASS_COUNT + 1))
}

main() {
    run_test test_frontmatter_parser_ignores_body_hr
    run_test test_titles_with_pipe_render_in_ready_and_blocked
    run_test test_closed_works_in_paths_with_spaces
    run_test test_create_reports_missing_option_values
    run_test test_create_validates_priority_range
    run_test test_create_retries_on_id_collision
    run_test test_create_does_not_follow_dangling_symlink
    run_test test_parser_errors_are_not_suppressed
    run_test test_subcommand_help_does_not_need_ticket_store
    run_test test_init_creates_store_and_gitignore
    run_test test_read_commands_allow_missing_store
    run_test test_recovery_diagnostics_and_clean_streams
    run_test test_create_reads_description_from_stdin
    run_test test_list_and_closed_option_parsing
    run_test test_closed_filters_before_applying_limit
    run_test test_commands_reject_unexpected_arguments
    run_test test_unreadable_lock_is_not_contention
    run_test test_writer_lock_waits_and_recovers
    run_test test_lock_publication_is_atomic
    run_test test_legacy_lock_compatibility
    run_test test_lock_publication_failure
    run_test test_writer_lock_across_timezones
    run_test test_large_store_bounded_arguments
    run_test test_status_padding_is_consistent
    run_test test_concurrent_writers_are_serialized
    run_test test_concurrent_workflows_on_large_store
    run_test test_pinned_chains_and_global_prune
    run_test test_literal_graph_ids
    run_test test_atomic_updates_preserve_permissions
    run_test test_create_show_and_status_flow
    run_test test_draft_creation_and_transitions
    run_test test_draft_queue_filters_and_dependencies
    run_test test_draft_remains_unfinished_after_prune
    run_test test_create_started
    run_test test_close_with_note
    run_test test_close_note_stdin_integrity
    run_test test_close_note_failures_are_atomic
    run_test test_competing_close_notes
    run_test test_status_updates_are_true_noops
    run_test test_dep_and_undep_flow
    run_test test_undep_repairs_dangling_dependency
    run_test test_partial_id_resolution_and_ambiguity
    run_test test_ambiguous_title_labels_are_bounded_data
    run_test test_ambiguous_title_fallback
    run_test test_ticket_lookup_stays_inside_store
    run_test test_delete_refuses_referenced_tickets
    run_test test_update_rewrites_fields_and_preserves_notes
    run_test test_update_rejects_invalid_edits_atomically
    run_test test_project_queue_filters
    run_test test_prune_retains_descendants_and_their_references
    run_test test_prune_keeps_reachable_closed_tickets
    run_test test_prune_all_closed_returns_success
    run_test test_prune_output_modes
    run_test test_reject_write_flags_before_mutation
    run_test test_prune_stops_on_late_parser_failure
    run_test test_validation_reads_every_file_to_eof
    run_test test_invalid_ticket_validation_blocks_mutations
    run_test test_destructive_commands_fail_closed_on_invalid_store
    run_test test_dependency_cycles_are_rejected_and_repairable
    run_test test_done_reports_completion_via_exit_status
    echo
    echo "Passed: $PASS_COUNT"
}

main "$@"
