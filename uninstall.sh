#!/usr/bin/env bash
# uninstall.sh — remove this project's hooks from ~/.claude/settings.json and quit the app.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
SETTINGS="$HOME/.claude/settings.json"
[ -f "$SETTINGS" ] || exit 0
cp "$SETTINGS" "$SETTINGS.bak.$(date +%s)"
jq --arg h "$DIR/bin/hook" '
  if .hooks then .hooks |= (with_entries(.value |= (
      map(.hooks |= map(select((.command // "") | startswith($h) | not)))
      | map(select(.hooks | length > 0))))
    | with_entries(select(.value | length > 0)))
  else . end' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
AGENT="$HOME/Library/LaunchAgents/com.local.claude-voice-bar.plist"
launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
rm -f "$AGENT"
pkill -f "$DIR/VoiceBar.app/Contents/MacOS/VoiceBar" 2>/dev/null || true
echo "removed claude-voice-bar hooks from $SETTINGS"
