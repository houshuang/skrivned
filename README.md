# Skrivned

Voice-to-text for macOS. Tap a hotkey to start dictating hands-free, tap again to stop. The audio is recorded to a file, transcribed locally, optionally post-processed by an LLM to clean up filler words and grammar, then inserted into the focused app.

Transcription is local and free by default: the shared [`stt`](../stt) tool (Pianissimo for Norwegian, Nordlyd 1.7B for English, chosen per chunk). [Soniox](https://soniox.com) streaming is still available with `"engine": "soniox"`. OpenAI `gpt-6-luna` does post-processing (filler word removal, grammar fixes, paragraph formatting, proper noun correction). When dictating into AI tools (Claude Code, Codex, Claude desktop app), post-processing is automatically skipped — these tools handle natural speech well, and skipping saves latency.

## How it works

```
Hotkey press → AudioRecorder (AVAudioEngine → 16 kHz WAV in ~/.config/skrivned/recordings,
                    ↓          watchdog for device changes, stalls and silent input)
             Panel: level bar, elapsed time, input device, warnings
                    ↓
Hotkey again → LocalTranscriber → stt server on 127.0.0.1:8778 (or the stt command)
               (engine "soniox": SonioxTranscriber streams the same audio instead)
                    ↓
             Detect dictation target (AI app? AI CLI? General?)
                    ↓
          ┌─── AI target ───┐     ┌─── General target ───┐
          │  Skip cleaning   │     │  TextCleaner (Luna)   │
          └────────┬─────────┘     └──────────┬────────────┘
                   ↓                          ↓
             TextInserter (CGEventPost keystroke injection)
                    ↓
             Text appears in focused app
```

**Recording comes first.** Every dictation is written to a 16 kHz WAV file whose header is updated and synced each second, so even a crash loses at most a second. A watchdog checks the microphone four times a second:
- **Device change** (AirPods connecting, USB mic, wake from sleep): the engine restarts on the new default input and keeps writing to the same file.
- **Stall** (no audio for 1 s): the engine restarts.
- **Silent input** (pure digital silence for 2 s, as from a muted mic or a missing permission): you are warned.

Each event appears in orange in the panel while you dictate, and a notification after you stop lists the events and any seconds missing. Each recording has a JSON sidecar with device, durations, peak level and events. The last 50 recordings are kept (`keepRecordings`), so a failed or doubtful transcription can be redone: menu → *Transcribe Last Recording Again*, or `skrivned retry`.

Once a dictation passes about 30 s, the local `stt` server transcribes it in chunks while you talk, so only the last chunk is left when you stop. The wait is then about 1–3 s however long you spoke. Shorter dictations are transcribed whole when you stop. If the server is not running, the `stt` command runs directly (about 5 s slower). If transcription fails or hears nothing, a notification says so and the audio stays. The app detects whether the focused application is an AI tool (Claude Code, Codex, Claude desktop app). For AI targets, raw transcription is inserted directly — these tools handle natural speech including filler words. For everything else, text is sent through `gpt-6-luna` to remove filler words, fix grammar, add paragraph breaks, and correct proper nouns. The cleaned text is then inserted into the focused app via macOS accessibility APIs (CGEvent keystroke simulation).

The panel appears as soon as you press the hotkey. Its dot stays grey until the first audio buffer arrives (about 0.4 s with the built-in mic, longer for Bluetooth), then turns red: start speaking when it is red. Project detection happens in the background while audio is already being recorded.

Both raw and cleaned text are logged to `~/.config/skrivned/dictation_log.jsonl` for later analysis, along with the detected project and dictation target.

If no OpenAI key is configured, raw transcription is inserted directly without post-processing.

## Requirements

- macOS 13+
- Swift 5.9+ (included with Xcode 15+)
- [Soniox](https://soniox.com) API key (for speech-to-text)
- [OpenAI](https://platform.openai.com/) API key (recommended, for post-processing)
- iTerm2 (optional, for automatic project detection)

## Setup

First, create a self-signed code-signing certificate (one time). This makes the
binary's signature identity stable across rebuilds so the macOS Accessibility
grant persists — without it, every rebuild changes the binary's `cdhash` and
macOS re-prompts for Accessibility:

1. Open **Keychain Access** → menu **Certificate Assistant → Create a Certificate…**
2. Name: `Skrivned Dev` · Identity Type: **Self Signed Root** · Certificate Type: **Code Signing**

Then build and install:

```bash
git clone https://github.com/houshuang/skrivned.git
cd skrivned
./build.sh
```

`build.sh` builds release, copies the binary to `~/.local/bin/`, and signs it
with the `Skrivned Dev` certificate. The resulting designated requirement is
`identifier "com.skrivned.agent" and certificate leaf = <cert hash>` rather than
a per-build `cdhash`, so the Accessibility permission survives future rebuilds.

Or build in debug mode for development:

```bash
swift build
.build/debug/skrivned start
```

### 2. Add API keys

```bash
mkdir -p ~/.config/skrivned
cat > ~/.config/skrivned/.env << 'EOF'
SONIOX_KEY=your_soniox_api_key_here
OPENAI_API_KEY=your_openai_api_key_here
EOF
```

- `SONIOX_KEY`: only for `"engine": "soniox"`. Get one at [soniox.com](https://soniox.com).
- `OPENAI_API_KEY` — recommended. Enables LLM post-processing. Get one at [platform.openai.com](https://platform.openai.com/).

### 3. Grant permissions

On first launch, skrivned will prompt for two macOS permissions:

- **Accessibility** — required for keystroke injection (typing text into apps) and global hotkey capture. Grant in System Settings → Privacy & Security → Accessibility.
- **Microphone** — required for audio capture.

Because the binary is signed with the stable `Skrivned Dev` certificate (see step 1), you only need to grant Accessibility once — subsequent rebuilds keep the grant.

## Usage

```bash
skrivned start              # Start the menubar daemon
skrivned status             # Show current configuration
skrivned disable            # Disable the hotkey (daemon keeps running)
skrivned enable             # Re-enable the hotkey
skrivned last               # Show last transcript (copies cleaned to clipboard)
skrivned last --raw         # Show last transcript (copies raw to clipboard)
skrivned log                # Open transcript log file
skrivned --help             # Show help
```

Running `skrivned` with no arguments also starts the daemon.

### Dictation

Tap the hotkey (default: Right Option) to start dictating hands-free. Tap again to stop. Text is post-processed through `gpt-6-luna` and inserted into the focused app.

**Save to file** — Press ⌘F while recording to stop and save this dictation to a file instead of typing it. The raw transcript (no LLM cleanup) is written to a new `~/.config/skrivned/dictations/<timestamp>.md`, the file path is copied to the clipboard, and a notification confirms it. ⌘F is only intercepted while recording; change it with `"fileHotkey": {"keyCode": 3, "modifiers": ["cmd"]}` in `config.json`.

### Floating preview panel

While recording, a dark translucent panel appears at the bottom of the screen:

- **Grey dot, "Not recording yet — starting microphone…"**: the input is not delivering audio yet, so nothing you say is recorded
- **Red dot, "Recording 0:12 · MacBook Pro Microphone"**: recording; the green bar along the bottom is the input level (red when clipping)
- **Orange dot and ⚠ line**: something interrupted the recording (device change, stall, silent input), with the time it happened
- **"Transcribing 0:42…" / "Cleaning…"**: after you stop (dot turns yellow)
- With `"engine": "soniox"`, live text appears as before: confirmed words in white, tentative in grey
- **× button** — click to cancel recording or processing (text is logged but not inserted)

### Menu bar

Skrivned runs as a menubar app with a colored "S" icon:

- **Green** — idle, ready
- **Pulsing blue** — listening
- **Blue ⋯** — post-processing via `gpt-6-luna`
- **Yellow !** — error (check `~/.config/skrivned/skrivned.log`)
- **Grey** — disabled (hotkey ignored, daemon still running)

Right-click the menubar icon to disable/enable the hotkey, reload configuration, open config files, edit vocabulary, copy the last transcript, or open the transcript log.

### Disabling temporarily

If you need to stop the hotkey from firing for a while (e.g. pair programming, sharing your screen) without quitting the daemon, use either:

- Menu bar → **Disable Skrivned** (⌘D) — toggles back to **Enable Skrivned**.
- `skrivned disable` / `skrivned enable` from any terminal.

State is stored as a flag file at `~/.config/skrivned/disabled` and persists across restarts. The daemon watches the config directory, so changes from the CLI are reflected in the menu bar icon immediately.

### Transcript retrieval

If a dictation session fails (e.g. cursor was in a non-editable field), or if the cleanup over-cleaned your text, you can recover it:

```bash
skrivned last          # Print last transcript and copy cleaned version to clipboard
skrivned last --raw    # Print last transcript and copy raw (pre-cleaning) version to clipboard
skrivned log           # Open the full transcript log
skrivned recordings    # Recent recordings with duration, peak level, device and any interruptions
skrivned retry [WAV]   # Transcribe the newest (or a given) recording again; copies the text
skrivned check-mic 5   # Record 5 s, report first-audio delay, level and events, and transcribe
```

All sessions — including abandoned ones — are logged to `~/.config/skrivned/dictation_log.jsonl`. Each entry includes both raw and cleaned text, the detected project, and the dictation target (`ai_app`, `ai_cli`, `paste_cli` for agy, `general`, or `file`).

Local dictations also carry a `timing` object, in seconds:
- `start`: from the hotkey to the first audio; speech in that gap is lost
- `audio`: length of the recording
- `stt`: time inside `stt` after the stop
- `transcribe`: from the stop tap to the transcript, including closing the file and the round trip
- `total`: from the stop tap until the text is ready to insert, including target detection and cleaning
- `earlyChunks`: number of chunks that were already done when you stopped

## Configuration

All configuration lives in `~/.config/skrivned/`. Files are created automatically on first run.

### config.json

Edit `~/.config/skrivned/config.json`:

```json
{
  "hotkey": { "keyCode": 61, "modifiers": [] },
  "languageHints": ["en"]
}
```

| Setting | Default | Description |
|---------|---------|-------------|
| `hotkey` | Right Option (61) | Tap-to-toggle dictation key |
| `engine` | `"local"` | `"local"` (stt) or `"soniox"` (streaming; needs `SONIOX_KEY`) |
| `keepRecordings` | `50` | How many recordings to keep in `recordings/` (minimum 2) |
| `languageHints` | `["en"]` | Languages for Soniox recognition (Soniox only; stt detects the language per chunk) |

### Vocabulary

Skrivned supports custom vocabulary to improve transcription accuracy for proper nouns, technical terms, and domain-specific words. Vocabulary terms are sent to Soniox as context hints and also used by post-processing to correct spelling.

Edit `~/.config/skrivned/vocabulary.json`:

```json
{
  "global": [
    "Kubernetes",
    "PostgreSQL",
    "WebSocket"
  ],
  "projects": {
    "myapp": [
      "MyApp",
      "UserProfile",
      "AuthToken"
    ],
    "blog": [
      "Markdown",
      "frontmatter"
    ]
  }
}
```

- **`global`** — terms used in all dictation sessions regardless of context.
- **`projects`** — project-specific terms, keyed by project name. These are only included when the matching project is detected (see Project Detection below).

Project-specific terms take priority and are listed before global terms. The combined list is capped at ~9,000 characters for the Soniox API. Post-processing uses the full uncapped list.

You can also edit vocabulary from the menubar: click the Skrivned icon → "Edit Vocabulary".

#### Configuring vocabulary with Claude Code

You can ask Claude Code to manage your vocabulary:

```
# Add global terms
"Add these words to my skrivned global vocabulary: Kubernetes, PostgreSQL, Terraform"

# Add project-specific terms
"Add these terms to my skrivned vocabulary under the 'myapp' project: UserProfile, AuthToken, SessionManager"

# Review current vocabulary
"Show me my skrivned vocabulary configuration"
```

Claude Code can read and edit `~/.config/skrivned/vocabulary.json` directly.

### Project detection

Skrivned can automatically detect which project you're working on by querying iTerm2's current working directory. When a known project path is detected, project-specific vocabulary is loaded alongside global terms.

Configure project path mappings in `~/.config/skrivned/projects.json` (see `projects.example.json` for the format):

```bash
cp projects.example.json ~/.config/skrivned/projects.json
```

```json
[
  { "prefix": "src/myapp", "project": "myapp" },
  { "prefix": "src/blog", "project": "blog" },
  { "prefix": "work/client-project", "project": "client" }
]
```

Each entry maps a path prefix (relative to your home directory) to a project key in `vocabulary.json`. When your iTerm2 session's working directory matches a prefix, the corresponding project vocabulary is activated.

Project detection only works when iTerm2 is the frontmost application.

#### Configuring projects with Claude Code

```
# Add a project mapping
"Add a skrivned project mapping: when I'm in src/myapp, use the 'myapp' vocabulary"

# Set up a new project with vocabulary
"Create a skrivned project called 'api-server' for ~/src/api-server with terms: FastAPI, Pydantic, SQLAlchemy"
```

### Smart cleaning (AI target detection)

When you dictate into AI tools, LLM post-processing is automatically skipped. This saves 1–3 seconds of latency and avoids the risk of the cleaning step removing intentional content (e.g. code-switching between languages, modern slang like "vibe code").

Detection works by checking the frontmost application at session start:

| Target | Detection method | Cleaning |
|--------|-----------------|----------|
| Claude desktop app | Bundle ID (`com.anthropic.claudefordesktop`) | Skipped |
| Claude Code / Codex in iTerm2 | iTerm2 session name (e.g. `"⠂ Claude Code ..."`) | Skipped |
| Claude Code / Codex in other terminals | Not yet detected (falls back to general) | Applied |
| All other apps (Slack, browser, etc.) | Default | Applied |

Note: Claude Code runs under `caffeinate` to prevent system sleep, so the terminal's foreground job name is `"caffeinate"`, not `"claude"`. Detection uses the iTerm2 session name instead, which Claude Code sets to include `"Claude Code"` in the title.

The detected target is logged in `dictation_log.jsonl` so you can verify the behavior over time.

### Configuration files summary

| File | Purpose |
|------|---------|
| `~/.config/skrivned/.env` | API keys (SONIOX_KEY, OPENAI_API_KEY) |
| `~/.config/skrivned/config.json` | Hotkeys and language settings |
| `~/.config/skrivned/vocabulary.json` | Global and project-specific vocabulary |
| `~/.config/skrivned/projects.json` | Project path detection mappings |
| `~/.config/skrivned/skrivned.log` | Runtime log (truncated on each launch) |
| `~/.config/skrivned/dictation_log.jsonl` | Raw and cleaned text pairs for analysis, with the recording's path |
| `~/.config/skrivned/recordings/` | The last recordings (WAV + JSON sidecar with device, duration, events) |
| `~/.config/skrivned/disabled` | Marker file — when present, the hotkey is ignored |

## Auto-start on login

Create a launchd plist to start skrivned automatically:

```bash
cat > ~/Library/LaunchAgents/com.skrivned.agent.plist << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.skrivned.agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Users/YOU/.local/bin/skrivned</string>
        <string>start</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
</dict>
</plist>
EOF
```

Replace `/Users/YOU` with your home directory path, then load it:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.skrivned.agent.plist
launchctl kickstart -k gui/$(id -u)/com.skrivned.agent
```

With `KeepAlive=true`, launchd will keep the daemon running constantly — respawning it if it exits or is killed. Use `skrivned disable` / `skrivned enable` to temporarily silence the hotkey without stopping the daemon. To stop the daemon entirely:

```bash
launchctl bootout gui/$(id -u)/com.skrivned.agent
```

The plist deliberately omits `StandardOutPath` / `StandardErrorPath`. Skrivned writes its own log to `~/.config/skrivned/skrivned.log` and truncates it on every launch — redirecting launchd's stdout/stderr to a file as well would just produce a duplicate log that grows without bound. Leave those keys out; any startup output you actually want to inspect is visible via `log stream --process skrivned` or Console.app.

After editing the plist, `launchctl` does not auto-reload it. Reapply changes with:

```bash
launchctl bootout gui/$(id -u)/com.skrivned.agent
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.skrivned.agent.plist
launchctl kickstart -k gui/$(id -u)/com.skrivned.agent
```

## Architecture

| File | Responsibility |
|------|---------------|
| `main.swift` | CLI entry point, argument parsing |
| `AppDelegate.swift` | Session orchestration, hotkey → record → transcribe → clean → insert flow |
| `AppState.swift` | Disable/enable flag file + directory watcher for live UI updates |
| `Config.swift` | Configuration and API key loading |
| `Vocabulary.swift` | Global + project-specific vocabulary management |
| `ProjectDetector.swift` | iTerm2 working directory detection + AI target detection (bundle ID, job name) |
| `HotkeyManager.swift` | Global hotkey capture via CGEventTap |
| `AudioRecorder.swift` | Microphone capture to a crash-safe 16 kHz WAV, with restart on device change, stall and wake, silent-input detection, level, and the recordings folder |
| `LocalTranscriber.swift` | Client for the `stt` server, with fallback to the `stt` command |
| `SonioxTranscriber.swift` | WebSocket client for Soniox streaming STT |
| `TextInserter.swift` | Text insertion via CGEvent keystroke simulation |
| `TextCleaner.swift` | OpenAI `gpt-6-luna` (Responses API) for filler removal, grammar, paragraph formatting, proper nouns |
| `DictationLog.swift` | JSONL logging of raw/cleaned text pairs with project and target metadata |
| `StatusBarController.swift` | Menubar icon, state display, and context menu |
| `FloatingIndicator.swift` | Floating preview panel with live transcription and pulsing status dot |
| `KeyCodes.swift` | Key name ↔ keycode mapping |
| `Permissions.swift` | Accessibility and microphone permission checks |
| `Log.swift` | File-based logging |

## License

[MIT](LICENSE)
