#!/bin/bash
# Patch (or restore) the helpers that host the GPU process in Chromium-based
# browsers (Google Chrome, Brave, ...) so they load liblegacymetalshim.dylib.
#
# Only the GPU-hosting helper bundles are touched. The browser executable and
# its framework keep the vendor's signature; each patched helper is re-signed
# ad hoc. Original helper bundles are backed up once per browser version and
# restored verbatim by --uninstall.
#
# Usage: patch.sh [--uninstall] [--quiet] [path/to/Browser.app ...]
#   With no app paths, every supported browser found in /Applications is handled.
#
# Safe to run while the browser is open: the helper executable is swapped with
# an atomic rename, and an already-patched version is skipped. The change takes
# effect the next time the browser starts.
set -euo pipefail

SUPPORT="${LEGACYMETAL_HOME:-$HOME/Library/Application Support/LegacyMetalShim}"
LIBDIR="${LEGACYMETAL_LIBDIR:-$SUPPORT/lib}"
BACKUP="${LEGACYMETAL_BACKUP:-$SUPPORT/backup}"
SHIM="$LIBDIR/liblegacymetalshim.dylib"
LAUNCHER="$LIBDIR/gpu_launcher"

# Browsers picked up automatically when no app path is given.
KNOWN_APPS=(
  "Google Chrome" "Google Chrome Beta" "Google Chrome Dev" "Google Chrome Canary"
  "Brave Browser" "Brave Browser Beta" "Brave Browser Nightly"
  "Chromium"
)
# Helper variants that can host --type=gpu-process (prefixed with the product name).
HELPER_SUFFIXES=("Helper (GPU)" "Helper (Aperitif)" "Helper (Aperitif GPU)")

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

APPS=("$@")
if [[ ${#APPS[@]} -eq 0 ]]; then
  for name in "${KNOWN_APPS[@]}"; do
    [[ -d "/Applications/$name.app" ]] && APPS+=("/Applications/$name.app")
  done
fi

log() { [[ $QUIET == 1 ]] || echo "$@"; }
stamp() { date "+%Y-%m-%d %H:%M:%S"; }
# Ad-hoc sign; show real errors but not codesign's routine "replacing existing signature".
sign() {
  local out
  if ! out="$(codesign --force --sign - "$@" 2>&1)"; then
    echo "codesign failed for ${*: -1}:" >&2
    echo "$out" | grep -v "replacing existing signature" >&2
    return 1
  fi
}

if [[ ${#APPS[@]} -eq 0 ]]; then
  log "no supported browser found in /Applications"
  exit 0
fi

BUILD_ID=""
if [[ $MODE == install ]]; then
  [[ -f "$SHIM" && -f "$LAUNCHER" ]] || { echo "shim not installed in $LIBDIR (run install.sh)" >&2; exit 1; }
  BUILD_ID="$(cat "$SHIM" "$LAUNCHER" | shasum -a 256 | cut -c1-16)"
fi

# v1.0.0 kept Chrome backups directly under $BACKUP/<version>; move them under
# $BACKUP/Google Chrome/ so every browser has its own folder.
shopt -s nullglob
for old in "$BACKUP"/[0-9]*.[0-9]*; do
  [[ -d "$old" ]] || continue
  mkdir -p "$BACKUP/Google Chrome"
  mv "$old" "$BACKUP/Google Chrome/"
done

changed=0

patch_app() {
  local app="$1"
  local fwdir product
  fwdir=("$app"/Contents/Frameworks/*" Framework.framework")
  if [[ ${#fwdir[@]} -ne 1 ]]; then
    log "skip $app: Chromium framework not found"
    return
  fi
  product="$(basename "${fwdir[0]}" " Framework.framework")"

  local vdir version suffix name bundle macos exe saved marker ents
  for vdir in "${fwdir[0]}"/Versions/*/; do
    vdir="${vdir%/}"
    [[ -L "$vdir" ]] && continue  # "Current" symlink
    version="$(basename "$vdir")"
    for suffix in "${HELPER_SUFFIXES[@]}"; do
      name="$product $suffix"
      bundle="$vdir/Helpers/$name.app"
      macos="$bundle/Contents/MacOS"
      exe="$macos/$name"
      [[ -f "$exe" ]] || continue
      saved="$BACKUP/$product/$version/$name.app"
      marker="$BACKUP/$product/$version/$name.patched"

      if [[ $MODE == uninstall ]]; then
        [[ -f "$exe.real" ]] || continue
        if [[ -d "$saved" ]]; then
          rm -rf "$bundle.restore" && ditto "$saved" "$bundle.restore"
          rm -rf "$bundle" && mv "$bundle.restore" "$bundle"
          echo "$(stamp) restored $product $version/$suffix (original signature)"
        else
          mv -f "$exe.real" "$exe"
          rm -f "$macos/liblegacymetalshim.dylib"
          sign "$bundle"
          echo "$(stamp) restored $product $version/$suffix (no backup; reinstall the browser for its original signature)"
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
        rm -f "$exe.real.tmp"
        cp "$exe" "$exe.real.tmp"
        xattr -c "$exe.real.tmp"  # codesign refuses quarantine/FinderInfo xattrs (e.g. apps copied from a DMG)
        if [[ -s "$ents" ]]; then
          sign --entitlements "$ents" "$exe.real.tmp"
        else
          sign "$exe.real.tmp"
        fi
        rm -f "$ents"
        mv -f "$exe.real.tmp" "$exe.real"
      fi

      cp -f "$SHIM" "$macos/liblegacymetalshim.dylib.tmp"
      mv -f "$macos/liblegacymetalshim.dylib.tmp" "$macos/liblegacymetalshim.dylib"
      cp -f "$LAUNCHER" "$exe.tmp"
      mv -f "$exe.tmp" "$exe"  # atomic: new GPU processes get the launcher from here on
      xattr -cr "$bundle" 2>/dev/null || true
      sign "$bundle"
      mkdir -p "$(dirname "$marker")"
      echo "$BUILD_ID" >"$marker"
      echo "$(stamp) patched $product $version/$suffix"
      changed=1
    done
  done
}

for app in "${APPS[@]}"; do
  if [[ -d "$app" ]]; then
    patch_app "$app"
  else
    echo "not found: $app" >&2
  fi
done

if [[ $MODE == uninstall ]]; then
  [[ $changed == 1 ]] || log "nothing to restore"
else
  [[ $changed == 1 ]] || log "already patched"
fi
