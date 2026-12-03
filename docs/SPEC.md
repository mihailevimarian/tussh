# tussh: spec

Persistent tmux workspaces for running coding agents (Claude Code by default) on a
host you reach from anywhere, including a phone, over SSH or mosh.

Generalized from a working personal setup. Public, MIT-licensed, generic: no
references to any particular person, company, server, hostname or IP.

## What a user gets

- **Workspaces**: a workspace is a named tmux session backed by a base directory.
  Each immediate subdirectory (a project) becomes one tmux window running the
  agent in a single pane, pane title pinned to `<project> <agent-label>`.
- **Repair on attach**: attaching recreates missing project windows and restarts a
  dead agent, never touching windows it didn't create.
- **Popup shell**: `prefix t` toggles one persistent shell per workspace as a
  popup (helper session `<workspace>-shell`, status bar off, created on first use
  in the directory you opened it from). Same key inside the popup hides it.
- **Agent status badges** (Claude Code): red `!` blocked (permission prompt /
  question), yellow `●` working, green `✓` done since last viewed (cleared on
  visit). `prefix a` jumps to the next window that needs you, blocked first.
- **Boot service**: workspaces are built detached at boot (Linux: systemd user
  unit + linger) or at login (macOS: launchd LaunchAgent), so remote clients'
  session pickers always find them.
- **Remote access**: SSH always; optionally mosh (installs mosh-server, opens the
  UDP range on ufw/firewalld when present, otherwise prints what to do).
- **Optional Moshi** (iOS/Android client): runs Moshi's installer and
  `moshi-hook install` on request; prints the pairing steps.

## Layout

```
tussh/
  bin/tussh                 # single bash entrypoint (bash >= 4 on Linux; on macOS
                            # re-exec under Homebrew bash if /bin/bash is 3.2)
  lib/workspace.sh          # ensure/attach/reset/list logic
  lib/setup.sh              # interactive wizard + installers
  lib/platform.sh           # OS/package-manager/service detection
  share/tussh.tmux          # badges, prefix-a, prefix-t bindings (sourced from tmux.conf)
  share/agent-state.sh      # Claude Code hook -> tmux window option @tussh_state
  share/shell-popup.sh      # popup open/attach helper
  share/systemd/tussh.service.in
  share/launchd/dev.tussh.plist.in
  config.example
  tests/run.sh              # isolated-tmux-socket tests, no network, no real agent
  README.md  LICENSE (MIT)  docs/SPEC.md
```

Install: `git clone … ~/.local/share/tussh && ~/.local/share/tussh/bin/tussh setup`.
Setup symlinks `~/.local/bin/tussh`. (Also document a curl one-liner that does the
clone + setup; it must not need sudo except for package install / firewall / linger,
each asked for explicitly.)

## Config: `~/.config/tussh/config`

Bash-sourceable, written by `tussh setup`, safe to hand-edit, re-running setup
shows current values as defaults.

```bash
# name:base-dir, one per workspace
WORKSPACES=("work:$HOME/Work" "personal:$HOME/Personal")
AGENT_LABEL="claude"                 # used in pane titles
AGENT_PROCESS="claude"               # process name meaning "agent already running"
AGENT_CMD='claude --continue --name {name} || claude --name {name}'  # {name} {dir}
TRANSPORT="mosh"                     # ssh | mosh
MOSHI="no"                           # yes | no
BADGES="yes"                         # Claude Code hooks for status badges
BOOT="yes"                           # boot/login service
BOOT_AFTER=""                        # extra systemd units to start after, e.g. "my-proxy.service"
SHELL_ALIASES="yes"                  # define `<workspace>` shortcuts in the shell rc
SKIP_DIRS="archived archive"         # project dirs to ignore (hidden dirs always ignored)
```

`AGENT_CMD` with `{name}`/`{dir}` substituted (shell-quoted) is sent to the pane.
An empty `AGENT_CMD` means plain shells (no agent).

## CLI

```
tussh setup [--non-interactive]     wizard; writes config; installs pieces; idempotent
tussh attach <ws>                   ensure + attach (refuse when nested inside tmux: use switch-client instead)
tussh ensure [<ws>|--all]           create/repair detached
tussh reset <ws>                    kill + rebuild (refuse from inside that session; warn it kills job windows)
tussh list                          workspaces, project counts, agent state per window
tussh doctor                        check deps, config, hooks, tmux.conf line, service, mosh/firewall, moshi
tussh uninstall                     remove what setup added (hooks entries, tmux.conf line, service, rc block, symlink); keep config unless --purge
tussh version | help
```

Shell shortcuts (when `SHELL_ALIASES=yes`): setup writes a marked block
(`# >>> tussh >>>` … `# <<< tussh <<<`) to `~/.bashrc` and/or `~/.zshrc`
defining `alias <ws>='tussh attach <ws>'` for each workspace (aliases, so it
works in bash and zsh). Re-running setup rewrites the block.

## Setup wizard steps (each idempotent, each skippable)

1. Check/install deps: tmux (>= 3.2 for popups), jq, git. Linux: apt/dnf/pacman
   (ask before sudo). macOS: Homebrew (and Homebrew bash if needed).
2. Workspaces: list existing, add/edit/remove; validate dirs exist (offer mkdir).
3. Agent: Claude Code default (detect `claude` on PATH) or custom command / none.
4. tmux.conf: append `source-file <install>/share/tussh.tmux` (marked line) to
   `~/.tmux.conf` (or `~/.config/tmux/tmux.conf` if that's the one in use); place
   it before a TPM `run` line if present. If `@continuum-restore 'on'` is set,
   warn and offer to turn it off (it races the boot service). Reload running tmux.
5. Badges: merge hooks into `~/.claude/settings.json` with jq. Back up first
   (`settings.json.bak-tussh-<timestamp>`). Events: UserPromptSubmit, PreToolUse,
   PostToolUse, PostToolUseFailure, PermissionRequest, Notification, Stop,
   SessionEnd, each `{type: command, command: "<install>/share/agent-state.sh",
   timeout: 5}`. Idempotent (don't duplicate), never touch other hooks. Uninstall
   removes exactly these entries.
6. Transport: ssh (nothing to do; check sshd running on Linux / Remote Login on
   macOS and say how to enable). mosh: install mosh; if ufw active, offer
   `ufw allow 60000:61000/udp`; if firewalld, the equivalent; macOS: note the
   application firewall prompt. Warn the ports are public; mention Tailscale/VPN
   as an alternative without requiring it.
7. Boot: Linux systemd user unit from template (`After=`/`Wants=` + BOOT_AFTER,
   `Type=oneshot`, `RemainAfterExit=yes`, `KillMode=process` so stopping the unit
   never kills tmux; ExecStart=`tussh ensure --all`), `loginctl enable-linger`
   (ask, sudo). macOS: LaunchAgent with RunAtLoad running `tussh ensure --all`
   (login, not boot: say so).
8. Moshi (if MOSHI=yes): show the installer URL and what it does (installs
   moshi-hook to ~/.local/bin, background service, first-run prompts incl. usage
   collection), ask, then run `curl -fsSL https://getmoshi.app/install.sh | sh`,
   then `moshi-hook install`. Print: run `moshi-hook host setup` and scan the QR in
   the app; in the app pick the workspace from the session picker.
9. Summary + `tussh doctor`.

## Behaviour carried over from the original (keep exactly)

- Project discovery: immediate subdirs, skip hidden and SKIP_DIRS, sorted.
- Window exists check by exact window name; never delete user windows/panes.
- Agent already running = `pane_current_command == AGENT_PROCESS` → send nothing.
- Resolve panes by `#{pane_id}`, never hardcoded index (base-index may be remapped).
- Pin pane title: `set-option -p allow-set-title off` + `select-pane -T`.
- agent-state.sh: no-op outside tmux (`$TMUX_PANE` empty) or without jq; never
  fails or blocks the agent; state in window option (not window name, the repair
  logic matches windows by name). Event mapping:
  UserPromptSubmit/PostToolUse/PostToolUseFailure → working;
  PreToolUse → blocked if tool is AskUserQuestion/ExitPlanMode else working;
  PermissionRequest → blocked;
  Notification: notification_type permission_prompt/elicitation_dialog → blocked
  (no type: message containing "ermission" → blocked; idle_prompt ignored);
  Stop → done, or clear if the window is active in an attached session;
  SessionEnd → clear.
- tussh.tmux: badge format via `#{E:@tussh_badge}` in window-status(-current)-format
  preserving the user's existing `#I:#W` + flags look; hooks session-window-changed
  and client-session-changed clear `done`; `prefix a` jump; `prefix t` popup via
  `run-shell -b` (run-shell expands formats; display-popup's command does not) →
  `shell-popup.sh open '#{client_name}' '#{session_name}' '#{pane_current_path}'`;
  inside a `*-shell` session `prefix t` = detach-client.
- Popup helper: `unset TMUX`, create `<ws>-shell` detached with `status off` if
  missing, `exec tmux attach -t "=<ws>-shell"`.

## Long-running jobs (README guidance)

Run as a window in the owning workspace, not a new session:
`tmux new-window -d -t <ws>: -n job-<name> -c <dir> '<cmd> 2>&1 | tee -a <log>'`.
Repair ignores them; `reset` kills them.

## Tests (`tests/run.sh`)

Everything against an isolated server reached ONLY through an explicit socket and
with `$TMUX` removed: a wrapper like `t() { env -u TMUX tmux -S "$SOCK" "$@"; }`
with `$SOCK` in a short temp dir (socket paths over ~100 chars fail). `TMUX_TMPDIR`
alone is not isolation: when `$TMUX` is set (any test run from inside tmux), tmux
uses that socket instead and would hit the user's real server. Code under test
that calls plain `tmux` must be run with `TMUX` unset and `TMUX_TMPDIR` pointing
at the temp dir. Never run `kill-server` except through the wrapper. a temp HOME, stub agent
on PATH (`claude` = `exec sleep 600`), never the user's real tmux server or files.
Cover: cold ensure creates windows/titles/agent; repair after kill-window and
after agent death; no duplicate when agent running; SKIP_DIRS/hidden skipped;
reset refuses from inside; agent-state transitions for every event + no-op
without TMUX_PANE; hooks merge idempotent + uninstall removes only ours;
tmux.conf line idempotent and placed before TPM run; rc alias block rewrite;
popup open/close via a real attached client (`script -qfc "tmux attach …"`);
systemd unit renders with BOOT_AFTER. `shellcheck` clean.

## Out of scope

Windows hosts, herdr/zellij, non-Claude badge hooks, auto-updating.
