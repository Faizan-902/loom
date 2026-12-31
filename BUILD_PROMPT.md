# Build prompt — "Skydive" macOS voice computer-use agent

You are a senior macOS engineer. Build a working personal app called **Skydive** on this Mac that works like OpenAI's Skydive: the user talks (or types), the app sees the screen, and it operates the computer for them in real time.

Work in `~/skydive`. Target: Apple Silicon, macOS 27.2.1, Swift 6.4.2 via CommandLineTools (no Xcode GUI), SwiftPM, **no third-party dependencies** — system frameworks only.

## What it must do

1. **Start**: menu-bar item + global hotkey (⌥Space, configurable). App is `LSUIElement` (no Dock icon).
2. **Overlay bar**: non-activating floating panel, top-center of the screen: status dot + status line ("Listening…", "Clicking (512, 733)…", "Reconnecting…"), last few transcript bubbles (user + agent), a text input with Send, a mic mute toggle, and a Stop button. Hide the overlay from screen capture (`sharingType = .none`).
3. **Voice + text input**: stream mic audio continuously (16 kHz, 16-bit LE PCM, ~100 ms chunks) to the model; server-side VAD so the user can interrupt mid-task. Typed text also works and mixes with voice.
4. **Screen input**: ScreenCaptureKit stream of the main display as JPEG, ≤1280 px on the long edge, quality 0.8, **max 1 frame/second** (API limit). Skip frames identical to the last one; after every action result send a fresh frame as soon as the 1 s spacing allows.
5. **Actions** (real input via CGEvent / NSWorkspace / NSPasteboard, one at a time on a serial queue). Coordinates are **normalized 0–1000** over the frame the model just saw (map to global display points with Retina scaling):

   | Tool | Args | Behaviour |
   |---|---|---|
   | `click` | x, y | move cursor, left click |
   | `double_click` | x, y | move, double left click |
   | `right_click` | x, y | move, right click |
   | `drag` | from_x, from_y, to_x, to_y | smooth drag ~300 ms |
   | `scroll` | x, y, direction up/down/left/right, amount | move to point, scroll lines 1–50 |
   | `type_text` | text | pasteboard + ⌘V, restore clipboard best-effort |
   | `press_key` | key, modifiers | named keys (return, tab, esc, space, delete, arrows, a–z, 0–9, f1–f12) + subset of cmd/opt/ctrl/shift |
   | `open_app` | name | launch named app, return helpful error if missing |
   | `open_url` | url | default browser, http/https only |
   | `wait` | seconds | 0.2–5 s |
   | `finish` | summary | declare task done, show summary, stop acting |

   Every tool returns a short text result; errors go back to the model. Use the Live API's **blocking** function behaviour so the model waits for each result.
6. **Kill switch**: Stop button, **Esc Esc** (two Escapes within 500 ms, global listen-only CGEvent tap active only during a session), hotkey toggle, menu-bar Stop. On stop: close WebSocket, stop capture + mic, flush queued actions, hide overlay, execute nothing further.
7. **First-run onboarding**: checklist for Screen Recording, Accessibility, Microphone (status + buttons that open the exact System Settings pane + "Re-check"/"Relaunch"), plus API key entry (SecureField → Keychain, service `local.faizankhan.skydive`, account `gemini-api-key`; env `GEMINI_API_KEY` as fallback; "Test key" button). Show this plain privacy note: screen images, mic audio and commands are streamed to Google's Gemini API, and the free tier may use data to improve Google products.
8. **Config**: `~/Library/Application Support/Skydive/config.json` — model id, hotkey, capture FPS (1), JPEG quality (0.8), max frame edge (1280), action speed, opt-in debug frame dump (off). Debug log: `~/Library/Logs/Skydive.log` — never log keys, audio, or screen contents.
9. **Failure handling**: missing permission/key → don't start, open onboarding/settings; WebSocket drop → one auto-reconnect with the same setup ("Reconnecting…"), second failure ends session cleanly; API errors (401, 429/quota, bad model) → clear message, Settings button; action errors returned to the model.

## Brain — Gemini Live API (default; keep it swappable behind a `BrainSession` protocol)

- WebSocket to the Gemini Live BidiGenerateContent endpoint using the Realtime/WebSocket API. **Check the current Gemini Live API docs first** (context7 / ai.google.dev/gemini-api/docs/live-api) for exact endpoint, setup fields, audio/video realtime input shapes, `output_audio_transcription`, function declaration schema + blocking behaviour, `tool_response` shape, and interruption/turn-complete events. Do not guess wire formats.
- Session setup: model id **configurable**, default `gemini-4-live` (fallbacks: `gemini-3.8-live`, free-tier live models). Tools = the declarations above. System prompt says: you control the user's Mac; you see one frame per second and hear voice; coordinates are 0–1000 over the frame; announce the next action in one short sentence; verify with the next frame; ask before destructive/irreversible actions (delete, send, purchase, overwrite); never enter passwords/credentials — ask the user to take over at logins; call `finish` when done.
- The live model outputs audio; request audio modality **with output audio transcription**, but **mute playback** and show the transcript as text bubbles (no echo).

## Architecture (suggested layout)

```
~/skydive/
  Package.swift
  Sources/SkydiveCore/      # pure logic, unit-tested
    Coordinates.swift, KeyTables.swift, ToolSchema.swift, FrameEncoder.swift,
    PromptBuilder.swift, SessionState.swift
  Sources/SkydiveApp/       # executable
    main.swift, AppDelegate.swift, MenuBar.swift, OverlayView.swift,
    ScreenCaptureService.swift, AudioCaptureService.swift,
    GeminiLiveSession.swift, ActionExecutor.swift, SessionController.swift,
    Hotkey.swift, KillSwitch.swift, PermissionOnboardingView.swift,
    SettingsView.swift, KeychainStore.swift, DebugLog.swift
  Tests/SkydiveCoreTests/
  scripts/bundle.sh         # build + Info.plist (LSUIElement, mic + screen usage strings) + ad-hoc codesign
  README.md                 # how to build, run, grant permissions, add API key, known limits
```

## Build & test commands (done = these pass)

- `swift build` — clean build.
- `swift test` — unit tests for SkydiveCore: coordinate mapping (0/1000 edges, Retina and non-Retina, clamping), key/modifier tables, tool JSON decode (valid, missing, out-of-range → clear error), frame resize/JPEG size budget, identical-frame detection, prompt/setup builder (tools + model present), state machine (start/stop/error paths).
- `scripts/bundle.sh` → `build/Skydive.app`, ad-hoc signed (`codesign --force --deep -s -`), then verify it launches.
- A dry-run self-check path (no API key): replay a recorded tool-call script through the executor in a safe scratch app, showing overlay status, cursor events, and kill switch working.

## Manual E2E to confirm live (needs the user's Gemini API key)

1. Onboarding: grant all three permissions, enter key, test key.
2. "Open Notes and create a new note that says hello."
3. "In Notes, write a three-line grocery list."
4. "Open Safari and search for the weather in my city."
5. "Scroll down" on a long page.
6. Interrupt a multi-step task by speaking over it — it stops and re-plans.
7. Stop paths: Stop button, Esc Esc, hotkey toggle — nothing clicks after stop.
8. Typed instruction, mixed with voice.
9. Kill network mid-task → "Reconnecting…" → recovery; twice → clean error + teardown.
10. Wrong API key → clear error, Settings opens.

## Rules

- Verify library/API details against current docs before using them (Gemini Live API, ScreenCaptureKit, CGEvent, Carbon hotkey).
- Keep secrets out of code, logs, prompts and commits. Key only in Keychain or `GEMINI_API_KEY`.
- No recorded screen/audio on disk unless the opt-in debug toggle is on.
- Non-goals: Windows/Linux, distribution/notarization, accounts/billing, cloud backend, matching Skydive's speed (1 FPS video means ~1–2 s per action round-trip), voice replies, shell-command tool.
- Known limitations to say in the README: ad-hoc-signed rebuilds may reset TCC grants (re-grant via onboarding); password-field protection is prompt-level only; screen + mic go to Google.
