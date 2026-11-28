#!/bin/bash
# Lists AppKit/Cocoa symbols a macOS .app imports that the Fenestra AppKit shim does not export yet.
# usage: tools/missing_symbols.sh /path/to/Game.app /path/to/AppKit.framework/AppKit
set -euo pipefail
APP="${1:?path to .app}"; SHIM="${2:?path to built shim AppKit binary}"
have=$(mktemp); need=$(mktemp)
nm -gU "$SHIM" | awk '{print $NF}' | sort -u > "$have"
find "$APP" -type f \( -perm -u+x -o -name '*.dylib' \) | while read -r f; do
  file "$f" | grep -q "Mach-O" || continue
  nm -u -arch arm64 "$f" 2>/dev/null | awk '{print $NF}'
done | sort -u > "$need"
# symbols from AppKit-ish namespaces that the shim lacks
comm -13 "$have" "$need" | grep -E '^(_NS|_OBJC_CLASS_\$_NS|_OBJC_METACLASS_\$_NS|_CG|_kCG)' || true
