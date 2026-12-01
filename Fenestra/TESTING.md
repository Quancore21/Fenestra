# Fenestra verification log

Every claim about Fenestra behaviour must be backed by a line in this log:
what was verified, where (host / CI / simulator / device), and when.
"Green CI" is never recorded as "works on device".

Test device: iPhone18,3, iOS 27.2.1 (JIT-less mode only since iOS 26).

| What | Scope | Where | Result | When |
|---|---|---|---|---|
| FNMachO: paths, analyze+patch, rewrites, fat, chained fixups, bad inputs (10 groups) | unit tests | host (Windows, llvm-mingw clang 23.1.6) | pass | 2026-11-29 |
| FNMachO host tests re-run after converter v3 changes | unit tests | host (Windows) | pass | 2026-11-29 |
| FNMachO host tests | unit tests | CI, Linux runner | pass | 2026-11-29 |
| AppKit shim compiles for iOS arm64 | build only | CI, macOS runner | pass | 2026-11-29 |
| FNMacAppConverter v2: synthetic arm64 `Test.app` converted end to end (hybrid layout, report) | integration, conversion only | CI, macOS runner | pass | 2026-11-29 |
| Full app build: `LiveContainer.ipa`, `LiveContainer+SideStore.ipa`, nightly release | build only | CI, macOS runner | pass | 2026-11-29 |
| Import of a `.zip` with a `.app` + conversion | behaviour | device (iPhone18,3, iOS 27.2.1) | works (Baldi's Basics Plus converts; report shown) | 2026-11-29 |
| Launch of a converted macOS app reaching `main()` and drawing | behaviour | device | **fails** — Baldi's Basics Plus: EXC_BAD_ACCESS at PC=0 (NULL-symbol call from weak-linked missing dep); fixed by the blocking/preflight work, fix not yet re-tested on device | 2026-11-29 |
| Preflight refusal with a clear error instead of SIGKILL | behaviour | device | not tested yet | — |
| `dlopen_preflight` system-library detection on device | behaviour | device | not tested yet (expected: false "unresolved" list shrinks to genuinely missing libs) | — |
| Launch-failure journal `FNLaunchLog.txt` readable in the app settings | behaviour | device | not tested yet | — |
| Unity-style layout (`Contents/MacOS` exe + `Contents/Frameworks/UnityPlayer.dylib` referenced via `@executable_path/../Frameworks`) | integration, conversion + preflight | CI | pass (run 46276241455, commit e1cdad0: converted, weakLinked=0, no missing-dep notes, preflight clean) / device: not tested | 2026-11-29 |
| Blocking app (strong dep missing from bundle): preflight reports it, no weak-link | integration | CI | pass (run 46276241455, commit e1cdad0: canLaunch=NO, blocking problems name IsMissing) | 2026-11-29 |
| Bundle-escape guard: no rewritten dependency contains /var/, /tmp/, FenestraImport or '..' | integration | CI | pass (run 46289897111, commit 181d8db: integration + testCanonicalPath symlink-equivalence) / device: not tested yet (the absolute-path class from the Baldi logs is what this guards) | 2026-11-29 |
| Stale absolute dependency from an earlier import heals into the bundle (re-conversion) | integration | CI (planned: needs a fixture binary with a stale load command) | pending | — |
| Stub frameworks (Carbon/SecurityFoundation/OpenGL/Quartz) build for iOS arm64 from macOS .tbd | build only | CI | pass (run 46289897121, commit 181d8db: all 5 frameworks in the ipa) | 2026-11-29 |
| .tbd parser collects multi-line (wrapped) symbol lists, v3 and v4 layouts | unit (host, no SDK) | CI + local | pass (Fenestra/Tests/test_generate_stubs.py) | 2026-11-29 |
| Symbol-coverage gap report: full per-library missing-symbol list at conversion time | integration | CI (planned) / device (planned: next Baldi run shows 'Missing symbols' row) | pending CI | — |
| Generated stubs include `_kTISNotifySelectedKeyboardInputSourceChanged` (HIToolbox via Carbon) | build only | CI (planned: shim-build job finds it in the generated source) | pending CI | — |
| Overlay shim: Security.framework re-exports real iOS Security + transparent forwarding for macOS-only symbols (kSecOID*, the Baldi blocker) | build only | CI (planned: shim-build job) / device (planned: dlopen passes Security, FNUnimplementedLog shows forwarded/fallback counts) | pending CI | — |
| Overlay transparency: original system symbol wins over the fallback (no SPI shadowing) | unit (host, emitted-source shapes) + device | CI (test_generate_stubs.py: handle-scoped dlsym, dladdr guard, no RTLD_DEFAULT/RTLD_NEXT, branch-through-slot) / device (planned: forwarded count in FNUnimplementedLog) | CI guard in place; device behavior not verified yet | 2026-11-30 |
| Overlay data constants: exported storage defined in assembly (two labels, one 8-byte slot) so no C definition can clash with an SDK header (`kSecAttrAccess` redefinition, CI run 46408614860) | build only | host (test_generate_stubs.py shapes: `.globl _Name`, `extern CFStringRef FNSlot_Name`, no `CFStringRef Name =`) + CI (planned) | host pass; CI pending | 2026-11-30 |
| Overlay fallbacks survive a failed original-framework open: constants set BEFORE dlopen, early return leaves no NULL slot | unit (host, emitted-source shapes) | host (test_generate_stubs.py: fallback line precedes the dlopen path) | pass | 2026-11-30 |
| dlsym name convention: dyld prepends the underscore itself (verified in apple-oss-dyld DyldAPIs.cpp), so overlays pass the C name, not the Mach-O `_name` | source audit | host (dyld source read; test_generate_stubs.py asserts `dlsym(h, "Name")`) | pass | 2026-11-30 |
| Shim/overlay `FNUnimplementedLog.txt` written into the GUEST app bundle (own image path via dladdr, prefix up to `.app/`; tmp-dir fallback), not read-only `[NSBundle mainBundle]` | unit (host, emitted-source shapes) + device (planned: log visible in Settings → Unimplemented log) | host | pass (shape test) | 2026-11-30 |
| `NSAppKitVersionNumber` emitted as a `double` (1894.0, Catalina baseline), not a CFString pointer; typed fallback slot + memcpy by slot size | unit (host, emitted-source shapes) | host | pass | 2026-11-30 |
| rpath dedup scans the REBUILT command table (covers rewritten rpaths), so an added rpath equal to a rewritten one no longer duplicates | unit | host (test_macho.exe: all groups pass) | pass | 2026-11-30 |
| `LC_UNIXTHREAD` is kept when the binary has no `LC_MAIN` (it is the entry point; dropping it produced an unstartable binary) | unit | host (test_macho.exe: optional-commands group passes; UNIXTHREAD-only fixture is a follow-up) | pass (by shape); dedicated fixture pending | 2026-11-30 |
| Settings UI shows `FNUnimplementedLog.txt` for the selected app | UI build | CI (planned: Xcode build) | pending CI | 2026-11-30 |
| App icons: `AppIcon.icon` (Osnova) + `AppIconEvent.icon` (Ivent) bundles, project wiring, picker code, 4 localization keys in 16 locales | metadata consistency | host (Windows, `Fenestra/Tests/test_app_icons.py`) | pass (group-count guard added after the first CI failure) | 2026-12-01 |
| Icon Composer primary + alternate icons compile through actool and both appear in the IPA | build only | CI (run 46618027593, commit 109fff5) | **failed** — actool: Osnova has 5 visible groups, maximum is 4; fixed by moving the flat background into `fill` (4 groups left), re-run pending | 2026-12-01 |
| Switching Main/Event in Settings changes the Home Screen icon and survives relaunch | behaviour | device (iPhone18,3, iOS 27.2.1) | not tested yet | — |
| Preflight reports macOS-only symbols an app imports from trimmed system frameworks (manifest, no overlay yet) | integration | CI (planned) / device (planned) | pending CI | — |
| Repreflight trusts only FenestraShim-marked frameworks (marker in Info.plist, skipPaths from Frameworks/) | integration | CI (planned: conversion+repreflight round-trip still passes) | pending CI | — |
| AudioUnit → AudioToolbox redirect resolves UnityPlayer.dylib's audio deps | behaviour | device | not tested yet | — |
| Cocoa + Metal reference test app shows a window on device (M1) | behaviour | device | not started | — |
| SDL2 game runs and is controllable (M2) | behaviour | device | not started | — |
