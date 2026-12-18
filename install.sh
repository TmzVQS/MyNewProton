#!/bin/bash
# Builds MyNewProton and installs it into /Applications.
set -euo pipefail
cd "$(dirname "$0")"
DEST="${1:-/Applications}"

./build.sh release

echo "▸ Installation dans ${DEST}…"
if pgrep -x MyNewProton >/dev/null; then
    osascript -e 'quit app "MyNewProton"' 2>/dev/null || pkill -x MyNewProton || true
    sleep 2
fi
rm -rf "${DEST}/MyNewProton.app"
cp -R dist/MyNewProton.app "${DEST}/MyNewProton.app"
echo "✓ Installé : ${DEST}/MyNewProton.app"
