# cc-hook-notify

Desktop notifications for [Claude Code](https://claude.com/claude-code), driven by its
`Stop` and `Notification` hooks. When Claude finishes a turn, is waiting idle for
your next prompt, or needs a permission decision, you get a native desktop
notification — but only if you're not already looking at the pane it came from.
Click the notification to jump straight back to the right tmux pane and terminal
window.

## Requirements — read this first

This only works in specific environments. If your setup isn't one of the
supported window backends below, the hooks silently no-op (fail open, i.e.
they'll just always send the notification, and click-to-focus won't raise
the terminal window) rather than error, so it's easy to install this and not
realize it isn't doing everything you'd expect.

- **A supported window backend**, for focus detection (suppressing
  notifications when you're already looking at the pane) and window
  activation (click-to-focus). Backend is auto-detected from the session
  environment; see `.claude/hooks/lib/notify-backend-*.sh`.
  - **X11** — needs `xdotool`, `xprop`, and `wmctrl` on `PATH`. Also covers
    Xwayland with those tools bridged (untested).
  - **KDE Plasma, Wayland** — needs [`kdotool`](https://github.com/jinliu/kdotool)
    on `PATH` (`cargo install kdotool`; KDE Plasma 6 only). Drives KWin's
    scripting API over D-Bus in place of `xdotool`/`xprop`/`wmctrl`.
  - **Everything else** (GNOME, Sway, Hyprland, other/unknown Wayland
    compositors) — not implemented yet. There's no cross-compositor Wayland
    API for this; each one needs its own backend (GNOME in particular has no
    solution without a third-party Shell extension). Adding one means
    implementing `backend_focused_window_pid`, `backend_list_window_pids`,
    and `backend_activate_window` in a new `notify-backend-*.sh` (see
    `notify-backend-kde-wayland.sh` for the shape) and wiring it into
    `_detect_backend`/`_ensure_backend_loaded` in `notify-common.sh`.
- **tmux.** Claude Code must be running inside a tmux pane. Focus detection
  checks whether your tmux pane/window is the active one *and* whether the
  tmux client's terminal is the window-backend-focused window, by walking
  process ancestry from the focused window's PID up to the tmux client. No
  tmux, no focus gating.
- **A D-Bus session bus + a notification daemon.** Notifications are delivered
  via `org.freedesktop.Notifications` (raw `gdbus` call, with a `notify-send`
  fallback). Needs `DBUS_SESSION_BUS_ADDRESS` set and a notification daemon
  running (most Linux desktop environments ship one).
- **Required binaries on `PATH`:** `jq`, `tmux`, `gdbus`, `dbus-monitor`, plus
  whichever window backend's binaries apply (above). Click-to-focus
  additionally needs `gdbus` + `dbus-monitor` to listen for the click; if
  either is missing you still get the notification, just without the click
  action.

In short: this is built for **Linux + (X11, Xwayland, or KDE Plasma Wayland)
+ tmux**. It is not going to help you on macOS, GNOME/Sway/Hyprland/other
Wayland compositors (yet), or if you run Claude Code outside tmux.

## What it does

Two hooks are wired up in `.claude/settings.json`:

- **`Stop`** (`on-stop.sh`) — fires once per turn when Claude finishes
  responding. Sends a "Claude finished — `<project>`" notification with a
  snippet of the last assistant message, then records the turn so a
  subsequent `idle_prompt` notification for the same turn doesn't duplicate
  it.
- **`Notification`** (`on-notification.sh`) — handles two matchers:
  - `permission_prompt`: Claude is blocked waiting on a tool-approval
    decision. Always notified — this is a genuinely new, high-urgency signal.
  - `idle_prompt`: Claude is idle waiting for your next prompt. Suppressed if
    `on-stop.sh` already notified for this exact turn.

All delivery goes through `lib/notify-common.sh`, which:

- Checks whether the originating tmux pane is currently the focused window
  (via the detected window backend), and **suppresses the notification if
  you're already looking at it** (override with `NOTIFY_FORCE=1`).
- Sends the notification over D-Bus with a "Focus terminal" default click
  action.
- Spawns `lib/notify-listener.sh` (detached, via `setsid`) to watch for that
  click and, when it happens, refocus the originating tmux pane and its
  terminal window (`tmux select-pane` + the window backend's activate call).
  It also polls to proactively close the notification if you switch back to
  the pane manually instead of clicking.

## Installation

This lives entirely under `.claude/` so it works with Claude Code's project
hook mechanism without any separate install step:

1. Copy `.claude/hooks/` and the `hooks` section of `.claude/settings.json`
   into your project (or clone/merge this whole repo if you want it
   standalone).
2. Make sure the required binaries above are installed, e.g. on Debian/Ubuntu
   with X11:

   ```sh
   sudo apt install jq tmux xdotool x11-utils wmctrl libglib2.0-bin dbus
   ```

   or on KDE Plasma Wayland:

   ```sh
   sudo apt install jq tmux libglib2.0-bin dbus
   cargo install kdotool
   ```

3. Run Claude Code from inside a tmux pane, in a supported session (X11,
   Xwayland, or KDE Plasma Wayland).

That's it — no build step, no dependencies beyond the shell scripts and the
system binaries.

## Configuration

A couple of environment variables tune behavior (see `lib/notify-common.sh`):

- `NOTIFY_FORCE=1` — always send notifications, even when the pane is in
  focus. Useful for testing.
- `NOTIFY_STATE_DIR` — where per-session "last notified turn" state is
  recorded (default `/tmp/cc-hook-notify/state`).
- `NOTIFY_LISTENER_TIMEOUT` — safety-net timeout in seconds for the
  click-listener process (default `21600`, i.e. 6h).
- `NOTIFY_FOCUS_POLL_INTERVAL` — how often the listener polls for you having
  manually switched back to the pane (default `2` seconds).

## Testing it manually

You can invoke the hooks directly with a fake payload to see a notification
fire without waiting on a real Claude turn:

```sh
echo '{"session_id":"test","prompt_id":"1","cwd":"'"$PWD"'","last_assistant_message":"hello"}' \
  | NOTIFY_FORCE=1 .claude/hooks/on-stop.sh
```
