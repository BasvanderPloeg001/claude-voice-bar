# claude-voice-bar

macOS menu bar app that speaks Claude Code out loud, using ElevenLabs, Google Gemini TTS or the built-in macOS voice.

## Menu

The top line shows what's being spoken and how many items are queued. While speaking you get **Pause / Resume, Skip, Stop & clear queue**.

- **Speaking enabled**: master on/off.
- **Main agent**
  - **Speak**: *Everything* (includes the short messages between tool calls) or *Final answer only*.
  - **Voice**: voice for the main agent.
- **Subagents** (Explore, Plan, …), set independently of the main agent
  - **Speak**: *Everything*, *Only result* (their final message) or *Off*.
  - **Voices**: turn on *Own voice per subagent* and tick voices. Each new subagent gets the next ticked voice. Nothing ticked means they use the main voice.
- **Voice engine**
  - **Engine**: *ElevenLabs*, *Google Gemini* (needs a Gemini key) or *macOS voice* (built-in, free, offline). The voice menus list the voices of the selected engine. macOS lists installed English and Dutch voices. Nicer "Enhanced/Premium" macOS voices: System Settings → Accessibility → Spoken Content → System voice → Manage Voices.
  - **Refresh voices** (ElevenLabs): reload the voice list from your account.
  - **Voice model** (Google Gemini): pick the TTS model, fetched live from your key's model list.
- **Summaries** (only shown when a Gemini key is set)
  - **Summarize long answers**: on = final messages over 200 characters are summarized before speaking; off = everything is spoken in full.
  - **Summary model**: pick the Gemini model used for summaries.
- **Greet on launch**: says hello when the app starts, based on time of day and weekday ("Good morning. New week, clean slate…"). If the app restarts later the same day it says "welcome back" instead.
- **Settings…**: set API keys.

Permission prompts are always spoken while speaking is enabled, also from subagents. Failed Bash commands are spoken too, except from subagents set to *Off*.

## Requirements

- macOS 14 or later on Apple Silicon
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc`
- `jq` (`brew install jq`)
- An ElevenLabs and/or Gemini API key, unless you only use the macOS voice

## Install

```
git clone https://github.com/BasvanderPloeg001/claude-voice-bar.git
cd claude-voice-bar
./install.sh     # builds VoiceBar.app, creates config/config.json, registers hooks, launches
./uninstall.sh   # removes only this project's hooks and login agent, quits the app
```

Set or change API keys via **Settings…** in the menu. They live in `config/config.json` (`elevenlabs_api_key`, `gemini_api_key`), which is git-ignored. The Gemini key is optional; it enables the Google voice engine and summaries. If a sibling `../claude-voice-hooks` project exists, the first install copies its keys.

The app must be running to speak. `install.sh` adds a login agent (`~/Library/LaunchAgents/com.local.claude-voice-bar.plist`) so it starts at every login. Launch manually with `open VoiceBar.app`.

## How it works

`bin/hook` (Claude Code hooks: PreToolUse, Stop, SubagentStop, Notification:permission_prompt, PostToolUseFailure:Bash) only writes a JSON event to `spool/` and returns immediately. The app polls `spool/`, filters by the menu settings, drops duplicates and anything older than 30s, optionally summarizes long final messages, and plays one item at a time. If the selected engine fails, it falls back to the macOS voice. Events already waiting when the app starts are discarded.

Gotchas this design works around:
- At Stop and PreToolUse, the transcript file isn't flushed yet. Stop uses the payload's `last_assistant_message`; pretool reads the transcript after 1s in the background.
- A failed Bash fires `PostToolUseFailure`, not `PostToolUse`.
- swiftc defaults to the SDK's macOS version; `build.sh` pins `-target arm64-apple-macos14` so the app opens.

Self-check: `bin/test-hook`. Debug log: `voicebar.log`.
