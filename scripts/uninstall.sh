#!/bin/bash
# Remove the LaunchAgent, restore Chrome's original helpers, delete installed files.
set -euo pipefail

SUPPORT="$HOME/Library/Application Support/LegacyMetalShim"
AGENT_LABEL="local.legacymetalshim"
AGENT="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
APP="${1:-/Applications/Google Chrome.app}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
rm -f "$AGENT"

PATCH="$SUPPORT/bin/patch.sh"
[[ -x "$PATCH" ]] || PATCH="$ROOT/scripts/patch.sh"
"$PATCH" --uninstall "$APP"

rm -rf "$SUPPORT"
echo "Uninstalled. Quit and reopen Chrome."
