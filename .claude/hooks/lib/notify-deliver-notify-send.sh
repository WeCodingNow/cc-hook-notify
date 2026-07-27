#!/usr/bin/env bash
#
# notify-deliver-notify-send.sh — libnotify delivery backend for
# notify-common.sh's delivery contract (delivery_available,
# delivery_notify_and_wait). Sourced by notify-common.sh, not executed
# directly.
#
# notify-send owns the D-Bus connection for the notification's whole lifetime
# here: --action asks the server to render a button and prints the invoked
# action's id on stdout, and --wait blocks until the notification closes. Those
# flags need libnotify 0.8+, which is what delivery_available probes for.

# delivery_available
delivery_available() {
    command -v notify-send >/dev/null 2>&1 || return 1
    notify-send --help 2>&1 | grep -q -- '--action'
}

# delivery_notify_and_wait <icon> <urgency> <summary> <body> <expire-time> <id-file> <action-file>
# Runs in a background subshell the listener may kill, so notify-send is
# backgrounded and reaped through a TERM trap rather than run in the
# foreground — killing the subshell alone would leave it waiting.
delivery_notify_and_wait() {
    local icon="$1" urgency="$2" summary="$3" body="$4" expire_time="$5" \
          id_file="$6" action_file="$7" send_pid
    local desktop_entry_args=()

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
    send_pid=$!

    trap 'kill "$send_pid" >/dev/null 2>&1' TERM INT
    wait "$send_pid" 2>/dev/null
    return 0
}
