//
//  FNMachO.h
//  Fenestra — retargets a macOS arm64 Mach-O slice so iOS dyld accepts it.
//
//  Changes only load commands (never code):
//    * LC_BUILD_VERSION platform macOS -> iOS (LC_VERSION_MIN_MACOSX -> _IPHONEOS)
//    * LC_LOAD_DYLIB-style deps on macOS-only frameworks (AppKit, Cocoa, ...)
//      are rewritten to Fenestra shim frameworks inside the app bundle.
//
#ifndef FNMachO_h
#define FNMachO_h

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FN_OK                 0
#define FN_ERR_BAD_MACHO     -1   // not a thin 64-bit Mach-O / truncated load commands
#define FN_ERR_NOT_ARM64     -2   // slice is not arm64 (e.g. x86_64 slice of a fat file)
#define FN_ERR_NO_ROOM       -3   // rewritten dependency path does not fit its load command
#define FN_ERR_BAD_ARGS      -4

typedef struct {
    int platformPatched;          // 1 if a platform/version command was retargeted
    int depsRewritten;            // number of dependencies redirected to shims
    int unresolvedCount;          // deps on macOS-only frameworks we have no shim for
    char firstUnresolved[128];    // name of the first such dependency (diagnostics)
} FNPatchResult;

// `header` points at a thin mach_header_64 (only the load commands are touched).
// `shimPrefix` is the dyld path of the directory holding the shim frameworks,
// e.g. "@loader_path/../../Frameworks". Must not end with '/'.
int FNPatchThinMachO(void *header, const char *shimPrefix, FNPatchResult *result);

#ifdef __cplusplus
}
#endif
#endif
