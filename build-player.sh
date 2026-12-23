#!/usr/bin/env bash
# Build only public web assets. The server selects this build at startup.
set -euo pipefail
cd "$(dirname "$0")/frontend"
export PATH="$PATH:$HOME/.local/opt/flutter/bin"
if ! command -v flutter >/dev/null; then
    echo "Add Flutter to PATH first. See docs/MOBILE_SETUP.md." >&2
    exit 1
fi
flutter build web --release --base-href /player/ --no-web-resources-cdn \
    --output "$PWD/build/phone"
echo "Start or restart the backend to serve the full app at /player/."
