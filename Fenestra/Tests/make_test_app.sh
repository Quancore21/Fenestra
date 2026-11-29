#!/bin/bash
# Builds a synthetic arm64 macOS Test.app for the converter integration test
# (Fenestra/Tests/test_converter.m). Needs Xcode (macOS / GitHub Actions runner).
# usage: Fenestra/Tests/make_test_app.sh <output-dir>
set -euo pipefail
OUT="${1:?output dir}"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

cat > "$OUT/main.c" <<'EOF'
int main(void) { return 0; }
EOF

xcrun clang -arch arm64 -Wl,-headerpad_max_install_names \
  -o "$OUT/Contents/MacOS/Test" "$OUT/main.c"

cat > "$OUT/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Test</string>
<key>CFBundleIdentifier</key><string>app.fenestra.test</string>
<key>CFBundleName</key><string>Test</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
<key>LSMinimumSystemVersion</key><string>11.0</string>
</dict></plist>
EOF

echo "built $OUT"
