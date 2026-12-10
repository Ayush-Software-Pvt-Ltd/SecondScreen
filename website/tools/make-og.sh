#!/bin/bash
# Renders assets/img/og-image.png (1200x630) from tools/og.html, using the hero drawing from index.html.
# Needs Google Chrome and pngquant. Run from anywhere.
set -euo pipefail
cd "$(dirname "$0")/.."
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
BUILD="tools/.og-build.html"
trap 'rm -f "$BUILD"' EXIT

python3 - "$BUILD" <<'PY'
import re, sys
page = open("index.html", encoding="utf-8").read()
start = page.index('<div class="scene"')
depth, i = 0, start
for m in re.finditer(r"<div\b|</div>", page[start:]):
    depth += 1 if m.group() == "<div" else -1
    if depth == 0:
        end = start + m.end(); break
scene = page[start:end]
template = open("tools/og.html", encoding="utf-8").read()
open(sys.argv[1], "w", encoding="utf-8").write(template.replace("<!--SCENE-->", scene))
PY

"$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
  --window-size=1200,630 --allow-file-access-from-files \
  --screenshot="$PWD/assets/img/og-image.png" "file://$PWD/$BUILD" 2>/dev/null
pngquant --force --skip-if-larger --quality 80-95 --output assets/img/og-image.png assets/img/og-image.png || true
sips -g pixelWidth -g pixelHeight assets/img/og-image.png | tail -2
python3 tools/stamp-assets.py
