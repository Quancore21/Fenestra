//
//  FNMacAppConverter.h
//  Fenestra — turns an extracted macOS .app bundle into a hybrid bundle that
//  LiveContainer's normal patch/sign/launch pipeline can handle.
//
//  The converted bundle keeps the original macOS layout under Contents/ and
//  adds iOS-visible mirrors at the bundle root:
//
//      Name.app/
//        Info.plist                 iOS-ified copy of Contents/Info.plist
//        <CFBundleExecutable>       patched copy of Contents/MacOS/<exe>
//        Resources -> Contents/Resources
//        Frameworks/                real directory (moved from Contents/Frameworks)
//        Contents/
//          Info.plist               original macOS plist, untouched
//          MacOS/<exe>              original executable, also patched
//          Frameworks -> ../Frameworks
//          Resources/, PlugIns/, XPCServices/, Helpers/, Library/ ... preserved
//
//  This keeps NSBundle, LCAppInfo (root Info.plist + root CFBundleExecutable),
//  ZSign and the dlopen-based launch path happy, while the original macOS
//  structure stays available to the guest app.
//
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const FNMacAppConverterErrorDomain;

@interface FNMacAppConverter : NSObject

/// YES if `path` looks like a macOS bundle (Contents/Info.plist + Contents/MacOS).
+ (BOOL)isMacAppBundleAtPath:(NSString *)path;

/// First macOS .app found directly in `directory` or one level below it (zips often add a wrapper folder).
+ (NSString * _Nullable)findMacAppBundleInDirectory:(NSString *)directory;

/// Convert `macAppPath` into `<payloadPath>/<Name>.app`. Creates `payloadPath`.
/// Uses shim frameworks from `<main bundle>/Fenestra/Shims` and drop-in iOS library
/// replacements (e.g. libSDL2-2.0.0.dylib) from `<main bundle>/Fenestra/Replacements`.
/// Writes FNCompatibilityReport.json into the converted bundle.
+ (BOOL)convertMacAppAtPath:(NSString *)macAppPath
              intoPayloadAt:(NSString *)payloadPath
                      error:(NSError * _Nullable * _Nullable)error;

/// Convenience for the importer: after a zip was extracted into `directory`, look for a
/// macOS .app there and convert it into `payloadPath`. Fails with an error if none is present.
+ (BOOL)convertExtractedMacAppInDirectory:(NSString *)directory
                            intoPayloadAt:(NSString *)payloadPath
                                    error:(NSError * _Nullable * _Nullable)error;

/// Parse FNCompatibilityReport.json of a previously converted bundle (nil if absent).
+ (nullable NSDictionary *)compatibilityReportForBundleAtPath:(NSString *)bundlePath;

/// Simulate what dyld will do when loading a converted bundle: every mandatory
/// dependency of every Mach-O must resolve (file in the bundle or a system
/// library available through the dyld shared cache), and imports bound to
/// in-bundle libraries must exist there (best-effort, symtab-based).
/// `skipPaths` are bundle-relative paths of trusted binaries (the Fenestra shims).
/// `symbolGaps` (optional) receives the full <file> -> <library> -> [missing
/// symbols] map for the report UI.
/// Returns the list of blocking problems; empty when the bundle looks loadable.
+ (NSArray<NSString *> *)preflightProblemsForBundleAtPath:(NSString *)bundlePath
                                                skipPaths:(nullable NSSet<NSString *> *)skipPaths
                                               symbolGaps:(nullable NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *)symbolGaps;

/// Convenience wrapper: nil when the bundle passes the preflight, otherwise a
/// joined dyld-style problem report.
+ (nullable NSString *)preflightBundleAtPath:(NSString *)bundlePath;

/// Canonical absolute path: stringByStandardizingPath, then
/// stringByResolvingSymlinksInPath - in that order (standardizing alone strips
/// the "/private" prefix from "/private/var/...", while resolving expands
/// "/var/..." to "/private/var/..."; the two mixed together used to split
/// in-app paths into two irreconcilable forms).  Every absolute path that
/// takes part in a prefix comparison must go through this.
+ (NSString *)canonicalPath:(NSString *)path;

/// Re-run the dyld-simulating preflight on the bundle at its FINAL installed
/// location (after it was moved out of the temporary import directory) and
/// update FNCompatibilityReport.json / Info.plist accordingly.  The report
/// written at conversion time reflects the temporary import directory; this
/// makes "Preflight: Passed" mean "passed where the app will actually run".
/// Returns the updated summary dictionary, or nil when the bundle has no
/// Fenestra report (not a converted app).
+ (nullable NSDictionary *)repreflightInstalledBundleAtPath:(NSString *)bundlePath;

@end

NS_ASSUME_NONNULL_END
