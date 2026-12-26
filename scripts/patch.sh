#!/bin/bash
# Patch (or restore) the Chrome helpers that host the GPU process so they load
# liblegacymetalshim.dylib.
#
# Only the helper bundles listed in HELPERS are touched. The browser
# executable and Google Chrome Framework keep Google's signature; each patched
# helper is re-signed ad hoc. Original helper bundles are backed up once per
# Chrome version and restored verbatim by --uninstall.
#
# Usage: patch.sh [--uninstall] [--quiet] [path/to/Google Chrome.app]
#
# Safe to run while Chrome is open: the helper executable is swapped with an
# atomic rename, and an already-patched version is skipped.
set -euo pipefail

SUPPORT="${LEGACYMETAL_HOME:-$HOME/Library/Application Support/LegacyMetalShim}"
LIBDIR="${LEGACYMETAL_LIBDIR:-$SUPPORT/lib}"
BACKUP="${LEGACYMETAL_BACKUP:-$SUPPORT/backup}"
SHIM="$LIBDIR/liblegacymetalshim.dylib"
LAUNCHER="$LIBDIR/gpu_launcher"
HELPERS=("Google Chrome Helper (GPU)" "Google Chrome Helper (Aperitif)" "Google Chrome Helper (Aperitif GPU)")

MODE=install
QUIET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --uninstall) MODE=uninstall ;;
    --quiet) QUIET=1 ;;
    -*) echo "unknown option $1" >&2; exit 64 ;;
    *) break ;;
  esac
  shift
done
APP="${1:-/Applications/Google Chrome.app}"

BUILD_ID=""
log() { [[ $QUIET == 1 ]] || echo "$@"; }
stamp() { date "+%Y-%m-%d %H:%M:%S"; }

[[ -d "$APP" ]] || { echo "Chrome not found at $APP" >&2; exit 1; }
if [[ $MODE == install ]]; then
  [[ -f "$SHIM" && -f "$LAUNCHER" ]] || { echo "shim not installed in $LIBDIR (run install.sh)" >&2; exit 1; }
fi

[[ $MODE == install ]] && BUILD_ID="$(cat "$SHIM" "$LAUNCHER" | shasum -a 256 | cut -c1-16)"

FW="$APP/Contents/Frameworks/Google Chrome Framework.framework/Versions"
shopt -s nullglob
changed=0

for vdir in "$FW"/*/; do
  vdir="${vdir%/}"
  [[ -L "$vdir" ]] && continue  # "Current" symlink
  version="$(basename "$vdir")"
  for name in "${HELPERS[@]}"; do
    bundle="$vdir/Helpers/$name.app"
    macos="$bundle/Contents/MacOS"
    exe="$macos/$name"
    [[ -f "$exe" ]] || continue
    saved="$BACKUP/$version/$name.app"
    marker="$BACKUP/$version/$name.patched"

    if [[ $MODE == uninstall ]]; then
      [[ -f "$exe.real" ]] || continue
      if [[ -d "$saved" ]]; then
        rm -rf "$bundle.restore" && ditto "$saved" "$bundle.restore"
        rm -rf "$bundle" && mv "$bundle.restore" "$bundle"
        echo "$(stamp) restored $version/$name (Google signature)"
      else
        mv -f "$exe.real" "$exe"
        rm -f "$macos/liblegacymetalshim.dylib"
        codesign --force --sign - "$bundle" 2>/dev/null
        echo "$(stamp) restored $version/$name (no backup; reinstall Chrome for Google's signature)"
      fi
      rm -f "$marker"
      changed=1
      continue
    fi

    # Already patched with the current shim build? Nothing to do.
    if [[ -f "$exe.real" && -f "$marker" && "$(cat "$marker")" == "$BUILD_ID" ]]; then
      continue
    fi

    if [[ ! -f "$exe.real" ]]; then
      if [[ ! -d "$saved" ]]; then
        mkdir -p "$(dirname "$saved")"
        ditto "$bundle" "$saved"
      fi
      ents="$(mktemp)"
      codesign -d --entitlements - --xml "$exe" >"$ents" 2>/dev/null || true
      cp -p "$exe" "$exe.real.tmp"
      if [[ -s "$ents" ]]; then
        codesign --force --sign - --entitlements "$ents" "$exe.real.tmp" 2>/dev/null
      else
        codesign --force --sign - "$exe.real.tmp" 2>/dev/null
      fi
      rm -f "$ents"
      mv -f "$exe.real.tmp" "$exe.real"
    fi

    cp -f "$SHIM" "$macos/liblegacymetalshim.dylib.tmp"
    mv -f "$macos/liblegacymetalshim.dylib.tmp" "$macos/liblegacymetalshim.dylib"
    cp -f "$LAUNCHER" "$exe.tmp"
    mv -f "$exe.tmp" "$exe"  # atomic: new GPU processes get the launcher from here on
    xattr -cr "$bundle" 2>/dev/null || true
    codesign --force --sign - "$bundle" 2>/dev/null
    echo "$BUILD_ID" >"$marker"
    echo "$(stamp) patched $version/$name"
    changed=1
  done
done

if [[ $MODE == uninstall ]]; then
  [[ $changed == 1 ]] || log "nothing to restore"
else
  [[ $changed == 1 ]] || log "already patched"
fi
