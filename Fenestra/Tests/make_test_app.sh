#!/bin/bash
# Builds synthetic arm64 macOS test apps for the converter integration test
# (Fenestra/Tests/test_converter.m). Needs Xcode (macOS / GitHub Actions runner).
# usage: Fenestra/Tests/make_test_app.sh <output-dir>
#
# Produces:
#   <OUT>/Test.app         classic layout + a Unity-style dependency:
#                          exe at Contents/MacOS/Test, dylib at
#                          Contents/Frameworks/UnityPlayer.dylib, referenced as
#                          @executable_path/../Frameworks/UnityPlayer.dylib.
#   <OUT>/TestBlocked.app  strong dependency on a dylib that is NOT in the
#                          bundle (converter must not weak-link it; the
#                          preflight must report it as blocking).
set -euo pipefail
OUT="${1:?output dir}"
rm -rf "$OUT"
mkdir -p "$OUT"

make_plist() {
    cat > "$1" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Test</string>
<key>CFBundleIdentifier</key><string>app.fenestra.test</string>
<key>CFBundleName</key><string>Test</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
<key>LSMinimumSystemVersion</key><string>11.0</string>
<key>NSMainNibFile</key><string>MainMenu</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
EOF
}

# --- Test.app: Unity-style layout -----------------------------------------
APP="$OUT/Test.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

cat > "$OUT/unityplayer.c" <<'EOF'
int UnityPlayerVersion(void) { return 42; }
EOF

cat > "$OUT/main.c" <<'EOF'
/* Fenestra dossier markers: make this synthetic app Unity-IL2CPP/Metal-like
   so the converter's Phase-0 dossier (unityBackend, graphics gates) can be
   tested end to end.  The markers end up in __TEXT,__cstring of the
   executable, which is where the dossier looks for them. */
const char *kFenestraDossierMarkers = "GameAssembly libil2cpp MTLDevice";
int UnityPlayerVersion(void);
int main(void) {
    if (kFenestraDossierMarkers[0] == 'x') return 3;  // keep the string alive
    return UnityPlayerVersion() == 42 ? 0 : 1;
}
EOF

xcrun clang -arch arm64 -dynamiclib -Wl,-headerpad_max_install_names \
  -install_name "@executable_path/../Frameworks/UnityPlayer.dylib" \
  -o "$APP/Contents/Frameworks/UnityPlayer.dylib" "$OUT/unityplayer.c"

xcrun clang -arch arm64 -Wl,-headerpad_max_install_names \
  -o "$APP/Contents/MacOS/Test" "$OUT/main.c" \
  "$APP/Contents/Frameworks/UnityPlayer.dylib"

make_plist "$APP/Contents/Info.plist"

# --- TestBlocked.app: missing mandatory dependency -------------------------
BLK="$OUT/TestBlocked.app"
mkdir -p "$BLK/Contents/MacOS" "$BLK/Contents/Frameworks"

cat > "$OUT/blocked_main.c" <<'EOF'
int MissingLibraryFunction(void);
int main(void) { return MissingLibraryFunction(); }
EOF

cat > "$OUT/ismissing.c" <<'EOF'
int MissingLibraryFunction(void) { return 7; }
EOF

xcrun clang -arch arm64 -dynamiclib -Wl,-headerpad_max_install_names \
  -install_name "@rpath/IsMissing.dylib" \
  -o "$OUT/IsMissing.dylib" "$OUT/ismissing.c"

xcrun clang -arch arm64 -Wl,-headerpad_max_install_names \
  -o "$BLK/Contents/MacOS/Test" "$OUT/blocked_main.c" "$OUT/IsMissing.dylib"
rm "$OUT/IsMissing.dylib"

make_plist "$BLK/Contents/Info.plist"

echo "built $APP and $BLK"
