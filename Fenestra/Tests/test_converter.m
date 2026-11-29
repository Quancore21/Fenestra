//
//  test_converter.m
//  Fenestra
//
//  macOS-only integration test for FNMacAppConverter.  It is intentionally
//  separate from the host-side C tests: it needs Foundation and a real arm64
//  Mach-O executable, so it runs on the macOS CI runner.
//
//  The CI job creates a synthetic Test.app whose executable is a tiny arm64
//  binary, then runs:
//      test_converter <source Test.app> <empty payload directory>
//
#import <Foundation/Foundation.h>
#import "FNMacAppConverter.h"

#include <stdio.h>

static int gFailures = 0;

static void check(BOOL condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        gFailures++;
    }
}

static BOOL isSymlink(NSString *path, NSString *expectedTarget) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
    if (![attr[NSFileType] isEqualToString:NSFileTypeSymbolicLink]) return NO;
    NSString *target = [fm destinationOfSymbolicLinkAtPath:path error:nil];
    return [target isEqualToString:expectedTarget];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: %s <source.app> <payload-dir>\n", argv[0]);
            return 2;
        }
        NSString *source = [NSString stringWithUTF8String:argv[1]];
        NSString *payload = [NSString stringWithUTF8String:argv[2]];
        NSError *error = nil;

        BOOL ok = [FNMacAppConverter convertMacAppAtPath:source
                                           intoPayloadAt:payload
                                                   error:&error];
        if (!ok) {
            fprintf(stderr, "conversion failed: %s\n",
                    error.localizedDescription.UTF8String ?: "unknown error");
            return 1;
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *dest = [payload stringByAppendingPathComponent:source.lastPathComponent];
        NSString *contents = [dest stringByAppendingPathComponent:@"Contents"];
        check([fm fileExistsAtPath:dest], "converted bundle exists");
        check([fm fileExistsAtPath:[dest stringByAppendingPathComponent:@"Test"]],
              "root executable exists");
        check([fm fileExistsAtPath:[contents stringByAppendingPathComponent:@"MacOS/Test"]],
              "original Contents/MacOS executable is preserved");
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
        check([summary[@"canLaunch"] boolValue], "report says the bundle can be launched");
        check([summary[@"binariesPatched"] intValue] >= 1,
              "report counts at least one patched binary");
        check([summary[@"intelOnlyBinaries"] isKindOfClass:NSArray.class],
              "report has an intel-only list");
        check([summary[@"unresolvedDependencies"] isKindOfClass:NSArray.class],
              "report has an unresolved-dependency list");

        NSArray *binaries = report[@"binaries"];
        BOOL sawMain = NO;
        for (NSDictionary *binary in binaries) {
            if ([binary[@"path"] isEqualToString:@"Test"] && [binary[@"patched"] boolValue]) {
                sawMain = YES;
            }
        }
        check(sawMain, "report lists the patched main executable");

        if (gFailures == 0) puts("FNMacAppConverter: integration test passed");
    }
    return gFailures == 0 ? 0 : 1;
}
