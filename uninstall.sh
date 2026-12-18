#!/bin/bash
# Stops ReminderBar, removes the LaunchAgent and binary. Pass --purge to also delete saved state
# (dismissed PRs, seen PRs, last-notified date).
set -uo pipefail
LABEL=com.reminderbar.prs
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BIN="$HOME/.local/bin/reminderbar"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST" "$BIN"
if [ "${1:-}" = "--purge" ]; then
  defaults delete reminderbar 2>/dev/null || true
  echo "Removed saved state."
fi
echo "Uninstalled."
