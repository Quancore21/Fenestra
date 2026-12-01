#!/usr/bin/env python3
"""Consistency checks for the Fenestra app icons.

The primary icon is an Icon Composer bundle, the event icon is an alternate
Icon Composer bundle. Xcode compiles both through actool, so a broken or
unregistered bundle only shows up as a missing icon at runtime. These checks
keep the project metadata, the settings picker and the bundles in sync.

Run from the repository root:
    python3 Fenestra/Tests/test_app_icons.py
"""

import json
import pathlib
import plistlib
import re
import struct
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def png_size(path):
    with path.open("rb") as f:
        header = f.read(24)
    if header[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return struct.unpack(">II", header[16:24])


def check_icon_bundle(name, expected_layers):
    bundle = ROOT / "LiveContainer" / f"{name}.icon"
    manifest = bundle / "icon.json"
    check(bundle.is_dir(), f"{name}.icon is missing")
    check(manifest.is_file(), f"{name}.icon/icon.json is missing")
    if not manifest.is_file():
        return

    try:
        data = json.loads(manifest.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        errors.append(f"{name}.icon/icon.json is not valid JSON: {exc}")
        return

    groups = data.get("groups", [])
    visible_groups = [group for group in groups if not group.get("hidden", False)]
    check(len(visible_groups) <= 4,
          f"{name}.icon has {len(visible_groups)} visible groups; actool allows at most 4")

    layers = []
    for group in groups:
        for layer in group.get("layers", []):
            layers.append(layer)

    check(len(layers) >= expected_layers,
          f"{name}.icon has {len(layers)} layers, expected at least {expected_layers}")
    check(bool(data.get("fill")), f"{name}.icon has no background fill")

    for layer in layers:
        image_name = layer.get("image-name")
        if not image_name:
            continue
        image_path = bundle / "Assets" / image_name
        check(image_path.is_file(), f"{name}.icon references missing asset {image_name}")
        if image_path.is_file():
            size = png_size(image_path)
            check(size is not None, f"{name}.icon asset {image_name} is not a PNG")
            if size is not None:
                check(size[0] > 0 and size[1] > 0, f"{name}.icon asset {image_name} has empty dimensions")


check_icon_bundle("AppIcon", 1)
check_icon_bundle("AppIconEvent", 1)

# The old flat placeholder must not compete with the Icon Composer bundle.
check(not (ROOT / "Resources/Assets.xcassets/AppIcon.appiconset").exists(),
      "the old AppIcon.appiconset still exists; it must be removed when AppIcon.icon is used")

# AppIconGrey is not user-facing: LCUtils uses it when it clones the host
# bundle into a guest app, so the asset and its loose PNGs must stay available.
check((ROOT / "Resources/Assets.xcassets/AppIconGrey.appiconset/Contents.json").is_file(),
      "AppIconGrey.appiconset is missing; guest app cloning needs it")

info = plistlib.loads((ROOT / "LiveContainer/Info.plist").read_bytes())
check(info.get("CFBundleIconName") == "AppIcon",
      "Info.plist CFBundleIconName must stay AppIcon")
check("CFBundleIcons" not in info,
      "Info.plist must not hardcode CFBundleIcons; Xcode generates it from the icon build settings")

pbx = (ROOT / "LiveContainer.xcodeproj/project.pbxproj").read_text(encoding="utf-8")

for name in ("AppIcon", "AppIconEvent"):
    check(f"path = {name}.icon;" in pbx, f"{name}.icon has no PBXFileReference")
    check(f"/* {name}.icon in Resources */" in pbx,
          f"{name}.icon is not in the app Resources build phase")
    check(f"lastKnownFileType = folder.iconcomposer.icon;" in pbx,
          "Icon Composer bundles need lastKnownFileType = folder.iconcomposer.icon")

check("ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;" in pbx,
      "ASSETCATALOG_COMPILER_APPICON_NAME must be AppIcon")

alternate_match = re.search(
    r"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = \"([^\"]+)\";", pbx)
check(alternate_match is not None,
      "ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES is missing")
if alternate_match:
    alternates = set(alternate_match.group(1).split())
    check("AppIconEvent" in alternates, "AppIconEvent is not an alternate app icon")
    check("AppIconGrey" in alternates,
          "AppIconGrey must remain an alternate icon for guest app cloning")

check(pbx.count("ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS = NO;") == 2,
      "both LiveContainer build configurations must set INCLUDE_ALL_APPICON_ASSETS = NO")

settings = (ROOT / "LiveContainerSwiftUI/Views/Settings/LCSettingsView.swift").read_text(encoding="utf-8")
check("setAlternateIconName" in settings, "the settings picker never changes the app icon")
check('"AppIconEvent"' in settings, "the settings picker does not use the event icon name")
check("supportsAlternateIcons" in settings,
      "the settings picker does not check supportsAlternateIcons")

catalog = json.loads((ROOT / "Resources/Localizable.xcstrings").read_text(encoding="utf-8"))
catalog_strings = catalog.get("strings", {})
for key in ("lc.settings.appIcon", "lc.settings.appIcon.desc",
            "lc.settings.appIcon.event", "lc.settings.appIcon.main"):
    entry = catalog_strings.get(key)
    check(entry is not None, f"missing localization key {key}")
    if entry:
        localizations = entry.get("localizations", {})
        check(len(localizations) == 16,
              f"{key} has {len(localizations)} localizations, expected 16")

if errors:
    print("App icon checks FAILED:")
    for error in errors:
        print(f"  - {error}")
    sys.exit(1)

print("App icon checks passed: primary + event bundles, project wiring, picker, 4 localization keys.")
