#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "../../LiveContainer/LCSharedUtils.h"
#import "../../LiveContainer/utils.h"
#import "../Runtime/TVPlatform.h"

// Preserve native guest focus and Back/Select behavior. A long Play/Pause
// press opens a switcher menu: jump straight to another installed guest, or
// return to the library. UIKit routes normal presses to the guest.
@interface TVRemoteReturn : NSObject
+ (instancetype)shared;
- (void)returnToLibrary:(UILongPressGestureRecognizer *)gesture;
@end

@interface TVRemoteReturn ()
@property (nonatomic, weak) UIAlertController *activeMenu;
@end

// Enumerate the installed guests exactly like TVLibrary.reload: folders
// ending in .app under Documents/Applications whose Info.plist carries a
// bundle identifier, named by CFBundleDisplayName / CFBundleName / the
// identifier, sorted by display name. A folder is only a switch target when
// TVLaunchGuestFolder could launch it, i.e. its LCAppInfo.plist names a
// valid LCDataUUID. The running guest is recognized by that same LCDataUUID
// (the identity TVLaunchGuestFolder compares against guestAppInfo): it is
// left out of the targets and its display name is returned for the title.
static NSArray<NSDictionary *> *TVSwitchTargets(NSString **currentName) {
    if (currentName) *currentName = nil;
    NSURL *root = [TVStorageRoot() URLByAppendingPathComponent:@"Documents/Applications" isDirectory:YES];
    NSArray<NSURL *> *folders = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil options:0 error:nil];
    NSString *currentContainer = [NSUserDefaults guestAppInfo][@"LCDataUUID"];
    if (![currentContainer isKindOfClass:NSString.class]) currentContainer = nil;
    NSMutableArray<NSDictionary *> *targets = [NSMutableArray array];
    for (NSURL *folderURL in folders ?: @[]) {
        if (![folderURL.pathExtension isEqualToString:@"app"]) continue;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[folderURL URLByAppendingPathComponent:@"Info.plist"]];
        NSString *identifier = info[@"CFBundleIdentifier"];
        if (![identifier isKindOfClass:NSString.class] || !identifier.length) continue;
        NSString *name = info[@"CFBundleDisplayName"];
        if (![name isKindOfClass:NSString.class] || !name.length) name = info[@"CFBundleName"];
        if (![name isKindOfClass:NSString.class] || !name.length) name = identifier;
        NSDictionary *metadata = [NSDictionary dictionaryWithContentsOfURL:[folderURL URLByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSString *container = metadata[@"LCDataUUID"];
        if (![container isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:container]) continue;
        if (currentContainer && [container isEqualToString:currentContainer]) {
            if (currentName) *currentName = name;
            continue;
        }
        [targets addObject:@{@"folder": folderURL.lastPathComponent, @"name": name, @"container": container}];
    }
    [targets sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    return targets;
}

// The view controller a menu should be presented from: the topmost presented
// controller, descending into container controllers, so the menu stacks
// above whatever the guest itself is showing.
static UIViewController *TVTopViewController(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    for (;;) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:UINavigationController.class] &&
                   ((UINavigationController *)top).visibleViewController) {
            top = ((UINavigationController *)top).visibleViewController;
        } else if ([top isKindOfClass:UITabBarController.class] &&
                   ((UITabBarController *)top).selectedViewController) {
            top = ((UITabBarController *)top).selectedViewController;
        } else {
            return top;
        }
    }
}

static UIWindow *TVPresenterWindow(UIWindow *preferred) {
    if (preferred.rootViewController) return preferred;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        UIWindow *first = nil;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.rootViewController) continue;
            if (window.isKeyWindow) return window;
            if (!first) first = window;
        }
        if (first) return first;
    }
    return nil;
}

@implementation TVRemoteReturn
+ (instancetype)shared {
    static TVRemoteReturn *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [TVRemoteReturn new]; });
    return instance;
}
- (void)returnToLibraryDirectly {
    [NSUserDefaults.lcUserDefaults setObject:@"ui" forKey:@"selected"];
    [NSUserDefaults.lcUserDefaults removeObjectForKey:@"selectedContainer"];
    [NSUserDefaults.lcUserDefaults synchronize];
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}
- (void)switchToFolder:(NSString *)folder container:(NSString *)container {
    // The same defaults writes TVLaunchGuestFolder performs for a launch
    // from the library, followed by the same classic-mode relaunch the
    // return path above already uses from inside a guest.
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    [defaults setObject:folder forKey:@"selected"];
    [defaults setObject:container forKey:@"selectedContainer"];
    [defaults synchronize];
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}
- (void)returnToLibrary:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIWindow *gestureWindow = [gesture.view isKindOfClass:UIWindow.class] ? (UIWindow *)gesture.view : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        // A menu we already put up is still on screen: leave it alone.
        if (self.activeMenu.presentingViewController) return;
        self.activeMenu = nil;
        NSString *currentName = nil;
        NSArray<NSDictionary *> *targets = TVSwitchTargets(&currentName);
        UIWindow *window = TVPresenterWindow(gestureWindow);
        UIViewController *presenter = window ? TVTopViewController(window) : nil;
        // Nothing to switch to, or nowhere to present from: keep the
        // long-standing behavior of going straight back to the library.
        if (!targets.count || !presenter) {
            [self returnToLibraryDirectly];
            return;
        }
        UIAlertController *menu = [UIAlertController alertControllerWithTitle:currentName ?: @"TVContainer"
            message:@"Switch to another app, or return to the TVContainer library."
            preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSDictionary *target in targets) {
            NSString *folder = target[@"folder"];
            NSString *container = target[@"container"];
            [menu addAction:[UIAlertAction actionWithTitle:target[@"name"] style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    self.activeMenu = nil;
                    [self switchToFolder:folder container:container];
                }]];
        }
        [menu addAction:[UIAlertAction actionWithTitle:@"Return to TVContainer" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                self.activeMenu = nil;
                [self returnToLibraryDirectly];
            }]];
        [menu addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
            handler:^(UIAlertAction *action) {
                self.activeMenu = nil;
            }]];
        self.activeMenu = menu;
        [presenter presentViewController:menu animated:YES completion:nil];
    });
}
@end
static void addReturnGesture(UIWindow *window) {
    if (objc_getAssociatedObject(window, @selector(tv_makeKeyAndVisible))) return;
    UILongPressGestureRecognizer *gesture = [[UILongPressGestureRecognizer alloc] initWithTarget:TVRemoteReturn.shared action:@selector(returnToLibrary:)];
    gesture.allowedPressTypes = @[@(UIPressTypePlayPause)];
    gesture.minimumPressDuration = 2;
    gesture.cancelsTouchesInView = NO;
    [window addGestureRecognizer:gesture];
    objc_setAssociatedObject(window, @selector(tv_makeKeyAndVisible), gesture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
@implementation UIWindow(TVContainerRemote)
- (void)tv_makeKeyAndVisible {
    addReturnGesture(self);
    [self tv_makeKeyAndVisible];
}
@end
__attribute__((constructor)) static void installTVRemoteHooks(void) {
    method_exchangeImplementations(class_getInstanceMethod(UIWindow.class, @selector(makeKeyAndVisible)),
                                   class_getInstanceMethod(UIWindow.class, @selector(tv_makeKeyAndVisible)));
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if ([scene isKindOfClass:UIWindowScene.class])
                for (UIWindow *window in ((UIWindowScene *)scene).windows) addReturnGesture(window);
    });
}
