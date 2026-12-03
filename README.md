# tussh

Persistent tmux workspaces for running coding agents (Claude Code by default) on
a host you reach from anywhere, including a phone, over SSH or mosh.

A **workspace** is a named tmux session backed by a base directory. Every
immediate subdirectory of that directory (a project) gets its own window with
the agent running in it. The workspaces are built at boot, so they are already
there when you connect. Attaching repairs anything missing: a window you closed,
an agent that exited. Windows you created yourself are never touched.

## Quick start

```bash
git clone <repo-url> ~/.local/share/tussh
~/.local/share/tussh/bin/tussh setup
tussh attach <workspace>
```

Or as one line (clone + setup):

```bash
git clone <repo-url> ~/.local/share/tussh && ~/.local/share/tussh/bin/tussh setup
```

Setup needs no root except for installing packages, opening the firewall and
enabling lingering, and it asks before each of those.

Requirements: bash 4+, tmux 3.2+ (popups), jq, git. On macOS, setup uses
Homebrew and `bin/tussh` re-executes itself under Homebrew bash.

## Config

`~/.config/tussh/config` is a bash file written by `tussh setup`. You can edit it
by hand. Re-running setup offers the current values as defaults.

| Key | Example | Meaning |
|---|---|---|
| `WORKSPACES` | `("work:$HOME/Work" "personal:$HOME/Personal")` | `name:base-dir`, one per workspace |
| `AGENT_LABEL` | `claude` | appended to the project name in pane titles |
| `AGENT_PROCESS` | `claude` | process name meaning "the agent is already running" |
| `AGENT_CMD` | `claude --continue --name {name} \|\| claude --name {name}` | sent to each project pane; `{name}` and `{dir}` are substituted, shell-quoted. Empty = plain shells |
| `TRANSPORT` | `ssh` / `mosh` | what setup prepares for remote access |
| `MOSHI` | `no` / `yes` | set up the Moshi phone client |
| `BADGES` | `yes` | install the Claude Code hooks that drive the status badges |
| `BOOT` | `yes` | build workspaces at boot (Linux) or login (macOS) |
| `BOOT_AFTER` | `my-proxy.service` | extra systemd units to start after |
| `SHELL_ALIASES` | `yes` | add a `<workspace>` alias to `~/.bashrc` / `~/.zshrc` |
| `SKIP_DIRS` | `archived archive` | project directories to ignore (hidden ones always are) |

The default `AGENT_CMD` resumes the directory's last conversation and falls back
to a new session named after the project.

## CLI

```
tussh setup [--non-interactive]     wizard; writes config; installs pieces; idempotent
tussh attach <ws>                   ensure, then attach (refuses inside tmux: use switch-client)
tussh ensure [<ws>|--all]           create or repair, detached
tussh reset <ws>                    kill and rebuild (refuses from inside that session; kills job windows)
tussh list                          workspaces, windows, agent state per window
tussh doctor                        check deps, config, hooks, tmux.conf line, service, mosh, moshi
tussh uninstall [--purge]           remove what setup added; keeps config unless --purge
tussh version | help
```

With `SHELL_ALIASES=yes`, typing the workspace name runs `tussh attach <name>`.

## Keys and badges

| Key / badge | Meaning |
|---|---|
| red `!` | agent blocked: permission prompt or a question |
| yellow `●` | agent working |
| green `✓` | agent finished since you last looked (cleared when you visit the window) |
| `prefix a` | jump to the next window that needs you, blocked windows first |
| `prefix t` | toggle the workspace's persistent shell as a popup; same key inside hides it |

The popup shell is a helper session called `<workspace>-shell`, created the
first time you open it, in the directory you opened it from. Its history and
running commands survive hiding it. Badges are stored in a tmux window option
(`@tussh_state`), not the window name, so repair still finds windows by name.

## Using it from a phone

- **SSH** works with any SSH app. Connect, then run `tussh attach <workspace>`
  (or the alias). The connection drops when the phone sleeps or changes network,
  but the workspace keeps running, so reconnecting and re-attaching loses nothing.
- **mosh** survives sleep and network changes and echoes keystrokes locally,
  which helps on mobile links. It needs UDP ports 60000-61000 open. Those ports
  are exposed to the internet; a VPN such as Tailscale is a good alternative to
  opening them publicly. Setup offers the ufw or firewalld rule when one of
  those is active, otherwise it tells you what to open.
- **Moshi** (optional, iOS/Android) is a mobile terminal for coding agents. With
  `MOSHI=yes`, setup shows what Moshi's installer does, asks, then runs it and
  `moshi-hook install`. Then run `moshi-hook host setup` and scan the QR code in
  the app.
- **Session picker:** because the boot service builds every workspace in
  advance, a client's session list shows them right away. Pick the workspace
  and you land in its project windows. Pane titles are pinned to
  `<project> <agent-label>` so they stay recognizable.

## Long-running jobs

Run them as a window in the workspace they belong to, not as a new session:

```bash
tmux new-window -d -t <ws>: -n job-<name> -c <dir> '<cmd> 2>&1 | tee -a <log>'
```

Repair ignores windows that aren't project names, so job windows survive
`tussh attach` and `tussh ensure`. `tussh reset` kills them.

## Boot service

On Linux, setup installs `~/.config/systemd/user/tussh.service`, a oneshot unit
running `tussh ensure --all`, with `KillMode=process` so stopping the unit
never kills tmux. Lingering (`loginctl enable-linger`, asked for, uses sudo)
lets it run without a login. On macOS, a LaunchAgent (`dev.tussh`) runs the
same command at **login**, not at boot.

If you use tmux-continuum, turn `@continuum-restore` off. It races the boot
service, and setup offers to do it.

## Running the tests

The suite runs against a throwaway tmux server on an explicit socket, with
stubbed installers, in a container:

```bash
docker build -t tussh-test tests/ && docker run --rm -v "$PWD":/work tussh-test tests/run.sh
```

Don't run it bare inside your own tmux session. It isolates itself through an
explicit socket, but the container is the safe default.

## Uninstall

```bash
tussh uninstall          # removes hooks, the tmux.conf line, the service, the rc block, the symlink
tussh uninstall --purge  # also deletes ~/.config/tussh/config
rm -rf ~/.local/share/tussh
```

Uninstall leaves installed packages, firewall rules and lingering in place.

## macOS notes

- `/bin/bash` is 3.2. Install Homebrew bash (`brew install bash`); `tussh`
  re-executes under it automatically and refuses to run on bash 3.
- Dependencies come from Homebrew, which runs without sudo.
- Boot means login: the LaunchAgent starts at login.
- For SSH, enable Remote Login under System Settings > General > Sharing. With
  mosh, the application firewall prompts the first time `mosh-server` runs.
- macOS support has not been tested on real hardware (see Limitations).

## Limitations

- macOS (Homebrew, launchd) is implemented but has only been unit-tested
  (plist rendering).
- The real package, firewall, linger and Moshi installer paths are tested only
  with stubbed commands.
- The install path must not contain spaces (tmux key bindings reference it unquoted).
- If a pane is in copy mode at the moment of repair, tmux drops the keys sent to
  start the agent. Run `tussh ensure` again.

## License

MIT
