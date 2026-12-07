//
//  test_converter.m
//  Fenestra
//
//  macOS-only integration test for FNMacAppConverter.  It is intentionally
//  separate from the host-side C tests: it needs Foundation and real arm64
//  Mach-O executables, so it runs on the macOS CI runner.
//
//  The CI job creates synthetic apps with make_test_app.sh, then runs:
//      test_converter <good Test.app> <blocked TestBlocked.app> <payload dir>
//
//  Good app:   exe + Contents/Frameworks/UnityPlayer.dylib referenced via
//              @executable_path/../Frameworks (Unity layout).
//  Bad app:    strong dependency on a dylib missing from the bundle.  The
//              converter must NOT weak-link it and the preflight must report
//              it as blocking instead of letting dyld SIGKILL the process on
//              a NULL symbol.
//
#import <Foundation/Foundation.h>
#import "FNMacAppConverter.h"
#import "FNMachO.h"

#include <stdio.h>

static int gFailures = 0;

static void check(BOOL condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        gFailures++;
    }
}

// Regression guard for the "@loader_path/../../../../var/mobile/.../tmp/
// FenestraImport/..." device error: a rewritten load command may never point
// outside the converted bundle.  Every dependency of every Mach-O in the
// converted app must be bundle-relative (@rpath/@loader_path/
// @executable_path) or a system path; anything referencing the conversion
// machine (absolute paths, "..", tmp directories) fails the test.
static void testNoEscapingDependencies(NSString *bundlePath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDirectoryEnumerator *enum_ =
        [fm enumeratorAtPath:bundlePath];
    NSString *relPath;
    while ((relPath = [enum_ nextObject]) != nil) {
        NSString *full = [bundlePath stringByAppendingPathComponent:relPath];
        FNMachO m;
        FNBuffer owned;
        FNError err = FNMachOAnalyzeFile(full.fileSystemRepresentation, &m, &owned);
        if (err != FN_OK) { FNBufferFree(&owned); continue; }   // not a Mach-O
        for (size_t i = 0; i < m.dylibCount; i++) {
            const char *dep = m.dylibs[i].path;
            if (!dep || !dep[0]) continue;
            NSString *d = [NSString stringWithUTF8String:dep];
            check(![d containsString:@"/var/"], "no dependency contains /var/");
            check(![d containsString:@"/tmp/"], "no dependency contains /tmp/");
            check(![d containsString:@"FenestraImport"],
                  "no dependency references the temporary import directory");
            check(![d containsString:@".."], "no dependency contains '..'");
            check(([d hasPrefix:@"@rpath/"] || [d hasPrefix:@"@loader_path/"] ||
                   [d hasPrefix:@"@executable_path/"] ||
                   [d hasPrefix:@"/System/Library/"] || [d hasPrefix:@"/usr/lib/"]),
                  "every dependency is bundle-relative or a system path");
        }
        FNBufferFree(&owned);
    }
}

static BOOL isSymlink(NSString *path, NSString *expectedTarget) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
    if (![attr[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) return NO;
    NSString *target = [fm destinationOfSymbolicLinkAtPath:path error:nil];
    return [target isEqualToString:expectedTarget];
}

static NSDictionary *binaryEntry(NSArray *binaries, NSString *path) {
    for (NSDictionary *b in binaries) {
        if ([b[@"path"] isEqualToString:path]) return b;
    }
    return nil;
}

static void testGoodApp(NSString *source, NSString *payload) {
    fprintf(stderr, "-- good app (%s)\n", source.lastPathComponent.UTF8String);
    NSError *error = nil;

    BOOL ok = [FNMacAppConverter convertMacAppAtPath:source
                                       intoPayloadAt:payload
                                               error:&error];
    if (!ok) {
        fprintf(stderr, "conversion failed: %s\n",
                error.localizedDescription.UTF8String ?: "unknown error");
        gFailures++;
        return;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dest = [payload stringByAppendingPathComponent:source.lastPathComponent];
    NSString *contents = [dest stringByAppendingPathComponent:@"Contents"];
    check([fm fileExistsAtPath:dest], "converted bundle exists");
    check([fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"Test"]],
          "root executable exists");
    check([fm fileExistsAtPath:[contents stringByAppendingPathComponent:@"MacOS/Test"]],
          "original Contents/MacOS executable is preserved");
    check([fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"Frameworks/UnityPlayer.dylib"]],
          "UnityPlayer.dylib lives in the root Frameworks directory");
    check(isSymlink([contents stringByAppendingPathComponent:@"Frameworks"], @"../Frameworks"),
          "Contents/Frameworks links to ../Frameworks");
    check(isSymlink([dest stringByAppendingPathComponent:@"Resources"], @"Contents/Resources"),
          "root Resources links to Contents/Resources");

    NSDictionary *rootInfo = [NSDictionary dictionaryWithContentsOfFile:
        [dest stringByAppendingPathComponent:@"Info.plist"]];
    check(rootInfo != nil, "root Info.plist is readable");
    check([rootInfo[@"CFBundleExecutable"] isEqualToString:@"Test"],
          "root CFBundleExecutable is Test");
    NSArray *rootPlatforms = rootInfo[@"CFBundleSupportedPlatforms"];
    check([rootPlatforms isKindOfClass:NSArray.class] &&
          [rootPlatforms containsObject:@"iPhoneOS"],
          "root CFBundleSupportedPlatforms contains iPhoneOS");
    check([rootInfo[@"MinimumOSVersion"] isEqualToString:@"15.0"],
          "root MinimumOSVersion is 15.0");
    check([rootInfo[@"FNConvertedFromMacOS"] boolValue],
          "root Info.plist is marked as converted");

    NSDictionary *originalInfo = [NSDictionary dictionaryWithContentsOfFile:
        [contents stringByAppendingPathComponent:@"Info.plist"]];
    NSArray *originalPlatforms = originalInfo[@"CFBundleSupportedPlatforms"];
    check([originalPlatforms isKindOfClass:NSArray.class] &&
          [originalPlatforms containsObject:@"MacOSX"],
          "Contents/Info.plist keeps the original macOS platform");
    // LiveContainer's raw CFBundle for the main-bundle role resolves
    // Contents/Info.plist (macOS layout), bypassing NSBundle-level filtering.
    // The converter must strip the macOS launch keys here, or UIKit's scene
    // connect tries to load the macOS main NIB ("Could not load NIB ...
    // 'MainMenu'", 2026-12-04 device log).
    check(originalInfo[@"NSMainNibFile"] == nil,
          "Contents/Info.plist drops macOS launch keys (NSMainNibFile)");
    check([rootInfo[@"NSPrincipalClass"] isEqualToString:@"NSApplication"],
          "root Info.plist keeps NSPrincipalClass for the guest app object");

    NSDictionary *report = [FNMacAppConverter compatibilityReportForBundleAtPath:dest];
    check(report != nil, "compatibility report exists");
    NSDictionary *summary = report[@"summary"];
    check([summary[@"binariesPatched"] intValue] >= 1,
          "report counts at least one patched binary");
    check([summary[@"intelOnlyBinaries"] isKindOfClass:NSArray.class],
          "report has an intel-only list");
    check([summary[@"unresolvedDependencies"] isKindOfClass:NSArray.class],
          "report has an unresolved-dependency list");

    NSArray *binaries = report[@"binaries"];
    NSDictionary *mainEntry = binaryEntry(binaries, @"Test");
    check(mainEntry != nil && [mainEntry[@"patched"] boolValue],
          "report lists the patched main executable");

    // Unity layout: the dependency must resolve to the real dylib, stay
    // mandatory (not weak-linked) and not be flagged missing.
    check(mainEntry != nil && [mainEntry[@"weakLinked"] intValue] == 0,
          "UnityPlayer dependency is not weak-linked");
    for (NSString *note in mainEntry[@"notes"]) {
        check([note rangeOfString:@"missing in bundle"].location == NSNotFound,
              "no 'missing in bundle' note for the Unity-style dependency");
    }
    check([summary[@"blockingProblems"] isKindOfClass:NSArray.class] &&
          [summary[@"blockingProblems"] count] == 0,
          "no blocking problems for the good app");
    check([summary[@"canLaunch"] boolValue], "preflight passes for the good app");
    check([summary[@"likelyRunnable"] boolValue], "good app is likely runnable");
    check([summary[@"missingSymbolCount"] intValue] == 0,
          "no missing symbols for the good app");
    NSArray *symbolGaps = report[@"symbolGaps"];
    check([symbolGaps isKindOfClass:NSArray.class] && symbolGaps.count == 0,
          "symbolGaps is empty for the good app");

    // The preflight API itself agrees.
    check([FNMacAppConverter preflightBundleAtPath:dest] == nil,
          "preflightBundleAtPath returns nil for the good app");

    // Phase-0 dossier (formatVersion 4): the fixture is Unity-like
    // (GameAssembly/libil2cpp/MTLDevice markers in the executable), so the
    // dossier must classify it as il2cpp + Metal and pass all G0 gates.
    check([report[@"formatVersion"] integerValue] >= 4,
          "report formatVersion is 4");
    NSDictionary *dossier = report[@"dossier"];
    check([dossier isKindOfClass:NSDictionary.class],
          "report contains a dossier");
    check([dossier[@"unityBackend"] isEqualToString:@"il2cpp"],
          "dossier classifies the Unity backend as il2cpp");
    check([dossier[@"graphics"][@"metal"] boolValue],
          "dossier detects Metal");
    check(![dossier[@"graphics"][@"desktopOpenGL"] boolValue],
          "dossier does not flag desktop OpenGL");
    NSDictionary *gates = dossier[@"gates"];
    check([gates[@"g0_1_arm64"] isEqualToString:@"pass"],
          "dossier gate G0.1 (arm64) passes");
    check([gates[@"g0_2_jit"] isEqualToString:@"pass"],
          "dossier gate G0.2 (jit) passes for il2cpp");
    check([gates[@"g0_3_graphics"] isEqualToString:@"pass"],
          "dossier gate G0.3 (graphics) passes for Metal");
    check([gates[@"g0_4_helpers"] isEqualToString:@"pass"],
          "dossier gate G0.4 (helpers) passes when no helpers are present");
    check([dossier[@"blockers"] isKindOfClass:NSArray.class] &&
          [dossier[@"blockers"] count] == 0,
          "dossier lists no blockers for the good app");

    // The public API agrees with what the converter embedded in the report.
    NSDictionary *directDossier = [FNMacAppConverter buildDossierForBundleAtPath:dest];
    check([directDossier isKindOfClass:NSDictionary.class] &&
          [directDossier[@"unityBackend"] isEqualToString:@"il2cpp"],
          "buildDossierForBundleAtPath classifies the converted bundle directly");

    // Regression guard: no rewritten dependency may point outside the bundle
    // (the "/var/.../tmp/FenestraImport/..." class of load errors).
    testNoEscapingDependencies(dest);
}

// The dossier must degrade to honest "unknown" values on a directory with no
// analysable Mach-O instead of guessing.
static void testDossierOnEmptyDirectory(void) {
    fprintf(stderr, "-- dossier on an empty directory\n");
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"fndossier-%@", NSUUID.UUID.UUIDString]];
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                         attributes:nil error:nil]) {
        check(NO, "dossier empty test: cannot create fixture");
        return;
    }
    NSDictionary *dossier = [FNMacAppConverter buildDossierForBundleAtPath:dir];
    check([dossier isKindOfClass:NSDictionary.class], "dossier returned for an empty directory");
    check([dossier[@"unityBackend"] isEqualToString:@"unknown"],
          "no binaries: unityBackend is unknown");
    NSDictionary *gates = dossier[@"gates"];
    check([gates isKindOfClass:NSDictionary.class] &&
          [gates[@"g0_1_arm64"] isEqualToString:@"unknown"] &&
          [gates[@"g0_2_jit"] isEqualToString:@"unknown"] &&
          [gates[@"g0_3_graphics"] isEqualToString:@"unknown"],
          "no binaries: the content gates report unknown");
    check([gates[@"g0_4_helpers"] isEqualToString:@"pass"],
          "no helpers: gate G0.4 passes");
    [fm removeItemAtPath:dir error:nil];
}

static void testBlockedApp(NSString *source, NSString *payload) {
    fprintf(stderr, "-- blocked app (%s)\n", source.lastPathComponent.UTF8String);
    NSError *error = nil;

    // Conversion succeeds (a missing dependency is not a conversion failure),
    // but the report and the preflight must call it out loudly.
    BOOL ok = [FNMacAppConverter convertMacAppAtPath:source
                                       intoPayloadAt:payload
                                               error:&error];
    if (!ok) {
        fprintf(stderr, "conversion failed: %s\n",
                error.localizedDescription.UTF8String ?: "unknown error");
        gFailures++;
        return;
    }

    NSString *dest = [payload stringByAppendingPathComponent:source.lastPathComponent];
    NSDictionary *report = [FNMacAppConverter compatibilityReportForBundleAtPath:dest];
    check(report != nil, "blocked app has a compatibility report");
    NSDictionary *summary = report[@"summary"];
    check(![summary[@"canLaunch"] boolValue], "blocked app: preflight fails");
    check(![summary[@"likelyRunnable"] boolValue], "blocked app is not likely runnable");
    NSArray *blocking = summary[@"blockingProblems"];
    check([blocking isKindOfClass:NSArray.class] && blocking.count > 0,
          "blocked app has blocking problems listed");
    BOOL mentionsMissing = NO;
    for (NSString *p in blocking) {
        if ([p rangeOfString:@"IsMissing"].location != NSNotFound) mentionsMissing = YES;
    }
    check(mentionsMissing, "blocking problems name the missing library");

    NSString *preflight = [FNMacAppConverter preflightBundleAtPath:dest];
    check(preflight != nil, "preflightBundleAtPath reports the blocked app");
    check([preflight rangeOfString:@"IsMissing"].location != NSNotFound,
          "preflight message names the missing library");

    testNoEscapingDependencies(dest);
}

// Regression test for the "/var vs /private/var" class of path bugs: the
// canonical path of a location must not depend on HOW it was spelled (through
// a symlink or directly), and must never contain a symlink component or "..".
// This is what kept appRoot ("/private/var/.../BALDI.app") and the resolved
// dependency ("/var/.../BALDI.app/...") from ever matching on the device.
static void testCanonicalPath(void) {
    fprintf(stderr, "-- canonical path equivalence\n");
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"fncanon-%@", NSUUID.UUID.UUIDString]];
    NSString *real = [base stringByAppendingPathComponent:@"real/src.app"];
    if (![fm createDirectoryAtPath:
            [real stringByAppendingPathComponent:@"Contents/MacOS"]
          withIntermediateDirectories:YES attributes:nil error:nil]) {
        check(NO, "canonical test: cannot create fixture");
        return;
    }
    [@"x" writeToFile:[real stringByAppendingPathComponent:@"Contents/MacOS/exe"]
           atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [fm createSymbolicLinkAtPath:[base stringByAppendingPathComponent:@"link"]
               withDestinationPath:@"real"
                             error:nil];

    NSString *direct = [FNMacAppConverter canonicalPath:real];
    NSString *viaLink = [FNMacAppConverter canonicalPath:
        [base stringByAppendingPathComponent:@"link/src.app"]];
    check(direct.length > 0, "canonicalPath returns a path");
    check([direct isEqualToString:viaLink],
          "canonicalPath is identical for the real and the symlinked spelling");
    check([direct rangeOfString:@"/link/"].location == NSNotFound,
          "canonicalPath resolves symlink components");
    check([direct rangeOfString:@".."].location == NSNotFound,
          "canonicalPath contains no '..' components");

    [fm removeItemAtPath:base error:nil];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "usage: %s <good.app> <blocked.app> <payload-dir>\n", argv[0]);
            return 2;
        }
        NSString *good = [NSString stringWithUTF8String:argv[1]];
        NSString *blocked = [NSString stringWithUTF8String:argv[2]];
        NSString *payload = [NSString stringWithUTF8String:argv[3]];

        testCanonicalPath();
        testGoodApp(good, payload);
        testBlockedApp(blocked, payload);
        testDossierOnEmptyDirectory();

        if (gFailures == 0) puts("FNMacAppConverter: integration test passed");
    }
    return gFailures == 0 ? 0 : 1;
}
