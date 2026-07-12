#!/usr/bin/env bash
#
# notify-backend-x11.sh — X11 backend for notify-common.sh's window-backend
# contract (backend_focused_window_pid, backend_list_window_pids,
# backend_activate_window). Sourced by notify-common.sh, not executed
# directly. Window handles are wmctrl's hex window ids.

# backend_focused_window_pid
# Echoes the PID owning the X11-focused window, or nothing (return 1) if it
# can't be determined.
backend_focused_window_pid() {
    command -v xdotool >/dev/null 2>&1 || return 1
    command -v xprop   >/dev/null 2>&1 || return 1

    local aw active_pid
    aw=$(xdotool getactivewindow 2>/dev/null) || return 1
    [ -n "$aw" ] || return 1
    active_pid=$(xprop -id "$aw" _NET_WM_PID 2>/dev/null | grep -o '[0-9]*$')
    [ -n "$active_pid" ] || return 1

    echo "$active_pid"
}

# backend_list_window_pids
# Echoes "<window-id> <pid>" pairs, one per line, for all top-level X11
# windows.
backend_list_window_pids() {
    command -v wmctrl >/dev/null 2>&1 || return 1
    wmctrl -lp 2>/dev/null | awk '{print $1, $3}'
}

# backend_activate_window <window-id>
backend_activate_window() {
    local wid="$1"
    [ -n "$wid" ] || return 1
    command -v xdotool >/dev/null 2>&1 || return 1
    xdotool windowactivate --sync "$wid" >/dev/null 2>&1
}
