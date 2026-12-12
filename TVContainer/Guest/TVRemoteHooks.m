#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <objc/runtime.h>
#import "../../LiveContainer/LCSharedUtils.h"
#import "../../LiveContainer/utils.h"
#import "../Runtime/TVPlatform.h"

// Preserve native guest focus and Back/Select behavior. Play/Pause opens a
// floating popup dock along one screen edge (like the phone LiveContainer
// Orbit plugin): jump straight to another installed guest, or return to the
// library. Edge, label mode, icon size, bar width, visible item count and
// the trigger (hold 2s by default, single press, or both) are customizable
// in TVContainer Settings → Popup Menu and read from the shared defaults
// when a guest window appears. UIKit routes normal presses to the guest.
@interface TVRemoteReturn : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)toggleDock:(UIGestureRecognizer *)gesture;
- (void)menuPressed:(UIGestureRecognizer *)gesture;
@end

@interface TVRemoteReturn ()
- (void)returnToLibraryDirectly;
@property (nonatomic, weak) UIViewController *activeDock;
@property (nonatomic) NSTimeInterval lastLongPressEndedAt;
@end

// Hold-to-open must fire at exactly 2.0s after the Play/Pause press goes
// down. UILongPressGestureRecognizer's own recognition on tvOS remote
// presses lands noticeably later than minimumPressDuration, so this
// subclass disables the superclass timer (huge minimumPressDuration) and
// drives the state machine from its own timer started in pressesBegan.
@interface TVHoldPressRecognizer : UILongPressGestureRecognizer
@property (nonatomic, strong) NSTimer *holdTimer;
@end

@implementation TVHoldPressRecognizer
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL playPause = NO;
    for (UIPress *press in presses) playPause |= press.type == UIPressTypePlayPause;
    if (!playPause) { [super pressesBegan:presses withEvent:event]; return; }
    [self.holdTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.holdTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer *timer) {
        if (weakSelf.state == UIGestureRecognizerStatePossible) {
            weakSelf.state = UIGestureRecognizerStateBegan;
        }
    }];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL playPause = NO;
    for (UIPress *press in presses) playPause |= press.type == UIPressTypePlayPause;
    if (!playPause) { [super pressesEnded:presses withEvent:event]; return; }
    [self.holdTimer invalidate];
    self.holdTimer = nil;
    self.state = self.state == UIGestureRecognizerStateBegan
        ? UIGestureRecognizerStateEnded : UIGestureRecognizerStateFailed;
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    [self.holdTimer invalidate];
    self.holdTimer = nil;
    if (self.state == UIGestureRecognizerStateBegan) {
        self.state = UIGestureRecognizerStateCancelled;
    } else {
        [super pressesCancelled:presses withEvent:event];
    }
}
- (void)reset {
    [super reset];
    [self.holdTimer invalidate];
    self.holdTimer = nil;
}
@end

// Popup preferences, written by the Settings UI (UserDefaults.standard in
// the library process) and read here from the shared lcUserDefaults.
static NSDictionary *TVPopupSettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    NSString *edge = [defaults stringForKey:@"tvPopup.edge"];
    if (![@[@"left", @"right", @"top", @"bottom"] containsObject:edge]) edge = @"right";
    NSString *labelMode = [defaults stringForKey:@"tvPopup.labelMode"];
    if (![@[@"icon", @"iconText"] containsObject:labelMode]) labelMode = @"iconText";
    NSString *iconSize = [defaults stringForKey:@"tvPopup.iconSize"];
    if (![@[@"small", @"medium", @"large"] containsObject:iconSize]) iconSize = @"medium";
    NSString *barWidth = [defaults stringForKey:@"tvPopup.barWidth"];
    if (![@[@"narrow", @"medium", @"wide"] containsObject:barWidth]) barWidth = @"medium";
    NSInteger visible = [defaults integerForKey:@"tvPopup.visibleCount"];
    if (visible < 3 || visible > 8) visible = 5;
    NSString *trigger = [defaults stringForKey:@"tvPopup.trigger"];
    if (![@[@"longPress", @"single", @"both"] containsObject:trigger]) trigger = @"longPress";
    return @{@"edge": edge, @"labelMode": labelMode, @"iconSize": iconSize,
             @"barWidth": barWidth, @"visibleCount": @(visible), @"trigger": trigger};
}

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
        [targets addObject:@{@"folder": folderURL.lastPathComponent, @"name": name,
                             @"container": container, @"path": folderURL.path, @"info": info ?: @{}}];
    }
    [targets sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    return targets;
}

// Best-effort guest icon, mirroring TVGuestIcon.load: icon names from the
// guest Info.plist resolved inside the guest bundle (its Assets.car), then
// loose icon PNGs in the bundle root.
static UIImage *TVGuestDockIcon(NSString *bundlePath, NSDictionary *info) {
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    void (^append)(id) = ^(id value) {
        if ([value isKindOfClass:NSString.class] && [(NSString *)value length]) [names addObject:value];
        if ([value isKindOfClass:NSArray.class]) [names addObjectsFromArray:[value reverseObjectEnumerator].allObjects];
    };
    for (NSString *key in @[@"CFBundleIcons~appletv", @"CFBundleIcons~tv", @"CFBundleIcons"]) {
        NSDictionary *primary = info[key][@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:NSDictionary.class]) {
            append(primary[@"CFBundleIconName"]);
            append(primary[@"CFBundleIconFiles"]);
            append(primary[@"CFBundleIconFile"]);
        }
    }
    append(info[@"CFBundleIconName"]);
    append(info[@"CFBundleIconFiles"]);
    append(info[@"CFBundleIconFile"]);
    [names addObjectsFromArray:@[@"App Icon - Small", @"App Icon", @"AppIcon", @"AppIcon-small", @"Icon"]];
    NSMutableSet<NSString *> *tried = [NSMutableSet set];
    for (NSString *name in names) {
        if (![name isKindOfClass:NSString.class] || [tried containsObject:name]) continue;
        [tried addObject:name];
        UIImage *image = [UIImage imageNamed:name inBundle:bundle compatibleWithTraitCollection:nil]
            ?: [UIImage imageWithContentsOfFile:[bundlePath stringByAppendingPathComponent:name]];
        if (image) return image;
    }
    for (NSString *file in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:bundlePath error:nil] ?: @[]) {
        NSString *lower = file.lowercaseString;
        if (([lower hasSuffix:@".png"] || [lower hasSuffix:@".lsr"]) &&
            [lower containsString:@"icon"]) {
            UIImage *image = [UIImage imageNamed:file inBundle:bundle compatibleWithTraitCollection:nil]
                ?: [UIImage imageWithContentsOfFile:[bundlePath stringByAppendingPathComponent:file]];
            if (image) return image;
        }
    }
    return nil;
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

#pragma mark - Dock item

@interface TVDockItem : UIControl
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic) BOOL showsName;
@property (nonatomic) BOOL fillsIcon;
@property (nonatomic) BOOL focusHighlighted;
- (instancetype)initWithIcon:(UIImage *)icon name:(NSString *)name
                   showsName:(BOOL)showsName fillsIcon:(BOOL)fillsIcon;
- (void)setGuestIcon:(UIImage *)icon;
@end

@implementation TVDockItem
- (instancetype)initWithIcon:(UIImage *)icon name:(NSString *)name
                   showsName:(BOOL)showsName fillsIcon:(BOOL)fillsIcon {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _showsName = showsName;
    _fillsIcon = fillsIcon;
    self.accessibilityLabel = name;
    self.layer.cornerRadius = 18;
    self.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:0.08];
    _iconView = [[UIImageView alloc] initWithImage:icon];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.layer.cornerRadius = fillsIcon ? 18 : 12;
    _iconView.clipsToBounds = YES;
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_iconView];
    _nameLabel = [UILabel new];
    _nameLabel.text = name;
    _nameLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
    _nameLabel.textColor = UIColor.whiteColor;
    _nameLabel.textAlignment = NSTextAlignmentCenter;
    _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _nameLabel.hidden = !showsName;
    _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_nameLabel];
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    if (showsName || !fillsIcon) {
        [constraints addObjectsFromArray:@[
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:4],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-4],
            [_nameLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-6],
        ]];
    }
    if (fillsIcon) {
        // The guest artwork fills the whole focus frame; the name (when
        // shown) sits in the strip below it inside the same tile.
        [constraints addObjectsFromArray:@[
            [_iconView.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_iconView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        ]];
        [constraints addObject:showsName
            ? [_iconView.bottomAnchor constraintEqualToAnchor:_nameLabel.topAnchor constant:-4]
            : [_iconView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]];
    } else {
        [constraints addObjectsFromArray:@[
            [_iconView.topAnchor constraintEqualToAnchor:self.topAnchor constant:8],
            [_iconView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_nameLabel.topAnchor constraintEqualToAnchor:_iconView.bottomAnchor constant:4],
        ]];
        if (!showsName) {
            [constraints addObject:
                [_iconView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-8]];
        }
    }
    [NSLayoutConstraint activateConstraints:constraints];
    return self;
}
- (void)setGuestIcon:(UIImage *)icon {
    if (!icon) return;
    self.iconView.image = icon;
    if (self.fillsIcon) self.iconView.contentMode = UIViewContentModeScaleAspectFill;
}
- (BOOL)canBecomeFocused { return YES; }
- (void)applyAppearance {
    CGFloat alpha = self.highlighted ? 0.45 : self.focusHighlighted ? 0.28 : 0.08;
    self.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:alpha];
    // A filled guest icon covers the tile background, so focus also gets
    // a border and shadow, like the tvOS home screen.
    self.layer.borderWidth = self.focusHighlighted ? 3 : 0;
    self.layer.borderColor = [UIColor.whiteColor colorWithAlphaComponent:0.9].CGColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = self.focusHighlighted ? 0.45 : 0;
    self.layer.shadowRadius = 14;
    self.layer.shadowOffset = CGSizeMake(0, 6);
}
- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)context
       withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {
    [super didUpdateFocusInContext:context withAnimationCoordinator:coordinator];
    self.focusHighlighted = context.nextFocusedView == self;
    BOOL focused = self.focusHighlighted;
    [coordinator addCoordinatedAnimations:^{
        self.transform = focused ? CGAffineTransformMakeScale(1.07, 1.07) : CGAffineTransformIdentity;
        [self applyAppearance];
    } completion:nil];
}
// On tvOS only system controls (UIButton and friends) turn a Select press
// into UIControlEventPrimaryActionTriggered automatically. A custom
// UIControl subclass receives the press but must send the action itself;
// without this the dock items took focus yet Select did nothing at all.
// Select is consumed here so it never leaks into the guest; every other
// press (Menu included) continues up the responder chain.
- (BOOL)isSelectPress:(NSSet<UIPress *> *)presses {
    for (UIPress *press in presses) if (press.type == UIPressTypeSelect) return YES;
    return NO;
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (![self isSelectPress:presses]) { [super pressesBegan:presses withEvent:event]; return; }
    self.highlighted = YES;
    [self applyAppearance];
}
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (![self isSelectPress:presses]) { [super pressesEnded:presses withEvent:event]; return; }
    BOOL wasHighlighted = self.highlighted;
    self.highlighted = NO;
    [self applyAppearance];
    if (wasHighlighted && self.isEnabled) {
        [self sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
    }
}
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (![self isSelectPress:presses]) { [super pressesCancelled:presses withEvent:event]; return; }
    self.highlighted = NO;
    [self applyAppearance];
}
@end

#pragma mark - Dock view controller

@interface TVPopupDockViewController : UIViewController
@property (nonatomic, copy) NSArray<NSDictionary *> *targets;
@property (nonatomic, copy) NSDictionary *settings;
@property (nonatomic, copy) void (^onSwitch)(NSDictionary *target);
@property (nonatomic, copy) void (^onReturn)(void);
@property (nonatomic, strong) TVDockItem *firstItem;
@property (nonatomic, weak) TVDockItem *focusedItem;
@end

@implementation TVPopupDockViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.35];

    NSString *edge = self.settings[@"edge"];
    BOOL vertical = [edge isEqualToString:@"left"] || [edge isEqualToString:@"right"];
    BOOL showsName = [self.settings[@"labelMode"] isEqualToString:@"iconText"];
    CGFloat iconSide = [self.settings[@"iconSize"] isEqualToString:@"small"] ? 64
        : [self.settings[@"iconSize"] isEqualToString:@"large"] ? 128 : 96;
    CGFloat padding = [self.settings[@"barWidth"] isEqualToString:@"narrow"] ? 16
        : [self.settings[@"barWidth"] isEqualToString:@"wide"] ? 44 : 28;
    NSInteger visible = [self.settings[@"visibleCount"] integerValue];

    // Item cross-axis must fit icon + label; the bar-width setting adds
    // breathing room around that minimum.
    CGFloat labelHeight = showsName ? 32 : 0;
    CGFloat itemWidth = MAX(iconSide, 120) + 16;
    CGFloat itemHeight = iconSide + labelHeight + 18;
    CGFloat spacing = 14;

    NSMutableArray<NSDictionary *> *items = [self.targets mutableCopy];
    [items addObject:@{@"name": @"返回 TVContainer", @"symbol": @"house.fill", @"action": @"return"}];
    [items addObject:@{@"name": @"取消", @"symbol": @"xmark", @"action": @"cancel"}];

    // iOS-dock sizing: the bar hugs exactly the items it shows — the
    // smaller of the visible-count setting and the actual item count —
    // along whichever axis the chosen edge runs. Along-axis length must
    // use the item dimension on that axis (width for a horizontal bar,
    // height for a vertical one); using the height for both cropped the
    // last item whenever tiles were wider than tall (icon-only mode or
    // small icons). Only a bar that would exceed the screen is capped,
    // and only then do extra items scroll in with focus.
    NSInteger shown = MIN(visible, (NSInteger)items.count);
    CGFloat itemAlong = vertical ? itemHeight : itemWidth;
    CGFloat itemCross = vertical ? itemWidth : itemHeight;
    CGFloat barCross = itemCross + padding * 2;
    CGFloat barAlong = shown * itemAlong + (shown - 1) * spacing + padding * 2;
    CGSize screen = UIScreen.mainScreen.bounds.size;
    barAlong = MIN(barAlong, (vertical ? screen.height : screen.width) - 72);

    UIVisualEffectView *bar = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    bar.layer.cornerRadius = 28;
    bar.clipsToBounds = YES;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:bar];

    UIScrollView *scroll = [UIScrollView new];
    scroll.showsVerticalScrollIndicator = NO;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:scroll];

    UIStackView *stack = [UIStackView new];
    stack.axis = vertical ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    stack.spacing = spacing;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    for (NSUInteger index = 0; index < items.count; index++) {
        NSDictionary *target = items[index];
        // Guest icons decode synchronously from the guest bundle; doing
        // that for every target before presenting made the dock appear
        // well after the hold had already triggered. Show a placeholder
        // immediately and swap the real icon in off the main thread.
        UIImage *icon = [UIImage systemImageNamed:target[@"symbol"] ?: @"app.fill"
                           withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:iconSide * 0.55]];
        BOOL isGuest = target[@"symbol"] == nil;
        TVDockItem *item = [[TVDockItem alloc] initWithIcon:icon name:target[@"name"]
                                                  showsName:showsName fillsIcon:isGuest];
        item.tintColor = UIColor.whiteColor;
        item.translatesAutoresizingMaskIntoConstraints = NO;
        [item.widthAnchor constraintEqualToConstant:itemWidth].active = YES;
        [item.heightAnchor constraintEqualToConstant:itemHeight].active = YES;
        if (!isGuest) {
            [item.iconView.widthAnchor constraintEqualToConstant:iconSide].active = YES;
            [item.iconView.heightAnchor constraintEqualToConstant:iconSide].active = YES;
        }
        item.tag = (NSInteger)index;
        [item addTarget:self action:@selector(itemChosen:) forControlEvents:UIControlEventPrimaryActionTriggered];
        if (!target[@"symbol"]) {
            NSString *path = target[@"path"];
            NSDictionary *info = target[@"info"];
            __weak TVDockItem *weakItem = item;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                UIImage *guestIcon = TVGuestDockIcon(path, info);
                if (!guestIcon) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakItem setGuestIcon:guestIcon];
                });
            });
        }
        [stack addArrangedSubview:item];
        if (!self.firstItem) self.firstItem = item;
    }

    // Pin the bar to the chosen edge, centered along it. The scroll view is
    // sized to the visible count; extra items scroll in with focus.
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [scroll.topAnchor constraintEqualToAnchor:bar.contentView.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:bar.contentView.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:bar.contentView.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:padding],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-padding],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:padding],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-padding],
    ]];
    if (vertical) {
        [constraints addObjectsFromArray:@[
            [bar.widthAnchor constraintEqualToConstant:barCross],
            [bar.heightAnchor constraintEqualToConstant:barAlong],
            [bar.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
            [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-padding * 2],
        ]];
        [constraints addObject:[edge isEqualToString:@"left"]
            ? [bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:36]
            : [bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-36]];
    } else {
        [constraints addObjectsFromArray:@[
            [bar.heightAnchor constraintEqualToConstant:barCross],
            [bar.widthAnchor constraintEqualToConstant:barAlong],
            [bar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [stack.heightAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.heightAnchor constant:-padding * 2],
        ]];
        [constraints addObject:[edge isEqualToString:@"top"]
            ? [bar.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:36]
            : [bar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-36]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
}
- (NSArray<id<UIFocusEnvironment>> *)preferredFocusEnvironments {
    return self.firstItem ? @[self.firstItem] : @[];
}
- (void)itemChosen:(TVDockItem *)item {
    NSMutableArray<NSDictionary *> *items = [self.targets mutableCopy];
    [items addObject:@{@"action": @"return"}];
    [items addObject:@{@"action": @"cancel"}];
    if (item.tag < 0 || (NSUInteger)item.tag >= items.count) return;
    NSDictionary *target = items[item.tag];
    NSString *action = target[@"action"];
    if ([action isEqualToString:@"cancel"]) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else if ([action isEqualToString:@"return"]) {
        void (^onReturn)(void) = self.onReturn;
        [self dismissViewControllerAnimated:NO completion:^{ if (onReturn) onReturn(); }];
    } else {
        void (^onSwitch)(NSDictionary *) = self.onSwitch;
        [self dismissViewControllerAnimated:NO completion:^{ if (onSwitch) onSwitch(target); }];
    }
}
- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)context
       withAnimationCoordinator:(UIFocusAnimationCoordinator *)coordinator {
    [super didUpdateFocusInContext:context withAnimationCoordinator:coordinator];
    if ([context.nextFocusedView isKindOfClass:TVDockItem.class]) {
        self.focusedItem = (TVDockItem *)context.nextFocusedView;
    }
}
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *press in presses) {
        if (press.type == UIPressTypeMenu) {
            [self dismissViewControllerAnimated:YES completion:nil];
            return;
        }
    }
    [super pressesBegan:presses withEvent:event];
}
// Fallback only: a focused dock item consumes Select itself, so this runs
// solely if a Select press ever reaches the view controller unhandled.
- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *press in presses) {
        if (press.type == UIPressTypeSelect && self.focusedItem) {
            [self itemChosen:self.focusedItem];
            return;
        }
    }
    [super pressesEnded:presses withEvent:event];
}
@end

#pragma mark - Trigger


// Full-screen transition shown while the process relaunches into another
// guest or back to the library, so the screen never flashes the tvOS home
// screen or a frozen guest frame in between.
static void TVShowTransitionOverlay(NSString *name) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) { window = candidate; break; }
        }
        if (window) break;
    }
    if (!window) return;
    UIView *overlay = [[UIView alloc] initWithFrame:window.bounds];
    overlay.backgroundColor = UIColor.blackColor;
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds) - 40);
    spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [spinner startAnimating];
    [overlay addSubview:spinner];
    if (name.length) {
        UILabel *label = [UILabel new];
        label.text = name;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
        [label sizeToFit];
        label.center = CGPointMake(CGRectGetMidX(overlay.bounds), CGRectGetMidY(overlay.bounds) + 30);
        label.autoresizingMask = spinner.autoresizingMask;
        [overlay addSubview:label];
    }
    [window addSubview:overlay];
}

@implementation TVRemoteReturn
+ (instancetype)shared {
    static TVRemoteReturn *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [TVRemoteReturn new]; });
    return instance;
}
// Whether the guest still has somewhere of its own to go back to: a
// presented controller (modal, player), a navigation stack deeper than
// its root (UIKit or SwiftUI NavigationStack, which is backed by a
// child UINavigationController), anywhere in the visible hierarchy.
// While that is true a Menu press belongs to the guest (exit playback,
// pop, dismiss); only at the guest's root does Menu mean "back to
// TVContainer" instead of the system default of dropping straight to
// the tvOS home screen. Our own dock is excluded: it handles Menu
// itself by closing.
static BOOL TVGuestHasInternalBack(UIViewController *controller, UIViewController *dock) {
    if (!controller || controller == dock) return NO;
    if (controller.presentedViewController &&
        controller.presentedViewController != dock) return YES;
    if ([controller isKindOfClass:UINavigationController.class] &&
        ((UINavigationController *)controller).viewControllers.count > 1) return YES;
    if ([NSStringFromClass(controller.class) containsString:@"AVPlayerViewController"]) return YES;
    for (UIViewController *child in controller.childViewControllers) {
        if (TVGuestHasInternalBack(child, dock)) return YES;
    }
    return NO;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceivePress:(UIPress *)press {
    if (press.type != UIPressTypeMenu) return NO;
    if (self.activeDock) return NO;
    UIWindow *window = (UIWindow *)gestureRecognizer.view;
    return !TVGuestHasInternalBack(window.rootViewController, self.activeDock);
}
- (void)menuPressed:(UIGestureRecognizer *)gesture {
    if (self.activeDock) return;
    [self returnToLibraryDirectly];
}
- (void)returnToLibraryDirectly {
    TVShowTransitionOverlay(@"TVContainer");
    [NSUserDefaults.lcUserDefaults setObject:@"ui" forKey:@"selected"];
    [NSUserDefaults.lcUserDefaults removeObjectForKey:@"selectedContainer"];
    [NSUserDefaults.lcUserDefaults synchronize];
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}
- (void)switchToFolder:(NSString *)folder container:(NSString *)container name:(NSString *)name {
    TVShowTransitionOverlay(name);
    // The same defaults writes TVLaunchGuestFolder performs for a launch
    // from the library, followed by the same classic-mode relaunch the
    // return path above already uses from inside a guest.
    NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults ?: NSUserDefaults.standardUserDefaults;
    [defaults setObject:folder forKey:@"selected"];
    [defaults setObject:container forKey:@"selectedContainer"];
    [defaults synchronize];
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}
- (void)toggleDock:(UIGestureRecognizer *)gesture {
    BOOL isLongPress = [gesture isKindOfClass:UILongPressGestureRecognizer.class];
    if (isLongPress && gesture.state != UIGestureRecognizerStateBegan) {
        if (gesture.state == UIGestureRecognizerStateEnded ||
            gesture.state == UIGestureRecognizerStateCancelled) {
            self.lastLongPressEndedAt = NSDate.timeIntervalSinceReferenceDate;
        }
        return;
    }
    NSString *trigger = TVPopupSettings()[@"trigger"];
    if (isLongPress && [trigger isEqualToString:@"single"]) return;
    if (!isLongPress) {
        if ([trigger isEqualToString:@"longPress"]) return;
        // A hold that already opened the dock must not re-toggle it as a
        // tap when the button is released.
        if (NSDate.timeIntervalSinceReferenceDate - self.lastLongPressEndedAt < 0.6) return;
    }
    UIWindow *gestureWindow = [gesture.view isKindOfClass:UIWindow.class] ? (UIWindow *)gesture.view : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Pressing again while the dock is up closes it.
        if (self.activeDock.presentingViewController) {
            [self.activeDock dismissViewControllerAnimated:YES completion:nil];
            self.activeDock = nil;
            return;
        }
        self.activeDock = nil;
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
        TVPopupDockViewController *dock = [TVPopupDockViewController new];
        dock.targets = targets;
        dock.settings = TVPopupSettings();
        dock.modalPresentationStyle = UIModalPresentationOverFullScreen;
        dock.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        __weak typeof(self) weakSelf = self;
        dock.onSwitch = ^(NSDictionary *target) {
            weakSelf.activeDock = nil;
            [weakSelf switchToFolder:target[@"folder"] container:target[@"container"] name:target[@"name"]];
        };
        dock.onReturn = ^{
            weakSelf.activeDock = nil;
            [weakSelf returnToLibraryDirectly];
        };
        self.activeDock = dock;
        // No presentation animation: the dock must be on screen the
        // moment the 2s hold fires, not a cross-dissolve later.
        [presenter presentViewController:dock animated:NO completion:nil];
    });
}
@end
static void addReturnGesture(UIWindow *window) {
    if (objc_getAssociatedObject(window, @selector(tv_makeKeyAndVisible))) return;
    // Both recognizers are always installed; which ones act is decided by
    // the trigger setting at press time, except that a single-press dock
    // must swallow the press so the guest does not also pause. That part
    // is fixed when the guest window appears, matching "settings apply
    // next time you enter a guest".
    NSString *trigger = TVPopupSettings()[@"trigger"];
    TVHoldPressRecognizer *hold = [[TVHoldPressRecognizer alloc]
        initWithTarget:TVRemoteReturn.shared action:@selector(toggleDock:)];
    hold.allowedPressTypes = @[@(UIPressTypePlayPause)];
    // The subclass times the exact 2.0s itself; keep the superclass
    // recognizer from ever recognizing on its own (later) schedule.
    hold.minimumPressDuration = 3600;
    hold.cancelsTouchesInView = NO;
    [window addGestureRecognizer:hold];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:TVRemoteReturn.shared action:@selector(toggleDock:)];
    tap.allowedPressTypes = @[@(UIPressTypePlayPause)];
    tap.cancelsTouchesInView = ![trigger isEqualToString:@"longPress"];
    [window addGestureRecognizer:tap];
    // Menu at the guest root returns to the TVContainer library instead
    // of exiting to the tvOS home screen; the delegate lets the press
    // through untouched while the guest has internal navigation to
    // unwind (playback, pushed screens, modals).
    UITapGestureRecognizer *menu = [[UITapGestureRecognizer alloc]
        initWithTarget:TVRemoteReturn.shared action:@selector(menuPressed:)];
    menu.allowedPressTypes = @[@(UIPressTypeMenu)];
    menu.cancelsTouchesInView = YES;
    menu.delegate = TVRemoteReturn.shared;
    [window addGestureRecognizer:menu];
    objc_setAssociatedObject(window, @selector(tv_makeKeyAndVisible), @[hold, tap, menu],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
