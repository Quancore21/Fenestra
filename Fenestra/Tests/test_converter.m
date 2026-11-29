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

    // The preflight API itself agrees.
    check([FNMacAppConverter preflightBundleAtPath:dest] == nil,
          "preflightBundleAtPath returns nil for the good app");

    // Regression guard: no rewritten dependency may point outside the bundle
    // (the "/var/.../tmp/FenestraImport/..." class of load errors).
    testNoEscapingDependencies(dest);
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

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "usage: %s <good.app> <blocked.app> <payload-dir>\n", argv[0]);
            return 2;
        }
        NSString *good = [NSString stringWithUTF8String:argv[1]];
        NSString *blocked = [NSString stringWithUTF8String:argv[2]];
        NSString *payload = [NSString stringWithUTF8String:argv[3]];

        testGoodApp(good, payload);
        testBlockedApp(blocked, payload);

        if (gFailures == 0) puts("FNMacAppConverter: integration test passed");
    }
    return gFailures == 0 ? 0 : 1;
}
