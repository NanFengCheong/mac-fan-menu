#!/bin/bash
# Build Fan Menu: no Xcode project, no dependencies, one binary per target.
set -euo pipefail
cd "$(dirname "$0")"

APP=FanMenu
OUT=build
ARCH="${ARCH:-$(uname -m)}"
SWIFT_FLAGS=(-O -swift-version 5 -target "${ARCH}-apple-macos13.0" -Xlinker -dead_strip)

rm -rf "$OUT/$APP.app"
mkdir -p "$OUT/$APP.app/Contents/MacOS" "$OUT/$APP.app/Contents/Helpers" "$OUT/$APP.app/Contents/Resources"

echo "==> app ($ARCH)"
swiftc "${SWIFT_FLAGS[@]}" Sources/*.swift -o "$OUT/$APP.app/Contents/MacOS/$APP"

echo "==> helper ($ARCH)"
swiftc "${SWIFT_FLAGS[@]}" Sources/SMC.swift Helper/main.swift -o "$OUT/$APP.app/Contents/Helpers/fanmenu-helper"

cp Support/Info.plist "$OUT/$APP.app/Contents/Info.plist"
printf 'APPL????' > "$OUT/$APP.app/Contents/PkgInfo"

strip "$OUT/$APP.app/Contents/MacOS/$APP" 2>/dev/null || true
strip "$OUT/$APP.app/Contents/Helpers/fanmenu-helper" 2>/dev/null || true

codesign --force --timestamp=none --sign - "$OUT/$APP.app/Contents/Helpers/fanmenu-helper"
codesign --force --timestamp=none --sign - "$OUT/$APP.app"

echo "==> sizes"
du -sh "$OUT/$APP.app"
ls -l "$OUT/$APP.app/Contents/MacOS/$APP" "$OUT/$APP.app/Contents/Helpers/fanmenu-helper" | awk '{print $5, $NF}'

if [[ "${1:-}" == "install-helper" ]]; then
    echo "==> installing setuid helper (password dialog)"
    sudo install -o root -g wheel -m 4755 "$OUT/$APP.app/Contents/Helpers/fanmenu-helper" /usr/local/bin/fanmenu-helper
    ls -l /usr/local/bin/fanmenu-helper
fi
