#!/usr/bin/env bash
set -euo pipefail

CONFIG="release"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug)
      CONFIG="debug"
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/bundle.sh [--debug]

Builds LoomApp, packages build/Loom.app with Info.plist, and ad-hoc signs it.
  --debug    Build with Swift debug configuration (default: release)
EOF
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      echo "Usage: scripts/bundle.sh [--debug]" >&2
      exit 1
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

APP_DIR="$REPO_ROOT/build/Loom.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
PLIST_PATH="$CONTENTS_DIR/Info.plist"
EXECUTABLE_PATH="$MACOS_DIR/Loom"

echo "Building LoomApp ($CONFIG)..."
swift build -c "$CONFIG" --product LoomApp

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BUILT_BINARY="$BIN_DIR/LoomApp"

if [[ ! -x "$BUILT_BINARY" ]]; then
  echo "Error: expected executable at '$BUILT_BINARY'" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"

cp "$BUILT_BINARY" "$EXECUTABLE_PATH"
chmod +x "$EXECUTABLE_PATH"

cat > "$PLIST_PATH" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Loom</string>
	<key>CFBundleExecutable</key>
	<string>Loom</string>
	<key>CFBundleIdentifier</key>
	<string>local.faizankhan.loom</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Loom</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>Loom streams microphone audio (16 kHz PCM) to Google's Gemini Live API during active voice-control sessions.</string>
	<key>NSScreenCaptureUsageDescription</key>
	<string>Loom captures main-display screen frames (up to 1 FPS) and streams them to Google's Gemini Live API during active sessions so the agent can see your screen.</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
</dict>
</plist>
EOF

echo "Validating Info.plist..."
plutil -lint "$PLIST_PATH"

echo "Ad-hoc signing $APP_DIR..."
codesign --force --deep -s - "$APP_DIR"

echo "Verifying code signature..."
codesign --verify --deep --strict "$APP_DIR"

echo "Bundled successfully: $APP_DIR"
