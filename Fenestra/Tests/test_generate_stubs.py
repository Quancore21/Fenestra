#!/usr/bin/env python3
"""Unit test for generate_stubs.py's .tbd parser (host, no SDK needed).

The macOS SDK's tbd files wrap their symbol lists across lines; a
line-oriented parse loses most of a framework's symbols (the bug that made
dyld report _kTISNotifySelectedKeyboardInputSourceChanged as missing from
the generated Carbon shim).  This test feeds synthetic tbd files in both
v3 (nested under "exports:" with repeated "- archs:" blocks) and v4 (flat)
layouts and checks that every symbol is collected.
"""
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "Shims"))
import generate_stubs as gs  # noqa: E402

failures = 0


def check(cond, msg):
    global failures
    if not cond:
        print(f"FAIL: {msg}")
        failures += 1


V3_TBD = """\
--- !tapi-tbd-v3
archs:           [ x86_64 ]
platform:        macos
install-name:    /System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/HIToolbox
exports:
  - archs:           [ x86_64 ]
    symbols:         [ _kTISNotifySelectedKeyboardInputSourceChanged,
                       _kTISNotifyEnabledKeyboardInputSourcesChanged,
                       _TISSetInputMethodKeyboardEventPattern,
                       _SomeVeryLongSymbolNameThatContinuesOnTheNextLine1234567890,
                       _AnotherWrappedSymbol ]
    weak-symbols:    [ _AWeakConstant ]
  - archs:           [ i386 ]
    symbols:         [ _OnlyOnOldArchs ]
objc-classes:    []
"""

V4_TBD = """\
--- !tapi-tbd-v4
archs:           [ x86_64 ]
platform:        macos
install-name:    /System/Library/Frameworks/AppKit.framework/AppKit
exports:
  - archs:           [ x86_64 ]
    symbols:         [ _NSAppKitVersionNumber, _NSWindowWillCloseNotification,
                       _NSColorListName ]
    objc-classes:    [ NSApplication, NSWindow ]
    weak-symbols:    [ _AWeakFunction ]
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        p3 = os.path.join(tmp, "v3.tbd")
        with open(p3, "w") as f:
            f.write(V3_TBD)
        symbols, classes = set(), set()
        gs.parse_tbd(p3, symbols, classes)
        expected3 = {
            "_kTISNotifySelectedKeyboardInputSourceChanged",
            "_kTISNotifyEnabledKeyboardInputSourcesChanged",
            "_TISSetInputMethodKeyboardEventPattern",
            "_SomeVeryLongSymbolNameThatContinuesOnTheNextLine1234567890",
            "_AnotherWrappedSymbol",
            "_AWeakConstant",
            "_OnlyOnOldArchs",
        }
        check(symbols == expected3,
              f"v3 tbd: all wrapped-list symbols collected (got {len(symbols)}, "
              f"missing {sorted(expected3 - symbols)})")

        p4 = os.path.join(tmp, "v4.tbd")
        with open(p4, "w") as f:
            f.write(V4_TBD)
        symbols4, classes4 = set(), set()
        gs.parse_tbd(p4, symbols4, classes4)
        check(symbols4 == {"_NSAppKitVersionNumber", "_NSWindowWillCloseNotification",
                           "_NSColorListName", "_AWeakFunction"},
              f"v4 tbd: symbols collected (got {sorted(symbols4)})")
        check(classes4 == {"NSApplication", "NSWindow"},
              f"v4 tbd: classes collected (got {sorted(classes4)})")

        # Classification: k* and suffix constants are data; functions are not.
        check(gs.is_data_symbol("kTISNotifySelectedKeyboardInputSourceChanged"),
              "k* symbol classified as data")
        check(gs.is_data_symbol("NSWindowWillCloseNotification"),
              "*Notification classified as data")
        check(gs.is_data_symbol("NSAppKitVersionNumber"),
              "*VersionNumber classified as data")
        check(not gs.is_data_symbol("NSApplicationMain"),
              "function not classified as data")

        # Emission compiles to the expected shapes.
        src = gs.emit_source("Test", {"_kTISNotifySelectedKeyboardInputSourceChanged",
                                      "_NSApplicationMain",
                                      "_$sSwiftMangledName3fooL"}, {"Foo"})
        check('CFStringRef const kTISNotifySelectedKeyboardInputSourceChanged = CFSTR(' in src,
              "k* constant emitted as a real CFStringRef")
        check("long NSApplicationMain(void)" in src and "weak" in src,
              "function emitted as a weak logging stub")
        check("@interface Foo : NSObject @end" in src, "class emitted")
        check("__asm__" not in src,
              "assembler-hostile names are skipped, not aliased")
        check("_$sSwiftMangledName3fooL" in src,
              "skipped names are listed in a comment")

        # Overlay diff: synthetic macOS and iOS SDK trees.  Security exists on
        # both, but the macOS tbd exports more (the kSecOID* certificate OID
        # constants are the real-world instance from the Baldi device log).
        mac_sdk = os.path.join(tmp, "MacOSX.sdk")
        ios_sdk = os.path.join(tmp, "iPhoneOS.sdk")
        for sdk, syms in ((mac_sdk, ["_SecTrustEvaluate", "_kSecOIDX509V1IssuerName",
                                     "_kSecOIDX509V1SerialNumber"]),
                          (ios_sdk, ["_SecTrustEvaluate"])):
            fwdir = os.path.join(sdk, "System", "Library", "Frameworks",
                                 "Security.framework")
            os.makedirs(fwdir)
            with open(os.path.join(fwdir, "Security.tbd"), "w") as f:
                f.write("--- !tapi-tbd-v3\narchs: [ arm64 ]\nexports:\n"
                        "  - archs: [ arm64 ]\n"
                        "    symbols:         [ "
                        + ", ".join(syms) + " ]\n"
                        "    objc-classes: []\n")
        missing_syms, missing_classes = gs.overlay_diff(mac_sdk, ios_sdk, "Security")
        check(missing_syms is not None, "overlay diff found the tbd pair")
        if missing_syms is not None:
            check(missing_syms == {"_kSecOIDX509V1IssuerName",
                                   "_kSecOIDX509V1SerialNumber"},
                  f"overlay diff = macOS minus iOS (got {sorted(missing_syms)})")

        # Missing iOS tbd -> (None, None), no overlay possible.
        missing2, _ = gs.overlay_diff(mac_sdk, os.path.join(tmp, "empty"), "Security")
        check(missing2 is None, "diff without an iOS tbd reports None")

        # CoreServices overlay + the libm re-export exclusion (the
        # 2026-12-02 device log blocker): macOS CoreServices exports the
        # fenv symbols the iOS one does not, but the overlay re-exports
        # the real iOS libm, so the fenv symbols must NOT appear in the
        # overlay source (duplicate-symbol link error) nor in the manifest
        # (the guest binds them through the re-export).
        for sdk, syms in ((mac_sdk, ["__FE_DFL_ENV", "_fesetenv",
                                     "_CoreServicesMacOnly"]),
                          (ios_sdk, ["_CoreServicesIOSOnly"])):
            fwdir = os.path.join(sdk, "System", "Library", "Frameworks",
                                 "CoreServices.framework")
            os.makedirs(fwdir)
            with open(os.path.join(fwdir, "CoreServices.tbd"), "w") as f:
                f.write("--- !tapi-tbd-v3\narchs: [ arm64 ]\nexports:\n"
                        "  - archs: [ arm64 ]\n"
                        "    symbols:         [ "
                        + ", ".join(syms) + " ]\n"
                        "    objc-classes: []\n")
        libmdir = os.path.join(ios_sdk, "usr", "lib", "system")
        os.makedirs(libmdir)
        with open(os.path.join(libmdir, "libsystem_m.tbd"), "w") as f:
            f.write("--- !tapi-tbd-v3\narchs: [ arm64 ]\nexports:\n"
                    "  - archs: [ arm64 ]\n"
                    "    symbols:         [ __FE_DFL_ENV, _fesetenv ]\n"
                    "    objc-classes: []\n")
        cs_syms, _ = gs.overlay_missing_symbols(mac_sdk, ios_sdk, "CoreServices")
        check(cs_syms == {"_CoreServicesMacOnly"},
              f"CoreServices overlay: libm re-export symbols excluded "
              f"(got {sorted(cs_syms)})")

        # Full overlay generation on the synthetic tree: every overlay
        # framework needs a tbd pair; CoreServices keeps its fenv symbols
        # out of both the generated source and the manifest.
        for fw in ("Security", "AVFoundation", "CoreGraphics", "CoreVideo"):
            for sdk in (mac_sdk, ios_sdk):
                fwdir = os.path.join(sdk, "System", "Library", "Frameworks",
                                     fw + ".framework")
                os.makedirs(fwdir, exist_ok=True)
                tag = os.path.basename(sdk)[0:4]
                with open(os.path.join(fwdir, fw + ".tbd"), "w") as f:
                    f.write("--- !tapi-tbd-v3\narchs: [ arm64 ]\nexports:\n"
                            "  - archs: [ arm64 ]\n"
                            "    symbols:         [ _%s%sOnly ]\n"
                            "    objc-classes: []\n" % (tag, fw))
        stub_dir = os.path.join(tmp, "stubsrc")
        shims_dir = os.path.join(tmp, "shims")
        os.makedirs(stub_dir)
        os.makedirs(shims_dir)
        check(gs.emit_overlays(mac_sdk, ios_sdk, stub_dir, shims_dir),
              "emit_overlays succeeds on the synthetic SDK tree")
        cs_overlay = os.path.join(stub_dir, "CoreServicesOverlay.m")
        if os.path.exists(cs_overlay):
            text = open(cs_overlay).read()
            check("__FE_DFL_ENV" not in text and "fesetenv" not in text,
                  "CoreServices overlay source: no fenv stubs (re-export "
                  "provides the real libm symbols)")
            check("_CoreServicesMacOnly" in text,
                  "CoreServices overlay source: macOS-only symbol stubbed")
        with open(os.path.join(shims_dir, "FenestraOverlayManifest.json")) as f:
            manifest = json.load(f)["frameworks"]
        check("CoreServices" in manifest and
              "__FE_DFL_ENV" not in manifest["CoreServices"]["missingSymbols"] and
              "_CoreServicesMacOnly" in manifest["CoreServices"]["missingSymbols"],
              "manifest: CoreServices entry without the libm re-export symbols")

        # Overlay emission: transparent forwarding shapes.
        osrc = gs.emit_overlay_source("Security", missing_syms, set())
        check('".globl _kSecOIDX509V1IssuerName\\n"' in osrc,
              "overlay constant: exported storage defined in assembly")
        check("CFStringRef kSecOIDX509V1IssuerName =" not in osrc,
              "overlay constant: no C definition that could clash with an SDK header")
        check("extern CFStringRef FNSlot_kSecOIDX509V1IssuerName;" in osrc,
              "overlay constant: unique C-visible alias for the fixup")
        check('FNSlot_kSecOIDX509V1IssuerName = CFSTR("kSecOIDX509V1IssuerName");' in osrc,
              "overlay constant: fallback set before any resolution")
        check('dlsym(h, "kSecOIDX509V1IssuerName")' in osrc,
              "overlay constant: dlsym uses the C name (dyld adds the underscore)")
        check('dlsym(h, "_kSecOIDX509V1IssuerName")' not in osrc,
              "overlay constant: never double the Mach-O underscore for dlsym")
        check("memcpy((void *)&FNSlot_kSecOIDX509V1IssuerName, p, sizeof(FNSlot_kSecOIDX509V1IssuerName));" in osrc,
              "overlay constant: original VALUE copied from the system storage")
        check("SecTrustEvaluate" not in osrc,
              "overlay does not stub symbols the iOS framework already has")

        # A macOS-only FUNCTION: branch-through-slot stub, no RTLD_DEFAULT.
        fsrc = gs.emit_overlay_source("Security", {"_SecFooOnlyOnMac"}, set())
        check('".globl _SecFooOnlyOnMac\\n"' in fsrc and '"br x16\\n"' in fsrc,
              "overlay function: pure jump (ABI-transparent for any signature)")
        check("void *FNOrig_SecFooOnlyOnMac = (void *)&FNFallback_SecFooOnlyOnMac;" in fsrc,
              "overlay function: slot defaults to the logging fallback")
        check('dlsym(h, "SecFooOnlyOnMac");' in fsrc,
              "overlay function: original resolved via the framework handle")
        check("dlsym(RTLD_DEFAULT" not in fsrc and "dlsym(RTLD_NEXT" not in fsrc
              and "RTLD_LAZY | RTLD_GLOBAL" in fsrc,
              "overlay resolves originals only via the framework handle")
        check("dli_fbase != selfBase" in fsrc,
              "overlay guards against resolving its own export")
        check("__attribute__((constructor))" in fsrc,
              "overlay resolution happens at load time, before guest code")
        check('movi v0.16b, #0' in fsrc,
              "fallback zeroes the vector return register too")

        # Typed constant override: NSAppKitVersionNumber is a double.
        tsrc = gs.emit_source("Test", {"_NSAppKitVersionNumber"}, set())
        check("double NSAppKitVersionNumber = 1894.0;" in tsrc,
              "NSAppKitVersionNumber emitted as a double, not a string pointer")
        check('CFStringRef const NSAppKitVersionNumber' not in tsrc,
              "no CFStringRef definition for the numeric constant")

        # Log path: the guest app bundle (via dladdr of the shim's own image),
        # not [NSBundle mainBundle] (read-only LiveContainer on device).
        for src_name, text in (("overlay", fsrc), ("stub", gs.emit_source("Test", set(), set()))):
            check("FNFenestraLogPath" in text and "dli_fname" in text
                  and 'rangeOfString:@".app/"' in text,
                  f"{src_name}: log written next to the guest app bundle")
            check("NSBundle mainBundle" not in text,
                  f"{src_name}: no read-only mainBundle log path")

    if failures == 0:
        print("generate_stubs parser test passed")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
