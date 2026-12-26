#!/bin/bash
# Build the shim, install it under ~/Library/Application Support/LegacyMetalShim,
# patch Chrome, and register a LaunchAgent that re-patches after Chrome updates.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SUPPORT="$HOME/Library/Application Support/LegacyMetalShim"
AGENT_LABEL="local.legacymetalshim"
AGENT="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
APP="${1:-/Applications/Google Chrome.app}"

[[ "$(uname -m)" == x86_64 ]] || { echo "This patch is for Intel Macs only." >&2; exit 1; }

make -C "$ROOT" >/dev/null
mkdir -p "$SUPPORT/lib" "$SUPPORT/bin" "$HOME/Library/LaunchAgents"
install -m 755 "$ROOT/build/liblegacymetalshim.dylib" "$SUPPORT/lib/"
install -m 755 "$ROOT/build/gpu_launcher" "$SUPPORT/lib/"
install -m 755 "$ROOT/scripts/patch.sh" "$SUPPORT/bin/"

"$SUPPORT/bin/patch.sh" "$APP"

FW="$APP/Contents/Frameworks/Google Chrome Framework.framework/Versions"
cat >"$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$SUPPORT/bin/patch.sh</string>
    <string>--quiet</string>
    <string>$APP</string>
  </array>
  <key>WatchPaths</key>
  <array>
    <string>$APP</string>
    <string>$FW</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>1800</integer>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>$SUPPORT/patch.log</string>
  <key>StandardErrorPath</key><string>$SUPPORT/patch.log</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"

echo
echo "Installed. Quit Chrome completely (Cmd+Q) and reopen it, then check chrome://gpu."
