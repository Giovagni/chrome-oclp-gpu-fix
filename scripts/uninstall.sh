#!/bin/bash
# Remove the LaunchAgent, restore the browsers' original helpers, delete installed files.
#
# Usage: uninstall.sh [path/to/Browser.app ...]   (default: all supported browsers in /Applications)
set -euo pipefail

SUPPORT="$HOME/Library/Application Support/LegacyMetalShim"
AGENT_LABEL="local.legacymetalshim"
AGENT="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
rm -f "$AGENT"

# Use the repo's script: it knows every backup layout, including older ones.
"$ROOT/scripts/patch.sh" --uninstall "$@"

rm -rf "$SUPPORT"
echo "Uninstalled. Quit and reopen the browser."
