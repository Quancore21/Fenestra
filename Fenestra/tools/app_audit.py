#!/usr/bin/env python3
"""Static auditor for macOS .app bundles: the Fenestra Phase 0 "app dossier".

Phase 0 of the plan (sections 5 and 13) starts with blind-spot removal:
before writing a single new shim we need to know what we are actually about
to run.  This tool answers that statically, from the bundle alone, on any
OS, with pure stdlib Python (no Apple SDK, no external dependencies):

  * finds every Mach-O image in the bundle (by magic, not by extension);
  * parses fat/thin slices, load commands, dylib dependencies, rpaths,
    platform/minos, encryption (cryptid), entry point, LC_SYMTAB imports
    and - when there is no symtab - dyld chained-fixups imports (formats
    1/2/3, matching FNMachO.c:fn_collect_chained_fixups);
  * runs coarse heuristics over the union of imports, dependency names,
    __TEXT strings and bundle file names: architecture, Unity scripting
    backend (IL2CPP vs Mono/JIT), graphics API (Metal vs desktop OpenGL),
    windowing (AppKit vs UIKit), audio, input, helper processes;
  * evaluates the Phase 0 gates G0.1-G0.5 and writes a ranked blocker
    list (blockers first, then warnings, then notes).

Output: FNAppDossier.json - the "app dossier" - plus a short human summary
on stdout.  The static answer is a hypothesis, not a device measurement:
memory is always "unknown" and every heuristic is intentionally coarse
(see KNOWN_LIMITATIONS at the bottom of this file).

usage: app_audit.py <path.app | bundle.zip> [--output FNAppDossier.json] [--json]
  The input is either a .app directory or a .zip containing one (extracted
  into a temporary directory; the input itself is never modified).
  --output overrides the default dossier location (<app>/../FNAppDossier.json,
  or next to the zip); --json additionally prints the dossier to stdout.

Exit code: 0 when a dossier was produced (even for a "blocked" verdict),
1 on input errors.  A corrupt bundle never crashes the auditor - broken
files are reported in the dossier "notes" instead.
"""
import argparse
import json
import mmap
import os
import plistlib
import re
import shutil
import struct
import sys
import tempfile
import zipfile
from datetime import datetime, timezone

# ---------------------------------------------------------------------------
# Mach-O constants (mirrors LiveContainerSwiftUI/Fenestra/FNCompat.h)
# ---------------------------------------------------------------------------

MH_MAGIC = 0xFEEDFACE
MH_CIGAM = 0xCEFAEDFE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
FAT_CIGAM_64 = 0xBFBAFECA

FILETYPE_NAMES = {
    1: "object", 2: "execute", 3: "fvmlib", 4: "core", 5: "preload",
    6: "dylib", 7: "dylinker", 8: "bundle", 9: "dsym", 10: "kext_bundle",
    12: "fileset", 13: "gpu_execute", 14: "gpu_dylib",
}

CPU_ABI64 = 0x01000000
CPU_TYPE_X86 = 7
CPU_TYPE_ARM = 12
CPU_NAMES = {
    7: "x86", CPU_ABI64 | 7: "x86_64", 12: "arm",
    CPU_ABI64 | 12: "arm64", 0x0200000C: "arm64_32",
    18: "powerpc", CPU_ABI64 | 18: "powerpc64",
}

LC_REQ_DYLD = 0x80000000
LC_SEGMENT = 0x1
LC_SYMTAB = 0x2
LC_UNIXTHREAD = 0x5
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x18 | LC_REQ_DYLD
LC_RPATH = 0x1C | LC_REQ_DYLD
LC_REEXPORT_DYLIB = 0x1F | LC_REQ_DYLD
LC_LAZY_LOAD_DYLIB = 0x20
LC_ENCRYPTION_INFO = 0x21
LC_LOAD_UPWARD_DYLIB = 0x23 | LC_REQ_DYLD
LC_VERSION_MIN_MACOSX = 0x24
LC_VERSION_MIN_IPHONEOS = 0x25
LC_MAIN = 0x28 | LC_REQ_DYLD
LC_ENCRYPTION_INFO_64 = 0x2C
LC_BUILD_VERSION = 0x32
LC_DYLD_CHAINED_FIXUPS = 0x34 | LC_REQ_DYLD
LC_UUID = 0x1B
LC_SEGMENT_64 = 0x19

DYLIB_COMMANDS = {
    LC_LOAD_DYLIB: "load",
    LC_LOAD_WEAK_DYLIB: "load-weak",
    LC_REEXPORT_DYLIB: "reexport",
    LC_LAZY_LOAD_DYLIB: "lazy-load",
    LC_LOAD_UPWARD_DYLIB: "upward",
}

VERSION_MIN_COMMANDS = {
    LC_VERSION_MIN_MACOSX: "macos",
    LC_VERSION_MIN_IPHONEOS: "ios",
}

PLATFORM_NAMES = {
    1: "macos", 2: "ios", 3: "tvos", 4: "watchos", 5: "bridgeos",
    6: "maccatalyst", 7: "ios-simulator", 8: "tvos-simulator",
    9: "watchos-simulator", 10: "driverkit", 11: "visionos",
}

# Symbol table (nlist) flag bits.
N_EXT = 0x01
N_TYPE = 0x0E
N_STAB = 0xE0
N_UNDF = 0x00
N_WEAK_REF = 0x0040

# dyld_chained_fixups_header.imports_format -> import entry stride.
# Formats 1/2/3 match FNMachO.c:fn_collect_chained_fixups exactly.
CHAINED_IMPORTS_STRIDE = {1: 4, 2: 8, 3: 16}

CHAINED_FIXUPS_HEADER_SIZE = 28  # 7 * uint32, see FNMachO.c

MAX_SYMBOL_LEN = 4096        # never trust an unbounded C string
SECTION_SCAN_CAP = 8 << 20   # cap per scanned __TEXT section (bytes)
RAW_SCAN_CAP = 1 << 20       # cap of raw leading-bytes scan per slice
IMPORTS_STORE_CAP = 200      # per-file imports kept in the JSON (heuristics
                             # always see the full list)
MAX_STORED_NOTES_PER_SLICE = 32


class AuditError(Exception):
    """Raised for unusable inputs (missing path, no .app in a zip, ...)."""


# ---------------------------------------------------------------------------
# Low-level parsing helpers
# ---------------------------------------------------------------------------

def _read_cstr(data, off, max_len):
    """Read a NUL-terminated C string at data[off]; None when unterminated.

    `data` may be bytes or an mmap - both support find() with start/end.
    """
    if off < 0 or max_len <= 0:
        return None
    end = data.find(b"\x00", off, off + max_len)
    if end < 0:
        return None
    try:
        return data[off:end].decode("utf-8", "replace")
    except Exception:
        return None


def _unpack(fmt, data, off):
    """struct.unpack_from with an IndexError-free failure mode."""
    return struct.unpack_from(fmt, data, off)


def _version_str(v):
    """Decode a packed X.Y.Z Mach-O version (minos/sdk) into "X.Y.Z"."""
    if v is None:
        return None
    return "%d.%d.%d" % ((v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)


def _add_note(sl, text):
    """Append a note to a slice record, capping the list so a pathological
    file cannot produce an unbounded dossier."""
    if len(sl["notes"]) < MAX_STORED_NOTES_PER_SLICE:
        sl["notes"].append(text)
    elif len(sl["notes"]) == MAX_STORED_NOTES_PER_SLICE:
        sl["notes"].append("... further notes suppressed")


# ---------------------------------------------------------------------------
# Mach-O parsing
# ---------------------------------------------------------------------------

def is_fat_magic(magic_le):
    """True when the little-endian-read magic identifies a fat (universal)
    binary; the on-disk fields are big-endian (or reversed CIGAM)."""
    return magic_le in (FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64)


def parse_fat_slices(data, file_size):
    """Parse a fat (universal) header; return a list of slice dicts.

    On-disk fat fields are big-endian; CIGAM variants (little-endian fields)
    are accepted too, like FNMachO.c does.  Returns [] for a valid fat file
    with no parseable archs; raises nothing - callers handle exceptions.
    """
    magic_le = struct.unpack_from("<I", data, 0)[0]
    # On disk a normal fat header is big-endian (bytes CA FE BA BE), which
    # reads as FAT_CIGAM through a little-endian peek; the CIGAM-reading
    # variants (FAT_MAGIC/FAT_MAGIC_64 seen through "<I") have
    # little-endian fields.  Same handling as FNMachO.c.
    if magic_le in (FAT_CIGAM, FAT_CIGAM_64):
        endian = ">"
        is64 = magic_le == FAT_CIGAM_64
    else:
        endian = "<"
        is64 = magic_le == FAT_MAGIC_64
    nfat_arch = _unpack(endian + "I", data, 4)[0]
    if nfat_arch > 128:
        raise ValueError("unreasonable nfat_arch %d" % nfat_arch)
    ent = (endian + "IIQQII") if is64 else (endian + "iiIII")
    ent_size = 32 if is64 else 20
    slices = []
    for i in range(nfat_arch):
        off = 8 + i * ent_size
        if off + ent_size > file_size:
            break
        fields = _unpack(ent, data, off)
        if is64:
            cputype, cpusubtype, offset, size, align, _res = fields
        else:
            cputype, cpusubtype, offset, size, align = fields
        if offset < 0 or size < 0 or offset + size > file_size:
            continue  # out-of-range slice: skip, do not fail
        slices.append({
            "cputype": cputype & 0xFFFFFFFF,
            "cpusubtype": cpusubtype & 0xFFFFFFFF,
            "offset": offset,
            "size": size,
            "align": align,
        })
    return slices


def new_slice_record():
    """Empty per-slice analysis record (plain dict, JSON-ready)."""
    return {
        "cputype": None, "cputypeName": None, "cpusubtype": None,
        "filetype": None, "filetypeName": None, "flags": None,
        "is64": None, "bigEndian": False,
        "uuid": None, "platform": None, "platformName": None,
        "minos": None, "minosVersion": None, "sdk": None,
        "cryptid": None, "entryPoint": None,
        "hasChainedFixups": False,
        "dylibs": [], "rpaths": [],
        "imports": [], "importsSource": None, "importsUnavailable": False,
        "notes": [],
    }


def _parse_load_command(sl, cmd, data, off, cmdsize, endian, is64, limit):
    """Dispatch a single load command into the slice record `sl`.

    Called from analyze_thin inside a try/except; any malformed field is
    recorded as a note (or silently skipped) rather than raising.
    """
    if cmd == LC_SEGMENT_64 or (cmd == LC_SEGMENT and not is64):
        if is64:
            (segname, _vmaddr, _vmsize, _fileoff, _filesize,
             _maxprot, _initprot, nsects, _sflags) = _unpack(
                endian + "16sQQQQIIII", data, off + 8)
            sect_hdr = 72
            sect_size = 80
        else:
            (segname, _vmaddr, _vmsize, _fileoff, _filesize,
             _maxprot, _initprot, nsects, _sflags) = _unpack(
                endian + "16sIIIIIIII", data, off + 8)
            sect_hdr = 56
            sect_size = 68
        seg = segname.split(b"\x00", 1)[0].decode("ascii", "replace")
        nsects = min(nsects, max(0, (cmdsize - sect_hdr) // sect_size))
        for i in range(nsects):
            soff = off + sect_hdr + i * sect_size
            try:
                if is64:
                    raw = _unpack(endian + "16s16sQQII", data, soff)
                    sectname, _seg, _addr, size, offset = \
                        raw[0], raw[1], raw[2], raw[3], raw[4]
                else:
                    raw = _unpack(endian + "16s16sIIII", data, soff)
                    sectname, _seg, _addr, size, offset = \
                        raw[0], raw[1], raw[2], raw[3], raw[4]
            except struct.error:
                break
            if seg != "__TEXT":
                continue
            sect = sectname.split(b"\x00", 1)[0].decode("ascii", "replace")
            if offset < 0 or size < 0 or offset + size > limit:
                continue
            sl.setdefault("_textSections", []).append(
                (seg, sect, offset, min(size, SECTION_SCAN_CAP)))
    elif cmd in DYLIB_COMMANDS:
        name_off = _unpack(endian + "I", data, off + 8)[0]
        name = None
        if 8 <= name_off < cmdsize:
            name = _read_cstr(data, off + name_off, cmdsize - name_off)
        sl["dylibs"].append({
            "name": name,
            "kind": DYLIB_COMMANDS[cmd],
            "weak": cmd == LC_LOAD_WEAK_DYLIB,
        })
    elif cmd == LC_RPATH:
        path_off = _unpack(endian + "I", data, off + 8)[0]
        if 8 <= path_off < cmdsize:
            path = _read_cstr(data, off + path_off, cmdsize - path_off)
            if path:
                sl["rpaths"].append(path)
    elif cmd == LC_BUILD_VERSION:
        platform, minos, sdk = _unpack(endian + "III", data, off + 8)
        sl["platform"], sl["minos"], sl["sdk"] = platform, minos, sdk
    elif cmd in VERSION_MIN_COMMANDS:
        version, sdk = _unpack(endian + "II", data, off + 8)
        sl["platform"] = {"macos": 1, "ios": 2}[VERSION_MIN_COMMANDS[cmd]]
        sl["minos"], sl["sdk"] = version, sdk
    elif cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64):
        _cryptoff, _cryptsize, cryptid = _unpack(endian + "III", data, off + 8)
        sl["cryptid"] = cryptid
    elif cmd == LC_MAIN:
        sl["entryPoint"] = "LC_MAIN"
    elif cmd == LC_UNIXTHREAD:
        sl["entryPoint"] = "LC_UNIXTHREAD"
    elif cmd == LC_UUID:
        u = bytes(_unpack(endian + "16s", data, off + 8)[0])
        sl["uuid"] = u.hex().upper()
    elif cmd == LC_SYMTAB:
        symoff, nsyms, stroff, strsize = _unpack(endian + "IIII", data, off + 8)
        sl["_symtab"] = (symoff, nsyms, stroff, strsize)
    elif cmd == LC_DYLD_CHAINED_FIXUPS:
        dataoff, datasize = _unpack(endian + "II", data, off + 8)
        sl["hasChainedFixups"] = True
        sl["_fixups"] = (dataoff, datasize)


def _parse_symtab(sl, data, base, limit, endian, is64, st):
    """Collect undefined external symbols from LC_SYMTAB.

    These are the primary answer to "what does this binary require".
    Library ordinal: per Apple's mach-o/nlist.h,
    GET_LIBRARY_ORDINAL(n_desc) = (n_desc >> 8) & 0xff - the HIGH byte,
    same for 32-bit and 64-bit nlist (verified against UnityPlayer.dylib).
    N_EXT is 0x01; N_PEXT (0x10) may accompany it.
    """
    symoff, nsyms, stroff, strsize = st
    entsize = 16 if is64 else 12
    fmt = endian + ("IBBHQ" if is64 else "IBBHI")
    if nsyms > (1 << 24):
        _add_note(sl, "symtab: implausible nsyms %d, clamped" % nsyms)
        nsyms = 1 << 24
    if symoff + nsyms * entsize > limit or stroff + strsize > limit:
        _add_note(sl, "symtab out of file range, skipped")
        return
    imports = sl["imports"]
    for i in range(nsyms):
        so = base + symoff + i * entsize
        try:
            if is64:
                n_strx, n_type, _n_sect, n_desc, n_value = _unpack(fmt, data, so)
            else:
                n_strx, n_type, _n_sect, n_desc, n_value = _unpack(fmt, data, so)
        except struct.error:
            _add_note(sl, "symtab: truncated at entry %d" % i)
            break
        if n_type & N_STAB or not (n_type & N_EXT):
            continue
        if (n_type & N_TYPE) != N_UNDF or n_value != 0:
            continue  # defined symbol, not an import
        if n_strx >= strsize:
            continue
        name = _read_cstr(data, base + stroff + n_strx,
                          min(strsize - n_strx, MAX_SYMBOL_LEN))
        if not name:
            continue
        ordinal = (n_desc >> 8) & 0xFF
        imports.append({
            "name": name,
            "ordinal": ordinal,
            "weak": bool(n_desc & N_WEAK_REF),
        })
    if imports:
        sl["importsSource"] = "symtab"


def _parse_chained_fixups(sl, data, base, limit, endian, cf):
    """Collect imports from LC_DYLD_CHAINED_FIXUPS when there is no symtab.

    Byte-for-byte compatible with FNMachO.c:fn_collect_chained_fixups:
    header is 7 x uint32; imports_format 1/2 use one uint32 per entry
    (ordinal = bits 0-7, weak = bit 8, name offset = bits 9+), format 3
    uses one uint64 (ordinal = bits 0-15, weak = bit 16, name = bits 32+).
    symbols_format != 0 means zlib-compressed names: mark "imports
    unavailable" instead of failing.
    """
    dataoff, datasize = cf
    if datasize < CHAINED_FIXUPS_HEADER_SIZE:
        _add_note(sl, "chained fixups: truncated header")
        return
    if dataoff + datasize > limit:
        _add_note(sl, "chained fixups: out of file range")
        return
    b = base + dataoff
    (_fixups_version, _starts_offset, imports_offset, symbols_offset,
     imports_count, imports_format, symbols_format) = _unpack(
        endian + "7I", data, b)
    if imports_count == 0:
        return
    if symbols_format != 0:
        sl["importsUnavailable"] = True
        _add_note(sl, "chained fixups: zlib-compressed symbol names, "
                      "imports unavailable")
        return
    stride = CHAINED_IMPORTS_STRIDE.get(imports_format)
    if stride is None:
        _add_note(sl, "chained fixups: unsupported imports format %d"
                  % imports_format)
        return
    if imports_offset + imports_count * stride > datasize \
            or symbols_offset > datasize:
        _add_note(sl, "chained fixups: imports table out of range")
        return
    sym_base = b + symbols_offset
    sym_limit = datasize - symbols_offset
    for i in range(imports_count):
        io = b + imports_offset + i * stride
        try:
            if imports_format in (1, 2):
                v = _unpack(endian + "I", data, io)[0]
                ordinal = v & 0xFF
                weak = bool((v >> 8) & 1)
                name_off = v >> 9
            else:
                v = _unpack(endian + "Q", data, io)[0]
                ordinal = v & 0xFFFF
                weak = bool((v >> 16) & 1)
                name_off = v >> 32
        except struct.error:
            _add_note(sl, "chained fixups: truncated at import %d" % i)
            break
        name = _read_cstr(data, sym_base + name_off,
                          min(sym_limit - name_off, MAX_SYMBOL_LEN))
        if not name:
            continue
        sl["imports"].append({
            "name": name, "ordinal": ordinal, "weak": weak,
        })
    if sl["imports"]:
        sl["importsSource"] = "chained-fixups"


def analyze_thin(data, base, limit):
    """Parse one thin Mach-O slice occupying data[base:base+limit].

    Never raises: every sub-parser failure becomes a note in the record.
    """
    sl = new_slice_record()
    try:
        magic = _unpack("<I", data, base)[0]
    except (struct.error, IndexError):
        sl["notes"].append("too small for a Mach-O header")
        return sl
    if magic == MH_MAGIC_64:
        endian, is64 = "<", True
    elif magic == MH_CIGAM_64:
        endian, is64 = ">", True
    elif magic == MH_MAGIC:
        endian, is64 = "<", False
    elif magic == MH_CIGAM:
        endian, is64 = ">", False
    else:
        sl["notes"].append("no Mach-O magic at slice start")
        return sl

    hdr_size = 32 if is64 else 28
    try:
        if is64:
            (cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags,
             _reserved) = _unpack(endian + "iiIIIII", data, base + 4)
        else:
            (cputype, cpusubtype, filetype, ncmds, sizeofcmds,
             flags) = _unpack(endian + "iiIIII", data, base + 4)
    except struct.error:
        sl["notes"].append("truncated Mach-O header")
        return sl

    sl["is64"] = is64
    sl["bigEndian"] = endian == ">"
    sl["cputype"] = cputype & 0xFFFFFFFF
    sl["cputypeName"] = CPU_NAMES.get(sl["cputype"], "cputype-%#x" % sl["cputype"])
    # CPU_SUBTYPE_PLATFORM_MASK (0xff000000) is a platform capability tag,
    # not a sub-architecture - mask it off for reporting.
    sl["cpusubtype"] = cpusubtype & 0x00FFFFFF
    sl["filetype"] = filetype & 0xFFFFFFFF
    sl["filetypeName"] = FILETYPE_NAMES.get(sl["filetype"],
                                            "type-%d" % sl["filetype"])
    sl["flags"] = flags & 0xFFFFFFFF

    if ncmds > 65536 or sizeofcmds > limit - hdr_size:
        sl["notes"].append("implausible load command table "
                           "(ncmds=%d, sizeofcmds=%d)" % (ncmds, sizeofcmds))
        return sl

    off = base + hdr_size
    end = off + sizeofcmds
    for _ in range(ncmds):
        if off + 8 > end:
            sl["notes"].append("load commands truncated")
            break
        try:
            cmd, cmdsize = _unpack(endian + "II", data, off)
        except struct.error:
            sl["notes"].append("load commands truncated")
            break
        if cmdsize < 8 or cmdsize & 3 or off + cmdsize > end:
            sl["notes"].append("bad load command size %d at 0x%x"
                               % (cmdsize, off - base))
            break
        try:
            _parse_load_command(sl, cmd, data, off, cmdsize, endian, is64,
                                limit)
        except Exception as exc:  # a single malformed command must not kill
            # the whole analysis
            _add_note(sl, "load command 0x%x: parse error (%s)" % (cmd, exc))
        off += cmdsize

    sl["platformName"] = PLATFORM_NAMES.get(sl["platform"],
                                            hex(sl["platform"])
                                            if sl["platform"] is not None else None)
    sl["minosVersion"] = _version_str(sl["minos"])
    sl["sdkVersion"] = _version_str(sl["sdk"])

    # Import sources: LC_SYMTAB wins when present; chained fixups are the
    # fallback (modern builds with chained fixups often strip the symtab).
    st = sl.pop("_symtab", None)
    if st:
        try:
            _parse_symtab(sl, data, base, limit, endian, is64, st)
        except Exception as exc:
            _add_note(sl, "symtab parse error (%s)" % exc)
    cf = sl.pop("_fixups", None)
    if cf:
        if not sl["imports"]:
            try:
                _parse_chained_fixups(sl, data, base, limit, endian, cf)
            except Exception as exc:
                _add_note(sl, "chained fixups parse error (%s)" % exc)
        elif not sl["importsSource"]:
            sl["importsSource"] = "symtab"
    return sl


def _strip_private(rec):
    """Drop private (non-serializable) keys from a slice/file record before
    it goes into the JSON dossier."""
    for sl in rec.get("slices", ()):
        sl.pop("_textSections", None)
        sl.pop("_symtab", None)
        sl.pop("_fixups", None)
        sl.pop("_strings", None)
    rec.pop("_textSections", None)
    rec.pop("_strings", None)
    return rec


def _open_data(path, size):
    """Return (data, closer) where data supports unpack_from/find.

    Small files are read into memory; larger ones are mmapped so a
    multi-hundred-MB GameAssembly.dylib is not copied.
    """
    f = open(path, "rb")
    if size < 4096:
        payload = f.read()
        f.close()
        return payload, None
    try:
        mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        return mm, (f, mm)
    except (ValueError, OSError):
        # empty file or mmap refused - fall back to a plain read
        payload = f.read()
        f.close()
        return payload, None


def analyze_macho_file(path, rel_path):
    """Analyze one on-disk Mach-O file (thin or fat) into a dossier record."""
    rec = {
        "path": rel_path,
        "fileSize": os.path.getsize(path),
        "kind": "mach-o",
        "slices": [],
        "notes": [],
    }
    try:
        size = rec["fileSize"]
        if size == 0:
            rec["notes"].append("empty file")
            rec["kind"] = "empty"
            return rec
        data, closer = _open_data(path, size)
        try:
            magic_le = _unpack("<I", data, 0)[0]
            if is_fat_magic(magic_le):
                rec["kind"] = "fat"
                slices = parse_fat_slices(data, size)
                for i, arch in enumerate(slices):
                    sl = analyze_thin(data, arch["offset"], arch["size"])
                    sl["fatIndex"] = i
                    sl["fatOffset"] = arch["offset"]
                    sl["_strings"] = extract_slice_strings(
                        sl, data, arch["offset"], arch["size"])
                    rec["slices"].append(sl)
                if not slices:
                    rec["notes"].append("fat header with no usable slices")
            elif magic_le in (MH_MAGIC, MH_CIGAM, MH_MAGIC_64, MH_CIGAM_64):
                rec["kind"] = "mach-o"
                sl = analyze_thin(data, 0, size)
                sl["_strings"] = extract_slice_strings(sl, data, 0, size)
                rec["slices"].append(sl)
            else:
                rec["kind"] = "not-mach-o"
                rec["notes"].append("no Mach-O magic (skipped by the walker)")
        finally:
            if closer:
                closer[1].close()
                closer[0].close()
    except Exception as exc:
        rec["notes"].append("analysis failed: %s" % exc)
    return rec


_PRINTABLE_RUN = re.compile(rb"[\x20-\x7e]{5,}")

# __TEXT sections that carry human/LLVM-readable strings.
_STRING_SECTIONS = {
    ("__TEXT", "__cstring"),
    ("__TEXT", "__ustring"),
    ("__TEXT", "__cfstring"),      # binary structs, but the run extractor
    ("__TEXT", "__objc_methname"), # still surfaces printable fragments
    ("__TEXT", "__objc_classname"),
}


def extract_slice_strings(sl, data, base, limit):
    """Pull printable ASCII runs from a slice's string-bearing __TEXT
    sections plus a capped raw scan of the slice head (where __TEXT
    usually starts).  This is deliberately approximate: it feeds coarse
    heuristics, not symbol resolution."""
    out = set()
    try:
        for seg, sect, off, size in sl.get("_textSections", ()):
            if (seg, sect) not in _STRING_SECTIONS:
                continue
            chunk = bytes(data[base + off:base + off + size])
            for m in _PRINTABLE_RUN.findall(chunk):
                out.add(m.decode("ascii", "ignore"))
    except Exception:
        pass
    try:
        head = bytes(data[base:base + min(limit, RAW_SCAN_CAP)])
        for m in _PRINTABLE_RUN.findall(head):
            out.add(m.decode("ascii", "ignore"))
    except Exception:
        pass
    return out


# ---------------------------------------------------------------------------
# Heuristic pattern tables (deliberately coarse - see KNOWN_LIMITATIONS)
# ---------------------------------------------------------------------------

# ("re", pattern) entries are regexes; plain entries are substring matches.
UNITY_IL2CPP = ["GameAssembly.dylib", "libil2cpp", "_il2cpp_", "il2cpp_init"]
UNITY_MONO = [
    "libmonobdwgc", "MonoBleedingEdge", "libmono", "mono_jit_init",
    "mono_jit_exec", "mono-domain",
]
GRAPHICS_METAL = ["MTLDevice", "CAMetalLayer", "MTKView", "_Metal",
                  "MetalKit", "MTLCreateSystemDefaultDevice"]
GRAPHICS_OPENGL = ["NSOpenGLView", "libGL", "OpenGL",
                   ("re", r"CGL[A-Z_]"), ("re", r"\bgl[a-zA-Z]+String\b")]
GRAPHICS_SDL = ["SDL_"]
WINDOWING_APPKIT = ["NSApplication", "NSWindow", "NSView", "NSEvent",
                    "NSResponder", "CVDisplayLink", "NSMenu"]
WINDOWING_UIKIT = ["UIApplication", "UIKit", "UIWindow", "UIViewController"]
AUDIO = ["AudioUnit", "AudioComponent", "AVAudioSession", "CoreAudio",
         "OpenAL", "AVAudioPlayer", "AudioToolbox", "AVAudioEngine"]
INPUT = ["GameController", "GCController", "IOHID", "CGEvent"]


def _match_patterns(pool, patterns):
    """Return the patterns that match at least one string in `pool`."""
    found = []
    for entry in patterns:
        if isinstance(entry, tuple) and entry[0] == "re":
            rx, label = re.compile(entry[1]), entry[1]
        else:
            rx, label = re.compile(re.escape(entry)), entry
        for s in pool:
            try:
                if rx.search(s):
                    found.append(label)
                    break
            except re.error:
                break
    return found


# ---------------------------------------------------------------------------
# Bundle walking, Info.plist, helpers
# ---------------------------------------------------------------------------

_INFO_KEYS = ("CFBundleExecutable", "CFBundleIdentifier", "CFBundleName",
              "CFBundleDisplayName", "CFBundleShortVersionString",
              "CFBundleVersion", "LSUIElement", "LSMinimumSystemVersion")


def _read_info_plist(app_dir):
    """Read the bundle's Info.plist (root for hybrid layout, Contents/ for
    a pristine macOS .app); returns a small dict plus notes."""
    info = {"path": None, "notes": []}
    for rel in ("Info.plist", os.path.join("Contents", "Info.plist")):
        p = os.path.join(app_dir, rel)
        if not os.path.isfile(p):
            continue
        try:
            with open(p, "rb") as f:
                pl = plistlib.load(f)
            info["path"] = rel
            for k in _INFO_KEYS:
                if k in pl:
                    info[k] = pl[k]
        except Exception as exc:
            info["notes"].append("%s: unreadable (%s)" % (rel, exc))
    return info


def _find_macho_files(app_dir):
    """Every Mach-O file in the bundle, by magic; symlinks are skipped so a
    Versions/A-style alias cannot double-count or escape the bundle."""
    files = []
    skipped_links = 0
    for dirpath, dirnames, filenames in os.walk(app_dir):
        dirnames.sort()
        filenames.sort()
        dirnames[:] = [d for d in dirnames
                       if not os.path.islink(os.path.join(dirpath, d))]
        for fn in filenames:
            p = os.path.join(dirpath, fn)
            if os.path.islink(p):
                skipped_links += 1
                continue
            try:
                if _is_macho_file(p):
                    files.append(p)
            except OSError:
                continue
    return files, skipped_links


_MACHO_MAGICS = (MH_MAGIC, MH_CIGAM, MH_MAGIC_64, MH_CIGAM_64,
                 FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64)


def _is_macho_file(path):
    """Magic check on the first 4 bytes - extension is never trusted."""
    with open(path, "rb") as f:
        head = f.read(4)
    if len(head) < 4:
        return False
    return struct.unpack("<I", head)[0] in _MACHO_MAGICS


def _bundle_file_names(app_dir):
    """Relative paths of every file in the bundle (for name-based
    heuristics such as a bundled GameAssembly.dylib)."""
    names = []
    for dirpath, dirnames, filenames in os.walk(app_dir):
        dirnames[:] = [d for d in dirnames
                       if not os.path.islink(os.path.join(dirpath, d))]
        for fn in filenames:
            names.append(os.path.relpath(os.path.join(dirpath, fn), app_dir)
                         .replace("\\", "/"))
    return names


def _find_helpers(app_dir, info):
    """Nested app/XPC/extension bundles, Helpers dirs, launchd plists and
    the LSUIElement flag - everything that hints at extra processes."""
    res = {
        "nestedApps": [], "xpcServices": [], "appExtensions": [],
        "helpersDirectory": False, "launchdPlists": [], "notes": [],
    }
    for dirpath, dirnames, filenames in os.walk(app_dir):
        dirnames.sort()
        rel = os.path.relpath(dirpath, app_dir).replace("\\", "/")
        for d in sorted(dirnames):
            r = (rel + "/" if rel != "." else "") + d
            low = d.lower()
            if low.endswith(".app") and r != ".":
                res["nestedApps"].append(r)
            elif low.endswith(".xpc"):
                res["xpcServices"].append(r)
            elif low.endswith(".appex"):
                res["appExtensions"].append(r)
            if r in ("Contents/Helpers", "Helpers"):
                res["helpersDirectory"] = True
        parent = os.path.basename(dirpath)
        for fn in sorted(filenames):
            if parent in ("LaunchAgents", "LaunchDaemons") \
                    and fn.lower().endswith(".plist"):
                res["launchdPlists"].append(
                    os.path.relpath(os.path.join(dirpath, fn), app_dir)
                    .replace("\\", "/"))
    if info.get("LSUIElement") is not None:
        res["notes"].append("LSUIElement=%s (agent-style app)" % info["LSUIElement"])
    return res


def _find_main_executable(app_dir, info, macho_files):
    """Locate the main executable: CFBundleExecutable from Info.plist, then
    Contents/MacOS, then any Mach-O at the bundle root."""
    exe_names = set()
    exe = info.get("CFBundleExecutable")
    if exe:
        exe_names.add(exe)
    candidates = []
    for f in macho_files:
        rel = os.path.relpath(f, app_dir).replace("\\", "/")
        base = os.path.basename(rel)
        if rel.startswith("Contents/MacOS/") and base in exe_names:
            candidates.append((0, f, rel))
        elif rel.startswith("Contents/MacOS/"):
            candidates.append((1, f, rel))
        elif "/" not in rel and base in exe_names:
            candidates.append((0, f, rel))
        elif "/" not in rel:
            candidates.append((2, f, rel))
    if not candidates:
        return None, None
    candidates.sort(key=lambda t: (t[0], t[2]))
    _, path, rel = candidates[0]
    return path, rel


def _slice_arm64(sl):
    return sl.get("cputype") == (CPU_ABI64 | CPU_TYPE_ARM)


def _slice_intel(sl):
    return sl.get("cputype") in (CPU_TYPE_X86, CPU_ABI64 | CPU_TYPE_X86)


# ---------------------------------------------------------------------------
# Heuristics, gates, blockers
# ---------------------------------------------------------------------------

def _heuristics(files, main_rec, main_rel, helpers, info, file_names):
    """Run every Phase 0 heuristic and return the "heuristics" subtree."""
    # Union pool: imports, dependency names, __TEXT strings, bundle names.
    pool = set()
    for name in file_names:
        pool.add(name)
        pool.add(os.path.basename(name))
    main_pool = set()
    for rec in files:
        for sl in rec["slices"]:
            pool.update(sl.get("_strings", ()))
            for d in sl["dylibs"]:
                if d["name"]:
                    pool.add(d["name"])
            for imp in sl["imports"]:
                pool.add(imp["name"])
            if main_rec is not None and rec["path"] == main_rec["path"]:
                main_pool.update(sl.get("_strings", ()))
                main_pool.update(d["name"] for d in sl["dylibs"] if d["name"])
                main_pool.update(imp["name"] for imp in sl["imports"])
    if main_rec is None:
        main_pool = pool  # nothing better to test helper criticality against

    arch_slices = [sl for rec in files for sl in rec["slices"]]
    has_arm64 = any(_slice_arm64(sl) for sl in arch_slices)
    has_intel = any(_slice_intel(sl) for sl in arch_slices)
    main_slices = main_rec["slices"] if main_rec else []
    main_arm64 = any(_slice_arm64(sl) for sl in main_slices)
    main_intel = any(_slice_intel(sl) for sl in main_slices)
    cryptids = sorted({sl["cryptid"] for sl in main_slices
                       if sl["cryptid"] is not None})
    encrypted = any(c not in (0, None) for c in cryptids)

    il2cpp = _match_patterns(pool, UNITY_IL2CPP)
    mono = _match_patterns(pool, UNITY_MONO)
    metal = _match_patterns(pool, GRAPHICS_METAL)
    opengl = _match_patterns(pool, GRAPHICS_OPENGL)
    sdl = _match_patterns(pool, GRAPHICS_SDL)
    appkit = _match_patterns(pool, WINDOWING_APPKIT)
    uikit = _match_patterns(pool, WINDOWING_UIKIT)
    audio = _match_patterns(pool, AUDIO)
    inp = _match_patterns(pool, INPUT)

    # Helper criticality: a helper whose name the main executable itself
    # references (string, dependency or import) is on the critical path.
    helper_names = [os.path.basename(p) for p in
                    helpers["nestedApps"] + helpers["xpcServices"]]
    critical = [name for name in helper_names
                if any(name in s for s in main_pool)]
    for d in (main_rec["slices"][0]["dylibs"] if main_rec and main_rec["slices"]
              else []):
        dn = d["name"] or ""
        for hpath in helpers["nestedApps"] + helpers["xpcServices"]:
            if hpath in dn or os.path.basename(hpath) in dn:
                critical.append(os.path.basename(hpath))

    architecture = {
        "mainExecutable": main_rel,
        "mainHasArm64": main_arm64,
        "mainHasIntel": main_intel,
        "hasArm64Anywhere": has_arm64,
        "hasIntelAnywhere": has_intel,
        "intelOnly": (not main_arm64) and main_intel,
        "mainCryptids": cryptids,
        "encrypted": encrypted,
        "sliceSummary": _slice_summary(files),
    }
    unity = {
        "backend": ("mono" if mono else "il2cpp" if il2cpp
                    else "none-detected"),
        "il2cppIndicators": il2cpp,
        "monoJitIndicators": mono,
    }
    graphics = {
        "metal": metal, "desktopOpenGL": opengl, "sdl2": sdl,
        "assessment": ("metal" if metal else
                       "desktop-opengl" if opengl else "none-detected"),
    }
    windowing = {
        "appkit": appkit,
        "uikit": uikit,
        "assessment": ("uikit" if uikit else
                       "appkit" if appkit else "none-detected"),
    }
    audio_heur = {"found": audio}
    input_heur = {"found": inp}
    helpers_heur = {
        "nestedApps": helpers["nestedApps"],
        "xpcServices": helpers["xpcServices"],
        "appExtensions": helpers["appExtensions"],
        "helpersDirectory": helpers["helpersDirectory"],
        "launchdPlists": helpers["launchdPlists"],
        "lsuiElement": info.get("LSUIElement"),
        "criticalPathHelpers": sorted(set(critical)),
        "notes": helpers["notes"],
    }

    memory = _memory_summary(files, main_rec)

    return {
        "architecture": architecture,
        "unity": unity,
        "graphics": graphics,
        "windowing": windowing,
        "audio": audio_heur,
        "input": input_heur,
        "helpers": helpers_heur,
        "memory": memory,
    }


def _slice_summary(files):
    """One line per Mach-O file: which CPU slices it carries."""
    out = []
    for rec in files:
        ct = ", ".join(sl["cputypeName"] or "?" for sl in rec["slices"])
        out.append({"path": rec["path"], "kind": rec["kind"],
                    "slices": ct or ("none (%s)" % rec["kind"])})
    return out


def _memory_summary(files, main_rec):
    """Static memory view: sizes only.  Peak RSS/jetsam behaviour cannot be
    estimated from bytes - hence memoryEstimate: "unknown" (G0.5)."""
    dylibs = sorted(
        ((rec["fileSize"], rec["path"]) for rec in files
         if any(sl["filetype"] == 6 for sl in rec["slices"])
         or rec["path"].endswith(".dylib")),
        key=lambda t: -t[0])
    return {
        "memoryEstimate": "unknown",
        "reason": "peak memory cannot be estimated statically; "
                  "measure on device (jetsam)",
        "mainExecutableBytes": main_rec["fileSize"] if main_rec else None,
        "largestDylibs": [{"path": p, "fileSize": s} for s, p in dylibs[:10]],
    }


def _evaluate_gates(h):
    """Phase 0 gates G0.1-G0.5 plus the ranked blocker/warning/note list."""
    gates = {}
    findings = []  # [{severity, area, detail}]

    def add(severity, area, detail):
        findings.append({"severity": severity, "area": area, "detail": detail})

    arch = h["architecture"]
    if arch["mainExecutable"] is None:
        gates["g0_1_arm64"] = {
            "status": "unknown",
            "reason": "main executable not found or not a Mach-O",
        }
        add("warning", "architecture",
            "main executable not found; architecture unknown")
    elif arch["intelOnly"]:
        gates["g0_1_arm64"] = {
            "status": "fail",
            "reason": "intelOnly: the main executable has no arm64 slice",
        }
        add("blocker", "architecture",
            "Intel-only binary (no arm64 slice) - cannot run on iOS devices")
    elif arch["mainHasArm64"] and arch["encrypted"]:
        gates["g0_1_arm64"] = {
            "status": "fail",
            "reason": "main executable is FairPlay-encrypted (cryptid=%d)"
                      % min(arch["mainCryptids"]),
        }
        add("blocker", "architecture",
            "FairPlay encryption (cryptid != 0) - not decryptable here")
    elif arch["mainHasArm64"]:
        gates["g0_1_arm64"] = {
            "status": "pass",
            "reason": "arm64 slice present, cryptid=0 (unencrypted)",
        }
        if arch["mainHasIntel"]:
            add("note", "architecture",
                "universal binary also contains Intel slices "
                "(harmless, extra weight)")
    else:
        gates["g0_1_arm64"] = {
            "status": "unknown",
            "reason": "no arm64 or Intel slice recognised in the main "
                      "executable",
        }

    unity = h["unity"]
    if unity["monoJitIndicators"]:
        gates["g0_2_jit"] = {
            "status": "fail",
            "reason": "Mono JIT runtime detected (%s) - fatal on a JIT-less "
                      "device" % ", ".join(unity["monoJitIndicators"][:4]),
        }
        add("blocker", "unity",
            "Mono JIT backend (%s) requires a JIT; the target device is "
            "JIT-less" % ", ".join(unity["monoJitIndicators"][:4]))
    elif unity["il2cppIndicators"]:
        gates["g0_2_jit"] = {
            "status": "pass",
            "reason": "IL2CPP (AOT) runtime detected (%s)"
                      % ", ".join(unity["il2cppIndicators"][:4]),
        }
    else:
        gates["g0_2_jit"] = {
            "status": "pass",
            "reason": "no Mono/JIT indicators found "
                      "(no Unity runtime detected at all)",
        }
        add("note", "unity", "no Unity runtime indicators found; backend "
                             "assumed AOT-capable (verify at runtime)")

    g = h["graphics"]
    if g["metal"]:
        gates["g0_3_graphics"] = {
            "status": "pass",
            "reason": "Metal indicators: %s" % ", ".join(g["metal"][:4]),
        }
        if g["desktopOpenGL"]:
            add("note", "graphics",
                "desktop OpenGL references (%s) alongside Metal - check "
                "which path is actually used"
                % ", ".join(g["desktopOpenGL"][:4]))
    elif g["desktopOpenGL"]:
        gates["g0_3_graphics"] = {
            "status": "fail",
            "reason": "desktop OpenGL only (%s); no Metal indicators"
                      % ", ".join(g["desktopOpenGL"][:4]),
        }
        add("blocker", "graphics",
            "desktop OpenGL rendering (no Metal) - iOS has no desktop GL; "
            "needs a renderer replacement, not a shim")
    else:
        gates["g0_3_graphics"] = {
            "status": "unknown",
            "reason": "no graphics API indicators found",
        }
        add("warning", "graphics",
            "no Metal/OpenGL indicators found - graphics path undetermined")
    if g["sdl2"]:
        add("note", "graphics",
            "SDL2 symbols present (%s); prefer an iOS SDL2 replacement from "
            "Fenestra/Replacements" % ", ".join(g["sdl2"][:4]))

    w = h["windowing"]
    if w["appkit"]:
        add("warning", "windowing",
            "AppKit windowing path (%s) - goes through the Fenestra AppKit "
            "shim; ObjC subclassing/ivars are a known ABI risk"
            % ", ".join(w["appkit"][:4]))
    if w["uikit"]:
        add("note", "windowing",
            "UIKit references (%s) - already iOS-compatible windowing"
            % ", ".join(w["uikit"][:4]))

    if h["audio"]["found"]:
        add("note", "audio",
            "audio APIs referenced: %s" % ", ".join(h["audio"]["found"]))
    if h["input"]["found"]:
        add("note", "input",
            "input APIs referenced: %s" % ", ".join(h["input"]["found"]))

    hp = h["helpers"]
    helper_count = (len(hp["nestedApps"]) + len(hp["xpcServices"])
                    + len(hp["appExtensions"]))
    if hp["criticalPathHelpers"]:
        gates["g0_4_helpers"] = {
            "status": "fail",
            "reason": "helper(s) on the critical path: %s"
                      % ", ".join(hp["criticalPathHelpers"]),
        }
        add("blocker", "helpers",
            "helpers on the critical path (referenced by the main "
            "executable): %s - XPC/helper processes cannot be launched "
            "inside LiveContainer" % ", ".join(hp["criticalPathHelpers"]))
    elif helper_count or hp["helpersDirectory"] or hp["launchdPlists"]:
        gates["g0_4_helpers"] = {
            "status": "unknown",
            "reason": "%d helper bundle(s)/service(s) present but not "
                      "referenced by the main executable" % helper_count,
        }
        add("warning", "helpers",
            "helpers present: %s - preserved but cannot be launched; "
            "verify they are not required"
            % ", ".join(hp["nestedApps"] + hp["xpcServices"]
                        + hp["appExtensions"][:4]))
    else:
        gates["g0_4_helpers"] = {
            "status": "pass",
            "reason": "no helper processes, XPC services or launchd plists",
        }
    if hp["lsuiElement"]:
        add("note", "helpers", "LSUIElement is set (menu-bar/agent app "
                               "without a regular window)")

    gates["g0_5_memory"] = {
        "status": "unknown",
        "reason": "peak memory cannot be estimated statically; measure on "
                  "device",
    }
    mem = h["memory"]
    if mem["mainExecutableBytes"] and mem["mainExecutableBytes"] > (1 << 30):
        add("warning", "memory",
            "main executable exceeds 1 GiB (%d bytes) - memory pressure "
            "likely" % mem["mainExecutableBytes"])
    big = [d for d in mem["largestDylibs"] if d["fileSize"] > (1 << 30)]
    for d in big:
        add("warning", "memory",
            "dylib %s exceeds 1 GiB (%d bytes) - memory pressure likely"
            % (d["path"], d["fileSize"]))

    order = {"blocker": 0, "warning": 1, "note": 2}
    findings.sort(key=lambda f: (order[f["severity"]], f["area"]))
    return gates, findings


def _overall_verdict(gates, findings):
    if any(f["severity"] == "blocker" for f in findings):
        return "blocked"
    if any(f["severity"] == "warning" for f in findings):
        return "risky"
    if any(g["status"] == "unknown" for k, g in gates.items()
           if k != "g0_5_memory"):
        return "risky"
    return "runnable-likely"


# ---------------------------------------------------------------------------
# Dossier assembly
# ---------------------------------------------------------------------------

def _default_output(app_path):
    """<app>/../FNAppDossier.json for a .app dir; next to the zip otherwise."""
    parent = os.path.dirname(os.path.abspath(app_path))
    return os.path.join(parent, "FNAppDossier.json")


def _find_app_dir(root):
    """Shallowest .app directory inside an extracted zip tree."""
    best, best_depth = None, None
    for dirpath, dirnames, _ in os.walk(root):
        rel = os.path.relpath(dirpath, root)
        depth = 0 if rel == "." else rel.count(os.sep) + 1
        base = os.path.basename(dirpath)
        if base.lower().endswith(".app") and (best_depth is None
                                              or depth < best_depth):
            best, best_depth = dirpath, depth
    return best


def _audit_bundle(app_dir, source, original_path):
    """Walk the bundle, analyze every Mach-O, build the full dossier dict."""
    app_dir = os.path.abspath(app_dir)
    app_name = os.path.basename(app_dir)
    info = _read_info_plist(app_dir)
    helpers = _find_helpers(app_dir, info)
    macho_paths, skipped_links = _find_macho_files(app_dir)
    file_names = _bundle_file_names(app_dir)

    files = []
    total_notes = []
    for p in macho_paths:
        rel = os.path.relpath(p, app_dir).replace("\\", "/")
        rec = analyze_macho_file(p, rel)
        if rec["notes"]:
            total_notes.append("%s: %s" % (rel, "; ".join(rec["notes"])))
        for sl in rec["slices"]:
            for n in sl["notes"]:
                total_notes.append("%s [slice %s]: %s"
                                   % (rel, sl.get("cputypeName") or "?", n))
        files.append(rec)

    main_path, main_rel = _find_main_executable(app_dir, info, macho_paths)
    main_rec = None
    if main_path:
        for rec in files:
            if os.path.basename(rec["path"]) == main_rel \
                    and rec["path"] == os.path.relpath(main_path,
                                                       app_dir).replace("\\", "/"):
                main_rec = rec
                break
        if main_rec is None:
            # the executable may carry a magic the walker did not list
            # (impossible today) - analyze on demand
            main_rec = analyze_macho_file(
                main_path, os.path.relpath(main_path, app_dir).replace("\\", "/"))
            files.append(main_rec)

    h = _heuristics(files, main_rec, main_rel, helpers, info, file_names)
    gates, findings = _evaluate_gates(h)
    verdict = _overall_verdict(gates, findings)

    dossier = {
        "schemaVersion": 1,
        "tool": "Fenestra/tools/app_audit.py",
        "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "app": {
            "path": original_path,
            "name": app_name,
            "source": source,
            "bundleIdentifier": info.get("CFBundleIdentifier"),
            "bundleVersion": info.get("CFBundleShortVersionString")
            or info.get("CFBundleVersion"),
            "infoPlist": info.get("path"),
        },
        "heuristics": h,
        "gates": gates,
        "blockers": findings,
        "overallVerdict": verdict,
        "notes": total_notes,
        "machOFiles": [_strip_private(dict(rec)) for rec in files],
    }
    if skipped_links:
        dossier["notes"].append(
            "%d symlink(s) skipped during the Mach-O walk" % skipped_links)

    # Serialize-friendly trimming: drop private keys, cap huge import lists
    # (heuristics have already consumed the full sets).
    for rec in files:
        for sl in rec["slices"]:
            if len(sl["imports"]) > IMPORTS_STORE_CAP:
                total = len(sl["imports"])
                sl["imports"] = sl["imports"][:IMPORTS_STORE_CAP]
                sl["importsTruncated"] = total
        _strip_private(rec)
    return dossier


def audit_app(app_path, output=None):
    """Audit a .app directory or a .zip; returns (dossier, output_path).

    Raises AuditError for unusable inputs.  Zip extraction happens in a
    temporary directory that is always removed afterwards.
    """
    app_path = os.path.abspath(app_path)
    if not os.path.exists(app_path):
        raise AuditError("no such file or directory: %s" % app_path)
    extracted = None
    try:
        if os.path.isdir(app_path):
            app_dir, source = app_path, "directory"
        elif zipfile.is_zipfile(app_path):
            extracted = tempfile.mkdtemp(prefix="fenestra-audit-")
            try:
                with zipfile.ZipFile(app_path) as zf:
                    zf.extractall(extracted)
            except zipfile.BadZipFile as exc:
                raise AuditError("bad zip: %s" % exc)
            app_dir = _find_app_dir(extracted)
            if not app_dir:
                raise AuditError("no .app bundle found inside %s" % app_path)
            source = "zip"
        else:
            raise AuditError(
                "%s is neither a .app directory nor a zip with one" % app_path)
        dossier = _audit_bundle(app_dir, source, app_path)
        out = output or _default_output(app_path)
        parent = os.path.dirname(os.path.abspath(out))
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(out, "w", encoding="utf-8") as f:
            json.dump(dossier, f, indent=2, ensure_ascii=False)
            f.write("\n")
        return dossier, out
    finally:
        if extracted:
            shutil.rmtree(extracted, ignore_errors=True)


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def print_summary(dossier):
    """Short human-readable verdict block (stdout, non --json mode)."""
    app = dossier["app"]
    print("=== FNAppDossier: %s ===" % (app["name"] or app["path"]))
    print("bundle id: %s   source: %s"
          % (app.get("bundleIdentifier") or "?", app["source"]))
    print("overall: %s" % dossier["overallVerdict"])
    labels = [
        ("g0_1_arm64", "G0.1 arm64   "),
        ("g0_2_jit", "G0.2 jit     "),
        ("g0_3_graphics", "G0.3 graphics"),
        ("g0_4_helpers", "G0.4 helpers "),
        ("g0_5_memory", "G0.5 memory  "),
    ]
    for key, label in labels:
        g = dossier["gates"].get(key, {"status": "?", "reason": "?"})
        print("  %s: %-7s %s" % (label, g["status"], g["reason"]))
    blockers = [f for f in dossier["blockers"] if f["severity"] == "blocker"]
    warnings = [f for f in dossier["blockers"] if f["severity"] == "warning"]
    if blockers or warnings:
        print("top findings:")
        for f in (blockers + warnings)[:8]:
            print("  [%s] %s: %s" % (f["severity"], f["area"], f["detail"]))
    if dossier["notes"]:
        print("notes: %d (see the dossier)" % len(dossier["notes"]))


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Static auditor for macOS .app bundles: writes "
                    "FNAppDossier.json and a ranked blocker list "
                    "(Fenestra Phase 0).",
    )
    parser.add_argument("app", help="path to a .app bundle or a .zip "
                                    "containing one")
    parser.add_argument("--output", metavar="PATH",
                        help="dossier output path (default: "
                             "<app>/../FNAppDossier.json, or next to the zip)")
    parser.add_argument("--json", action="store_true",
                        help="print the dossier JSON to stdout")
    args = parser.parse_args(argv)
    try:
        dossier, out_path = audit_app(args.app, args.output)
    except AuditError as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(dossier, indent=2, ensure_ascii=False))
    else:
        print_summary(dossier)
        print("dossier written: %s" % out_path)
    return 0


KNOWN_LIMITATIONS = """
Coarse heuristics, on purpose (Phase 0 is hypothesis-building, not proof):

  * substring matching over imports/strings can false-positive (e.g. a
    logging string naming "libmono") and miss dynamically-built names;
  * "CGL[A-Z_]" is a regex guess for the CGL* OpenGL family;
  * helper criticality = "the main executable's strings mention the helper
    name" - a localised or dynamically-built reference is missed;
  * graphics/windowing/audio/input findings say which APIs are REFERENCED,
    not which code path actually runs (Unity e.g. links Metal and GL and
    chooses at runtime);
  * memory is never estimated statically (G0.5 is always "unknown").
"""


if __name__ == "__main__":
    sys.exit(main())
