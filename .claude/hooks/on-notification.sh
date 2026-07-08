#!/usr/bin/env bash
#
# on-notification.sh — Claude Code `Notification` hook. Invoked with the
# matcher name as $1 (see .claude/settings.json):
#
#   permission_prompt   Claude is blocked waiting on a tool-approval decision.
#                        Always notified (ask level) — a genuinely new signal.
#   idle_prompt          Claude finished and is idle waiting for the next
#                        prompt. Mostly duplicates the Stop hook's "done"
#                        signal for the same turn, so it's suppressed when
#                        on-stop.sh already recorded this exact prompt_id.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=lib/notify-common.sh
source "$SCRIPT_DIR/lib/notify-common.sh"

matcher="${1:-}"
input="$(cat)"

session_id="$(jq -r '.session_id // "unknown"' <<<"$input")"
prompt_id="$(jq -r '.prompt_id // "unknown"' <<<"$input")"
message="$(jq -r '.message // ""' <<<"$input")"

case "$matcher" in
    permission_prompt)
        send_notification ask "Claude needs a decision" "$message"
        ;;
    idle_prompt)
        if turn_already_notified "$session_id" "$prompt_id"; then
            echo "on-notification: idle_prompt for already-notified turn $prompt_id; skipping" >&2
        else
            send_notification info "Claude is waiting" "$message"
        fi
        ;;
    *)
        echo "on-notification: unknown matcher '$matcher'" >&2
        ;;
esac

exit 0
