# cc-hook-notify

Desktop notifications for [Claude Code](https://claude.com/claude-code), driven by its
`Stop` and `Notification` hooks. When Claude finishes a turn, is waiting idle for
your next prompt, or needs a permission decision, you get a native desktop
notification — but only if you're not already looking at the pane it came from.
Click the notification to jump straight back to the right tmux pane, terminal
window, and — in a tabbed terminal — terminal tab.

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
- **A terminal backend** — *optional*, and only relevant to terminals with
  tabs. Such a terminal runs every tab in one process behind one window, so
  process ancestry alone resolves to that shared window and can't tell which
  tab you're actually looking at, nor bring the right one forward. A terminal
  backend supplies that missing half. See
  `.claude/hooks/lib/notify-terminal-*.sh`.
  - **Konsole** — needs `gdbus`. Drives Konsole's D-Bus API
    (`org.kde.konsole.Session`/`.Window`) to map a tmux client to the tab
    running it, tell whether that tab is up front, and select it on click.
  - **Everything else** — untabbed terminals need nothing here; other tabbed
    terminals fall back to window-level behaviour, which will notify correctly
    but can leave the click showing the wrong tab. Adding one means
    implementing `terminal_available`, `terminal_find_tab`,
    `terminal_tab_is_current`, and `terminal_activate_tab` in a new
    `notify-terminal-*.sh` (see `notify-terminal-konsole.sh` for the shape) and
    adding its name to `_NOTIFY_TERMINAL_PREFERENCE` in `notify-common.sh`.
- **A D-Bus session bus + a notification daemon.** Needs
  `DBUS_SESSION_BUS_ADDRESS` set and a notification daemon running (most Linux
  desktop environments ship one), advertising the `actions` capability for the
  "Focus terminal" button to appear.
- **A supported delivery backend**, for posting the notification and catching
  the click. Auto-detected by which tooling can actually render an action
  button — independent of the window backend above, since that's a property of
  the notification tooling, not the display server. See
  `.claude/hooks/lib/notify-deliver-*.sh`.
  - **`notify-send`** — preferred. Needs libnotify **0.8+**, for the
    `-A`/`--action`, `--wait` and `--id-fd` flags. It holds the D-Bus
    connection open for the notification's lifetime, so nothing has to watch
    the bus separately.
  - **`gdbus`** — fallback for an older libnotify, whose `notify-send` has no
    `--action` at all. Posts `org.freedesktop.Notifications.Notify` directly
    and watches the session bus with `dbus-monitor` for the resulting
    `ActionInvoked`. Requests a `default` action too, so clicking the
    notification body works as well as the button.
  - **Neither available** — you still get plain notifications, just with no
    button and no click-to-focus.
- **Required binaries on `PATH`:** `jq`, `tmux`, `notify-send`, plus whichever
  window backend's binaries apply (above), plus `gdbus` (and `dbus-monitor`, if
  the `gdbus` delivery backend is the one in use). `gdbus` is also what
  proactively closes the notification when you switch back to the pane manually
  instead of clicking.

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
  (via the detected window backend) *and*, on a tabbed terminal, sits in the
  tab that terminal is displaying (via the detected terminal backend), and
  **suppresses the notification if you're already looking at it** (override
  with `NOTIFY_FORCE=1`).
- Spawns `lib/notify-listener.sh` (detached, via `setsid`), which posts the
  notification through the detected delivery backend with a "Focus terminal"
  action button and blocks until it's acted on. When that happens it refocuses
  the originating tmux pane, its terminal tab, and its terminal window (`tmux
  select-pane` + the terminal backend's tab selection + the window backend's
  activate call). It also polls to proactively close the notification if you
  switch back to the pane manually instead of clicking.
- Expiry depends on urgency. `permission_prompt` notifications need a
  decision, so they're sticky by default — they stay up until you click,
  switch back to the pane, or the listener's safety-net timeout elapses,
  since the whole point is that you might not be looking at the screen when
  they fire. `Stop`/`idle_prompt` notifications are just FYI, so they
  auto-dismiss after a few seconds instead of sitting there needing to be
  cleared. Override either default with `NOTIFY_EXPIRE_TIME`.

## Installation

### Requirements

Make sure the required binaries above are installed, e.g. on Debian/Ubuntu
with X11:

```sh
sudo apt install jq tmux xdotool x11-utils wmctrl libnotify-bin libglib2.0-bin dbus
```

or on KDE Plasma Wayland:

```sh
sudo apt install jq tmux libnotify-bin libglib2.0-bin dbus
cargo install kdotool
```

`dbus` supplies `dbus-monitor`, which the `gdbus` delivery backend needs. If
your `libnotify-bin` is 0.8 or newer (`notify-send --version`), the
`notify-send` backend is used instead and `dbus-monitor` goes unused.

Then run Claude Code from inside a tmux pane, in a supported session (X11,
Xwayland, or KDE Plasma Wayland).

No build step, no dependencies beyond the shell scripts and the system
binaries.

### Install

```sh
./install.py --global   # ~/.claude/hooks: on-stop.sh, on-notification.sh, lib
./install.py            # the current directory's project: ./.claude/hooks
```

The installer lays three symlinks into the destination's `hooks/` directory
— `on-stop.sh`, `on-notification.sh`, and `lib`, each pointing into this
checkout — so the settings file references stable paths that do not depend
on where this repository lives. `./install.py --global --check` verifies
the installed state and changes nothing. The symlinks point at this
checkout, so after moving the repository, re-run the installer to re-point
them. `python3` must be on `PATH`. Applied globally, this fires for every
project you run Claude Code in (from inside a supported tmux session), not
just this repo.

### Registering the hooks

Claude Code fires a hook only when the matching entry exists in a settings
file, and the installer does not write settings files, so registration is
a manual step. Merge the block below into `~/.claude/settings.json` (every
project) or into `<project>/.claude/settings.local.json` (one project),
creating the `hooks` key if it is not there yet and leaving other entries
alone. This repository's `.claude/settings.json` carries the same block
with `${CLAUDE_PROJECT_DIR}` in place of `$HOME`, for a per-project
install that copies the hooks into the project instead of linking them.

```json
{
  "hooks": {
    "Stop": [
      {
        "hooks": [
          { "type": "command", "command": "$HOME/.claude/hooks/on-stop.sh", "async": true }
        ]
      }
    ],
    "Notification": [
      {
        "matcher": "permission_prompt",
        "hooks": [
          { "type": "command", "command": "$HOME/.claude/hooks/on-notification.sh", "args": ["permission_prompt"], "async": true }
        ]
      },
      {
        "matcher": "idle_prompt",
        "hooks": [
          { "type": "command", "command": "$HOME/.claude/hooks/on-notification.sh", "args": ["idle_prompt"], "async": true }
        ]
      }
    ]
  }
}
```

A hook command runs as a shell command line, so `$HOME` resolves at run
time; an absolute path to the same file works the same. Settings are read
when a session starts — restart Claude Code afterwards.

## Configuration

A couple of environment variables tune behavior (see `lib/notify-common.sh`):

- `NOTIFY_FORCE=1` — always send notifications, even when the pane is in
  focus. Useful for testing.
- `NOTIFY_DELIVERY` — force a delivery backend instead of auto-detecting:
  `notify-send` or `gdbus`, or a space-separated preference order. Useful for
  testing the path a different machine would take. A forced backend whose
  tooling is missing falls back to a plain notification rather than silently
  picking the other one.
- `NOTIFY_TERMINAL` — force a terminal backend instead of auto-detecting:
  `konsole`, or a space-separated preference order. A name with no matching
  `notify-terminal-*.sh` (`NOTIFY_TERMINAL=none`, say) turns the tab layer off
  entirely, leaving focus detection and click-to-focus working at window
  granularity.
- `NOTIFY_STATE_DIR` — where per-session "last notified turn" state is
  recorded (default `/tmp/cc-hook-notify/state`).
- `NOTIFY_LISTENER_TIMEOUT` — safety-net timeout in seconds for the
  click-listener process (default `21600`, i.e. 6h).
- `NOTIFY_FOCUS_POLL_INTERVAL` — how often the listener polls for you having
  manually switched back to the pane (default `2` seconds).
- `NOTIFY_EXPIRE_TIME` — how long (ms) a notification stays up before
  auto-expiring, overriding the per-level default for every notification.
  Unset, informational notifications (`Stop`, `idle_prompt`) auto-expire
  after `5000` (5s); `permission_prompt` notifications stay up
  (`0`, never) until acted on, matching `NOTIFY_LISTENER_TIMEOUT` as the
  outer bound.

The first time it sends a notification, this hook also installs a minimal,
hidden `.desktop` file (`cc-hook-notify.desktop`) into
`$XDG_DATA_HOME/applications` (default `~/.local/share/applications`). Some
notification daemons (observed on Plasma 6.7) only persist a notification
into their history if the sender is associated with a real installed
`.desktop` file via the `desktop-entry` hint — without it, notifications
still pop up but vanish once dismissed instead of being recoverable later.

## Testing it manually

You can invoke the hooks directly with a fake payload to see a notification
fire without waiting on a real Claude turn:

```sh
echo '{"session_id":"test","prompt_id":"1","cwd":"'"$PWD"'","last_assistant_message":"hello"}' \
  | NOTIFY_FORCE=1 .claude/hooks/on-stop.sh
```
