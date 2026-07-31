#!/usr/bin/env bash
#
# notify-listener.sh <tmux-pane-id> <icon> <urgency> <summary> [body] [expire-time]
#
# Spawned detached (setsid + disowned) by notify-common.sh's send_notification.
# Posts the notification through whichever notify-deliver-*.sh backend
# _ensure_delivery_loaded resolves to, blocks until the user acts on it or it
# closes some other way, then refocuses the origin tmux pane and brings its
# terminal window — and, on a tabbed terminal, its tab — to the front if an
# action was invoked. Also polls whether the origin pane regains focus on
# its own (user switched back manually instead of clicking) and proactively
# closes the notification in that case, via the id the backend reports.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=notify-common.sh
source "$SCRIPT_DIR/notify-common.sh"

pane_id="${1:?tmux pane id required}"
icon="${2:?icon required}"
urgency="${3:?urgency required}"
summary="${4:?summary required}"
body="${5:-}"
expire_time="${6:-0}"

if ! _ensure_delivery_loaded; then
    deliver_plain_notification "$icon" "$urgency" "$summary" "$body" "$expire_time"
    exit 0
fi

work_dir="$(mktemp -d)"
id_file="$work_dir/id"
action_file="$work_dir/action"
: > "$id_file"
: > "$action_file"

deliver_pid=""
watchdog_pid=""
focus_poll_pid=""
cleanup() {
    [ -n "$deliver_pid" ] && kill "$deliver_pid" >/dev/null 2>&1
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1
    [ -n "$focus_poll_pid" ] && kill "$focus_poll_pid" >/dev/null 2>&1
    rm -rf "$work_dir"
}
trap cleanup EXIT

# Backgrounded in a subshell so the EXIT/TERM traps a backend installs to reap
# its own children belong to that subshell rather than to this script.
( delivery_notify_and_wait "$icon" "$urgency" "$summary" "$body" "$expire_time" \
      "$id_file" "$action_file" ) &
deliver_pid=$!

( sleep "$LISTENER_TIMEOUT"; kill "$deliver_pid" >/dev/null 2>&1 ) &
watchdog_pid=$!

# Wait briefly for the backend to have reported the notification id before
# starting the focus poll — it needs the id to close the notification early.
notif_id=""
for _ in $(seq 1 50); do
    [ -s "$id_file" ] && { notif_id="$(tr -d '[:space:]' <"$id_file")"; break; }
    kill -0 "$deliver_pid" >/dev/null 2>&1 || break
    sleep 0.1
done

if [ -n "$notif_id" ]; then
    ( while sleep "${NOTIFY_FOCUS_POLL_INTERVAL:-2}"; do
          kill -0 "$deliver_pid" >/dev/null 2>&1 || break
          if pane_in_focus "$pane_id"; then
              gdbus call --session --dest org.freedesktop.Notifications \
                  --object-path /org/freedesktop/Notifications \
                  --method org.freedesktop.Notifications.CloseNotification -- \
                  "$notif_id" >/dev/null 2>&1
              break
          fi
      done ) &
    focus_poll_pid=$!
fi

refocus_pane() {
    local pane="$1" sess target wid tab
    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 0

    tmux select-window -t "$pane" 2>/dev/null
    tmux select-pane -t "$pane" 2>/dev/null

    target="$(find_terminal_target "$sess")" || return 0
    read -r wid tab <<<"$target"
    [ -n "$wid" ] && activate_terminal_target "$wid" "$tab"
    return 0
}

wait "$deliver_pid" 2>/dev/null
deliver_rc=$?
deliver_pid=""

# The backend failed before posting, so nothing reached the screen — notify
# without the action button rather than swallowing the notification entirely.
if [ "$deliver_rc" -ne 0 ] && [ ! -s "$id_file" ]; then
    deliver_plain_notification "$icon" "$urgency" "$summary" "$body" "$expire_time"
    exit 0
fi

# Any action id in the file means the user acted on the notification: the
# backends request only actions that mean "take me back to that pane". An empty
# file means it was dismissed, expired, or closed by the focus poll above.
if [ -n "$(tr -d '[:space:]' <"$action_file" 2>/dev/null)" ]; then
    refocus_pane "$pane_id"
fi
