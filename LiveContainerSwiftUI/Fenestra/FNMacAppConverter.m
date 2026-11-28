//
//  FNMacAppConverter.m
//  Fenestra
//
#import "FNMacAppConverter.h"
#import "FNMachO.h"
#import "../../LiveContainer/LCMachOUtils.h"

NSErrorDomain const FNMacAppConverterErrorDomain = @"FenestraConverter";

static NSError *FNError(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:FNMacAppConverterErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg}];
}

@implementation FNMacAppConverter

#pragma mark - Detection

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

#pragma mark - File helpers

static BOOL FNIsMachOFile(NSString *path) {
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return NO;
    uint32_t magic = 0;
    size_t n = fread(&magic, 1, 4, f);
    fclose(f);
    return n == 4 && (magic == 0xfeedfacf || magic == 0xcafebabe || magic == 0xbebafeca);
}

// Copy the *contents* of src into dst (merging). Existing files are kept unless overwrite == YES.
static BOOL FNMergeCopy(NSString *src, NSString *dst, BOOL overwrite, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    for (NSString *name in [fm contentsOfDirectoryAtPath:src error:nil] ?: @[]) {
        NSString *s = [src stringByAppendingPathComponent:name];
        NSString *d = [dst stringByAppendingPathComponent:name];
        // resolve symlinks so we never create links that point outside the sandbox
        NSString *real = s.stringByResolvingSymlinksInPath;
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:real isDirectory:&isDir]) continue;
        if (isDir) {
            if (!FNMergeCopy(real, d, overwrite, error)) return NO;
        } else {
            if ([fm fileExistsAtPath:d]) {
                if (!overwrite) continue;
                [fm removeItemAtPath:d error:nil];
            }
            if (![fm copyItemAtPath:real toPath:d error:error]) return NO;
        }
    }
    return YES;
}

// Foo.framework/Versions/A/{Foo,Resources/...}  ->  Foo.framework/{Foo,Info.plist,...}
static BOOL FNFlattenFramework(NSString *src, NSString *dst, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *versions = [src stringByAppendingPathComponent:@"Versions"];
    NSString *root = src;
    if ([fm fileExistsAtPath:versions]) {
        NSString *cur = [versions stringByAppendingPathComponent:@"Current"];
        if ([fm fileExistsAtPath:cur]) {
            root = cur.stringByResolvingSymlinksInPath;
        } else {
            NSArray *vs = [[fm contentsOfDirectoryAtPath:versions error:nil] sortedArrayUsingSelector:@selector(compare:)];
            if (vs.count) root = [versions stringByAppendingPathComponent:vs.lastObject];
        }
    }
    if (!FNMergeCopy(root, dst, YES, error)) return NO;
    NSString *resources = [dst stringByAppendingPathComponent:@"Resources"];
    NSString *infoInRes = [resources stringByAppendingPathComponent:@"Info.plist"];
    NSString *info = [dst stringByAppendingPathComponent:@"Info.plist"];
    if ([fm fileExistsAtPath:infoInRes] && ![fm fileExistsAtPath:info]) {
        [fm copyItemAtPath:infoInRes toPath:info error:nil];
    }
    return YES;
}

#pragma mark - Mach-O patching

// "@loader_path/../../Frameworks" for a binary at <app>/Frameworks/X.framework/X
static NSString *FNShimPrefixForFile(NSString *file, NSString *appRoot) {
    NSString *dir = file.stringByDeletingLastPathComponent;
    NSString *rel = [dir hasPrefix:appRoot] ? [dir substringFromIndex:appRoot.length] : @"";
    NSUInteger depth = 0;
    for (NSString *c in rel.pathComponents) if (![c isEqualToString:@"/"] && c.length) depth++;
    NSMutableString *p = [NSMutableString stringWithString:@"@loader_path/"];
    for (NSUInteger i = 0; i < depth; i++) [p appendString:@"../"];
    [p appendString:@"Frameworks"];
    return p;
}

typedef struct { int patched; int rewritten; int unresolved; int sawArm64; char firstUnresolved[128]; } FNFileReport;

static NSString *FNPatchFile(NSString *file, NSString *appRoot, FNFileReport *rep) {
    NSString *prefix = FNShimPrefixForFile(file, appRoot);
    __block int arm64Slices = 0, failures = 0;
    __block FNFileReport r = {0};
    __block NSString *failure = nil;
    NSString *parseError = LCParseMachO(file.fileSystemRepresentation, false,
        ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr) {
            FNPatchResult pr;
            int rc = FNPatchThinMachO(header, prefix.UTF8String, &pr);
            if (rc == FN_ERR_NOT_ARM64) return;
            if (rc != FN_OK) {
                failures++;
                failure = rc == FN_ERR_NO_ROOM
                    ? @"a dependency path does not fit in the binary's load commands"
                    : @"unsupported or damaged Mach-O header";
                return;
            }
            arm64Slices++;
            r.patched += pr.platformPatched;
            r.rewritten += pr.depsRewritten;
            if (pr.unresolvedCount && r.unresolved == 0) {
                r.unresolved = pr.unresolvedCount;
                strlcpy(r.firstUnresolved, pr.firstUnresolved, sizeof(r.firstUnresolved));
            }
        });
    if (parseError) return parseError;
    if (failures) return failure;
    r.sawArm64 = arm64Slices;
    *rep = r;
    return nil;
}

#pragma mark - Conversion

+ (BOOL)convertMacAppAtPath:(NSString *)macApp intoPayloadAt:(NSString *)payload error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *contents = [macApp stringByAppendingPathComponent:@"Contents"];
    NSDictionary *srcInfo = [NSDictionary dictionaryWithContentsOfFile:[contents stringByAppendingPathComponent:@"Info.plist"]];
    NSString *exeName = srcInfo[@"CFBundleExecutable"];
    if (!srcInfo || !exeName.length) {
        if (error) *error = FNError(1, @"Info.plist of the macOS app is missing or has no CFBundleExecutable.");
        return NO;
    }

    NSString *dest = [payload stringByAppendingPathComponent:macApp.lastPathComponent];
    [fm removeItemAtPath:dest error:nil];
    if (![fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:error]) return NO;

    // 1. Flatten the layout: MacOS/* and Resources/* go to the root, Frameworks/ stays.
    if (!FNMergeCopy([contents stringByAppendingPathComponent:@"MacOS"], dest, YES, error)) return NO;
    if (!FNMergeCopy([contents stringByAppendingPathComponent:@"Resources"], dest, NO, error)) return NO;

    NSString *srcFw = [contents stringByAppendingPathComponent:@"Frameworks"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:srcFw error:nil] ?: @[]) {
        NSString *s = [srcFw stringByAppendingPathComponent:name];
        NSString *d = [[dest stringByAppendingPathComponent:@"Frameworks"] stringByAppendingPathComponent:name];
        [fm createDirectoryAtPath:d.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        if ([name.pathExtension isEqualToString:@"framework"]) {
            if (!FNFlattenFramework(s, d, error)) return NO;
        } else {
            [fm removeItemAtPath:d error:nil];
            if (![fm copyItemAtPath:s.stringByResolvingSymlinksInPath toPath:d error:error]) return NO;
        }
    }

    // 2. Fenestra shim frameworks (AppKit, Cocoa, ...) shipped inside the host app.
    NSString *fenestra = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Fenestra"];
    NSString *shims = [fenestra stringByAppendingPathComponent:@"Shims"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:shims error:nil] ?: @[]) {
        if (![name.pathExtension isEqualToString:@"framework"]) continue;
        NSString *d = [[dest stringByAppendingPathComponent:@"Frameworks"] stringByAppendingPathComponent:name];
        [fm createDirectoryAtPath:d.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:d error:nil];
        [fm copyItemAtPath:[shims stringByAppendingPathComponent:name] toPath:d error:nil];
    }

    // 3. Drop-in replacements: a bundled macOS dylib (SDL2, GLFW, ...) is swapped for an iOS build.
    NSString *repl = [fenestra stringByAppendingPathComponent:@"Replacements"];
    NSMutableSet<NSString *> *replaced = [NSMutableSet set];
    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dest];
    for (NSString *rel in en) {
        NSString *full = [dest stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSString *candidate = [repl stringByAppendingPathComponent:full.lastPathComponent];
        if ([full.pathExtension isEqualToString:@"dylib"] && [fm fileExistsAtPath:candidate]) {
            [fm removeItemAtPath:full error:nil];
            if ([fm copyItemAtPath:candidate toPath:full error:nil]) {
                [replaced addObject:full];
                [notes addObject:[NSString stringWithFormat:@"replaced %@ with iOS build", full.lastPathComponent]];
            }
        }
    }

    // 4. Retarget every remaining Mach-O (main binary, helper dylibs, flattened frameworks).
    NSMutableArray<NSString *> *intelOnly = [NSMutableArray array];
    NSMutableArray<NSString *> *unresolved = [NSMutableArray array];
    NSMutableArray<NSString *> *machOs = [NSMutableArray array];
    en = [fm enumeratorAtPath:dest];
    for (NSString *rel in en) {
        NSString *full = [dest stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && !isDir && FNIsMachOFile(full)) [machOs addObject:full];
    }
    for (NSString *full in machOs) {
        if ([replaced containsObject:full]) continue;
        // copy-delete-move so the kernel drops any cached code-signature state of the old file
        NSString *tmp = [full stringByAppendingString:@".fn_tmp"];
        [fm removeItemAtPath:tmp error:nil];
        if ([fm copyItemAtPath:full toPath:tmp error:nil]) { [fm removeItemAtPath:full error:nil]; [fm moveItemAtPath:tmp toPath:full error:nil]; }

        FNFileReport rep = {0};
        NSString *err = FNPatchFile(full, dest, &rep);
        if (err) {
            if (error) *error = FNError(2, [NSString stringWithFormat:@"%@: %@", full.lastPathComponent, err]);
            return NO;
        }
        if (rep.sawArm64 == 0) [intelOnly addObject:full.lastPathComponent];
        if (rep.unresolved) [unresolved addObject:[NSString stringWithFormat:@"%@ needs %s", full.lastPathComponent, rep.firstUnresolved]];
    }
    NSString *mainExe = [dest stringByAppendingPathComponent:exeName];
    if ([intelOnly containsObject:exeName] || ![fm fileExistsAtPath:mainExe]) {
        if (error) *error = FNError(3, @"This macOS app has no arm64 (Apple Silicon) slice. Fenestra only runs arm64 apps.");
        return NO;
    }

    // 5. Info.plist the iOS tooling understands.
    NSMutableDictionary *info = [srcInfo mutableCopy];
    [info removeObjectsForKeys:@[@"LSMinimumSystemVersion", @"LSApplicationCategoryType", @"NSPrincipalClass",
                                 @"CFBundleSupportedPlatforms", @"DTPlatformName", @"DTSDKName"]];
    info[@"CFBundleSupportedPlatforms"] = @[@"iPhoneOS"];
    info[@"MinimumOSVersion"] = @"15.0";
    info[@"UIDeviceFamily"] = @[@1, @2];
    info[@"CFBundlePackageType"] = @"APPL";
    info[@"FNConvertedFromMacOS"] = @YES;
    if (unresolved.count) info[@"FNUnresolvedMacFrameworks"] = unresolved;
    if (notes.count) info[@"FNConversionNotes"] = notes;
    if (![info writeToFile:[dest stringByAppendingPathComponent:@"Info.plist"] atomically:YES]) {
        if (error) *error = FNError(4, @"Could not write Info.plist.");
        return NO;
    }
    return YES;
}

+ (BOOL)convertExtractedMacAppInDirectory:(NSString *)directory intoPayloadAt:(NSString *)payload error:(NSError **)error {
    NSString *app = [self findMacAppBundleInDirectory:directory];
    if (!app) {
        if (error) *error = FNError(5, @"No macOS .app bundle found in the archive.");
        return NO;
    }
    return [self convertMacAppAtPath:app intoPayloadAt:payload error:error];
}

@end
