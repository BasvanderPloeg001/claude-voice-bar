# claude-voice-bar

Menu bar app that speaks Claude Code out loud via ElevenLabs.

The top line shows what's being spoken and how many items are queued. While speaking you get **Pause / Resume, Skip, Stop & clear queue**.

- **Speaking enabled**: master on/off
- **Greet on launch**: says hello when the app starts, based on time of day and weekday ("Good morning. New week, clean slate…"). If the app restarts later the same day it says "welcome back" instead.
- **Main agent**
  - **Speak**: *Everything* (includes the short messages between tool calls) or *Final answer only*
  - **Voice**: voice for the main agent
- **Subagents** (Explore, Plan, …), set independently of the main agent
  - **Speak**: *Everything*, *Only result* (their final message) or *Off*
  - **Voices**: turn on *Own voice per subagent* and tick voices. Each new subagent gets the next ticked voice. Nothing ticked means they use the main voice.
- **Engine**: *ElevenLabs* or *macOS voice* (built-in, free, offline). The voice menus list the voices of the selected engine. macOS lists installed English and Dutch voices. Nicer "Enhanced/Premium" macOS voices: System Settings → Accessibility → Spoken Content → System voice → Manage Voices.
- **Summarize long answers** (when a Gemini key is set): on = final messages over 200 chars are summarized first; off = everything is spoken in full.
- **Voice model** (Google engine only) and **Summary model** (when a Gemini key is set): pick Gemini models, fetched live from your key's model list.

Permission prompts and failed Bash commands are always spoken, including subagent ones.

## Install

```
./install.sh     # builds VoiceBar.app, creates config/config.json, registers hooks, launches
./uninstall.sh   # removes only this project's hooks, quits the app
```

Set or change API keys via **Settings…** in the menu. They live in `config/config.json` (`elevenlabs_api_key`, `gemini_api_key`). The first install copies them from `../claude-voice-hooks` if found. Gemini is optional: without it, long end-of-task messages are spoken in full.

The app must be running to speak. `install.sh` adds a login agent (`~/Library/LaunchAgents/com.local.claude-voice-bar.plist`) so it starts at every login; `uninstall.sh` removes it. Launch manually with `open VoiceBar.app`.

## How it works

`bin/hook` (Claude Code hooks: PreToolUse, Stop, SubagentStop, Notification:permission_prompt, PostToolUseFailure:Bash) only writes a JSON event to `spool/` and returns immediately. The app polls `spool/`, filters by toggle + mode, drops duplicates and anything older than 30s, summarizes final messages over 200 chars, and plays one item at a time. If ElevenLabs fails it uses the system voice.

Gotchas this design works around:
- At Stop and PreToolUse, the transcript file isn't flushed yet. Stop uses the payload's `last_assistant_message`; pretool reads the transcript after 1s in the background.
- A failed Bash fires `PostToolUseFailure`, not `PostToolUse`.
- swiftc defaults to the SDK's macOS version; `build.sh` pins `-target arm64-apple-macos14` so the app opens.

Self-check: `bin/test-hook`.
