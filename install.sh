#!/usr/bin/env bash
# install.sh — build VoiceBar.app, create config, register hooks, launch the app.
# Re-runnable: existing claude-voice-bar hooks are replaced, others untouched.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
SETTINGS="$HOME/.claude/settings.json"
OLD="$DIR/../claude-voice-hooks/config"

"$DIR/build.sh"

if [ ! -f "$DIR/config/config.json" ]; then
    # Reuse keys from the old claude-voice-hooks project when present.
    EL="$( (. "$OLD/speak.config" 2>/dev/null; printf '%s' "${API_KEY:-}") )"
    VOICE="$( (. "$OLD/speak.config" 2>/dev/null; printf '%s' "${VOICE_ID:-}") )"
    GEM="$( (. "$OLD/summarize.config" 2>/dev/null; printf '%s' "${GEMINI_API_KEY:-}") )"
    jq --arg el "$EL" --arg v "$VOICE" --arg g "$GEM" '
        .elevenlabs_api_key = $el | .gemini_api_key = $g
        | if $v != "" then .voice_id = $v else . end' \
        "$DIR/config/config.example.json" > "$DIR/config/config.json"
    chmod 600 "$DIR/config/config.json"
    echo "created config/config.json"
fi

mkdir -p "$(dirname "$SETTINGS")"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
"$DIR/uninstall.sh" >/dev/null   # drop previous entries of ours (also backs up)
H="$DIR/bin/hook"
jq --arg h "$H" '
  def add(ev; m; mode): .hooks[ev] = ((.hooks[ev] // []) + [
      ({hooks: [{type: "command", command: ($h + " " + mode)}]} + (if m then {matcher: m} else {} end))]);
  add("PreToolUse"; null; "pretool")
  | add("Stop"; null; "stop")
  | add("SubagentStop"; null; "subagent-stop")
  | add("Notification"; "permission_prompt"; "permission")
  | add("PostToolUseFailure"; "Bash"; "bash-error")' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
echo "registered hooks in $SETTINGS"

# Start at login: launchd loads ~/Library/LaunchAgents plists on every login.
AGENT="$HOME/Library/LaunchAgents/com.local.claude-voice-bar.plist"
mkdir -p "$(dirname "$AGENT")"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.local.claude-voice-bar</string>
  <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>$DIR/VoiceBar.app</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
echo "installed login agent $AGENT"

open "$DIR/VoiceBar.app"
echo "VoiceBar running — look for the speaker icon in the menu bar."
