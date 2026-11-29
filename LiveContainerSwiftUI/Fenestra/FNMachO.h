//
//  FNMachO.h
//  Fenestra
//
//  Portable Mach-O analysis and rewriting library.
//
//  This replaces the original prototype that only flipped LC_BUILD_VERSION and
//  two framework names.  The new core:
//    * parses thin and fat Mach-O files without the macOS SDK;
//    * understands all load commands that matter for dyld;
//    * analyses dependencies, rpaths, install names, imports and exports;
//    * rewrites dependency paths and platform commands in place when the
//      existing __TEXT padding is large enough;
//    * refuses to silently corrupt a binary when it is not.
//
//  The library has no Foundation/UIKit dependency and is unit-tested on the
//  host (see Fenestra/Tests).
//

#ifndef FN_MACHO_H
#define FN_MACHO_H

#include "FNCompat.h"
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FN_MAX_PATH 1024
#define FN_MAX_NAME 256

typedef enum {
    FN_OK = 0,
    FN_ERR_BAD_ARGS = -1,
    FN_ERR_BAD_MACHO = -2,
    FN_ERR_NOT_ARM64 = -3,
    FN_ERR_TRUNCATED = -4,
    FN_ERR_UNSUPPORTED = -5,
    FN_ERR_NO_ROOM = -6,
    FN_ERR_IO = -7,
    FN_ERR_ENCRYPTED = -8,
    FN_ERR_BAD_LAYOUT = -9,
    FN_ERR_TOO_LARGE = -10,
    FN_ERR_NO_MEMORY = -11,
} FNError;

const char *FNErrorString(FNError err);

typedef struct {
    uint8_t *data;
    size_t size;
    size_t capacity;
} FNBuffer;

void FNBufferInit(FNBuffer *buf);
void FNBufferFree(FNBuffer *buf);
FNError FNBufferAppend(FNBuffer *buf, const void *data, size_t size);
FNError FNBufferAppendZeros(FNBuffer *buf, size_t size);

typedef struct {
    int32_t cputype;
    int32_t cpusubtype;
    uint64_t offset;
    uint64_t size;
    uint32_t align;
} FNSlice;

typedef struct {
    char name[32];
    uint64_t vmaddr;
    uint64_t vmsize;
    uint64_t fileoff;
    uint64_t filesize;
    uint32_t maxprot;
    uint32_t initprot;
    uint32_t nsects;
    uint32_t flags;
} FNSegment;

typedef struct {
    char path[FN_MAX_PATH];
    uint32_t cmd;
    uint32_t timestamp;
    uint32_t current_version;
    uint32_t compatibility_version;
} FNDylib;

typedef struct {
    char path[FN_MAX_PATH];
} FNRPath;

typedef struct {
    char name[FN_MAX_PATH];
    uint8_t ordinal;
    uint8_t weak;
} FNImport;

typedef struct {
    char name[FN_MAX_PATH];
} FNExport;

typedef struct {
    bool hasBuildVersion;
    bool hasVersionMin;
    uint32_t platform;
    uint32_t minos;
    uint32_t sdk;
    uint32_t versionMinCmd;
    uint32_t versionMinVersion;
    uint32_t versionMinSdk;
} FNPlatform;

typedef struct {
    // File-level information.
    bool isFat;
    bool is64;
    bool isLittleEndian;
    uint32_t filetype;
    int32_t cputype;
    int32_t cpusubtype;
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint32_t flags;
    uint64_t fileSize;
    uint64_t headerSize;
    uint64_t loadCommandsEnd;
    uint64_t loadCommandsLimit;
    uint64_t paddingBytes;
    uint64_t sliceOffset;
    uint64_t sliceSize;

    size_t sliceCount;
    FNSlice *slices;

    FNPlatform platform;
    bool isEncrypted;
    uint32_t cryptid;
    bool hasCodeSignature;
    uint32_t codeSignatureOffset;
    uint32_t codeSignatureSize;
    bool hasMain;
    uint64_t entryoff;
    bool hasUnixThread;
    uint64_t unixThreadEntry;
    char installName[FN_MAX_PATH];
    char uuid[40];

    size_t dylibCount;
    FNDylib *dylibs;
    size_t rpathCount;
    FNRPath *rpaths;
    size_t segmentCount;
    FNSegment *segments;

    size_t importCount;
    FNImport *imports;
    size_t exportCount;
    FNExport *exports;
    bool importsFromChainedFixups;
    bool importsAvailable;

    // The buffer this analysis points into.  Not owned.
    const uint8_t *data;
    size_t size;
} FNMachO;

void FNMachOInit(FNMachO *m);
void FNMachOFree(FNMachO *m);

/// Analyse a thin or fat Mach-O.  For a fat file the preferred arm64 slice is
/// analysed; `sliceCount`/`slices` describe all slices.
FNError FNMachOAnalyze(const void *data, size_t size, FNMachO *out);

/// Convenience: read a file and analyse it.  `owned` receives the file bytes.
FNError FNMachOAnalyzeFile(const char *path, FNMachO *out, FNBuffer *owned);

/// Extract the preferred arm64 slice as a thin Mach-O.  For a thin arm64 file
/// this copies the input.  Returns FN_ERR_NOT_ARM64 when no arm64 slice exists.
FNError FNExtractArm64Slice(const void *data, size_t size, FNBuffer *out, FNSlice *chosen);

/// Read/write helpers (atomic write: temp file + rename).
FNError FNReadFile(const char *path, FNBuffer *out);
FNError FNWriteFileAtomic(const char *path, const void *data, size_t size);

typedef struct {
    char from[FN_MAX_PATH];
    char to[FN_MAX_PATH];
    bool weak;              // turn LC_LOAD_DYLIB into LC_LOAD_WEAK_DYLIB
} FNRewrite;

typedef struct {
    bool patchPlatform;
    uint32_t minOS;
    uint32_t sdk;

    // Remove LC_CODE_SIGNATURE.  Usually false: ZSign replaces the signature
    // and expects the command to exist.
    bool stripCodeSignature;

    // Drop linker-only commands (LC_SOURCE_VERSION, LC_LINKER_OPTION,
    // LC_LINKER_OPTIMIZATION_HINT, LC_DYLIB_CODE_SIGN_DRS) if the new load
    // commands do not fit.  They are not needed by dyld at runtime.
    bool dropOptionalCommands;

    // Convert dependencies named in `unresolvedFrameworks` to weak imports.
    bool weakUnresolved;
    const char *const *unresolvedFrameworks;
    size_t unresolvedCount;

    // Add these LC_RPATH entries if not already present.
    const char *const *addRPaths;
    size_t addRPathCount;

    // Rewrite LC_ID_DYLIB.
    bool rewriteInstallName;
    const char *installName;

    // Explicit dependency/rpath rewrites.  Exact match first, then prefix match
    // when `from` ends with '/'.
    const FNRewrite *rewrites;
    size_t rewriteCount;
} FNPatchOptions;

typedef struct {
    int platformPatched;
    int depsRewritten;
    int depsWeakLinked;
    int rpathsAdded;
    int rpathsRewritten;
    int commandsDropped;
    int unresolvedCount;
    char firstUnresolved[FN_MAX_NAME];
    uint32_t originalCmdsSize;
    uint32_t newCmdsSize;
    uint32_t paddingBytes;
    uint32_t bytesOverflow;
    bool needsGrowth;
} FNPatchResult;

void FNPatchOptionsInit(FNPatchOptions *opts);
void FNPatchResultInit(FNPatchResult *result);

/// Patch a *thin* arm64 Mach-O.  `input` may be any buffer; `output` receives a
/// newly allocated copy.  The input is never modified.
FNError FNPatchThinMachO(const void *input, size_t inputSize,
                         const FNPatchOptions *opts,
                         FNBuffer *output,
                         FNPatchResult *result);

/// Patch a thin or fat Mach-O file, thinning to the arm64 slice.  Reads `path`,
/// writes the result atomically back to `path`.  The caller should re-sign the
/// binary afterwards.
FNError FNPatchMachOFile(const char *path, const FNPatchOptions *opts,
                         FNPatchResult *result);

/// Return the framework/library name for a dependency path, e.g.
/// "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit" -> "AppKit".
/// Returns false if the path is not a framework path.
bool FNFrameworkNameFromPath(const char *path, char *out, size_t outSize);

/// Return the basename of a dylib path ("/usr/lib/libz.1.dylib" -> "libz.1.dylib").
void FNBasename(const char *path, char *out, size_t outSize);

/// Normalise a path in place: collapse '//', '.' and '..'.  Does not touch the
/// filesystem.  `out` must be at least FN_MAX_PATH bytes.
bool FNPathNormalize(const char *path, char *out, size_t outSize);

/// Join a directory and a relative path, then normalise.
bool FNPathJoin(const char *dir, const char *rel, char *out, size_t outSize);

/// Return a path relative to `fromDir` that reaches `toPath` (both absolute or
/// both app-relative).  The result uses '../' components.
bool FNPathRelative(const char *fromDir, const char *toPath, char *out, size_t outSize);

/// True if `path` is absolute.
bool FNPathIsAbsolute(const char *path);

/// True if `path` starts with `prefix`.
bool FNPathHasPrefix(const char *path, const char *prefix);

/// Resolve a dyld path (@rpath, @loader_path, @executable_path) against a
/// binary directory, executable directory and rpath list.  Returns a normalised
/// path.  `out` may be relative to the app root when the input is relative.
bool FNResolveDyldPath(const char *path,
                       const char *loaderDir,
                       const char *executableDir,
                       const char *const *rpaths,
                       size_t rpathCount,
                       char *out,
                       size_t outSize);

/// Find an import by name (linear scan).
const FNImport *FNMachOFindImport(const FNMachO *m, const char *name);

/// Find the dependency for a 1-based library ordinal.  Returns NULL for
/// SELF/DYNAMIC_LOOKUP/EXECUTABLE ordinals.
const FNDylib *FNMachODylibForOrdinal(const FNMachO *m, uint8_t ordinal);

#ifdef __cplusplus
}
#endif

#endif // FN_MACHO_H
