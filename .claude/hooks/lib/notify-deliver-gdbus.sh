#!/usr/bin/env bash
#
# notify-deliver-gdbus.sh — raw D-Bus delivery backend for notify-common.sh's
# delivery contract (delivery_available, delivery_notify_and_wait). Sourced by
# notify-common.sh, not executed directly.
#
# Posts org.freedesktop.Notifications.Notify with gdbus and watches the session
# bus with dbus-monitor for the resulting ActionInvoked. The server broadcasts
# ActionInvoked/NotificationClosed with no destination, so a monitor observes
# them even though the one-shot gdbus call has already exited — nothing has to
# hold a connection open for the notification's lifetime. That's what makes this
# backend work with a notify-send too old to have --action/--wait of its own.
#
# Two actions are requested: "focus", which the server renders as a button, and
# "default", the convention for "the notification body itself was clicked".
# Either one means refocus.

# delivery_available
delivery_available() {
    command -v gdbus       >/dev/null 2>&1 || return 1
    command -v dbus-monitor >/dev/null 2>&1
}

# _gvariant_string <text>
# Prints <text> as a GVariant string literal for gdbus's command line. gdbus
# parses each argument as GVariant text and only falls back to treating it
# literally when that fails, so text which happens to parse — anything already
# wrapped in quotes, for one — arrives stripped unless it's quoted here.
_gvariant_string() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    printf '"%s"' "$s"
}

# Teardown state is global rather than local to delivery_notify_and_wait: the
# EXIT trap runs after that function has already returned, when its locals are
# out of scope. Safe to keep at global scope because each notification is
# delivered from its own subshell.
_NOTIFY_GDBUS_MON_PID=""
_NOTIFY_GDBUS_WORK_DIR=""

_gdbus_delivery_cleanup() {
    [ -n "$_NOTIFY_GDBUS_MON_PID" ] && kill "$_NOTIFY_GDBUS_MON_PID" >/dev/null 2>&1
    [ -n "$_NOTIFY_GDBUS_WORK_DIR" ] && rm -rf "$_NOTIFY_GDBUS_WORK_DIR"
    return 0
}

# delivery_notify_and_wait <icon> <urgency> <summary> <body> <expire-time> <id-file> <action-file>
# Runs in a background subshell the listener may kill, so dbus-monitor is
# tracked and torn down through the traps below on every exit path.
delivery_notify_and_wait() {
    local icon="$1" urgency="$2" summary="$3" body="$4" expire_time="$5" \
          id_file="$6" action_file="$7"
    local urgency_byte=1 hints fifo mon_fd reply notif_id \
          line state="" id action i

    [ "$urgency" = "critical" ] && urgency_byte=2

    hints="{'urgency': <byte $urgency_byte>, 'category': <'im'>"
    if _ensure_desktop_entry_installed; then
        hints+=", 'desktop-entry': <'$_NOTIFY_DESKTOP_ENTRY_ID'>"
    fi
    hints+="}"

    _NOTIFY_GDBUS_WORK_DIR="$(mktemp -d)" || return 1
    fifo="$_NOTIFY_GDBUS_WORK_DIR/dbus.fifo"

    trap '_gdbus_delivery_cleanup' EXIT
    trap '_gdbus_delivery_cleanup; exit 143' TERM INT

    mkfifo "$fifo" || return 1

    dbus-monitor --session "interface='org.freedesktop.Notifications'" > "$fifo" 2>/dev/null &
    _NOTIFY_GDBUS_MON_PID=$!
    # Opening the read end releases dbus-monitor, which blocks on opening the
    # write end until a reader shows up.
    exec {mon_fd}<"$fifo"

    # dbus-monitor gives no ready signal, and a match rule installed after the
    # notification is posted could miss an immediate click. GetServerInformation
    # matches the same interface filter, so the monitor's first output proves the
    # rule is live; retry until it shows up. Its remaining lines are left in the
    # stream for the parse loop below, which ignores non-signal traffic. Posting
    # goes ahead even if the probe never lands — a notification the user can see
    # but not click beats no notification at all.
    for i in $(seq 1 40); do
        kill -0 "$_NOTIFY_GDBUS_MON_PID" >/dev/null 2>&1 || break
        gdbus call --session --dest org.freedesktop.Notifications \
            --object-path /org/freedesktop/Notifications \
            --method org.freedesktop.Notifications.GetServerInformation \
            >/dev/null 2>&1
        if read -r -t 0.2 line <&"$mon_fd"; then
            break
        fi
    done

    reply=$(gdbus call --session --dest org.freedesktop.Notifications \
        --object-path /org/freedesktop/Notifications \
        --method org.freedesktop.Notifications.Notify -- \
        "$(_gvariant_string "$APP_NAME")" \
        0 \
        "$(_gvariant_string "$icon")" \
        "$(_gvariant_string "$summary")" \
        "$(_gvariant_string "$body")" \
        "['default', '', 'focus', 'Focus terminal']" \
        "$hints" \
        "$expire_time" 2>/dev/null) || return 1

    # reply looks like "(uint32 36,)" — strip through "uint32 " first so the
    # "32" inside the type name can't be mistaken for the id.
    case "$reply" in *uint32*) ;; *) return 1 ;; esac
    notif_id="${reply#*uint32 }"
    notif_id="${notif_id%%[!0-9]*}"
    [ -n "$notif_id" ] || return 1
    printf '%s\n' "$notif_id" > "$id_file"

    # dbus-monitor renders each signal as a header line followed by indented
    # argument lines, e.g.
    #   signal time=… path=/org/freedesktop/Notifications; interface=…; member=ActionInvoked
    #      uint32 16
    #      string "default"
    # so the header arms $state and the argument lines are read against it.
    while IFS= read -r line <&"$mon_fd"; do
        case "$line" in
            signal*member=ActionInvoked)      state="action"; continue ;;
            signal*member=NotificationClosed) state="closed"; continue ;;
            "signal "*|"method call"*|"method return"*|"error "*) state=""; continue ;;
        esac

        [ -n "$state" ] || continue
        case "$line" in *"uint32 "*) ;; *) continue ;; esac

        id="${line#*uint32 }"
        id="${id%%[!0-9]*}"
        if [ "$id" != "$notif_id" ]; then
            state=""
            continue
        fi

        if [ "$state" = "action" ]; then
            # The id is followed by `string "<action-id>"`.
            action=""
            if IFS= read -r line <&"$mon_fd"; then
                action="${line#*string \"}"
                action="${action%\"*}"
            fi
            [ -n "$action" ] || action="focus"
            printf '%s\n' "$action" > "$action_file"
        fi
        return 0
    done

    return 0
}
