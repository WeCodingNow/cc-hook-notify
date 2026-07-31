#!/usr/bin/env bash
#
# notify-terminal-konsole.sh — Konsole backend for notify-common.sh's terminal
# contract (terminal_available, terminal_find_tab, terminal_tab_is_current,
# terminal_activate_tab). Sourced by notify-common.sh, not executed directly.
#
# Konsole runs every tab of a window in one process behind one top-level
# window, so the window backend's PID-to-window mapping can't tell tabs apart.
# Konsole's D-Bus API can: each tab is a /Sessions/<id> object whose
# processId() is the shell the tab started, and each /Windows/<n> object knows
# which of those tabs it owns and which one is in front.
#
# Tabs are located from a live PID rather than from the KONSOLE_DBUS_* variables
# the shell inherits: tmux doesn't refresh those, so every pane sees whatever
# the tmux server was started with, which names a different tab (often a
# long-closed one) than the pane is actually running in.
#
# Tab handles are "<bus-name> <session-id> <window-object-path>". They're opaque
# to callers; only this file parses them.
#
# The window object path identifies a window to Konsole but not to the window
# backend: Konsole exposes no X11/KWin window id, so when one Konsole process
# drives several windows the window backend has only the shared process id to go
# on and may raise the wrong one. The tab still comes to the front of whichever
# window owns it.

_KONSOLE_IFACE_SESSION="org.kde.konsole.Session"
_KONSOLE_IFACE_WINDOW="org.kde.konsole.Window"

# _konsole_call <bus-name> <object-path> <method> [args...]
# Echoes gdbus's raw GVariant reply, e.g. "(1285381,)".
_konsole_call() {
    local svc="$1" path="$2" method="$3"
    shift 3
    gdbus call --session --dest "$svc" --object-path "$path" \
        --method "$method" -- "$@" 2>/dev/null
}

# _konsole_first_int <gvariant-reply>
# Echoes the first run of digits in a reply, i.e. the value of a single-int
# tuple like "(1285381,)".
_konsole_first_int() {
    local s="${1#*(}"
    s="${s#"${s%%[0-9]*}"}"
    s="${s%%[!0-9]*}"
    [ -n "$s" ] || return 1
    printf '%s\n' "$s"
}

# _konsole_services
# Echoes the well-known bus name of every running Konsole, one per line. The
# name embeds the process id ("org.kde.konsole-717632"), which is all the
# identification needed — no introspection required to tell two Konsoles apart.
_konsole_services() {
    gdbus call --session --dest org.freedesktop.DBus \
        --object-path /org/freedesktop/DBus \
        --method org.freedesktop.DBus.ListNames 2>/dev/null \
        | grep -o 'org\.kde\.konsole-[0-9]\+' \
        | sort -u
}

# _konsole_children <bus-name> <object-path>
# Echoes the names of <object-path>'s child nodes, one per line — the tab ids
# under /Sessions, or the window numbers under /Windows.
_konsole_children() {
    local svc="$1" path="$2"
    gdbus introspect --session --dest "$svc" --object-path "$path" --xml 2>/dev/null \
        | grep -o '<node name="[^"]*"' \
        | sed 's/.*name="//;s/"$//'
}

# _konsole_window_of <bus-name> <session-id>
# Echoes the object path of the window owning the given tab.
_konsole_window_of() {
    local svc="$1" sid="$2" win reply
    while read -r win; do
        [ -n "$win" ] || continue
        reply=$(_konsole_call "$svc" "/Windows/$win" "$_KONSOLE_IFACE_WINDOW.sessionList") || continue
        # reply looks like "(['1', '2', '3'],)"; the quotes around each id keep
        # '3' from matching inside '13'.
        case "$reply" in
            *"'$sid'"*) printf '/Windows/%s\n' "$win"; return 0 ;;
        esac
    done < <(_konsole_children "$svc" /Windows)
    return 1
}

# terminal_available
terminal_available() {
    command -v gdbus >/dev/null 2>&1 || return 1
    [ -n "$(_konsole_services)" ]
}

# terminal_find_tab <pid>
# Echoes the handle of the tab <pid> is running in, or nothing (return 1) if
# no Konsole owns it — which is the normal answer when the pane lives in some
# other terminal.
terminal_find_tab() {
    local pid="$1" svc sid reply shell_pid win
    [ -n "$pid" ] || return 1

    while read -r svc; do
        [ -n "$svc" ] || continue
        while read -r sid; do
            [ -n "$sid" ] || continue
            reply=$(_konsole_call "$svc" "/Sessions/$sid" "$_KONSOLE_IFACE_SESSION.processId") || continue
            shell_pid=$(_konsole_first_int "$reply") || continue
            is_ancestor "$shell_pid" "$pid" || continue

            win=$(_konsole_window_of "$svc" "$sid") || return 1
            printf '%s %s %s\n' "$svc" "$sid" "$win"
            return 0
        done < <(_konsole_children "$svc" /Sessions)
    done < <(_konsole_services)

    return 1
}

# terminal_tab_is_current <handle>
# True if the tab is the one its window is currently displaying.
terminal_tab_is_current() {
    local svc sid win reply current
    read -r svc sid win <<<"$1"
    [ -n "$svc" ] && [ -n "$sid" ] && [ -n "$win" ] || return 1

    reply=$(_konsole_call "$svc" "$win" "$_KONSOLE_IFACE_WINDOW.currentSession") || return 1
    current=$(_konsole_first_int "$reply") || return 1
    [ "$current" = "$sid" ]
}

# terminal_activate_tab <handle>
# Brings the tab to the front of its window.
terminal_activate_tab() {
    local svc sid win
    read -r svc sid win <<<"$1"
    [ -n "$svc" ] && [ -n "$sid" ] && [ -n "$win" ] || return 1

    _konsole_call "$svc" "$win" "$_KONSOLE_IFACE_WINDOW.setCurrentSession" "$sid" >/dev/null || return 1
}
