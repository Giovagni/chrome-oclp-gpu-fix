#!/bin/bash
# Launch a throwaway browser profile and report which WebGL renderer it gets,
# whether WebGL draws render, and whether WebGPU compute works.
# Does not touch your real profile.
#
# Usage: check.sh [path/to/Browser.app]   (default: Google Chrome)
set -euo pipefail

APP="${1:-/Applications/Google Chrome.app}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXE="$APP/Contents/MacOS/$(defaults read "$APP/Contents/Info" CFBundleExecutable)"
PROFILE="$(mktemp -d)"
PORT=$((9300 + RANDOM % 500))
PID=""
trap '[[ -n "$PID" ]] && kill "$PID" 2>/dev/null; sleep 1; rm -rf "$PROFILE"' EXIT

"$EXE" --user-data-dir="$PROFILE" --remote-debugging-port=$PORT \
  --no-first-run --no-default-browser-check --use-mock-keychain \
  "file://$ROOT/tests/webgl_probe.html" >/dev/null 2>&1 &
PID=$!

PROBE="file://$ROOT/tests/webgl_probe.html"
RESULT=""
for i in $(seq 1 30); do
  TARGETS=$(curl -s "localhost:$PORT/json" || true)
  RESULT=$(echo "$TARGETS" | grep -o 'RES [^"]*' | head -1 | sed 's/&quot;/"/g' || true)
  [[ -n "$RESULT" ]] && break
  # Some browsers (e.g. Cra) ignore a URL on the command line: open the probe
  # through the DevTools endpoint instead.
  if ((i >= 5)) && [[ -n "$TARGETS" && "$TARGETS" != *webgl_probe.html* ]]; then
    curl -s -X PUT "localhost:$PORT/json/new?$PROBE" >/dev/null || true
  fi
  sleep 1
done

echo "$(basename "$APP" .app): ${RESULT:-timed out waiting for the probe page}"
if [[ "$RESULT" == *'"compute":"ok"'* ]]; then
  echo "WebGPU compute: OK"
elif [[ "$RESULT" == *'"compute"'* ]]; then
  echo "WebGPU compute: not working (see result above)"
fi
if [[ "$RESULT" == *"ANGLE Metal Renderer"* && "$RESULT" == *'"draw":"ok"'* ]]; then
  echo "OK: GPU acceleration is active and WebGL draws render."
elif [[ "$RESULT" == *"ANGLE Metal Renderer"* ]]; then
  echo "FAIL: WebGL is on the GPU but draw calls produce no pixels." >&2
  exit 1
else
  echo "FAIL: the browser is not using the GPU." >&2
  exit 1
fi
