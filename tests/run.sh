#!/usr/bin/env bash
# tussh test suite. Everything runs against an isolated tmux server reached
# only through an explicit socket, with TMUX unset. Never uses kill-server
# except through that socket wrapper.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

# Short temp dir: tmux socket paths fail past ~100 chars.
WORKDIR="$(mktemp -d /tmp/tussh.XXXXXX)"
CLIENT_PIDS=()
cleanup() {
    t kill-server >/dev/null 2>&1 || true
    [[ ${#CLIENT_PIDS[@]} -eq 0 ]] || kill "${CLIENT_PIDS[@]}" 2>/dev/null || true
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
# The server lives at the default socket path under TMUX_TMPDIR so code under
# test that calls plain `tmux` (with TMUX unset) reaches this server and no other.
mkdir -m 700 "$WORKDIR/tmux-$(id -u)"
SOCK="$WORKDIR/tmux-$(id -u)/default"
export HOME="$WORKDIR/home"
mkdir -p "$HOME"

t() { env -u TMUX tmux -S "$SOCK" "$@"; }
export TMUX_TMPDIR="$WORKDIR"
export TUSSH_TMUX_CMD="tmux -S $SOCK"

BINDIR="$WORKDIR/bin"
mkdir -p "$BINDIR"
# Stub agent: its argv[0] is "claude", so pane_current_command reports that.
cat >"$BINDIR/claude" <<'EOF'
#!/usr/bin/env bash
exec -a claude sleep 600
EOF
chmod +x "$BINDIR/claude"
export PATH="$BINDIR:$PATH"

# Stubs for everything privileged or networked: they only log their argv.
STUBLOG="$WORKDIR/stub.log"
export STUBLOG
for cmd in apt-get systemctl loginctl moshi-hook launchctl; do
    # shellcheck disable=SC2016 # $* and $STUBLOG expand in the stub, not here
    printf '#!/usr/bin/env bash\necho "%s $*" >>"$STUBLOG"\n' "$cmd" >"$BINDIR/$cmd"
done
cat >"$BINDIR/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$STUBLOG"
exec "$@"
EOF
cat >"$BINDIR/ufw" <<'EOF'
#!/usr/bin/env bash
echo "ufw $*" >>"$STUBLOG"
[[ "${1:-}" == status ]] && echo "Status: active"
exit 0
EOF
cat >"$BINDIR/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$STUBLOG"
echo 'echo "installer ran" >>"$STUBLOG"'
EOF
chmod +x "$BINDIR"/*

check() { # $1 name
    if "$@"; then
        echo "ok    $1"
        PASS=$((PASS + 1))
    else
        echo "FAIL  $1"
        FAIL=$((FAIL + 1))
    fi
}

# --- fixtures ----------------------------------------------------------------

BASE="$WORKDIR/proj"
mkdir -p "$BASE/alpha" "$BASE/beta" "$BASE/archived" "$BASE/.hidden"

write_config() {
    mkdir -p "$HOME/.config/tussh"
    cat >"$HOME/.config/tussh/config" <<EOF
WORKSPACES=("dev:$BASE")
AGENT_LABEL="claude"
AGENT_PROCESS="claude"
AGENT_CMD='claude --continue --name {name} || claude --name {name}'
TRANSPORT="ssh"
MOSHI="no"
BADGES="no"
BOOT="no"
BOOT_AFTER=""
SHELL_ALIASES="no"
SKIP_DIRS="archived archive"
EOF
}

run_tussh() { env -u TMUX "$ROOT/bin/tussh" "$@"; }

# A real attached client. script needs a live stdin and a usable TERM, or the
# client exits at once when run without a terminal (CI, docker exec).
attach_client() { # $1 session
    { sleep 600 | TERM=xterm-256color script -qfc "env -u TMUX tmux -S $SOCK attach -t $1" /dev/null; } >/dev/null 2>&1 &
    CLIENT_PIDS+=("$!")
    local tries=0
    until t list-clients -t "$1" 2>/dev/null | grep -q .; do
        sleep 0.2; tries=$((tries + 1)); [[ $tries -lt 25 ]] || return 1
    done
}

# --- workspace ---------------------------------------------------------------

test_cold_ensure() {
    write_config
    run_tussh ensure dev
    local names titles cmds
    names="$(t list-windows -t dev -F '#{window_name}' | sort | tr '\n' ' ')"
    [[ "$names" == "alpha beta " ]] || return 1
    titles="$(t list-panes -s -t dev -F '#{pane_title}' | sort | tr '\n' ' ')"
    [[ "$titles" == "alpha claude beta claude " ]] || return 1
    sleep 0.3
    cmds="$(t list-panes -s -t dev -F '#{pane_current_command}' | sort -u)"
    [[ "$cmds" == "claude" ]]
}

test_repair_killed_window() {
    t kill-window -t dev:beta
    run_tussh ensure dev
    t list-windows -t dev -F '#{window_name}' | grep -qx beta
}

test_repair_dead_agent() {
    local pane
    pane="$(t list-panes -t dev:alpha -F '#{pane_id}' | sed -n 1p)"
    t send-keys -t "$pane" C-c
    sleep 0.3
    run_tussh ensure dev
    sleep 0.3
    [[ "$(t display-message -p -t "$pane" '#{pane_current_command}')" == claude ]]
}

test_no_duplicate_when_running() {
    local before after
    before="$(t list-panes -t dev:alpha -F '#{pane_pid} #{pane_current_command}')"
    run_tussh ensure dev
    after="$(t list-panes -t dev:alpha -F '#{pane_pid} #{pane_current_command}')"
    [[ "$before" == "$after" ]]
}

test_skip_dirs() {
    t list-windows -t dev -F '#{window_name}' | grep -qx archived && return 1
    t list-windows -t dev -F '#{window_name}' | grep -qx .hidden && return 1
    return 0
}

test_user_window_kept() {
    t new-window -d -t dev -n job-build
    run_tussh ensure dev
    t list-windows -t dev -F '#{window_name}' | grep -qx job-build
}

test_reset_refuses_inside() {
    attach_client dev || return 1
    # Simulate a shell inside dev's pane: TMUX and TMUX_PANE as tmux sets them.
    local pane sid result
    pane="$(t list-panes -t dev -F '#{pane_id}' | sed -n 1p)"
    sid="$(t display-message -p -t "$pane" '#{session_id}')"
    result="$(TMUX="$SOCK,$(t display-message -p '#{pid}'),${sid#\$}" TMUX_PANE="$pane" \
        "$ROOT/bin/tussh" reset dev 2>&1)" && return 1
    t detach-client -s dev
    t has-session -t dev || return 1
    [[ "$result" == *"detach first"* ]] || { echo "$result" >&2; return 1; }
}

test_reset_rebuilds() {
    run_tussh reset dev >/dev/null 2>&1 || return 1
    ! t list-windows -t dev -F '#{window_name}' | grep -qx job-build || return 1
    t list-windows -t dev -F '#{window_name}' | grep -qx alpha
}

# --- agent state -------------------------------------------------------------

state_of() { t show-options -w -t dev:alpha -v @tussh_state 2>/dev/null || true; }

feed_event() { # json on stdin
    local pane
    pane="$(t list-panes -t dev:alpha -F '#{pane_id}' | sed -n 1p)"
    TMUX_PANE="$pane" TMUX="$SOCK,1,0" "$ROOT/share/agent-state.sh"
}

test_agent_states() {
    printf '%s' '{"hook_event_name":"UserPromptSubmit"}' | feed_event
    [[ "$(state_of)" == working ]] || return 1
    printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"Bash"}' | feed_event
    [[ "$(state_of)" == working ]] || return 1
    printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"ExitPlanMode"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"PostToolUse"}' | feed_event
    [[ "$(state_of)" == working ]] || return 1
    printf '%s' '{"hook_event_name":"PostToolUseFailure"}' | feed_event
    [[ "$(state_of)" == working ]] || return 1
    printf '%s' '{"hook_event_name":"PermissionRequest"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"Notification","notification_type":"permission_prompt"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"Notification","notification_type":"elicitation_dialog"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"Notification","message":"Claude needs permission"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"Notification","notification_type":"idle_prompt"}' | feed_event
    [[ "$(state_of)" == blocked ]] || return 1
    printf '%s' '{"hook_event_name":"Stop"}' | feed_event
    [[ "$(state_of)" == "done" ]] || return 1
    printf '%s' '{"hook_event_name":"SessionEnd"}' | feed_event
    [[ -z "$(state_of)" ]] || return 1
    return 0
}

test_agent_state_noop_outside_tmux() {
    local before
    before="$(state_of)"
    printf '%s' '{"hook_event_name":"PermissionRequest"}' | env -u TMUX_PANE "$ROOT/share/agent-state.sh"
    [[ "$(state_of)" == "$before" ]]
}

# --- hooks -------------------------------------------------------------------

SETTINGS="$WORKDIR/settings.json"

test_hooks_merge_idempotent() {
    cat >"$SETTINGS" <<'EOF'
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/other/hook"}]}]}}
EOF
    TUSSH_CLAUDE_SETTINGS="$SETTINGS" bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        TUSSH_SHARE="'"$ROOT"'/share"
        tussh_merge_hooks "'"$SETTINGS"'" "$TUSSH_SHARE/agent-state.sh"
        tussh_merge_hooks "'"$SETTINGS"'" "$TUSSH_SHARE/agent-state.sh"
    '
    local count
    count="$(jq '[.hooks.Stop[].hooks[] | select(.command | endswith("agent-state.sh"))] | length' "$SETTINGS")"
    [[ "$count" == 1 ]] || return 1
    jq -e '.hooks.Stop[].hooks[] | select(.command == "/other/hook")' "$SETTINGS" >/dev/null
}

test_hooks_uninstall_removes_only_ours() {
    TUSSH_CLAUDE_SETTINGS="$SETTINGS" bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        tussh_remove_hooks "'"$SETTINGS"'" "'"$ROOT"'/share/agent-state.sh"
    '
    local ours other
    ours="$(jq '[.hooks[][]?.hooks[]? | select(.command | endswith("agent-state.sh"))] | length' "$SETTINGS")"
    other="$(jq '[.hooks.Stop[].hooks[] | select(.command == "/other/hook")] | length' "$SETTINGS")"
    [[ "$ours" == 0 && "$other" == 1 ]]
}

# --- tmux.conf ---------------------------------------------------------------

test_tmux_conf_line() {
    local conf="$WORKDIR/tmux.conf"
    printf '%s\n' "set -g mouse on" "run '~/.tmux/plugins/tpm/tpm'" >"$conf"
    TUSSH_TMUX_CONF="$conf" bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        TUSSH_SHARE="'"$ROOT"'/share" TUSSH_TMUX_CONF="'"$conf"'"
        tussh_install_tmux_conf "'"$conf"'"
        tussh_install_tmux_conf "'"$conf"'"
    '
    local count line
    count="$(grep -c 'tussh: managed line' "$conf")"
    [[ "$count" == 1 ]] || return 1
    line="$(grep -n 'tussh: managed line' "$conf" | cut -d: -f1)"
    [[ "$line" == 2 ]]
}

# --- rc aliases --------------------------------------------------------------

test_rc_alias_block() {
    local rc="$WORKDIR/bashrc"
    printf '%s\n' "export A=1" >"$rc"
    bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        WORKSPACES=("dev:'"$BASE"'" "lab:'"$BASE"'")
        tussh_rewrite_rc_block "'"$rc"'"
        WORKSPACES=("dev:'"$BASE"'")
        tussh_rewrite_rc_block "'"$rc"'"
    '
    grep -qx 'export A=1' "$rc" || return 1
    local blocks
    blocks="$(grep -c '>>> tussh >>>' "$rc")"
    [[ "$blocks" == 1 ]] || return 1
    grep -q "alias dev='tussh attach dev'" "$rc" || return 1
    ! grep -q 'alias lab=' "$rc"
}

# --- popup -------------------------------------------------------------------

test_popup() {
    t source-file "$ROOT/share/tussh.tmux" || return 1
    attach_client dev || return 1
    local tries client popup_client
    client="$(t list-clients -t dev -F '#{client_name}' | sed -n 1p)"
    t send-keys -K -c "$client" C-b t
    tries=0
    until t list-clients -t '=dev-shell' 2>/dev/null | grep -q .; do
        sleep 0.2; tries=$((tries + 1)); [[ $tries -lt 25 ]] || return 1
    done
    [[ "$(t show-options -t dev-shell -v status)" == off ]] || return 1
    # Same key inside the popup hides it; the shell session survives.
    popup_client="$(t list-clients -t '=dev-shell' -F '#{client_name}' | sed -n 1p)"
    t send-keys -K -c "$popup_client" C-b t
    tries=0
    while t list-clients -t '=dev-shell' 2>/dev/null | grep -q .; do
        sleep 0.2; tries=$((tries + 1)); [[ $tries -lt 25 ]] || return 1
    done
    t has-session -t '=dev-shell'
}

test_prefix_a_jumps_to_blocked() {
    local client
    client="$(t list-clients -t dev -F '#{client_name}' | sed -n 1p)"
    [[ -n "$client" ]] || return 1
    t select-window -t dev:alpha
    t set-option -w -t dev:beta @tussh_state "done"
    t set-option -w -t dev:alpha @tussh_state working
    t send-keys -K -c "$client" C-b a
    sleep 0.5
    [[ "$(t display-message -p -c "$client" '#{window_name}')" == beta ]] || return 1
    # Visiting a done window clears its badge.
    [[ -z "$(t show-options -w -t dev:beta -v @tussh_state 2>/dev/null)" ]]
}

test_stop_clears_when_viewed() {
    local client pane
    client="$(t list-clients -t dev -F '#{client_name}' | sed -n 1p)"
    [[ -n "$client" ]] || return 1
    t select-window -t dev:alpha
    pane="$(t list-panes -t dev:alpha -F '#{pane_id}' | sed -n 1p)"
    t set-option -w -t dev:alpha @tussh_state working
    printf '%s' '{"hook_event_name":"Stop"}' | TMUX_PANE="$pane" TMUX="$SOCK,1,0" "$ROOT/share/agent-state.sh"
    local st
    st="$(t show-options -w -t dev:alpha -v @tussh_state 2>/dev/null)"
    t detach-client -a 2>/dev/null; t detach-client -s dev 2>/dev/null
    [[ -z "$st" ]]
}

test_attach_refuses_nested() {
    local out
    out="$(TMUX="$SOCK,1,0" "$ROOT/bin/tussh" attach dev 2>&1)" && return 1
    [[ "$out" == *switch-client* ]]
}

# --- systemd unit ------------------------------------------------------------

test_systemd_unit() {
    local out="$WORKDIR/tussh.service"
    BOOT_AFTER="my-proxy.service" TUSSH_BIN="/opt/tussh/bin/tussh" bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        TUSSH_SHARE="'"$ROOT"'/share" TUSSH_BIN="/opt/tussh/bin/tussh" BOOT_AFTER="my-proxy.service"
        tussh_render_systemd_unit "'"$out"'"
    '
    grep -qx 'After=my-proxy.service' "$out" || return 1
    grep -qx 'Wants=my-proxy.service' "$out" || return 1
    grep -qx 'ExecStart=/opt/tussh/bin/tussh ensure --all' "$out" || return 1
    grep -qx 'KillMode=process' "$out" || return 1
    grep -qx 'Type=oneshot' "$out"
}

# --- launchd plist -----------------------------------------------------------

test_launchd_plist() {
    local out="$WORKDIR/dev.tussh.plist"
    bash -c '
        source "'"$ROOT"'/lib/setup.sh"
        TUSSH_SHARE="'"$ROOT"'/share" TUSSH_BIN="/opt/tussh/bin/tussh"
        tussh_render_launchd_plist "'"$out"'"
    '
    grep -q '<string>/opt/tussh/bin/tussh</string>' "$out" || return 1
    grep -q '<key>RunAtLoad</key>' "$out"
}

# --- setup / uninstall end to end (stubbed installers) -----------------------

test_setup_end_to_end() {
    : >"$STUBLOG"
    cat >"$HOME/.config/tussh/config" <<EOF
WORKSPACES=("dev:$BASE")
AGENT_CMD='claude --continue --name {name} || claude --name {name}'
TRANSPORT="mosh"
MOSHI="yes"
BADGES="yes"
BOOT="yes"
BOOT_AFTER="my-proxy.service"
SHELL_ALIASES="yes"
EOF
    echo '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/other/hook"}]}]}}' >"$HOME/settings.json"
    printf '%s\n' "run '~/.tmux/plugins/tpm/tpm'" >"$HOME/.tmux.conf"
    touch "$HOME/.bashrc"
    local _
    for _ in 1 2; do
        TUSSH_YES=1 TUSSH_CLAUDE_SETTINGS="$HOME/settings.json" SHELL=/bin/bash \
            run_tussh setup --non-interactive >"$WORKDIR/setup.log" 2>&1
    done
    setup_failed() { echo "$1" >&2; cat "$WORKDIR/setup.log" "$STUBLOG" >&2; return 1; }
    grep -q "sudo apt-get install -y mosh" "$STUBLOG" || { setup_failed "failed: grep -q sudo apt-get install -y mosh \$STUBLOG"; return 1; }
    grep -q "ufw allow 60000:61000/udp" "$STUBLOG" || { setup_failed "failed: grep -q ufw allow 60000:61000/udp \$STUBLOG"; return 1; }
    grep -q "loginctl enable-linger" "$STUBLOG" || { setup_failed "failed: grep -q loginctl enable-linger \$STUBLOG"; return 1; }
    grep -q "curl -fsSL https://getmoshi.app/install.sh" "$STUBLOG" || { setup_failed "failed: grep -q curl -fsSL https://getmoshi.app/install.sh \$STUBLOG"; return 1; }
    grep -q "installer ran" "$STUBLOG" || { setup_failed "failed: grep -q installer ran \$STUBLOG"; return 1; }
    grep -q "moshi-hook install" "$STUBLOG" || { setup_failed "failed: grep -q moshi-hook install \$STUBLOG"; return 1; }
    grep -q "systemctl --user enable --now tussh.service" "$STUBLOG" || { setup_failed "failed: grep -q systemctl --user enable --now tussh.service \$STUBLO"; return 1; }
    [[ "$(readlink "$HOME/.local/bin/tussh")" == "$ROOT/bin/tussh" ]] || { setup_failed "failed: [[ \$(readlink \$HOME/.local/bin/tussh) == \$ROOT/bin/tussh "; return 1; }
    grep -qx "After=my-proxy.service" "$HOME/.config/systemd/user/tussh.service" || { setup_failed "failed: grep -qx After=my-proxy.service \$HOME/.config/systemd/user/"; return 1; }
    [[ "$(grep -c 'tussh: managed line' "$HOME/.tmux.conf")" == 1 ]] || { setup_failed "failed: [[ \$(grep -c 'tussh: managed line' \$HOME/.tmux.conf) == 1 "; return 1; }
    [[ "$(sed -n 1p "$HOME/.tmux.conf")" == *"tussh: managed line"* ]] || { setup_failed "failed: [[ \$(sed -n 1p \$HOME/.tmux.conf) == *tussh: managed line* "; return 1; }
    [[ "$(grep -c '>>> tussh >>>' "$HOME/.bashrc")" == 1 ]] || { setup_failed "failed: [[ \$(grep -c '>>> tussh >>>' \$HOME/.bashrc) == 1 ]]"; return 1; }
    [[ "$(jq '[.hooks[][].hooks[] | select(.command | endswith("agent-state.sh"))] | length' "$HOME/settings.json")" == 8 ]] || { setup_failed "failed: [[ \$(jq '[.hooks[][].hooks[] | select(.command | endswith(a"; return 1; }
    # The rewritten config keeps the workspaces and values.
    # shellcheck disable=SC1091
    ( source "$HOME/.config/tussh/config"; [[ "${WORKSPACES[0]}" == "dev:$BASE" && "$BOOT_AFTER" == my-proxy.service ]] )
}

# Declining every prompt (non-interactive without TUSSH_YES) must still finish
# setup: a "no" used to abort it under set -e before the boot step.
test_setup_declined_prompts_completes() {
    : >"$STUBLOG"
    cat >"$HOME/.config/tussh/config" <<EOF
WORKSPACES=("dev:$BASE")
TRANSPORT="mosh"
MOSHI="yes"
BOOT="yes"
EOF
    rm -f "$HOME/.config/systemd/user/tussh.service"
    TUSSH_CLAUDE_SETTINGS="$HOME/settings.json" SHELL=/bin/bash \
        run_tussh setup --non-interactive >"$WORKDIR/setup.log" 2>&1 || { cat "$WORKDIR/setup.log" >&2; return 1; }
    grep -q "setup complete" "$WORKDIR/setup.log" || { cat "$WORKDIR/setup.log" >&2; return 1; }
    [[ -f "$HOME/.config/systemd/user/tussh.service" ]] || { echo "no unit" >&2; return 1; }
    if grep -qE "^sudo|curl" "$STUBLOG"; then echo "ran something it should have asked about:" >&2; cat "$STUBLOG" >&2; return 1; fi
}

test_uninstall() {
    TUSSH_CLAUDE_SETTINGS="$HOME/settings.json" run_tussh uninstall >/dev/null 2>&1 || return 1
    [[ ! -e "$HOME/.local/bin/tussh" ]] || return 1
    [[ ! -e "$HOME/.config/systemd/user/tussh.service" ]] || return 1
    ! grep -q 'tussh' "$HOME/.tmux.conf" || return 1
    ! grep -q 'tussh' "$HOME/.bashrc" || return 1
    [[ "$(jq '[.hooks[][].hooks[] | select(.command | endswith("agent-state.sh"))] | length' "$HOME/settings.json")" == 0 ]] || return 1
    jq -e '.hooks.Stop[].hooks[] | select(.command == "/other/hook")' "$HOME/settings.json" >/dev/null || return 1
    [[ -f "$HOME/.config/tussh/config" ]] || return 1
    TUSSH_CLAUDE_SETTINGS="$HOME/settings.json" run_tussh uninstall --purge >/dev/null 2>&1 || return 1
    [[ ! -f "$HOME/.config/tussh/config" ]]
}

test_runs_via_symlink() {
    mkdir -p "$WORKDIR/linkbin"
    ln -sf "$ROOT/bin/tussh" "$WORKDIR/linkbin/tussh"
    env -u TMUX "$WORKDIR/linkbin/tussh" version | grep -q '^tussh '
}

echo "--- tests ---"
check test_runs_via_symlink
check test_cold_ensure
check test_repair_killed_window
check test_repair_dead_agent
check test_no_duplicate_when_running
check test_skip_dirs
check test_user_window_kept
check test_reset_refuses_inside
check test_reset_rebuilds
check test_agent_states
check test_agent_state_noop_outside_tmux
check test_hooks_merge_idempotent
check test_hooks_uninstall_removes_only_ours
check test_tmux_conf_line
check test_rc_alias_block
check test_attach_refuses_nested
check test_popup
check test_prefix_a_jumps_to_blocked
check test_stop_clears_when_viewed
check test_systemd_unit
check test_launchd_plist
check test_setup_end_to_end
check test_setup_declined_prompts_completes
check test_uninstall

echo "---"
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
