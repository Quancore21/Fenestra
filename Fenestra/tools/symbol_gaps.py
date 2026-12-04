#!/usr/bin/env python3
"""Symbol-gap factory: static diff of an app bundle's imports against the
Fenestra shim coverage.

The "великий завод" — turns "one device crash per iteration" into "fix whole
classes per iteration".  For every Mach-O in a macOS .app bundle it maps each
undefined import to the framework the two-level ordinal binds to, then diffs
the union of imports against what the shims actually implement:

  - shim-real     real hand-written code in Fenestra/Shims/*.m
  - shim-stub     covered by a generated weak stub / overlay (log + return 0
                  or transparent forwarding) — resolves, but is a no-op or a
                  forward, and selector-level behavior is NOT implemented
  - unknown       binds to a real iOS framework we neither shim, stub nor
                  overlay — dyld resolves it against the device binary; any
                  macOS-only symbol in this bucket is a dlopen_preflight
                  blocker or a silent bind failure

No Apple SDK needed: the macOS side is parsed from the binaries themselves
(same symtab rules as app_audit.py: GET_LIBRARY_ORDINAL = high byte of
n_desc, 1-based over LOAD/WEAK/REEXPORT/LAZY/UPWARD commands).

usage: python symbol_gaps.py <path-to-.app-or-.ipa-extracted> [--out FILE]
"""

import os
import re
import sys
import json
import argparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import app_audit  # noqa: E402  (reuses the Mach-O parsing; no external deps)


HERE = os.path.dirname(os.path.abspath(__file__))
SHIMS_DIR = os.path.join(HERE, os.pardir, "Shims")

# Frameworks with a bundle-local shim, in three coverage tiers.  Derived from
# Fenestra/Shims/build.sh — keep in sync.
SHIM_REAL_FRAMEWORKS = {"AppKit"}
SHIM_STUB_FRAMEWORKS = {"Carbon", "SecurityFoundation", "OpenGL", "Quartz"}
OVERLAY_FRAMEWORKS = {"Security", "AVFoundation", "CoreGraphics", "CoreVideo",
                      "CoreServices"}

# The converter remaps some dependencies to iOS equivalents before the shims
# even matter — a redirect is not a gap.  Keep in sync with FNMacAppConverter.
CONVERTER_REDIRECTS = {
    "AudioUnit": "redirected to AudioToolbox by the converter (iOS AudioUnit "
                 "lives there; the API surface matches)",
}

# AppKit subsystem keywords, for batching the not-yet-implemented surface.
SUBSYSTEMS = [
    ("window/screen", re.compile(r"Window|Screen|Frame|Desktop")),
    ("events", re.compile(r"Event|Responder|Key|Tracking|Cursor|Drag")),
    ("views/drawing", re.compile(r"View|Layer|Color|Image|Draw|Graphic|Bezier")),
    ("menus", re.compile(r"Menu|Toolbar|Item")),
    ("panels/dialogs", re.compile(r"Panel|Alert|Dialog|Sheet|Open|Save")),
    ("fonts/text", re.compile(r"Font|Text|String.*Attribut|Typograph")),
    ("app lifecycle", re.compile(r"Application|App(?![A-Za-z])|Workspace|Process")),
    ("speech/accessibility", re.compile(r"Speech|Accessibility|Voice")),
]

CLASS_PREFIXES = ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_")


def framework_of(install_name):
    """'.../Foo.framework/Versions/C/Foo' -> 'Foo'; '/usr/lib/libSystem.B.dylib'
    -> 'libSystem'; None for @rpath/@loader_path placeholders we cannot name."""
    name = install_name or ""
    if not name or name.startswith(("@rpath", "@loader_path", "@executable_path")):
        return None
    if ".framework/" in name:
        seg = [s for s in name.split("/") if s.endswith(".framework")]
        if seg:
            return seg[-1][: -len(".framework")]
    base = name.rsplit("/", 1)[-1]
    return base.split(".", 1)[0] or None


def load_shim_sources():
    """All shim .m sources, with the ObjC classes and C symbols they implement."""
    src_dir = os.path.normpath(SHIMS_DIR)
    texts, classes = {}, set()
    for fn in sorted(os.listdir(src_dir)):
        if not fn.endswith(".m"):
            continue
        with open(os.path.join(src_dir, fn), encoding="utf-8", errors="replace") as f:
            text = f.read()
        texts[fn] = text
        classes.update(app_audit.CLASS_RE.findall(text) if hasattr(app_audit, "CLASS_RE")
                       else re.findall(r"@\s*(?:interface|implementation)\s+(\w+)", text))
    return texts, classes


def implemented_c_symbol(name, shim_texts):
    for fn, text in shim_texts.items():
        if re.search(r"\b%s\b" % re.escape(name), text):
            return fn
    return None


def arm64_slice(rec):
    for sl in rec.get("slices", ()):
        if sl.get("cputypeName") == "arm64":
            return sl
    return rec.get("slices", [None])[0]


def analyze_image(path, rel, shim_texts, shim_classes, per_lib):
    rec = app_audit.analyze_macho_file(path, rel)
    sl = arm64_slice(rec)
    if not sl:
        return 0
    dylibs = sl.get("dylibs", [])
    # Two-level ordinals are 1-based over LOAD/WEAK/REEXPORT/LAZY/UPWARD load
    # commands in order; sl["dylibs"] holds exactly those, no LC_ID entries.
    counts = 0
    for imp in sl.get("imports", []):
        ordinal = imp["ordinal"]
        name = imp["name"]
        counts += 1
        if 1 <= ordinal <= len(dylibs):
            fw = framework_of(dylibs[ordinal - 1]["name"])
        else:
            fw = None
        if name.startswith(CLASS_PREFIXES):
            # "_OBJC_CLASS_$_NSWindow" -> "NSWindow": everything after the
            # last $ still carries the mangled underscore, strip it.
            cls = name.rsplit("$", 1)[-1].lstrip("_")
            tier = "shim-real" if cls in shim_classes else "shim-stub"
            key = fw or "unknown"
        else:
            # Import names carry the compiler's leading underscore that the
            # C identifier in the sources does not ("_NSApplicationMain" is
            # implemented as "NSApplicationMain").
            where = implemented_c_symbol(name.lstrip("_"), shim_texts)
            tier = "shim-real" if where else None
            key = fw or "unknown"
        per_lib.setdefault(key, {"shim-real": set(), "shim-stub": set(),
                                 "imports": set(), "weak": 0})
        per_lib[key]["imports"].add(name)
        if tier:
            per_lib[key][tier].add(name)
        if imp["weak"]:
            per_lib[key]["weak"] += 1
    return counts


def classify_library(fw):
    if fw in CONVERTER_REDIRECTS:
        return CONVERTER_REDIRECTS[fw]
    if fw in SHIM_REAL_FRAMEWORKS:
        return "shim (real code + weak stubs)"
    if fw in SHIM_STUB_FRAMEWORKS:
        return "stub framework (log + return 0)"
    if fw in OVERLAY_FRAMEWORKS:
        return "overlay (re-export + transparent forwarding)"
    return "unknown — binds to the real iOS framework"


def subsystem_of(name):
    clean = re.sub(r"^_?OBJC_[A-Z]+_\$_", "", name)
    for label, rx in SUBSYSTEMS:
        if rx.search(clean):
            return label
    return "peripheral/other"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("app_path")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    root = args.app_path
    shim_texts, shim_classes = load_shim_sources()
    per_lib = {}
    total = 0
    images = 0
    for dirpath, _dirs, files in os.walk(root):
        for fn in sorted(files):
            p = os.path.join(dirpath, fn)
            with open(p, "rb") as f:
                head = f.read(4)
            if head[:4] not in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf",
                                b"\xca\xfe\xba\xbe", b"\xce\xfa\xed\xfe"):
                continue
            rel = os.path.relpath(p, root)
            n = analyze_image(p, rel, shim_texts, shim_classes, per_lib)
            if n:
                images += 1
                total += n

    out_path = args.out or os.path.join(HERE, os.pardir, "Docs", "SYMBOL_GAPS.md")
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    lines = ["# Symbol gaps — static factory report",
             "",
             "Target: `%s`.  Imports are grouped by the framework the two-level"
             % root,
             "ordinal binds to; tiers: **shim-real** (hand-written code),"
             " **shim-stub** (weak stub /",
             "overlay forwarding — resolves but does not behave),"
             " **unknown** (real iOS framework —",
             "macOS-only symbols here are device blockers).",
             "",
             "%d images parsed, %d undefined imports." % (images, total),
             "",
             "## Per-library summary",
             "",
             "| library | tier | imports | shim-real | shim-stub | unknown |",
             "|---|---|---|---|---|---|",
             ]
    rows = sorted(per_lib.items(), key=lambda kv: -len(kv[1]["imports"]))
    for fw, d in rows:
        imp, real, stub = d["imports"], d["shim-real"], d["shim-stub"]
        unknown = len(imp) - len(real) - len(stub)
        lines.append("| %s | %s | %d | %d | %d | %d |"
                     % (fw or "(unnamed)", classify_library(fw), len(imp),
                        len(real), len(stub), unknown))

    # Batch-1 focus: the first rendered frame gates on window/events/lifecycle.
    lines += ["", "## Batch 1 — window / events / lifecycle (first-frame gate)",
              ""]
    for fw, d in rows:
        if fw not in SHIM_REAL_FRAMEWORKS:
            continue
        missing = d["imports"] - d["shim-real"]
        if not missing:
            lines.append("%s: every import has real shim code." % fw)
            continue
        by_batch = {}
        for name in sorted(missing):
            by_batch.setdefault(subsystem_of(name), []).append(name)
        for label in ("window/screen", "events", "views/drawing", "menus",
                      "app lifecycle", "panels/dialogs", "fonts/text",
                      "speech/accessibility", "peripheral/other"):
            names = by_batch.get(label)
            if not names:
                continue
            lines += ["", "### %s (%d)" % (label, len(names)), "",
                      "`" + "`, `".join(names) + "`"]

    # Unknown-binding libraries: the real device risks.  The "unknown" key
    # holds @rpath-bound imports (the bundle's own dylibs) — not a risk.
    lines += ["", "## Libraries binding to real iOS frameworks (no shim, stub or overlay)", ""]
    any_unknown = False
    for fw, d in rows:
        if fw is None or fw == "unknown" or fw in (SHIM_REAL_FRAMEWORKS
                                                   | SHIM_STUB_FRAMEWORKS
                                                   | OVERLAY_FRAMEWORKS):
            continue
        any_unknown = True
        real = d["shim-real"]
        listed = sorted(d["imports"])
        if len(listed) > 40:
            shown = listed[:40] + ["… %d more" % (len(listed) - 40)]
        else:
            shown = listed
        note = (" (%d already implemented in shims)" % len(real)) if real else ""
        redirect = CONVERTER_REDIRECTS.get(fw)
        if redirect:
            note = " (converter handles this: %s)" % redirect
        lines += ["### %s — %d imports%s" % (fw, len(listed), note), "",
                  "`" + "`, `".join(shown) + "`", ""]
    if not any_unknown:
        lines.append("none — every import binds to a shim, stub or overlay.")

    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    with open(os.path.splitext(out_path)[0] + ".json", "w", encoding="utf-8") as f:
        json.dump({fw: {"tier": classify_library(fw),
                        "imports": sorted(d["imports"]),
                        "shimReal": sorted(d["shim-real"]),
                        "shimStub": sorted(d["shim-stub"]),
                        "weak": d["weak"]}
                   for fw, d in per_lib.items()}, f, indent=1)

    print("wrote %s" % out_path)
    for fw, d in rows[:12]:
        imp, real = d["imports"], d["shim-real"]
        print("  %-24s tier=%-14s imports=%-5d real=%d" %
              (fw or "(unnamed)", classify_library(fw), len(imp), len(real)))


if __name__ == "__main__":
    main()
