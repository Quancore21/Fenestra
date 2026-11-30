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
| Preflight reports macOS-only symbols an app imports from trimmed system frameworks (manifest, no overlay yet) | integration | CI (planned) / device (planned) | pending CI | — |
| Repreflight trusts only FenestraShim-marked frameworks (marker in Info.plist, skipPaths from Frameworks/) | integration | CI (planned: conversion+repreflight round-trip still passes) | pending CI | — |
| AudioUnit → AudioToolbox redirect resolves UnityPlayer.dylib's audio deps | behaviour | device | not tested yet | — |
| Cocoa + Metal reference test app shows a window on device (M1) | behaviour | device | not started | — |
| SDL2 game runs and is controllable (M2) | behaviour | device | not started | — |
