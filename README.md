# cc-hook-notify

Desktop notifications for [Claude Code](https://claude.com/claude-code), driven by its
`Stop` and `Notification` hooks. When Claude finishes a turn, is waiting idle for
your next prompt, or needs a permission decision, you get a native desktop
notification — but only if you're not already looking at the pane it came from.
Click the notification to jump straight back to the right tmux pane and terminal
window.

## Requirements — read this first

This only works in one specific environment. If your setup doesn't match, the
hooks will silently no-op (fail open, i.e. they'll just always send the
notification) rather than error, so it's easy to install this and not realize
it isn't doing what you expect.

- **X11, not Wayland.** Focus detection and window activation shell out to
  `xdotool`, `xprop`, and `wmctrl`, which only work against an X11 window
  manager (or Xwayland with those tools bridged — untested). Under a native
  Wayland compositor this won't work.
- **tmux.** Claude Code must be running inside a tmux pane. Focus detection
  checks whether your tmux pane/window is the active one *and* whether the
  tmux client's terminal is the X11-focused window, by walking process
  ancestry from the active window's PID up to the tmux client. No tmux, no
  focus gating.
- **A D-Bus session bus + a notification daemon.** Notifications are delivered
  via `org.freedesktop.Notifications` (raw `gdbus` call, with a `notify-send`
  fallback). Needs `DBUS_SESSION_BUS_ADDRESS` set and a notification daemon
  running (most Linux desktop environments ship one).
- **Required binaries on `PATH`:** `jq`, `tmux`, `xdotool`, `xprop`, `wmctrl`,
  `gdbus`, `dbus-monitor`. Click-to-focus additionally needs `gdbus` +
  `dbus-monitor` to listen for the click; if either is missing you still get
  the notification, just without the click action.

In short: this is built for **Linux + X11 (or XWayland) + tmux**. It is not
going to help you on macOS, Wayland-only setups, or if you run Claude Code
outside tmux.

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

- Checks whether the originating tmux pane is currently the X11-focused
  window, and **suppresses the notification if you're already looking at
  it** (override with `NOTIFY_FORCE=1`).
- Sends the notification over D-Bus with a "Focus terminal" default click
  action.
- Spawns `lib/notify-listener.sh` (detached, via `setsid`) to watch for that
  click and, when it happens, refocus the originating tmux pane and its
  terminal window (`tmux select-pane` + `xdotool windowactivate`). It also
  polls to proactively close the notification if you switch back to the pane
  manually instead of clicking.

## Installation

This lives entirely under `.claude/` so it works with Claude Code's project
hook mechanism without any separate install step:

1. Copy `.claude/hooks/` and the `hooks` section of `.claude/settings.json`
   into your project (or clone/merge this whole repo if you want it
   standalone).
2. Make sure the required binaries above are installed, e.g. on Debian/Ubuntu:

   ```sh
   sudo apt install jq tmux xdotool x11-utils wmctrl libglib2.0-bin dbus
   ```

3. Run Claude Code from inside a tmux pane, in an X11 session.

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
