#!/bin/bash
# Builds the Fenestra shim frameworks for iOS (arm64). Needs Xcode (macOS / GitHub Actions macos runner).
# usage: Fenestra/Shims/build.sh <output-dir>      e.g. .../LiveContainer.app/Fenestra/Shims
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:?output dir}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$OUT"

build_fw () {   # name  source  [extra linker flags...]
  local NAME="$1" SRC="$2"; shift 2
  local FW="$OUT/$NAME.framework"
  rm -rf "$FW"; mkdir -p "$FW"
  xcrun --sdk iphoneos clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
      -fobjc-arc -fmodules -dynamiclib -O2 \
      -install_name "@rpath/$NAME.framework/$NAME" \
      -framework Foundation -framework UIKit -framework QuartzCore \
      "$@" "$SRC" -o "$FW/$NAME"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>app.fenestra.shim.$NAME</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>15.0</string>
</dict></plist>
PLIST
}

# AppKit re-exports Foundation so that binaries that only link Cocoa still resolve NS* symbols.
build_fw AppKit "$HERE/AppKit.m" -Xlinker -reexport_framework -Xlinker Foundation

# Stub frameworks generated from the macOS SDK .tbd files (Carbon with all
# sub-frameworks, SecurityFoundation, OpenGL, Quartz).  Every exported symbol
# becomes a "log + return 0" stub or an empty ObjC class, so apps that link
# macOS-only frameworks (Unity and friends) load instead of aborting with
# "Library not loaded"; unimplemented symbols are logged at use time.
# There is no compiler on the device - shims are built once, here.
STUB_SRC="$(mktemp -d)"
trap 'rm -rf "$STUB_SRC"' EXIT
python3 "$HERE/generate_stubs.py" "$STUB_SRC"
for NAME in Carbon SecurityFoundation OpenGL Quartz; do
  build_fw "$NAME" "$STUB_SRC/$NAME.m" -Xlinker -reexport_framework -Xlinker Foundation
done

echo "built shims in $OUT"
