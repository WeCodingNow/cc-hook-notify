#!/usr/bin/env bash
#
# notify-backend-kde-wayland.sh — KDE Plasma (Wayland) backend for
# notify-common.sh's window-backend contract (backend_focused_window_pid,
# backend_list_window_pids, backend_activate_window). Sourced by
# notify-common.sh, not executed directly.
#
# Built on kdotool (https://github.com/jinliu/kdotool), which drives KWin's
# scripting API over D-Bus. Window handles are kdotool's KWin-internal
# window ids, e.g. "{5c671d77-ac6f-458f-97bd-9916d6529045}".

# backend_focused_window_pid
# Echoes the PID owning the currently active KWin window, or nothing
# (return 1) if it can't be determined.
backend_focused_window_pid() {
    command -v kdotool >/dev/null 2>&1 || return 1

    local pid
    pid=$(kdotool getactivewindow getwindowpid 2>/dev/null) || return 1
    [ -n "$pid" ] || return 1

    echo "$pid"
}

# backend_list_window_pids
# Echoes "<window-id> <pid>" pairs, one per line, for all top-level KWin
# windows.
#
# Both id and pid lists come from a single kdotool invocation (one KWin
# script run, iterating the same window list twice) so the two halves of
# the output stay pointwise-paired even if the window stack changes between
# separate invocations.
backend_list_window_pids() {
    command -v kdotool >/dev/null 2>&1 || return 1

    local out
    out=$(kdotool search '.*' getwindowid %@ getwindowpid %@ 2>/dev/null) || return 1
    [ -n "$out" ] || return 0

    local lines n half i
    mapfile -t lines <<<"$out"
    n=${#lines[@]}
    [ $(( n % 2 )) -eq 0 ] || return 1
    half=$(( n / 2 ))

    for (( i = 0; i < half; i++ )); do
        echo "${lines[i]} ${lines[i + half]}"
    done
}

# backend_activate_window <window-id>
backend_activate_window() {
    local wid="$1"
    [ -n "$wid" ] || return 1
    command -v kdotool >/dev/null 2>&1 || return 1
    kdotool windowactivate "$wid" >/dev/null 2>&1
}
