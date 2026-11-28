//
//  FNMachO.c
//  Fenestra
//
#include "FNMachO.h"
#include <string.h>
#include <stdio.h>

#if defined(FN_COMPAT_MACHO)
#include "fn_macho_compat.h"      // host-side unit tests (Linux) — see Fenestra/Tests
#else
#include <mach-o/loader.h>
#include <mach/machine.h>
#endif

#ifndef LC_BUILD_VERSION
#define LC_BUILD_VERSION 0x32
#endif
#ifndef LC_VERSION_MIN_IPHONEOS
#define LC_VERSION_MIN_IPHONEOS 0x25
#endif
#ifndef LC_VERSION_MIN_MACOSX
#define LC_VERSION_MIN_MACOSX 0x24
#endif
#define FN_PLATFORM_IOS   2
#define FN_MIN_IOS        0x000F0000u   // 15.0.0
#define FN_SDK_IOS        0x00110000u   // 17.0.0

// macOS-only frameworks that Fenestra ships a shim for: { original, shim framework }.
// Cocoa is an umbrella (AppKit + Foundation + CoreData); the AppKit shim re-exports Foundation,
// so Cocoa maps straight onto it.
static const char *const kShimmed[][2] = { {"AppKit", "AppKit"}, {"Cocoa", "AppKit"}, {NULL, NULL} };

static const char *shimFor(const char *fw) {
    for (int i = 0; kShimmed[i][0]; i++) if (strcmp(kShimmed[i][0], fw) == 0) return kShimmed[i][1];
    return NULL;
}

// macOS-only frameworks we do NOT shim yet — reported so the UI can explain a failure.
static const char *const kMissing[] = {
    "Carbon", "OpenGL", "GLUT", "Quartz", "ScreenSaver", "AddressBook",
    "PreferencePanes", "WebKitLegacy", "ApplicationServices", NULL
};

static int listContains(const char *const *list, const char *s) {
    for (; *list; list++) if (strcmp(*list, s) == 0) return 1;
    return 0;
}

// "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit" -> "AppKit"
static int frameworkNameFromPath(const char *path, char *out, size_t outSize) {
    static const char kPrefix[] = "/System/Library/Frameworks/";
    if (strncmp(path, kPrefix, sizeof(kPrefix) - 1) != 0) return 0;
    const char *p = path + sizeof(kPrefix) - 1;
    const char *dot = strstr(p, ".framework/");
    if (!dot) return 0;
    size_t n = (size_t)(dot - p);
    if (n == 0 || n >= outSize) return 0;
    memcpy(out, p, n);
    out[n] = 0;
    return 1;
}

static int isDylibCommand(uint32_t cmd) {
    return cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_REEXPORT_DYLIB ||
           cmd == LC_LAZY_LOAD_DYLIB || cmd == LC_LOAD_UPWARD_DYLIB;
}

int FNPatchThinMachO(void *header, const char *shimPrefix, FNPatchResult *result) {
    if (!header || !shimPrefix) return FN_ERR_BAD_ARGS;
    FNPatchResult dummy;
    if (!result) result = &dummy;
    memset(result, 0, sizeof(*result));

    struct mach_header_64 *mh = (struct mach_header_64 *)header;
    if (mh->magic != MH_MAGIC_64) return FN_ERR_BAD_MACHO;
    if (mh->cputype != CPU_TYPE_ARM64) return FN_ERR_NOT_ARM64;

    size_t prefixLen = strlen(shimPrefix);
    uint8_t *cur = (uint8_t *)header + sizeof(struct mach_header_64);
    uint8_t *end = cur + mh->sizeofcmds;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if ((size_t)(end - cur) < sizeof(struct load_command)) return FN_ERR_BAD_MACHO;
        struct load_command *lc = (struct load_command *)cur;
        if (lc->cmdsize < sizeof(struct load_command) || (lc->cmdsize & 3) ||
            (size_t)(end - cur) < lc->cmdsize) return FN_ERR_BAD_MACHO;

        if (lc->cmd == LC_BUILD_VERSION) {
            if (lc->cmdsize < sizeof(struct build_version_command)) return FN_ERR_BAD_MACHO;
            struct build_version_command *bv = (struct build_version_command *)lc;
            bv->platform = FN_PLATFORM_IOS;
            bv->minos = FN_MIN_IOS;
            bv->sdk = FN_SDK_IOS;
            result->platformPatched = 1;
        } else if (lc->cmd == LC_VERSION_MIN_MACOSX) {
            if (lc->cmdsize < sizeof(struct version_min_command)) return FN_ERR_BAD_MACHO;
            struct version_min_command *vm = (struct version_min_command *)lc;
            vm->cmd = LC_VERSION_MIN_IPHONEOS;
            vm->version = FN_MIN_IOS;
            vm->sdk = FN_SDK_IOS;
            result->platformPatched = 1;
        } else if (isDylibCommand(lc->cmd)) {
            if (lc->cmdsize < sizeof(struct dylib_command)) return FN_ERR_BAD_MACHO;
            struct dylib_command *dc = (struct dylib_command *)lc;
            uint32_t off = dc->dylib.name.offset;
            if (off < sizeof(struct dylib_command) || off >= lc->cmdsize) return FN_ERR_BAD_MACHO;
            char *name = (char *)lc + off;
            size_t cap = lc->cmdsize - off;
            if (memchr(name, 0, cap) == NULL) return FN_ERR_BAD_MACHO;

            char fw[64];
            if (frameworkNameFromPath(name, fw, sizeof(fw))) {
                const char *shim = shimFor(fw);
                if (shim) {
                    // "<prefix>/<shim>.framework/<shim>"
                    size_t need = prefixLen + 1 + strlen(shim) + sizeof(".framework/") - 1 + strlen(shim) + 1;
                    if (need > cap) return FN_ERR_NO_ROOM;
                    memset(name, 0, cap);
                    snprintf(name, cap, "%s/%s.framework/%s", shimPrefix, shim, shim);
                    result->depsRewritten++;
                } else if (listContains(kMissing, fw)) {
                    if (result->unresolvedCount++ == 0)
                        snprintf(result->firstUnresolved, sizeof(result->firstUnresolved), "%s", fw);
                }
            }
        }
        cur += lc->cmdsize;
    }
    return FN_OK;
}
