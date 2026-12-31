# Skydive-like voice computer-use agent for macOS — design

Date: 2026-12-31
Status: draft for approval

## Intent and why

The user wants an app like OpenAI's **Skydive** (released 14 Dec 2026): a
real-time agent that lives on the Mac. You speak (or type) an instruction, it
watches the screen, and it operates the computer for you — moving the mouse,
clicking, typing, scrolling, switching apps — while you watch, interrupt,
redirect, or take over. An overlay shows what it is doing, and a stop control
is always one gesture away.

The goal for this build: a personal, working app on the user's own Mac (Apple
M4, macOS 27.2.1), not a commercial product. It should genuinely do the core
Skydive loop — voice + screen in, real actions out, interruptible — on a small
budget.

## Goals

1. Start a session from a global hotkey or the menu bar. A floating bar appears
   at the top of the screen.
2. Talk to it continuously; it can start acting while the user is still
   speaking, and the user can interrupt mid-task by speaking again.
3. Text instructions work too, and can be mixed freely with voice.
4. It sees the screen (live frames) and acts with real mouse/keyboard events:
   click, double-click, right-click, drag, scroll, type text, press keys and
   shortcuts, open apps, open URLs, wait.
5. The overlay shows: listening/acting status, the latest transcript lines
   (what the user said, what the agent says), a text input, a mic toggle, and
   a Stop button.
6. Kill switch: the Stop button, **Esc Esc** (two Escapes within 500 ms),
   the hotkey again, or the menu bar item. Stopping tears the session down
   immediately and no further actions are executed.
7. First-run onboarding: grant Screen Recording, Accessibility, Microphone;
   enter a model API key. Clear guidance to the right System Settings panes.
8. The brain is pluggable behind a protocol; the shipped default is Gemini
   Live API (WebSocket), because it natively streams audio + image frames in,
   streams transcript text/audio out, and supports function calling — the
   same shape as Skydive's loop.

## Non-goals (v1)

- Windows, Linux, mobile.
- Distribution, notarization, App Store, auto-update, a cloud backend with
  accounts/billing, multi-user support.
- Matching Skydive's latency. Skydive streams continuous video to a
  bespoke model. We are capped by the Gemini Live API's 1 frame/second video
  input, so expect roughly 1–2 s per action cycle, not human-natural motion.
- Model training or fine-tuning.
- Spoken replies from the agent (the model's audio output is muted; replies are
  shown as text bubbles). A voice-output toggle is a possible later addition.
- Executing shell commands directly as a tool. Actions are mouse/keyboard/UI
  only. (The model may of course use a terminal through the UI; that is the
  user's screen.)
- Persistent recordings. No screen frames or audio are ever written to disk
  (except an opt-in debug toggle that saves the last N sent frames to a local
  folder).

## Constraints and fixed decisions

- **Platform**: native Swift app, Swift 6.4 (CommandLineTools), SwiftPM
  package, built into a `.app` bundle by a script and ad-hoc signed
  (`codesign -s -`). No third-party dependencies; system frameworks only:
  SwiftUI/AppKit, ScreenCaptureKit, AVFoundation, CoreGraphics, ApplicationServices,
  Carbon (hotkey), Security (Keychain), Foundation URLSessionWebSocketTask.
- **Location**: repo `~/skydive`; app bundle `build/Skydive.app`; bundle id
  `local.faizankhan.skydive`. Minimum deployment target macOS 15.0.
- **Brain**: Gemini Live API over WebSocket at
  `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent`
  with `?key=<API key>` (exact endpoint/version to be confirmed against the
  current Live API docs during implementation). Model id is configurable;
  default `gemini-4-live` (the current live model per the Dec 2026 docs),
  with free-tier live models usable as fallback (free tier exists: live
  models at 5 RPM / 65k TPM / 20 RPD / 5 concurrent sessions at the time of
  writing).
- **API key**: entered in Settings, stored in the macOS Keychain (service
  `local.faizankhan.skydive`, account `gemini-api-key`). Fallback: read
  `GEMINI_API_KEY` from the environment if the Keychain has none. Never
  logged, never written to config files.
- **Config**: `~/Library/Application Support/Skydive/config.json` — model id,
  hotkey, capture FPS (default 1), JPEG quality (0.8), max frame edge (1280),
  action speed (pointer move duration), opt-in debug frame dump (off).
- **Audio in**: mono, 16 kHz, 16-bit little-endian PCM streamed in ~100 ms
  chunks (the Live API input format). Server-side voice activity detection
  (automatic activity detection, the API default) so the user can talk
  naturally and interrupt.
- **Audio out**: the session requests audio response modality with output
  audio transcription enabled (the live models output audio transcripts; text
  modality is not accepted by the live model). The app **mutes playback** and
  renders the transcript as bubbles. This avoids speaker→mic echo entirely.
- **Video in**: main display only, JPEG up to 1280 px on the long edge at
  quality 0.8, at most 1 frame/second (the API drops faster frames). Skip
  sending a frame when it is visually identical to the last one (pixel-diff
  threshold). After an action result, send a fresh frame as soon as the
  1-frame-per-second spacing allows, so the model sees the outcome.
- **Coordinates**: the model receives tool coordinates normalized to 0–1000
  across the captured frame (x right, y down). The app maps them to global
  display points using the captured frame's pixel size and the display's
  scale factor, so the model never has to reason about pixels vs points.
  Normalized coordinates are described in the system prompt and every tool
  schema.
- **Screens include the user's overlay?** No. The overlay window sets
  `sharingType = .none` so ScreenCaptureKit excludes the agent's own bar.
- **Permissions**: Screen Recording (ScreenCaptureKit), Accessibility (CGEvent
  posting + global event tap), Microphone (AVAudioEngine). Missing permissions
  are checked at session start and shown in onboarding with buttons that open
  the exact System Settings pane and a "Re-check" / "Relaunch" button.
  Rebuilding an ad-hoc-signed app may reset TCC grants; onboarding is shown
  again in that case, and the docs note the re-grant step.
- **Privacy note shown in onboarding**: in voice mode the screen image, audio
  and commands are streamed to Google's Gemini API; the free tier may use
  traffic to improve Google products. This is stated in plain words before
  the user enables a session.

## Parts of the how (as decided)

### 1. Modules

- **SkydiveCore** (library, no UI, unit-testable)
  - Coordinate mapping (normalized 0–1000 ↔ global display points; handles
    Retina scale and the frame's pixel vs point size).
  - Key name → virtual keycode + modifier flags tables.
  - Tool schema definitions (JSON for Gemini `function_declarations`) and
    decoding of incoming `tool_call` arguments into typed actions.
  - Frame encoder (downscale to ≤1280 px long edge, JPEG encode at quality
    0.8) and change detector (pixel-diff threshold).
  - System prompt / session setup builder.
  - Session state machine: `idle → starting → listening → acting → listening
    → stopping → idle`, plus `error(reason)`; pure transitions so they can be
    tested.
- **SkydiveApp** (executable)
  - Menu bar item + global hotkey (⌥Space, configurable) via Carbon
    `RegisterEventHotKey` (no Accessibility needed for the hotkey itself).
  - Overlay bar: non-activating floating `NSPanel` at top-center
    (`.statusBar` level), SwiftUI content — status dot, status line, transcript
    bubbles (last few lines), text field + Send, mic mute/unmute, Stop
    button. Hidden from screen capture and from the Dock (`LSUIElement`).
  - `ScreenCaptureService`: ScreenCaptureKit stream of the main display →
    latest frame as `CGImage` → Core frame encoder → thumbnails for the
    websocket.
  - `AudioCaptureService`: `AVAudioEngine` mic tap → float32 → resample to
    16 kHz mono → 16-bit PCM chunks.
  - `GeminiLiveSession`: WebSocket client; sends setup (model, tools, system
    prompt, audio transcription config), streams audio/video, receives
    transcripts (input + output), `tool_call`, `turn_complete`,
    `interruption`, errors. Reconnects once on a dropped connection and shows
    "Connection lost — reconnecting…"; after a second failure the session ends
    with an error message.
  - `ActionExecutor`: performs one action at a time on a serial queue using
    CGEvent / NSWorkspace / NSPasteboard; returns a short result string for the
    function response; stops queued actions immediately on session stop.
  - `SessionController`: owns the lifecycle (permission checks → connect →
    capture on → listening → stop → teardown); the single place that starts
    and stops everything.
  - `SettingsView`: API key (SecureField → Keychain, "Test key" button),
    model id, hotkey, privacy text, "Run dry-run self check".
  - `PermissionOnboardingView`: checklist of the three permissions with
    status, "Open Settings" buttons, "Re-check".
  - `KillSwitch`: Esc Esc monitor (a `CGEvent` tap for keyDown, listen-only)
    active only during a session, plus Stop button and hotkey toggle.
  - `DebugLog`: `~/Library/Logs/Skydive.log` — session events, tool calls,
    errors; never API keys or audio/screen contents (frame sizes and hashes
    only).
- **SkydiveCoreTests**: Swift Testing/XCTest unit tests for the pure logic
  above.

### 2. Tools exposed to the model

All coordinates are normalized 0–1000 integers over the frame the model
just saw. Every tool returns a short text result; errors are returned as the
function response so the model can react.

| Tool | Args | Behaviour |
|---|---|---|
| `click` | `x, y` | Move cursor to point, left click. |
| `double_click` | `x, y` | Move, double left click. |
| `right_click` | `x, y` | Move, right click. |
| `drag` | `from_x, from_y, to_x, to_y` | Smooth left-button drag over ~300 ms. |
| `scroll` | `x, y, direction (up/down/left/right), amount` | Move to point, scroll (amount in lines, clamped 1–50). |
| `type_text` | `text` | Put text on the pasteboard, send ⌘V, restore previous pasteboard contents best-effort. |
| `press_key` | `key, modifiers` | Key name (`return`, `tab`, `esc`, `space`, `delete`, arrows, a–z, 0–9, `f1`–`f12`, etc.) + modifiers subset of `cmd`, `opt`, `ctrl`, `shift`. |
| `open_app` | `name` | Launch a named app (Spotlight-style name match); error with a short hint if not found. |
| `open_url` | `url` | Open URL in the default browser; only `http`/`https`. |
| `wait` | `seconds` | Wait 0.2–5 s (for UI transitions). |
| `finish` | `summary` | Model declares the task done; overlay shows the summary and stops acting. |

Function declarations are marked to block further model output until the
function response arrives (the "blocking" behaviour in the Live API), so the
model never fires a second action on stale screen state. Exceptions: `wait`
and `finish` behave the same way for simplicity.

### 3. The loop (voice mode)

1. Session starts: check permissions + key, open WebSocket, send setup
   (model, tools, system prompt, audio transcription), wait for
   `setupComplete`.
2. Start ScreenCaptureKit stream + mic capture. Send one frame immediately,
   then at most one frame per second while the screen changes.
3. Mic audio streams in ~100 ms chunks continuously.
4. Model hears the user (server VAD), decides to speak (transcript) and/or
   call tools. Each `tool_call` is executed by `ActionExecutor`; its result
   is sent back as a `tool_response`; overlay status line shows e.g.
   `click (420, 310)…`. A fresh frame is sent as soon as allowed (~1 s) so
   the model can verify.
5. If the user speaks while the model is acting, the API reports an
   interruption; pending tool calls for the interrupted turn are dropped, the
   queued actions are flushed, and the model re-plans. Any action already
   dispatched finishes (single atomic events, <100 ms).
6. `finish` (or Stop) ends the task; the session stays listening for the next
   instruction until the user stops the session.

Latency expectation: the model starts reacting within about a second of the
user pausing, and each action round-trip is roughly 1–2 s because of the
1 FPS video limit. State this honestly in the README; it is a true Skydive
loop on a slower pipeline.

### 4. Safety and control

- Kill switch: Esc Esc / Stop button / hotkey toggle / menu bar Stop. On
  stop: close WebSocket, stop capture and mic, drop queued actions, hide
  overlay. Nothing executes after stop.
- Before executing, the overlay always names the action being performed
  (e.g. `Typing…`, `Clicking (512, 733)`).
- The system prompt instructs the model to announce what it is about to do
  in one short sentence, to ask before destructive or irreversible actions
  (deleting, sending messages, purchases, overwriting files), and never to
  enter credentials or passwords (if a login appears, it asks the user to
  take over). Password/secure-field detection is **not** a hard guard in v1;
  it's prompt-level guidance. Listed as a known limitation.
- The model's actions go through the same input path as a human (no
  privileged APIs beyond posting events), so it can only do what the user
  could do.
- No shell tool; `open_url` restricts to http/https.
- Max one in-flight action; jobs are serialized; each action has a timeout;
  cursor teleports are animated (~120–300 ms) so the user can see it coming
  and interrupt.

### 5. Failure handling

- Missing permission or key → session never starts; onboarding/settings
  opens and explains exactly what's missing.
- WebSocket drops → one automatic reconnect with the same setup; capture and
  audio continue; overlay says `Reconnecting…`. Second failure → session
  ends, error shown.
- API errors (401 bad key, quota/429, unsupported model, region) → error
  message in the overlay + log; for key/quota errors, a button to open
  Settings.
- Action failures (e.g. pasteboard, no such app) → returned to the model;
  the model decides what to do next; the user sees the result short line.
- Screen capture produces only changed frames; if no frame changes and the
  model asks for a fresh look, the next scheduled frame is still sent after
  the model's request (change detection is skipped for one frame after an
  action result).

### 6. Testing and verification

- **Unit** (`swift test` on SkydiveCore): coordinate mapping (including
  Retina and non-Retina factors, 0 and 1000 edges, clamping), key tables
  (letters, digits, named keys, combos), tool JSON decode (valid, missing,
  out-of-range → clear error), frame encoder (resize math, JPEG under size
  budget, identical-frame detection), prompt/setup builder (tools present,
  model set), state machine transitions (start/stop/error paths).
- **Build**: `swift build`, `scripts/bundle.sh` → `build/Skydive.app`
  (Info.plist with `LSUIElement`, `NSMicrophoneUsageDescription`,
  `NSScreenCaptureUsageDescription`), `codesign --force --deep -s -`,
  launch check.
- **Manual E2E against the real Gemini API** (needs the user's key):
  1. Fresh-machine onboarding: all three permissions, key entry, key test.
  2. "Open Notes and create a new note that says hello" — verify click/type
     path end-to-end.
  3. "In Notes, write a three-line grocery list" — multi-step, typing.
  4. "Open Safari and search for the weather in my city" — open app, click,
     type, Enter.
  5. "Scroll down" in a long page — scroll path.
  6. Interrupt: start a multi-step task, speak over it, verify it stops and
     re-plans.
  7. Stop paths: Stop button; Esc Esc; hotkey toggle; verify no clicks after
     stop.
  8. Typed instruction works and mixes with voice.
  9. Kill network mid-task → "Reconnecting…" then recovery; kill twice →
     clean error + teardown.
  10. Wrong API key → clear error, Settings opens.
- **Dry-run self check** (no key needed): Settings button replays a recorded
  tool-call script against the executor with the app unfocused in a safe
  scratch app, verifying overlay status, cursor events, and kill switch.
- Evidence: unit test output; bundle + launch; debug log lines and short
  screen recordings of the E2E steps; the user does one live confirmation on
  their own screen.

## What is left to the builder

- Exact Gemini Live API wire details (setup message fields for model
  response modalities, transcription config, video mime type and realtime
  input shapes, function declaration schema and the blocking/non-blocking
  flag, `tool_response` shape, interruption/turn-complete events, endpoint
  version): verify against the current Live API docs and a minimal echo
  session before wiring the full loop; keep all wire code in
  `GeminiLiveSession` behind the `BrainSession` protocol.
- Exact Swift APIs for excluding the overlay from ScreenCaptureKit and for
  the global event tap; adjust if a framework disputes the chosen approach.
- UI polish of the overlay pill (sizes, animation, dark/light mode).
- Exact default model id (`gemini-4-live` vs. `gemini-3.8-live` vs. a
  free-tier live model) once confirmed with the user's key; keep it in
  config with a working default.
- Prompt wording for reliability; test on real tasks.

## Assumptions and open items for the user

- **Assumption**: this is for personal use on this Mac, directory `~/skydive`,
  app name "Skydive" (bundle id `local.faizankhan.skydive`).
- **Assumption**: "voice replies" aren't needed; the agent shows text
  bubbles and works silently (needed to avoid echo; can be added later).
- **Needs the user**: a Google AI Studio API key (free key from
  aistudio.google.com/api-keys, or an existing Gemini key). The app can be
  built and tested up to the live-model boundary without one, but real E2E
  verification requires it.
- **Needs the user**: accepting three macOS permissions for this ad-hoc
  signed app, and possibly re-granting after rebuilds.
- **Known limitation stated to the user**: screen frames, mic audio and
  commands go to Google; free tier may use data to improve Google products.

## Risks

- **Live API behaviour may differ from docs**: mitigated by verifying with a
  minimal session first; BrainSession protocol keeps it swappable.
- **1 FPS video cap** makes the loop slower than Skydive: accepted; reflected
  in goals and README.
- **Ad-hoc signing resets TCC grants on rebuild**: re-grant via onboarding;
  documented.
- **Model misclicks**: prompt says verify with the next frame; overlay shows
  the action; kill switch always available.
- **Overlay captured in its own frames**: exclude via `sharingType = .none`;
  verify visually in the first screen frame.
- **Free-tier limits** (e.g. 20 requests/day for some free live models)
  could cut sessions short: clear quota error; user can use a paid key or a
  model with a higher free limit.
- **Focus stealing by our overlay**: non-activating panel, never key; text
  input is the only intentional focus.
