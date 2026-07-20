#!/usr/bin/env bash
#
# notify-listener.sh <tmux-pane-id> <icon> <urgency> <summary> [body] [expire-time]
#
# Spawned detached (setsid + disowned) by notify-common.sh's send_notification.
# Drives notify-send's own action/wait support (-A/--wait/--id-fd) to display
# a "Focus terminal" action button and block until the notification closes,
# then refocuses the origin tmux pane + terminal window if that action was
# invoked. Also polls whether the origin pane regains focus on its own (user
# switched back manually instead of clicking) and proactively closes the
# notification in that case, via the id captured through --id-fd.
#
# Earlier versions of this hook drove a raw D-Bus Notify call and parsed
# dbus-monitor output for ActionInvoked directly. That never delivered a
# click signal on Plasma 6.7 (KDE bug 314357 — notification action buttons /
# clicks don't fire at all in some Plasma configurations), even though the
# same daemon reports 'actions' as a supported capability. Going through
# notify-send's own -A/--wait, instead of a hand-rolled Notify call, was
# confirmed to work end-to-end on the same system, so that's the supported
# path now.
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

work_dir="$(mktemp -d)"
id_file="$work_dir/id"
action_file="$work_dir/action"

notify_pid=""
watchdog_pid=""
focus_poll_pid=""
cleanup() {
    [ -n "$notify_pid" ] && kill "$notify_pid" >/dev/null 2>&1
    [ -n "$watchdog_pid" ] && kill "$watchdog_pid" >/dev/null 2>&1
    [ -n "$focus_poll_pid" ] && kill "$focus_poll_pid" >/dev/null 2>&1
    rm -rf "$work_dir"
}
trap cleanup EXIT

desktop_entry_args=()
if _ensure_desktop_entry_installed; then
    desktop_entry_args=(--hint="string:desktop-entry:$_NOTIFY_DESKTOP_ENTRY_ID")
fi

notify-send \
    --app-name="$APP_NAME" \
    --urgency="$urgency" \
    --icon="$icon" \
    --category="im" \
    "${desktop_entry_args[@]}" \
    --expire-time="$expire_time" \
    --id-fd=3 3>"$id_file" \
    --action="focus=Focus terminal" \
    --wait \
    -- "$summary" "$body" \
    > "$action_file" 2>/dev/null &
notify_pid=$!

( sleep "$LISTENER_TIMEOUT"; kill "$notify_pid" >/dev/null 2>&1 ) &
watchdog_pid=$!

# Wait briefly for notify-send to have written the notification id before
# starting the focus poll — it needs the id to close the notification early.
notif_id=""
for _ in $(seq 1 50); do
    [ -s "$id_file" ] && { notif_id="$(tr -d '[:space:]' <"$id_file")"; break; }
    kill -0 "$notify_pid" >/dev/null 2>&1 || break
    sleep 0.1
done

if [ -n "$notif_id" ]; then
    ( while sleep "${NOTIFY_FOCUS_POLL_INTERVAL:-2}"; do
          kill -0 "$notify_pid" >/dev/null 2>&1 || break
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
    local pane="$1" sess wid
    sess=$(tmux display-message -p -t "$pane" '#{session_name}' 2>/dev/null) || return 0

    tmux select-window -t "$pane" 2>/dev/null
    tmux select-pane -t "$pane" 2>/dev/null

    wid="$(find_terminal_window "$sess")"
    [ -n "$wid" ] && activate_window "$wid"
    return 0
}

wait "$notify_pid" 2>/dev/null
notify_pid=""

if [ "$(cat "$action_file" 2>/dev/null)" = "focus" ]; then
    refocus_pane "$pane_id"
fi
