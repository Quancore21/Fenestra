#!/usr/bin/env python3
"""Generate iOS stub framework sources from the macOS SDK .tbd files.

For each framework listed in FRAMEWORKS this script reads the macOS SDK
.tbd (text-based dylib stub) files - including every sub-framework of an
umbrella such as Carbon - and writes a <name>.m implementing every exported
symbol:

  * ObjC classes (objc-classes / _OBJC_CLASS_$_) -> empty NSObject subclass
    (enough for the dynamic loader to bind the class reference; calling an
    unimplemented method fails loudly at use time, not at load time)
  * constants (`k*` and well-known NSString-constant suffixes such as
    *Notification, *Key, *ErrorDomain, *VersionNumber) -> real constant
    strings.  A NULL constant name passed to CFNotificationCenter means
    "every notification", so the string must be real, not zero.
  * everything else -> weak `long <name>(void)` that logs
    "unimplemented: <name>" (stderr and FNUnimplementedLog.txt in the app
    bundle) and returns 0.  Weak so that a hand-written real
    implementation in another translation unit (e.g. AppKit.m) wins the
    link without duplicate-symbol errors.
  * symbols that are not valid C identifiers (C++-mangled names) are
    aliased to a generic stub with __asm__.

The .tbd lists are wrapped across lines in the SDK files, so the parser
accumulates bracketed lists across lines (a line-oriented "one line, one
list" parse silently drops most of a framework's symbols - the bug that
made dyld report _kTISNotifySelectedKeyboardInputSourceChanged as missing).

Running the app with these stubs turns "Library not loaded"/"Symbol not
found" aborts into a running process that logs exactly which macOS API it
reaches for - the information needed to implement the API for real, one
symbol at a time.  There is no compiler on the device, so this must run in
CI / on a Mac (it needs xcrun and the macOS SDK).

usage: generate_stubs.py <output-dir> [--appkit-source <path to AppKit.m>]
                          [--overlays <shims-output-dir>]
  With --appkit-source, additionally writes AppKitStubs.m: stubs for every
  AppKit symbol, with classes already defined by AppKit.m excluded, for
  linking together with the hand-written shim.
  With --overlays, additionally writes <Name>Overlay.m for the trimmed
  frameworks (OVERLAY_FRAMEWORKS) and FenestraOverlayManifest.json (the
  macOS-only symbol lists, also for MANIFEST_CANDIDATES) into the shims
  output directory that ships with the app.
"""
import json
import os
import re
import subprocess
import sys

# Frameworks Unity and friends link against that do not exist on iOS.
# AudioUnit is NOT stubbed: its API lives in AudioToolbox on iOS and the
# converter redirects to it.
FRAMEWORKS = ["Carbon", "SecurityFoundation", "OpenGL", "Quartz"]

# Frameworks that EXIST on iOS but export only a subset of the macOS symbols.
# For these a shim is not enough - the load command points at the (real)
# system framework and dyld resolves every symbol against it, including the
# macOS-only ones the device does not have.  The overlay approach: build a
# bundle-local <Name>.framework that re-exports the real iOS framework and
# additionally implements the symbols missing on iOS (the macOS-minus-iOS
# tbd diff).  The converter rewrites the dependency to @rpath/<Name>...
#
# Transparent by construction: the public SDK .tbd files omit SPI symbols
# that the actual system binary DOES export, so a plain stub could shadow a
# real system implementation.  Overlay symbols therefore resolve the
# original at load time (dlopen of the system path + dlsym on that handle,
# never RTLD_DEFAULT/RTLD_NEXT) and forward to it - functions via a
# register-transparent branch-through-slot, data by copying the original
# value over the fallback storage.  The fallback (log + return 0) runs only
# when the original genuinely does not exist.
OVERLAY_FRAMEWORKS = ["Security", "AVFoundation", "CoreGraphics", "CoreVideo",
                      "CoreServices"]

# Extra libraries an overlay re-exports in addition to its own framework,
# and the overlay source must NOT re-define their symbols (a strong
# generated stub plus a re-export of the same name is a duplicate-symbol
# link error).  CoreServices is the real-world instance: macOS
# CoreServices.tbd exports the libm fenv symbols (_FE_DFL_ENV,
# _fesetenv, _fegetenv - UnityPlayer binds its fenv imports to
# CoreServices, per the 2026-12-02 device log), the iOS one does not.
# Re-exporting the real iOS libm gives the guest the actual
# implementations and values - better than stubs, and correct for the
# 16-byte fenv_t data symbol the 8-byte overlay slots cannot hold.
OVERLAY_REEXPORT_LIBS = {
    "CoreServices": ("usr/lib/system/libsystem_m.tbd",),
}

# Additional candidate trimmed frameworks: not overlaid (yet), but their
# macOS-only symbol lists go into FenestraOverlayManifest.json so the
# converter's preflight can report "iOS Security.framework lacks these N
# symbols your app imports" up front instead of dyld naming one per launch.
MANIFEST_CANDIDATES = [
    "CoreGraphics", "CoreVideo", "CoreAudio", "CoreServices",
    "CoreFoundation", "CFNetwork", "SystemConfiguration", "Metal",
    "QuartzCore", "AppKit", "Security", "AVFoundation", "IOKit", "GSS",
    "OpenAL",
]

HEADER = """\
// AUTO-GENERATED by Fenestra/Shims/generate_stubs.py from the macOS
// SDK .tbd files - do not edit.  Stub exports for macOS {fw}:
//   ObjC classes -> empty NSObject subclasses
//   constants (k*, *Notification, *Key, ...) -> real constant strings
//   everything else -> weak function that logs and returns 0
"""

C_IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
DATA_SUFFIX = (
    "Notification", "Key", "ErrorDomain", "ExceptionName",
    "VersionNumber", "Identifier", "DidChange",
)

# Data symbols whose real type is NOT a string pointer.  Emitting them as
# CFStringRef would hand the guest the pointer bits reinterpreted as a
# number (e.g. Unity reads NSAppKitVersionNumber to gate macOS code paths).
# The value is the macOS 10.15 (Catalina) version number - a sane modern
# baseline that does not advertise APIs newer than the shims can back.
DATA_OVERRIDES = {
    "NSAppKitVersionNumber": ("double", "1894.0"),
}
CLASS_RE = re.compile(r"@\s*(?:interface|implementation)\s+(\w+)")

TBD_FIELDS = ("symbols", "weak-symbols", "objc-classes", "objc-eh-types")

# Shared logging runtime emitted into every generated source.  The log file
# must live in the GUEST app bundle (writable Documents/Applications/<X>.app),
# not [NSBundle mainBundle] - inside LiveContainer the process main bundle is
# LiveContainer itself, which is read-only on device.  The shim finds its own
# image path with dladdr and takes the prefix up to ".app/"; when that fails
# (e.g. a host build) it falls back to the temporary directory.
LOG_RUNTIME = r'''static NSString *FNFenestraLogPath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((void *)FNFenestraLogPath, &info) && info.dli_fname) {
            NSString *image = [NSString stringWithUTF8String:info.dli_fname];
            NSRange r = [image rangeOfString:@".app/" options:NSBackwardsSearch];
            if (r.location != NSNotFound) {
                path = [[image substringToIndex:NSMaxRange(r)]
                    stringByAppendingPathComponent:@"FNUnimplementedLog.txt"];
            }
        }
        if (!path.length) {
            NSString *dir = [NSTemporaryDirectory()
                stringByAppendingPathComponent:@"Fenestra"];
            [NSFileManager.defaultManager createDirectoryAtPath:dir
                withIntermediateDirectories:YES attributes:nil error:nil];
            path = [dir stringByAppendingPathComponent:@"FNUnimplementedLog.txt"];
        }
    });
    return path;
}

static void FNStubUnimplemented(const char *name) {
    fprintf(stderr, "[Fenestra] unimplemented: %s\n", name);
    static FILE *logFile = NULL;
    static BOOL logTried = NO;
    if (!logTried) {
        logTried = YES;
        NSString *p = FNFenestraLogPath();
        if (p.length) {
            logFile = fopen(p.fileSystemRepresentation, "a");
            if (logFile) setvbuf(logFile, NULL, _IOLBF, 0);
        }
    }
    if (logFile) fprintf(logFile, "unimplemented: %s\n", name);
}'''


def macos_sdk_path():
    return subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True
    ).strip()


def iphoneos_sdk_path():
    return subprocess.check_output(
        ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True
    ).strip()


def parse_tbd(path, symbols, classes):
    """Collect symbols / objc classes from a tbd file.

    The bracketed lists wrap across lines, and in tbd-v3 files they sit
    nested under repeated "- archs:" blocks, so a simple per-line parse
    loses most entries.  Accumulate every bracketed list belonging to one
    of the tracked fields until its closing bracket.
    """
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except OSError as e:
        print(f"warning: cannot read {path}: {e}", file=sys.stderr)
        return
    collecting = None   # field name currently being accumulated
    buf = ""
    for line in text.splitlines():
        s = line.strip()
        if collecting is not None:
            buf += " " + s
            if "]" in s:
                _emit_field_items(collecting, buf, symbols, classes)
                collecting, buf = None, ""
            continue
        for field in TBD_FIELDS:
            if not s.startswith(field + ":"):
                continue
            value = s[len(field) + 1:]
            b = value.find("[")
            if b == -1:
                break
            if "]" in value[b:]:
                _emit_field_items(field, value, symbols, classes)
            else:
                # List wraps across lines: keep the FULL value (bracket
                # included) so _emit_field_items can find it later.
                collecting, buf = field, value
            break


def _emit_field_items(field, value, symbols, classes):
    b = value.find("[")
    e = value.rfind("]")
    if b == -1 or e == -1 or e < b:
        return
    for item in value[b + 1:e].split(","):
        item = item.strip().strip('"').strip("'").strip()
        if not item:
            continue
        if field.startswith("objc"):
            classes.add(item)
        else:
            symbols.add(item)


def tbd_files_for(sdk, fw):
    base = os.path.join(sdk, "System", "Library", "Frameworks", fw + ".framework")
    files = []
    own = os.path.join(base, fw + ".tbd")
    if os.path.exists(own):
        files.append(own)
    else:
        print(f"warning: {own} not found", file=sys.stderr)
    # Umbrella frameworks re-export their sub-frameworks (Carbon ->
    # HIToolbox/...,  Quartz -> ImageKit/PDFKit/...):  their symbols are
    # part of the umbrella's contract for binaries linking "Carbon".
    sub = os.path.join(base, "Frameworks")
    if os.path.isdir(sub):
        for d in sorted(os.listdir(sub)):
            if not d.endswith(".framework"):
                continue
            stem = d[: -len(".framework")]
            t = os.path.join(sub, d, stem + ".tbd")
            if os.path.exists(t):
                files.append(t)
    return files


def is_data_symbol(name):
    if name and name[0] in "kK":
        return True
    return any(name.endswith(sfx) for sfx in DATA_SUFFIX)


def emit_source(fw, symbols, classes, weak_data=False, exclude_classes=()):
    lines = [HEADER.format(fw=fw),
             "#import <Foundation/Foundation.h>",
             "#import <CoreFoundation/CFString.h>",
             "#import <dlfcn.h>",
             "#include <stdio.h>",
             "",
             *LOG_RUNTIME.splitlines(),
             "",
             ]
    emitted_data = set()
    emitted_fn = set()
    weird = []
    weak = "weak, " if weak_data else ""
    for c in sorted(classes):
        if not C_IDENT.match(c):
            continue
        if c in exclude_classes:
            continue
        lines.append(f"@interface {c} : NSObject @end")
        lines.append(f"@implementation {c} @end")
    if classes:
        lines.append("")
    for s in sorted(symbols):
        if s.startswith(("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_IVAR_$_",
                         "_OBJC_EHTYPE_$_", "_OBJC_CATEGORY_$_")):
            # Class/ivar/category symbols come from the @implementation above.
            continue
        name = s[1:] if s.startswith("_") else s
        if not C_IDENT.match(name):
            # Swift-mangled or otherwise assembler-hostile name ($, .): there
            # is no portable way to alias it in inline asm, and guests rarely
            # import these directly.  Leave it unstubbed - if a load needs it,
            # the symbol-gap report names it honestly.
            weird.append(s)
            continue
        if is_data_symbol(name):
            if name in emitted_data:
                continue
            emitted_data.add(name)
            if name in DATA_OVERRIDES:
                ctype, value = DATA_OVERRIDES[name]
                lines.append(
                    f"__attribute__(({weak}used)) {ctype} {name} = {value};"
                )
            else:
                lines.append(
                    f'__attribute__(({weak}used)) CFStringRef const {name} = CFSTR("{name}");'
                )
        else:
            if name in emitted_fn:
                continue
            emitted_fn.add(name)
            lines.append(
                f'__attribute__((weak, used, noinline)) long {name}(void) '
                f'{{ FNStubUnimplemented("{name}"); return 0; }}'
            )
    if weird:
        lines.append("")
        lines.append("// Not stubbed (assembler-hostile names, e.g. Swift-mangled):")
        for s in weird[:40]:
            lines.append(f"//   {s}")
        if len(weird) > 40:
            lines.append(f"//   ... and {len(weird) - 40} more")
    return "\n".join(lines) + "\n"


def emit_framework(sdk, fw, out_dir, exclude_classes=()):
    symbols, classes = set(), set()
    files = tbd_files_for(sdk, fw)
    if not files:
        print(f"error: no .tbd files found for {fw}", file=sys.stderr)
        return False
    for t in files:
        parse_tbd(t, symbols, classes)
    src = emit_source(fw, symbols, classes, weak_data=bool(exclude_classes),
                      exclude_classes=exclude_classes)
    dst = os.path.join(out_dir, fw + ("Stubs" if exclude_classes else "") + ".m")
    with open(dst, "w", encoding="utf-8", newline="\n") as f:
        f.write(src)
    print(f"{fw}: {len(symbols)} symbols, {len(classes)} classes -> {dst}")
    return True


def overlay_diff(macos_sdk, ios_sdk, fw):
    """macOS-only exports of a framework that also exists on iOS.

    Returns (missing_symbols, missing_classes) or (None, None) when either
    SDK lacks the framework's tbd entirely.
    """
    mac_syms, mac_classes = set(), set()
    ios_syms, ios_classes = set(), set()
    mac_files = tbd_files_for(macos_sdk, fw)
    ios_files = tbd_files_for(ios_sdk, fw)
    if not mac_files or not ios_files:
        return None, None
    for t in mac_files:
        parse_tbd(t, mac_syms, mac_classes)
    for t in ios_files:
        parse_tbd(t, ios_syms, ios_classes)
    return mac_syms - ios_syms, mac_classes - ios_classes


def overlay_missing_symbols(macos_sdk, ios_sdk, fw):
    """The symbol set an overlay for `fw` must implement.

    The macOS-minus-iOS tbd diff, minus whatever the overlay's extra
    re-exports (OVERLAY_REEXPORT_LIBS) already provide - defining those
    again would be a duplicate-symbol link error, and reporting them as
    missing would be wrong (the guest binds them through the re-export).
    Returns (missing_symbols, missing_classes) or (None, None) when either
    SDK lacks the framework's tbd entirely.
    """
    missing_syms, missing_classes = overlay_diff(macos_sdk, ios_sdk, fw)
    if missing_syms is None:
        return None, None
    for rel in OVERLAY_REEXPORT_LIBS.get(fw, ()):
        provided, _ = set(), set()
        parse_tbd(os.path.join(ios_sdk, rel), provided, set())
        missing_syms -= provided
    return missing_syms, missing_classes


def emit_overlay_source(fw, symbols, classes):
    """Source for an overlay framework: transparent on top of the real one.

    Functions become branch-through-slot stubs - a load into the
    intra-procedure scratch register and `br`, i.e. a pure jump that changes
    no argument, return-value or stack state, so it is ABI-correct for any
    signature (including variadic and struct returns) without needing the
    prototype.  The slot is initialized to the logging fallback and, in the
    image constructor, replaced with the ORIGINAL system symbol when the
    real framework exports it (public .tbd files omit SPI).

    Data symbols get fallback storage that the constructor overwrites by
    copying the original's VALUE (dlsym returns the address of the storage,
    not the value) - correct for every pointer and scalar constant up to
    8 bytes, which is what these frameworks' data exports are.
    """
    lines = ["// AUTO-GENERATED by Fenestra/Shims/generate_stubs.py - do not edit.",
             f"// iOS overlay for macOS {fw}: re-exports the real iOS framework",
             "// (linker -reexport_framework) and implements the macOS-only symbols",
             "// TRANSPARENTLY:",
             "//   ObjC classes -> empty NSObject subclasses (only when the macOS",
             "//     tbd lists them and the iOS tbd does not)",
             "//   data (k*, *Notification, ...) -> fallback constant storage,",
             "//     replaced by the ORIGINAL system value at load time when the",
             "//     real framework exports it (public tbd files omit SPI)",
             "//   functions -> branch-through-slot stubs: every call jumps to the",
             "//     original system symbol when it exists (register- and",
             "//     stack-transparent, any signature), otherwise to a logging",
             "//     fallback that returns zero",
             "",
             "#import <Foundation/Foundation.h>",
             "#import <CoreFoundation/CFString.h>",
             "#import <dlfcn.h>",
             "#include <string.h>",
             "#include <stdio.h>",
             "",
             *LOG_RUNTIME.splitlines(),
             "",
             "// The ORIGINAL system framework, by absolute path - never",
             "// RTLD_DEFAULT (could find this overlay's own export) and never",
             "// RTLD_NEXT (load-order dependent).  A handle-scoped dlsym only",
             "// searches that image and its re-exports, which cannot loop back",
             "// into this overlay.",
             "static void *FNOverlayHandle(const char *fw) {",
             "    char path[256];",
             '    snprintf(path, sizeof(path), "/System/Library/Frameworks/%s.framework/%s", fw, fw);',
             "    return dlopen(path, RTLD_LAZY | RTLD_GLOBAL);",
             "}",
             "",
             "// Guard: a symbol that resolves back into THIS overlay (dli_fbase",
             "// equal to our own image base) is treated as not found.",
             "static BOOL FNOverlayIsForeign(void *addr, void *selfBase) {",
             "    Dl_info info;",
             "    return addr != NULL && dladdr(addr, &info) != 0 &&",
             "           info.dli_fbase != selfBase;",
             "}",
             "",
             ]
    emitted_data = set()
    data_types = {}
    emitted_fn = set()
    weird = []
    for c in sorted(classes):
        if not C_IDENT.match(c):
            continue
        lines.append(f"@interface {c} : NSObject @end")
        lines.append(f"@implementation {c} @end")
    if classes:
        lines.append("")
    for s in sorted(symbols):
        if s.startswith(("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_IVAR_$_",
                         "_OBJC_EHTYPE_$_", "_OBJC_CATEGORY_$_")):
            continue
        raw = s[1:] if s.startswith("_") else s
        if not C_IDENT.match(raw):
            weird.append(s)
            continue
        if raw in classes:
            # The class itself is emitted above; a second definition of the
            # same name (e.g. a bare class symbol in the symbols list) would
            # be a duplicate-symbol link error.
            continue
        if is_data_symbol(raw):
            if raw in emitted_data:
                continue
            emitted_data.add(raw)
            if raw in DATA_OVERRIDES:
                ctype, value = DATA_OVERRIDES[raw]
            else:
                ctype, value = "CFStringRef", f'CFSTR("{raw}")'
            data_types[raw] = (ctype, value)
            # The exported storage is defined in ASSEMBLY, never as a C
            # variable: a C definition of e.g. 'CFStringRef kSecAttrAccess'
            # clashes with the SDK header declaration 'const CFStringRef
            # kSecAttrAccess' (the iOS tbd may omit public symbols the header
            # still declares - exactly the tbd-vs-reality gap the transparent
            # resolution covers).  Two labels, one 8-byte slot: the exported
            # name and a unique C-visible alias for the fixup code.
            lines += [
                "__asm__(",
                '    ".data\\n.align 3\\n"',
                f'    ".globl _{raw}\\n"',
                f'    ".globl _FNSlot_{raw}\\n"',
                f'"_{raw}:\\n"',
                f'"_FNSlot_{raw}:\\n"',
                '    ".quad 0\\n"',
                ");",
                f"extern {ctype} FNSlot_{raw};",
            ]
        else:
            if raw in emitted_fn:
                continue
            emitted_fn.add(raw)
            lines += [
                # Zeroes the integer AND the vector return registers, so a
                # caller expecting float/double gets 0.0 rather than garbage.
                "__attribute__((used, noinline)) long "
                f"FNFallback_{raw}(void) {{",
                '    __asm__ volatile("movi v0.16b, #0");',
                f'    FNStubUnimplemented("{raw}");',
                "    return 0;",
                "}",
                f"void *FNOrig_{raw} = (void *)&FNFallback_{raw};",
                "__asm__(",
                '    ".text\\n.align 2\\n"',
                f'    ".globl _{raw}\\n"',
                f'"_{raw}:\\n"',
                f'    "adrp x16, _FNOrig_{raw}@PAGE\\n"',
                f'    "ldr x16, [x16, _FNOrig_{raw}@PAGEOFF]\\n"',
                '    "br x16\\n"',
                ");",
            ]
    if weird:
        lines.append("")
        lines.append("// Not stubbed (assembler-hostile names, e.g. Swift-mangled):")
        for s in weird[:40]:
            lines.append(f"//   {s}")
        if len(weird) > 40:
            lines.append(f"//   ... and {len(weird) - 40} more")
    # Constructor: resolve every overlay symbol against the original once,
    # before any guest code can run (dyld runs initializers of dependencies
    # before the executable's; guest code runs after all initializers).
    lines += ["",
              "__attribute__((constructor)) static void FNOverlayInit(void) {",
              "    // Fallbacks first: even if the original framework cannot be",
              "    // opened, no exported constant is left NULL (a NULL notification",
              "    // name, for instance, means 'every notification' to",
              "    // CFNotificationCenter).",
              ]
    for raw in sorted(emitted_data):
        lines.append(f'    FNSlot_{raw} = {data_types[raw][1]};')
    lines += [
              "    Dl_info si;",
              "    void *selfBase = dladdr((void *)FNOverlayInit, &si)",
              "        ? si.dli_fbase : NULL;",
              f'    void *h = FNOverlayHandle("{fw}");',
              "    if (!h) {",
              f'        FNStubUnimplemented("overlay {fw}: original framework not loadable; using fallbacks");',
              "        return;",
              "    }",
              "    void *p;",
              "    long forwarded = 0, fallback = 0;"]
    for raw in sorted(emitted_data):
        lines += [
            # dlsym takes the C name; dyld itself prepends the Mach-O
            # underscore (verified in DyldAPIs.cpp), so passing "_{raw}"
            # would search for "__{raw}" and never match.
            f'    p = dlsym(h, "{raw}");',
            "    if (FNOverlayIsForeign(p, selfBase)) {",
            f"        memcpy((void *)&FNSlot_{raw}, p, sizeof(FNSlot_{raw})); forwarded++;",
            "    } else {",
            f'        FNStubUnimplemented("{raw} (no original; fallback constant)"); fallback++;',
            "    }",
        ]
    for raw in sorted(emitted_fn):
        lines += [
            f'    p = dlsym(h, "{raw}");',
            "    if (FNOverlayIsForeign(p, selfBase)) {",
            f"        FNOrig_{raw} = p; forwarded++;",
            "    } else {",
            f'        FNStubUnimplemented("{raw}"); fallback++;',
            "    }",
        ]
    lines += [
        "    char line[128];",
        f'    snprintf(line, sizeof(line), "overlay {fw}: %ld forwarded to original, %ld fallback", forwarded, fallback);',
        "    FNStubUnimplemented(line);",
        "}",
        ]
    return "\n".join(lines) + "\n"


def emit_overlays(macos_sdk, ios_sdk, src_dir, shims_out_dir):
    """Write overlay stub sources and FenestraOverlayManifest.json.

    Overlay sources go next to the other generated sources (src_dir, the
    build.sh scratch dir); the manifest goes into the final shims output
    directory, which ships with the app so the converter's preflight can
    read it at conversion time.
    """
    manifest = {"formatVersion": 1, "frameworks": {}}
    for fw in OVERLAY_FRAMEWORKS:
        missing_syms, missing_classes = overlay_missing_symbols(macos_sdk, ios_sdk, fw)
        if missing_syms is None:
            print(f"error: no tbd pair for overlay framework {fw}", file=sys.stderr)
            return False
        src = emit_overlay_source(fw, missing_syms, missing_classes)
        dst = os.path.join(src_dir, fw + "Overlay.m")
        with open(dst, "w", encoding="utf-8", newline="\n") as f:
            f.write(src)
        print(f"{fw} overlay: {len(missing_syms)} macOS-only symbols, "
              f"{len(missing_classes)} classes -> {dst}")
        manifest["frameworks"][fw] = {
            "missingSymbols": sorted(missing_syms),
            "missingClasses": sorted(missing_classes),
        }
    # The rest of the candidate list: manifest entries only (informational,
    # feeds the preflight's "missing symbols in a trimmed system framework"
    # report; no overlay is built for them until a device log demands one).
    for fw in MANIFEST_CANDIDATES:
        if fw in manifest["frameworks"]:
            continue
        missing_syms, missing_classes = overlay_diff(macos_sdk, ios_sdk, fw)
        if missing_syms is None:
            print(f"note: skipping {fw} from the manifest (no tbd pair)",
                  file=sys.stderr)
            continue
        manifest["frameworks"][fw] = {
            "missingSymbols": sorted(missing_syms),
            "missingClasses": sorted(missing_classes),
        }
        print(f"{fw}: {len(missing_syms)} macOS-only symbols (manifest only)")
    mpath = os.path.join(shims_out_dir, "FenestraOverlayManifest.json")
    with open(mpath, "w", encoding="utf-8", newline="\n") as f:
        json.dump(manifest, f, indent=1, sort_keys=True)
    print(f"overlay manifest -> {mpath} "
          f"({len(manifest['frameworks'])} frameworks)")
    return True


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__, file=sys.stderr)
        return 2
    out_dir = args[0]
    os.makedirs(out_dir, exist_ok=True)
    sdk = macos_sdk_path()
    for fw in FRAMEWORKS:
        if not emit_framework(sdk, fw, out_dir):
            return 1
    # AppKit: merge the generated stubs with the hand-written shim.  The
    # stubs are emitted weak, so the real implementations in AppKit.m win;
    # classes defined there must not be re-declared (duplicate class
    # symbols are a link error, not a weak/strong pick).
    if "--appkit-source" in args:
        src_path = args[args.index("--appkit-source") + 1]
        with open(src_path, encoding="utf-8", errors="replace") as f:
            defined = set(CLASS_RE.findall(f.read()))
        if not emit_framework(sdk, "AppKit", out_dir, exclude_classes=defined):
            return 1
    # Overlays for frameworks iOS trims (Security and friends) plus the
    # manifest of macOS-only symbols the converter's preflight reports from.
    if "--overlays" in args:
        shims_out = args[args.index("--overlays") + 1]
        os.makedirs(shims_out, exist_ok=True)
        if not emit_overlays(sdk, iphoneos_sdk_path(), out_dir, shims_out):
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
