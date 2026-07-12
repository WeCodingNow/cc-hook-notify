#!/usr/bin/env bash
#
# notify-listener.sh <notification-id> <tmux-pane-id>
#
# Spawned detached (setsid + disowned) by notify-common.sh's send_notification
# right after a notification is sent via a raw D-Bus Notify call. Watches for
# that notification's ActionInvoked signal and, if seen, refocuses the tmux
# pane + terminal window it came from. Also polls whether the origin pane
# regains focus on its own (user switched back manually instead of clicking)
# and closes the notification proactively in that case. Exits on
# NotificationClosed (dismissed, expired, clicked, or closed by our own focus
# poll — all close the notification) or after LISTENER_TIMEOUT seconds,
# whichever comes first.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=notify-common.sh
source "$SCRIPT_DIR/notify-common.sh"

notif_id="${1:?notification id required}"
pane_id="${2:?tmux pane id required}"

# dbus-monitor is backgrounded directly (not via `timeout | ...` process
# substitution — that left dbus-monitor orphaned and running because bash's
# `exit` blocks waiting to reap a still-live process-substitution child,
# hanging this script indefinitely). We track its real pid and kill it
# ourselves on any exit path, plus a watchdog as the LISTENER_TIMEOUT safety net.
fifo_dir="$(mktemp -d)"
fifo="$fifo_dir/dbus.fifo"
mkfifo "$fifo"

dbus_pid=""
watchdog_pid=""
focus_poll_pid=""
cleanup() {
    [ -n "$dbus_pid" ] && kill "$dbus_pid" >/dev/null 2>&1
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1
    [ -n "$focus_poll_pid" ] && kill "$focus_poll_pid" >/dev/null 2>&1
    rm -rf "$fifo_dir"
}
trap cleanup EXIT

dbus-monitor --session "interface='org.freedesktop.Notifications'" > "$fifo" 2>/dev/null &
dbus_pid=$!

( sleep "$LISTENER_TIMEOUT"; kill "$dbus_pid" >/dev/null 2>&1 ) &
watchdog_pid=$!

# If the user manually switches back to the origin pane instead of clicking
# the notification (e.g. they answer a permission prompt straight from the
# keyboard), the notification is left dangling on screen. Poll for that pane
# regaining focus and proactively close it — closing it here fires
# NotificationClosed, which the main read loop below picks up as its normal
# exit path, so cleanup stays in one place.
( while sleep "${NOTIFY_FOCUS_POLL_INTERVAL:-2}"; do
      if pane_in_focus "$pane_id"; then
          gdbus call --session --dest org.freedesktop.Notifications \
              --object-path /org/freedesktop/Notifications \
              --method org.freedesktop.Notifications.CloseNotification -- \
              "$notif_id" >/dev/null 2>&1
          break
      fi
  done ) &
focus_poll_pid=$!

refocus_pane() {
    local pane="$1" sess wid
    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 0

    tmux select-window -t "$pane" 2>/dev/null
    tmux select-pane -t "$pane" 2>/dev/null

    command -v wmctrl  >/dev/null 2>&1 || return 0
    command -v xdotool >/dev/null 2>&1 || return 0

    wid="$(find_terminal_window "$sess")"
    [ -n "$wid" ] && xdotool windowactivate --sync "$wid" >/dev/null 2>&1
    return 0
}

state=""
while IFS= read -r line; do
    if [[ "$line" == signal*member=ActionInvoked ]]; then
        state="action"
        continue
    elif [[ "$line" == signal*member=NotificationClosed ]]; then
        state="closed"
        continue
    elif [[ "$line" == "method call"* || "$line" == "signal "* ]]; then
        state=""
        continue
    fi

    if [ -n "$state" ] && [[ "$line" == *"uint32 "* ]]; then
        id="${line#*uint32 }"
        id="${id%%[!0-9]*}"
        if [ "$id" = "$notif_id" ]; then
            if [ "$state" = "action" ]; then
                refocus_pane "$pane_id"
            else
                exit 0
            fi
        fi
        state=""
    fi
done < "$fifo"
