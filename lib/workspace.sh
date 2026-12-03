# shellcheck shell=bash
# Workspace ensure/attach/reset/list. Sourced by bin/tussh.
# Every tmux call goes through tussh_tmux so tests can point it at an
# isolated server (TUSSH_TMUX_CMD) without touching the user's.

tussh_tmux() {
    if [[ -n "${TUSSH_TMUX_CMD:-}" ]]; then
        # shellcheck disable=SC2086
        ${TUSSH_TMUX_CMD} "$@"
    else
        command tmux "$@"
    fi
}

# Immediate subdirectories of BASE, hidden dirs and SKIP_DIRS excluded, sorted.
tussh_project_dirs() {
    local base="$1" dir name skip
    [[ -d "$base" ]] || return 0
    while IFS= read -r dir; do
        name="$(basename "$dir")"
        [[ "$name" == .* ]] && continue
        for skip in ${SKIP_DIRS:-}; do
            [[ "$name" == "$skip" ]] && continue 2
        done
        printf '%s\n' "$dir"
    done < <(find "$base" -mindepth 1 -maxdepth 1 -type d | sort)
}

tussh_window_exists() {
    tussh_tmux list-windows -t "$1" -F '#{window_name}' 2>/dev/null | grep -qx "$2"
}

# Substitute {name} and {dir} in AGENT_CMD, each shell-quoted.
tussh_render_agent_cmd() {
    local template="$1" name="$2" dir="$3" out="" rest token
    rest="$template"
    while [[ "$rest" == *'{'*'}'* ]]; do
        token="${rest#*\{}"
        token="${token%%\}*}"
        out+="${rest%%\{*}"
        case "$token" in
            name) out+="$(printf '%q' "$name")" ;;
            dir)  out+="$(printf '%q' "$dir")" ;;
            *)    out+="{$token}" ;;
        esac
        rest="${rest#*\}*}"
        [[ "$rest" == "$template" ]] && break
    done
    printf '%s' "$out$rest"
}

# Send AGENT_CMD unless the agent is already the pane's current command.
tussh_start_agent() {
    local target="$1" dir="$2" name="$3" cmd rendered

    [[ -n "${AGENT_CMD:-}" ]] || return 0
    cmd="$(tussh_tmux display-message -p -t "$target" '#{pane_current_command}' 2>/dev/null || true)"
    if [[ -n "${AGENT_PROCESS:-}" && "$cmd" == "$AGENT_PROCESS" ]]; then
        return 0
    fi
    rendered="$(tussh_render_agent_cmd "$AGENT_CMD" "$name" "$dir")"
    tussh_tmux send-keys -t "$target" "cd $(printf '%q' "$dir") && $rendered" C-m
}

tussh_setup_project_window() {
    local session="$1" dir="$2" name left

    name="$(basename "$dir")"
    if ! tussh_window_exists "$session" "$name"; then
        if ! tussh_tmux has-session -t "$session" 2>/dev/null; then
            tussh_tmux new-session -d -s "$session" -n "$name" -c "$dir"
        else
            tussh_tmux new-window -t "$session" -n "$name" -c "$dir"
        fi
    fi

    # Pane base-index may be remapped; resolve by id, never by index.
    left="$(tussh_tmux list-panes -t "$session:$name" -F '#{pane_id}' | sed -n 1p)"

    # Clients that list panes by title (Moshi) need a stable title; agents retitle.
    # tmux 3.4 has no pane allow-set-title, so stop automatic renaming instead.
    tussh_tmux set-option -p -t "$left" automatic-rename off 2>/dev/null || true
    tussh_tmux set-option -p -t "$left" allow-set-title off 2>/dev/null || true
    tussh_tmux select-pane -t "$left" -T "$name ${AGENT_LABEL:-}"

    tussh_start_agent "$left" "$dir" "$name"
}

# Create or repair one workspace, detached. Never deletes windows.
tussh_ensure_one() {
    local ws="$1" base="$2" dir

    if [[ ! -d "$base" ]]; then
        echo "tussh: directory not found: $base" >&2
        return 1
    fi
    while IFS= read -r dir; do
        [[ -n "$dir" ]] || continue
        tussh_setup_project_window "$ws" "$dir"
    done < <(tussh_project_dirs "$base")

    if ! tussh_tmux has-session -t "$ws" 2>/dev/null; then
        tussh_tmux new-session -d -s "$ws" -c "$base"
    fi
}

tussh_attach() {
    local ws="$1" base="$2"
    if [[ -n "${TMUX:-}" ]]; then
        echo "tussh: already inside tmux; not nesting. Use: tmux switch-client -t $ws" >&2
        return 1
    fi
    tussh_ensure_one "$ws" "$base" || return 1
    tussh_tmux attach-session -t "$ws"
}

# Kill and rebuild. Refuses when run from inside the session it targets.
tussh_reset() {
    local ws="$1" base="$2" current

    if [[ -n "${TMUX:-}" ]]; then
        current="$(tussh_tmux display-message -p '#S' 2>/dev/null || true)"
        if [[ "$current" == "$ws" ]]; then
            echo "tussh: detach first, then run reset from a normal shell." >&2
            echo "tussh: reset kills every window in '$ws', including job windows." >&2
            return 1
        fi
    fi
    echo "tussh: resetting '$ws' — this kills its job windows too." >&2
    tussh_tmux kill-session -t "$ws" 2>/dev/null || true
    tussh_ensure_one "$ws" "$base"
}

tussh_list() {
    local entry ws base count line
    if [[ ${#WORKSPACES[@]} -eq 0 ]]; then
        echo "tussh: no workspaces configured"
        return 0
    fi
    for entry in "${WORKSPACES[@]}"; do
        ws="${entry%%:*}"
        base="${entry#*:}"
        if ! tussh_tmux has-session -t "$ws" 2>/dev/null; then
            echo "$ws  (not running)  $base"
            continue
        fi
        count="$(tussh_tmux list-windows -t "$ws" 2>/dev/null | wc -l | tr -d ' ')"
        echo "$ws  $count windows  $base"
        while IFS= read -r line; do
            [[ -n "$line" ]] && printf '    %s\n' "$line"
        done < <(tussh_tmux list-windows -t "$ws" -F '#{window_name} #{@tussh_state}' 2>/dev/null)
    done
}
