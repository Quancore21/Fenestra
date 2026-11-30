//
//  FNMachO.c
//  Fenestra
//

#include "FNMachO.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/stat.h>

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

static void fn_strlcpy(char *dst, const char *src, size_t cap) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = 0; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
    dst[n] = 0;
}

static bool fn_add_overflow_u64(uint64_t a, uint64_t b, uint64_t *out) {
    if (a > UINT64_MAX - b) return true;
    *out = a + b;
    return false;
}

static bool fn_range_ok(uint64_t off, uint64_t len, uint64_t size) {
    uint64_t end;
    if (fn_add_overflow_u64(off, len, &end)) return false;
    return end <= size;
}

static uint32_t fn_read_u32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t fn_read_u64(const uint8_t *p) {
    return (uint64_t)fn_read_u32(p) | ((uint64_t)fn_read_u32(p + 4) << 32);
}

static void fn_write_u32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v);
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static uint32_t fn_align8(uint32_t v) {
    return (v + 7u) & ~7u;
}

static bool fn_is_dylib_cmd(uint32_t cmd) {
    return cmd == FN_LC_LOAD_DYLIB || cmd == FN_LC_LOAD_WEAK_DYLIB ||
           cmd == FN_LC_REEXPORT_DYLIB || cmd == FN_LC_LAZY_LOAD_DYLIB ||
           cmd == FN_LC_LOAD_UPWARD_DYLIB || cmd == FN_LC_ID_DYLIB;
}

static bool fn_is_optional_command(uint32_t cmd) {
    // Linker/code-signing metadata that dyld does not need at runtime, plus
    // macOS process-startup commands that are meaningless (or harmful) in an
    // iOS dylib.
    return cmd == FN_LC_SOURCE_VERSION ||
           cmd == FN_LC_LINKER_OPTION ||
           cmd == FN_LC_LINKER_OPTIMIZATION_HINT ||
           cmd == FN_LC_DYLIB_CODE_SIGN_DRS ||
           cmd == FN_LC_LOAD_DYLINKER ||
           cmd == FN_LC_DYLD_ENVIRONMENT ||
           cmd == FN_LC_UNIXTHREAD ||
           cmd == FN_LC_NOTE;
}

const char *FNErrorString(FNError err) {
    switch (err) {
        case FN_OK: return "ok";
        case FN_ERR_BAD_ARGS: return "invalid argument";
        case FN_ERR_BAD_MACHO: return "damaged or unsupported Mach-O";
        case FN_ERR_NOT_ARM64: return "no arm64 slice";
        case FN_ERR_TRUNCATED: return "truncated Mach-O";
        case FN_ERR_UNSUPPORTED: return "unsupported Mach-O feature";
        case FN_ERR_NO_ROOM: return "not enough room in the Mach-O header";
        case FN_ERR_IO: return "I/O error";
        case FN_ERR_ENCRYPTED: return "the binary is encrypted";
        case FN_ERR_BAD_LAYOUT: return "unexpected bundle layout";
        case FN_ERR_TOO_LARGE: return "file is too large";
        case FN_ERR_NO_MEMORY: return "out of memory";
        default: return "unknown error";
    }
}

// ---------------------------------------------------------------------------
// Buffer
// ---------------------------------------------------------------------------

void FNBufferInit(FNBuffer *buf) {
    if (!buf) return;
    buf->data = NULL;
    buf->size = 0;
    buf->capacity = 0;
}

void FNBufferFree(FNBuffer *buf) {
    if (!buf) return;
    free(buf->data);
    buf->data = NULL;
    buf->size = 0;
    buf->capacity = 0;
}

static FNError fn_buffer_reserve(FNBuffer *buf, size_t need) {
    if (!buf) return FN_ERR_BAD_ARGS;
    if (need <= buf->capacity) return FN_OK;
    size_t cap = buf->capacity ? buf->capacity : 256;
    while (cap < need) {
        if (cap > ((size_t)-1) / 2) { cap = need; break; }
        cap *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(buf->data, cap);
    if (!p) return FN_ERR_NO_MEMORY;
    buf->data = p;
    buf->capacity = cap;
    return FN_OK;
}

FNError FNBufferAppend(FNBuffer *buf, const void *data, size_t size) {
    if (!buf) return FN_ERR_BAD_ARGS;
    if (size == 0) return FN_OK;
    if (!data) return FN_ERR_BAD_ARGS;
    if (buf->size > ((size_t)-1) - size) return FN_ERR_TOO_LARGE;
    FNError err = fn_buffer_reserve(buf, buf->size + size);
    if (err != FN_OK) return err;
    memcpy(buf->data + buf->size, data, size);
    buf->size += size;
    return FN_OK;
}

FNError FNBufferAppendZeros(FNBuffer *buf, size_t size) {
    if (!buf) return FN_ERR_BAD_ARGS;
    if (size == 0) return FN_OK;
    if (buf->size > ((size_t)-1) - size) return FN_ERR_TOO_LARGE;
    FNError err = fn_buffer_reserve(buf, buf->size + size);
    if (err != FN_OK) return err;
    memset(buf->data + buf->size, 0, size);
    buf->size += size;
    return FN_OK;
}

// ---------------------------------------------------------------------------
// Analysis
// ---------------------------------------------------------------------------

void FNMachOInit(FNMachO *m) {
    if (!m) return;
    memset(m, 0, sizeof(*m));
}

void FNMachOFree(FNMachO *m) {
    if (!m) return;
    free(m->slices);
    free(m->dylibs);
    free(m->rpaths);
    free(m->segments);
    free(m->imports);
    free(m->exports);
    memset(m, 0, sizeof(*m));
}

static FNError fn_add_slice(FNMachO *m, int32_t cputype, int32_t cpusubtype,
                            uint64_t offset, uint64_t size, uint32_t align) {
    FNSlice *p = (FNSlice *)realloc(m->slices, (m->sliceCount + 1) * sizeof(FNSlice));
    if (!p) return FN_ERR_NO_MEMORY;
    m->slices = p;
    FNSlice *s = &m->slices[m->sliceCount++];
    s->cputype = cputype;
    s->cpusubtype = cpusubtype;
    s->offset = offset;
    s->size = size;
    s->align = align;
    return FN_OK;
}

static FNError fn_add_dylib(FNMachO *m, uint32_t cmd, const char *name,
                            uint32_t timestamp, uint32_t current,
                            uint32_t compat) {
    FNDylib *p = (FNDylib *)realloc(m->dylibs, (m->dylibCount + 1) * sizeof(FNDylib));
    if (!p) return FN_ERR_NO_MEMORY;
    m->dylibs = p;
    FNDylib *d = &m->dylibs[m->dylibCount++];
    memset(d, 0, sizeof(*d));
    fn_strlcpy(d->path, name, sizeof(d->path));
    d->cmd = cmd;
    d->timestamp = timestamp;
    d->current_version = current;
    d->compatibility_version = compat;
    return FN_OK;
}

static FNError fn_add_rpath(FNMachO *m, const char *path) {
    FNRPath *p = (FNRPath *)realloc(m->rpaths, (m->rpathCount + 1) * sizeof(FNRPath));
    if (!p) return FN_ERR_NO_MEMORY;
    m->rpaths = p;
    FNRPath *r = &m->rpaths[m->rpathCount++];
    memset(r, 0, sizeof(*r));
    fn_strlcpy(r->path, path, sizeof(r->path));
    return FN_OK;
}

static FNError fn_add_segment(FNMachO *m, const fn_segment_command_64 *sc) {
    FNSegment *p = (FNSegment *)realloc(m->segments, (m->segmentCount + 1) * sizeof(FNSegment));
    if (!p) return FN_ERR_NO_MEMORY;
    m->segments = p;
    FNSegment *s = &m->segments[m->segmentCount++];
    memset(s, 0, sizeof(*s));
    memcpy(s->name, sc->segname, 16);
    s->name[16] = 0;
    s->vmaddr = sc->vmaddr;
    s->vmsize = sc->vmsize;
    s->fileoff = sc->fileoff;
    s->filesize = sc->filesize;
    s->maxprot = sc->maxprot;
    s->initprot = sc->initprot;
    s->nsects = sc->nsects;
    s->flags = sc->flags;
    return FN_OK;
}

static FNError fn_add_import(FNMachO *m, const char *name, uint8_t ordinal, bool weak) {
    if (!name || !name[0]) return FN_OK;
    FNImport *p = (FNImport *)realloc(m->imports, (m->importCount + 1) * sizeof(FNImport));
    if (!p) return FN_ERR_NO_MEMORY;
    m->imports = p;
    FNImport *imp = &m->imports[m->importCount++];
    memset(imp, 0, sizeof(*imp));
    fn_strlcpy(imp->name, name, sizeof(imp->name));
    imp->ordinal = ordinal;
    imp->weak = weak ? 1 : 0;
    return FN_OK;
}

static FNError fn_add_export(FNMachO *m, const char *name) {
    if (!name || !name[0]) return FN_OK;
    FNExport *p = (FNExport *)realloc(m->exports, (m->exportCount + 1) * sizeof(FNExport));
    if (!p) return FN_ERR_NO_MEMORY;
    m->exports = p;
    FNExport *e = &m->exports[m->exportCount++];
    memset(e, 0, sizeof(*e));
    fn_strlcpy(e->name, name, sizeof(e->name));
    return FN_OK;
}

static FNError fn_collect_symtab(FNMachO *m, uint32_t symoff, uint32_t nsyms,
                                 uint32_t stroff, uint32_t strsize) {
    const uint8_t *base = m->data;
    if (nsyms == 0) return FN_OK;
    uint64_t symBytes = (uint64_t)nsyms * sizeof(fn_nlist_64);
    if (!fn_range_ok(symoff, symBytes, m->size) ||
        !fn_range_ok(stroff, strsize, m->size)) {
        return FN_ERR_TRUNCATED;
    }
    const uint8_t *syms = base + symoff;
    const char *strs = (const char *)(base + stroff);
    for (uint32_t i = 0; i < nsyms; i++) {
        const uint8_t *sp = syms + (size_t)i * sizeof(fn_nlist_64);
        fn_nlist_64 nl;
        memcpy(&nl, sp, sizeof(nl));
        if (nl.n_type & FN_N_STAB) continue;
        if (nl.n_strx >= strsize) continue;
        const char *name = strs + nl.n_strx;
        size_t maxLen = strsize - nl.n_strx;
        if (!memchr(name, 0, maxLen)) continue;
        uint8_t type = nl.n_type & FN_N_TYPE;
        bool ext = (nl.n_type & FN_N_EXT) != 0;
        if (type == FN_N_UNDF && ext && nl.n_value == 0) {
            uint8_t ord = FN_GET_LIBRARY_ORDINAL(nl.n_desc);
            bool weak = (nl.n_desc & 0x0040u) != 0; // N_WEAK_REF
            FNError err = fn_add_import(m, name, ord, weak);
            if (err != FN_OK) return err;
        } else if (ext && (type == FN_N_SECT || type == FN_N_ABS)) {
            FNError err = fn_add_export(m, name);
            if (err != FN_OK) return err;
        }
    }
    return FN_OK;
}

static FNError fn_collect_chained_fixups(FNMachO *m, uint32_t dataoff, uint32_t datasize) {
    if (datasize < sizeof(fn_dyld_chained_fixups_header)) return FN_ERR_TRUNCATED;
    if (!fn_range_ok(dataoff, datasize, m->size)) return FN_ERR_TRUNCATED;
    const uint8_t *base = m->data + dataoff;
    fn_dyld_chained_fixups_header h;
    memcpy(&h, base, sizeof(h));
    if (h.imports_count == 0) return FN_OK;
    if (h.symbols_format != 0) {
        // zlib-compressed symbol names: not supported without zlib.
        return FN_ERR_UNSUPPORTED;
    }
    if (!fn_range_ok(h.imports_offset, (uint64_t)h.imports_count * 4, datasize)) {
        return FN_ERR_TRUNCATED;
    }
    const uint8_t *symbols = base + h.symbols_offset;
    size_t symbolsSize = datasize > h.symbols_offset ? datasize - h.symbols_offset : 0;

    uint32_t stride = 0;
    switch (h.imports_format) {
        case 1: stride = 4; break;  // DYLD_CHAINED_IMPORT
        case 2: stride = 8; break;  // DYLD_CHAINED_IMPORT_ADDEND
        case 3: stride = 16; break; // DYLD_CHAINED_IMPORT_ADDEND64
        default: return FN_ERR_UNSUPPORTED;
    }
    if (!fn_range_ok(h.imports_offset, (uint64_t)h.imports_count * stride, datasize)) {
        return FN_ERR_TRUNCATED;
    }
    const uint8_t *imports = base + h.imports_offset;
    for (uint32_t i = 0; i < h.imports_count; i++) {
        const uint8_t *ip = imports + (size_t)i * stride;
        uint32_t ordinal = 0;
        bool weak = false;
        uint64_t nameOff = 0;
        if (h.imports_format == 1) {
            uint32_t v = fn_read_u32(ip);
            ordinal = v & 0xffu;
            weak = ((v >> 8) & 1u) != 0;
            nameOff = v >> 9;
        } else if (h.imports_format == 2) {
            uint32_t v = fn_read_u32(ip);
            ordinal = v & 0xffu;
            weak = ((v >> 8) & 1u) != 0;
            nameOff = v >> 9;
        } else {
            uint64_t v = fn_read_u64(ip);
            ordinal = (uint32_t)(v & 0xffffu);
            weak = ((v >> 16) & 1u) != 0;
            nameOff = v >> 32;
        }
        if (nameOff >= symbolsSize) continue;
        const char *name = (const char *)(symbols + nameOff);
        size_t maxLen = symbolsSize - (size_t)nameOff;
        if (!memchr(name, 0, maxLen)) continue;
        FNError err = fn_add_import(m, name, (uint8_t)ordinal, weak);
        if (err != FN_OK) return err;
    }
    m->importsFromChainedFixups = true;
    return FN_OK;
}

static void fn_format_uuid(const uint8_t *u, char *out, size_t cap) {
    if (cap < 37) { if (cap) out[0] = 0; return; }
    snprintf(out, cap,
             "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
             u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7],
             u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15]);
}

static FNError fn_analyze_thin(const uint8_t *data, size_t size, uint64_t sliceOffset,
                               FNMachO *out) {
    if (!data || size < sizeof(fn_mach_header_64)) return FN_ERR_TRUNCATED;
    uint32_t magic = fn_read_u32(data);
    if (magic == FN_MH_CIGAM_64) return FN_ERR_UNSUPPORTED; // big-endian Mach-O
    if (magic != FN_MH_MAGIC_64) {
        if (magic == FN_MH_MAGIC || magic == FN_MH_CIGAM) {
            return FN_ERR_UNSUPPORTED; // 32-bit Mach-O
        }
        return FN_ERR_BAD_MACHO;
    }

    fn_mach_header_64 mh;
    memcpy(&mh, data, sizeof(mh));
    if (mh.ncmds > 65536 || mh.sizeofcmds > size) return FN_ERR_BAD_MACHO;

    out->is64 = true;
    out->isLittleEndian = true;
    out->filetype = mh.filetype;
    out->cputype = mh.cputype;
    out->cpusubtype = mh.cpusubtype;
    out->ncmds = mh.ncmds;
    out->sizeofcmds = mh.sizeofcmds;
    out->flags = mh.flags;
    out->fileSize = size;
    out->headerSize = sizeof(fn_mach_header_64);
    out->loadCommandsEnd = sizeof(fn_mach_header_64) + (uint64_t)mh.sizeofcmds;
    out->sliceOffset = sliceOffset;
    out->sliceSize = size;
    out->data = data;
    out->size = size;

    uint32_t symoff = 0, nsyms = 0, stroff = 0, strsize = 0;
    uint32_t chainedOff = 0, chainedSize = 0;
    bool sawBuildVersion = false;
    uint64_t firstSectionOffset = 0;

    uint64_t cur = sizeof(fn_mach_header_64);
    uint64_t end = out->loadCommandsEnd;
    if (end > size) return FN_ERR_TRUNCATED;

    for (uint32_t i = 0; i < mh.ncmds; i++) {
        if (!fn_range_ok(cur, sizeof(fn_load_command), end)) return FN_ERR_BAD_MACHO;
        const fn_load_command *lc = (const fn_load_command *)(data + cur);
        if (lc->cmdsize < sizeof(fn_load_command) ||
            lc->cmdsize > (end - cur) ||
            (lc->cmdsize & 3u) != 0) {
            return FN_ERR_BAD_MACHO;
        }
        const uint8_t *raw = data + cur;

        switch (lc->cmd) {
            case FN_LC_SEGMENT_64: {
                if (lc->cmdsize < sizeof(fn_segment_command_64)) return FN_ERR_BAD_MACHO;
                fn_segment_command_64 sc;
                memcpy(&sc, raw, sizeof(sc));
                FNError err = fn_add_segment(out, &sc);
                if (err != FN_OK) return err;
                uint64_t secBytes = (uint64_t)sc.nsects * sizeof(fn_section_64);
                if (sizeof(fn_segment_command_64) + secBytes > lc->cmdsize) return FN_ERR_BAD_MACHO;
                const uint8_t *sp = raw + sizeof(fn_segment_command_64);
                for (uint32_t s = 0; s < sc.nsects; s++) {
                    fn_section_64 sect;
                    memcpy(&sect, sp + (size_t)s * sizeof(sect), sizeof(sect));
                    uint32_t flags = sect.flags;
                    bool zerofill = (flags & 0xffu) == FN_S_ZEROFILL ||
                                    (flags & 0xffu) == FN_S_GB_ZEROFILL ||
                                    (flags & 0xffu) == FN_S_THREAD_LOCAL_ZEROFILL;
                    if (!zerofill && sect.offset > 0 && sect.size > 0) {
                        if (firstSectionOffset == 0 || sect.offset < firstSectionOffset) {
                            firstSectionOffset = sect.offset;
                        }
                    }
                }
                break;
            }
            case FN_LC_LOAD_DYLIB:
            case FN_LC_LOAD_WEAK_DYLIB:
            case FN_LC_REEXPORT_DYLIB:
            case FN_LC_LAZY_LOAD_DYLIB:
            case FN_LC_LOAD_UPWARD_DYLIB:
            case FN_LC_ID_DYLIB: {
                if (lc->cmdsize < sizeof(fn_dylib_command)) return FN_ERR_BAD_MACHO;
                fn_dylib_command dc;
                memcpy(&dc, raw, sizeof(dc));
                if (dc.name < sizeof(fn_dylib_command) || dc.name >= lc->cmdsize) return FN_ERR_BAD_MACHO;
                const char *name = (const char *)(raw + dc.name);
                size_t cap = lc->cmdsize - dc.name;
                if (!memchr(name, 0, cap)) return FN_ERR_BAD_MACHO;
                if (lc->cmd == FN_LC_ID_DYLIB) {
                    fn_strlcpy(out->installName, name, sizeof(out->installName));
                } else {
                    FNError err = fn_add_dylib(out, lc->cmd, name, dc.timestamp,
                                               dc.current_version, dc.compatibility_version);
                    if (err != FN_OK) return err;
                }
                break;
            }
            case FN_LC_RPATH: {
                if (lc->cmdsize < sizeof(fn_rpath_command)) return FN_ERR_BAD_MACHO;
                fn_rpath_command rc;
                memcpy(&rc, raw, sizeof(rc));
                if (rc.path < sizeof(fn_rpath_command) || rc.path >= lc->cmdsize) return FN_ERR_BAD_MACHO;
                const char *path = (const char *)(raw + rc.path);
                size_t cap = lc->cmdsize - rc.path;
                if (!memchr(path, 0, cap)) return FN_ERR_BAD_MACHO;
                FNError err = fn_add_rpath(out, path);
                if (err != FN_OK) return err;
                break;
            }
            case FN_LC_BUILD_VERSION: {
                if (lc->cmdsize < sizeof(fn_build_version_command)) return FN_ERR_BAD_MACHO;
                fn_build_version_command bv;
                memcpy(&bv, raw, sizeof(bv));
                if (sizeof(fn_build_version_command) +
                    (uint64_t)bv.ntools * sizeof(fn_build_tool_version) > lc->cmdsize) {
                    return FN_ERR_BAD_MACHO;
                }
                out->platform.hasBuildVersion = true;
                out->platform.platform = bv.platform;
                out->platform.minos = bv.minos;
                out->platform.sdk = bv.sdk;
                sawBuildVersion = true;
                break;
            }
            case FN_LC_VERSION_MIN_MACOSX:
            case FN_LC_VERSION_MIN_IPHONEOS:
            case FN_LC_VERSION_MIN_TVOS:
            case FN_LC_VERSION_MIN_WATCHOS: {
                if (lc->cmdsize < sizeof(fn_version_min_command)) return FN_ERR_BAD_MACHO;
                fn_version_min_command vm;
                memcpy(&vm, raw, sizeof(vm));
                out->platform.hasVersionMin = true;
                out->platform.versionMinCmd = vm.cmd;
                out->platform.versionMinVersion = vm.version;
                out->platform.versionMinSdk = vm.sdk;
                if (!sawBuildVersion) {
                    out->platform.platform = (vm.cmd == FN_LC_VERSION_MIN_MACOSX) ? FN_PLATFORM_MACOS :
                                             (vm.cmd == FN_LC_VERSION_MIN_IPHONEOS) ? FN_PLATFORM_IOS :
                                             (vm.cmd == FN_LC_VERSION_MIN_TVOS) ? FN_PLATFORM_TVOS :
                                             FN_PLATFORM_WATCHOS;
                    out->platform.minos = vm.version;
                    out->platform.sdk = vm.sdk;
                }
                break;
            }
            case FN_LC_MAIN: {
                if (lc->cmdsize < sizeof(fn_entry_point_command)) return FN_ERR_BAD_MACHO;
                fn_entry_point_command ep;
                memcpy(&ep, raw, sizeof(ep));
                out->hasMain = true;
                out->entryoff = ep.entryoff;
                break;
            }
            case FN_LC_UNIXTHREAD: {
                if (lc->cmdsize < sizeof(fn_thread_command)) return FN_ERR_BAD_MACHO;
                fn_thread_command tc;
                memcpy(&tc, raw, sizeof(tc));
                if (tc.flavor == FN_ARM_THREAD_STATE64 &&
                    tc.cmdsize >= sizeof(fn_thread_command) + 272) {
                    const uint8_t *state = raw + sizeof(fn_thread_command);
                    // x0..x28 (232), fp, lr, sp, pc
                    out->hasUnixThread = true;
                    out->unixThreadEntry = fn_read_u64(state + 256);
                }
                break;
            }
            case FN_LC_ENCRYPTION_INFO_64:
            case FN_LC_ENCRYPTION_INFO: {
                if (lc->cmd == FN_LC_ENCRYPTION_INFO_64) {
                    if (lc->cmdsize < sizeof(fn_encryption_info_command_64)) return FN_ERR_BAD_MACHO;
                    fn_encryption_info_command_64 ei;
                    memcpy(&ei, raw, sizeof(ei));
                    out->cryptid = ei.cryptid;
                } else {
                    if (lc->cmdsize < 20) return FN_ERR_BAD_MACHO;
                    out->cryptid = fn_read_u32(raw + 16);
                }
                out->isEncrypted = out->cryptid != 0;
                break;
            }
            case FN_LC_CODE_SIGNATURE: {
                if (lc->cmdsize < sizeof(fn_code_signature_command)) return FN_ERR_BAD_MACHO;
                fn_code_signature_command cs;
                memcpy(&cs, raw, sizeof(cs));
                out->hasCodeSignature = true;
                out->codeSignatureOffset = cs.offset;
                out->codeSignatureSize = cs.size;
                break;
            }
            case FN_LC_SYMTAB: {
                if (lc->cmdsize < sizeof(fn_symtab_command)) return FN_ERR_BAD_MACHO;
                fn_symtab_command st;
                memcpy(&st, raw, sizeof(st));
                symoff = st.symoff;
                nsyms = st.nsyms;
                stroff = st.stroff;
                strsize = st.strsize;
                break;
            }
            case FN_LC_DYLD_CHAINED_FIXUPS: {
                if (lc->cmdsize < sizeof(fn_linkedit_data_command)) return FN_ERR_BAD_MACHO;
                fn_linkedit_data_command ld;
                memcpy(&ld, raw, sizeof(ld));
                chainedOff = ld.dataoff;
                chainedSize = ld.datasize;
                break;
            }
            case FN_LC_UUID: {
                if (lc->cmdsize >= sizeof(fn_uuid_command)) {
                    fn_uuid_command uc;
                    memcpy(&uc, raw, sizeof(uc));
                    fn_format_uuid(uc.uuid, out->uuid, sizeof(out->uuid));
                }
                break;
            }
            default:
                break;
        }
        cur += lc->cmdsize;
    }

    if (firstSectionOffset > out->loadCommandsEnd && firstSectionOffset <= size) {
        out->loadCommandsLimit = firstSectionOffset;
    } else {
        out->loadCommandsLimit = out->loadCommandsEnd;
    }
    out->paddingBytes = out->loadCommandsLimit > out->loadCommandsEnd
                            ? out->loadCommandsLimit - out->loadCommandsEnd : 0;

    if (nsyms > 0) {
        FNError err = fn_collect_symtab(out, symoff, nsyms, stroff, strsize);
        if (err != FN_OK) return err;
    }
    if (chainedSize > 0) {
        FNError err = fn_collect_chained_fixups(out, chainedOff, chainedSize);
        if (err != FN_OK && err != FN_ERR_UNSUPPORTED) return err;
    }
    out->importsAvailable = (nsyms > 0) || (chainedSize > 0 && out->importCount > 0);

    return FN_OK;
}

FNError FNMachOAnalyze(const void *data, size_t size, FNMachO *out) {
    if (!data || !out || size < 8) return FN_ERR_BAD_ARGS;
    FNMachOInit(out);

    const uint8_t *bytes = (const uint8_t *)data;
    uint32_t magic = fn_read_u32(bytes);

    if (magic == FN_FAT_CIGAM || magic == FN_FAT_MAGIC ||
        magic == FN_FAT_CIGAM_64 || magic == FN_FAT_MAGIC_64) {
        bool is64 = (magic == FN_FAT_CIGAM_64 || magic == FN_FAT_MAGIC_64);
        bool swapped = (magic == FN_FAT_MAGIC || magic == FN_FAT_MAGIC_64);
        if (size < (is64 ? 8 : 8)) return FN_ERR_TRUNCATED;
        uint32_t nfat = swapped ? fn_read_u32(bytes + 4) : FNBswap32(fn_read_u32(bytes + 4));
        if (nfat == 0 || nfat > 64) return FN_ERR_BAD_MACHO;
        uint64_t archSize = is64 ? sizeof(fn_fat_arch_64) : sizeof(fn_fat_arch);
        if (!fn_range_ok(8, archSize * nfat, size)) return FN_ERR_TRUNCATED;

        int bestIndex = -1;
        int bestRank = 999;
        for (uint32_t i = 0; i < nfat; i++) {
            const uint8_t *ap = bytes + 8 + (size_t)i * archSize;
            int32_t cputype, cpusubtype;
            uint64_t off, sz;
            uint32_t align;
            if (is64) {
                fn_fat_arch_64 a;
                memcpy(&a, ap, sizeof(a));
                cputype = swapped ? a.cputype : (int32_t)FNBswap32((uint32_t)a.cputype);
                cpusubtype = swapped ? a.cpusubtype : (int32_t)FNBswap32((uint32_t)a.cpusubtype);
                off = swapped ? a.offset : FNBswap64(a.offset);
                sz = swapped ? a.size : FNBswap64(a.size);
                align = swapped ? a.align : FNBswap32(a.align);
            } else {
                fn_fat_arch a;
                memcpy(&a, ap, sizeof(a));
                cputype = swapped ? a.cputype : (int32_t)FNBswap32((uint32_t)a.cputype);
                cpusubtype = swapped ? a.cpusubtype : (int32_t)FNBswap32((uint32_t)a.cpusubtype);
                off = swapped ? a.offset : FNBswap32(a.offset);
                sz = swapped ? a.size : FNBswap32(a.size);
                align = swapped ? a.align : FNBswap32(a.align);
            }
            if (!fn_range_ok(off, sz, size)) return FN_ERR_TRUNCATED;
            FNError err = fn_add_slice(out, cputype, cpusubtype, off, sz, align);
            if (err != FN_OK) { FNMachOFree(out); return err; }
            if (cputype == FN_CPU_TYPE_ARM64) {
                int rank = ((cpusubtype & ~FN_CPU_SUBTYPE_MASK) == FN_CPU_SUBTYPE_ARM64E) ? 1 : 0;
                if (rank < bestRank) { bestRank = rank; bestIndex = (int)i; }
            }
        }
        out->isFat = true;
        if (bestIndex < 0) {
            // Still analyse the first slice so the UI can report x86_64-only apps.
            if (out->sliceCount == 0) { FNMachOFree(out); return FN_ERR_BAD_MACHO; }
            bestIndex = 0;
        }
        FNSlice chosen = out->slices[bestIndex];
        FNError err = fn_analyze_thin(bytes + chosen.offset, (size_t)chosen.size, chosen.offset, out);
        if (err != FN_OK) { FNMachOFree(out); return err; }
        // fn_analyze_thin reset the file-level fields; restore fat info.
        out->isFat = true;
        out->sliceOffset = chosen.offset;
        out->sliceSize = chosen.size;
        // slices are already stored; fn_analyze_thin did not touch them.
        if (chosen.cputype != FN_CPU_TYPE_ARM64) return FN_ERR_NOT_ARM64;
        return FN_OK;
    }

    FNError err = fn_analyze_thin(bytes, size, 0, out);
    if (err != FN_OK) { FNMachOFree(out); return err; }
    if (out->cputype != FN_CPU_TYPE_ARM64) return FN_ERR_NOT_ARM64;
    return FN_OK;
}

FNError FNMachOAnalyzeFile(const char *path, FNMachO *out, FNBuffer *owned) {
    if (!path || !out || !owned) return FN_ERR_BAD_ARGS;
    FNBufferInit(owned);
    FNError err = FNReadFile(path, owned);
    if (err != FN_OK) return err;
    err = FNMachOAnalyze(owned->data, owned->size, out);
    if (err != FN_OK) {
        FNBufferFree(owned);
    }
    return err;
}

FNError FNExtractArm64Slice(const void *data, size_t size, FNBuffer *out, FNSlice *chosen) {
    if (!data || !out) return FN_ERR_BAD_ARGS;
    FNBufferInit(out);
    FNMachO m;
    FNError err = FNMachOAnalyze(data, size, &m);
    if (err != FN_OK && err != FN_ERR_NOT_ARM64) return err;
    if (m.cputype != FN_CPU_TYPE_ARM64 || m.sliceSize == 0) {
        FNMachOFree(&m);
        return FN_ERR_NOT_ARM64;
    }
    if (m.sliceOffset > size || m.sliceSize > size - m.sliceOffset) {
        FNMachOFree(&m);
        return FN_ERR_TRUNCATED;
    }
    err = FNBufferAppend(out, (const uint8_t *)data + m.sliceOffset, (size_t)m.sliceSize);
    if (err == FN_OK && chosen) {
        *chosen = (FNSlice){ m.cputype, m.cpusubtype, m.sliceOffset, m.sliceSize, 0 };
    }
    FNMachOFree(&m);
    if (err != FN_OK) FNBufferFree(out);
    return err;
}

// ---------------------------------------------------------------------------
// File helpers
// ---------------------------------------------------------------------------

FNError FNReadFile(const char *path, FNBuffer *out) {
    if (!path || !out) return FN_ERR_BAD_ARGS;
    FNBufferInit(out);
    FILE *f = fopen(path, "rb");
    if (!f) return FN_ERR_IO;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return FN_ERR_IO; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return FN_ERR_IO; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return FN_ERR_IO; }
    FNError err = fn_buffer_reserve(out, (size_t)sz);
    if (err != FN_OK) { fclose(f); return err; }
    out->size = (size_t)sz;
    if (sz > 0 && fread(out->data, 1, (size_t)sz, f) != (size_t)sz) {
        fclose(f);
        FNBufferFree(out);
        return FN_ERR_IO;
    }
    fclose(f);
    return FN_OK;
}

FNError FNWriteFileAtomic(const char *path, const void *data, size_t size) {
    if (!path || (!data && size)) return FN_ERR_BAD_ARGS;
    size_t len = strlen(path);
    if (len + 16 >= FN_MAX_PATH) return FN_ERR_BAD_ARGS;
    char tmp[FN_MAX_PATH];
    snprintf(tmp, sizeof(tmp), "%s.fn_tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return FN_ERR_IO;
    if (size && fwrite(data, 1, size, f) != size) {
        fclose(f);
        remove(tmp);
        return FN_ERR_IO;
    }
    if (fclose(f) != 0) {
        remove(tmp);
        return FN_ERR_IO;
    }
    // Windows rename() does not replace an existing file.
    remove(path);
    if (rename(tmp, path) != 0) {
        remove(tmp);
        return FN_ERR_IO;
    }
    return FN_OK;
}

// ---------------------------------------------------------------------------
// Path helpers
// ---------------------------------------------------------------------------

void FNBasename(const char *path, char *out, size_t outSize) {
    if (!out || outSize == 0) return;
    out[0] = 0;
    if (!path) return;
    const char *slash = strrchr(path, '/');
    fn_strlcpy(out, slash ? slash + 1 : path, outSize);
}

bool FNFrameworkNameFromPath(const char *path, char *out, size_t outSize) {
    if (!path || !out || outSize == 0) return false;
    const char *marker = strstr(path, ".framework/");
    if (!marker) {
        // A framework binary can also be addressed as ".../Foo.framework" (no slash).
        marker = strstr(path, ".framework");
        if (!marker) return false;
    }
    const char *start = marker;
    while (start > path && start[-1] != '/') start--;
    size_t n = (size_t)(marker - start);
    if (n == 0 || n >= outSize) return false;
    memcpy(out, start, n);
    out[n] = 0;
    return true;
}

bool FNPathIsAbsolute(const char *path) {
    return path && path[0] == '/';
}

bool FNPathHasPrefix(const char *path, const char *prefix) {
    if (!path || !prefix) return false;
    size_t n = strlen(prefix);
    if (strncmp(path, prefix, n) != 0) return false;
    if (n == 0) return true;
    if (prefix[n - 1] == '/') return true;
    return path[n] == 0 || path[n] == '/';
}

bool FNPathNormalize(const char *path, char *out, size_t outSize) {
    if (!path || !out || outSize == 0) return false;
    bool absolute = path[0] == '/';
    char work[FN_MAX_PATH];
    fn_strlcpy(work, path, sizeof(work));

    const char *parts[FN_MAX_PATH / 2];
    size_t count = 0;
    char *p = work;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *start = p;
        while (*p && *p != '/') p++;
        if (*p) *p++ = 0;
        if (strcmp(start, ".") == 0) continue;
        if (strcmp(start, "..") == 0) {
            if (count > 0 && strcmp(parts[count - 1], "..") != 0) {
                count--;
            } else if (!absolute) {
                parts[count++] = start;
            }
            continue;
        }
        parts[count++] = start;
        if (count >= sizeof(parts) / sizeof(parts[0])) return false;
    }

    size_t pos = 0;
    if (absolute) {
        if (pos + 1 >= outSize) return false;
        out[pos++] = '/';
    }
    for (size_t i = 0; i < count; i++) {
        size_t n = strlen(parts[i]);
        if (pos + n + (i ? 1 : 0) + 1 > outSize) return false;
        if (i) out[pos++] = '/';
        memcpy(out + pos, parts[i], n);
        pos += n;
    }
    if (pos == 0) {
        if (outSize < 2) return false;
        out[pos++] = absolute ? '/' : '.';
    }
    out[pos] = 0;
    return true;
}

bool FNPathJoin(const char *dir, const char *rel, char *out, size_t outSize) {
    if (!dir || !rel || !out || outSize == 0) return false;
    if (FNPathIsAbsolute(rel)) return FNPathNormalize(rel, out, outSize);
    char tmp[FN_MAX_PATH];
    if (dir[0] && dir[strlen(dir) - 1] == '/') {
        snprintf(tmp, sizeof(tmp), "%s%s", dir, rel);
    } else {
        snprintf(tmp, sizeof(tmp), "%s/%s", dir, rel);
    }
    return FNPathNormalize(tmp, out, outSize);
}

bool FNPathRelative(const char *fromDir, const char *toPath, char *out, size_t outSize) {
    if (!fromDir || !toPath || !out || outSize == 0) return false;
    char from[FN_MAX_PATH], to[FN_MAX_PATH];
    if (!FNPathNormalize(fromDir, from, sizeof(from))) return false;
    if (!FNPathNormalize(toPath, to, sizeof(to))) return false;

    bool fromAbs = from[0] == '/';
    bool toAbs = to[0] == '/';
    if (fromAbs != toAbs) {
        fn_strlcpy(out, to, outSize);
        return true;
    }

    const char *fp[FN_MAX_PATH / 2];
    const char *tp[FN_MAX_PATH / 2];
    size_t fc = 0, tc = 0;
    char fw[FN_MAX_PATH], tw[FN_MAX_PATH];
    fn_strlcpy(fw, from, sizeof(fw));
    fn_strlcpy(tw, to, sizeof(tw));

    char *p = fw;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *s = p;
        while (*p && *p != '/') p++;
        if (*p) *p++ = 0;
        if (strcmp(s, ".") == 0) continue;
        fp[fc++] = s;
    }
    p = tw;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        char *s = p;
        while (*p && *p != '/') p++;
        if (*p) *p++ = 0;
        if (strcmp(s, ".") == 0) continue;
        tp[tc++] = s;
    }

    size_t common = 0;
    while (common < fc && common < tc && strcmp(fp[common], tp[common]) == 0) common++;

    size_t pos = 0;
    for (size_t i = common; i < fc; i++) {
        if (pos + 3 >= outSize) return false;
        memcpy(out + pos, "../", 3);
        pos += 3;
    }
    for (size_t i = common; i < tc; i++) {
        size_t n = strlen(tp[i]);
        if (pos + n + (i > common ? 1 : 0) + 1 > outSize) return false;
        if (i > common) out[pos++] = '/';
        memcpy(out + pos, tp[i], n);
        pos += n;
    }
    if (pos == 0) {
        if (outSize < 2) return false;
        out[pos++] = '.';
    }
    out[pos] = 0;
    return true;
}

static bool fn_resolve_one(const char *path, const char *loaderDir,
                           const char *executableDir, char *out, size_t outSize) {
    if (!path || !out) return false;
    if (strncmp(path, "@loader_path/", 13) == 0) {
        return FNPathJoin(loaderDir, path + 13, out, outSize);
    }
    if (strncmp(path, "@executable_path/", 17) == 0) {
        return FNPathJoin(executableDir, path + 17, out, outSize);
    }
    if (strcmp(path, "@loader_path") == 0) {
        fn_strlcpy(out, loaderDir, outSize);
        return true;
    }
    if (strcmp(path, "@executable_path") == 0) {
        fn_strlcpy(out, executableDir, outSize);
        return true;
    }
    return FNPathNormalize(path, out, outSize);
}

bool FNResolveDyldPath(const char *path,
                       const char *loaderDir,
                       const char *executableDir,
                       const char *const *rpaths,
                       size_t rpathCount,
                       char *out,
                       size_t outSize) {
    if (!path || !out || outSize == 0) return false;
    if (strncmp(path, "@rpath/", 7) == 0) {
        const char *rest = path + 7;
        for (size_t i = 0; i < rpathCount; i++) {
            char base[FN_MAX_PATH];
            if (!rpaths[i] || !rpaths[i][0]) continue;
            if (!fn_resolve_one(rpaths[i], loaderDir, executableDir, base, sizeof(base))) continue;
            if (FNPathJoin(base, rest, out, outSize)) return true;
        }
        // dyld also searches the executable's Frameworks directory.
        char base[FN_MAX_PATH];
        if (FNPathJoin(executableDir, "Frameworks", base, sizeof(base))) {
            if (FNPathJoin(base, rest, out, outSize)) return true;
        }
        return false;
    }
    return fn_resolve_one(path, loaderDir, executableDir, out, outSize);
}

// ---------------------------------------------------------------------------
// Patching
// ---------------------------------------------------------------------------

void FNPatchOptionsInit(FNPatchOptions *opts) {
    if (!opts) return;
    memset(opts, 0, sizeof(*opts));
    opts->patchPlatform = true;
    opts->minOS = FNVersionMake(15, 0, 0);
    opts->sdk = FNVersionMake(17, 0, 0);
    opts->dropOptionalCommands = true;
    opts->weakUnresolved = true;
}

void FNPatchResultInit(FNPatchResult *result) {
    if (!result) return;
    memset(result, 0, sizeof(*result));
}

static const FNRewrite *fn_find_rewrite(const FNPatchOptions *opts, const char *name, bool *weak) {
    if (!opts || !name) return NULL;
    for (size_t i = 0; i < opts->rewriteCount; i++) {
        const FNRewrite *r = &opts->rewrites[i];
        if (!r->from[0]) continue;
        if (strcmp(r->from, name) == 0) {
            if (weak) *weak = r->weak;
            return r;
        }
    }
    for (size_t i = 0; i < opts->rewriteCount; i++) {
        const FNRewrite *r = &opts->rewrites[i];
        size_t n = strlen(r->from);
        if (n == 0 || r->from[n - 1] != '/') continue;
        if (strncmp(r->from, name, n) == 0) {
            if (weak) *weak = r->weak;
            return r;
        }
    }
    return NULL;
}

static bool fn_name_is_unresolved(const FNPatchOptions *opts, const char *name) {
    if (!opts || !opts->weakUnresolved || !name) return false;
    char fw[FN_MAX_NAME];
    bool haveFw = FNFrameworkNameFromPath(name, fw, sizeof(fw));
    for (size_t i = 0; i < opts->unresolvedCount; i++) {
        const char *u = opts->unresolvedFrameworks[i];
        if (!u) continue;
        if (strcmp(u, name) == 0) return true;
        if (haveFw && strcmp(u, fw) == 0) return true;
    }
    return false;
}

// True when the rebuilt command table already contains an LC_RPATH with
// exactly this path.  Existing rpaths are always carried over (possibly
// rewritten), so scanning the new table - not the original - is what
// prevents duplicates when opts->addRPaths overlaps a rewritten rpath.
// Duplicate rpaths are harmless to dyld but waste the very limited header
// padding this patcher writes into.
static bool fn_cmds_have_rpath(const FNBuffer *cmds, const char *path) {
    uint64_t p = 0;
    while (p + sizeof(fn_load_command) <= cmds->size) {
        const fn_load_command *lc = (const fn_load_command *)(cmds->data + p);
        if (lc->cmdsize < sizeof(fn_load_command) || p + lc->cmdsize > cmds->size) break;
        if (lc->cmd == FN_LC_RPATH && lc->cmdsize >= sizeof(fn_rpath_command)) {
            const fn_rpath_command *rc = (const fn_rpath_command *)(cmds->data + p);
            if (rc->path < lc->cmdsize) {
                const char *s = (const char *)(cmds->data + p + rc->path);
                size_t cap = lc->cmdsize - rc->path;
                if (memchr(s, 0, cap) && strcmp(s, path) == 0) return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

static FNError fn_append_command(FNBuffer *cmds, const void *raw, uint32_t cmdsize) {
    return FNBufferAppend(cmds, raw, cmdsize);
}

// Apply an explicit rewrite.  An exact `from` replaces the whole name; a `from`
// ending in '/' replaces only the prefix and keeps the suffix.
static bool fn_apply_rewrite(const FNRewrite *rw, const char *name,
                             char *out, size_t outSize) {
    if (!rw || !name || !out || outSize == 0) return false;
    size_t fromLen = strlen(rw->from);
    if (fromLen == 0) return false;
    if (strcmp(rw->from, name) == 0) {
        fn_strlcpy(out, rw->to, outSize);
        return true;
    }
    if (rw->from[fromLen - 1] == '/' && strncmp(name, rw->from, fromLen) == 0) {
        snprintf(out, outSize, "%s%s", rw->to, name + fromLen);
        return true;
    }
    return false;
}

static FNError fn_append_dylib_command(FNBuffer *cmds, uint32_t cmd,
                                       const char *name,
                                       uint32_t timestamp,
                                       uint32_t current,
                                       uint32_t compat) {
    size_t nameLen = strlen(name);
    uint32_t cmdsize = fn_align8((uint32_t)(sizeof(fn_dylib_command) + nameLen + 1));
    fn_dylib_command dc;
    memset(&dc, 0, sizeof(dc));
    dc.cmd = cmd;
    dc.cmdsize = cmdsize;
    dc.name = sizeof(fn_dylib_command);
    dc.timestamp = timestamp;
    dc.current_version = current;
    dc.compatibility_version = compat;

    FNError err = FNBufferAppend(cmds, &dc, sizeof(dc));
    if (err != FN_OK) return err;
    err = FNBufferAppend(cmds, name, nameLen + 1);
    if (err != FN_OK) return err;
    uint32_t pad = cmdsize - (uint32_t)(sizeof(dc) + nameLen + 1);
    return FNBufferAppendZeros(cmds, pad);
}

static FNError fn_append_rpath_command(FNBuffer *cmds, const char *path) {
    size_t len = strlen(path);
    uint32_t cmdsize = fn_align8((uint32_t)(sizeof(fn_rpath_command) + len + 1));
    fn_rpath_command rc;
    memset(&rc, 0, sizeof(rc));
    rc.cmd = FN_LC_RPATH;
    rc.cmdsize = cmdsize;
    rc.path = sizeof(fn_rpath_command);
    FNError err = FNBufferAppend(cmds, &rc, sizeof(rc));
    if (err != FN_OK) return err;
    err = FNBufferAppend(cmds, path, len + 1);
    if (err != FN_OK) return err;
    uint32_t pad = cmdsize - (uint32_t)(sizeof(rc) + len + 1);
    return FNBufferAppendZeros(cmds, pad);
}

static FNError fn_append_build_version(FNBuffer *cmds, uint32_t platform,
                                       uint32_t minos, uint32_t sdk) {
    fn_build_version_command bv;
    memset(&bv, 0, sizeof(bv));
    bv.cmd = FN_LC_BUILD_VERSION;
    bv.cmdsize = sizeof(bv);
    bv.platform = platform;
    bv.minos = minos;
    bv.sdk = sdk;
    bv.ntools = 0;
    return FNBufferAppend(cmds, &bv, sizeof(bv));
}

static FNError fn_build_command_table(const uint8_t *data,
                                      const FNMachO *m,
                                      const FNPatchOptions *opts,
                                      bool dropOptional,
                                      FNBuffer *cmds,
                                      FNPatchResult *result,
                                      bool *addedBuildVersion,
                                      bool *addedRPath) {
    FNBufferInit(cmds);
    *addedBuildVersion = false;
    *addedRPath = false;
    bool sawBuildVersion = false;

    uint64_t cur = m->headerSize;
    uint64_t end = m->loadCommandsEnd;

    for (uint32_t i = 0; i < m->ncmds; i++) {
        if (!fn_range_ok(cur, sizeof(fn_load_command), end)) return FN_ERR_BAD_MACHO;
        const fn_load_command *lc = (const fn_load_command *)(data + cur);
        if (lc->cmdsize < sizeof(fn_load_command) || lc->cmdsize > (end - cur)) {
            return FN_ERR_BAD_MACHO;
        }
        const uint8_t *raw = data + cur;

        if (opts->stripCodeSignature && lc->cmd == FN_LC_CODE_SIGNATURE) {
            result->commandsDropped++;
            cur += lc->cmdsize;
            continue;
        }
        // LC_UNIXTHREAD is only droppable when LC_MAIN carries the entry
        // point.  Without LC_MAIN it IS the entry point; dropping it would
        // produce a binary dyld cannot start.
        bool keepUnixThread = lc->cmd == FN_LC_UNIXTHREAD && !m->hasMain;
        if (dropOptional && fn_is_optional_command(lc->cmd) && !keepUnixThread) {
            result->commandsDropped++;
            cur += lc->cmdsize;
            continue;
        }

        if (lc->cmd == FN_LC_BUILD_VERSION) {
            sawBuildVersion = true;
            if (lc->cmdsize < sizeof(fn_build_version_command)) return FN_ERR_BAD_MACHO;
            fn_build_version_command bv;
            memcpy(&bv, raw, sizeof(bv));
            if (opts->patchPlatform) {
                if (bv.platform != FN_PLATFORM_IOS) result->platformPatched++;
                bv.platform = FN_PLATFORM_IOS;
                bv.minos = opts->minOS;
                bv.sdk = opts->sdk;
            }
            FNError err = fn_append_command(cmds, raw, lc->cmdsize);
            if (err != FN_OK) return err;
            memcpy(cmds->data + cmds->size - lc->cmdsize, &bv, sizeof(bv));
        } else if (lc->cmd == FN_LC_VERSION_MIN_MACOSX) {
            if (lc->cmdsize < sizeof(fn_version_min_command)) return FN_ERR_BAD_MACHO;
            fn_version_min_command vm;
            memcpy(&vm, raw, sizeof(vm));
            if (opts->patchPlatform) {
                vm.cmd = FN_LC_VERSION_MIN_IPHONEOS;
                vm.version = opts->minOS;
                vm.sdk = opts->sdk;
                result->platformPatched++;
            }
            FNError err = fn_append_command(cmds, raw, lc->cmdsize);
            if (err != FN_OK) return err;
            memcpy(cmds->data + cmds->size - lc->cmdsize, &vm, sizeof(vm));
            sawBuildVersion = true; // version-min counts as platform info
        } else if (lc->cmd == FN_LC_VERSION_MIN_IPHONEOS ||
                   lc->cmd == FN_LC_VERSION_MIN_TVOS ||
                   lc->cmd == FN_LC_VERSION_MIN_WATCHOS) {
            sawBuildVersion = true;
            FNError err = fn_append_command(cmds, raw, lc->cmdsize);
            if (err != FN_OK) return err;
        } else if (fn_is_dylib_cmd(lc->cmd)) {
            if (lc->cmdsize < sizeof(fn_dylib_command)) return FN_ERR_BAD_MACHO;
            fn_dylib_command dc;
            memcpy(&dc, raw, sizeof(dc));
            if (dc.name < sizeof(fn_dylib_command) || dc.name >= lc->cmdsize) return FN_ERR_BAD_MACHO;
            const char *oldName = (const char *)(raw + dc.name);
            size_t oldCap = lc->cmdsize - dc.name;
            if (!memchr(oldName, 0, oldCap)) return FN_ERR_BAD_MACHO;

            char newNameBuf[FN_MAX_PATH];
            const char *newName = oldName;
            uint32_t newCmd = lc->cmd;
            bool weak = false;
            if (lc->cmd == FN_LC_ID_DYLIB) {
                if (opts->rewriteInstallName && opts->installName && opts->installName[0]) {
                    newName = opts->installName;
                    result->depsRewritten++;
                }
            } else {
                const FNRewrite *rw = fn_find_rewrite(opts, oldName, &weak);
                if (rw && fn_apply_rewrite(rw, oldName, newNameBuf, sizeof(newNameBuf))) {
                    newName = newNameBuf;
                    result->depsRewritten++;
                } else if (fn_name_is_unresolved(opts, oldName)) {
                    weak = true;
                    if (result->unresolvedCount++ == 0) {
                        char fw[FN_MAX_NAME];
                        if (!FNFrameworkNameFromPath(oldName, fw, sizeof(fw))) {
                            FNBasename(oldName, fw, sizeof(fw));
                        }
                        fn_strlcpy(result->firstUnresolved, fw, sizeof(result->firstUnresolved));
                    }
                }
            }
            if (weak) {
                if (newCmd == FN_LC_LOAD_DYLIB || newCmd == FN_LC_LAZY_LOAD_DYLIB) {
                    newCmd = FN_LC_LOAD_WEAK_DYLIB;
                    result->depsWeakLinked++;
                }
            }

            bool changed = strcmp(newName, oldName) != 0 || newCmd != lc->cmd;
            if (!changed) {
                FNError err = fn_append_command(cmds, raw, lc->cmdsize);
                if (err != FN_OK) return err;
            } else {
                FNError err = fn_append_dylib_command(cmds, newCmd, newName,
                                                      dc.timestamp, dc.current_version,
                                                      dc.compatibility_version);
                if (err != FN_OK) return err;
            }
        } else if (lc->cmd == FN_LC_RPATH) {
            if (lc->cmdsize < sizeof(fn_rpath_command)) return FN_ERR_BAD_MACHO;
            fn_rpath_command rc;
            memcpy(&rc, raw, sizeof(rc));
            if (rc.path < sizeof(fn_rpath_command) || rc.path >= lc->cmdsize) return FN_ERR_BAD_MACHO;
            const char *oldPath = (const char *)(raw + rc.path);
            size_t cap = lc->cmdsize - rc.path;
            if (!memchr(oldPath, 0, cap)) return FN_ERR_BAD_MACHO;
            char newPathBuf[FN_MAX_PATH];
            const char *newPath = oldPath;
            const FNRewrite *rw = fn_find_rewrite(opts, oldPath, NULL);
            if (rw && fn_apply_rewrite(rw, oldPath, newPathBuf, sizeof(newPathBuf))) {
                newPath = newPathBuf;
                result->rpathsRewritten++;
            }
            if (strcmp(newPath, oldPath) != 0) {
                FNError err = fn_append_rpath_command(cmds, newPath);
                if (err != FN_OK) return err;
            } else {
                FNError err = fn_append_command(cmds, raw, lc->cmdsize);
                if (err != FN_OK) return err;
            }
        } else {
            FNError err = fn_append_command(cmds, raw, lc->cmdsize);
            if (err != FN_OK) return err;
        }
        cur += lc->cmdsize;
    }

    if (opts->patchPlatform && !sawBuildVersion) {
        FNError err = fn_append_build_version(cmds, FN_PLATFORM_IOS, opts->minOS, opts->sdk);
        if (err != FN_OK) return err;
        result->platformPatched++;
        *addedBuildVersion = true;
    }
    if (opts->addRPaths && opts->addRPathCount) {
        for (size_t r = 0; r < opts->addRPathCount; r++) {
            const char *want = opts->addRPaths[r];
            if (!want || !want[0]) continue;
            if (fn_cmds_have_rpath(cmds, want)) continue;
            FNError err = fn_append_rpath_command(cmds, want);
            if (err != FN_OK) return err;
            result->rpathsAdded++;
            *addedRPath = true;
        }
    }
    // Keep the load-command table 8-byte aligned.
    if (cmds->size & 7u) {
        FNError err = FNBufferAppendZeros(cmds, 8u - (cmds->size & 7u));
        if (err != FN_OK) return err;
    }
    return FN_OK;
}

FNError FNPatchThinMachO(const void *input, size_t inputSize,
                         const FNPatchOptions *opts,
                         FNBuffer *output,
                         FNPatchResult *result) {
    if (!input || !opts || !output) return FN_ERR_BAD_ARGS;
    FNBufferInit(output);
    FNPatchResult local;
    if (!result) result = &local;
    FNPatchResultInit(result);

    FNMachO m;
    FNError err = FNMachOAnalyze(input, inputSize, &m);
    if (err != FN_OK) return err;
    if (m.cputype != FN_CPU_TYPE_ARM64) { FNMachOFree(&m); return FN_ERR_NOT_ARM64; }
    if (m.isEncrypted) { FNMachOFree(&m); return FN_ERR_ENCRYPTED; }

    result->originalCmdsSize = m.sizeofcmds;
    result->paddingBytes = (uint32_t)(m.paddingBytes > UINT32_MAX ? UINT32_MAX : m.paddingBytes);

    const uint8_t *data = (const uint8_t *)input + m.sliceOffset;
    size_t dataSize = (size_t)m.sliceSize;
    if (dataSize < m.headerSize) { FNMachOFree(&m); return FN_ERR_TRUNCATED; }

    uint64_t available = m.loadCommandsLimit > m.headerSize
                             ? m.loadCommandsLimit - m.headerSize : 0;
    if (available > UINT32_MAX) available = UINT32_MAX;

    FNBuffer cmds;
    bool addedBV = false, addedRP = false;
    err = fn_build_command_table(data, &m, opts, opts->dropOptionalCommands,
                                 &cmds, result, &addedBV, &addedRP);
    if (err != FN_OK) { FNBufferFree(&cmds); FNMachOFree(&m); return err; }

    if (cmds.size > available && !opts->dropOptionalCommands) {
        // Retry with linker-only commands removed.
        FNBufferFree(&cmds);
        FNPatchResult retry;
        FNPatchResultInit(&retry);
        err = fn_build_command_table(data, &m, opts, true, &cmds, &retry, &addedBV, &addedRP);
        if (err != FN_OK) { FNBufferFree(&cmds); FNMachOFree(&m); return err; }
        // Keep the counts that matter; the dropped-command count comes from retry.
        retry.depsRewritten = result->depsRewritten;
        retry.depsWeakLinked = result->depsWeakLinked;
        retry.unresolvedCount = result->unresolvedCount;
        retry.platformPatched = result->platformPatched;
        retry.rpathsRewritten = result->rpathsRewritten;
        fn_strlcpy(retry.firstUnresolved, result->firstUnresolved, sizeof(retry.firstUnresolved));
        retry.originalCmdsSize = result->originalCmdsSize;
        retry.paddingBytes = result->paddingBytes;
        *result = retry;
    }

    if (cmds.size > available) {
        result->newCmdsSize = (uint32_t)(cmds.size > UINT32_MAX ? UINT32_MAX : cmds.size);
        result->bytesOverflow = (uint32_t)(cmds.size - available);
        result->needsGrowth = true;
        FNBufferFree(&cmds);
        FNMachOFree(&m);
        return FN_ERR_NO_ROOM;
    }

    result->newCmdsSize = (uint32_t)cmds.size;
    result->needsGrowth = false;

    err = fn_buffer_reserve(output, dataSize);
    if (err != FN_OK) { FNBufferFree(&cmds); FNMachOFree(&m); return err; }
    memcpy(output->data, data, dataSize);
    output->size = dataSize;

    // Update the mach header.  Offsets in mach_header_64:
    //   0 magic, 4 cputype, 8 cpusubtype, 12 filetype,
    //  16 ncmds, 20 sizeofcmds, 24 flags, 28 reserved.
    uint8_t *hdr = output->data;
    fn_write_u32(hdr + 20, (uint32_t)cmds.size); // sizeofcmds
    // ncmds stays the same only when no commands were added/removed.  Count the
    // commands in the new table.
    uint32_t newNcmds = 0;
    uint64_t p = 0;
    while (p + sizeof(fn_load_command) <= cmds.size) {
        const fn_load_command *lc = (const fn_load_command *)(cmds.data + p);
        if (lc->cmdsize < sizeof(fn_load_command) || p + lc->cmdsize > cmds.size) break;
        newNcmds++;
        p += lc->cmdsize;
    }
    fn_write_u32(hdr + 16, newNcmds); // ncmds

    memcpy(output->data + m.headerSize, cmds.data, cmds.size);
    // Zero the rest of the header padding so removed commands cannot confuse
    // tools that still scan the old range.
    if (m.loadCommandsLimit > m.headerSize + cmds.size) {
        size_t zeroStart = (size_t)(m.headerSize + cmds.size);
        size_t zeroEnd = (size_t)m.loadCommandsLimit;
        if (zeroEnd <= output->size) {
            memset(output->data + zeroStart, 0, zeroEnd - zeroStart);
        }
    }

    FNBufferFree(&cmds);
    FNMachOFree(&m);
    return FN_OK;
}

FNError FNPatchMachOFile(const char *path, const FNPatchOptions *opts,
                         FNPatchResult *result) {
    if (!path || !opts) return FN_ERR_BAD_ARGS;
    FNBuffer input;
    FNError err = FNReadFile(path, &input);
    if (err != FN_OK) return err;

    FNBuffer thin;
    FNSlice slice;
    err = FNExtractArm64Slice(input.data, input.size, &thin, &slice);
    FNBufferFree(&input);
    if (err != FN_OK) return err;

    FNBuffer patched;
    err = FNPatchThinMachO(thin.data, thin.size, opts, &patched, result);
    FNBufferFree(&thin);
    if (err != FN_OK) return err;

    err = FNWriteFileAtomic(path, patched.data, patched.size);
    FNBufferFree(&patched);
    return err;
}

// ---------------------------------------------------------------------------
// Lookup
// ---------------------------------------------------------------------------

const FNImport *FNMachOFindImport(const FNMachO *m, const char *name) {
    if (!m || !name) return NULL;
    for (size_t i = 0; i < m->importCount; i++) {
        if (strcmp(m->imports[i].name, name) == 0) return &m->imports[i];
    }
    return NULL;
}

const FNDylib *FNMachODylibForOrdinal(const FNMachO *m, uint8_t ordinal) {
    if (!m || ordinal == 0 || ordinal > m->dylibCount) return NULL;
    return &m->dylibs[ordinal - 1];
}
