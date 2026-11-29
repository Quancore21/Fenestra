# Fenestra

<div align="center">
  <h1><b>Fenestra</b></h1>
  <p><i>Run original macOS apps on iPhone and iPad — on device, no streaming.</i></p>
</div>

Fenestra is a compatibility environment built on top of [LiveContainer](https://github.com/LiveContainer/LiveContainer).
It takes an **original macOS `.app` bundle built for Apple Silicon (arm64)**, rebuilds it into a
hybrid iOS bundle, rewrites its Mach-O files in place, and launches it inside the LiveContainer
process through the normal patch → sign → `dlopen` pipeline. The app executes **on the device**:
no streaming, no cloud, no macOS VM, no Windows host.

Normal iOS app import (`.ipa` / `.tipa`) works exactly as it does in LiveContainer — Fenestra
adds macOS app support **on top of** the existing launcher, it does not replace it.

> [!NOTE]
> **Status: experimental.** The Mach-O engine is unit-tested on the host; the converter and the
> AppKit shim are implemented but have not been validated against a real macOS app on a device yet.
> See [Honest status](#honest-status) below.

## How it works

```
macOS .app (zipped)
   │  imported like any other archive
   ▼
FNMacAppConverter ──► hybrid bundle:
   Name.app/
     Info.plist              iOS-ified copy of Contents/Info.plist
     <exe>                   patched copy of Contents/MacOS/<exe>
     Resources -> Contents/Resources
     Frameworks/             real directory (moved out of Contents/Frameworks)
     Contents/               original macOS layout, untouched
   ▼
FNMachO — portable Mach-O analyser/patcher (no macOS SDK needed)
   ──► retargets dependencies, @rpath, install names, platform commands,
       weak-links what iOS does not have
   ▼
LiveContainer pipeline (unchanged): LCPatchExecSlice → ZSign → dlopen → main()
   ▼
AppKit shim (AppKit.framework implemented over UIKit) + iOS replacements
```

The **hybrid layout** satisfies both contracts at once: `NSBundle`/`LCBootstrap` see an
executable at the bundle root, `LCAppInfo` and ZSign see `<app>/<CFBundleExecutable>` plus a
root `Info.plist`, and the original macOS structure stays available to the guest under `Contents/`.
Sym links are preserved (versioned frameworks keep working) and need no signature.

## What is implemented

| Component | Location | What it does |
|---|---|---|
| Mach-O analyser/patcher | `LiveContainerSwiftUI/Fenestra/FNMachO.c` (+ `.h`, `FNCompat.h`) | fat/thin parsing, load commands, dylib/rpath/segment/platform, symtab & chained fixups, encryption/code-signature detection, arm64 slice extraction, command repacking, dependency/rpath/install-name rewriting, weak linking |
| Bundle converter | `LiveContainerSwiftUI/Fenestra/FNMacAppConverter.m` (+ `.h`) | hybrid layout, symlink-preserving copy, shim installation, drop-in iOS replacements, root `Info.plist`, `FNCompatibilityReport.json` |
| AppKit shim | `Fenestra/Shims/AppKit.m` | `NSApplication`/`NSWindow`/`NSView` over UIKit, single `UIApplicationMain` entry, compatibility stubs |
| Import hook | `LiveContainerSwiftUI/Views/AppList/LCAppListView.swift` | `.zip` with a macOS `.app` is detected and converted when no `Payload/` exists |
| Diagnostics UI | `LiveContainerSwiftUI/Views/AppList/AppSettings/LCAppSettingsView.swift` | shows the compatibility report of a converted app |
| Tests & CI | `Fenestra/Tests/`, `.github/workflows/fenestra-tests.yml` | host-side unit tests (no Apple SDK), iOS arm64 shim build, macOS converter integration test |

LiveContainer's own mechanisms (targets, bundle IDs, entitlements, app groups, signing, guest
launch, `.ipa`/`.tipa` import) are **preserved, not renamed**. "Fenestra" is the product name only.

Drop-in iOS builds of libraries that a macOS app bundles (for example SDL2) can be placed in
`Fenestra/Replacements` inside the app bundle; the converter swaps them in and skips patching them.

## Building

Requires a Mac (or a macOS CI runner) with Xcode and the iOS SDK.

```sh
git clone --recurse-submodules https://github.com/Quancore21/Fenestra
cd Fenestra

# 1. fetch the OpenSSL dependency (or drop your own into Dependencies/)
sh .github/prepare_dependencies.sh

# 2. build the app (scheme name is unchanged from LiveContainer)
xcodebuild archive -scheme LiveContainer -sdk iphoneos -arch arm64

# 3. build the AppKit shim frameworks and put them into the app bundle
bash Fenestra/Shims/build.sh <path-to-LiveContainer.app>/Fenestra/Shims
```

## Tests

Host-side tests need no Apple SDK (any clang/gcc on Linux, Windows or macOS):

```sh
cc -std=c11 -Wall -Wextra -Wno-unused-parameter \
  -I LiveContainerSwiftUI/Fenestra \
  LiveContainerSwiftUI/Fenestra/FNMachO.c \
  Fenestra/Tests/test_macho.c -o fn_test
./fn_test
```

The converter has a macOS integration test, `Fenestra/Tests/test_converter.m`: CI builds a tiny
synthetic arm64 `Test.app`, converts it and verifies the hybrid layout, root `Info.plist`,
sym links, `FNCompatibilityReport.json` and the patch report.

`.github/workflows/fenestra-tests.yml` runs three jobs: the Linux `FNMachO` unit tests, an iOS
arm64 build of the AppKit shim, and the macOS converter integration test.

## Honest status

* **Implemented and built locally:** `FNMachO.c` and its host-side unit tests
  (Windows, clang / llvm-mingw 23.1.6). All 10 test groups pass.
* **Implemented (CI verification pending):** the launch preflight —
  `dlopen_preflight`-based system library detection (fixes false "unresolved"
  for shared-cache libraries), the blocking/optional dependency policy
  (missing *mandatory* libraries are never weak-linked; they are reported
  instead of crashing on a NULL symbol), a dyld-simulating preflight over the
  converted bundle, per-dependency path diagnostics, a `FNLaunchLog.txt` error
  journal, Unity-layout integration tests, the bundle-escape guard for
  rewritten load commands (no dependency may point outside the converted
  bundle), AudioUnit→AudioToolbox redirection, and CI-generated stub
  frameworks (Carbon, SecurityFoundation, OpenGL, Quartz) built from the
  macOS SDK `.tbd` files.
* **Green in CI (GitHub Actions):** all three `fenestra-tests` jobs for the
  previous converter version — the Linux unit tests, an iOS arm64 build of
  `AppKit.framework`, and the macOS converter integration test. The full app
  also archives: `LiveContainer.ipa` and `LiveContainer+SideStore.ipa` are
  built by `Xcode - Build` and published as a nightly release.
* **Implemented, never compiled locally:** the ObjC/Swift parts were first compiled by CI.
* **Not tested on simulator or device:** launching a real macOS app. A green CI build is
  **not** proof that anything works on an iPhone.
* **Experimental:** the hybrid layout and the AppKit shim. Getting a real app to launch will
  very likely take several iterations.

## Limitations

* Apple Silicon (arm64) apps only; Intel-only binaries are rejected.
* Encrypted (FairPlay) main executables are not supported.
* `.pkg`, DMG and installers are out of scope.
* The AppKit shim covers basic `NSApplication`/`NSWindow`/`NSView` only. Apps that subclass
  AppKit classes with their own ivars can hit Objective-C ABI layout mismatches. Games are better
  served by iOS builds of SDL2/GLFW/OpenAL in `Fenestra/Replacements`.
* No `.nib`/`.xib`, Carbon, AppKit controls (`NSTableView`, `NSButton`, …), desktop OpenGL,
  macOS app extensions, or `.icns` icon conversion yet.
* iOS memory limits (jetsam), missing macOS frameworks and incompatible symbols still apply.
* Signing and installation use LiveContainer's own tooling; Fenestra does not change bundle IDs,
  entitlements, app groups or signing.

## Roadmap

1. Run the CI on macOS and fix whatever the first real compile of the ObjC/Swift parts finds.
2. First on-device launch of a simple arm64 app (e.g. an SDL2 game with an iOS SDL2 replacement).
3. Grow the AppKit shim guided by real missing symbols.
4. Convert `.icns` icons → PNG and generate `CFBundleIcons`.
5. Support or explicitly reject helpers/PlugIns with proper diagnostics.
6. Iterate on `Fenestra/Tests/test_converter.m` results from macOS CI.

## Credits & license

Fenestra is built on top of **LiveContainer** by khanhduytran0 and contributors —
[upstream repository](https://github.com/LiveContainer/LiveContainer), original README
preserved in [docs/LiveContainer-README.md](docs/LiveContainer-README.md).
The live-process tricks, signing pipeline (ZSign), SideStore support and the whole launcher
come from LiveContainer; the macOS compatibility layer is what Fenestra adds.

Licensed under the **GNU AGPL-3.0**, same as LiveContainer — see [LICENSE](LICENSE).
