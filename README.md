# Skydive

Skydive is a personal macOS menu-bar (`LSUIElement`) voice and text computer-use agent built in Swift 6 with Apple system frameworks only (no third-party dependencies). You speak or type instructions, Skydive streams microphone audio and main-display frames (up to 1 FPS) to Google's Gemini Live API, and it operates your Mac via real `CGEvent`, `NSWorkspace`, and `NSPasteboard` actions with an immediate kill switch.

## Architecture

Skydive is organized as a Swift Package (`Package.swift`, macOS 15+):

- **`Sources/SkydiveCore/`** — Pure, unit-tested core logic:
  - `Coordinates.swift`: Normalized `0...1000` coordinate mapping to global display points with Retina scaling and clamping.
  - `KeyTables.swift`: Named keys (`return`, `tab`, `esc`, `space`, `delete`, arrows, `a`–`z`, `0`–`9`, `f1`–`f12`) and modifier tables (`cmd`, `opt`, `ctrl`, `shift`).
  - `ToolSchema.swift`: Function declarations and strict JSON decoding/validation for the 11 tools (`click`, `double_click`, `right_click`, `drag`, `scroll`, `type_text`, `press_key`, `open_app`, `open_url`, `wait`, `finish`).
  - `FrameEncoder.swift`: Image downscaling (`<= 1280` px long edge by default), JPEG compression, and identical-frame skipping.
  - `PromptBuilder.swift`: Gemini Live `BidiGenerateContent` WebSocket endpoint, `setup` payload, realtime audio/video/text frames, `toolResponse` formatting, and server message parsing.
  - `SessionState.swift`: Explicit session lifecycle state machine (`idle`, `starting`, `listening`, `acting`, `reconnecting`, `stopping`, `error`).
- **`Sources/SkydiveApp/`** — macOS menu-bar executable (`SkydiveApp`):
  - App & UI: `main.swift`, `AppDelegate.swift`, `MenuBar.swift`, `OverlayView.swift` (top-center floating non-activating panel excluded from screen capture via `sharingType = .none`), `PermissionOnboardingView.swift`, `SettingsView.swift`.
  - Session & Model: `SessionController.swift`, `BrainSession.swift` (swappable protocol), `GeminiLiveSession.swift` (Gemini Live WebSocket client, single auto-reconnect on drop, muted audio output with output transcription).
  - Capture & Execution: `ScreenCaptureService.swift` (ScreenCaptureKit, max 1 FPS), `AudioCaptureService.swift` (16 kHz, 16-bit LE PCM, ~100 ms chunks), `ActionExecutor.swift` (serial execution queue), `DryRunScript.swift` (`--dry-run` self-check).
  - Safety, Config & System: `KillSwitch.swift` (`Esc` `Esc` within 500 ms via listen-only `CGEvent` tap active only during a session, plus Stop button, hotkey toggle, and menu bar), `Hotkey.swift` (Carbon global hotkey, default `⌥Space`), `PermissionChecker.swift`, `KeychainStore.swift`, `AppConfig.swift`, `DebugLog.swift`.
- **`Tests/SkydiveCoreTests/`** — Swift Testing suite covering coordinates, key tables, tool schemas, frame encoding, prompt builder, and session state transitions.

## Build, Test, Bundle, and Run

Requirements: Apple Silicon Mac, macOS 15+ (tested on macOS with Swift 6 / Xcode Command Line Tools).

```bash
# Build
swift build

# Run unit tests (SkydiveCoreTests)
swift test

# Note: With Apple CommandLineTools (without full Xcode), SwiftBuild may omit the
# TestingMacros plugin path when compiling SkydiveCoreTests alongside SwiftUI targets.
# If `swift test` reports "plugin for module 'TestingMacros' not found", pass:
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

# Build release binary and package build/Skydive.app (ad-hoc signed)
./scripts/bundle.sh

# Optional: debug bundle
./scripts/bundle.sh --debug

# Launch the bundled menu-bar app
open build/Skydive.app

# Run the no-API-key dry-run self-check (exercises ToolSchema + ActionExecutor + KillSwitch)
./build/Skydive.app/Contents/MacOS/Skydive --dry-run
```

## Granting the 3 macOS Permissions

Before starting a live session, Skydive requires three macOS privacy permissions. Open **Permissions & Onboarding…** from the menu bar (or launch the app on first run) to inspect status and jump directly to each System Settings pane:

1. **Screen Recording** (`System Settings -> Privacy & Security -> Screen & System Audio Recording`): Enables `ScreenCaptureKit` capture of your main display.
2. **Accessibility** (`System Settings -> Privacy & Security -> Accessibility`): Enables `CGEvent` mouse/keyboard control and the active-session `Esc` `Esc` kill switch.
3. **Microphone** (`System Settings -> Privacy & Security -> Microphone`): Enables continuous 16 kHz voice input to the Gemini Live session.

After toggling Screen Recording or Accessibility in System Settings, use **Re-check** or **Relaunch** in the onboarding window so macOS applies the updated TCC grant.

## Adding a Gemini API Key

Skydive resolves your Gemini API key in this order (`KeychainStore`):

1. **macOS Keychain (recommended):** Enter your key in the **Permissions & Onboarding…** or **Settings…** (`⌘,`) `SecureField` and save it. It is stored in the Keychain under service `local.faizankhan.skydive` and account `gemini-api-key`.
2. **Environment variable fallback:** Export `GEMINI_API_KEY` in the environment used to launch Skydive if no Keychain entry is set.

Use the **Test key** button in Onboarding or Settings to verify the key and selected model before starting a session.

## Configuration & Logs

- **Config file:** `~/Library/Application Support/Skydive/config.json` (written atomically with `0600` permissions; stores model ID—default `gemini-4-live`—hotkey, capture FPS, JPEG quality, max frame edge, action speed, and opt-in debug frame dump toggle which defaults to `false`). Never stores your API key.
- **Debug log:** `~/Library/Logs/Skydive.log` (capped at 5 MB with `.1` rotation and `0600` permissions). Redacts `key=...` query strings and `AIza...` tokens; never logs API keys, raw audio bytes, or screen image contents.

## Manual E2E Test Checklist

Run these 10 live scenarios with a valid Gemini API key configured:

1. **Onboarding:** Grant Screen Recording, Accessibility, and Microphone permissions; enter an API key; click **Test key** and confirm it succeeds.
2. **Simple app launch & typing:** Say `"Open Notes and create a new note that says hello."` and verify Notes opens and receives `"hello"`.
3. **Multi-line text entry:** Say `"In Notes, write a three-line grocery list."` and verify a three-line list is written.
4. **Browser search:** Say `"Open Safari and search for the weather in my city."` and verify Safari opens and runs the search.
5. **Scrolling:** On a long web page or document, say `"Scroll down"` and verify smooth scrolling at the target area.
6. **Voice interruption:** Start a multi-step task, speak over the agent mid-task, and verify it interrupts cleanly and re-plans around your new instruction.
7. **All kill-switch / stop paths:** Verify stopping via the overlay **Stop** button, **`Esc` `Esc`** (twice within 500 ms), the global hotkey (`⌥Space`), and the menu-bar **Stop Session** item—confirm no further clicks or keystrokes occur after stopping.
8. **Mixed text + voice:** Type an instruction into the overlay text input and click **Send**, then follow up with voice in the same session.
9. **Network drop & recovery:** Disconnect network mid-task to verify `"Reconnecting…"` and automatic recovery on the first drop; drop network twice to verify clean error reporting and session teardown.
10. **Invalid API key:** Enter an invalid API key, attempt to start a session, and verify a clear error message appears with quick access to **Settings…**.

## Known Limitations

- **Action latency (~1–2 s per step):** Gemini Live API caps video input at 1 FPS, so each observe-act-verify round-trip takes roughly 1–2 seconds (slower than OpenAI Skydive).
- **Ad-hoc code signing & TCC resets:** `scripts/bundle.sh` ad-hoc signs `build/Skydive.app` (`codesign --force --deep -s -`). Rebuilding the binary changes its CDHash, which may cause macOS to revoke or reset Screen Recording / Accessibility grants—if that happens, re-grant them via **Permissions & Onboarding…** and relaunch.
- **Prompt-level credential protection:** Avoiding passwords, passcodes, and login fields is enforced via the system prompt in v1 rather than a hard OS-level secure-field detector. Stay ready to use the kill switch (`Esc` `Esc` or Stop) around sensitive prompts.
- **Cloud data transmission & privacy:** During active sessions, screen images, microphone audio, and text commands are sent to Google's Gemini API; the free tier may use submitted data to improve Google products.
- **Scope exclusions in v1:** No shell-command execution tool, and no spoken audio replies from the assistant (model audio playback is muted to avoid microphone echo; assistant responses appear as text bubbles via output audio transcription).
