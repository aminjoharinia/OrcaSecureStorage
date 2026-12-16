#!/bin/bash
# Renders the README images (PNG, 2x) from the HTML files in this folder.
set -e
cd "$(dirname "$0")"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
PROFILE="$(mktemp -d)"
for i in banner:400 how_it_works:510 performance:700; do
  "$CHROME" --headless --user-data-dir="$PROFILE" --hide-scrollbars --force-device-scale-factor=2 \
    --window-size="1200,${i#*:}" --screenshot="$(cd .. && pwd)/${i%%:*}.png" "file://$PWD/${i%%:*}.html"
done
