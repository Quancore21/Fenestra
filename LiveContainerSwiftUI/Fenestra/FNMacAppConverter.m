//
//  FNMacAppConverter.m
//  Fenestra
//
//  See FNMacAppConverter.h for the bundle layout this produces.
//
#import "FNMacAppConverter.h"
#import "FNMachO.h"

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

NSErrorDomain const FNMacAppConverterErrorDomain = @"FenestraConverter";

// Error codes.
#define FN_ERR_PLIST        1
#define FN_ERR_COPY         2
#define FN_ERR_PATCH        3
#define FN_ERR_NO_ARM64     4
#define FN_ERR_INFO_WRITE   5
#define FN_ERR_NO_BUNDLE    6
#define FN_ERR_REPORT       7

// The LC_RPATH set added to every patched binary so that dependencies rewritten
// to "@rpath/<framework-relative>" resolve no matter which binary loads them.
// Both layouts are covered: the root executable (iOS-visible) and the preserved
// Contents/MacOS executable, plus helper tools one level deeper.
static const char *const kFNStandardRPaths[] = {
    "@executable_path/Frameworks",
    "@executable_path/../Frameworks",
    "@executable_path/../../Frameworks",
    "@executable_path",
    "@executable_path/../..",
};
#define kFNStandardRPathCount (sizeof(kFNStandardRPaths) / sizeof(kFNStandardRPaths[0]))

static NSError *FNMakeError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:FNMacAppConverterErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

static NSString *FNErrString(FNError e) {
    return [NSString stringWithUTF8String:FNErrorString(e)];
}

// ---------------------------------------------------------------------------
// Small C helpers
// ---------------------------------------------------------------------------

typedef struct {
    FNRewrite *items;
    size_t count;
    size_t capacity;
} FNRewriteList;

static void FNRewriteListAdd(FNRewriteList *list, const char *from, const char *to, bool weak) {
    if (list->count == list->capacity) {
        size_t cap = list->capacity ? list->capacity * 2 : 16;
        FNRewrite *grown = (FNRewrite *)realloc(list->items, cap * sizeof(FNRewrite));
        if (!grown) return;
        list->items = grown;
        list->capacity = cap;
    }
    FNRewrite *r = &list->items[list->count];
    memset(r, 0, sizeof(*r));
    snprintf(r->from, sizeof(r->from), "%s", from);
    snprintf(r->to, sizeof(r->to), "%s", to);
    r->weak = weak;
    list->count++;
}

static void FNRewriteListFree(FNRewriteList *list) {
    free(list->items);
    list->items = NULL;
    list->count = list->capacity = 0;
}

static BOOL FNIsMachOFile(NSString *path) {
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return NO;
    uint8_t magic[4] = {0};
    size_t n = fread(magic, 1, 4, f);
    fclose(f);
    if (n != 4) return NO;
    uint32_t le = (uint32_t)magic[0] | ((uint32_t)magic[1] << 8) |
                  ((uint32_t)magic[2] << 16) | ((uint32_t)magic[3] << 24);
    return le == FN_MH_MAGIC_64 || le == FN_MH_CIGAM_64 ||
           le == FN_FAT_CIGAM || le == FN_FAT_MAGIC ||
           le == FN_FAT_CIGAM_64 || le == FN_FAT_MAGIC_64;
}

// True for both "Foo.framework/Foo" and "Foo.framework/Versions/A/Foo".
static BOOL FNIsFrameworkBinaryPath(NSString *path) {
    return [path rangeOfString:@".framework/"].location != NSNotFound;
}

// "…/Foo.framework/Versions/A/Foo" -> "Foo" (nil when the path is not inside
// a framework or the file is not the framework's main binary).
static NSString *FNFrameworkBinaryName(NSString *path) {
    NSRange marker = [path rangeOfString:@".framework/"];
    if (marker.location == NSNotFound) return nil;
    NSString *before = [path substringToIndex:marker.location];
    NSString *fwName = before.lastPathComponent;
    if (fwName.length == 0) return nil;
    if (![path.lastPathComponent isEqualToString:fwName]) return nil;
    return fwName;
}

// ---------------------------------------------------------------------------
// Layout mapping (original macOS layout <-> converted hybrid layout)
// ---------------------------------------------------------------------------

// <app>/Contents/Frameworks/... -> <app>/Frameworks/...
static NSString *FNMapOldLayoutToNew(NSString *appRoot, NSString *path) {
    NSString *contentsFw = [appRoot stringByAppendingPathComponent:@"Contents/Frameworks"];
    NSString *prefix = [contentsFw stringByAppendingString:@"/"];
    if ([path hasPrefix:prefix]) {
        // Contents/Frameworks moved to the root Frameworks directory.
        return [appRoot stringByAppendingPathComponent:
            [@"Frameworks" stringByAppendingPathComponent:
                [path substringFromIndex:prefix.length]]];
    }
    return path;
}

// The directory a binary lived in inside the ORIGINAL macOS layout, so that
// @loader_path / @executable_path resolve exactly like macOS dyld would have.
static NSString *FNOldLoaderDir(NSString *appRoot, NSString *fileInNewLayout) {
    NSString *rel = fileInNewLayout.length > appRoot.length + 1
        ? [fileInNewLayout substringFromIndex:appRoot.length + 1] : @"";
    if (![rel hasPrefix:@"Contents/"]) {
        if ([rel hasPrefix:@"Frameworks/"]) {
            // Old-layout directory of a binary that now lives in the root
            // Frameworks directory:  Frameworks/Sub.framework/Sub  was
            // Contents/Frameworks/Sub.framework,  Frameworks/Bar.dylib  was
            // Contents/Frameworks.  @loader_path is a directory, so strip the
            // binary's own name.
            NSString *inner = [rel substringFromIndex:@"Frameworks/".length];
            NSString *dir = inner.stringByDeletingLastPathComponent;
            if (dir.length == 0) {
                return [appRoot stringByAppendingPathComponent:@"Contents/Frameworks"];
            }
            return [[appRoot stringByAppendingPathComponent:@"Contents/Frameworks"]
                stringByAppendingPathComponent:dir];
        }
        return [appRoot stringByAppendingPathComponent:@"Contents/MacOS"];
    }
    return fileInNewLayout.stringByDeletingLastPathComponent;
}

// Absolute path inside the app -> "@rpath/<relative-to-app-root>".
static NSString *FNAppRelativeDyldPath(NSString *appRoot, NSString *absPath) {
    if (![absPath hasPrefix:appRoot]) return nil;
    NSString *rel = [absPath substringFromIndex:appRoot.length];
    while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
    if (rel.length == 0) return nil;
    return [@"@rpath/" stringByAppendingString:rel];
}

// Absolute path inside the app's root Frameworks directory ->
// "@rpath/<relative-to-Frameworks>" (the conventional embedded-framework form).
static NSString *FNFrameworksRelativeDyldPath(NSString *appRoot, NSString *absPath) {
    NSString *fwRoot = [appRoot stringByAppendingPathComponent:@"Frameworks"];
    NSString *prefix = [fwRoot stringByAppendingString:@"/"];
    if (![absPath hasPrefix:prefix]) return nil;
    NSString *rel = [absPath substringFromIndex:prefix.length];
    if (rel.length == 0) return nil;
    return [@"@rpath/" stringByAppendingString:rel];
}

// Relative path from a directory to a file, both absolute and standardized.
static NSString *FNRelativePath(NSString *fromDir, NSString *toPath) {
    NSArray<NSString *> *from = fromDir.pathComponents;
    NSArray<NSString *> *to = toPath.pathComponents;
    NSUInteger i = 0;
    while (i < from.count && i < to.count && [from[i] isEqualToString:to[i]]) i++;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSUInteger j = i; j < from.count; j++) [parts addObject:@".."];
    for (NSUInteger j = i; j < to.count; j++) [parts addObject:to[j]];
    return [parts componentsJoinedByString:@"/"];
}

// YES if a dyld path would escape the app bundle: absolute, or containing a
// ".." component.  Such paths only work at the location where the conversion
// ran and break after the bundle is installed (or move with the sandbox).
static BOOL FNPathEscapesBundle(NSString *dyldPath) {
    if (!dyldPath.length) return YES;
    if ([dyldPath hasPrefix:@"/"]) return YES;
    for (NSString *c in dyldPath.pathComponents) {
        if ([c isEqualToString:@".."]) return YES;
    }
    return NO;
}

// One canonical form for every absolute path that participates in a prefix
// comparison.  ORDER MATTERS: stringByStandardizingPath strips a "/private"
// prefix from "/private/var/..." (back to "/var/..."), while
// stringByResolvingSymlinksInPath expands "/var/..." to "/private/var/...".
// Mixing the two split every in-app path into two irreconcilable forms:
// appRoot came out "/private/var/.../BALDI.app" while the resolved dependency
// came out "/var/.../BALDI.app/..." - hasPrefix: failed, nothing could be made
// bundle-relative, and the fallback wrote the raw absolute temporary-import
// path into the load command (dead the moment the import directory is
// removed).  Standardizing first and resolving last pins everything to the
// same form.  The real work lives in +canonicalPath: so tests can call it.
static NSString *FNCanonicalPath(NSString *path) {
    return [FNMacAppConverter canonicalPath:path];
}

// "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation"
//   -> "/System/Library/Frameworks/Foundation.framework/Foundation"
static NSString *FNFlatFrameworkPath(NSString *path) {
    NSRange marker = [path rangeOfString:@".framework"];
    if (marker.location == NSNotFound || marker.location == 0) return path;
    NSString *fwRoot = [path substringToIndex:marker.location];           // .../Foundation
    NSString *fwName = fwRoot.lastPathComponent;                          // Foundation
    if (fwName.length == 0) return path;
    return [fwRoot stringByAppendingString:
        [NSString stringWithFormat:@".framework/%@", fwName]];
}

// Versionless variant of an in-app path: <app>/Frameworks/Foo.framework/Versions/A/Foo
//   -> <app>/Frameworks/Foo.framework/Foo   (the symlink Foo -> Versions/Current/Foo).
static NSString *FNVersionlessPath(NSString *path) {
    NSRange marker = [path rangeOfString:@"/Versions/"];
    if (marker.location == NSNotFound) return nil;
    NSString *fwRoot = [path substringToIndex:marker.location];   // .../Foo.framework
    NSString *fwDir = fwRoot.lastPathComponent;                   // Foo.framework
    if (![fwDir.pathExtension isEqualToString:@"framework"]) return nil;
    NSString *rest = [path substringFromIndex:NSMaxRange(marker)]; // "A/Foo"
    NSRange slash = [rest rangeOfString:@"/"];
    if (slash.location == NSNotFound) return nil;
    NSString *tail = [rest substringFromIndex:NSMaxRange(slash)]; // "Foo"
    // Foo.framework/Foo is a symlink to Versions/Current/Foo, and
    // Foo.framework/Resources is a symlink to Versions/Current/Resources.
    return [fwRoot stringByAppendingPathComponent:tail];
}

// iOS >= 13 keeps most system libraries in the dyld shared cache: they do not
// exist as files on disk, so fileExistsAtPath: reports NO for nearly every
// /System/Library and /usr/lib binary and everything ends up in "unresolved".
// dlopen_preflight consults dyld's own view of the world (including the shared
// cache) without actually loading the library.
static BOOL FNDevicePathExists(NSString *path, NSMutableDictionary<NSString *, NSNumber *> *cache) {
    NSNumber *cached = cache[path];
    if (cached) return cached.boolValue;
    BOOL exists;
    if ([path hasPrefix:@"/System/Library/"] || [path hasPrefix:@"/usr/lib/"]) {
        exists = dlopen_preflight(path.fileSystemRepresentation) != 0;
    } else {
        exists = [NSFileManager.defaultManager fileExistsAtPath:path];
    }
    cache[path] = @(exists);
    return exists;
}

// Last-resort resolution for "@rpath/Foo.framework/..." when the binary's own
// rpaths point at a build directory that no longer exists: look for the
// dependency in the app's Frameworks directory (old and new layout).
static NSString *FNInAppFrameworkFallback(NSString *appRoot, NSString *depStr) {
    NSString *rel = nil;
    if ([depStr hasPrefix:@"@rpath/"]) {
        rel = [depStr substringFromIndex:@"@rpath/".length];
    } else if ([depStr hasPrefix:@"@loader_path/"]) {
        rel = [depStr substringFromIndex:@"@loader_path/".length];
    } else if ([depStr hasPrefix:@"@executable_path/"]) {
        rel = [depStr substringFromIndex:@"@executable_path/".length];
    } else {
        return nil;
    }
    if (rel.length == 0) return nil;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *roots = @[
        [appRoot stringByAppendingPathComponent:@"Contents/Frameworks"],
        [appRoot stringByAppendingPathComponent:@"Frameworks"],
    ];
    for (NSString *root in roots) {
        NSString *candidate = [root stringByAppendingPathComponent:rel];
        // Standardize: collapse "." and ".." so the caller never sees a
        // mid-path ".." component that would later leak into "@loader_path"
        // rewrites (the "@loader_path/../../Foo.dylib" class of bugs).
        candidate = candidate.stringByStandardizingPath;
        if ([fm fileExistsAtPath:candidate]) return candidate;
        NSString *versionless = FNVersionlessPath(candidate);
        if (versionless && [fm fileExistsAtPath:versionless]) return versionless;
    }
    return nil;
}

// ---------------------------------------------------------------------------
// Per-binary patching
// ---------------------------------------------------------------------------

// Per-binary results.  This must be an Objective-C object rather than a C
// struct: the project builds with ARC, which forbids strong object references
// inside structs.
@interface FNFileOutcome : NSObject
@property (nonatomic) BOOL analyzed;
@property (nonatomic) BOOL hasArm64;
@property (nonatomic) BOOL encrypted;
@property (nonatomic) BOOL isFat;
@property (nonatomic) BOOL patched;
@property (nonatomic) int platformPatched;
@property (nonatomic) int depsRewritten;
@property (nonatomic) int weakLinked;
@property (nonatomic) int rpathsAdded;
@property (nonatomic) int rpathsRewritten;
@property (nonatomic) int commandsDropped;
@property (nonatomic, strong) NSMutableArray<NSString *> *unresolved;   // optional (weak) names missing on this device
@property (nonatomic, strong) NSMutableArray<NSString *> *blocking;     // required deps that cannot resolve; launch would abort
@property (nonatomic, strong) NSMutableArray<NSString *> *notes;
@end

@implementation FNFileOutcome
- (instancetype)init {
    if ((self = [super init])) {
        _unresolved = [NSMutableArray array];
        _blocking = [NSMutableArray array];
        _notes = [NSMutableArray array];
    }
    return self;
}
@end

// Decide where a dependency must point in the converted layout.
//   depOriginallyWeak  YES when the app itself declared this dependency weak
//                      (LC_LOAD_WEAK_DYLIB).  Only then may we turn a missing
//                      library into a weak import: an absent *mandatory*
//                      dependency must stay mandatory, otherwise a clear load
//                      error becomes a NULL-symbol crash (EXC_BAD_ACCESS at
//                      PC=0).  Missing mandatory deps are recorded in
//                      `blocking` instead.
//   fileRel            path of the binary being patched, relative to appRoot
//                      (for diagnostics only).
//   *target   receives the rewrite destination (may be NULL: keep the path)
//   *weakRef  set to YES when the dependency should be weak-linked instead
// Returns YES when the dependency was handled.
static BOOL FNPlanDependency(const char *dep,
                             BOOL depOriginallyWeak,
                             NSString *fileRel,
                             NSString *fileDirOld, NSString *fileNew, NSString *execDir,
                             NSString *appRoot, NSString *srcRoot,
                             const char *const *rpaths, size_t rpathCount,
                             NSDictionary<NSString *, NSString *> *shimTargets,
                             NSMutableDictionary<NSString *, NSNumber *> *devCache,
                             NSMutableArray<NSString *> *unresolvedNames,
                             NSMutableArray<NSString *> *blocking,
                             NSMutableArray<NSString *> *notes,
                             NSString * __autoreleasing * _Nullable target, BOOL *weakRef) {
    *target = nil;
    *weakRef = NO;
    if (!dep || !dep[0]) return NO;

    char fwName[FN_MAX_NAME];
    BOOL isFramework = FNFrameworkNameFromPath(dep, fwName, sizeof(fwName));

    // 1. Shim frameworks (AppKit, Cocoa, ...): point at the Fenestra shim.
    if (isFramework) {
        NSString *fw = [NSString stringWithUTF8String:fwName];
        NSString *shimTarget = shimTargets[fw];
        if (shimTarget) {
            *target = shimTarget;
            return YES;
        }
    }

    NSString *depStr = [NSString stringWithUTF8String:dep];
    if (!depStr) depStr = @"";

    // 2. System libraries: normalize versioned paths, keep what iOS has.
    if ([depStr hasPrefix:@"/System/Library/"] || [depStr hasPrefix:@"/usr/lib/"]) {
        NSString *flat = isFramework ? FNFlatFrameworkPath(depStr) : depStr;

        // AudioUnit exists on macOS only; its API lives in AudioToolbox on
        // iOS (RemoteIO instead of DefaultOutput etc.).  Redirecting keeps
        // audio-capable apps out of the stub-land entirely.
        if (isFramework && [@(fwName) isEqualToString:@"AudioUnit"]) {
            NSString *atb = @"/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox";
            if (FNDevicePathExists(atb, devCache)) {
                *target = atb;
                return YES;
            }
        }

        if (FNDevicePathExists(flat, devCache)) {
            if (![flat isEqualToString:depStr]) *target = flat;
            return YES;
        }
        // Genuinely absent from this iOS device (e.g. OpenGL, Carbon).
        if (depOriginallyWeak) {
            // The app weak-linked it itself: safe to stay weak.
            *weakRef = YES;
            if (isFramework) {
                [unresolvedNames addObject:[NSString stringWithUTF8String:fwName]];
            } else {
                char base[FN_MAX_NAME];
                FNBasename(dep, base, sizeof(base));
                [unresolvedNames addObject:[NSString stringWithUTF8String:base]];
            }
        } else {
            // Mandatory: keep it mandatory.  The launch preflight reports this
            // as a clear dyld error instead of crashing on a NULL symbol.
            // NB: not added to unresolvedNames - that list feeds the patcher's
            // weakUnresolved option, and this one must stay mandatory.
            [blocking addObject:[NSString stringWithFormat:
                @"%@ (from %@): %@ is not available on iOS and the app requires it",
                flat, fileRel, depStr]];
        }
        // Rewrite to the flat path either way: the load error names a real file.
        if (![flat isEqualToString:depStr]) *target = flat;
        return YES;
    }

    // 3. Paths into the app: resolve in the original layout, map, verify.
    NSString *abs = nil;
    if (dep[0] == '@') {
        char resolved[FN_MAX_PATH];
        if (FNResolveDyldPath(dep, fileDirOld.fileSystemRepresentation,
                              execDir.fileSystemRepresentation,
                              rpaths, rpathCount, resolved, sizeof(resolved))) {
            abs = FNCanonicalPath([NSString stringWithUTF8String:resolved]);
        }
        if (!abs || ![abs hasPrefix:appRoot]) {
            NSString *fallback = FNInAppFrameworkFallback(appRoot, depStr);
            if (fallback) abs = fallback;
        }
        if (!abs) {
            // Unresolvable @rpath: dyld may still find it at runtime via the
            // standard rpaths we add; keep the path as-is and let the preflight
            // decide with the real converted layout.
            [notes addObject:[NSString stringWithFormat:
                @"%@ (from %@): @rpath could not be resolved at conversion time; "
                 "the launch preflight verifies it", depStr, fileRel]];
            return YES;
        }
    } else {
        // Absolute path: usually the build machine's path, the src bundle, or
        // a leftover from an earlier conversion of this very app (its load
        // commands then name the temporary import directory of THAT run -
        // "/var/.../tmp/FenestraImport-<old-UUID>/Payload/<App>.app/...").
        NSString *depCanon = FNCanonicalPath(depStr);
        NSRange selfRange = [depCanon rangeOfString:
            [NSString stringWithFormat:@"/%@/", srcRoot.lastPathComponent]];
        if (srcRoot.length && [depCanon hasPrefix:srcRoot]) {
            abs = [[appRoot stringByAppendingPathComponent:
                [depCanon substringFromIndex:srcRoot.length]] stringByStandardizingPath];
        } else if (selfRange.location != NSNotFound) {
            // Stale absolute reference into an earlier import of the same
            // app: strip everything up to and including "<AppName>.app/" and
            // re-root the tail inside the bundle we are converting now.
            NSUInteger tailStart = NSMaxRange(selfRange);
            if (tailStart < depCanon.length) {
                abs = [[appRoot stringByAppendingString:@"/"]
                    stringByAppendingString:[depCanon substringFromIndex:tailStart]];
            }
        } else if ([depCanon rangeOfString:@"/Contents/"].location != NSNotFound) {
            abs = [[appRoot stringByAppendingPathComponent:
                [depCanon substringFromIndex:
                    [depCanon rangeOfString:@"/Contents/"].location + 1]] stringByStandardizingPath];
        } else {
            abs = nil;   // outside the app entirely
        }
        if (abs) abs = FNCanonicalPath(abs);
    }

    if (!abs) {
        // Dependency outside the app.  A raw absolute path is never written
        // back: at conversion time the temporary import directory still
        // exists (so "it exists on the device" was true then and false at
        // every later launch), and after installation it is dead.  Only real
        // system locations may be kept as-is; anything else follows the
        // weak/blocking policy and is reported honestly.
        BOOL isSystemPath = [depStr hasPrefix:@"/System/Library/"] || [depStr hasPrefix:@"/usr/lib/"];
        if (isSystemPath && FNDevicePathExists(depStr, devCache)) return YES;
        if (depOriginallyWeak) {
            *weakRef = YES;
            char base[FN_MAX_NAME];
            FNBasename(dep, base, sizeof(base));
            [unresolvedNames addObject:[NSString stringWithUTF8String:base]];
            return YES;
        }
        [blocking addObject:[NSString stringWithFormat:
            @"%@ (from %@): required library is neither in the bundle nor on this device",
            depStr, fileRel]];
        return YES;
    }

    NSString *mapped = FNCanonicalPath(FNMapOldLayoutToNew(appRoot, abs));
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:mapped]) {
        NSString *versionless = FNVersionlessPath(mapped);
        if (versionless && [fm fileExistsAtPath:versionless]) mapped = versionless;
    }
    NSString *rel = FNFrameworksRelativeDyldPath(appRoot, mapped);
    if (!rel) {
        NSString *fromLoader = FNRelativePath(fileNew.stringByDeletingLastPathComponent, mapped);
        if (fromLoader.length) {
            rel = [@"@loader_path/" stringByAppendingString:fromLoader];
        }
    }
    if (!rel) rel = FNAppRelativeDyldPath(appRoot, mapped);
    // A rewritten load command may never escape the bundle.  A path with a
    // ".." component was computed against the machine that ran the
    // conversion - e.g. the temporary import directory - and after the app
    // is installed elsewhere it resolves to nothing (the classic
    // "@loader_path/../../../var/mobile/.../tmp/FenestraImport/..." error).
    // Absolute targets are equally broken after installation.  Both are
    // replaced by the canonical bundle-relative form.
    if (rel && FNPathEscapesBundle(rel)) {
        rel = FNAppRelativeDyldPath(appRoot, mapped);
        // Still escaping (should be impossible with canonical prefixes):
        // leave rel empty so the weak/blocking policy decides - an absolute
        // or ".."-carrying load command is never written.
        if (FNPathEscapesBundle(rel)) rel = nil;
    }
    NSLog(@"[Fenestra] %@: dep %@ -> abs=%@ mapped=%@ rel=%@%@",
          fileRel, depStr, abs, mapped, rel, depOriginallyWeak ? @" (weak)" : @"");
    if (rel) {
        if (![fm fileExistsAtPath:mapped]) {
            if (depOriginallyWeak) {
                [notes addObject:
                    [NSString stringWithFormat:@"%@ -> %@ (missing in bundle, weak-linked)", depStr, rel]];
                *weakRef = YES;
                if (isFramework) {
                    [unresolvedNames addObject:[NSString stringWithUTF8String:fwName]];
                } else {
                    char base[FN_MAX_NAME];
                    FNBasename(dep, base, sizeof(base));
                    [unresolvedNames addObject:[NSString stringWithUTF8String:base]];
                }
            } else {
                // Mandatory library missing from the bundle.  Point at the
                // canonical location (a drop-in Replacement with this name
                // fixes it) but keep it mandatory and record it as blocking.
                // NB: not added to unresolvedNames - that list feeds the
                // patcher's weakUnresolved option, and this stays mandatory.
                [notes addObject:
                    [NSString stringWithFormat:@"%@ -> %@ (missing in bundle, required)", depStr, rel]];
                [blocking addObject:[NSString stringWithFormat:
                    @"%@ (from %@): required library is missing from the bundle at %@",
                    depStr, fileRel, mapped]];
            }
        }
        *target = rel;
        return YES;
    }

    // Resolved outside the app: an absolute load command may never be
    // written, not even "while the file happens to exist" - the file lives
    // in the temporary import directory at conversion time and is gone (or
    // moved) after installation.  Follow the weak/blocking policy instead.
    if (depOriginallyWeak) {
        *weakRef = YES;
        char base[FN_MAX_NAME];
        FNBasename(dep, base, sizeof(base));
        [unresolvedNames addObject:[NSString stringWithUTF8String:base]];
        return YES;
    }
    [blocking addObject:[NSString stringWithFormat:
        @"%@ (from %@): required library is neither in the bundle nor on this device (%@)",
        depStr, fileRel, mapped]];
    return YES;
}

// Patch a single Mach-O file of the converted bundle.
// Returns nil on success (including "skipped"), or an error description.
static NSString *FNPatchBinary(NSString *file,
                               NSString *appRoot, NSString *execDir, NSString *srcRoot,
                               NSDictionary<NSString *, NSString *> *shimTargets,
                               FNFileOutcome *out) {
    // Everything that takes part in a prefix comparison must be in the same
    // canonical form (see FNCanonicalPath for the /var vs /private/var war
    // story); the caller's paths are canonicalized again here so no caller
    // can reintroduce the mismatch.
    file = FNCanonicalPath(file);
    appRoot = FNCanonicalPath(appRoot);
    execDir = FNCanonicalPath(execDir);
    srcRoot = FNCanonicalPath(srcRoot);
    FNMachO m;
    FNBuffer owned;
    FNError err = FNMachOAnalyzeFile(file.fileSystemRepresentation, &m, &owned);
    if (err != FN_OK) {
        if (err == FN_ERR_NOT_ARM64) {
            out.analyzed = YES;
            out.hasArm64 = NO;
            FNBufferFree(&owned);
            return nil;   // reported as Intel-only
        }
        if (err == FN_ERR_BAD_MACHO) {
            // A non-Mach-O file whose first four bytes happened to look like a
            // magic number: not something we need to convert.
            FNBufferFree(&owned);
            return nil;
        }
        FNBufferFree(&owned);
        return [NSString stringWithFormat:@"%@: %@", file.lastPathComponent, FNErrString(err)];
    }
    out.analyzed = YES;
    out.isFat = m.isFat;
    out.hasArm64 = (m.cputype == FN_CPU_TYPE_ARM64);
    if (!out.hasArm64) { FNMachOFree(&m); FNBufferFree(&owned); return nil; }
    if (m.isEncrypted) {
        out.encrypted = YES;
        out.analyzed = YES;
        out.hasArm64 = YES;
        [out.notes addObject:@"encrypted Mach-O; left untouched and cannot be loaded"];
        FNMachOFree(&m); FNBufferFree(&owned);
        return nil;
    }

    // rpath array for resolution (original values).
    const char **rpaths = NULL;
    if (m.rpathCount) {
        rpaths = (const char **)malloc(m.rpathCount * sizeof(char *));
        for (size_t i = 0; i < m.rpathCount; i++) rpaths[i] = m.rpaths[i].path;
    }

    NSString *fileDirOld = FNOldLoaderDir(appRoot, file);
    NSString *fileRel = file.length > appRoot.length + 1
        ? [file substringFromIndex:appRoot.length + 1] : file.lastPathComponent;
    NSMutableDictionary<NSString *, NSNumber *> *devCache = [NSMutableDictionary dictionary];
    FNRewriteList rw = {0};

    for (size_t i = 0; i < m.dylibCount; i++) {
        if (m.dylibs[i].cmd == FN_LC_ID_DYLIB) continue;
        const char *dep = m.dylibs[i].path;
        // Only the app's own weak declarations (LC_LOAD_WEAK_DYLIB) make a
        // dependency weak-able; everything else is mandatory.
        BOOL depOriginallyWeak = (m.dylibs[i].cmd == FN_LC_LOAD_WEAK_DYLIB);
        NSString *target = nil;
        BOOL weak = NO;
        FNPlanDependency(dep, depOriginallyWeak, fileRel, fileDirOld, file, execDir, appRoot, srcRoot,
                         rpaths, m.rpathCount, shimTargets, devCache,
                         out.unresolved, out.blocking, out.notes, &target, &weak);
        // A single rewrite carries both the new path and the weak flag: dyld only
        // applies the first matching rewrite, so two entries would drop the flag.
        if (target) {
            FNRewriteListAdd(&rw, dep, target.UTF8String, weak);
        } else if (weak) {
            FNRewriteListAdd(&rw, dep, dep, true);
        }
    }

    // Rewrite in-app rpaths to "@loader_path/<relative-from-this-binary>".
    for (size_t i = 0; i < m.rpathCount; i++) {
        const char *rp = m.rpaths[i].path;
        char resolved[FN_MAX_PATH];
        if (!FNResolveDyldPath(rp, fileDirOld.fileSystemRepresentation,
                               execDir.fileSystemRepresentation,
                               rpaths, m.rpathCount, resolved, sizeof(resolved))) {
            continue;
        }
        NSString *mapped = FNMapOldLayoutToNew(appRoot, [NSString stringWithUTF8String:resolved]);
        NSString *rel = FNRelativePath(file.stringByDeletingLastPathComponent, mapped);
        if (rel.length == 0) continue;
        NSString *newRp = [@"@loader_path/" stringByAppendingString:rel];
        if (![newRp isEqualToString:[NSString stringWithUTF8String:rp]]) {
            FNRewriteListAdd(&rw, rp, newRp.UTF8String, false);
        }
    }

    // Embedded framework binaries get a flat iOS-style install name.  For
    // versioned frameworks this points at the versionless symlink, which is
    // what dependent binaries and our @rpath entries expect.
    NSString *installName = nil;
    NSString *fwBinaryName = FNFrameworkBinaryName(file);
    if (fwBinaryName) {
        installName = [NSString stringWithFormat:
            @"@rpath/%@.framework/%@", fwBinaryName, fwBinaryName];
    }

    FNPatchOptions opts;
    FNPatchOptionsInit(&opts);
    opts.minOS = FNVersionMake(15, 0, 0);
    opts.sdk = FNVersionMake(17, 0, 0);
    opts.rewrites = rw.items;
    opts.rewriteCount = rw.count;
    opts.addRPaths = kFNStandardRPaths;
    opts.addRPathCount = kFNStandardRPathCount;
    if (installName) {
        opts.rewriteInstallName = true;
        opts.installName = installName.UTF8String;
    }
    const char **names = NULL;
    size_t nameCount = out.unresolved.count;
    if (nameCount) {
        names = (const char **)calloc(nameCount, sizeof(char *));
        if (!names) {
            FNRewriteListFree(&rw);
            free(rpaths);
            FNMachOFree(&m);
            FNBufferFree(&owned);
            return [NSString stringWithFormat:@"%@: out of memory", file.lastPathComponent];
        }
        for (size_t i = 0; i < nameCount; i++) {
            names[i] = strdup(out.unresolved[i].UTF8String);
        }
        opts.unresolvedFrameworks = names;
        opts.unresolvedCount = nameCount;
    }

    FNPatchResult pr;
    FNError perr = FNPatchMachOFile(file.fileSystemRepresentation, &opts, &pr);

    for (size_t i = 0; i < nameCount; i++) free((void *)names[i]);
    free(names);
    FNRewriteListFree(&rw);
    free(rpaths);
    FNMachOFree(&m);
    FNBufferFree(&owned);

    if (perr != FN_OK) {
        if (perr == FN_ERR_NO_ROOM) {
            return [NSString stringWithFormat:
                @"%@: the load-command table has no room for the rewritten paths "
                 "(needs %u more bytes). This binary cannot be converted automatically.",
                 file.lastPathComponent, pr.bytesOverflow];
        }
        return [NSString stringWithFormat:@"%@: %@", file.lastPathComponent, FNErrString(perr)];
    }
    out.patched = YES;
    out.platformPatched = pr.platformPatched;
    out.depsRewritten = pr.depsRewritten;
    out.weakLinked = pr.depsWeakLinked;
    out.rpathsAdded = pr.rpathsAdded;
    out.rpathsRewritten = pr.rpathsRewritten;
    out.commandsDropped = pr.commandsDropped;
    return nil;
}

// ---------------------------------------------------------------------------
// Bundle conversion
// ---------------------------------------------------------------------------

// Recursively copy a directory tree, recreating symbolic links as links instead
// of following them.  Frameworks inside macOS bundles rely on links such as
// "Versions/Current -> A" and "Foo -> Versions/Current/Foo"; flattening them
// breaks both the original layout and our dependency resolver.
static BOOL FNCopyPreservingLinks(NSString *src, NSString *dst, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attr = [fm attributesOfItemAtPath:src error:error];
    if (!attr) return NO;
    NSString *type = attr[NSFileType];

    if ([type isEqualToString:NSFileTypeSymbolicLink]) {
        NSString *target = [fm destinationOfSymbolicLinkAtPath:src error:error];
        if (!target) return NO;
        [fm removeItemAtPath:dst error:nil];
        return [fm createSymbolicLinkAtPath:dst withDestinationPath:target error:error];
    }
    if ([type isEqualToString:NSFileTypeDirectory]) {
        if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES
                            attributes:nil error:error]) {
            return NO;
        }
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:src error:error];
        if (!names) return NO;
        for (NSString *name in names) {
            NSString *from = [src stringByAppendingPathComponent:name];
            NSString *to = [dst stringByAppendingPathComponent:name];
            if (!FNCopyPreservingLinks(from, to, error)) return NO;
        }
        return YES;
    }
    if ([type isEqualToString:NSFileTypeRegular]) {
        [fm removeItemAtPath:dst error:nil];
        return [fm copyItemAtPath:src toPath:dst error:error];
    }
    // Sockets, devices and FIFOs do not belong in an app bundle.
    return YES;
}

// Collect regular files recursively without following symlinks.
static void FNCollectFiles(NSString *dir, NSMutableArray<NSString *> *files) {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
        NSString *type = attr[NSFileType];
        if ([type isEqualToString:NSFileTypeSymbolicLink]) continue;
        if ([type isEqualToString:NSFileTypeDirectory]) {
            FNCollectFiles(full, files);
        } else if (type) {
            [files addObject:full];
        }
    }
}

@implementation FNMacAppConverter

+ (BOOL)isMacAppBundleAtPath:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    return [path.pathExtension.lowercaseString isEqualToString:@"app"] &&
           [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"Contents/Info.plist"]] &&
           [fm fileExistsAtPath:[path stringByAppendingPathComponent:@"Contents/MacOS"] isDirectory:&isDir] && isDir;
}

+ (NSString *)findMacAppBundleInDirectory:(NSString *)directory {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *top = [fm contentsOfDirectoryAtPath:directory error:nil] ?: @[];
    for (NSString *name in top) {
        NSString *p = [directory stringByAppendingPathComponent:name];
        if ([self isMacAppBundleAtPath:p]) return p;
    }
    for (NSString *name in top) {   // one level of wrapper folder
        if ([name isEqualToString:@"__MACOSX"]) continue;
        NSString *sub = [directory stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:sub isDirectory:&isDir] || !isDir) continue;
        for (NSString *inner in [fm contentsOfDirectoryAtPath:sub error:nil] ?: @[]) {
            NSString *p = [sub stringByAppendingPathComponent:inner];
            if ([self isMacAppBundleAtPath:p]) return p;
        }
    }
    return nil;
}

+ (NSDictionary *)compatibilityReportForBundleAtPath:(NSString *)bundlePath {
    NSData *data = [NSData dataWithContentsOfFile:
        [bundlePath stringByAppendingPathComponent:@"FNCompatibilityReport.json"]];
    if (!data) return nil;
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

// ---------------------------------------------------------------------------
// Launch preflight
// ---------------------------------------------------------------------------

// Best-effort export set of an in-bundle binary (symtab-based).  Returns nil
// when the binary has no symbol table to look at.
static NSSet<NSString *> *FNExportSetOfBinary(NSString *path) {
    FNMachO m;
    FNBuffer owned;
    FNError err = FNMachOAnalyzeFile(path.fileSystemRepresentation, &m, &owned);
    if (err != FN_OK || !m.importsAvailable) {
        FNBufferFree(&owned);
        return nil;
    }
    NSMutableSet<NSString *> *set = [NSMutableSet set];
    for (size_t i = 0; i < m.exportCount; i++) {
        [set addObject:[NSString stringWithUTF8String:m.exports[i].name]];
    }
    FNBufferFree(&owned);
    return set.count ? set : nil;
}

static BOOL FNSetHasSymbolFlexible(NSSet<NSString *> *set, NSString *name) {
    if ([set containsObject:name]) return YES;
    if ([name hasPrefix:@"_"]) return [set containsObject:[name substringFromIndex:1]];
    return [set containsObject:[@"_" stringByAppendingString:name]];
}

/// FenestraOverlayManifest.json (built in CI next to the shim frameworks):
/// for frameworks iOS ships in a trimmed form, the macOS-only symbol list -
/// the macOS-minus-iOS SDK .tbd diff.  The preflight uses it to report, up
/// front and per library, which of the app's imports iOS cannot bind at all
/// (dyld names only the first one per launch).  Shape:
/// @{frameworkName: @{@"missingSymbols": NSArray<NSString *>,
///                    @"missingClasses": NSArray<NSString *>}},
/// or @{} when unavailable (older builds, host tests).
+ (NSDictionary<NSString *, NSDictionary *> *)FNOverlayManifest {
    static NSDictionary<NSString *, NSDictionary *> *manifest;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [[[NSBundle.mainBundle.bundlePath
            stringByAppendingPathComponent:@"Fenestra"]
            stringByAppendingPathComponent:@"Shims"]
            stringByAppendingPathComponent:@"FenestraOverlayManifest.json"];
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSDictionary *root = data
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
            : nil;
        if ([root isKindOfClass:NSDictionary.class] &&
            [root[@"frameworks"] isKindOfClass:NSDictionary.class]) {
            manifest = root[@"frameworks"];
        } else {
            manifest = @{};
        }
    });
    return manifest;
}

/// NSSet of the macOS-only symbol names for a trimmed system framework
/// (manifest-cached), or nil when the framework is not in the manifest.
+ (NSSet<NSString *> *)FNMissingSystemSymbolsForFramework:(NSString *)fwName
                                                  cache:(NSMutableDictionary<NSString *, NSSet<NSString *> *> *)cache {
    NSSet<NSString *> *set = cache[fwName];
    if (!set) {
        NSDictionary *entry = [self FNOverlayManifest][fwName];
        if ([entry[@"missingSymbols"] isKindOfClass:NSArray.class]) {
            set = [NSSet setWithArray:entry[@"missingSymbols"]];
        } else {
            set = [NSSet set];
        }
        cache[fwName] = set;
    }
    return set.count ? set : nil;
}

/// Simulate what dyld will do when loading this converted bundle: every
/// mandatory dependency of every Mach-O must resolve (to a file in the bundle
/// or a system library available through the dyld shared cache), and imports
/// bound to in-bundle libraries must exist there (best-effort, symtab-based).
/// Binaries in `skipPaths` (the Fenestra shims) are trusted.
/// Returns the list of blocking problems; empty when the bundle looks loadable.
/// When `symbolGaps` is given it receives <file> -> <library> -> [missing
/// symbol names] (the full, uncapped list for the report UI).
+ (NSArray<NSString *> *)preflightProblemsForBundleAtPath:(NSString *)bundlePath
                                                skipPaths:(NSSet<NSString *> *)skipPaths
                                               symbolGaps:(NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *)symbolGaps {
    bundlePath = FNCanonicalPath(bundlePath);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *problems = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSSet<NSString *> *> *exportCache = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSSet<NSString *> *> *manifestCache = [NSMutableDictionary dictionary];

    NSMutableArray<NSString *> *files = [NSMutableArray array];
    FNCollectFiles(bundlePath, files);
    for (NSString *file in files) {
        if (!FNIsMachOFile(file)) continue;
        NSString *rel = [file substringFromIndex:bundlePath.length + 1];
        if (skipPaths && [skipPaths containsObject:rel]) continue;

        FNMachO m;
        FNBuffer owned;
        FNError err = FNMachOAnalyzeFile(file.fileSystemRepresentation, &m, &owned);
        if (err != FN_OK) { FNBufferFree(&owned); continue; }   // dyld will report these itself
        if (m.cputype != FN_CPU_TYPE_ARM64) {
            FNBufferFree(&owned);
            continue;
        }
        if (m.isEncrypted) {
            if (problems.count < 12) {
                [problems addObject:[NSString stringWithFormat:
                    @"%@: FairPlay-encrypted Mach-O cannot be loaded", rel]];
            }
            FNBufferFree(&owned);
            continue;
        }

        // rpaths of this binary (already rewritten to @loader_path form).
        const char **rpaths = NULL;
        if (m.rpathCount) {
            rpaths = (const char **)malloc(m.rpathCount * sizeof(char *));
            for (size_t i = 0; i < m.rpathCount; i++) rpaths[i] = m.rpaths[i].path;
        }
        NSString *loaderDir = file.stringByDeletingLastPathComponent;
        // The guest executable is the bundle-root binary, so @executable_path
        // and the standard rpaths resolve against the bundle root.
        NSString *execDir = bundlePath;
        size_t combinedCount = m.rpathCount + kFNStandardRPathCount;
        const char **combined = (const char **)malloc(combinedCount * sizeof(char *));
        for (size_t i = 0; i < m.rpathCount; i++) combined[i] = rpaths[i];
        for (size_t i = 0; i < kFNStandardRPathCount; i++) combined[m.rpathCount + i] = kFNStandardRPaths[i];

        for (size_t i = 0; i < m.dylibCount; i++) {
            uint32_t cmd = m.dylibs[i].cmd;
            if (cmd == FN_LC_ID_DYLIB) continue;
            if (cmd == FN_LC_LOAD_WEAK_DYLIB || cmd == FN_LC_LAZY_LOAD_DYLIB) continue;
            const char *dep = m.dylibs[i].path;
            if (problems.count >= 12) break;

            char resolved[FN_MAX_PATH];
            NSString *abs = nil;
            if (FNResolveDyldPath(dep, loaderDir.fileSystemRepresentation,
                                  execDir.fileSystemRepresentation,
                                  combined, combinedCount, resolved, sizeof(resolved))) {
                abs = FNCanonicalPath([NSString stringWithUTF8String:resolved]);
            }
            NSString *target = abs;
            BOOL ok = NO;
            if (!abs) {
                // dyld falls back to /usr/lib and /Library/Frameworks for bare
                // names; treat unresolvable paths as missing.
                ok = NO;
            } else if ([abs hasPrefix:@"/System/Library/"] || [abs hasPrefix:@"/usr/lib/"]) {
                NSString *flat = [FNFlatFrameworkPath(abs) stringByStandardizingPath];
                target = flat;
                ok = dlopen_preflight(flat.fileSystemRepresentation) != 0;
            } else {
                ok = [fm fileExistsAtPath:abs];
                NSString *versionless = ok ? nil : FNVersionlessPath(abs);
                if (!ok && versionless && [fm fileExistsAtPath:versionless]) {
                    ok = YES;
                    target = versionless;
                }
            }
            if (!ok) {
                [problems addObject:[NSString stringWithFormat:
                    @"dyld: Library not loaded: %@\n  Referenced from: %@\n  Reason: image not found (%@)",
                    [NSString stringWithUTF8String:dep], rel, target ?: @"path could not be resolved"]];
                continue;
            }

            // Best-effort symbol coverage.  Three cases:
            //   * in-bundle, trusted (shim/overlay frameworks): skipped - their
            //     symtab lists only the stub symbols, not what they re-export
            //     from the real system frameworks, so a symtab check against
            //     them generates false positives;
            //   * in-bundle, regular dylib: checked against its symbol table;
            //   * system library: checked against FenestraOverlayManifest.json
            //     (the macOS-minus-iOS tbd diff), so the report names ALL the
            //     app's imports the device cannot bind - dyld names only the
            //     first one per launch.
            BOOL targetInBundle = [target hasPrefix:bundlePath];
            BOOL targetTrusted = NO;
            if (targetInBundle && skipPaths) {
                NSString *targetRel = [target substringFromIndex:bundlePath.length + 1];
                targetTrusted = [skipPaths containsObject:targetRel];
            }
            if (m.importsAvailable && targetInBundle && !targetTrusted) {
                NSSet<NSString *> *exports = exportCache[target];
                if (!exports) {
                    exports = FNExportSetOfBinary(target);
                    if (exports) exportCache[target] = exports;
                }
                if (exports) {
                    for (size_t j = 0; j < m.importCount; j++) {
                        FNImport *imp = &m.imports[j];
                        if (imp->weak) continue;
                        uint8_t ord = imp->ordinal;
                        if (ord == FN_SELF_LIBRARY_ORDINAL || ord >= FN_DYNAMIC_LOOKUP_ORDINAL) continue;
                        const FNDylib *depLib = FNMachODylibForOrdinal(&m, ord);
                        if (!depLib) continue;
                        char depResolved[FN_MAX_PATH];
                        if (!FNResolveDyldPath(depLib->path, loaderDir.fileSystemRepresentation,
                                               execDir.fileSystemRepresentation,
                                               combined, combinedCount,
                                               depResolved, sizeof(depResolved))) {
                            continue;
                        }
                        NSString *depAbs = FNCanonicalPath(
                            [NSString stringWithUTF8String:depResolved]);
                        if (![depAbs isEqualToString:target]) continue;
                        NSString *sym = [NSString stringWithUTF8String:imp->name];
                        if (!FNSetHasSymbolFlexible(exports, sym)) {
                            NSString *problem = [NSString stringWithFormat:
                                @"dyld: Symbol not found: %@\n  Referenced from: %@\n  Expected in: %@",
                                sym, rel, [target substringFromIndex:bundlePath.length + 1]];
                            if (problems.count < 12 && ![problems containsObject:problem]) {
                                [problems addObject:problem];
                            }
                            if (symbolGaps) {
                                NSString *libRel =
                                    [target substringFromIndex:bundlePath.length + 1];
                                if (!symbolGaps[rel]) symbolGaps[rel] = [NSMutableDictionary dictionary];
                                if (!symbolGaps[rel][libRel]) symbolGaps[rel][libRel] = [NSMutableArray array];
                                NSMutableArray<NSString *> *list = symbolGaps[rel][libRel];
                                if (list.count < 500 && ![list containsObject:sym]) {
                                    [list addObject:sym];
                                }
                            }
                        }
                    }
                }
            } else if (m.importsAvailable && !targetInBundle) {
                char sysFw[FN_MAX_NAME];
                if (!FNFrameworkNameFromPath(target.fileSystemRepresentation,
                                             sysFw, sizeof(sysFw))) continue;
                NSString *fwKey = @(sysFw);
                NSSet<NSString *> *missing =
                    [self FNMissingSystemSymbolsForFramework:fwKey cache:manifestCache];
                if (!missing) continue;
                for (size_t j = 0; j < m.importCount; j++) {
                    FNImport *imp = &m.imports[j];
                    if (imp->weak) continue;
                    uint8_t ord = imp->ordinal;
                    if (ord == FN_SELF_LIBRARY_ORDINAL || ord >= FN_DYNAMIC_LOOKUP_ORDINAL) continue;
                    const FNDylib *depLib = FNMachODylibForOrdinal(&m, ord);
                    if (!depLib) continue;
                    char depResolved[FN_MAX_PATH];
                    if (!FNResolveDyldPath(depLib->path, loaderDir.fileSystemRepresentation,
                                           execDir.fileSystemRepresentation,
                                           combined, combinedCount,
                                           depResolved, sizeof(depResolved))) {
                        continue;
                    }
                    NSString *depAbs = FNCanonicalPath(
                        [NSString stringWithUTF8String:depResolved]);
                    if (![depAbs isEqualToString:target]) continue;
                    NSString *sym = [NSString stringWithUTF8String:imp->name];
                    if (!FNSetHasSymbolFlexible(missing, sym)) continue;
                    NSMutableArray<NSString *> *list = symbolGaps[rel][target];
                    if (!list) {
                        list = [NSMutableArray array];
                        symbolGaps[rel][target] = list;
                    }
                    if (list.count < 500 && ![list containsObject:sym]) {
                        [list addObject:sym];
                    }
                }
                // Mandatory imports of symbols the device's system library
                // does not export are a real dyld abort, not just a gap.
                // One concise entry per (file, library); the full list is in
                // symbolGaps / the report UI.
                NSMutableArray<NSString *> *list = symbolGaps[rel][target];
                if (list.count) {
                    NSString *problem = [NSString stringWithFormat:
                        @"dyld: Symbol not found: %@\n  Referenced from: %@\n  Expected in: %@\n  (iOS %@ lacks %lu macOS-only symbols this app imports; full list under Missing symbols)",
                        list.firstObject, rel, target, fwKey, (unsigned long)list.count];
                    if (problems.count < 12 && ![problems containsObject:problem]) {
                        [problems addObject:problem];
                    }
                }
            }
        }
        free(combined);
        free(rpaths);
        FNBufferFree(&owned);
    }
    return problems;
}

/// Convenience: nil when the bundle passes the preflight, otherwise a joined
/// dyld-style problem report (also written to the compatibility report).
+ (NSString *)preflightBundleAtPath:(NSString *)bundlePath {
    NSArray *problems = [self preflightProblemsForBundleAtPath:bundlePath skipPaths:nil symbolGaps:nil];
    return problems.count ? [problems componentsJoinedByString:@"\n"] : nil;
}

// ---------------------------------------------------------------------------
// Fenestra dossier (Phase 0 audit / gate G0)
// ---------------------------------------------------------------------------

// Case-insensitive substring search over a bounded buffer (portable: strcasestr
// is not available on every host this file compiles for).
static BOOL FNCasedContains(const char *hay, size_t hayLen, const char *needle) {
    size_t needleLen = strlen(needle);
    if (!needleLen || needleLen > hayLen) return NO;
    for (size_t i = 0; i + needleLen <= hayLen; i++) {
        if (strncasecmp(hay + i, needle, needleLen) == 0) return YES;
    }
    return NO;
}

// Search a byte buffer for `marker` as a substring of a printable,
// NUL-terminated run.  FNMachO keeps segments, not sections, so scanning the
// printable runs of the file-backed __TEXT segment approximates a
// __cstring/__objc_methname scan without new section bookkeeping and avoids
// matching random code bytes.
static BOOL FNBufferHasMarker(const uint8_t *bytes, size_t size, const char *marker) {
    size_t markerLen = strlen(marker);
    if (!markerLen || markerLen > size) return NO;
    BOOL inRun = NO;
    size_t runStart = 0;
    for (size_t i = 0; i <= size; i++) {
        uint8_t c = (i < size) ? bytes[i] : 0;
        BOOL printable = (c >= 0x20 && c < 0x7f);
        if (printable && !inRun) { inRun = YES; runStart = i; }
        if (!printable && inRun) {
            inRun = NO;
            size_t runLen = i - runStart;
            if (runLen >= markerLen &&
                FNCasedContains((const char *)(bytes + runStart), runLen, marker)) {
                return YES;
            }
        }
    }
    return NO;
}

// Does this binary reference `marker` in a dependency path, an imported symbol
// name (symtab / chained fixups, as collected by FNMachOAnalyze), or one of its
// __TEXT string sections?
static BOOL FNMachOHasMarker(FNMachO *m, const char *marker) {
    for (size_t i = 0; i < m->dylibCount; i++) {
        if (FNCasedContains(m->dylibs[i].path, strlen(m->dylibs[i].path), marker)) return YES;
    }
    for (size_t i = 0; i < m->importCount; i++) {
        if (FNCasedContains(m->imports[i].name, strlen(m->imports[i].name), marker)) return YES;
    }
    for (size_t i = 0; i < m->segmentCount; i++) {
        FNSegment *s = &m->segments[i];
        if (strcmp(s->name, "__TEXT") != 0) continue;
        if (s->fileoff >= m->size) continue;
        uint64_t avail = m->size - s->fileoff;
        uint64_t len = s->filesize < avail ? s->filesize : avail;
        if (len && FNBufferHasMarker(m->data + s->fileoff, (size_t)len, marker)) return YES;
    }
    return NO;
}

static BOOL FNHasAnyMarker(FNMachO *m, const char *const *markers, size_t count) {
    for (size_t i = 0; i < count; i++) {
        if (FNMachOHasMarker(m, markers[i])) return YES;
    }
    return NO;
}

// Unity scripting backend: IL2CPP (AOT) is the good scenario, Mono brings a
// JIT requirement that is fatal on JIT-less devices.
static const char *const kFNIl2CppMarkers[] = { "GameAssembly", "libil2cpp", "_il2cpp_" };
static const char *const kFNMonoJitMarkers[] = { "libmonobdwgc", "MonoBleedingEdge", "mono_jit_init" };
static const char *const kFNUnityMarkers[] = { "UnityPlayer", "UnityFramework", "UnityAppController" };
// Graphics.
static const char *const kFNMetalMarkers[] = { "MTLDevice", "CAMetalLayer", "MTKView" };
static const char *const kFNOpenGLMarkers[] = { "NSOpenGLView", "CGLChoosePixelFormat", "libGL" };
static const char *const kFNSDL2Markers[] = { "SDL_Init", "SDL_" };
// Windowing / event loop.
static const char *const kFNAppKitMarkers[] = { "NSApplication", "NSWindow" };
static const char *const kFNCVDisplayLinkMarkers[] = { "CVDisplayLink" };
// Audio.
static const char *const kFNAudioUnitMarkers[] = { "AudioUnit", "AudioComponent" };
static const char *const kFNAVFoundationMarkers[] = { "AVFoundation", "AVAudio" };
static const char *const kFNOpenALMarkers[] = { "OpenAL", "alcOpenDevice" };
// Input.
static const char *const kFNGameControllerMarkers[] = { "GCController", "GameController" };
static const char *const kFNIOHidMarkers[] = { "IOHID" };

#define FN_MARKER_COUNT(a) (sizeof(a) / sizeof((a)[0]))

// One short line for the report summary: the dossier verdict a user sees
// without opening the full JSON.
static NSString *FNDossierVerdictLine(NSDictionary *dossier) {
    if (![dossier isKindOfClass:NSDictionary.class]) return nil;
    NSString *backend = dossier[@"unityBackend"] ?: @"unknown";
    NSDictionary *gfx = [dossier[@"graphics"] isKindOfClass:NSDictionary.class]
        ? dossier[@"graphics"] : @{};
    NSString *graphics = [gfx[@"desktopOpenGL"] boolValue] ? @"desktop OpenGL"
                       : [gfx[@"metal"] boolValue] ? @"Metal"
                       : [gfx[@"sdl2"] boolValue] ? @"SDL2" : @"unknown";
    NSDictionary *gates = [dossier[@"gates"] isKindOfClass:NSDictionary.class]
        ? dossier[@"gates"] : @{};
    return [NSString stringWithFormat:
        @"dossier: Unity %@, %@; gates: G0.1 arm64 %@, G0.2 jit %@, G0.3 graphics %@, G0.4 helpers %@",
        backend, graphics,
        gates[@"g0_1_arm64"] ?: @"unknown",
        gates[@"g0_2_jit"] ?: @"unknown",
        gates[@"g0_3_graphics"] ?: @"unknown",
        gates[@"g0_4_helpers"] ?: @"unknown"];
}

+ (NSDictionary *)buildDossierForBundleAtPath:(NSString *)bundlePath {
    bundlePath = FNCanonicalPath(bundlePath);
    NSFileManager *fm = NSFileManager.defaultManager;

    BOOL sawAnalyzed = NO;
    BOOL sawArm64 = NO;
    BOOL sawEncrypted = NO;
    BOOL backendIl2cpp = NO;
    BOOL backendMonoJit = NO;
    BOOL sawUnityAny = NO;
    BOOL gfxMetal = NO;
    BOOL gfxOpenGL = NO;
    BOOL gfxSDL2 = NO;
    BOOL winAppKit = NO;
    BOOL winCVDisplayLink = NO;
    BOOL audioAudioUnit = NO;
    BOOL audioAVFoundation = NO;
    BOOL audioOpenAL = NO;
    BOOL inputGameController = NO;
    BOOL inputIOHid = NO;

    // The Fenestra shim frameworks must not influence the dossier: their
    // stubs/overlays mention macOS-only API names (NSOpenGLView,
    // CGLChoosePixelFormat, ...) even when the app itself never touches them.
    NSMutableSet<NSString *> *skipPrefixes = [NSMutableSet set];
    NSString *fwRoot = [bundlePath stringByAppendingPathComponent:@"Frameworks"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:fwRoot error:nil] ?: @[]) {
        if (![name.pathExtension isEqualToString:@"framework"]) continue;
        NSDictionary *fwInfo = [NSDictionary dictionaryWithContentsOfFile:
            [[fwRoot stringByAppendingPathComponent:name]
                stringByAppendingPathComponent:@"Info.plist"]];
        if (![fwInfo[@"FenestraShim"] boolValue]) continue;
        [skipPrefixes addObject:[[fwRoot stringByAppendingPathComponent:name]
            stringByAppendingPathComponent:@""]];
    }

    NSMutableArray<NSString *> *files = [NSMutableArray array];
    FNCollectFiles(bundlePath, files);
    for (NSString *file in files) {
        if (!FNIsMachOFile(file)) continue;
        BOOL skipped = NO;
        for (NSString *prefix in skipPrefixes) {
            if ([file hasPrefix:prefix]) { skipped = YES; break; }
        }
        if (skipped) continue;
        FNMachO m;
        FNBuffer owned;
        FNError err = FNMachOAnalyzeFile(file.fileSystemRepresentation, &m, &owned);
        if (err != FN_OK) { FNBufferFree(&owned); continue; }
        sawAnalyzed = YES;
        if (m.isEncrypted) sawEncrypted = YES;
        if (m.cputype == FN_CPU_TYPE_ARM64) sawArm64 = YES;
        if (FNHasAnyMarker(&m, kFNIl2CppMarkers, FN_MARKER_COUNT(kFNIl2CppMarkers))) backendIl2cpp = YES;
        if (FNHasAnyMarker(&m, kFNMonoJitMarkers, FN_MARKER_COUNT(kFNMonoJitMarkers))) backendMonoJit = YES;
        if (FNHasAnyMarker(&m, kFNUnityMarkers, FN_MARKER_COUNT(kFNUnityMarkers))) sawUnityAny = YES;
        if (FNHasAnyMarker(&m, kFNMetalMarkers, FN_MARKER_COUNT(kFNMetalMarkers))) gfxMetal = YES;
        if (FNHasAnyMarker(&m, kFNOpenGLMarkers, FN_MARKER_COUNT(kFNOpenGLMarkers))) gfxOpenGL = YES;
        if (FNHasAnyMarker(&m, kFNSDL2Markers, FN_MARKER_COUNT(kFNSDL2Markers))) gfxSDL2 = YES;
        if (FNHasAnyMarker(&m, kFNAppKitMarkers, FN_MARKER_COUNT(kFNAppKitMarkers))) winAppKit = YES;
        if (FNHasAnyMarker(&m, kFNCVDisplayLinkMarkers, FN_MARKER_COUNT(kFNCVDisplayLinkMarkers))) winCVDisplayLink = YES;
        if (FNHasAnyMarker(&m, kFNAudioUnitMarkers, FN_MARKER_COUNT(kFNAudioUnitMarkers))) audioAudioUnit = YES;
        if (FNHasAnyMarker(&m, kFNAVFoundationMarkers, FN_MARKER_COUNT(kFNAVFoundationMarkers))) audioAVFoundation = YES;
        if (FNHasAnyMarker(&m, kFNOpenALMarkers, FN_MARKER_COUNT(kFNOpenALMarkers))) audioOpenAL = YES;
        if (FNHasAnyMarker(&m, kFNGameControllerMarkers, FN_MARKER_COUNT(kFNGameControllerMarkers))) inputGameController = YES;
        if (FNHasAnyMarker(&m, kFNIOHidMarkers, FN_MARKER_COUNT(kFNIOHidMarkers))) inputIOHid = YES;
        FNMachOFree(&m);
        FNBufferFree(&owned);
    }

    // Helper processes on the bundle side (nothing of this can be launched on
    // iOS): XPC services, extension plugs, helper tools, nested app bundles.
    NSMutableArray<NSString *> *helperDetails = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:
            [bundlePath stringByAppendingPathComponent:@"Contents/XPCServices"]
            error:nil] ?: @[]) {
        if ([name.pathExtension isEqualToString:@"xpc"]) {
            [helperDetails addObject:
                [@"Contents/XPCServices/" stringByAppendingString:name]];
        }
    }
    for (NSString *name in [fm contentsOfDirectoryAtPath:
            [bundlePath stringByAppendingPathComponent:@"Contents/PlugIns"]
            error:nil] ?: @[]) {
        if ([name.pathExtension isEqualToString:@"appex"]) {
            [helperDetails addObject:
                [@"Contents/PlugIns/" stringByAppendingString:name]];
        }
    }
    for (NSString *name in [fm contentsOfDirectoryAtPath:
            [bundlePath stringByAppendingPathComponent:@"Contents/Helpers"]
            error:nil] ?: @[]) {
        [helperDetails addObject:
            [@"Contents/Helpers/" stringByAppendingString:name]];
    }
    for (NSString *file in files) {
        if (file.length <= bundlePath.length + 1) continue;
        NSString *rel = [file substringFromIndex:bundlePath.length + 1];
        NSRange nested = [rel rangeOfString:@".app/Contents/MacOS/"];
        if (nested.location == NSNotFound) continue;
        NSString *nestedApp = [rel substringToIndex:nested.location + 4];
        if (![helperDetails containsObject:nestedApp]) [helperDetails addObject:nestedApp];
    }
    BOOL helpersFound = helperDetails.count > 0;

    // Mono wins over IL2CPP when both engines are bundled: the JIT
    // requirement is the risk that decides the gate.
    NSString *unityBackend = @"none";
    if (backendMonoJit) {
        unityBackend = @"monoJit";
    } else if (backendIl2cpp) {
        unityBackend = @"il2cpp";
    } else if (!sawAnalyzed) {
        unityBackend = @"unknown";
    }

    NSString *g0_1 = @"unknown";
    if (sawAnalyzed) g0_1 = (sawArm64 && !sawEncrypted) ? @"pass" : @"fail";
    // G0.2: JIT availability is a runtime property (StikDebug etc.), static
    // analysis can only see the requirement.  Mirrors app_audit.py: monoJit
    // is a warning to prepare for, not a static failure.
    NSString *g0_2 = @"pass";
    if (backendMonoJit) g0_2 = @"warning";
    else if (!sawAnalyzed) g0_2 = @"unknown";
    // G0.3: Metal presence wins over desktop-GL markers - Unity ships both
    // code paths in one binary and picks Metal at runtime (same rule as
    // app_audit.py _evaluate_gates).
    NSString *g0_3 = @"unknown";
    if (gfxMetal) g0_3 = (gfxOpenGL ? @"warning" : @"pass");
    else if (gfxOpenGL) g0_3 = @"fail";
    NSString *g0_4 = helpersFound ? @"warning" : @"pass";

    NSMutableArray<NSString *> *blockers = [NSMutableArray array];
    if (sawAnalyzed && !sawArm64) {
        [blockers addObject:
            @"error: no arm64 (Apple Silicon) slice found - Fenestra runs arm64 apps only"];
    }
    if (sawEncrypted) {
        [blockers addObject:
            @"error: FairPlay-encrypted Mach-O found - Fenestra needs a decrypted app"];
    }
    if (backendMonoJit) {
        [blockers addObject:
            @"warning: Unity Mono JIT backend detected (libmonobdwgc/MonoBleedingEdge/mono_jit_init) "
             "- launch requires an available JIT (e.g. StikDebug); fails on JIT-less devices"];
    }
    if (gfxOpenGL && gfxMetal) {
        [blockers addObject:
            @"warning: desktop OpenGL markers found alongside Metal (NSOpenGLView/CGLChoosePixelFormat/libGL) "
             "- Unity ships both paths and picks Metal at runtime"];
    } else if (gfxOpenGL) {
        [blockers addObject:
            @"error: desktop OpenGL detected without any Metal markers (NSOpenGLView/CGLChoosePixelFormat/libGL) "
             "- desktop GL does not exist on iOS, a render replacement would be needed"];
    }
    if (helpersFound) {
        [blockers addObject:[NSString stringWithFormat:
            @"warning: helper bundles are present but cannot be launched on iOS: %@",
            [helperDetails componentsJoinedByString:@", "]]];
    }
    if (sawUnityAny && !backendIl2cpp && !backendMonoJit) {
        [blockers addObject:
            @"warning: Unity detected but the scripting backend could not be determined"];
    }

    return @{
        @"unityBackend": unityBackend,
        @"graphics": @{
            @"metal": @(gfxMetal),
            @"desktopOpenGL": @(gfxOpenGL),
            @"sdl2": @(gfxSDL2),
        },
        @"windowing": @{
            @"appKit": @(winAppKit),
            @"cvDisplayLink": @(winCVDisplayLink),
        },
        @"audio": @{
            @"audioUnit": @(audioAudioUnit),
            @"avFoundation": @(audioAVFoundation),
            @"openAL": @(audioOpenAL),
        },
        @"input": @{
            @"gameController": @(inputGameController),
            @"ioHid": @(inputIOHid),
        },
        @"helpers": @{
            @"found": @(helpersFound),
            @"details": helperDetails,
        },
        @"gates": @{
            @"g0_1_arm64": g0_1,
            @"g0_2_jit": g0_2,
            @"g0_3_graphics": g0_3,
            @"g0_4_helpers": g0_4,
        },
        @"blockers": blockers,
    };
}

+ (BOOL)convertMacAppAtPath:(NSString *)macApp
              intoPayloadAt:(NSString *)payload
                      error:(NSError **)error {
    macApp = FNCanonicalPath(macApp);
    payload = FNCanonicalPath(payload);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *contents = [macApp stringByAppendingPathComponent:@"Contents"];
    NSDictionary *srcInfo = [NSDictionary dictionaryWithContentsOfFile:
        [contents stringByAppendingPathComponent:@"Info.plist"]];
    NSString *exeName = srcInfo[@"CFBundleExecutable"];
    if (!srcInfo || !exeName.length) {
        if (error) *error = FNMakeError(FN_ERR_PLIST,
            @"Info.plist of the macOS app is missing or has no CFBundleExecutable.");
        return NO;
    }

    NSString *dest = [payload stringByAppendingPathComponent:macApp.lastPathComponent];
    [fm removeItemAtPath:dest error:nil];
    if (![fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:error]) return NO;

    // 1. Preserve the complete macOS layout (including symlinks/versioned frameworks).
    if (!FNCopyPreservingLinks(contents, [dest stringByAppendingPathComponent:@"Contents"], error)) return NO;

    // 2. Frameworks live at the root (iOS-visible), Contents/Frameworks is a link.
    NSString *contentsFw = [dest stringByAppendingPathComponent:@"Contents/Frameworks"];
    NSString *rootFw = [dest stringByAppendingPathComponent:@"Frameworks"];
    NSDictionary *fwAttr = [fm attributesOfItemAtPath:contentsFw error:nil];
    NSString *fwType = fwAttr[NSFileType];
    if ([fwType isEqualToString:NSFileTypeSymbolicLink]) {
        // Already-converted bundle: keep the root Frameworks directory if the
        // source has one, then replace the link with a fresh one.
        [fm removeItemAtPath:contentsFw error:nil];
        NSString *srcRootFw = [macApp stringByAppendingPathComponent:@"Frameworks"];
        if ([fm fileExistsAtPath:srcRootFw]) {
            if (!FNCopyPreservingLinks(srcRootFw, rootFw, error)) return NO;
        }
    } else if ([fwType isEqualToString:NSFileTypeDirectory]) {
        if (![fm moveItemAtPath:contentsFw toPath:rootFw error:error]) return NO;
    }
    if (![fm fileExistsAtPath:rootFw]) {
        if (![fm createDirectoryAtPath:rootFw withIntermediateDirectories:YES
                            attributes:nil error:error]) {
            return NO;
        }
    }
    [fm removeItemAtPath:contentsFw error:nil];
    [fm createSymbolicLinkAtPath:contentsFw withDestinationPath:@"../Frameworks" error:nil];

    // 3. Root executable: the copy LiveContainer/ZSign/NSBundle see and launch.
    NSString *srcExe = [contents stringByAppendingPathComponent:
        [@"MacOS" stringByAppendingPathComponent:exeName]];
    NSString *rootExe = [dest stringByAppendingPathComponent:exeName];
    NSString *srcExeResolved = srcExe.stringByResolvingSymlinksInPath;
    if (![fm fileExistsAtPath:srcExeResolved]) {
        if (error) *error = FNMakeError(FN_ERR_PLIST,
            [NSString stringWithFormat:@"Contents/MacOS/%@ is missing.", exeName]);
        return NO;
    }
    [fm removeItemAtPath:rootExe error:nil];
    if (![fm copyItemAtPath:srcExeResolved toPath:rootExe error:error]) return NO;

    // 4. Resources mirror for iOS tooling that expects <bundle>/Resources.
    NSString *srcRes = [dest stringByAppendingPathComponent:@"Contents/Resources"];
    NSString *rootRes = [dest stringByAppendingPathComponent:@"Resources"];
    if ([fm fileExistsAtPath:srcRes]) {
        [fm removeItemAtPath:rootRes error:nil];
        [fm createSymbolicLinkAtPath:rootRes withDestinationPath:@"Contents/Resources" error:nil];
    }

    // 5. Install Fenestra shim frameworks.
    NSString *fenestraDir = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Fenestra"];
    NSString *shimsDir = [fenestraDir stringByAppendingPathComponent:@"Shims"];
    NSMutableDictionary<NSString *, NSString *> *shimTargets = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *shimsInstalled = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:shimsDir error:nil] ?: @[]) {
        if (![name.pathExtension isEqualToString:@"framework"]) continue;
        NSString *src = [shimsDir stringByAppendingPathComponent:name];
        NSString *dst = [rootFw stringByAppendingPathComponent:name];
        [fm removeItemAtPath:dst error:nil];
        if (![fm copyItemAtPath:src toPath:dst error:nil]) continue;
        NSString *stem = [name substringToIndex:name.length - @".framework".length];
        shimTargets[stem] = [NSString stringWithFormat:@"@rpath/%@/%@", name, stem];
        [shimsInstalled addObject:name];
    }
    // Cocoa is an umbrella for AppKit; the AppKit shim re-exports Foundation.
    if (shimTargets[@"AppKit"]) shimTargets[@"Cocoa"] = shimTargets[@"AppKit"];

    // 6. Drop-in iOS replacements for bundled macOS dylibs/frameworks.
    //    A replacement may be a bare dylib/framework binary (same file name) or a
    //    complete .framework directory.  Replaced files are not patched again:
    //    they are already built for iOS and may be signed.
    NSString *replDir = [fenestraDir stringByAppendingPathComponent:@"Replacements"];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    NSMutableArray<NSString *> *replacementNotes = [NSMutableArray array];
    NSMutableSet<NSString *> *replacedFiles = [NSMutableSet set];

    // macOS-only sub-bundles are preserved and their Mach-O files are retargeted,
    // but LiveContainer has no way to launch them as iOS extensions/helpers.
    for (NSString *sub in @[@"PlugIns", @"XPCServices", @"Helpers", @"LoginItems"]) {
        NSString *dir = [[dest stringByAppendingPathComponent:@"Contents"]
            stringByAppendingPathComponent:sub];
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:dir error:nil];
        if (entries.count) {
            [notes addObject:[NSString stringWithFormat:
                @"Contents/%@ is preserved but macOS extensions/helpers cannot be launched on iOS",
                sub]];
        }
    }

    for (NSString *name in [fm contentsOfDirectoryAtPath:replDir error:nil] ?: @[]) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"framework"]) continue;
        NSString *srcFw = [replDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:srcFw isDirectory:&isDir] || !isDir) continue;
        NSString *dstFw = [rootFw stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:dstFw]) continue;
        [fm removeItemAtPath:dstFw error:nil];
        if ([fm copyItemAtPath:srcFw toPath:dstFw error:nil]) {
            NSString *note = [NSString stringWithFormat:@"replaced %@ with an iOS build", name];
            [replacementNotes addObject:note];
            [notes addObject:note];
            NSMutableArray<NSString *> *fwFiles = [NSMutableArray array];
            FNCollectFiles(dstFw, fwFiles);
            [replacedFiles addObjectsFromArray:fwFiles];
        }
    }

    NSMutableArray<NSString *> *allFiles = [NSMutableArray array];
    FNCollectFiles(dest, allFiles);
    for (NSString *full in allFiles) {
        NSString *base = full.lastPathComponent;
        NSString *candidate = [replDir stringByAppendingPathComponent:base];
        BOOL candidateIsDir = NO;
        if (![fm fileExistsAtPath:candidate isDirectory:&candidateIsDir] || candidateIsDir) continue;
        BOOL isDylib = [full.pathExtension.lowercaseString isEqualToString:@"dylib"];
        BOOL isFrameworkBinary = FNIsFrameworkBinaryPath(full);
        if (!isDylib && !isFrameworkBinary) continue;
        [fm removeItemAtPath:full error:nil];
        if ([fm copyItemAtPath:candidate toPath:full error:nil]) {
            NSString *note = [NSString stringWithFormat:@"replaced %@ with an iOS build", base];
            [replacementNotes addObject:note];
            [notes addObject:note];
            [replacedFiles addObject:full];
        }
    }

    // 7. Rewrite and retarget every remaining Mach-O.
    NSString *execDir = [dest stringByAppendingPathComponent:@"Contents/MacOS"];
    NSMutableArray<NSDictionary *> *binaries = [NSMutableArray array];
    NSMutableArray<NSString *> *intelOnly = [NSMutableArray array];
    NSMutableArray<NSString *> *encrypted = [NSMutableArray array];
    NSMutableArray<NSString *> *unresolvedAll = [NSMutableArray array];
    NSMutableArray<NSString *> *patchErrors = [NSMutableArray array];
    int patchedCount = 0;

    for (NSString *full in allFiles) {
        if (!FNIsMachOFile(full)) continue;
        if ([replacedFiles containsObject:full]) continue;   // already an iOS build
        BOOL isShim = NO;
        for (NSString *name in shimsInstalled) {
            NSString *prefix = [rootFw stringByAppendingPathComponent:
                [name stringByAppendingString:@"/"]];
            if ([full hasPrefix:prefix]) { isShim = YES; break; }
        }
        if (isShim) continue;

        FNFileOutcome *out = [FNFileOutcome new];
        NSString *perr = FNPatchBinary(full, dest, execDir, macApp, shimTargets, out);
        if (perr) { [patchErrors addObject:perr]; continue; }
        if (!out.analyzed) continue;   // false-positive magic bytes, not a Mach-O
        if (!out.hasArm64) {
            [intelOnly addObject:[full substringFromIndex:dest.length + 1]];
            continue;
        }
        if (out.encrypted) {
            [encrypted addObject:[full substringFromIndex:dest.length + 1]];
        }
        if (out.patched) patchedCount++;
        [unresolvedAll addObjectsFromArray:out.unresolved];
        [notes addObjectsFromArray:out.notes];
        [binaries addObject:@{
            @"path": [full substringFromIndex:dest.length + 1],
            @"patched": @(out.patched),
            @"fat": @(out.isFat),
            @"platformPatched": @(out.platformPatched),
            @"depsRewritten": @(out.depsRewritten),
            @"weakLinked": @(out.weakLinked),
            @"rpathsAdded": @(out.rpathsAdded),
            @"unresolved": out.unresolved ?: @[],
            @"blocking": out.blocking ?: @[],
            @"notes": out.notes ?: @[],
        }];
    }

    if (patchErrors.count) {
        if (error) *error = FNMakeError(FN_ERR_PATCH, [patchErrors componentsJoinedByString:@"\n"]);
        return NO;
    }

    // The main executable must have been patched, otherwise nothing will run.
    if ([encrypted containsObject:exeName]) {
        if (error) *error = FNMakeError(FN_ERR_PATCH,
            @"The main executable is encrypted (FairPlay). Fenestra needs a decrypted arm64 app.");
        return NO;
    }
    BOOL mainPatched = NO;
    for (NSDictionary *b in binaries) {
        if ([b[@"path"] isEqualToString:exeName] && [b[@"patched"] boolValue]) {
            mainPatched = YES;
            break;
        }
    }
    if (!mainPatched) {
        if (error) *error = FNMakeError(FN_ERR_NO_ARM64,
            @"This macOS app has no arm64 (Apple Silicon) main executable. "
             "Fenestra only runs arm64 apps.");
        return NO;
    }

    // 8. Launch preflight: simulate dyld over the converted bundle.  Blocking
    //    problems end up in the report and are re-checked at launch, so the
    //    user gets a precise error instead of a SIGKILL on a NULL symbol.
    NSMutableArray<NSString *> *blockingAll = [NSMutableArray array];
    for (NSDictionary *b in binaries) {
        [blockingAll addObjectsFromArray:b[@"blocking"] ?: @[]];
    }
    NSMutableSet<NSString *> *skipPaths = [NSMutableSet set];
    for (NSString *name in shimsInstalled) {
        NSString *fwDir = [rootFw stringByAppendingPathComponent:name];
        NSMutableArray<NSString *> *fwFiles = [NSMutableArray array];
        FNCollectFiles(fwDir, fwFiles);
        for (NSString *f in fwFiles) {
            [skipPaths addObject:[f substringFromIndex:dest.length + 1]];
        }
    }
    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *symbolGaps =
        [NSMutableDictionary dictionary];
    NSArray<NSString *> *preflightProblems =
        [self preflightProblemsForBundleAtPath:dest skipPaths:skipPaths symbolGaps:symbolGaps];
    for (NSString *p in preflightProblems) [blockingAll addObject:p];
    BOOL preflightOK = (blockingAll.count == 0);

    // Full per-library list of missing symbols (uncapped apart from a
    // generous safety cap), for the report UI: dyld only names the first one
    // per launch, and "fix one, relaunch, see the next" would take forever.
    NSUInteger totalMissingSymbols = 0;
    NSMutableArray<NSDictionary *> *symbolGapEntries = [NSMutableArray array];
    for (NSString *fileRel in symbolGaps) {
        for (NSString *libRel in symbolGaps[fileRel]) {
            NSArray<NSString *> *syms = symbolGaps[fileRel][libRel];
            totalMissingSymbols += syms.count;
            [symbolGapEntries addObject:@{
                @"file": fileRel,
                @"library": libRel,
                @"count": @(syms.count),
                @"symbols": syms,
            }];
        }
    }

    // 8b. Phase-0 dossier: the Unity backend / graphics / gates verdict the
    //     user sees immediately, computed on-device from the converted bundle.
    NSDictionary *dossier = [self buildDossierForBundleAtPath:dest];

    // 8. iOS-ified Info.plist at the bundle root.  Contents/Info.plist stays original.
    NSMutableDictionary *info = [srcInfo mutableCopy];
    [info removeObjectsForKeys:@[
        @"LSMinimumSystemVersion", @"LSMinimumSystemVersionByArchitecture",
        @"LSApplicationCategoryType",
        @"NSMainNibFile", @"NSMainStoryboardFile",
        @"CFBundleSupportedPlatforms", @"DTPlatformName", @"DTSDKName", @"DTPlatformVersion",
        @"DTSDKBuild", @"DTCompiler", @"BuildMachineOSBuild", @"LSEnvironment",
        @"CFBundleIconFile",
    ]];
    // NSPrincipalClass is deliberately KEPT: sharedApplication instantiates
    // the guest's principal class (e.g. Unity's PlayerApplication) from it
    // when it subclasses the shim NSApplication.  Keeping it is safe because
    // [NSApp run] passes the explicit FNUIApplication principal class to
    // UIApplicationMain, so UIKit never adopts the guest's class itself.
    info[@"CFBundleExecutable"] = exeName;
    if (!info[@"CFBundleVersion"]) info[@"CFBundleVersion"] = @"1";
    if (!info[@"CFBundleShortVersionString"])
        info[@"CFBundleShortVersionString"] = info[@"CFBundleVersion"];
    if (!info[@"CFBundleName"])
        info[@"CFBundleName"] = [exeName stringByDeletingPathExtension];
    if (!info[@"CFBundleDisplayName"])
        info[@"CFBundleDisplayName"] = info[@"CFBundleName"];
    if (!info[@"CFBundleInfoDictionaryVersion"])
        info[@"CFBundleInfoDictionaryVersion"] = @"6.0";
    info[@"CFBundleSupportedPlatforms"] = @[@"iPhoneOS"];
    info[@"MinimumOSVersion"] = @"15.0";
    info[@"UIDeviceFamily"] = @[@1, @2];
    info[@"CFBundlePackageType"] = @"APPL";
    info[@"LSRequiresIPhoneOS"] = @YES;
    info[@"FNConvertedFromMacOS"] = @YES;
    if (unresolvedAll.count) {
        info[@"FNUnresolvedMacFrameworks"] = [[NSSet setWithArray:unresolvedAll] allObjects];
    }
    if (notes.count) info[@"FNConversionNotes"] = notes;

    // 9. Machine-readable compatibility report (also shown in the app UI).
    //    "canLaunch"/"likelyRunnable" come from the preflight, not from hope.
    NSSet<NSString *> *unresolvedSet = [NSSet setWithArray:unresolvedAll];
    NSString *summaryText;
    if (!preflightOK) {
        summaryText = [NSString stringWithFormat:
            @"Blocked: %@", blockingAll.firstObject];
    } else if (unresolvedSet.count) {
        summaryText = [NSString stringWithFormat:
            @"%d binaries converted, %lu optional (weak) dependencies unresolved",
            patchedCount, (unsigned long)unresolvedSet.count];
    } else {
        summaryText = [NSString stringWithFormat:
            @"%d binaries converted, preflight passed with no blocking problems",
            patchedCount];
    }
    NSString *dossierLine = FNDossierVerdictLine(dossier);
    if (dossierLine.length) {
        summaryText = [summaryText stringByAppendingFormat:@"\n%@", dossierLine];
    }
    info[@"FNReportSummary"] = summaryText;
    if (![info writeToFile:[dest stringByAppendingPathComponent:@"Info.plist"] atomically:YES]) {
        if (error) *error = FNMakeError(FN_ERR_INFO_WRITE, @"Could not write the converted Info.plist.");
        return NO;
    }

    // 8c. Sanitize the preserved macOS Contents/Info.plist.  LiveContainer's
    // initWithPathForMainBundle: creates a raw CFBundle from the bundle URL,
    // and CFBundle applies macOS layout rules to a bundle that has
    // Contents/Info.plist — so the RAW main-bundle dictionary (which UIKit's
    // scene connect reads, bypassing -[NSBundle objectForInfoDictionaryKey:])
    // comes from THIS file, not from the iOS-ified root plist.  The
    // 2026-12-04 device log proved it: the shim's NSBundle-level filter said
    // "filtered: yes" while the raw CFBundle dict still carried
    // NSMainNibFile=MainMenu, and UIKit died in "Could not load NIB".  Strip
    // the macOS-only launch keys here; every other key (UnityBuildNumber,
    // identifiers, resources) stays for the guest's own use.  NSPrincipalClass
    // stays too — sharedApplication instantiates the guest principal class.
    NSString *contentsInfoPath =
        [dest stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSMutableDictionary *contentsInfo =
        [NSMutableDictionary dictionaryWithContentsOfFile:contentsInfoPath];
    if (contentsInfo) {
        [contentsInfo removeObjectsForKeys:@[
            @"NSMainNibFile", @"NSMainStoryboardFile",
            @"NSAppleScriptEnabled", @"NSAppleEventsUsageDescription",
        ]];
        if (![contentsInfo writeToFile:contentsInfoPath atomically:YES]) {
            if (error) *error = FNMakeError(FN_ERR_INFO_WRITE,
                @"Could not sanitize Contents/Info.plist for launch.");
            return NO;
        }
    }

    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    NSString *convertedAt = [iso stringFromDate:NSDate.date];
    NSDictionary *report = @{
        @"formatVersion": @4,
        @"convertedAt": convertedAt,
        @"source": macApp.lastPathComponent,
        @"executable": exeName,
        @"summary": @{
            @"canLaunch": @(preflightOK),
            @"likelyRunnable": @(preflightOK && unresolvedSet.count == 0 && totalMissingSymbols == 0),
            @"preflightPassed": @(preflightOK),
            @"binariesPatched": @(patchedCount),
            @"intelOnlyBinaries": intelOnly,
            @"encryptedBinaries": encrypted,
            @"unresolvedDependencyCount": @(unresolvedSet.count),
            @"unresolvedDependencies": unresolvedSet.allObjects,
            @"blockingProblemCount": @(blockingAll.count),
            @"blockingProblems": blockingAll,
            @"missingSymbolCount": @(totalMissingSymbols),
            @"shimsInstalled": shimsInstalled,
            @"replacements": replacementNotes,
            @"notes": notes,
            @"text": summaryText,
        },
        @"symbolGaps": symbolGapEntries,
        @"binaries": binaries,
        @"dossier": dossier,
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:report
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (!json || ![json writeToFile:
            [dest stringByAppendingPathComponent:@"FNCompatibilityReport.json"] atomically:YES]) {
        if (error) *error = FNMakeError(FN_ERR_REPORT, @"Could not write FNCompatibilityReport.json.");
        return NO;
    }
    return YES;
}

+ (BOOL)convertExtractedMacAppInDirectory:(NSString *)directory
                            intoPayloadAt:(NSString *)payload
                                    error:(NSError **)error {
    NSString *app = [self findMacAppBundleInDirectory:directory];
    if (!app) {
        if (error) *error = FNMakeError(FN_ERR_NO_BUNDLE, @"No macOS .app bundle found in the archive.");
        return NO;
    }
    return [self convertMacAppAtPath:app intoPayloadAt:payload error:error];
}

+ (NSString *)canonicalPath:(NSString *)path {
    if (path.length == 0) return path;
    return [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
}

+ (NSDictionary *)repreflightInstalledBundleAtPath:(NSString *)bundlePath {
    NSDictionary *report = [self compatibilityReportForBundleAtPath:bundlePath];
    if (!report) return nil;
    NSMutableDictionary *mutableReport = [report mutableCopy];
    NSMutableDictionary *summary =
        [(report[@"summary"] ?: @{}) mutableCopy];
    NSFileManager *fm = NSFileManager.defaultManager;

    // Trust the Fenestra shim/overlay frameworks.  They are installed into
    // the bundle's Frameworks/ dir and marked FenestraShim in their
    // Info.plist; their symtab lists only the stub symbols, not what they
    // re-export from the real system frameworks, so a symtab coverage check
    // against them would produce false positives.
    NSMutableSet<NSString *> *skipPaths = [NSMutableSet set];
    NSString *fwRoot = [bundlePath stringByAppendingPathComponent:@"Frameworks"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:fwRoot error:nil] ?: @[]) {
        if (![name.pathExtension isEqualToString:@"framework"]) continue;
        NSString *fwDir = [fwRoot stringByAppendingPathComponent:name];
        NSDictionary *fwInfo = [NSDictionary dictionaryWithContentsOfFile:
            [fwDir stringByAppendingPathComponent:@"Info.plist"]];
        if (![fwInfo[@"FenestraShim"] boolValue]) continue;
        NSMutableArray<NSString *> *fwFiles = [NSMutableArray array];
        FNCollectFiles(fwDir, fwFiles);
        for (NSString *f in fwFiles) {
            [skipPaths addObject:[f substringFromIndex:bundlePath.length + 1]];
        }
    }

    NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *symbolGaps =
        [NSMutableDictionary dictionary];
    NSArray<NSString *> *problems =
        [self preflightProblemsForBundleAtPath:bundlePath skipPaths:skipPaths symbolGaps:symbolGaps];

    // Merge with the blocking problems recorded at conversion time (they stay
    // - a problem at conversion time does not disappear because the file
    // layout moved), deduplicated.
    NSMutableArray<NSString *> *blockingAll =
        [NSMutableArray arrayWithArray:summary[@"blockingProblems"] ?: @[]];
    for (NSString *p in problems) {
        if (![blockingAll containsObject:p]) [blockingAll addObject:p];
    }
    NSSet<NSString *> *unresolved =
        [NSSet setWithArray:summary[@"unresolvedDependencies"] ?: @[]];
    BOOL preflightOK = (blockingAll.count == 0);

    // Merge the symbol gaps found at the installed location into the report
    // (system-framework gaps depend on the device, so they are recomputed).
    NSMutableArray<NSDictionary *> *gapEntries =
        [NSMutableArray arrayWithArray:report[@"symbolGaps"] ?: @[]];
    NSUInteger totalMissingSymbols = 0;
    for (NSDictionary *e in gapEntries) {
        totalMissingSymbols += [e[@"count"] ?: @0 unsignedIntegerValue];
    }
    for (NSString *fileRel in symbolGaps) {
        for (NSString *libRel in symbolGaps[fileRel]) {
            NSArray<NSString *> *syms = symbolGaps[fileRel][libRel];
            if (!syms.count) continue;
            NSDictionary *existing = nil;
            for (NSDictionary *e in gapEntries) {
                if ([e[@"file"] isEqualToString:fileRel] &&
                    [e[@"library"] isEqualToString:libRel]) { existing = e; break; }
            }
            if (existing) {
                NSMutableSet<NSString *> *merged =
                    [NSMutableSet setWithArray:existing[@"symbols"] ?: @[]];
                [merged addObjectsFromArray:syms];
                NSUInteger idx = [gapEntries indexOfObject:existing];
                gapEntries[idx] = @{@"file": fileRel,
                                    @"library": libRel,
                                    @"count": @(merged.count),
                                    @"symbols": merged.allObjects};
                totalMissingSymbols += merged.count
                    - [existing[@"count"] ?: @0 unsignedIntegerValue];
            } else {
                [gapEntries addObject:@{
                    @"file": fileRel,
                    @"library": libRel,
                    @"count": @(syms.count),
                    @"symbols": syms,
                }];
                totalMissingSymbols += syms.count;
            }
        }
    }
    mutableReport[@"symbolGaps"] = gapEntries;
    summary[@"preflightPassed"] = @(preflightOK);
    summary[@"canLaunch"] = @(preflightOK);
    summary[@"likelyRunnable"] = @(preflightOK && unresolved.count == 0 && totalMissingSymbols == 0);
    summary[@"blockingProblems"] = blockingAll;
    summary[@"blockingProblemCount"] = @(blockingAll.count);
    summary[@"missingSymbolCount"] = @(totalMissingSymbols);
    NSString *text;
    if (!preflightOK) {
        text = [NSString stringWithFormat:@"Blocked: %@", blockingAll.firstObject];
    } else if (unresolved.count) {
        text = [NSString stringWithFormat:
            @"%lu binaries converted, %lu optional (weak) dependencies unresolved",
            (unsigned long)[summary[@"binariesPatched"] ?: @0 unsignedLongValue],
            (unsigned long)unresolved.count];
    } else {
        text = [NSString stringWithFormat:
            @"%lu binaries converted, preflight passed at the installed location",
            (unsigned long)[summary[@"binariesPatched"] ?: @0 unsignedLongValue]];
    }
    summary[@"text"] = text;
    // Keep the dossier verdict line in the summary text: the dossier itself
    // stays as computed at conversion time (the bundle content did not move,
    // only its location).
    NSDictionary *dossier = mutableReport[@"dossier"];
    if ([dossier isKindOfClass:NSDictionary.class]) {
        NSString *dossierLine = FNDossierVerdictLine(dossier);
        if (dossierLine.length) {
            summary[@"text"] = [text stringByAppendingFormat:@"\n%@", dossierLine];
        }
    }
    mutableReport[@"summary"] = summary;
    NSISO8601DateFormatter *iso = [[NSISO8601DateFormatter alloc] init];
    iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    mutableReport[@"preflightAt"] = @{
        @"path": bundlePath,
        @"date": [iso stringFromDate:NSDate.date],
    };

    NSData *json = [NSJSONSerialization dataWithJSONObject:mutableReport
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (json) {
        [json writeToFile:[bundlePath stringByAppendingPathComponent:@"FNCompatibilityReport.json"]
               atomically:YES];
    }
    // Keep the human-readable summary in Info.plist in sync.
    if (text) {
        NSString *plistPath = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:plistPath];
        if (info.count) {
            info[@"FNReportSummary"] = text;
            [info writeToFile:plistPath atomically:YES];
        }
    }
    return summary;
}

@end
