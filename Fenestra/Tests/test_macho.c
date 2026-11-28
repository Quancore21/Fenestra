// Host-side unit test (runs on Linux/macOS):
//   (from Fenestra/Tests) gcc -DFN_COMPAT_MACHO -I. -I../../LiveContainerSwiftUI/Fenestra ../../LiveContainerSwiftUI/Fenestra/FNMachO.c test_macho.c -o t && ./t
#include "FNMachO.h"
#include "fn_macho_compat.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint8_t buf[4096];
static size_t pos;

static void addDylib(uint32_t cmd, const char *name, size_t extraPad) {
    struct dylib_command *dc = (struct dylib_command *)(buf + pos);
    size_t len = strlen(name) + 1 + extraPad;
    size_t size = (sizeof(*dc) + len + 7) & ~7u;
    memset(dc, 0, size);
    dc->cmd = cmd; dc->cmdsize = (uint32_t)size; dc->dylib.name.offset = sizeof(*dc);
    memcpy((char *)dc + sizeof(*dc), name, strlen(name));
    pos += size;
}

int main(void) {
    struct mach_header_64 *mh = (struct mach_header_64 *)buf;
    mh->magic = MH_MAGIC_64; mh->cputype = CPU_TYPE_ARM64;
    pos = sizeof(*mh);
    size_t cmdsStart = pos;

    struct build_version_command *bv = (struct build_version_command *)(buf + pos);
    bv->cmd = 0x32; bv->cmdsize = sizeof(*bv); bv->platform = 1; bv->minos = 0x000B0000; bv->sdk = 0x000E0000;
    pos += sizeof(*bv);

    addDylib(LC_LOAD_DYLIB, "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", 0);
    addDylib(LC_LOAD_DYLIB, "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation", 0);
    addDylib(LC_LOAD_WEAK_DYLIB, "/System/Library/Frameworks/Cocoa.framework/Versions/A/Cocoa", 0);
    addDylib(LC_LOAD_DYLIB, "/System/Library/Frameworks/OpenGL.framework/Versions/A/OpenGL", 0);
    addDylib(LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib", 0);
    addDylib(LC_LOAD_DYLIB, "@rpath/libSDL2-2.0.0.dylib", 0);

    mh->ncmds = 6; mh->sizeofcmds = (uint32_t)(pos - cmdsStart);

    FNPatchResult r;
    int rc = FNPatchThinMachO(buf, "@loader_path/../../Frameworks", &r);
    assert(rc == FN_OK);
    assert(r.platformPatched == 1);
    assert(r.depsRewritten == 2);                 // AppKit + Cocoa
    assert(r.unresolvedCount == 1 && strcmp(r.firstUnresolved, "OpenGL") == 0);
    assert(bv->platform == 2 && bv->minos == 0x000F0000);

    // walk again and check strings
    uint8_t *cur = buf + cmdsStart; int seen = 0;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        struct load_command *lc = (struct load_command *)cur;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB) {
            const char *n = (char *)lc + ((struct dylib_command *)lc)->dylib.name.offset;
            if (strstr(n, "AppKit")) { assert(strcmp(n, "@loader_path/../../Frameworks/AppKit.framework/AppKit") == 0); seen++; }
            if (strstr(n, "Cocoa"))  { assert(strcmp(n, "@loader_path/../../Frameworks/AppKit.framework/AppKit") == 0); seen++; }
            if (strstr(n, "Foundation")) assert(strncmp(n, "/System/Library/Frameworks/Foundation", 36) == 0);
        }
        cur += lc->cmdsize;
    }
    assert(seen == 2);

    // legacy LC_VERSION_MIN_MACOSX -> IPHONEOS
    memset(buf, 0, sizeof(buf));
    mh->magic = MH_MAGIC_64; mh->cputype = CPU_TYPE_ARM64; mh->ncmds = 1; mh->sizeofcmds = sizeof(struct version_min_command);
    struct version_min_command *vm = (struct version_min_command *)(buf + sizeof(*mh));
    vm->cmd = 0x24; vm->cmdsize = sizeof(*vm); vm->version = 0x000A0F00;
    assert(FNPatchThinMachO(buf, "@loader_path/Frameworks", &r) == FN_OK);
    assert(vm->cmd == 0x25 && vm->version == 0x000F0000 && r.platformPatched == 1);

    // x86_64 slice must be rejected, garbage must not crash, too-long prefix must report NO_ROOM
    mh->cputype = 0x01000007;
    assert(FNPatchThinMachO(buf, "@loader_path", &r) == FN_ERR_NOT_ARM64);
    mh->cputype = CPU_TYPE_ARM64; mh->ncmds = 5;                        // runs past sizeofcmds
    assert(FNPatchThinMachO(buf, "@loader_path", &r) == FN_ERR_BAD_MACHO);
    mh->magic = 0; assert(FNPatchThinMachO(buf, "x", &r) == FN_ERR_BAD_MACHO);

    memset(buf, 0, sizeof(buf)); pos = sizeof(*mh);
    mh->magic = MH_MAGIC_64; mh->cputype = CPU_TYPE_ARM64;
    addDylib(LC_LOAD_DYLIB, "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", 0);
    mh->ncmds = 1; mh->sizeofcmds = (uint32_t)(pos - sizeof(*mh));
    char longPrefix[200]; memset(longPrefix, 'a', 150); longPrefix[150] = 0;
    assert(FNPatchThinMachO(buf, longPrefix, &r) == FN_ERR_NO_ROOM);

    puts("FNMachO: all tests passed");
    return 0;
}
