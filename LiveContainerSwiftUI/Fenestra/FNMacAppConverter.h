//
//  FNMacAppConverter.h
//  Fenestra — turns an extracted macOS .app bundle into a flat iOS-style bundle
//  that LiveContainer's normal patch/sign/launch pipeline can handle.
//
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const FNMacAppConverterErrorDomain;

@interface FNMacAppConverter : NSObject

/// YES if `path` looks like a macOS bundle (Contents/Info.plist + Contents/MacOS).
+ (BOOL)isMacAppBundleAtPath:(NSString *)path;

/// First macOS .app found directly in `directory` or one level below it (zips often add a wrapper folder).
+ (nullable NSString *)findMacAppBundleInDirectory:(NSString *)directory;

/// Convert `macAppPath` into `<payloadPath>/<Name>.app`. Creates `payloadPath`.
/// Uses shim frameworks from `<main bundle>/Fenestra/Shims` and drop-in iOS library
/// replacements (e.g. libSDL2-2.0.0.dylib) from `<main bundle>/Fenestra/Replacements`.
+ (BOOL)convertMacAppAtPath:(NSString *)macAppPath
              intoPayloadAt:(NSString *)payloadPath
                      error:(NSError * _Nullable * _Nullable)error;

/// Convenience for the importer: after a zip was extracted into `directory`, look for a
/// macOS .app there and convert it into `payloadPath`. Fails with an error if none is present.
+ (BOOL)convertExtractedMacAppInDirectory:(NSString *)directory
                            intoPayloadAt:(NSString *)payloadPath
                                    error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
