#!/usr/bin/env bash
#
# on-stop.sh — Claude Code `Stop` hook. Fires once per turn when Claude
# finishes responding normally. Sends one "done" notification (focus-gated)
# and records the turn so a later idle_prompt Notification doesn't duplicate it.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
# shellcheck source=lib/notify-common.sh
source "$SCRIPT_DIR/lib/notify-common.sh"

input="$(cat)"

session_id="$(jq -r '.session_id // "unknown"' <<<"$input")"
prompt_id="$(jq -r '.prompt_id // "unknown"' <<<"$input")"
cwd="$(jq -r '.cwd // ""' <<<"$input")"
last_message="$(jq -r '.last_assistant_message // ""' <<<"$input")"

project="$(basename -- "${cwd:-unknown}")"
summary="Claude finished — $project"

body="$last_message"
if [ "${#body}" -gt 200 ]; then
    body="${body:0:200}…"
fi

send_notification info "$summary" "$body"
record_turn "$session_id" "$prompt_id"

exit 0
