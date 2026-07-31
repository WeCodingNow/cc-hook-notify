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
#
# Posting a clickable notification varies the same way — which is why it sits
# behind its own contract (delivery_available, delivery_notify_and_wait) in
# sibling notify-deliver-*.sh files, loaded by _ensure_delivery_loaded.
#
# A tabbed terminal packs several panes' terminals into one window, so a window
# handle alone can't say which of them the user is looking at, nor bring the
# right one forward. That's a third contract (terminal_available,
# terminal_find_tab, terminal_tab_is_current, terminal_activate_tab) in sibling
# notify-terminal-*.sh files, loaded by _ensure_terminal_loaded. Where it
# resolves a tab it refines the window backend's answer; where it doesn't —
# untabbed terminal, or none implemented — the window handle stands on its own.
#
# The three contracts are independent: a display server, notification tooling
# that can render an action button, and a terminal emulator are three unrelated
# choices.

APP_NAME="Claude Code"
STATE_DIR="${NOTIFY_STATE_DIR:-/tmp/cc-hook-notify/state}"
LISTENER_TIMEOUT="${NOTIFY_LISTENER_TIMEOUT:-21600}"  # 6h safety net for the click listener
_NOTIFY_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
_NOTIFY_BACKEND=""
_NOTIFY_BACKEND_LOADED=""
_NOTIFY_DELIVERY_LOADED=""
_NOTIFY_TERMINAL_LOADED=""
# Preference order for _ensure_delivery_loaded. notify-send first: it holds the
# D-Bus connection open for the notification's lifetime, so it needs no
# bus-watching of its own.
_NOTIFY_DELIVERY_PREFERENCE="notify-send gdbus"
# Preference order for _ensure_terminal_loaded.
_NOTIFY_TERMINAL_PREFERENCE="konsole"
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

# _ensure_delivery_loaded
# Sources the first notify-deliver-*.sh whose delivery_available reports its
# tooling is present, once, leaving that backend's delivery_notify_and_wait in
# scope. Candidates are tried in _NOTIFY_DELIVERY_PREFERENCE order; each source
# overwrites the previous candidate's functions, so only the winner's remain
# reachable. NOTIFY_DELIVERY overrides the list (one name, or a space-separated
# order) to force a specific backend.
#
# Returns 1 if nothing is usable — callers should fall back to
# deliver_plain_notification, which drops the action button but still notifies.
_ensure_delivery_loaded() {
    [ -n "$_NOTIFY_DELIVERY_LOADED" ] && return 0

    local name lib
    for name in ${NOTIFY_DELIVERY:-$_NOTIFY_DELIVERY_PREFERENCE}; do
        lib="$_NOTIFY_LIB_DIR/notify-deliver-$name.sh"
        [ -f "$lib" ] || continue
        # shellcheck source=/dev/null
        source "$lib" || continue
        if delivery_available; then
            _NOTIFY_DELIVERY_LOADED="$name"
            return 0
        fi
    done

    return 1
}

# _ensure_terminal_loaded
# Sources the first notify-terminal-*.sh whose terminal_available reports the
# terminal it drives is running, once, leaving that backend's tab functions in
# scope. Candidates are tried in _NOTIFY_TERMINAL_PREFERENCE order.
# NOTIFY_TERMINAL overrides the list (one name, or a space-separated order);
# a name with no matching file — NOTIFY_TERMINAL=none, say — disables the tab
# layer outright.
#
# Returns 1 if nothing is usable — callers should fall back to treating the
# terminal as untabbed, i.e. let the window handle answer on its own.
_ensure_terminal_loaded() {
    [ -n "$_NOTIFY_TERMINAL_LOADED" ] && return 0

    local name lib
    for name in ${NOTIFY_TERMINAL:-$_NOTIFY_TERMINAL_PREFERENCE}; do
        lib="$_NOTIFY_LIB_DIR/notify-terminal-$name.sh"
        [ -f "$lib" ] || continue
        # shellcheck source=/dev/null
        source "$lib" || continue
        if terminal_available; then
            _NOTIFY_TERMINAL_LOADED="$name"
            return 0
        fi
    done

    return 1
}

# Is $1 an ancestor of (or equal to) pid $2? The terminal emulator process that
# owns the X11 window is always an ancestor of the tmux client running inside it,
# as is the shell a terminal starts in the tab hosting that client.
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

    local sess win_active attached active_pid cpid tab tabbed=0

    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 1
    win_active=$(tmux display-message -p -t "$pane" '#{window_active}' 2>/dev/null) || return 1
    attached=$(tmux display-message -p -t "$pane" '#{session_attached}' 2>/dev/null) || return 1

    [ "$win_active" = "1" ] || return 1
    [ -n "$attached" ] && [ "$attached" -ge 1 ] 2>/dev/null || return 1

    active_pid=$(backend_focused_window_pid) || return 1
    [ -n "$active_pid" ] || return 1

    # Loaded here rather than inside the loop: a command substitution runs in a
    # subshell, so a backend sourced from one is gone by the time its
    # terminal_tab_is_current would be called below.
    _ensure_terminal_loaded && tabbed=1

    while read -r cpid; do
        [ -n "$cpid" ] || continue
        is_ancestor "$active_pid" "$cpid" || continue

        # The focused window hosts this client — but a tabbed terminal shows one
        # tab at a time, so the client also has to be in the tab that's up front.
        # Another client of the same session may still be, hence the continue.
        if [ "$tabbed" = 1 ] && tab="$(terminal_find_tab "$cpid")" && [ -n "$tab" ]; then
            terminal_tab_is_current "$tab" || continue
        fi

        return 0
    done < <(tmux list-clients -t "$sess" -F '#{client_pid}' 2>/dev/null)

    return 1
}

in_focus() {
    [ -n "${TMUX:-}" ] || return 1
    pane_in_focus "${TMUX_PANE:-}"
}

# find_terminal_target <tmux-session-name>
# Prints "<window-handle> <tab-handle>" for the terminal hosting a client
# attached to the given tmux session, or nothing if none is found. The window
# handle is backend-specific (wmctrl's hex window id on X11, a KWin window UUID
# on KDE Wayland) and never contains a space, so callers split it off with
# `read -r wid tab`. The tab handle is empty on an untabbed terminal. Both are
# opaque — pass them straight to activate_terminal_target, don't parse them.
#
# Window and tab are resolved from the same client in a single pass: looking
# them up separately could pair a window with a tab belonging to a different
# client of the same session.
find_terminal_target() {
    local sess="$1" cpid wid wpid tab entry tabbed=0
    _ensure_backend_loaded || return 1
    _ensure_terminal_loaded && tabbed=1

    local -a windows=()
    mapfile -t windows < <(backend_list_window_pids)

    while read -r cpid; do
        [ -n "$cpid" ] || continue
        for entry in "${windows[@]}"; do
            read -r wid wpid <<<"$entry"
            [ -n "$wid" ] && [ -n "$wpid" ] || continue
            if is_ancestor "$wpid" "$cpid"; then
                tab=""
                if [ "$tabbed" = 1 ]; then
                    tab="$(terminal_find_tab "$cpid")" || tab=""
                fi
                printf '%s %s\n' "$wid" "$tab"
                return 0
            fi
        done
    done < <(tmux list-clients -t "$sess" -F '#{client_pid}' 2>/dev/null)
    return 1
}

# activate_window <window-handle>
# Raises/focuses the window identified by a handle previously returned from
# find_terminal_target. No-ops (return 1) if the backend can't be
# determined or the underlying tool fails.
activate_window() {
    local wid="$1"
    [ -n "$wid" ] || return 1
    _ensure_backend_loaded || return 1
    backend_activate_window "$wid"
}

# activate_terminal_target <window-handle> [tab-handle...]
# Brings a target from find_terminal_target to the front: the tab first, so the
# window doesn't come up showing the wrong one and then switch.
activate_terminal_target() {
    local wid="$1" tab="${*:2}"

    if [ -n "$tab" ] && _ensure_terminal_loaded; then
        terminal_activate_tab "$tab"
    fi

    activate_window "$wid"
}

# deliver_plain_notification <icon> <urgency> <summary> <body> <expire-time>
# Posts a notification with no action button and nothing waiting on it. The
# fallback for when no delivery backend can offer click-to-focus, and the
# listener's safety net if its backend fails before posting.
deliver_plain_notification() {
    local icon="$1" urgency="$2" summary="$3" body="$4" expire_time="$5"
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

    # Preferred path: hand delivery off to notify-listener.sh, which posts
    # through a delivery backend that can show a "Focus terminal" action and
    # blocks until it's invoked or the notification closes some other way.
    # Needs the origin pane to refocus later, so it's only viable inside tmux.
    if [ -n "${TMUX_PANE:-}" ] && [ -x "$_NOTIFY_LIB_DIR/notify-listener.sh" ] \
       && _ensure_delivery_loaded; then
        setsid "$_NOTIFY_LIB_DIR/notify-listener.sh" "$TMUX_PANE" "$icon" "$urgency" "$summary" "$body" "$expire_time" \
            </dev/null >/dev/null 2>&1 &
        disown
        return 0
    fi

    deliver_plain_notification "$icon" "$urgency" "$summary" "$body" "$expire_time"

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
