#!/usr/bin/env bash
# prefix-t popup shell.
#   shell-popup.sh open <client> <workspace> <dir>   (from the key binding)
#   shell-popup.sh attach <workspace> <dir>          (runs inside the popup)
# The popup attaches to one persistent session per workspace, <workspace>-shell,
# created on first use in the directory it was opened from.
self="$(readlink -f "$0" 2>/dev/null || echo "$0")"
case "${1:-}" in
    open)
        client="$2" ws="$3" dir="$4"
        exec tmux display-popup -c "$client" -E -w 90% -h 80% \
            -T " $ws shell (prefix t to hide) " \
            "$(printf '%q attach %q %q' "$self" "$ws" "$dir")"
        ;;
    attach)
        ws="$2" dir="${3:-$HOME}" s="$2-shell"
        unset TMUX
        if ! tmux has-session -t "=$s" 2>/dev/null; then
            tmux new-session -d -s "$s" -c "$dir"
            tmux set-option -t "$s" status off
        fi
        exec tmux attach-session -t "=$s"
        ;;
esac
exit 0
