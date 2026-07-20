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
_NOTIFY_DESKTOP_ENTRY_ID="cc-hook-notify"
_NOTIFY_DESKTOP_ENTRY_READY=""

# _ensure_desktop_entry_installed
# Some notification servers (observed on Plasma 6.7) only persist a
# notification into their history/"bell" if the sender is associated with a
# real installed .desktop file via the 'desktop-entry' hint — notifications
# without it still pop up but vanish once dismissed. Installs a minimal,
# NoDisplay .desktop file for this hook into the user's applications dir
# (idempotent, memoized per-process) so send_notification can pass that hint.
# Returns 1 (caller should just omit the hint) if it can't be installed.
_ensure_desktop_entry_installed() {
    if [ "$_NOTIFY_DESKTOP_ENTRY_READY" = "1" ]; then
        return 0
    elif [ "$_NOTIFY_DESKTOP_ENTRY_READY" = "0" ]; then
        return 1
    fi

    local src="$_NOTIFY_LIB_DIR/cc-hook-notify.desktop"
    local dst_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
    local dst="$dst_dir/${_NOTIFY_DESKTOP_ENTRY_ID}.desktop"

    if [ -f "$src" ] \
       && { [ -f "$dst" ] && cmp -s "$src" "$dst" 2>/dev/null || { mkdir -p "$dst_dir" 2>/dev/null && cp "$src" "$dst" 2>/dev/null; }; }; then
        _NOTIFY_DESKTOP_ENTRY_READY="1"
        return 0
    fi

    _NOTIFY_DESKTOP_ENTRY_READY="0"
    return 1
}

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
#
# Expiry defaults by level: info notifications ("Claude finished", "Claude is
# waiting") are FYI, not an action item, so they auto-dismiss like a normal
# notification. warn/ask notifications block on a decision only you can make,
# so they stay up (sticky) until you act, matching NOTIFY_LISTENER_TIMEOUT as
# the outer bound. NOTIFY_EXPIRE_TIME, if set, overrides the default for
# every level.
send_notification() {
    local level="$1" summary="$2" body="${3:-}" icon urgency expire_time force="${NOTIFY_FORCE:-0}"

    case "$level" in
        info) icon="dialog-information"; urgency="normal";   expire_time="${NOTIFY_EXPIRE_TIME:-5000}" ;;
        warn) icon="dialog-warning";     urgency="critical"; expire_time="${NOTIFY_EXPIRE_TIME:-0}"     ;;
        ask)  icon="dialog-question";    urgency="critical"; expire_time="${NOTIFY_EXPIRE_TIME:-0}"     ;;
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

    # Preferred path: hand delivery off to notify-listener.sh, which drives
    # notify-send's own -A/--wait support to show a "Focus terminal" action
    # and block until it's invoked or the notification closes some other
    # way. (An earlier version made a raw D-Bus Notify call and parsed
    # dbus-monitor output for ActionInvoked directly — that never delivered
    # a click signal on Plasma 6.7, see KDE bug 314357, even though the
    # daemon reports 'actions' as supported. notify-send's own -A/--wait was
    # confirmed to work end-to-end on the same system.)
    if [ -n "${TMUX_PANE:-}" ] && command -v notify-send >/dev/null 2>&1 \
       && [ -x "$_NOTIFY_LIB_DIR/notify-listener.sh" ] \
       && notify-send --help 2>&1 | grep -q -- '--action'; then
        setsid "$_NOTIFY_LIB_DIR/notify-listener.sh" "$TMUX_PANE" "$icon" "$urgency" "$summary" "$body" "$expire_time" \
            </dev/null >/dev/null 2>&1 &
        disown
        return 0
    fi

    local desktop_entry_args=()
    if _ensure_desktop_entry_installed; then
        desktop_entry_args=(--hint="string:desktop-entry:$_NOTIFY_DESKTOP_ENTRY_ID")
    fi

    notify-send \
        --app-name="$APP_NAME" \
        --urgency="$urgency" \
        --icon="$icon" \
        --category="im" \
        --expire-time="$expire_time" \
        "${desktop_entry_args[@]}" \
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
