#!/usr/bin/env bash
#
# notify-common.sh — shared focus-detection + delivery for the notify hooks.
# Adapted from ~/.claude/skills/notify/notify.sh; sourced by on-stop.sh and
# on-notification.sh, not executed directly.
#
# Focus gating: send_notification suppresses delivery when we can positively
# confirm the agent's tmux pane is what the user is looking at right now. We
# fail open (send) whenever focus can't be determined. Override with
# NOTIFY_FORCE=1.

APP_NAME="Claude Code"
STATE_DIR="${NOTIFY_STATE_DIR:-/tmp/cc-hook-notify/state}"

# Is $1 an ancestor of (or equal to) pid $2? The terminal emulator process that
# owns the X11 window is always an ancestor of the tmux client running inside it.
is_ancestor() {
    local target="$1" pid="$2" i ppid
    for i in $(seq 1 20); do
        [ -n "$pid" ] && [ "$pid" -gt 1 ] || return 1
        [ "$pid" = "$target" ] && return 0
        ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
        [ -n "$ppid" ] || return 1
        pid="$ppid"
    done
    return 1
}

in_focus() {
    [ -n "${TMUX:-}" ] || return 1
    [ -n "${DISPLAY:-}" ] || return 1
    command -v tmux    >/dev/null 2>&1 || return 1
    command -v xdotool >/dev/null 2>&1 || return 1
    command -v xprop   >/dev/null 2>&1 || return 1

    local pane sess win_active attached aw active_pid cpid
    pane="${TMUX_PANE:-}"
    [ -n "$pane" ] || return 1

    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 1
    win_active=$(tmux display-message -p -t "$pane" '#{window_active}' 2>/dev/null) || return 1
    attached=$(tmux display-message -p -t "$pane" '#{session_attached}' 2>/dev/null) || return 1

    [ "$win_active" = "1" ] || return 1
    [ -n "$attached" ] && [ "$attached" -ge 1 ] 2>/dev/null || return 1

    aw=$(xdotool getactivewindow 2>/dev/null) || return 1
    [ -n "$aw" ] || return 1
    active_pid=$(xprop -id "$aw" _NET_WM_PID 2>/dev/null | grep -o '[0-9]*$')
    [ -n "$active_pid" ] || return 1

    while read -r cpid; do
        [ -n "$cpid" ] || continue
        is_ancestor "$active_pid" "$cpid" && return 0
    done < <(tmux list-clients -t "$sess" -F '#{client_pid}' 2>/dev/null)

    return 1
}

# send_notification <info|warn|ask> <summary> [body]
# Never fatal to the caller: always returns 0, even if delivery fails.
send_notification() {
    local level="$1" summary="$2" body="${3:-}" icon urgency force="${NOTIFY_FORCE:-0}"

    case "$level" in
        info) icon="dialog-information"; urgency="normal"   ;;
        warn) icon="dialog-warning";     urgency="critical" ;;
        ask)  icon="dialog-question";    urgency="critical" ;;
        *)
            echo "notify-common: unknown level '$level'" >&2
            return 0
            ;;
    esac

    if [ "$force" != "1" ] && in_focus; then
        echo "notify-common: agent pane is in focus; suppressing '$level' notification" >&2
        return 0
    fi

    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        echo "notify-common: no DBUS_SESSION_BUS_ADDRESS; cannot deliver notification" >&2
        return 0
    fi

    notify-send \
        --app-name="$APP_NAME" \
        --urgency="$urgency" \
        --icon="$icon" \
        --category="im" \
        -- \
        "$summary" "$body" \
        || echo "notify-common: notify-send failed" >&2

    return 0
}

# record_turn <session_id> <prompt_id>
# Called from on-stop.sh so a later idle_prompt Notification for the same
# turn can detect it's redundant. Recorded unconditionally, even when
# send_notification suppressed delivery for being in-focus — a stale record
# just means "we already handled this turn's Stop", which is still true.
record_turn() {
    local session_id="$1" prompt_id="$2"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    echo "$prompt_id" > "$STATE_DIR/$session_id" 2>/dev/null
    return 0
}

# turn_already_notified <session_id> <prompt_id>
# True if on-stop.sh already recorded this exact turn.
turn_already_notified() {
    local session_id="$1" prompt_id="$2" recorded
    [ -f "$STATE_DIR/$session_id" ] || return 1
    recorded=$(cat "$STATE_DIR/$session_id" 2>/dev/null)
    [ -n "$recorded" ] && [ "$recorded" = "$prompt_id" ]
}
