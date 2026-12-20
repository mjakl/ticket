#!/usr/bin/env bash
# Optional end-to-end contention test. No elapsed-time assertions or retries
# to mask failed writes. Each agent records only what the CLI acknowledged.
set -euo pipefail

TK=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tk
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TICKETS_DIR="$work/store"
mkdir "$TICKETS_DIR"
agents=6
rounds=12

fail() { echo "FAIL: $*" >&2; exit 1; }

# Seed a dependency chain. Everyone appends to t00000 and competes to close
# t00001 through t00012, in addition to starting and closing their own work.
for ((i=0; i<112; i++)); do
    printf -v id 't%05d' "$i"
    deps='[]'
    if (( i )); then deps="[$prev]"; fi
    printf '%s\n' '---' "id: $id" 'status: open' "deps: $deps" 'created: now' 'priority: 2' '---' "# $id" > "$TICKETS_DIR/$id.md"
    prev=$id
done

worker() {
    local agent=$1 round tag id race error
    if (( agent % 2 )); then export TZ=EST5; else export TZ=UTC0; fi
    for ((round=1; round<=rounds; round++)); do
        tag="$agent-$round"
        id=$("$TK" create --start "Task $tag")
        [[ $id =~ ^[a-z0-9]{6}$ ]] || fail "bad ID: $id"
        grep -qx 'status: in_progress' "$TICKETS_DIR/$id.md" || fail "not started: $id"
        "$TK" add-note t00000 "Shared $tag" >/dev/null
        "$TK" close "$id" --note "Finished $tag" >/dev/null
        if error=$("$TK" close "$id" --note "Finished $tag" 2>&1); then
            fail "retry succeeded: $id"
        fi
        [[ $error == *'already closed; note not added'* ]] || fail "retry $id: $error"
        printf 'created %s %s\n' "$id" "$tag"

        printf -v race 't%05d' "$round"
        if error=$("$TK" close "$race" --note "Winner $tag" 2>&1); then
            printf 'winner %s %s\n' "$race" "$tag"
        elif [[ $error != *'already closed; note not added'* ]]; then
            fail "close $race: $error"
        fi
    done
}

pids=()
for ((i=1; i<=agents; i++)); do
    worker "$i" > "$work/$i.log" &
    pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
(( ! failed )) || fail 'one or more workers failed'

# Reconcile successful responses against disk after all writers have exited.
declare -A seen=()
created=0 winners=0
for log in "$work"/*.log; do
    while read -r kind id tag; do
        [[ -z ${seen[$id]:-} ]] || fail "duplicate ID or multiple successful closers: $id"
        seen[$id]=1
        file="$TICKETS_DIR/$id.md"
        grep -qx 'status: closed' "$file" || fail "not closed: $id"
        [[ $(grep -c '^\*\*' "$file") == 1 ]] || fail "expected exactly one note: $id"
        if [[ $kind == winner ]]; then
            grep -Fxq "Winner $tag" "$file" || fail "wrong winner for $id"
            ((winners+=1))
        else
            grep -Fxq "# Task $tag" "$file" || fail "wrong ticket for $tag"
            grep -Fxq "Finished $tag" "$file" || fail "wrong note for $id"
            [[ $(grep -Fxc "Shared $tag" "$TICKETS_DIR/t00000.md") == 1 ]] || fail "lost or duplicate shared note: $tag"
            ((created+=1))
        fi
    done < "$log"
done
(( created == agents * rounds && winners == rounds )) || fail 'missing successful creates or closes'
[[ $(grep -c '^Shared ' "$TICKETS_DIR/t00000.md") == "$created" ]] || fail 'unexpected shared notes'
shopt -s dotglob
entries=("$TICKETS_DIR"/*)
(( ${#entries[@]} == 112 + created )) || fail 'unexpected store entries (leaked lock or temporary file)'
printf 'Passed: %d calls, %d unique creates, %d note-closes, %d shared notes, %d rejected retries, %d rejected competing closes\n' \
    "$((created * 5))" "$created" "$((created + winners))" "$created" "$created" "$((created - winners))"
