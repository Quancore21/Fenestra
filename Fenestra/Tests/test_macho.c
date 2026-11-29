//
//  test_macho.c
//  Fenestra
//
//  Host-side unit tests for the portable Mach-O analyser/patcher.
//
//  Build (from Fenestra/Tests):
//    cc -std=c11 -I../../LiveContainerSwiftUI/Fenestra \
//       ../../LiveContainerSwiftUI/Fenestra/FNMachO.c test_macho.c -o fn_test
//    ./fn_test
//
//  The test builds synthetic arm64 Mach-O files in memory; it does not need
//  the macOS SDK, Xcode or a device.
//

#include "FNMachO.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FILE_SIZE 8192
#define TEXT_OFF 1024
#define SYM_OFF 6144
#define STR_OFF 7000
#define FIXUP_OFF 4096
#define SIG_OFF 4608

typedef struct {
    uint8_t *buf;
    size_t size;
    size_t pos;
    uint32_t ncmds;
} TB;

static void tb_init(TB *b, uint8_t *storage, size_t size, int32_t cputype,
                    uint32_t filetype, uint32_t sectionOffset) {
    memset(storage, 0, size);
    b->buf = storage;
    b->size = size;
    b->pos = sizeof(fn_mach_header_64);
    b->ncmds = 0;

    fn_mach_header_64 *mh = (fn_mach_header_64 *)storage;
    mh->magic = FN_MH_MAGIC_64;
    mh->cputype = cputype;
    mh->cpusubtype = FN_CPU_SUBTYPE_ARM64_ALL;
    mh->filetype = filetype;

    fn_segment_command_64 *sc = (fn_segment_command_64 *)(storage + b->pos);
    sc->cmd = FN_LC_SEGMENT_64;
    sc->cmdsize = (uint32_t)(sizeof(*sc) + sizeof(fn_section_64));
    memcpy(sc->segname, "__TEXT", 6);
    sc->vmaddr = 0;
    sc->vmsize = size;
    sc->fileoff = 0;
    sc->filesize = size;
    sc->maxprot = 7;
    sc->initprot = 5;
    sc->nsects = 1;

    fn_section_64 *sect = (fn_section_64 *)((uint8_t *)sc + sizeof(*sc));
    memcpy(sect->sectname, "__text", 6);
    memcpy(sect->segname, "__TEXT", 6);
    sect->addr = sectionOffset;
    sect->size = 16;
    sect->offset = sectionOffset;
    sect->align = 2;
    sect->flags = FN_S_ATTR_PURE_INSTRUCTIONS | FN_S_ATTR_SOME_INSTRUCTIONS;

    b->pos += sc->cmdsize;
    b->ncmds++;
}

static void tb_end(TB *b) {
    fn_mach_header_64 *mh = (fn_mach_header_64 *)b->buf;
    mh->ncmds = b->ncmds;
    mh->sizeofcmds = (uint32_t)(b->pos - sizeof(*mh));
    assert(b->pos <= b->size);
}

static void tb_add_dylib(TB *b, uint32_t cmd, const char *name) {
    size_t len = strlen(name) + 1;
    uint32_t cmdsize = (uint32_t)((sizeof(fn_dylib_command) + len + 7u) & ~7u);
    assert(b->pos + cmdsize <= b->size);
    fn_dylib_command *dc = (fn_dylib_command *)(b->buf + b->pos);
    memset(dc, 0, cmdsize);
    dc->cmd = cmd;
    dc->cmdsize = cmdsize;
    dc->name = (uint32_t)sizeof(fn_dylib_command);
    dc->current_version = FNVersionMake(1, 0, 0);
    dc->compatibility_version = FNVersionMake(1, 0, 0);
    memcpy((uint8_t *)dc + sizeof(*dc), name, len);
    b->pos += cmdsize;
    b->ncmds++;
}

static void tb_add_rpath(TB *b, const char *path) {
    size_t len = strlen(path) + 1;
    uint32_t cmdsize = (uint32_t)((sizeof(fn_rpath_command) + len + 7u) & ~7u);
    assert(b->pos + cmdsize <= b->size);
    fn_rpath_command *rc = (fn_rpath_command *)(b->buf + b->pos);
    memset(rc, 0, cmdsize);
    rc->cmd = FN_LC_RPATH;
    rc->cmdsize = cmdsize;
    rc->path = (uint32_t)sizeof(fn_rpath_command);
    memcpy((uint8_t *)rc + sizeof(*rc), path, len);
    b->pos += cmdsize;
    b->ncmds++;
}

static void tb_add_build_version(TB *b, uint32_t platform, uint32_t minos, uint32_t sdk) {
    assert(b->pos + sizeof(fn_build_version_command) <= b->size);
    fn_build_version_command *bv = (fn_build_version_command *)(b->buf + b->pos);
    memset(bv, 0, sizeof(*bv));
    bv->cmd = FN_LC_BUILD_VERSION;
    bv->cmdsize = sizeof(*bv);
    bv->platform = platform;
    bv->minos = minos;
    bv->sdk = sdk;
    b->pos += sizeof(*bv);
    b->ncmds++;
}

static void tb_add_version_min(TB *b, uint32_t cmd, uint32_t version, uint32_t sdk) {
    assert(b->pos + sizeof(fn_version_min_command) <= b->size);
    fn_version_min_command *vm = (fn_version_min_command *)(b->buf + b->pos);
    memset(vm, 0, sizeof(*vm));
    vm->cmd = cmd;
    vm->cmdsize = sizeof(*vm);
    vm->version = version;
    vm->sdk = sdk;
    b->pos += sizeof(*vm);
    b->ncmds++;
}

static void tb_add_main(TB *b, uint64_t entryoff) {
    assert(b->pos + sizeof(fn_entry_point_command) <= b->size);
    fn_entry_point_command *ep = (fn_entry_point_command *)(b->buf + b->pos);
    memset(ep, 0, sizeof(*ep));
    ep->cmd = FN_LC_MAIN;
    ep->cmdsize = sizeof(*ep);
    ep->entryoff = entryoff;
    b->pos += sizeof(*ep);
    b->ncmds++;
}

static void tb_add_uuid(TB *b) {
    assert(b->pos + sizeof(fn_uuid_command) <= b->size);
    fn_uuid_command *uc = (fn_uuid_command *)(b->buf + b->pos);
    memset(uc, 0, sizeof(*uc));
    uc->cmd = FN_LC_UUID;
    uc->cmdsize = sizeof(*uc);
    for (int i = 0; i < 16; i++) uc->uuid[i] = (uint8_t)(i * 17 + 1);
    b->pos += sizeof(*uc);
    b->ncmds++;
}

static void tb_add_source_version(TB *b) {
    assert(b->pos + sizeof(fn_source_version_command) <= b->size);
    fn_source_version_command *sv = (fn_source_version_command *)(b->buf + b->pos);
    memset(sv, 0, sizeof(*sv));
    sv->cmd = FN_LC_SOURCE_VERSION;
    sv->cmdsize = sizeof(*sv);
    sv->version = 0x1234;
    b->pos += sizeof(*sv);
    b->ncmds++;
}

static void tb_add_raw_command(TB *b, uint32_t cmd, uint32_t cmdsize) {
    assert(cmdsize >= sizeof(fn_load_command));
    assert(b->pos + cmdsize <= b->size);
    fn_load_command *lc = (fn_load_command *)(b->buf + b->pos);
    memset(lc, 0, cmdsize);
    lc->cmd = cmd;
    lc->cmdsize = cmdsize;
    b->pos += cmdsize;
    b->ncmds++;
}

static void tb_add_symtab(TB *b, uint32_t symoff, uint32_t nsyms,
                          uint32_t stroff, uint32_t strsize) {
    assert(b->pos + sizeof(fn_symtab_command) <= b->size);
    fn_symtab_command *st = (fn_symtab_command *)(b->buf + b->pos);
    memset(st, 0, sizeof(*st));
    st->cmd = FN_LC_SYMTAB;
    st->cmdsize = sizeof(*st);
    st->symoff = symoff;
    st->nsyms = nsyms;
    st->stroff = stroff;
    st->strsize = strsize;
    b->pos += sizeof(*st);
    b->ncmds++;
}

static void tb_add_code_signature(TB *b, uint32_t off, uint32_t size) {
    assert(b->pos + sizeof(fn_code_signature_command) <= b->size);
    fn_code_signature_command *cs = (fn_code_signature_command *)(b->buf + b->pos);
    memset(cs, 0, sizeof(*cs));
    cs->cmd = FN_LC_CODE_SIGNATURE;
    cs->cmdsize = sizeof(*cs);
    cs->offset = off;
    cs->size = size;
    b->pos += sizeof(*cs);
    b->ncmds++;
}

static void tb_add_encryption(TB *b, uint32_t cryptid) {
    assert(b->pos + sizeof(fn_encryption_info_command_64) <= b->size);
    fn_encryption_info_command_64 *ei =
        (fn_encryption_info_command_64 *)(b->buf + b->pos);
    memset(ei, 0, sizeof(*ei));
    ei->cmd = FN_LC_ENCRYPTION_INFO_64;
    ei->cmdsize = sizeof(*ei);
    ei->cryptid = cryptid;
    b->pos += sizeof(*ei);
    b->ncmds++;
}

static void tb_add_chained_fixups(TB *b, uint32_t dataoff, uint32_t datasize) {
    assert(b->pos + sizeof(fn_linkedit_data_command) <= b->size);
    fn_linkedit_data_command *ld = (fn_linkedit_data_command *)(b->buf + b->pos);
    memset(ld, 0, sizeof(*ld));
    ld->cmd = FN_LC_DYLD_CHAINED_FIXUPS;
    ld->cmdsize = sizeof(*ld);
    ld->dataoff = dataoff;
    ld->datasize = datasize;
    b->pos += sizeof(*ld);
    b->ncmds++;
}

// Writes three symbols: one export and two imports.  Returns the string size.
static uint32_t tb_write_symbols(TB *b) {
    fn_nlist_64 *syms = (fn_nlist_64 *)(b->buf + SYM_OFF);
    char *strs = (char *)(b->buf + STR_OFF);
    size_t cursor = 0;
    memset(syms, 0, 3 * sizeof(fn_nlist_64));
    memset(strs, 0, 512);

    strs[cursor++] = 0;
    size_t mainOff = cursor;
    memcpy(strs + cursor, "_main", 6); cursor += 6;
    size_t msgOff = cursor;
    memcpy(strs + cursor, "_objc_msgSend", 14); cursor += 14;
    size_t nsappOff = cursor;
    memcpy(strs + cursor, "_NSApplicationMain", 19); cursor += 19;

    syms[0].n_strx = (uint32_t)mainOff;
    syms[0].n_type = FN_N_SECT | FN_N_EXT;
    syms[0].n_sect = 1;
    syms[0].n_value = TEXT_OFF;

    syms[1].n_strx = (uint32_t)msgOff;
    syms[1].n_type = FN_N_UNDF | FN_N_EXT;
    syms[1].n_desc = FN_SET_LIBRARY_ORDINAL(0x0040u, 2); // weak, ordinal 2
    syms[1].n_value = 0;

    syms[2].n_strx = (uint32_t)nsappOff;
    syms[2].n_type = FN_N_UNDF | FN_N_EXT;
    syms[2].n_desc = FN_SET_LIBRARY_ORDINAL(0, 1);
    syms[2].n_value = 0;

    return (uint32_t)cursor;
}

static void tb_write_chained_fixups(TB *b) {
    uint8_t *base = b->buf + FIXUP_OFF;
    memset(base, 0, 512);
    fn_dyld_chained_fixups_header *h = (fn_dyld_chained_fixups_header *)base;
    h->fixups_version = 0;
    h->starts_offset = 0;
    h->imports_offset = (uint32_t)sizeof(*h);
    h->symbols_offset = (uint32_t)(sizeof(*h) + 2 * 4);
    h->imports_count = 2;
    h->imports_format = 1;
    h->symbols_format = 0;

    char *symbols = (char *)(base + h->symbols_offset);
    size_t cursor = 0;
    size_t msgOff = cursor;
    memcpy(symbols + cursor, "_objc_msgSend", 14); cursor += 14;
    size_t nsappOff = cursor;
    memcpy(symbols + cursor, "_NSApplicationMain", 19); cursor += 19;

    uint32_t *imports = (uint32_t *)(base + h->imports_offset);
    imports[0] = ((uint32_t)msgOff << 9) | (1u << 8) | 2u;
    imports[1] = ((uint32_t)nsappOff << 9) | 1u;
}

static const FNDylib *find_dylib(const FNMachO *m, const char *name) {
    for (size_t i = 0; i < m->dylibCount; i++) {
        if (strcmp(m->dylibs[i].path, name) == 0) return &m->dylibs[i];
    }
    return NULL;
}

static bool has_rpath(const FNMachO *m, const char *path) {
    for (size_t i = 0; i < m->rpathCount; i++) {
        if (strcmp(m->rpaths[i].path, path) == 0) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------

static void test_paths(void) {
    char out[FN_MAX_PATH];

    assert(FNPathNormalize("/a//b/../c", out, sizeof(out)));
    assert(strcmp(out, "/a/c") == 0);
    assert(FNPathNormalize("a/./b", out, sizeof(out)));
    assert(strcmp(out, "a/b") == 0);
    assert(FNPathNormalize("/../a", out, sizeof(out)));
    assert(strcmp(out, "/a") == 0);

    assert(FNPathRelative("/a/b", "/a/c/d", out, sizeof(out)));
    assert(strcmp(out, "../c/d") == 0);
    assert(FNPathRelative("/a/b", "/a/b/c", out, sizeof(out)));
    assert(strcmp(out, "c") == 0);

    char fw[FN_MAX_NAME];
    assert(FNFrameworkNameFromPath(
        "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
        fw, sizeof(fw)));
    assert(strcmp(fw, "AppKit") == 0);
    assert(FNFrameworkNameFromPath("/System/Library/Frameworks/AppKit.framework",
                                   fw, sizeof(fw)));
    assert(strcmp(fw, "AppKit") == 0);
    assert(!FNFrameworkNameFromPath("/usr/lib/libz.1.dylib", fw, sizeof(fw)));

    FNBasename("/usr/lib/libz.1.dylib", out, sizeof(out));
    assert(strcmp(out, "libz.1.dylib") == 0);

    const char *rpaths[] = { "@loader_path/../Frameworks" };
    assert(FNResolveDyldPath("@rpath/Foo.framework/Foo",
                             "/app/Contents/MacOS", "/app/Contents/MacOS",
                             rpaths, 1, out, sizeof(out)));
    assert(strcmp(out, "/app/Contents/Frameworks/Foo.framework/Foo") == 0);

    assert(FNResolveDyldPath("@executable_path/libx.dylib",
                             "/ignored", "/app/Contents/MacOS",
                             NULL, 0, out, sizeof(out)));
    assert(strcmp(out, "/app/Contents/MacOS/libx.dylib") == 0);

    puts("  paths: ok");
}

static void build_full_app(uint8_t *storage, size_t size, uint32_t sectionOffset) {
    TB b;
    tb_init(&b, storage, size, FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, sectionOffset);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB,
                 "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit");
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB,
                 "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation");
    tb_add_dylib(&b, FN_LC_LOAD_WEAK_DYLIB,
                 "/System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa");
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB,
                 "/System/Library/Frameworks/OpenGL.framework/Versions/A/OpenGL");
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB, "@rpath/libSDL2-2.0.0.dylib");
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib");
    tb_add_rpath(&b, "/Users/dev/MyApp.app/Contents/Frameworks");
    tb_add_main(&b, TEXT_OFF);
    tb_add_source_version(&b);
    tb_add_uuid(&b);
    tb_add_symtab(&b, SYM_OFF, 3, STR_OFF, tb_write_symbols(&b));
    tb_end(&b);
}

static void test_analyze_and_patch(void) {
    uint8_t storage[FILE_SIZE];
    build_full_app(storage, sizeof(storage), TEXT_OFF);

    FNMachO m;
    assert(FNMachOAnalyze(storage, sizeof(storage), &m) == FN_OK);
    assert(!m.isFat);
    assert(m.is64);
    assert(m.cputype == FN_CPU_TYPE_ARM64);
    assert(m.filetype == FN_MH_EXECUTE);
    assert(m.platform.hasBuildVersion);
    assert(m.platform.platform == FN_PLATFORM_MACOS);
    assert(m.platform.minos == FNVersionMake(11, 0, 0));
    assert(m.dylibCount == 6);
    assert(m.rpathCount == 1);
    assert(m.hasMain && m.entryoff == TEXT_OFF);
    assert(m.hasCodeSignature == false);
    assert(m.importCount == 2);
    assert(m.exportCount == 1);
    assert(m.importsAvailable);
    assert(FNMachOFindImport(&m, "_objc_msgSend") != NULL);
    assert(FNMachOFindImport(&m, "_NSApplicationMain") != NULL);
    const FNDylib *ord = FNMachODylibForOrdinal(&m, 2);
    assert(ord && strstr(ord->path, "Foundation") != NULL);
    assert(m.paddingBytes == TEXT_OFF - m.loadCommandsEnd);
    assert(m.paddingBytes > 0);
    FNMachOFree(&m);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    opts.minOS = FNVersionMake(15, 0, 0);
    opts.sdk = FNVersionMake(17, 0, 0);

    FNRewrite rewrites[5] = {
        { "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
          "@rpath/AppKit.framework/AppKit", false },
        { "/System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa",
          "@rpath/AppKit.framework/AppKit", true },
        { "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation",
          "/System/Library/Frameworks/Foundation.framework/Foundation", false },
        { "@rpath/libSDL2-2.0.0.dylib", "@rpath/libSDL2.dylib", false },
        { "/Users/dev/MyApp.app/Contents/Frameworks",
          "@loader_path/../Frameworks", false },
    };
    opts.rewrites = rewrites;
    opts.rewriteCount = 5;
    const char *unresolved[] = { "OpenGL" };
    opts.unresolvedFrameworks = unresolved;
    opts.unresolvedCount = 1;
    const char *addRPaths[] = { "@executable_path/Frameworks" };
    opts.addRPaths = addRPaths;
    opts.addRPathCount = 1;

    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result) == FN_OK);
    assert(result.platformPatched == 1);
    assert(result.depsRewritten == 4);
    assert(result.depsWeakLinked == 1); // OpenGL converted; Cocoa was already weak
    assert(result.unresolvedCount == 1);
    assert(strcmp(result.firstUnresolved, "OpenGL") == 0);
    assert(result.rpathsRewritten == 1);
    assert(result.rpathsAdded == 1);
    assert(!result.needsGrowth);
    assert(out.size == sizeof(storage));

    // The input buffer must not be modified.
    FNMachO orig;
    assert(FNMachOAnalyze(storage, sizeof(storage), &orig) == FN_OK);
    assert(orig.platform.platform == FN_PLATFORM_MACOS);
    assert(find_dylib(&orig, "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"));
    FNMachOFree(&orig);

    FNMachO patched;
    FNError analyzeErr = FNMachOAnalyze(out.data, out.size, &patched);
    if (analyzeErr != FN_OK) {
        fprintf(stderr, "patched analysis failed: %s (%d)\n",
                FNErrorString(analyzeErr), (int)analyzeErr);
    }
    assert(analyzeErr == FN_OK);
    assert(patched.platform.platform == FN_PLATFORM_IOS);
    assert(patched.platform.minos == FNVersionMake(15, 0, 0));
    assert(patched.platform.sdk == FNVersionMake(17, 0, 0));
    assert(patched.dylibCount == 6);
    assert(find_dylib(&patched, "@rpath/AppKit.framework/AppKit") != NULL);
    assert(find_dylib(&patched,
        "/System/Library/Frameworks/Foundation.framework/Foundation") != NULL);
    assert(find_dylib(&patched, "@rpath/libSDL2.dylib") != NULL);
    assert(find_dylib(&patched, "/usr/lib/libSystem.B.dylib") != NULL);

    const FNDylib *openGL = find_dylib(&patched,
        "/System/Library/Frameworks/OpenGL.framework/Versions/A/OpenGL");
    assert(openGL && openGL->cmd == FN_LC_LOAD_WEAK_DYLIB);
    const FNDylib *cocoa = find_dylib(&patched, "@rpath/AppKit.framework/AppKit");
    assert(cocoa);

    assert(has_rpath(&patched, "@loader_path/../Frameworks"));
    assert(has_rpath(&patched, "@executable_path/Frameworks"));
    assert(patched.importCount == 2);
    assert(patched.exportCount == 1);
    assert(FNMachOFindImport(&patched, "_objc_msgSend") != NULL);
    assert(patched.hasMain && patched.entryoff == TEXT_OFF);
    assert(patched.paddingBytes > 0);
    FNMachOFree(&patched);

    FNBufferFree(&out);
    puts("  analyze + patch: ok");
}

static void test_prefix_rewrite(void) {
    uint8_t storage[FILE_SIZE];
    build_full_app(storage, sizeof(storage), TEXT_OFF);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNRewrite rw = { "/System/Library/Frameworks/", "@rpath/", false };
    opts.rewrites = &rw;
    opts.rewriteCount = 1;
    opts.weakUnresolved = false;
    opts.patchPlatform = false;
    opts.dropOptionalCommands = false;

    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result) == FN_OK);
    assert(result.depsRewritten == 4);

    FNMachO m;
    assert(FNMachOAnalyze(out.data, out.size, &m) == FN_OK);
    assert(find_dylib(&m, "@rpath/AppKit.framework/Versions/C/AppKit"));
    assert(find_dylib(&m, "@rpath/Cocoa.framework/Versions/A/Cocoa"));
    assert(find_dylib(&m, "@rpath/Foundation.framework/Versions/C/Foundation"));
    assert(find_dylib(&m, "@rpath/OpenGL.framework/Versions/A/OpenGL"));
    FNMachOFree(&m);
    FNBufferFree(&out);
    puts("  prefix rewrite: ok");
}

static void test_no_room(void) {
    uint8_t storage[FILE_SIZE];
    TB b;
    tb_init(&b, storage, sizeof(storage), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, 0);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB,
                 "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit");
    tb_end(&b);

    char longPath[400];
    memset(longPath, 'x', sizeof(longPath));
    longPath[sizeof(longPath) - 1] = 0;

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNRewrite rw = { "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
                     "", false };
    strcpy(rw.to, longPath);
    opts.rewrites = &rw;
    opts.rewriteCount = 1;

    FNBuffer out;
    FNPatchResult result;
    FNError err = FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result);
    assert(err == FN_ERR_NO_ROOM);
    assert(result.needsGrowth);
    assert(result.bytesOverflow > 0);
    assert(out.data == NULL);
    puts("  no-room handling: ok");
}

static void write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

static void test_fat_and_file_io(void) {
    uint8_t arm[FILE_SIZE];
    uint8_t x86[FILE_SIZE];
    build_full_app(arm, sizeof(arm), TEXT_OFF);
    TB b;
    tb_init(&b, x86, sizeof(x86), FN_CPU_TYPE_X86_64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_end(&b);

    uint8_t fat[0x6000];
    memset(fat, 0, sizeof(fat));
    write_be32(fat, FN_FAT_MAGIC);
    write_be32(fat + 4, 2);
    // arm64 at 0x1000
    write_be32(fat + 8, (uint32_t)FN_CPU_TYPE_ARM64);
    write_be32(fat + 12, 0);
    write_be32(fat + 16, 0x1000);
    write_be32(fat + 20, FILE_SIZE);
    write_be32(fat + 24, 12);
    // x86_64 at 0x3000
    write_be32(fat + 28, (uint32_t)FN_CPU_TYPE_X86_64);
    write_be32(fat + 32, 3);
    write_be32(fat + 36, 0x3000);
    write_be32(fat + 40, FILE_SIZE);
    write_be32(fat + 44, 12);
    memcpy(fat + 0x1000, arm, FILE_SIZE);
    memcpy(fat + 0x3000, x86, FILE_SIZE);

    FNMachO m;
    assert(FNMachOAnalyze(fat, sizeof(fat), &m) == FN_OK);
    assert(m.isFat);
    assert(m.sliceCount == 2);
    assert(m.cputype == FN_CPU_TYPE_ARM64);
    assert(m.sliceOffset == 0x1000);
    assert(m.platform.platform == FN_PLATFORM_MACOS);
    FNMachOFree(&m);

    FNBuffer thin;
    FNSlice chosen;
    assert(FNExtractArm64Slice(fat, sizeof(fat), &thin, &chosen) == FN_OK);
    assert(thin.size == FILE_SIZE);
    if (memcmp(thin.data, arm, FILE_SIZE) != 0) {
        for (size_t i = 0; i < FILE_SIZE; i++) {
            if (thin.data[i] != arm[i]) {
                fprintf(stderr, "slice mismatch at %zu: %02x != %02x\n",
                        i, thin.data[i], arm[i]);
                break;
            }
        }
    }
    assert(memcmp(thin.data, arm, FILE_SIZE) == 0);
    assert(chosen.cputype == FN_CPU_TYPE_ARM64);
    FNBufferFree(&thin);

    // Patch a fat file on disk: the result must be a thin arm64 Mach-O.
    const char *tmp = "fn_test_fat.bin";
    assert(FNWriteFileAtomic(tmp, fat, sizeof(fat)) == FN_OK);
    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNPatchResult result;
    assert(FNPatchMachOFile(tmp, &opts, &result) == FN_OK);
    assert(result.platformPatched == 1);

    FNBuffer readBack;
    assert(FNReadFile(tmp, &readBack) == FN_OK);
    FNMachO patched;
    assert(FNMachOAnalyze(readBack.data, readBack.size, &patched) == FN_OK);
    assert(!patched.isFat);
    assert(patched.cputype == FN_CPU_TYPE_ARM64);
    assert(patched.platform.platform == FN_PLATFORM_IOS);
    FNMachOFree(&patched);
    FNBufferFree(&readBack);
    remove(tmp);

    // An x86_64-only thin binary is rejected.
    assert(FNMachOAnalyze(x86, sizeof(x86), &m) == FN_ERR_NOT_ARM64);
    puts("  fat thinning + file I/O: ok");
}

static void test_chained_fixups(void) {
    uint8_t storage[FILE_SIZE];
    TB b;
    tb_init(&b, storage, sizeof(storage), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(12, 0, 0), FNVersionMake(13, 0, 0));
    tb_add_chained_fixups(&b, FIXUP_OFF, 512);
    tb_write_chained_fixups(&b);
    tb_end(&b);

    FNMachO m;
    assert(FNMachOAnalyze(storage, sizeof(storage), &m) == FN_OK);
    assert(m.importsFromChainedFixups);
    assert(m.importCount == 2);
    const FNImport *imp = FNMachOFindImport(&m, "_objc_msgSend");
    assert(imp && imp->ordinal == 2 && imp->weak == 1);
    const FNImport *imp2 = FNMachOFindImport(&m, "_NSApplicationMain");
    assert(imp2 && imp2->ordinal == 1 && imp2->weak == 0);
    FNMachOFree(&m);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result) == FN_OK);
    assert(FNMachOAnalyze(out.data, out.size, &m) == FN_OK);
    assert(m.importCount == 2);
    FNMachOFree(&m);
    FNBufferFree(&out);
    puts("  chained fixups: ok");
}

static void test_version_min_and_encryption(void) {
    uint8_t storage[FILE_SIZE];
    TB b;
    tb_init(&b, storage, sizeof(storage), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_version_min(&b, FN_LC_VERSION_MIN_MACOSX,
                       FNVersionMake(10, 15, 0), FNVersionMake(11, 0, 0));
    tb_add_dylib(&b, FN_LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib");
    tb_end(&b);

    FNMachO m;
    assert(FNMachOAnalyze(storage, sizeof(storage), &m) == FN_OK);
    assert(m.platform.hasVersionMin);
    assert(m.platform.versionMinCmd == FN_LC_VERSION_MIN_MACOSX);
    assert(m.platform.platform == FN_PLATFORM_MACOS);
    FNMachOFree(&m);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result) == FN_OK);
    assert(result.platformPatched == 1);
    assert(FNMachOAnalyze(out.data, out.size, &m) == FN_OK);
    assert(m.platform.versionMinCmd == FN_LC_VERSION_MIN_IPHONEOS);
    assert(m.platform.versionMinVersion == FNVersionMake(15, 0, 0));
    FNMachOFree(&m);
    FNBufferFree(&out);

    // Encrypted binaries must be rejected.
    uint8_t encStorage[FILE_SIZE];
    TB eb;
    tb_init(&eb, encStorage, sizeof(encStorage), FN_CPU_TYPE_ARM64,
            FN_MH_EXECUTE, TEXT_OFF);
    tb_add_build_version(&eb, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_add_encryption(&eb, 1);
    tb_end(&eb);
    assert(FNMachOAnalyze(encStorage, sizeof(encStorage), &m) == FN_OK);
    assert(m.isEncrypted && m.cryptid == 1);
    FNMachOFree(&m);
    assert(FNPatchThinMachO(encStorage, sizeof(encStorage), &opts, &out, &result)
           == FN_ERR_ENCRYPTED);
    puts("  version-min + encryption: ok");
}

static void test_strip_signature(void) {
    uint8_t storage[FILE_SIZE];
    TB b;
    tb_init(&b, storage, sizeof(storage), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_add_code_signature(&b, SIG_OFF, 64);
    tb_end(&b);

    FNMachO m;
    assert(FNMachOAnalyze(storage, sizeof(storage), &m) == FN_OK);
    assert(m.hasCodeSignature);
    assert(m.codeSignatureOffset == SIG_OFF);
    assert(m.codeSignatureSize == 64);
    FNMachOFree(&m);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    opts.stripCodeSignature = true;
    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(storage, sizeof(storage), &opts, &out, &result) == FN_OK);
    assert(result.commandsDropped >= 1);
    assert(FNMachOAnalyze(out.data, out.size, &m) == FN_OK);
    assert(!m.hasCodeSignature);
    FNMachOFree(&m);
    FNBufferFree(&out);
    puts("  signature stripping: ok");
}

static void test_bad_inputs(void) {
    FNMachO m;
    assert(FNMachOAnalyze(NULL, 0, &m) == FN_ERR_BAD_ARGS);

    uint8_t tiny[4] = { 0 };
    assert(FNMachOAnalyze(tiny, sizeof(tiny), &m) == FN_ERR_BAD_ARGS);

    uint8_t m32[64];
    memset(m32, 0, sizeof(m32));
    m32[0] = 0xce; m32[1] = 0xfa; m32[2] = 0xed; m32[3] = 0xfe; // MH_CIGAM (32-bit)
    assert(FNMachOAnalyze(m32, sizeof(m32), &m) == FN_ERR_UNSUPPORTED);

    uint8_t bad[FILE_SIZE];
    TB b;
    tb_init(&b, bad, sizeof(bad), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_build_version(&b, FN_PLATFORM_MACOS,
                         FNVersionMake(11, 0, 0), FNVersionMake(12, 0, 0));
    tb_end(&b);
    fn_mach_header_64 *mh = (fn_mach_header_64 *)bad;
    mh->sizeofcmds = 4; // too small for the command
    assert(FNMachOAnalyze(bad, sizeof(bad), &m) == FN_ERR_BAD_MACHO);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    FNBuffer out;
    FNPatchResult result;
    assert(FNPatchThinMachO(NULL, 0, &opts, &out, &result) == FN_ERR_BAD_ARGS);

    puts("  bad inputs: ok");
}

static void test_optional_commands_dropped(void) {
    uint8_t storage[FILE_SIZE];
    TB b;
    tb_init(&b, storage, sizeof(storage), FN_CPU_TYPE_ARM64, FN_MH_EXECUTE, TEXT_OFF);
    tb_add_main(&b, TEXT_OFF);
    tb_add_raw_command(&b, FN_LC_LOAD_DYLINKER, 24);
    tb_add_raw_command(&b, FN_LC_UNIXTHREAD, 24);
    tb_add_source_version(&b);
    tb_end(&b);

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    assert(opts.dropOptionalCommands);
    FNBuffer out;
    FNPatchResult result;
    FNError err = FNPatchThinMachO(storage, b.pos, &opts, &out, &result);
    assert(err == FN_OK);
    assert(result.commandsDropped == 3);

    FNMachO m;
    assert(FNMachOAnalyze(out.data, out.size, &m) == FN_OK);
    assert(m.hasMain);
    assert(!m.hasUnixThread);
    assert(m.ncmds > 0);
    FNMachOFree(&m);
    FNBufferFree(&out);

    puts("  optional commands dropped: ok");
}

int main(void) {
    puts("FNMachO host tests");
    test_paths();
    test_analyze_and_patch();
    test_prefix_rewrite();
    test_no_room();
    test_fat_and_file_io();
    test_chained_fixups();
    test_version_min_and_encryption();
    test_strip_signature();
    test_optional_commands_dropped();
    test_bad_inputs();
    puts("FNMachO: all tests passed");
    return 0;
}
