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
#
# Window introspection/activation is display-server-specific, so it's kept
# behind a small backend contract (backend_focused_window_pid,
# backend_list_window_pids, backend_activate_window) implemented per backend
# in sibling notify-backend-*.sh files and loaded by _ensure_backend_loaded
# below. Everything else in this file (ancestry walking, tmux introspection)
# is backend-agnostic.

APP_NAME="Claude Code"
STATE_DIR="${NOTIFY_STATE_DIR:-/tmp/cc-hook-notify/state}"
LISTENER_TIMEOUT="${NOTIFY_LISTENER_TIMEOUT:-21600}"  # 6h safety net for the click listener
_NOTIFY_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
_NOTIFY_BACKEND=""
_NOTIFY_BACKEND_LOADED=""

# _detect_backend
# Picks a window backend from the session environment. Doesn't check that
# the backend's tools are actually installed — _ensure_backend_loaded's
# callers (backend_focused_window_pid etc.) fail closed on missing binaries
# the same way they always have.
_detect_backend() {
    if [ -n "$_NOTIFY_BACKEND" ]; then
        echo "$_NOTIFY_BACKEND"
        return 0
    fi

    local backend="unsupported"
    if [ -n "${WAYLAND_DISPLAY:-}" ] || [ "${XDG_SESSION_TYPE:-}" = "wayland" ]; then
        case "${XDG_CURRENT_DESKTOP:-}" in
            *KDE*|*kde*|*Plasma*|*plasma*) backend="kde-wayland" ;;
        esac
    elif [ -n "${DISPLAY:-}" ]; then
        backend="x11"
    fi

    _NOTIFY_BACKEND="$backend"
    echo "$backend"
}

# _ensure_backend_loaded
# Sources the notify-backend-*.sh matching _detect_backend's result, once.
# Returns 1 (without sourcing anything) on an unsupported/unknown session —
# callers should treat that as "can't determine window state", i.e. fail open.
_ensure_backend_loaded() {
    [ -n "$_NOTIFY_BACKEND_LOADED" ] && return 0

    local backend
    backend="$(_detect_backend)"

    case "$backend" in
        x11)          source "$_NOTIFY_LIB_DIR/notify-backend-x11.sh" ;;
        kde-wayland)  source "$_NOTIFY_LIB_DIR/notify-backend-kde-wayland.sh" ;;
        *)            return 1 ;;
    esac

    _NOTIFY_BACKEND_LOADED="$backend"
}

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

# pane_in_focus <tmux-pane-id>
# True if the given tmux pane is the one currently focused in the window
# manager (whichever backend _ensure_backend_loaded resolves to).
# Parameterized (rather than reading $TMUX_PANE) so it can also be used by
# notify-listener.sh, which runs detached and needs to check the *origin*
# pane's focus, not its own.
pane_in_focus() {
    local pane="$1"
    [ -n "$pane" ] || return 1
    command -v tmux >/dev/null 2>&1 || return 1
    _ensure_backend_loaded || return 1

    local sess win_active attached active_pid cpid

    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 1
    win_active=$(tmux display-message -p -t "$pane" '#{window_active}' 2>/dev/null) || return 1
    attached=$(tmux display-message -p -t "$pane" '#{session_attached}' 2>/dev/null) || return 1

    [ "$win_active" = "1" ] || return 1
    [ -n "$attached" ] && [ "$attached" -ge 1 ] 2>/dev/null || return 1

    active_pid=$(backend_focused_window_pid) || return 1
    [ -n "$active_pid" ] || return 1

    while read -r cpid; do
        [ -n "$cpid" ] || continue
        is_ancestor "$active_pid" "$cpid" && return 0
    done < <(tmux list-clients -t "$sess" -F '#{client_pid}' 2>/dev/null)

    return 1
}

in_focus() {
    [ -n "${TMUX:-}" ] || return 1
    pane_in_focus "${TMUX_PANE:-}"
}

# find_terminal_window <tmux-session-name>
# Prints the backend-specific window handle (e.g. wmctrl's hex window id on
# X11, a KWin window UUID on KDE Wayland) hosting a client attached to the
# given tmux session, or nothing if none is found. The handle is opaque —
# pass it straight to activate_window, don't parse it.
find_terminal_window() {
    local sess="$1" cpid wid wpid
    _ensure_backend_loaded || return 1

    while read -r cpid; do
        [ -n "$cpid" ] || continue
        while read -r wid wpid; do
            [ -n "$wid" ] && [ -n "$wpid" ] || continue
            if is_ancestor "$wpid" "$cpid"; then
                echo "$wid"
                return 0
            fi
        done < <(backend_list_window_pids)
    done < <(tmux list-clients -t "$sess" -F '#{client_pid}' 2>/dev/null)
    return 1
}

# activate_window <window-handle>
# Raises/focuses the window identified by a handle previously returned from
# find_terminal_window. No-ops (return 1) if the backend can't be
# determined or the underlying tool fails.
activate_window() {
    local wid="$1"
    [ -n "$wid" ] || return 1
    _ensure_backend_loaded || return 1
    backend_activate_window "$wid"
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

    local urgency_byte=1
    [ "$urgency" = "critical" ] && urgency_byte=2

    # Preferred path: raw D-Bus Notify call with a "default" click action, so
    # clicking the notification can refocus the pane it came from. notify-send
    # exits immediately and can't catch the click, so we bypass it here.
    if [ -n "${TMUX_PANE:-}" ] && command -v gdbus >/dev/null 2>&1 \
       && command -v dbus-monitor >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        local reply notif_id gdbus_rc
        reply=$(gdbus call --session --dest org.freedesktop.Notifications \
            --object-path /org/freedesktop/Notifications \
            --method org.freedesktop.Notifications.Notify -- \
            "$APP_NAME" 0 "$icon" "$summary" "$body" \
            "['default', '', 'focus', 'Focus terminal']" \
            "{'urgency': <byte $urgency_byte>, 'category': <'im'>}" \
            -1 2>/dev/null)
        gdbus_rc=$?
        notif_id=""
        if [ "$gdbus_rc" -eq 0 ] && [[ "$reply" == *uint32* ]]; then
            # reply looks like "(uint32 36,)" — strip up to "uint32 " first so
            # we don't accidentally match the "32" inside the word "uint32".
            notif_id="${reply#*uint32 }"
            notif_id="${notif_id%%[!0-9]*}"
        fi

        if [ -n "$notif_id" ]; then
            if [ -x "$_NOTIFY_LIB_DIR/notify-listener.sh" ]; then
                setsid "$_NOTIFY_LIB_DIR/notify-listener.sh" "$notif_id" "$TMUX_PANE" \
                    </dev/null >/dev/null 2>&1 &
                disown
            fi
            return 0
        fi
        echo "notify-common: gdbus Notify failed; falling back to notify-send" >&2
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
