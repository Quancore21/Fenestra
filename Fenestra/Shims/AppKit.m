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

#pragma mark - Constants / notifications

NSNotificationName const NSApplicationWillFinishLaunchingNotification = @"NSApplicationWillFinishLaunchingNotification";
NSNotificationName const NSApplicationDidFinishLaunchingNotification  = @"NSApplicationDidFinishLaunchingNotification";
NSNotificationName const NSApplicationWillTerminateNotification       = @"NSApplicationWillTerminateNotification";
NSNotificationName const NSWindowDidResizeNotification                = @"NSWindowDidResizeNotification";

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

#pragma mark - NSWindow

@interface FNHostViewController : UIViewController
@property (nonatomic, strong) UIView *content;
@end
@implementation FNHostViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.content.frame = self.view.bounds;
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidResizeNotification object:nil];
}
@end

static NSMutableArray *FNPendingWindows;   // windows ordered front before UIKit finished launching
static BOOL FNLaunched = NO;

@interface NSWindow : UIResponder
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
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
    if (!_uiWindow) _uiWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    FNHostViewController *vc = [FNHostViewController new];
    vc.content = _contentView;
    [vc.view addSubview:_contentView];
    _contentView.frame = vc.view.bounds;
    _contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _uiWindow.rootViewController = vc;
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

#pragma mark - NSApplication

@interface FNAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@interface NSApplication : UIResponder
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
    dispatch_once(&once, ^{ NSApp = [[NSApplication alloc] init]; });
    return NSApp;
}
- (BOOL)setActivationPolicy:(NSApplicationActivationPolicy)policy { return YES; }
- (void)activateIgnoringOtherApps:(BOOL)flag {}
- (void)finishLaunching { [self fn_didLaunch]; }
- (void)fn_didLaunch {
    if (FNLaunched) return;
    NSNotification *will = [NSNotification notificationWithName:NSApplicationWillFinishLaunchingNotification object:self];
    NSNotification *did  = [NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:self];
    id d = self.delegate;
    if ([d respondsToSelector:@selector(applicationWillFinishLaunching:)]) [d applicationWillFinishLaunching:will];
    [NSNotificationCenter.defaultCenter postNotification:will];
    FNLaunched = YES;
    if ([d respondsToSelector:@selector(applicationDidFinishLaunching:)]) [d applicationDidFinishLaunching:did];
    [NSNotificationCenter.defaultCenter postNotification:did];
    for (NSWindow *w in FNPendingWindows) [w makeKeyAndOrderFront:nil];
    [FNPendingWindows removeAllObjects];
}
- (void)run {
    // Hands the process to UIKit exactly like an iOS app would; LiveContainer's bootstrap
    // already provides the host UIApplication environment for this call.
    @autoreleasepool { UIApplicationMain(0, NULL, nil, NSStringFromClass(FNAppDelegate.class)); }
}
- (void)stop:(id)sender {}
- (void)terminate:(id)sender {
    id d = self.delegate;
    if ([d respondsToSelector:@selector(applicationWillTerminate:)])
        [d applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:self]];
    exit(0);
}
- (BOOL)isRunning { return FNLaunched; }
@end

@implementation FNAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    [NSApp fn_didLaunch];
    return YES;
}
@end

int NSApplicationMain(int argc, const char *_Nonnull argv[_Nonnull]) {
    [NSApplication sharedApplication];
    [NSApp run];
    return 0;
}
