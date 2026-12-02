#!/bin/bash
# Builds the Fenestra shim frameworks for iOS (arm64). Needs Xcode (macOS / GitHub Actions macos runner).
# usage: Fenestra/Shims/build.sh <output-dir>      e.g. .../LiveContainer.app/Fenestra/Shims
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:?output dir}"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p "$OUT"

build_fw () {   # name  [source files...]  [extra linker flags...]
  local NAME="$1"; shift
  local FW="$OUT/$NAME.framework"
  rm -rf "$FW"; mkdir -p "$FW"
  xcrun --sdk iphoneos clang -arch arm64 -isysroot "$SDK" -miphoneos-version-min=15.0 \
      -fobjc-arc -fmodules -dynamiclib -O2 \
      -install_name "@rpath/$NAME.framework/$NAME" \
      -framework Foundation -framework UIKit -framework QuartzCore \
      "$@" -o "$FW/$NAME"
  cat > "$FW/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>app.fenestra.shim.$NAME</string>
<key>FenestraShim</key><true/>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>15.0</string>
</dict></plist>
PLIST
}

# Stub frameworks generated from the macOS SDK .tbd files.  Every exported
# symbol of the framework (including all sub-frameworks of an umbrella like
# Carbon) becomes a "log + return 0" stub, a real constant string, or an
# empty ObjC class, so apps that link macOS-only frameworks (Unity and
# friends) load instead of aborting with "Library not loaded"/"Symbol not
# found"; unimplemented symbols are logged at use time (stderr and
# FNUnimplementedLog.txt in the app bundle).  There is no compiler on the
# device - shims are built once, here.
STUB_SRC="$(mktemp -d)"
trap 'rm -rf "$STUB_SRC"' EXIT
python3 "$HERE/generate_stubs.py" "$STUB_SRC" --appkit-source "$HERE/AppKit.m" --overlays "$OUT"
for NAME in Carbon SecurityFoundation OpenGL Quartz; do
  build_fw "$NAME" "$STUB_SRC/$NAME.m" -Xlinker -reexport_framework -Xlinker Foundation
done

# AppKit: the hand-written shim merged with the generated symbol stubs.
# The stubs are emitted weak, so the real NSApplication/NSWindow/... code
# above wins the link; classes already defined in AppKit.m are excluded by
# the generator (duplicate class symbols are a link error).
build_fw AppKit "$HERE/AppKit.m" "$STUB_SRC/AppKitStubs.m" \
    -Xlinker -reexport_framework -Xlinker Foundation

# Overlay frameworks for system frameworks iOS ships in a TRIMMED form
# (macOS exports more symbols than iOS).  The overlay re-exports the real
# iOS framework (every symbol the device has keeps working through the
# re-export) and adds the macOS-only symbols (the macOS-minus-iOS tbd
# diff) TRANSPARENTLY: each stub resolves the original system symbol at
# load time and forwards to it; the logging fallback runs only when the
# original genuinely does not exist.  The converter rewrites dependencies
# from /System/Library/... to these.
for NAME in Security AVFoundation CoreGraphics CoreVideo; do
  build_fw "$NAME" "$STUB_SRC/${NAME}Overlay.m" \
      -Xlinker -reexport_framework -Xlinker "$NAME"
done

# CoreServices additionally re-exports the real iOS libm: macOS
# CoreServices.tbd exports the fenv symbols (_FE_DFL_ENV, _fesetenv,
# _fegetenv - UnityPlayer's fenv imports carry a CoreServices two-level
# ordinal, the 2026-12-02 device launch log) while the iOS one does not.
# Through the re-export the guest binds them to the REAL system libm,
# not to stubs (the generator excludes these symbols from the overlay
# source, so there is no duplicate-symbol clash at this link).
# usr/lib/libm.tbd is the libm tbd in the iPhoneOS SDK (there is no
# usr/lib/system/libsystem_m.tbd; libm.tbd's install-name is
# libsystem_m.dylib).
build_fw CoreServices "$STUB_SRC/CoreServicesOverlay.m" \
    -Xlinker -reexport_framework -Xlinker CoreServices \
    -Xlinker -reexport_library -Xlinker "$SDK/usr/lib/libm.tbd"

echo "built shims in $OUT"
