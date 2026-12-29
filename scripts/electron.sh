#!/bin/bash
# Opt-in GPU fix for Electron apps (Electron 44+ / Chromium 152+).
#
# Usage:
#   electron.sh add    "/Applications/Some App.app"   patch the app and keep it patched after updates
#   electron.sh remove "/Applications/Some App.app"   restore the original app and stop re-patching it
#   electron.sh list                                   show the apps that are kept patched
#
# Requires install.sh to have been run first (it installs the shim and the
# background agent that re-applies the patch when an app updates itself).
set -euo pipefail

SUPPORT="$HOME/Library/Application Support/LegacyMetalShim"
LIST="$SUPPORT/electron-apps.txt"
PATCH="$SUPPORT/bin/patch.sh"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

usage() { sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//'; exit 64; }

cmd="${1:-}"
[[ -n "$cmd" ]] || usage

if [[ "$cmd" == list ]]; then
  [[ -s "$LIST" ]] && cat "$LIST" || echo "no Electron apps added"
  exit 0
fi

[[ $# -eq 2 ]] || usage
app="${2%/}"
[[ -d "$app" ]] || { echo "not found: $app" >&2; exit 1; }
app="$(cd "$app" && pwd)"
fw="$app/Contents/Frameworks/Electron Framework.framework"
[[ -d "$fw" ]] || { echo "$app is not an Electron app" >&2; exit 1; }

case "$cmd" in
  add)
    [[ -x "$PATCH" ]] || { echo "run scripts/install.sh first" >&2; exit 1; }
    version="$(defaults read "$fw/Resources/Info.plist" CFBundleVersion 2>/dev/null || echo "?")"
    major="${version%%.*}"
    if [[ ! "$major" =~ ^[0-9]+$ ]] || ((major < 44)); then
      echo "$(basename "$app") uses Electron $version, which still has the OpenGL backend:"
      echo "its GPU acceleration already works and this patch would make it worse. Not added."
      exit 0
    fi
    # Use the repo's current patch.sh so an updated checkout is applied right away.
    install -m 755 "$ROOT/scripts/patch.sh" "$PATCH"
    "$PATCH" "$app"
    touch "$LIST"
    grep -qxF "$app" "$LIST" || echo "$app" >>"$LIST"
    echo "Added. Quit $(basename "$app" .app) completely (Cmd+Q) and reopen it."
    ;;
  remove)
    "$ROOT/scripts/patch.sh" --uninstall "$app"
    if [[ -f "$LIST" ]]; then
      grep -vxF "$app" "$LIST" >"$LIST.tmp" || true
      mv -f "$LIST.tmp" "$LIST"
    fi
    echo "Removed. Quit and reopen the app."
    ;;
  *) usage ;;
esac
