# Agent state badges, set by share/agent-state.sh.
#   red !     blocked: permission prompt or a question
#   yellow ●  working
#   green ✓   done since you last looked (cleared when you visit the window)
# Sourced from tmux.conf by `tussh setup`.

# This file's directory, so bindings find the helper scripts wherever tussh lives.
set -gF @tussh_share "#{d:current_file}"

set -g @tussh_badge '#{?#{==:#{@tussh_state},blocked},#[fg=colour196#,bold] !#[default],#{?#{==:#{@tussh_state},working},#[fg=colour178] ●#[default],#{?#{==:#{@tussh_state},done},#[fg=colour46] ✓#[default],}}}'

setw -g window-status-format         '#I:#W#{E:@tussh_badge}#{?window_flags,#{window_flags}, }'
setw -g window-status-current-format '#I:#W#{E:@tussh_badge}#{?window_flags,#{window_flags}, }'

set-hook -g session-window-changed 'if -F "#{==:#{@tussh_state},done}" "set -wu @tussh_state"'
set-hook -g client-session-changed 'if -F "#{==:#{@tussh_state},done}" "set -wu @tussh_state"'

# prefix a: jump to the next window that needs you, blocked windows first.
# run-shell expands formats itself, so ## keeps them for list-windows.
bind a run-shell "tmux list-windows -a -F '##{@tussh_state} ##{session_name}:##{window_index}' | awk '$1==\"blocked\"{print $2; exit} $1==\"done\" && !d{d=$2} END{if(d)print d}' | head -n1 | xargs -r tmux switch-client -t"

# prefix t: toggle this workspace's persistent shell as a popup. Inside the
# popup the same key detaches, which hides it. run-shell expands the formats
# below; display-popup's own command string does not.
bind t if -F '#{m:*-shell,#{session_name}}' 'detach-client' "run-shell -b \"#{@tussh_share}/shell-popup.sh open '#{client_name}' '#{session_name}' '#{pane_current_path}'\""
