#!/usr/bin/env bash
# Claude Code hook: mirror the agent's state into the tmux window option
# @tussh_state (working | blocked | done), rendered by share/tussh.tmux.
# Reads the hook's event JSON on stdin. Must never fail or block the agent,
# so every error is swallowed and the script always exits 0.

[[ -n "${TMUX_PANE:-}" ]] || exit 0
command -v tmux >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || exit 0

input="$(cat 2>/dev/null || true)"
event="$(jq -r '.hook_event_name // empty' <<<"$input" 2>/dev/null || true)"

state=""
case "$event" in
    UserPromptSubmit|PostToolUse|PostToolUseFailure)
        state=working ;;
    PreToolUse)
        case "$(jq -r '.tool_name // empty' <<<"$input" 2>/dev/null || true)" in
            AskUserQuestion|ExitPlanMode) state=blocked ;;
            *) state=working ;;
        esac ;;
    PermissionRequest)
        state=blocked ;;
    Notification)
        ntype="$(jq -r '.notification_type // empty' <<<"$input" 2>/dev/null || true)"
        msg="$(jq -r '.message // empty' <<<"$input" 2>/dev/null || true)"
        case "$ntype" in
            permission_prompt|elicitation_dialog) state=blocked ;;
            # Older clients omit the type and only carry a message.
            "") [[ "$msg" == *ermission* ]] && state=blocked ;;
        esac ;;
    Stop)
        # Already looking at this window: nothing new to flag.
        seen="$(tmux display-message -p -t "$TMUX_PANE" \
            '#{&&:#{window_active},#{session_attached}}' 2>/dev/null || true)"
        if [[ "$seen" == 1 ]]; then state=clear; else state="done"; fi ;;
    SessionEnd)
        state=clear ;;
esac

[[ -n "$state" ]] || exit 0
if [[ "$state" == clear ]]; then
    tmux set-option -wu -t "$TMUX_PANE" @tussh_state >/dev/null 2>&1 || true
else
    tmux set-option -w -t "$TMUX_PANE" @tussh_state "$state" >/dev/null 2>&1 || true
fi
exit 0
