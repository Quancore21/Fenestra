# Fenestra — running macOS apps on iOS/iPadOS

Fenestra is a LiveContainer fork that adds a macOS compatibility layer. An original `.app`
bundle (Apple Silicon, arm64) is extracted, rebuilt into a hybrid iOS bundle, and its Mach-O
files are rewritten so they can be loaded inside the LiveContainer process. No streaming, no
cloud, no macOS VM, no Windows host: the app executes on the device.

The name "Fenestra" is a product name only. LiveContainer's host identity (bundle id,
entitlements, app groups, signing, `.ipa`/`.tipa` installation) is not renamed.

## Components

| Component | File | Purpose |
|---|---|---|
| Mach-O parsing & patching | `LiveContainerSwiftUI/Fenestra/FNMachO.c/.h` | fat/thin, load commands, dylib/rpath, symtab & chained fixups, encryption/code-signature, arm64 slice, command repacking, rewrite/weak-link/rpath/install-name |
| Portable ABI structs | `LiveContainerSwiftUI/Fenestra/FNCompat.h` | Mach-O/Darwin constants without the macOS SDK |
| Bundle converter | `LiveContainerSwiftUI/Fenestra/FNMacAppConverter.m/.h` | hybrid layout, symlink-preserving copy, shims, replacements, Info.plist, report |
| Launch preflight | `FNMacAppConverter.m` + `LiveContainer/LCBootstrap.m` | blocking-problem report before launch, `dlopen_preflight` in the bootstrap, `FNLaunchLog.txt` journal |
| AppKit shim | `Fenestra/Shims/AppKit.m` + generated stubs | NSApplication/NSWindow/NSView over UIKit merged with .tbd-generated stubs for every AppKit symbol (weak, real code wins the link) |
| Stub frameworks | `Fenestra/Shims/generate_stubs.py` + `build.sh` | Carbon/SecurityFoundation/OpenGL/Quartz generated in CI from macOS SDK `.tbd` files (multi-line-list parser): `k*`/`*Notification` constants are real CFStrings, functions are weak log-and-return-0 stubs logging to `FNUnimplementedLog.txt` (written next to the GUEST app bundle - the shim locates its own image via `dladdr`; inside LiveContainer the main bundle is read-only); per-symbol coverage gaps are reported at conversion time in `symbolGaps` |
| Overlay frameworks | `generate_stubs.py --overlays` + `build.sh` | For system frameworks iOS ships in a TRIMMED form (Security, AVFoundation, CoreGraphics, CoreVideo): a bundle-local `<Name>.framework` that re-exports the real iOS framework (LC re-export; every symbol the device has keeps working) and adds the macOS-only symbols (the macOS-minus-iOS SDK `.tbd` diff) **transparently** - each stub resolves the original system symbol at load time (`dlopen` by absolute path + handle-scoped `dlsym`, never `RTLD_DEFAULT`/`RTLD_NEXT`, `dladdr` self-resolution guard) and forwards to it: functions via a register-transparent branch-through-slot (any signature), data by copying the original value over the fallback storage. Data storage is exported from ASSEMBLY (a `.globl` label aliased to an `FNSlot_` slot), so no generated C definition can clash with an SDK header declaration, and `dlsym` is called with the C name (dyld prepends the Mach-O underscore itself). Fallbacks are set BEFORE the original framework is opened, so a failed open leaves no NULL constant. The logging fallback runs only when the original genuinely does not exist; a summary line (forwarded/fallback counts) goes to `FNUnimplementedLog.txt`. The converter rewrites `/System/Library/.../<Name>` load commands to `@rpath/<Name>.framework/...`.  `FenestraOverlayManifest.json` feeds the preflight's per-library "missing symbols" report for candidate trimmed frameworks that have no overlay yet |
| `.zip` import | `LiveContainerSwiftUI/Views/AppList/LCAppListView.swift` | fresh extraction directory, converter hook when there is no `Payload/` |
| Diagnostics | `LiveContainerSwiftUI/Views/AppList/AppSettings/LCAppSettingsView.swift` | shows `FNCompatibilityReport.json`, blocking problems and the launch log |
| App audit (Phase 0) | `Fenestra/tools/app_audit.py` | static "app dossier" (`FNAppDossier.json`): Mach-O/fat parsing, symtab & chained-fixups imports, G0.1-G0.5 gates, ranked blockers |
| Tests | `Fenestra/Tests/test_macho.c` | synthetic Mach-O files, no Apple SDK required |

## Hybrid layout

```
Name.app/
  Info.plist                 ← iOS version of Contents/Info.plist
  Name                       ← patched copy of Contents/MacOS/Name
  Resources -> Contents/Resources
  Frameworks/                ← real directory (moved from Contents/Frameworks)
  Contents/
    Info.plist               ← original macOS plist
    MacOS/Name               ← original executable (also patched)
    Frameworks -> ../Frameworks
    Resources/, PlugIns/, XPCServices/, Helpers/, Library/ ...
  FNCompatibilityReport.json
```

This satisfies both contracts at once:

* `NSBundle.executablePath` and `LCBootstrap` see the executable at the bundle root;
* `LCAppInfo` and ZSign see `<app>/<CFBundleExecutable>` and a root `Info.plist`;
* the original macOS structure remains available to the guest app.

## What happens on import

1. The `.zip` is extracted into a unique temporary directory (stale `.app`s can't interfere).
2. If there is no `Payload/`, a macOS `.app` is located (at the root or one level down).
3. `FNMacAppConverter` copies `Contents/` preserving symlinks, moves `Contents/Frameworks`
   to the bundle root and adds the symlink back.
4. Shims from `<LiveContainer.app>/Fenestra/Shims` and replacements from `Fenestra/Replacements`
   (e.g. an iOS build of SDL2) are installed.
5. Every Mach-O (except shims) is analysed and patched:
   * platform macOS → iOS, minimumOS 15.0;
   * AppKit/Cocoa dependencies → `@rpath/AppKit.framework/AppKit`;
   * system frameworks are normalised to paths that exist on the device;
   * missing macOS-only frameworks are weak-linked;
   * embedded dependencies → `@rpath/Foo.framework/Foo` or `@loader_path/...`;
   * rpaths for the root executable and `Contents/MacOS` are added;
   * install names of embedded frameworks are normalised to `@rpath/...`.
6. The iOS `Info.plist` and `FNCompatibilityReport.json` are written.
7. The standard LiveContainer pipeline takes over: `LCPatchExecSlice`, TweakLoader, ZSign,
   JIT/StikDebug, `main()`.

## Building

A Mac or GitHub Actions (macOS runner) with Xcode and the iOS SDK is required.

```sh
# standard LiveContainer build
xcodebuild archive -scheme LiveContainer -sdk iphoneos -arch arm64

# shim frameworks (CI does this automatically in .github/build_github.sh)
bash Fenestra/Shims/build.sh "$PATH_TO_LiveContainer.app/Fenestra/Shims"
```

## Tests

Host-side tests need no Xcode or macOS SDK:

```sh
cc -std=c11 -Wall -Wextra -Wno-unused-parameter \
  -I LiveContainerSwiftUI/Fenestra \
  LiveContainerSwiftUI/Fenestra/FNMachO.c \
  Fenestra/Tests/test_macho.c -o fn_test
./fn_test
```

Covered: path helpers, analysis & patching, prefix rewrite, load-command table overflow,
fat slices & file I/O, chained fixups, version-min & encryption, signature removal, dropping
of macOS-only load commands, bad inputs.

The converter additionally has a macOS integration test, `Fenestra/Tests/test_converter.m`:
CI builds a synthetic `Test.app` with a real arm64 binary, converts it and verifies the hybrid
layout, root `Info.plist`, symlinks, `FNCompatibilityReport.json` and the patch report.
It requires the macOS SDK, so it has not been run on the Windows development machine.

`.github/workflows/fenestra-tests.yml` has three jobs: the Linux `FNMachO` test, an iOS arm64
build of `AppKit.framework`, and the macOS converter integration test.

## Phase 0 audit: `tools/app_audit.py`

Phase 0 of the plan ("audit and instrumentation") starts with blind-spot removal: before
writing another shim, know what you are about to run. `Fenestra/tools/app_audit.py` answers
that statically from the bundle alone, in pure stdlib Python 3 on any OS (no Apple SDK, no
external dependencies - it runs on the Windows dev machine too):

* finds every Mach-O in the bundle by magic (`MH_MAGIC_64`/32-bit, fat `0xcafebabe`
  family), never by extension;
* parses fat/thin slices, load commands (segments, all dylib commands with weak flags,
  rpaths, build/version-min, `cryptid`, entry point), `LC_SYMTAB` undefined external
  symbols and - when there is no symtab - dyld chained-fixups imports (formats 1/2/3,
  byte-compatible with `FNMachO.c:fn_collect_chained_fixups`; zlib-compressed symbol
  names are reported as "imports unavailable" instead of failing);
* runs coarse heuristics over the union of imports, dependency names, `__TEXT` strings
  and bundle names: architecture (arm64/Intel), Unity backend (IL2CPP vs Mono/JIT),
  graphics (Metal vs desktop OpenGL, SDL2), windowing (AppKit shim path vs UIKit),
  audio, input, helper processes (nested `.app`/`.xpc`/`.appex`, `Contents/Helpers`,
  launchd plists, `LSUIElement`), bundle/dylib sizes;
* evaluates the Phase 0 gates and writes a ranked blocker list (blockers, then warnings,
  then notes).

Usage:

```sh
python3 Fenestra/tools/app_audit.py /path/to/Baldi.app           # dossier next to the bundle
python3 Fenestra/tools/app_audit.py /path/to/app.zip --json      # .zip input, dossier to stdout
```

Example output:

```
=== FNAppDossier: Baldi.app ===
bundle id: com.unity.test   source: directory
overall: risky
  G0.1 arm64   : pass    arm64 slice present, cryptid=0 (unencrypted)
  G0.2 jit     : pass    IL2CPP (AOT) runtime detected (GameAssembly.dylib, _il2cpp_, il2cpp_init)
  G0.3 graphics: pass    Metal indicators: MTLDevice
  G0.4 helpers : pass    no helper processes, XPC services or launchd plists
  G0.5 memory  : unknown peak memory cannot be estimated statically; measure on device
top findings:
  [warning] windowing: AppKit windowing path (NSApplication) - goes through the Fenestra AppKit shim; ...
dossier written: .../FNAppDossier.json
```

The dossier (`FNAppDossier.json`) contains the full per-file/per-slice parse results, the
heuristics subtree, the gates and the ranked blockers. Verdicts: `runnable-likely`,
`risky` (warnings or unknown gates) or `blocked` (any blocker). A corrupt bundle never
crashes the auditor - broken files land in the dossier `notes`.

The static answer is a hypothesis, not a device measurement: G0.5 (memory) is always
`unknown`, and the heuristics are deliberately coarse (substring matching can
false-positive; helper criticality = "the main executable's strings mention the helper
name"). Device evidence still decides - see TESTING.md.

Tests: `Fenestra/Tests/test_app_audit.py` (pytest, host) builds synthetic Mach-O images
byte-by-byte with `struct.pack` - arm64 IL2CPP+Metal (all gates pass), Mono/JIT (G0.2
fails with a blocker), Intel-only, FairPlay `cryptid=1`, fat universal, corrupt bytes,
chained-fixups imports, helpers on/off the critical path, `.zip` input.

## Honest status

* **Implemented and built locally:** `FNMachO.c` and the host tests
  (Windows, clang/llvm-mingw 23.1.6). All tests pass.
* **Green in CI (GitHub Actions):** the Linux unit tests, the iOS arm64 build of
  `AppKit.framework`, and the macOS converter integration test (a synthetic arm64 `Test.app`
  converted end to end). The full app also builds in CI: `LiveContainer.ipa` and the SideStore
  variant are archived and published as a nightly release.
* **Implemented locally but first compiled by CI:** `FNMacAppConverter.m`, `AppKit.m`,
  Swift integration — the development machine has no Xcode/iOS SDK.
* **Not tested on simulator/device:** launching a real macOS app. CI success is not proof of
  anything running on an iPhone.
* **Experimental:** the hybrid layout and the AppKit shim. The first launch of a real app will
  most likely require several iterations.

## Limitations

* arm64 (Apple Silicon) only. Intel-only binaries are rejected.
* Encrypted (FairPlay) main executables are not supported.
* `.pkg`, DMG and installers are out of scope.
* The AppKit shim covers only basic NSApplication/NSWindow/NSView. Apps that subclass AppKit
  classes and add ivars can hit Objective-C ABI mismatches: the shim's superclass layout does
  not match real AppKit. Games are better served by iOS builds of SDL2/GLFW/OpenAL in
  `Fenestra/Replacements`.
* No support for `.nib`/`.xib`, Carbon, AppKit controls (NSTableView, NSButton, etc.), desktop
  OpenGL, macOS app extensions, or `.icns` icons.
* iOS memory limits (jetsam), missing macOS frameworks and incompatible symbols remain.
* Signing and installation use LiveContainer's standard tooling; Fenestra does not change
  bundle IDs, entitlements, app groups or signing.

## Next steps

1. Build the project on macOS CI and fix the ObjC/Swift compile errors.
2. Launch a simple arm64 app on a device (e.g. an SDL2 game with an iOS SDL2 replacement)
   and write up the first-launch report.
3. Extend the AppKit shim based on real missing symbols from `Fenestra/tools/missing_symbols.sh`.
4. Convert `.icns` icons → PNG and generate `CFBundleIcons`.
5. Support helper processes/PlugIns or reject them explicitly with diagnostics
   (they are currently preserved but cannot be launched).
6. Run `Fenestra/Tests/test_converter.m` on macOS CI and fix the converter bugs it finds.
