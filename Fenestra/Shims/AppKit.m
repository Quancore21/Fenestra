//
//  AppKit.m — Fenestra AppKit shim (core subset)
//
//  A macOS binary retargeted by FNMachO binds its AppKit symbols against THIS framework.
//  It implements the small AppKit surface that C/C++/SDL-style hosts use to open a window
//  and pump events, on top of UIKit. Anything not implemented here fails at load time with
//  "symbol not found" — run Fenestra/tools/missing_symbols.sh to see what an app still needs.
//
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <stdlib.h>

#pragma mark - Constants / notifications

NSNotificationName const NSApplicationWillFinishLaunchingNotification = @"NSApplicationWillFinishLaunchingNotification";
NSNotificationName const NSApplicationDidFinishLaunchingNotification  = @"NSApplicationDidFinishLaunchingNotification";
NSNotificationName const NSApplicationWillTerminateNotification       = @"NSApplicationWillTerminateNotification";
NSNotificationName const NSWindowDidResizeNotification                = @"NSWindowDidResizeNotification";

// The guest's app delegate is an AppKit-style NSApplicationDelegate.  We declare
// the selectors here so that dispatching NSNotification-based callbacks compiles
// cleanly instead of colliding with UIKit's UIApplicationDelegate signatures.
@protocol FNGuestAppDelegate <NSObject>
@optional
- (void)applicationWillFinishLaunching:(NSNotification *)notification;
- (void)applicationDidFinishLaunching:(NSNotification *)notification;
- (void)applicationWillTerminate:(NSNotification *)notification;
@end

typedef NS_ENUM(NSInteger, NSApplicationActivationPolicy) {
    NSApplicationActivationPolicyRegular = 0,
    NSApplicationActivationPolicyAccessory = 1,
    NSApplicationActivationPolicyProhibited = 2
};
typedef NS_OPTIONS(NSUInteger, NSWindowStyleMask) {
    NSWindowStyleMaskBorderless = 0, NSWindowStyleMaskTitled = 1 << 0, NSWindowStyleMaskClosable = 1 << 1,
    NSWindowStyleMaskMiniaturizable = 1 << 2, NSWindowStyleMaskResizable = 1 << 3
};

@class NSWindow;

// The UIKit application class Fenestra installs for every guest.  It must be
// OUR class, never the guest's NSPrincipalClass: the guest's principal class
// subclasses the AppKit-shim NSApplication (an NSObject subclass), and UIKit
// would crash on the first private SPI selector it sends it.  Guest behavior
// hooks into the loop through NSApp and FNAppDelegate instead.
@interface FNUIApplication : UIApplication
@end
@implementation FNUIApplication
@end

#pragma mark - Main-bundle Info.plist sanitizer + launch diagnostics

// Append to <guest bundle>/FNLaunchLog.txt — the same journal LCBootstrap
// writes preflight errors to, readable in the app settings.  Shim-side
// diagnostics must survive next to them.
static void FNShimLaunchLog(NSString *message) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    if (bundlePath.length == 0 || message.length == 0) return;
    NSString *logPath = [bundlePath stringByAppendingPathComponent:@"FNLaunchLog.txt"];
    NSString *entry = [NSString stringWithFormat:@"[%@] %@\n\n",
        [[NSDate date] descriptionWithLocale:nil], message];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
    if (!fh) {
        [entry writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [fh seekToEndOfFile];
    NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
    if (data) [fh writeData:data];
    [fh closeFile];
}

// macOS-only Info.plist keys must never reach UIKit through the MAIN bundle,
// no matter which file the LiveContainer bundle override loaded them from
// (the 2026-12-03 device log: with the converter having stripped
// NSMainNibFile from the bundle-root plist, UIKit's scene connect still
// fetched 'MainMenu' — the original Contents/Info.plist value — and died on
// "Could not load NIB in bundle").  Filter them at the last choke point
// UIKit reads through: -[NSBundle objectForInfoDictionaryKey:] /
// -[NSBundle infoDictionary] for the main bundle only.  NSPrincipalClass is
// deliberately NOT filtered: sharedApplication instantiates the guest's
// principal class from it.
static BOOL FNIsMacOnlyInfoKey(NSString *key) {
    static NSSet<NSString *> *macOnly;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        macOnly = [NSSet setWithArray:@[
            @"NSMainNibFile", @"NSMainStoryboardFile",
            @"NSMainNibFile~ipad", @"NSMainStoryboardFile~ipad",
            @"NSAppleScriptEnabled", @"NSAppleEventsUsageDescription",
        ]];
    });
    return [macOnly containsObject:key];
}

@implementation NSBundle (FenestraSanitizer)
- (id)fn_objectForInfoDictionaryKey:(NSString *)key {
    id value = [self fn_objectForInfoDictionaryKey_orig:key];
    if (self == NSBundle.mainBundle && value != nil && FNIsMacOnlyInfoKey(key)) return nil;
    return value;
}
- (id)fn_objectForInfoDictionaryKey_orig:(NSString *)key { return nil; }
- (NSDictionary *)fn_infoDictionary {
    NSDictionary *dict = [self fn_infoDictionary_orig];
    if (self != NSBundle.mainBundle || dict.count == 0) return dict;
    NSMutableArray *kill = nil;
    for (NSString *key in dict) {
        if (FNIsMacOnlyInfoKey(key)) {
            if (!kill) kill = [NSMutableArray array];
            [kill addObject:key];
        }
    }
    if (!kill) return dict;
    NSMutableDictionary *copy = [dict mutableCopy];
    [copy removeObjectsForKeys:kill];
    return copy;
}
- (NSDictionary *)fn_infoDictionary_orig { return nil; }
+ (void)load {
    Class cls = NSBundle.class;
    #define FN_SWAP(sel) do { \
        Method m = class_getInstanceMethod(cls, @selector(sel)); \
        Method f = class_getInstanceMethod(cls, @selector(fn_##sel)); \
        if (m && f) method_exchangeImplementations(m, f); \
    } while (0)
    FN_SWAP(objectForInfoDictionaryKey:);
    FN_SWAP(infoDictionary);
    #undef FN_SWAP
}
@end

#pragma mark - NSResponder

// Guest code sometimes subclasses NSResponder directly (app delegates, custom
// controllers).  Provide the class so those subclasses can load.  NSView still
// has to inherit UIView, so it is not an NSResponder at runtime.
@interface NSResponder : UIResponder
@end
@implementation NSResponder
@end

#pragma mark - NSView

@interface NSView : UIView
@property (nonatomic, readonly) BOOL isFlipped;
@property (nonatomic) BOOL wantsLayer;
- (void)setNeedsDisplay:(BOOL)flag;
- (void)setFrameSize:(CGSize)size;
- (void)setFrameOrigin:(CGPoint)origin;
@end

@implementation NSView
- (BOOL)isFlipped { return YES; }           // UIKit coordinates are top-left based
- (BOOL)wantsLayer { return YES; }
- (void)setWantsLayer:(BOOL)wantsLayer {}
- (void)setNeedsDisplay:(BOOL)flag { if (flag) [super setNeedsDisplay]; }
- (void)setFrameSize:(CGSize)size { CGRect f = self.frame; f.size = size; self.frame = f; }
- (void)setFrameOrigin:(CGPoint)origin { CGRect f = self.frame; f.origin = origin; self.frame = f; }
@end

#pragma mark - NSView compatibility stubs

@implementation NSView (FenestraExtras)
- (void)display {}
- (void)displayIfNeeded {}
- (void)layoutSubtreeIfNeeded { [self layoutIfNeeded]; }
- (BOOL)needsDisplay { return NO; }
- (void)setNeedsDisplayInRect:(CGRect)rect { [self setNeedsDisplay]; }
- (CGFloat)alphaValue { return self.alpha; }
- (void)setAlphaValue:(CGFloat)value { self.alpha = value; }
- (void)setPostsFrameChangedNotifications:(BOOL)flag {}
- (BOOL)postsFrameChangedNotifications { return NO; }
- (void)setPostsBoundsChangedNotifications:(BOOL)flag {}
- (BOOL)postsBoundsChangedNotifications { return NO; }
- (void)addTrackingArea:(id)area {}
- (void)removeTrackingArea:(id)area {}
- (void)updateTrackingAreas {}
- (NSArray *)trackingAreas { return @[]; }
- (id)enclosingScrollView { return nil; }
- (void)scrollPoint:(CGPoint)point {}
- (void)scrollRectToVisible:(CGRect)rect {}
- (CGRect)visibleRect { return self.bounds; }
- (void)setNextKeyView:(NSView *)view {}
- (NSView *)nextKeyView { return nil; }
- (void)setToolTip:(NSString *)toolTip {}
- (NSString *)toolTip { return nil; }
- (void)setMenu:(id)menu {}
- (id)menu { return nil; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)setKeyboardFocusRingNeedsDisplayInRect:(CGRect)rect {}
- (NSUInteger)focusRingType { return 0; }
- (void)setFocusRingType:(NSUInteger)type {}
- (void)viewDidMoveToWindow {}
- (void)viewWillMoveToWindow:(id)window {}
- (void)viewDidMoveToSuperview {}
- (void)viewWillMoveToSuperview:(id)superview {}
- (void)prepareForReuse {}
- (CGSize)convertSize:(CGSize)size fromView:(NSView *)view { return size; }
- (CGSize)convertSize:(CGSize)size toView:(NSView *)view { return size; }
- (void)setWantsBestResolutionOpenGLSurface:(BOOL)flag {}
- (BOOL)wantsBestResolutionOpenGLSurface { return NO; }
- (void)setLayerContentsRedrawPolicy:(NSInteger)policy {}
- (NSInteger)layerContentsRedrawPolicy { return 0; }
- (void)setLayerContentsPlacement:(NSInteger)placement {}
- (NSInteger)layerContentsPlacement { return 0; }
@end

#pragma mark - NSScreen

// Unity and other cross-platform hosts ask for the main screen's frame before
// creating the window.  With only the generated stub class, +mainScreen
// returned nil and every frame read zero - a silent 0x0 window instead of a
// visible first frame.  Back it with UIScreen in points.
@interface NSScreen : NSObject
@property (nonatomic, readonly) CGRect frame;
@property (nonatomic, readonly) CGRect visibleFrame;
@property (nonatomic, readonly) CGFloat backingScaleFactor;
@property (nonatomic, readonly) NSDictionary *deviceDescription;
+ (NSScreen *)mainScreen;
+ (NSArray<NSScreen *> *)screens;
+ (NSScreen *)deepestScreen;
@end

@implementation NSScreen
+ (NSScreen *)mainScreen {
    static NSScreen *screen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ screen = [NSScreen new]; });
    return screen;
}
+ (NSArray<NSScreen *> *)screens { return @[[self mainScreen]]; }
+ (NSScreen *)deepestScreen { return [self mainScreen]; }
- (CGRect)frame { return UIScreen.mainScreen.bounds; }
- (CGRect)visibleFrame { return UIScreen.mainScreen.bounds; }
- (CGFloat)backingScaleFactor { return UIScreen.mainScreen.scale; }
- (NSDictionary *)deviceDescription {
    CGSize size = UIScreen.mainScreen.bounds.size;
    return @{ @"NSDeviceSize": [NSString stringWithFormat:@"{%g, %g}", size.width, size.height],
              @"NSDeviceResolution": [NSString stringWithFormat:@"{%g, %g}",
                                      size.width * UIScreen.mainScreen.scale,
                                      size.height * UIScreen.mainScreen.scale] };
}
@end

#pragma mark - NSWindow

@interface FNHostViewController : UIViewController
@property (nonatomic, strong) UIView *content;
@property (nonatomic, weak) NSWindow *fenestraWindow;
@end
@implementation FNHostViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.content.frame = self.view.bounds;
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidResizeNotification
                                                     object:self.fenestraWindow];
}
@end

static NSMutableArray *FNPendingWindows;   // windows ordered front before UIKit finished launching
static BOOL FNLaunched = NO;
static BOOL FNUIKitStarted = NO;
static BOOL FNRunning = NO;
static int FNArgc = 0;
static char **FNArgv = NULL;
static char *FNArgvFallback[] = { (char *)"Fenestra", NULL };

@interface NSWindow : NSResponder
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, weak) id delegate;
@property (nonatomic) CGRect frame;
@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, strong) UIWindow *uiWindow;
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)flag;
- (void)makeKeyAndOrderFront:(id)sender;
- (void)orderFront:(id)sender;
- (void)orderOut:(id)sender;
- (void)makeKeyWindow;
- (void)center;
- (void)close;
- (void)setFrame:(CGRect)frame display:(BOOL)display;
- (CGRect)contentRectForFrameRect:(CGRect)frame;
- (void)fn_attach;
@end

@implementation NSWindow
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)flag {
    if ((self = [super init])) {
        _frame = rect;
        _contentView = [[NSView alloc] initWithFrame:(CGRect){CGPointZero, rect.size}];
    }
    return self;
}
- (void)setContentView:(NSView *)v { _contentView = v; if (_uiWindow) [self fn_attach]; }
- (BOOL)isVisible { return _uiWindow && !_uiWindow.hidden; }
- (void)fn_attach {
    if (!_uiWindow) {
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
            if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
        _uiWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                          : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        _uiWindow.rootViewController = [FNHostViewController new];
    }
    FNHostViewController *vc = (FNHostViewController *)_uiWindow.rootViewController;
    vc.fenestraWindow = self;
    if (vc.content != _contentView) {
        [vc.content removeFromSuperview];
        vc.content = _contentView;
        if (_contentView) {
            [vc.view addSubview:_contentView];
            _contentView.frame = vc.view.bounds;
            _contentView.autoresizingMask =
                UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        }
    }
    _uiWindow.hidden = NO;
    [_uiWindow makeKeyAndVisible];
}
- (void)makeKeyAndOrderFront:(id)sender {
    if (!FNLaunched) { if (!FNPendingWindows) FNPendingWindows = [NSMutableArray array]; if (![FNPendingWindows containsObject:self]) [FNPendingWindows addObject:self]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self fn_attach]; });
}
- (void)orderFront:(id)sender { [self makeKeyAndOrderFront:sender]; }
- (void)orderOut:(id)sender { _uiWindow.hidden = YES; }
- (void)makeKeyWindow {}
- (void)center {}
- (void)close { _uiWindow.hidden = YES; _uiWindow = nil; }
- (void)setFrame:(CGRect)frame display:(BOOL)display { _frame = frame; }
- (CGRect)contentRectForFrameRect:(CGRect)frame { return frame; }
@end

#pragma mark - NSWindow compatibility stubs

// Common window setup calls made by cross-platform hosts.  These are deliberate
// no-ops (or UIKit mappings); they keep a simple app from crashing on an
// unrecognized selector.  They do not turn AppKit into a complete framework.
@implementation NSWindow (FenestraExtras)
- (void)setStyleMask:(NSUInteger)mask {}
- (NSUInteger)styleMask { return 0; }
- (void)setOpaque:(BOOL)opaque {}
- (BOOL)isOpaque { return YES; }
- (void)setHasShadow:(BOOL)hasShadow {}
- (BOOL)hasShadow { return YES; }
- (void)setAlphaValue:(CGFloat)alpha { self.uiWindow.alpha = alpha; }
- (CGFloat)alphaValue { return self.uiWindow ? self.uiWindow.alpha : 1.0; }
- (CGSize)contentSize { return self.contentView.frame.size; }
- (void)setContentSize:(CGSize)size {
    CGRect f = self.frame; f.size = size; self.frame = f;
}
- (CGSize)minSize { return CGSizeZero; }
- (void)setMinSize:(CGSize)size {}
- (CGSize)maxSize { return CGSizeZero; }
- (void)setMaxSize:(CGSize)size {}
- (void)setContentMinSize:(CGSize)size {}
- (void)setContentMaxSize:(CGSize)size {}
- (void)setFrame:(CGRect)frame display:(BOOL)display animate:(BOOL)animate {
    self.frame = frame;
    if (display) [self display];
}
- (void)setFrameOrigin:(CGPoint)origin {
    CGRect f = self.frame; f.origin = origin; self.frame = f;
}
- (void)setFrameTopLeftPoint:(CGPoint)point {
    CGRect f = self.frame; f.origin = point; self.frame = f;
}
- (void)toggleFullScreen:(id)sender {}
- (void)zoom:(id)sender {}
- (BOOL)isZoomed { return NO; }
- (void)miniaturize:(id)sender { self.uiWindow.hidden = YES; }
- (void)deminiaturize:(id)sender { self.uiWindow.hidden = NO; }
- (BOOL)isMiniaturized { return self.uiWindow.hidden; }
- (void)invalidateShadow {}
- (void)orderBack:(id)sender {}
- (void)orderFrontRegardless { [self makeKeyAndOrderFront:nil]; }
- (void)performClose:(id)sender { [self close]; }
- (void)performMiniaturize:(id)sender { [self miniaturize:sender]; }
- (void)performZoom:(id)sender { [self zoom:sender]; }
- (CGFloat)backingScaleFactor { return UIScreen.mainScreen.scale; }
- (void)layoutIfNeeded { [self.uiWindow.rootViewController.view layoutIfNeeded]; }
- (void)display { [self.contentView setNeedsDisplay]; }
- (void)displayIfNeeded {}
- (void)update {}
- (void)flushWindow {}
- (void)setViewsNeedDisplay:(BOOL)flag {}
- (BOOL)viewsNeedDisplay { return NO; }
- (void)setAutodisplay:(BOOL)flag {}
- (BOOL)isAutodisplay { return YES; }
- (void)setContentBorderThickness:(CGFloat)thickness forEdge:(NSUInteger)edge {}
- (void)setAutorecalculatesContentBorderThickness:(BOOL)flag forEdge:(NSUInteger)edge {}
- (void)addChildWindow:(NSWindow *)child ordered:(NSInteger)order {}
- (void)removeChildWindow:(NSWindow *)child {}
- (NSArray *)childWindows { return @[]; }
- (void)setParentWindow:(NSWindow *)parent {}
- (NSWindow *)parentWindow { return nil; }
- (void)setFrameAutosaveName:(NSString *)name {}
- (BOOL)setFrameUsingName:(NSString *)name { return NO; }
- (void)saveFrameUsingName:(NSString *)name {}
- (void)setRepresentedURL:(NSURL *)url {}
- (void)setDocumentEdited:(BOOL)flag {}
- (BOOL)isDocumentEdited { return NO; }
- (void)setMovable:(BOOL)flag {}
- (BOOL)isMovable { return YES; }
- (void)setMiniaturizable:(BOOL)flag {}
- (void)setResizable:(BOOL)flag {}
- (void)setClosable:(BOOL)flag {}
- (void)setLevel:(NSInteger)level {}
- (NSInteger)level { return 0; }
- (void)setCollectionBehavior:(NSUInteger)behavior {}
- (NSUInteger)collectionBehavior { return 0; }
- (void)setTitlebarAppearsTransparent:(BOOL)flag {}
- (BOOL)titlebarAppearsTransparent { return NO; }
- (void)setTitleVisibility:(NSInteger)visibility {}
- (NSInteger)titleVisibility { return 0; }
- (void)setReleasedWhenClosed:(BOOL)flag {}
- (BOOL)releasedWhenClosed { return NO; }
- (void)setMovableByWindowBackground:(BOOL)flag {}
- (void)setBackingType:(NSUInteger)type {}
- (void)setSharingType:(NSUInteger)type {}
- (void)setPreferredBackingLocation:(NSUInteger)location {}
- (void)setOneShot:(BOOL)flag {}
- (void)setBuffered:(BOOL)flag {}
- (void)setDeferred:(BOOL)flag {}
- (void)setRestorable:(BOOL)flag {}
- (void)setContentAspectRatio:(CGSize)ratio {}
- (void)setResizeIncrements:(CGSize)increments {}
- (void)setHidesOnDeactivate:(BOOL)flag {}
- (BOOL)hidesOnDeactivate { return NO; }
- (void)setCanHide:(BOOL)flag {}
- (BOOL)canHide { return YES; }
- (void)setExcludedFromWindowsMenu:(BOOL)flag {}
- (void)setToolbar:(id)toolbar {}
- (id)toolbar { return nil; }
- (void)setWindowController:(id)controller {}
- (id)windowController { return nil; }
- (void)setContentViewController:(id)controller {}
- (id)contentViewController { return nil; }
- (id)standardWindowButton:(NSInteger)button { return nil; }
@end

#pragma mark - NSApplication

@interface FNAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@interface NSApplication : NSResponder
@property (nonatomic, weak) id delegate;
@property (nonatomic, readonly) BOOL isRunning;
+ (NSApplication *)sharedApplication;
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy;
- (void)activateIgnoringOtherApps:(BOOL)flag;
- (void)finishLaunching;
- (void)run;
- (void)stop:(id)sender;
- (void)terminate:(id)sender;
- (void)fn_didLaunch;
@end

NSApplication *NSApp = nil;

@implementation NSApplication
+ (NSApplication *)sharedApplication {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSApplication *app = nil;
        // The guest's NSPrincipalClass (e.g. Unity's PlayerApplication)
        // subclasses OUR NSApplication - instantiate it, so guest code that
        // assumes its own app object (methods overridden on the subclass)
        // gets it.  LiveContainer swaps the guest Info.plist in as the main
        // bundle's, which is exactly how UIApplicationMain found this class
        // (the 2026-12-02 device log).  Anything else - LiveContainer's own
        // plist in host builds, a missing class - falls back to the shim.
        NSString *principal =
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPrincipalClass"];
        if ([principal isKindOfClass:NSString.class]) {
            Class cls = NSClassFromString(principal);
            if (cls && cls != self && [cls isSubclassOfClass:self]) {
                app = [[cls alloc] init];
            }
        }
        if (!app) app = [[self alloc] init];
        NSApp = app;
        FNShimLaunchLog([NSString stringWithFormat:
            @"fn: NSApp = %@ (bundle id %@, path %@, NSMainNibFile filtered: %@)",
            NSStringFromClass(app.class), NSBundle.mainBundle.bundleIdentifier,
            NSBundle.mainBundle.bundlePath,
            [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMainNibFile"] ? @"NO — STILL VISIBLE" : @"yes"]);
    });
    return NSApp;
}
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy { return YES; }
- (void)activateIgnoringOtherApps:(BOOL)flag {}
- (void)finishLaunching {
    // Do not create UIWindow objects before UIKit exists.  If the guest calls
    // finishLaunching explicitly, the delegate callbacks are delivered from
    // -run / FNAppDelegate once UIKit is actually up.
    if (FNUIKitStarted || UIApplication.sharedApplication != nil) [self fn_didLaunch];
}
- (void)fn_didLaunch {
    if (FNLaunched) return;
    NSNotification *will = [NSNotification notificationWithName:NSApplicationWillFinishLaunchingNotification object:self];
    NSNotification *did  = [NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:self];
    id<FNGuestAppDelegate> d = (id<FNGuestAppDelegate>)self.delegate;
    if ([d respondsToSelector:@selector(applicationWillFinishLaunching:)]) [d applicationWillFinishLaunching:will];
    [NSNotificationCenter.defaultCenter postNotification:will];
    FNLaunched = YES;
    if ([d respondsToSelector:@selector(applicationDidFinishLaunching:)]) [d applicationDidFinishLaunching:did];
    [NSNotificationCenter.defaultCenter postNotification:did];
    for (NSWindow *w in FNPendingWindows) [w makeKeyAndOrderFront:nil];
    [FNPendingWindows removeAllObjects];
}
- (void)run {
    // The guest's main() runs before any UIApplicationMain in this process, so
    // normally we start UIKit here.  If UIKit is already running (live-process
    // or a host that called UIApplicationMain itself), just drive the delegate
    // and pump the run loop instead of starting a second UIApplication.
    FNRunning = YES;
    if (FNUIKitStarted || UIApplication.sharedApplication != nil) {
        [self fn_didLaunch];
        CFRunLoopRun();
        FNRunning = NO;
        return;
    }
    FNUIKitStarted = YES;
    int argc = FNArgc > 0 ? FNArgc : 1;
    char **argv = FNArgv ? FNArgv : FNArgvFallback;
    @autoreleasepool {
        // The principal class MUST be ours: with nil, UIApplicationMain reads
        // NSPrincipalClass from the (guest-swapped) main Info.plist and tries
        // to use e.g. Unity's PlayerApplication - an NSApplication subclass,
        // not UIApplication - as the UIKit app class, which ends in
        // "unrecognized selector sent to class" for the first UIKit SPI
        // method the guest class does not implement (same device log).  The
        // guest's app object participates through NSApp (sharedApplication
        // instantiates the guest principal class) and FNAppDelegate.
        UIApplicationMain(argc, argv, NSStringFromClass(FNUIApplication.class),
                          NSStringFromClass(FNAppDelegate.class));
    }
    FNRunning = NO;
}
- (void)stop:(id)sender {
    FNRunning = NO;
    CFRunLoopStop(CFRunLoopGetMain());
}
- (void)terminate:(id)sender {
    id<FNGuestAppDelegate> d = (id<FNGuestAppDelegate>)self.delegate;
    if ([d respondsToSelector:@selector(applicationWillTerminate:)])
        [d applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:self]];
    exit(0);
}
- (BOOL)isRunning { return FNRunning; }
@end

#pragma mark - NSApplication compatibility stubs

@implementation NSApplication (FenestraExtras)
- (void)setMainMenu:(id)menu {}
- (id)mainMenu { return nil; }
- (void)setWindowsMenu:(id)menu {}
- (id)windowsMenu { return nil; }
- (void)setServicesMenu:(id)menu {}
- (id)servicesMenu { return nil; }
- (void)setHelpMenu:(id)menu {}
- (id)helpMenu { return nil; }
- (void)setAppleMenu:(id)menu {}
- (id)appleMenu { return nil; }
- (void)setApplicationIconImage:(id)image {}
- (id)applicationIconImage { return nil; }
- (void)setDockTile:(id)tile {}
- (id)dockTile { return nil; }
- (void)setAboutPanelOptions:(id)options {}
- (void)orderFrontStandardAboutPanel:(id)sender {}
- (void)orderFrontStandardAboutPanelWithOptions:(id)options {}
- (void)hide:(id)sender {}
- (void)unhide:(id)sender {}
- (void)hideOtherApplications:(id)sender {}
- (void)unhideAllApplications:(id)sender {}
- (void)arrangeInFront:(id)sender {}
- (void)preventWindowOrdering {}
- (void)discardEventsMatchingMask:(NSUInteger)mask beforeEvent:(id)event {}
- (id)nextEventMatchingMask:(NSUInteger)mask untilDate:(NSDate *)date
                     inMode:(NSString *)mode dequeue:(BOOL)dequeue { return nil; }
- (void)sendEvent:(id)event {}
- (void)postEvent:(id)event atStart:(BOOL)flag {}
- (void)updateWindows {}
- (void)setWindowsNeedUpdate:(BOOL)flag {}
- (NSArray *)windows { return @[]; }
- (NSWindow *)mainWindow { return nil; }
- (NSWindow *)keyWindow { return nil; }
- (NSWindow *)windowWithWindowNumber:(NSInteger)number { return nil; }
- (NSWindow *)modalWindow { return nil; }
- (NSInteger)beginModalSessionForWindow:(NSWindow *)window { return 0; }
- (void)endModalSession:(NSInteger)session {}
- (NSInteger)runModalForWindow:(NSWindow *)window { return 0; }
- (void)stopModal {}
- (void)abortModal {}
- (NSInteger)runModalSession:(NSInteger)session { return 0; }
- (void)deactivate {}
- (BOOL)isActive { return YES; }
- (BOOL)isHidden { return NO; }
- (NSInteger)activationPolicy { return 0; }
@end

@implementation FNAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    if (NSApp) [NSApp fn_didLaunch];
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    if (NSApp) [NSApp fn_didLaunch];
}
@end

int NSApplicationMain(int argc, const char *_Nonnull argv[_Nonnull]) {
    FNArgc = argc;
    FNArgv = (char **)argv;
    // Diagnostic for the 2026-12-03 device log ("Could not load NIB ...
    // 'MainMenu'"): the RAW CFBundle dict bypasses NSBundle methods, so if it
    // still carries the macOS launch keys the NSBundle-level filter could be
    // sidestepped by UIKit — the log will say so instead of failing silently.
    NSDictionary *raw = (__bridge NSDictionary *)CFBundleGetInfoDictionary(CFBundleGetMainBundle());
    if (raw[@"NSMainNibFile"] || raw[@"NSMainStoryboardFile"]) {
        FNShimLaunchLog([NSString stringWithFormat:
            @"fn: RAW main-bundle CFBundle Info.plist carries macOS launch keys "
            @"(NSMainNibFile=%@, NSMainStoryboardFile=%@); NSBundle-level filter "
            @"active, but the raw CFBundle dict still has them",
            raw[@"NSMainNibFile"], raw[@"NSMainStoryboardFile"]]);
    }
    [NSApplication sharedApplication];
    [NSApp run];
    return 0;
}
