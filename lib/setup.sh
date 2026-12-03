# shellcheck shell=bash
# Setup wizard, installers and uninstall. Sourced by bin/tussh.
# Everything that needs root or the network goes through the real command,
# and only after an explicit yes, so tests can stub those commands on PATH.

TUSSH_BEGIN="# >>> tussh >>>"
TUSSH_END="# <<< tussh <<<"
TUSSH_TMUX_MARK="# tussh: managed line"

# --- small helpers -----------------------------------------------------------

tussh_ask() { # $1 prompt; echoes "yes" or "no". TUSSH_YES=1 answers yes (tests).
    local reply
    if [[ "${TUSSH_YES:-}" == 1 ]]; then echo yes; return 0; fi
    if [[ "${TUSSH_NONINTERACTIVE:-}" == 1 ]]; then echo no; return 0; fi
    read -r -p "$1 [y/N] " reply || true
    [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] && echo yes || echo no
}

tussh_confirm_install() { [[ "$(tussh_ask "$1")" == yes ]]; }

tussh_prompt() { # $1 prompt, $2 default; echoes the answer
    local reply
    if [[ "${TUSSH_NONINTERACTIVE:-}" == 1 ]]; then printf '%s' "$2"; return 0; fi
    read -r -p "$1 [$2]: " reply || true
    printf '%s' "${reply:-$2}"
}

# --- config ------------------------------------------------------------------

tussh_config_path() { echo "${TUSSH_CONFIG:-$HOME/.config/tussh/config}"; }

tussh_write_config() {
    local path
    path="$(tussh_config_path)"
    mkdir -p "$(dirname "$path")"
    local entry ws_literal=""
    for entry in "${WORKSPACES[@]}"; do
        ws_literal+=" $(printf '%q' "$entry")"
    done
    cat >"$path" <<EOF
# tussh configuration. Hand-editable; re-running \`tussh setup\` keeps it.
# name:base-dir, one per workspace
WORKSPACES=(${ws_literal# })
AGENT_LABEL=$(printf '%q' "${AGENT_LABEL:-claude}")
AGENT_PROCESS=$(printf '%q' "${AGENT_PROCESS:-claude}")
AGENT_CMD=$(printf '%q' "${AGENT_CMD:-}")
TRANSPORT=$(printf '%q' "${TRANSPORT:-ssh}")
MOSHI=$(printf '%q' "${MOSHI:-no}")
BADGES=$(printf '%q' "${BADGES:-yes}")
BOOT=$(printf '%q' "${BOOT:-yes}")
BOOT_AFTER=$(printf '%q' "${BOOT_AFTER:-}")
SHELL_ALIASES=$(printf '%q' "${SHELL_ALIASES:-yes}")
SKIP_DIRS=$(printf '%q' "${SKIP_DIRS:-archived archive}")
EOF
}

# --- deps --------------------------------------------------------------------

tussh_missing_deps() {
    local dep
    for dep in tmux jq git; do
        command -v "$dep" >/dev/null 2>&1 || echo "$dep"
    done
}

tussh_need_deps() {
    local missing
    missing="$(tussh_missing_deps)"
    if [[ -n "$missing" ]]; then
        echo "tussh: missing: $(echo "$missing" | tr '\n' ' ')"
        # shellcheck disable=SC2086
        tussh_install_packages $missing || true
        missing="$(tussh_missing_deps)"
        [[ -z "$missing" ]] || return 1
    fi
    local ver major minor
    ver="$(tmux -V | awk '{print $NF}')"
    major="${ver%%.*}"
    minor="${ver#*.}"; minor="${minor%%[!0-9]*}"
    if (( major < 3 || (major == 3 && ${minor:-0} < 2) )); then
        echo "tussh: tmux $(tmux -V) is too old; 3.2 or newer is required (popups)"
        return 1
    fi
}

tussh_install_packages() {
    local mgr pkg args
    mgr="$(tussh_pkg_manager)"
    [[ -n "$mgr" ]] || { echo "tussh: no supported package manager found" >&2; return 1; }
    for pkg in "$@"; do
        args="$(tussh_pkg_install_args "$pkg")" || return 1
        # Homebrew refuses to run as root; every other manager needs it.
        if [[ "$mgr" == brew ]]; then
            # shellcheck disable=SC2086
            if tussh_confirm_install "Install $pkg with: $args?"; then $args; fi
        else
            # shellcheck disable=SC2086
            if tussh_confirm_install "Install $pkg with: sudo $args?"; then sudo $args; fi
        fi
    done
}

# --- tmux.conf ---------------------------------------------------------------

tussh_tmux_conf_path() {
    if [[ -n "${TUSSH_TMUX_CONF:-}" ]]; then
        echo "$TUSSH_TMUX_CONF"
    elif [[ -f "$HOME/.config/tmux/tmux.conf" && ! -f "$HOME/.tmux.conf" ]]; then
        echo "$HOME/.config/tmux/tmux.conf"
    else
        echo "$HOME/.tmux.conf"
    fi
}

# Append the source-file line, placing it above a TPM `run` line when present.
tussh_install_tmux_conf() {
    local conf="$1" line
    line="source-file $(printf '%q' "$TUSSH_SHARE/tussh.tmux") $TUSSH_TMUX_MARK"
    mkdir -p "$(dirname "$conf")"
    touch "$conf"
    if grep -qF "$TUSSH_TMUX_MARK" "$conf"; then
        return 0
    fi
    if grep -nE '^[[:space:]]*run(-shell)?[[:space:]].*[Pp]lugin' "$conf" >/dev/null; then
        local tmp
        tmp="$(mktemp)"
        awk -v line="$line" '
            !done && $0 ~ /^[[:space:]]*run(-shell)?[[:space:]].*[Pp]lugin/ { print line; done=1 }
            { print }
            END { if (!done) print line }
        ' "$conf" >"$tmp"
        mv "$tmp" "$conf"
    else
        printf '\n%s\n' "$line" >>"$conf"
    fi
}

tussh_warn_continuum() {
    local conf="$1"
    grep -qE "@continuum-restore[[:space:]]+'on'" "$conf" || return 0
    echo "tussh: tmux-continuum auto-restore is on; it races the boot service."
    if [[ "$(tussh_ask "Turn @continuum-restore off?")" == yes ]]; then
        sed -i.bak-tussh "s/@continuum-restore 'on'/@continuum-restore 'off'/" "$conf"
    fi
}

# --- badges / hooks ----------------------------------------------------------

# Merge our hook entries into settings.json. Never touches other hooks.
# $1 settings path, $2 command to register.
tussh_merge_hooks() {
    local settings="$1" cmd="$2" tmp backup
    mkdir -p "$(dirname "$settings")"
    [[ -f "$settings" ]] || echo '{}' >"$settings"
    backup="$settings.bak-tussh-$(date +%Y%m%d%H%M%S)"
    cp "$settings" "$backup"
    tmp="$(mktemp)"
    jq --arg cmd "$cmd" '
        .hooks //= {} |
        reduce ["UserPromptSubmit","PreToolUse","PostToolUse","PostToolUseFailure",
                 "PermissionRequest","Notification","Stop","SessionEnd"][] as $ev (.;
            .hooks[$ev] = ((.hooks[$ev] // []) | map(select(.hooks))) |
            if ([.hooks[$ev][]?.hooks[]?.command] | index($cmd)) then .
            else .hooks[$ev] += [{"hooks":[{"type":"command","command":$cmd,"timeout":5}]}] end)
    ' "$settings" >"$tmp" && mv "$tmp" "$settings"
}

# Remove exactly the hook entries whose command is ours.
tussh_remove_hooks() {
    local settings="$1" cmd="$2" tmp
    [[ -f "$settings" ]] || return 0
    tmp="$(mktemp)"
    jq --arg cmd "$cmd" '
        if .hooks then
            .hooks |= with_entries(
                .value |= map(if .hooks then
                    .hooks |= map(select(.command != $cmd))
                else . end) |
                .value |= map(select(.hooks | length > 0)))
        else . end
    ' "$settings" >"$tmp" && mv "$tmp" "$settings"
}

# --- shell rc aliases --------------------------------------------------------

tussh_alias_block() {
    local entry ws
    printf '%s\n' "$TUSSH_BEGIN"
    for entry in "${WORKSPACES[@]}"; do
        ws="${entry%%:*}"
        printf "alias %s='tussh attach %s'\n" "$ws" "$ws"
    done
    printf '%s\n' "$TUSSH_END"
}

tussh_rewrite_rc_block() {
    local rc="$1" tmp
    touch "$rc"
    tmp="$(mktemp)"
    # Drop the old block and any blank lines trailing it, so rewrites don't grow the file.
    awk -v begin="$TUSSH_BEGIN" -v end="$TUSSH_END" '
        $0 == begin { skip=1; next }
        $0 == end   { skip=0; next }
        skip { next }
        /^[[:space:]]*$/ { blank++; next }
        { while (blank > 0) { print ""; blank-- } print }
    ' "$rc" >"$tmp"
    { cat "$tmp"; echo; tussh_alias_block; } >"$rc"
    rm -f "$tmp"
}

# --- boot service ------------------------------------------------------------

# Render the systemd unit. $1 output path.
tussh_render_systemd_unit() {
    local out="$1" after="default.target" wants=""
    if [[ -n "${BOOT_AFTER:-}" ]]; then
        after="$BOOT_AFTER"
        wants="Wants=$BOOT_AFTER"
    fi
    # shellcheck disable=SC2153 # TUSSH_BIN is set by bin/tussh
    sed -e "s|@TUSSH_BIN@|$TUSSH_BIN|g" \
        -e "s|@AFTER@|$after|" \
        -e "s|@WANTS@|$wants|" \
        "$TUSSH_SHARE/systemd/tussh.service.in" >"$out"
}

# Render the launchd plist. $1 output path.
tussh_render_launchd_plist() {
    local out="$1"
    sed -e "s|@TUSSH_BIN@|$TUSSH_BIN|g" \
        "$TUSSH_SHARE/launchd/dev.tussh.plist.in" >"$out"
}

tussh_install_boot() {
    case "$(tussh_os)" in
        linux)
            local unit_dir="$HOME/.config/systemd/user" unit
            mkdir -p "$unit_dir"
            unit="$unit_dir/tussh.service"
            tussh_render_systemd_unit "$unit"
            systemctl --user daemon-reload || true
            systemctl --user enable --now tussh.service || true
            if [[ "$(tussh_ask "Enable lingering so workspaces start at boot, without a login? (uses sudo)")" == yes ]]; then
                sudo loginctl enable-linger "${USER:-$(id -un)}"
            fi ;;
        macos)
            local plist="$HOME/Library/LaunchAgents/dev.tussh.plist"
            mkdir -p "$(dirname "$plist")"
            tussh_render_launchd_plist "$plist"
            echo "tussh: LaunchAgent installed. It runs at login, not at boot."
            launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null || true ;;
    esac
}

# --- transport ---------------------------------------------------------------

tussh_setup_transport() {
    case "${TRANSPORT:-ssh}" in
        ssh)
            case "$(tussh_os)" in
                linux)
                    if pgrep -x sshd >/dev/null 2>&1 || systemctl is-active ssh >/dev/null 2>&1; then
                        echo "tussh: sshd is running."
                    else
                        echo "tussh: sshd does not look active. Enable it with: sudo systemctl enable --now ssh"
                    fi ;;
                macos)
                    echo "tussh: enable Remote Login in System Settings > General > Sharing." ;;
            esac ;;
        mosh)
            command -v mosh-server >/dev/null 2>&1 || tussh_install_packages mosh || true
            echo "tussh: mosh needs UDP 60000-61000 reachable. Those ports are public"
            echo "tussh: on the open internet; a VPN such as Tailscale avoids exposing them."
            # systemctl needs no sudo, unlike `ufw status`.
            if command -v ufw >/dev/null 2>&1 && systemctl is-active ufw >/dev/null 2>&1; then
                if tussh_confirm_install "Allow mosh through ufw (sudo ufw allow 60000:61000/udp)?"; then
                    sudo ufw allow 60000:61000/udp
                fi
            elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active firewalld >/dev/null 2>&1; then
                if tussh_confirm_install "Allow mosh through firewalld?"; then
                    sudo firewall-cmd --permanent --add-port=60000-61000/udp
                    sudo firewall-cmd --reload
                fi
            elif [[ "$(tussh_os)" == macos ]]; then
                echo "tussh: macOS will prompt for mosh-server the first time it runs."
            else
                echo "tussh: no active ufw or firewalld found. If you run another firewall,"
                echo "tussh: open UDP 60000-61000 for mosh yourself."
            fi ;;
    esac
}

# --- moshi -------------------------------------------------------------------

tussh_setup_moshi() {
    [[ "${MOSHI:-no}" == yes ]] || return 0
    echo "tussh: Moshi's installer (https://getmoshi.app/install.sh) installs"
    echo "tussh: moshi-hook to ~/.local/bin, adds a background service, and its"
    echo "tussh: first run asks about usage collection."
    if tussh_confirm_install "Run the Moshi installer now?"; then
        curl -fsSL https://getmoshi.app/install.sh | sh
        # The installer puts moshi-hook in ~/.local/bin, which may not be on PATH yet.
        "$(command -v moshi-hook || echo "$HOME/.local/bin/moshi-hook")" install
    fi
    echo "tussh: then run \`moshi-hook host setup\` and scan the QR code in the app."
    echo "tussh: In the app, pick your workspace from the session picker."
}

# --- wizard ------------------------------------------------------------------

tussh_edit_workspaces() {
    local reply name dir entry kept
    while :; do
        echo "Workspaces:"
        if [[ ${#WORKSPACES[@]} -eq 0 ]]; then echo "  (none)"; fi
        for entry in "${WORKSPACES[@]}"; do echo "  ${entry%%:*} -> ${entry#*:}"; done
        read -r -p "Add 'name:dir', remove '-name', or Enter to continue: " reply || reply=""
        [[ -n "$reply" ]] || break
        if [[ "$reply" == -* ]]; then
            kept=()
            for entry in "${WORKSPACES[@]}"; do
                [[ "${entry%%:*}" == "${reply#-}" ]] || kept+=("$entry")
            done
            WORKSPACES=("${kept[@]}")
            continue
        fi
        name="${reply%%:*}" dir="${reply#*:}"
        dir="${dir/#\~/$HOME}"
        if [[ "$reply" != *:* || ! "$name" =~ ^[A-Za-z0-9_-]+$ ]]; then
            echo "tussh: use name:dir with a name of letters, digits, - or _"
            continue
        fi
        if [[ ! -d "$dir" ]]; then
            if tussh_confirm_install "$dir does not exist. Create it?"; then mkdir -p "$dir"; else continue; fi
        fi
        kept=()
        for entry in "${WORKSPACES[@]}"; do
            [[ "${entry%%:*}" == "$name" ]] || kept+=("$entry")
        done
        WORKSPACES=("${kept[@]}" "$name:$dir")
    done
}

tussh_choose_agent() {
    local choice
    if command -v claude >/dev/null 2>&1; then
        echo "Found Claude Code (claude) on PATH."
    else
        echo "Claude Code (claude) is not on PATH; install it or pick another agent."
    fi
    echo "Agent command run in each project pane ({name} and {dir} are substituted)."
    echo "Enter 'none' for plain shells."
    choice="$(tussh_prompt "AGENT_CMD" "${AGENT_CMD:-none}")"
    if [[ "$choice" == none ]]; then
        AGENT_CMD=""
    else
        AGENT_CMD="$choice"
        AGENT_PROCESS="$(tussh_prompt "Process name while the agent runs" "${AGENT_PROCESS:-claude}")"
        AGENT_LABEL="$(tussh_prompt "Label for pane titles" "${AGENT_LABEL:-claude}")"
    fi
}

tussh_setup() {
    # 1. dependencies
    tussh_need_deps || {
        echo "tussh: install the missing dependencies and re-run setup."
        return 1
    }

    # 2-3. workspaces, agent and options (current values are the defaults)
    if [[ "${TUSSH_NONINTERACTIVE:-}" != 1 ]]; then
        tussh_edit_workspaces
        tussh_choose_agent
        TRANSPORT="$(tussh_prompt "Transport (ssh|mosh)" "${TRANSPORT:-ssh}")"
        MOSHI="$(tussh_prompt "Set up the Moshi phone app (yes|no)" "${MOSHI:-no}")"
        BADGES="$(tussh_prompt "Claude Code status badges (yes|no)" "${BADGES:-yes}")"
        BOOT="$(tussh_prompt "Start workspaces at boot/login (yes|no)" "${BOOT:-yes}")"
        SHELL_ALIASES="$(tussh_prompt "Shell aliases per workspace (yes|no)" "${SHELL_ALIASES:-yes}")"
    fi
    [[ ${#WORKSPACES[@]} -gt 0 ]] || echo "tussh: no workspaces yet; add some to $(tussh_config_path)."
    tussh_write_config

    # 4. tmux.conf
    local conf
    conf="$(tussh_tmux_conf_path)"
    tussh_install_tmux_conf "$conf"
    tussh_warn_continuum "$conf"
    if tussh_tmux list-sessions >/dev/null 2>&1; then
        tussh_tmux source-file "$conf" >/dev/null 2>&1 || true
    fi

    # 5. badges
    if [[ "${BADGES:-yes}" == yes ]]; then
        tussh_merge_hooks "${TUSSH_CLAUDE_SETTINGS:-$HOME/.claude/settings.json}" \
            "$TUSSH_SHARE/agent-state.sh"
    fi

    if [[ "${SHELL_ALIASES:-yes}" == yes ]]; then
        local sh
        sh="$(basename "${SHELL:-bash}")"
        if [[ -f "$HOME/.bashrc" || "$sh" == bash ]]; then tussh_rewrite_rc_block "$HOME/.bashrc"; fi
        if [[ -f "$HOME/.zshrc" || "$sh" == zsh ]]; then tussh_rewrite_rc_block "$HOME/.zshrc"; fi
    fi

    mkdir -p "$HOME/.local/bin"
    ln -sfn "$TUSSH_BIN" "$HOME/.local/bin/tussh"

    # 6-8. transport, boot, moshi
    tussh_setup_transport
    if [[ "${BOOT:-yes}" == yes ]]; then tussh_install_boot; fi
    tussh_setup_moshi

    # 9. summary
    echo "tussh: setup complete. Config: $(tussh_config_path)"
    tussh_doctor || true
}

# --- doctor ------------------------------------------------------------------

tussh_check() { # $1 label; remaining args: test command
    local label="$1"; shift
    if "$@"; then echo "ok    $label"; else echo "MISS  $label"; return 1; fi
}

tussh_has() { command -v "$1" >/dev/null 2>&1; }

tussh_doctor() {
    local ok=0 dep conf settings
    for dep in tmux jq git; do tussh_check "$dep" tussh_has "$dep" || ok=1; done
    tussh_check "config $(tussh_config_path)" test -f "$(tussh_config_path)" || ok=1
    conf="$(tussh_tmux_conf_path)"
    tussh_check "tmux.conf line ($conf)" grep -qF "$TUSSH_TMUX_MARK" "$conf" 2>/dev/null || ok=1
    if [[ "${BADGES:-}" == yes ]]; then
        settings="${TUSSH_CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
        tussh_check "claude hooks" grep -qF "$TUSSH_SHARE/agent-state.sh" "$settings" 2>/dev/null || ok=1
    fi
    if [[ "${BOOT:-}" == yes ]]; then
        case "$(tussh_os)" in
            linux) tussh_check "systemd unit" test -f "$HOME/.config/systemd/user/tussh.service" || ok=1 ;;
            macos) tussh_check "launchd agent" test -f "$HOME/Library/LaunchAgents/dev.tussh.plist" || ok=1 ;;
        esac
    fi
    if [[ "${TRANSPORT:-}" == mosh ]]; then tussh_check "mosh-server" tussh_has mosh-server || ok=1; fi
    if [[ "${MOSHI:-}" == yes ]]; then tussh_check "moshi-hook" tussh_has moshi-hook || ok=1; fi
    return "$ok"
}

# --- uninstall ---------------------------------------------------------------

tussh_uninstall() {
    local purge="${1:-}"
    local settings="${TUSSH_CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
    tussh_remove_hooks "$settings" "$TUSSH_SHARE/agent-state.sh"

    local conf
    conf="$(tussh_tmux_conf_path)"
    if [[ -f "$conf" ]]; then
        # grep exits 1 when every line is ours; the filtered (empty) file is still right.
        { grep -vF "$TUSSH_TMUX_MARK" "$conf" || true; } >"$conf.tmp" && mv "$conf.tmp" "$conf"
    fi

    local rc
    for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
        [[ -f "$rc" ]] || continue
        awk -v begin="$TUSSH_BEGIN" -v end="$TUSSH_END" '
            $0 == begin { skip=1; next } $0 == end { skip=0; next } !skip { print }
        ' "$rc" >"$rc.tmp" && mv "$rc.tmp" "$rc"
    done

    case "$(tussh_os)" in
        linux)
            systemctl --user disable --now tussh.service >/dev/null 2>&1 || true
            rm -f "$HOME/.config/systemd/user/tussh.service"
            systemctl --user daemon-reload >/dev/null 2>&1 || true ;;
        macos)
            local plist="$HOME/Library/LaunchAgents/dev.tussh.plist"
            launchctl bootout "gui/$(id -u)" "$plist" >/dev/null 2>&1 || true
            rm -f "$plist" ;;
    esac

    rm -f "$HOME/.local/bin/tussh"
    if [[ "$purge" == --purge ]]; then
        rm -f "$(tussh_config_path)"
    fi
    echo "tussh: removed. Config kept unless you passed --purge."
}
