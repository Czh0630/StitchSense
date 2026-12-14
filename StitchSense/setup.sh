#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -x .venv/bin/python3 ]]; then
  python3 -m venv --system-site-packages .venv
fi
if ! .venv/bin/python3 -c 'import numpy as np; assert (1,26) <= tuple(map(int,np.__version__.split(".")[:2])) < (3,0)' 2>/dev/null; then
  .venv/bin/python3 -m pip install 'numpy>=1.26,<3'
fi

app="usb_receiver/build/StitchSense USB.app"
mkdir -p "$app/Contents/MacOS" usb_receiver/build/module-cache
flags=(-fobjc-arc -fmodules -Wall -Wextra -Wno-unused-function -Wno-unused-parameter
       -fmodules-cache-path="$PWD/usb_receiver/build/module-cache" -mmacosx-version-min=13.0
       -framework Cocoa -framework IOKit)
cp usb_receiver/Info.plist "$app/Contents/"
xcrun clang "${flags[@]}" wireless_receiver/main.m -o "$app/Contents/MacOS/StitchSenseUSB"
codesign --force --sign - "$app"
"$app/Contents/MacOS/StitchSenseUSB" --self-test
printf 'Built %s\n' "$app"
