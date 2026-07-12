#!/usr/bin/env bash
#
# install.sh — installs the notify Stop/Notification hooks globally.
#
# 1. Symlinks .claude/hooks/{on-stop.sh,on-notification.sh,lib} to stable
#    locations under ~/.claude/hooks/, so settings.json references paths that
#    don't depend on where this repo happens to live (or whose home
#    directory it was cloned under).
# 2. Merges Stop and Notification (permission_prompt, idle_prompt) hook
#    entries pointing at those symlinks into ~/.claude/settings.json,
#    creating the file/keys as needed. Idempotent — safe to re-run, never
#    duplicates an entry, never touches other existing hooks.
set -euo pipefail

if ! command -v jq >/dev/null 2>&1; then
  echo "error: jq is required" >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$HOME/.claude/hooks"
SETTINGS="$HOME/.claude/settings.json"

STOP_SRC="$REPO_DIR/.claude/hooks/on-stop.sh"
STOP_LINK="$HOOKS_DIR/on-stop.sh"
NOTIFY_SRC="$REPO_DIR/.claude/hooks/on-notification.sh"
NOTIFY_LINK="$HOOKS_DIR/on-notification.sh"
LIB_SRC="$REPO_DIR/.claude/hooks/lib"
LIB_LINK="$HOOKS_DIR/lib"

mkdir -p "$HOOKS_DIR"

link() {
  local src="$1" link="$2"
  if [ -e "$link" ] && [ ! -L "$link" ]; then
    echo "error: $link exists and is not a symlink; refusing to overwrite" >&2
    exit 1
  fi
  ln -sfn "$src" "$link"
  echo "Symlinked: $link -> $src"
}

link "$STOP_SRC" "$STOP_LINK"
link "$NOTIFY_SRC" "$NOTIFY_LINK"
link "$LIB_SRC" "$LIB_LINK"

mkdir -p "$(dirname "$SETTINGS")"
if [ ! -f "$SETTINGS" ]; then
  echo '{}' > "$SETTINGS"
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

jq --arg stopCmd "$STOP_LINK" --arg notifyCmd "$NOTIFY_LINK" '
  .hooks //= {} |
  .hooks.Stop //= [] |
  (
    [.hooks.Stop[] | select((.hooks // []) | any(.command == $stopCmd))]
    | length
  ) as $stop_present |
  if $stop_present > 0 then
    .
  else
    .hooks.Stop += [{"hooks": [{"type": "command", "command": $stopCmd, "async": true}]}]
  end
  |
  .hooks.Notification //= [] |
  (
    [.hooks.Notification[] | select(.matcher == "permission_prompt" and ((.hooks // []) | any(.command == $notifyCmd)))]
    | length
  ) as $perm_present |
  if $perm_present > 0 then
    .
  else
    .hooks.Notification += [{"matcher": "permission_prompt", "hooks": [{"type": "command", "command": $notifyCmd, "args": ["permission_prompt"], "async": true}]}]
  end
  |
  (
    [.hooks.Notification[] | select(.matcher == "idle_prompt" and ((.hooks // []) | any(.command == $notifyCmd)))]
    | length
  ) as $idle_present |
  if $idle_present > 0 then
    .
  else
    .hooks.Notification += [{"matcher": "idle_prompt", "hooks": [{"type": "command", "command": $notifyCmd, "args": ["idle_prompt"], "async": true}]}]
  end
' "$SETTINGS" > "$tmp"

# jq exits 0 even on semantic no-ops; validate the temp file is well-formed
# JSON before clobbering the real settings file.
jq -e . "$tmp" >/dev/null

mv "$tmp" "$SETTINGS"
trap - EXIT
echo "Registered in: $SETTINGS"
