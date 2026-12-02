#!/usr/bin/env python3
"""Tests for Fenestra/tools/app_audit.py (host, pytest, no SDK needed).

The synthetic Mach-O files are built directly as bytes with struct.pack,
mirroring how Fenestra/Tests/test_macho.c builds in-memory Mach-O images
for the C analyser.  Every test runs the full audit pipeline on a
synthetic .app bundle (or .zip) and checks the dossier: gates, blockers
and the parsed slice records.
"""
import os
import struct
import sys
import zipfile

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "tools"))
import app_audit as au  # noqa: E402

MH_MAGIC_64 = au.MH_MAGIC_64
CPU_ARM64 = au.CPU_ABI64 | au.CPU_TYPE_ARM
CPU_X86_64 = au.CPU_ABI64 | au.CPU_TYPE_X86
LC_LOAD_DYLIB = au.LC_LOAD_DYLIB
LC_LOAD_WEAK_DYLIB = au.LC_LOAD_WEAK_DYLIB
LC_SYMTAB = au.LC_SYMTAB
LC_MAIN = au.LC_MAIN
LC_BUILD_VERSION = au.LC_BUILD_VERSION
LC_ENCRYPTION_INFO_64 = au.LC_ENCRYPTION_INFO_64
LC_DYLD_CHAINED_FIXUPS = au.LC_DYLD_CHAINED_FIXUPS
N_EXT = au.N_EXT
N_WEAK_REF = au.N_WEAK_REF

DYLIB_CMD_SIZE = 24


class MachOBuilder:
    """Assembles a synthetic thin Mach-O: header + load commands, then
    blobs (symbol/string tables, chained-fixups data, section contents).
    Offsets that load commands need are registered as patches and filled
    in once the blob layout is known."""

    def __init__(self, cputype=CPU_ARM64, filetype=2, cpusubtype=0):
        self.cputype = cputype
        self.cpusubtype = cpusubtype
        self.filetype = filetype
        self.cmds = []
        self.blobs = []   # [(key, bytes)] appended after the load commands
        self.patches = []  # [(cmd_index, field_off, fmt, key, delta)]

    def add_blob(self, key, payload):
        self.blobs.append((key, payload))

    def add_dylib(self, cmd, name):
        name_b = name.encode() + b"\x00"
        cmdsize = (DYLIB_CMD_SIZE + len(name_b) + 7) & ~7
        data = struct.pack("<IIIIII", cmd, cmdsize, DYLIB_CMD_SIZE, 1,
                           0x10000, 0x10000) + name_b
        data += b"\x00" * (cmdsize - len(data))
        self.cmds.append(data)
        return len(self.cmds) - 1

    def add_text_cstring(self, text):
        """LC_SEGMENT_64 __TEXT/__cstring section whose content is placed
        in a blob (so the section offset is patched at build time)."""
        payload = text.encode() + b"\x00"
        cmdsize = 72 + 80
        seg = struct.pack(
            "<II16sQQQQIIII", au.LC_SEGMENT_64, cmdsize, b"__TEXT",
            0, 0, 0, 0, 7, 5, 1, 0)
        sect = struct.pack(
            "<16s16sQQII", b"__cstring", b"__TEXT", 0, len(payload), 0, 2)
        sect += b"\x00" * (80 - len(sect))
        idx = len(self.cmds)
        self.cmds.append(seg + sect)
        self.add_blob("text", payload)
        # section offset field: cmd(8) + seg fields(64) + 16s+16s+Q+Q = 120
        self.patches.append((idx, 120, "<I", "text", 0))
        return idx

    def add_symtab(self, symbols):
        """LC_SYMTAB; symbols = [(name, weak, ordinal)] undefined externals."""
        strtab = b"\x00"
        entries = []
        for name, weak, ordinal in symbols:
            n_strx = len(strtab)
            strtab += name.encode() + b"\x00"
            n_desc = (ordinal << 8) | (N_WEAK_REF if weak else 0)
            entries.append(struct.pack("<IBBHQ", n_strx, N_EXT, 1, n_desc, 0))
        data = struct.pack("<IIIIII", LC_SYMTAB, 24, 0, len(entries), 0, 0)
        idx = len(self.cmds)
        self.cmds.append(data)
        self.add_blob("symtab", b"".join(entries))
        self.add_blob("strtab", strtab)
        self.patches.append((idx, 8, "<I", "symtab", 0))
        self.patches.append((idx, 16, "<I", "strtab", 0))
        return idx

    def add_chained_fixups(self, imports, fmt=1, symbols_format=0):
        """LC_DYLD_CHAINED_FIXUPS with an imports table (formats 1/2/3,
        same field layouts as FNMachO.c:fn_collect_chained_fixups)."""
        stride = au.CHAINED_IMPORTS_STRIDE[fmt]
        names = b"\x00"
        name_off = {}
        for name, _weak, _ordinal in imports:
            if name not in name_off:
                name_off[name] = len(names)
                names += name.encode() + b"\x00"
        table = b""
        for name, weak, ordinal in imports:
            off = name_off[name]
            if fmt in (1, 2):
                v = (ordinal & 0xFF) | ((1 if weak else 0) << 8) | (off << 9)
                table += struct.pack("<I", v)
                if fmt == 2:
                    table += struct.pack("<i", 0)
            else:
                v = (ordinal & 0xFFFF) | ((1 if weak else 0) << 16) | (off << 32)
                table += struct.pack("<Q", v) + struct.pack("<q", 0)
        header_body = struct.pack(
            "<7I", 0, 0, 28, 28 + len(table), len(imports), fmt, symbols_format)
        blob = header_body + table + names
        data = struct.pack("<IIII", LC_DYLD_CHAINED_FIXUPS, 16, 0, 0)
        idx = len(self.cmds)
        self.cmds.append(data)
        self.add_blob("fixups", blob)
        self.patches.append((idx, 8, "<I", "fixups", 0))
        self.patches.append((idx, 12, "<I", None, len(blob)))
        return idx

    def add_encryption_info(self, cryptid):
        data = struct.pack("<IIIII", LC_ENCRYPTION_INFO_64, 24, 0, 0, cryptid)
        self.cmds.append(data + b"\x00" * 4)
        return len(self.cmds) - 1

    def add_build_version(self, platform=1, minos=0x000C0000, sdk=0x000C0000):
        data = struct.pack("<IIIIII", LC_BUILD_VERSION, 24, platform, minos,
                           sdk, 0)
        self.cmds.append(data)
        return len(self.cmds) - 1

    def add_main(self):
        self.cmds.append(struct.pack("<IIQQ", LC_MAIN, 24, 0, 0))
        return len(self.cmds) - 1

    def build(self):
        ncmds = len(self.cmds)
        sizeofcmds = sum(len(c) for c in self.cmds)
        offsets = {}
        cur = 32 + sizeofcmds
        for key, blob in self.blobs:
            cur = (cur + 7) & ~7
            offsets[key] = cur
            cur += len(blob)
        cmds = list(self.cmds)
        for idx, field_off, fmt, key, delta in self.patches:
            c = bytearray(cmds[idx])
            value = offsets[key] + delta if key is not None else delta
            struct.pack_into(fmt, c, field_off, value)
            cmds[idx] = bytes(c)
        out = bytearray(struct.pack(
            "<IiiIIIII", MH_MAGIC_64, self.cputype, self.cpusubtype,
            self.filetype, ncmds, sizeofcmds, 0, 0))
        for c in cmds:
            out += c
        for key, blob in self.blobs:
            out += b"\x00" * (offsets[key] - len(out))
            out += blob
        return bytes(out)


def fat_file(thin_slices):
    """Pack thin slice bytes into a big-endian 32-bit fat (universal) file."""
    align_pow = 4
    step = 1 << align_pow
    header = struct.pack(">II", au.FAT_MAGIC, len(thin_slices))
    entries, payload = b"", b""
    payload_start = 8 + 20 * len(thin_slices)
    cur = (payload_start + step - 1) & ~(step - 1)
    payload += b"\x00" * (cur - payload_start)
    for cputype, data in thin_slices:
        entries += struct.pack(">iiIII", cputype, 0, cur, len(data), align_pow)
        payload += data
        cur += len(data)
        aligned = (cur + step - 1) & ~(step - 1)
        payload += b"\x00" * (aligned - cur)
        cur = aligned
    return header + entries + payload


def make_app(tmp_path, binary, name="Test.app", exe="Test",
             info_extra=None, binary_name=None):
    """A minimal .app: Contents/Info.plist + Contents/MacOS/<exe>."""
    app = tmp_path / name
    (app / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    info = {
        "CFBundleExecutable": exe,
        "CFBundleIdentifier": "com.fenestra.test",
        "CFBundleName": "Test",
        "CFBundlePackageType": "APPL",
    }
    info.update(info_extra or {})
    import plistlib
    with open(app / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump(info, f)
    with open(app / "Contents" / "MacOS" / (binary_name or exe), "wb") as f:
        f.write(binary)
    return app


def audit(app_path):
    dossier, out = au.audit_app(str(app_path))
    assert os.path.isfile(out)
    return dossier


def gate(dossier, key):
    return dossier["gates"][key]


def blockers(dossier, area=None):
    return [b for b in dossier["blockers"]
            if b["severity"] == "blocker" and (area is None or b["area"] == area)]


# ---------------------------------------------------------------------------
# (a) simple arm64 binary with symtab imports: IL2CPP + Metal -> all gates pass
# ---------------------------------------------------------------------------

def test_arm64_il2cpp_metal_all_gates_pass(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_build_version()
    b.add_dylib(LC_LOAD_DYLIB, "@executable_path/GameAssembly.dylib")
    b.add_dylib(LC_LOAD_DYLIB,
                "/System/Library/Frameworks/Metal.framework/Metal")
    b.add_symtab([("_il2cpp_init", False, 2),
                  ("_OBJC_CLASS_$_MTLDevice", False, 3)])
    b.add_text_cstring("il2cpp runtime is aot-compiled")
    app = make_app(tmp_path, b.build())
    d = audit(app)

    assert gate(d, "g0_1_arm64")["status"] == "pass"
    assert gate(d, "g0_2_jit")["status"] == "pass"
    assert "IL2CPP" in gate(d, "g0_2_jit")["reason"]
    assert gate(d, "g0_3_graphics")["status"] == "pass"
    assert "Metal" in gate(d, "g0_3_graphics")["reason"]
    assert gate(d, "g0_4_helpers")["status"] == "pass"
    assert gate(d, "g0_5_memory")["status"] == "unknown"
    assert d["overallVerdict"] == "runnable-likely"
    assert not blockers(d)


# ---------------------------------------------------------------------------
# (b) Mono JIT -> G0.2 fails with a blocker
# ---------------------------------------------------------------------------

def test_mono_jit_blocker(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_dylib(LC_LOAD_DYLIB, "@executable_path/libmonobdwgc-2.0.dylib")
    b.add_symtab([("mono_jit_init", False, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)

    assert gate(d, "g0_2_jit")["status"] == "fail"
    mono = blockers(d, "unity")
    assert mono, "expected a unity blocker"
    assert "Mono" in mono[0]["detail"] or "JIT" in mono[0]["detail"]
    assert d["overallVerdict"] == "blocked"
    # G0.1 still passes: the binary is arm64 and unencrypted
    assert gate(d, "g0_1_arm64")["status"] == "pass"


def test_weak_mono_dylib_still_blocker(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_dylib(LC_LOAD_WEAK_DYLIB,
                "@executable_path/libmonobdwgc-2.0.dylib")
    b.add_symtab([("mono_jit_exec", True, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)
    assert gate(d, "g0_2_jit")["status"] == "fail"
    assert d["overallVerdict"] == "blocked"


# ---------------------------------------------------------------------------
# (c) x86_64-only -> G0.1 fails (intelOnly)
# ---------------------------------------------------------------------------

def test_x86_64_only_fails_g0_1(tmp_path):
    b = MachOBuilder(cputype=CPU_X86_64)
    b.add_main()
    b.add_build_version()
    b.add_symtab([("_objc_msgSend", False, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)

    g = gate(d, "g0_1_arm64")
    assert g["status"] == "fail"
    assert "intelOnly" in g["reason"] or "no arm64" in g["reason"]
    assert blockers(d, "architecture")
    assert d["overallVerdict"] == "blocked"
    assert d["heuristics"]["architecture"]["intelOnly"] is True


# ---------------------------------------------------------------------------
# (d) cryptid=1 -> G0.1 fails (FairPlay)
# ---------------------------------------------------------------------------

def test_encrypted_fails_g0_1(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_build_version()
    b.add_encryption_info(1)
    b.add_symtab([("_objc_msgSend", False, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)

    g = gate(d, "g0_1_arm64")
    assert g["status"] == "fail"
    assert "cryptid" in g["reason"] or "encrypt" in g["reason"].lower()
    assert blockers(d, "architecture")


def test_cryptid_zero_passes(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_encryption_info(0)
    app = make_app(tmp_path, b.build())
    d = audit(app)
    assert gate(d, "g0_1_arm64")["status"] == "pass"


# ---------------------------------------------------------------------------
# (e) fat arm64+x86_64 file parses; both slices are seen
# ---------------------------------------------------------------------------

def test_fat_universal_parses(tmp_path):
    arm = MachOBuilder()
    arm.add_main()
    arm.add_symtab([("_OBJC_CLASS_$_MTLDevice", False, 2)])
    intel = MachOBuilder(cputype=CPU_X86_64)
    intel.add_main()
    intel.add_symtab([("_OBJC_CLASS_$_MTLDevice", False, 2)])
    app = make_app(tmp_path, fat_file([(CPU_ARM64, arm.build()),
                                       (CPU_X86_64, intel.build())]))
    d = audit(app)

    main_file = next(f for f in d["machOFiles"] if f["kind"] == "fat")
    assert len(main_file["slices"]) == 2
    ctypes = {s["cputypeName"] for s in main_file["slices"]}
    assert ctypes == {"arm64", "x86_64"}
    assert gate(d, "g0_1_arm64")["status"] == "pass"
    assert d["heuristics"]["architecture"]["hasArm64Anywhere"] is True
    assert d["heuristics"]["architecture"]["hasIntelAnywhere"] is True


# ---------------------------------------------------------------------------
# (f) corrupt bytes never crash the auditor
# ---------------------------------------------------------------------------

def test_garbage_bytes_do_not_crash(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_symtab([("_il2cpp_init", False, 2)])
    app = make_app(tmp_path, b.build())
    # garbage file next to the executable
    (app / "Contents" / "MacOS" / "garbage.bin").write_bytes(
        bytes(range(256)) * 4)
    # a Mach-O that claims a huge load-command table but is tiny
    (app / "Contents" / "MacOS" / "truncated").write_bytes(
        struct.pack("<IiiIIIII", MH_MAGIC_64, CPU_ARM64, 0, 2, 999999,
                    1 << 30, 0, 0))
    d = audit(app)  # must not raise

    names = {f["path"].split("/")[-1] for f in d["machOFiles"]}
    assert "garbage.bin" not in names  # filtered by magic before parsing
    kinds = {f["path"].split("/")[-1]: f for f in d["machOFiles"]}
    assert kinds["truncated"]["kind"] == "mach-o"
    assert any("implausible load command table" in n
               for s in kinds["truncated"]["slices"] for n in s["notes"])
    # the real executable still analysed fine
    assert gate(d, "g0_1_arm64")["status"] == "pass"
    assert gate(d, "g0_2_jit")["status"] == "pass"


def test_empty_and_truncated_files(tmp_path):
    app = tmp_path / "Test.app"
    (app / "Contents" / "MacOS").mkdir(parents=True)
    (app / "Contents" / "MacOS" / "empty").write_bytes(b"")
    (app / "Contents" / "MacOS" / "tiny").write_bytes(b"\xcf\xfa\xed\xfe")
    b = MachOBuilder()
    b.add_main()
    make_app(tmp_path, b.build())
    d = audit(app)
    assert d["overallVerdict"] in ("blocked", "risky", "runnable-likely")


# ---------------------------------------------------------------------------
# (g) chained fixups as the import source; zlib names -> "imports unavailable"
# ---------------------------------------------------------------------------

def test_chained_fixups_imports(tmp_path):
    for fmt in (1, 2, 3):
        b = MachOBuilder()
        b.add_main()
        b.add_chained_fixups([("_il2cpp_init", False, 2),
                              ("_OBJC_CLASS_$_MTLDevice", False, 3)], fmt=fmt)
        app = make_app(tmp_path, b.build())
        d = audit(app)
        sl = d["machOFiles"][0]["slices"][0]
        assert sl["importsSource"] == "chained-fixups", f"fmt {fmt}"
        names = {i["name"] for i in sl["imports"]}
        assert "_il2cpp_init" in names and "_OBJC_CLASS_$_MTLDevice" in names
        assert gate(d, "g0_2_jit")["status"] == "pass"
        assert gate(d, "g0_3_graphics")["status"] == "pass"


def test_chained_fixups_zlib_names(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_chained_fixups([("_il2cpp_init", False, 2)], symbols_format=1)
    app = make_app(tmp_path, b.build())
    d = audit(app)
    sl = d["machOFiles"][0]["slices"][0]
    assert sl["importsUnavailable"] is True
    assert sl["imports"] == []
    assert any("imports unavailable" in n for n in sl["notes"])


def test_chained_fixups_truncated(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_chained_fixups([("_il2cpp_init", False, 2)], fmt=1)
    data = bytearray(b.build())
    # zero out the fixups blob (keep the load command) - parser must cope
    fixups_blob_start = 32 + sum(len(c) for c in _commands_only(b))
    data[fixups_blob_start:] = b"\x00" * (len(data) - fixups_blob_start)
    app = make_app(tmp_path, bytes(data))
    d = audit(app)  # must not raise
    assert d["machOFiles"][0]["notes"] or d["machOFiles"][0]["slices"]


def _commands_only(b):
    return b.cmds


# ---------------------------------------------------------------------------
# helpers: XPC on the critical path -> G0.4 fails; otherwise listed
# ---------------------------------------------------------------------------

def test_helper_on_critical_path(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_symtab([("_objc_msgSend", False, 2)])
    b.add_text_cstring("launch Helper.xpc on demand")
    helper = MachOBuilder()
    helper.add_main()
    app = make_app(tmp_path, b.build())
    xpc = app / "Contents" / "XPCServices" / "Helper.xpc"
    (xpc / "Contents" / "MacOS").mkdir(parents=True)
    (xpc / "Contents" / "MacOS" / "Helper").write_bytes(helper.build())
    d = audit(app)

    assert d["heuristics"]["helpers"]["xpcServices"] == \
        ["Contents/XPCServices/Helper.xpc"]
    assert "Helper.xpc" in d["heuristics"]["helpers"]["criticalPathHelpers"]
    assert gate(d, "g0_4_helpers")["status"] == "fail"
    assert blockers(d, "helpers")


def test_helper_not_on_critical_path_is_warning(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_symtab([("_objc_msgSend", False, 2)])
    helper = MachOBuilder()
    helper.add_main()
    app = make_app(tmp_path, b.build())
    xpc = app / "Contents" / "XPCServices" / "Side.xpc"
    (xpc / "Contents" / "MacOS").mkdir(parents=True)
    (xpc / "Contents" / "MacOS" / "Side").write_bytes(helper.build())
    d = audit(app)
    assert gate(d, "g0_4_helpers")["status"] == "unknown"
    assert not blockers(d, "helpers")
    assert any(w["area"] == "helpers" and w["severity"] == "warning"
               for w in d["blockers"])


def test_lsui_element_note(tmp_path):
    b = MachOBuilder()
    b.add_main()
    app = make_app(tmp_path, b.build(), info_extra={"LSUIElement": True})
    d = audit(app)
    assert d["heuristics"]["helpers"]["lsuiElement"] is True
    assert any("LSUIElement" in n for n in d["heuristics"]["helpers"]["notes"])


# ---------------------------------------------------------------------------
# windowing/audio/input notes; zip input; default output location
# ---------------------------------------------------------------------------

def test_windowing_audio_input_notes(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_dylib(LC_LOAD_DYLIB,
                "/System/Library/Frameworks/AppKit.framework/AppKit")
    b.add_dylib(LC_LOAD_DYLIB,
                "/System/Library/Frameworks/GameController.framework/GameController")
    b.add_symtab([("NSApplicationMain", False, 2),
                  ("GCControllerDidConnectNotification", False, 3)])
    app = make_app(tmp_path, b.build())
    d = audit(app)
    w = d["heuristics"]["windowing"]
    assert w["assessment"] == "appkit"
    assert "NSApplication" in w["appkit"]
    assert any(x["area"] == "windowing" and x["severity"] == "warning"
               for x in d["blockers"])
    assert "GameController" in d["heuristics"]["input"]["found"]


def test_zip_input_and_default_output(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_build_version()
    b.add_dylib(LC_LOAD_DYLIB, "@executable_path/GameAssembly.dylib")
    b.add_dylib(LC_LOAD_DYLIB,
                "/System/Library/Frameworks/Metal.framework/Metal")
    b.add_symtab([("_il2cpp_init", False, 2),
                  ("_OBJC_CLASS_$_MTLDevice", False, 3)])
    staging = tmp_path / "staging" / "Payload" / "Test.app"
    (staging / "Contents" / "MacOS").mkdir(parents=True)
    import plistlib
    with open(staging / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleExecutable": "Test",
                       "CFBundleIdentifier": "com.fenestra.test"}, f)
    (staging / "Contents" / "MacOS" / "Test").write_bytes(b.build())
    zpath = tmp_path / "app.zip"
    with zipfile.ZipFile(zpath, "w") as zf:
        for p in sorted(staging.rglob("*")):
            zf.write(p, p.relative_to(staging.parents[1]))

    dossier, out = au.audit_app(str(zpath))
    assert os.path.isfile(out)
    assert out == str(tmp_path / "FNAppDossier.json")
    assert dossier["app"]["source"] == "zip"
    assert dossier["overallVerdict"] == "runnable-likely"


def test_default_output_next_to_app_dir(tmp_path):
    b = MachOBuilder()
    b.add_main()
    app = make_app(tmp_path, b.build())
    audit(app)
    assert (tmp_path / "FNAppDossier.json").is_file()


def test_missing_input_is_error():
    with pytest.raises(au.AuditError):
        au.audit_app("Z:/definitely/not/here.app")


def test_blockers_sorted_blockers_first(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_dylib(LC_LOAD_DYLIB, "@executable_path/libmonobdwgc-2.0.dylib")
    b.add_symtab([("mono_jit_init", False, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)
    order = {"blocker": 0, "warning": 1, "note": 2}
    severities = [order[x["severity"]] for x in d["blockers"]]
    assert severities == sorted(severities)
    assert d["blockers"][0]["severity"] == "blocker"


def test_memory_summary_fields(tmp_path):
    b = MachOBuilder()
    b.add_main()
    b.add_dylib(LC_LOAD_DYLIB, "@executable_path/GameAssembly.dylib")
    b.add_symtab([("_il2cpp_init", False, 2)])
    app = make_app(tmp_path, b.build())
    d = audit(app)
    mem = d["heuristics"]["memory"]
    assert mem["memoryEstimate"] == "unknown"
    assert mem["mainExecutableBytes"] > 0
    assert isinstance(mem["largestDylibs"], list)
