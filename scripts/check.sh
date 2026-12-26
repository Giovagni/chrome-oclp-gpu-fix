#!/bin/bash
# Launch a throwaway Chrome profile and report which WebGL renderer it gets.
# Does not touch your real profile. Usage: check.sh [path/to/Google Chrome.app]
set -euo pipefail

APP="${1:-/Applications/Google Chrome.app}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="$(mktemp -d)"
PORT=$((9300 + RANDOM % 500))
trap 'kill "$PID" 2>/dev/null || true; sleep 1; rm -rf "$PROFILE"' EXIT

"$APP/Contents/MacOS/Google Chrome" --user-data-dir="$PROFILE" --remote-debugging-port=$PORT \
  --no-first-run --no-default-browser-check --use-mock-keychain \
  "file://$ROOT/tests/webgl_probe.html" >/dev/null 2>&1 &
PID=$!

for _ in $(seq 1 30); do
  RESULT=$(curl -s "localhost:$PORT/json" | grep -o 'RES [^"]*' | head -1 | sed 's/&quot;/"/g' || true)
  [[ -n "$RESULT" ]] && break
  sleep 1
done

echo "${RESULT:-timed out waiting for the probe page}"
if [[ "$RESULT" == *"ANGLE Metal Renderer"* ]]; then
  echo "OK: GPU acceleration is active."
else
  echo "FAIL: Chrome is not using the GPU." >&2
  exit 1
fi
