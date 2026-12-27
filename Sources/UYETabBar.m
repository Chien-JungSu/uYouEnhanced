#import "UYETabBar.h"
#import "UYEGlass.h"
#import "UYEFeatures.h"
#import "UYEOfflineMode.h"
#import "uYouPlus.h"
#import "UYTLog.h"
#import <objc/message.h>

// What the system uses on iPhones. The real position is measured, see alignWithRect:.
static const CGFloat kBarHeight = 83;
static const CGFloat kGlassHeight = 62;
static const CGFloat kIconSize = 28;
static const CGFloat kPhotoSize = 26;
static const NSUInteger kMaxTitles = 5; // More tabs have no space for their names
static const NSInteger kNotificationsBadgeTag = 9999; // See NotificationsTab.xm
static NSString *const kAccountTab = @"FElibrary"; // Its photo is loaded later
static CGFloat glassMargin = 21;

static const void *kIconKey = &kIconKey;
static const void *kKindKey = &kKindKey;
static const void *kHiddenViewsKey = &kHiddenViewsKey;
static const void *kBackgroundKey = &kBackgroundKey;
static const void *kRecognizersKey = &kRecognizersKey;
static BOOL hasNoGlass; // The system's bar isn't as expected

// Of the app's classes, none of it is certain
@protocol UYEPivotItem <NSObject>
@optional
- (id)renderer;
- (NSString *)pivotIdentifier;
- (UIButton *)navigationButton;
- (UIView *)indicatorDot;
- (BOOL)selected;
- (BOOL)isSelected;
- (void)doTap;
- (void)doLongPress;
@end

@protocol UYEPivotItemRenderer <NSObject>
@optional
- (NSString *)pivotIdentifier;
- (id)accessibility;
- (id)accessibilityData;
- (NSString *)label;
- (BOOL)hasOnLongPress;
@end

@protocol UYEPivotBar <NSObject>
@optional
- (UIView *)contentView;
- (NSArray *)itemViews;
- (BOOL)isVertical;
@end

typedef UIView<UYEPivotItem> UYEItemView;

@interface UYETabBarPress : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UYETabBar *tabBar;
@end

@interface UYETabBar () <UITabBarDelegate>
@property (nonatomic, weak) UIView *pivotBar;
@property (nonatomic, copy) NSArray<UYEItemView *> *itemViews;
@property (nonatomic, copy) NSString *identifiers; // For the log
@property (nonatomic, strong) UYETabBarPress *press;
@property (nonatomic) CGFloat offset;
@property (nonatomic) NSInteger searches; // For its glass
@property (nonatomic) BOOL ignoresTaps;
- (nullable UYEItemView *)itemViewAtPoint:(CGPoint)point;
- (BOOL)isDisabled:(UYEItemView *)itemView;
@end

#pragma mark - The app's bar

static UYETabBar *tabBarOf(UIView *pivotBar) {
    for (UIView *subview in pivotBar.subviews) {
        if ([subview isKindOfClass:[UYETabBar class]]) return (UYETabBar *)subview;
    }
    return nil;
}

static BOOL isVisible(UIView *view) {
    return view && !view.hidden && view.alpha > 0.01 && !CGRectIsEmpty(view.bounds);
}

static UIView *findView(UIView *view, NSInteger depth, BOOL (^predicate)(UIView *view)) {
    for (UIView *subview in view.subviews) {
        if (predicate(subview)) return subview;
        UIView *found = depth > 0 ? findView(subview, depth - 1, predicate) : nil;
        if (found) return found;
    }
    return nil;
}

static UIButton *buttonOf(UYEItemView *itemView) {
    UIButton *button = [itemView respondsToSelector:@selector(navigationButton)] ? [itemView navigationButton] : nil;
    return [button isKindOfClass:[UIButton class]] ? button : nil;
}

static id<UYEPivotItemRenderer> rendererOf(UYEItemView *itemView) {
    return [itemView respondsToSelector:@selector(renderer)] ? [itemView renderer] : nil;
}

static NSString *identifierOf(UYEItemView *itemView) {
    NSString *identifier = [itemView respondsToSelector:@selector(pivotIdentifier)] ? [itemView pivotIdentifier] : nil;
    if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) {
        id<UYEPivotItemRenderer> renderer = rendererOf(itemView);
        identifier = [renderer respondsToSelector:@selector(pivotIdentifier)] ? [renderer pivotIdentifier] : nil;
    }
    return [identifier isKindOfClass:[NSString class]] && identifier.length > 0 ? identifier : nil;
}

static BOOL isItemSelected(UYEItemView *itemView) {
    if ([itemView respondsToSelector:@selector(selected)]) return [itemView selected];
    if ([itemView respondsToSelector:@selector(isSelected)]) return [itemView isSelected];
    return buttonOf(itemView).selected;
}

// For items that don't have doTap
static UIControl *controlOf(UYEItemView *itemView) {
    if ([itemView isKindOfClass:[UIControl class]] && ((UIControl *)itemView).allTargets.count > 0) return (UIControl *)itemView;
    return (UIControl *)findView(itemView, 2, ^BOOL(UIView *view) {
        return [view isKindOfClass:[UIControl class]] && (((UIControl *)view).allControlEvents & UIControlEventTouchUpInside);
    });
}

static NSString *titleOf(UYEItemView *itemView) {
    UIButton *button = buttonOf(itemView);
    if (button.titleLabel.hidden || button.titleLabel.alpha < 0.01) return nil;
    NSString *title = [button titleForState:UIControlStateNormal] ?: [button attributedTitleForState:UIControlStateNormal].string;
    return title.length > 0 ? title : nil;
}

static UIImage *imageOf(UYEItemView *itemView, BOOL isSelected);

static void collectItemViews(UIView *view, Class itemClass, NSInteger depth, NSMutableArray<UIView *> *result) {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:itemClass]) {
            [result addObject:subview];
        } else if (depth > 0) {
            collectItemViews(subview, itemClass, depth - 1, result);
        }
    }
}

static NSArray *allItemViewsOf(UIView<UYEPivotBar> *pivotBar) {
    if ([pivotBar respondsToSelector:@selector(itemViews)]) {
        NSArray *views = [pivotBar itemViews];
        if ([views isKindOfClass:[NSArray class]]) return views;
    }
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    Class itemClass = NSClassFromString(@"YTPivotBarItemView");
    if (itemClass) collectItemViews(pivotBar, itemClass, 4, views);
    BOOL isRightToLeft = pivotBar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    [views sortUsingComparator:^NSComparisonResult(UIView *first, UIView *second) {
        CGFloat x = [first convertPoint:CGPointZero toView:pivotBar].x, otherX = [second convertPoint:CGPointZero toView:pivotBar].x;
        if (x == otherX) return NSOrderedSame;
        return (x < otherX) != isRightToLeft ? NSOrderedAscending : NSOrderedDescending;
    }];
    return views;
}

static void logReason(NSString *reason) {
    static NSString *lastReason;
    if ([reason isEqualToString:lastReason]) return;
    lastReason = reason;
    UYTDebugWarn(@"[UYETabBar] The app's own bar is used: %@", reason);
}

// nil if one of them can't be shown or used, as it would be missing then
static NSArray<UYEItemView *> *itemViewsOf(UIView<UYEPivotBar> *pivotBar) {
    if ([pivotBar respondsToSelector:@selector(isVertical)] && [pivotBar isVertical]) return nil;

    NSMutableArray<UYEItemView *> *itemViews = [NSMutableArray array];
    for (UYEItemView *view in allItemViewsOf(pivotBar)) {
        if (![view isKindOfClass:[UIView class]] || view.hidden) continue;
        BOOL hasContent = titleOf(view) || imageOf(view, NO);
        if (!hasContent && !rendererOf(view)) continue; // Not in use
        if (![view respondsToSelector:@selector(doTap)] && !controlOf(view)) {
            logReason([NSString stringWithFormat:@"%@ can't be tapped", NSStringFromClass([view class])]);
            return nil;
        }
        if (!hasContent && ![identifierOf(view) isEqualToString:kAccountTab]) {
            logReason([NSString stringWithFormat:@"%@ has no icon", identifierOf(view)]);
            return nil;
        }
        [itemViews addObject:view];
    }
    return itemViews;
}

static UIView *contentViewOf(UIView<UYEPivotBar> *pivotBar, UIView *itemView) {
    UIView *contentView = [pivotBar respondsToSelector:@selector(contentView)] ? [pivotBar contentView] : nil;
    if ([contentView isKindOfClass:[UIView class]] && contentView != pivotBar) return contentView;
    UIView *view = itemView;
    while (view && view.superview != pivotBar) view = view.superview;
    return view;
}

#pragma mark - Icons

typedef NS_ENUM(NSInteger, UYEIconKind) {
    UYEIconKindPlain, // One color, so it can have any
    UYEIconKindColored,
    UYEIconKindPhoto // Fills its area
};

// The icons are drawn in the color of the app's bar already, but the glass needs its own
static UYEIconKind findKind(UIImage *image) {
    if (image.renderingMode == UIImageRenderingModeAlwaysTemplate || image.isSymbolImage) return UYEIconKindPlain;
    const NSInteger size = 16;
    uint8_t pixels[16 * 16 * 4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, size, size, 8, size * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) return UYEIconKindPlain;
    UIGraphicsPushContext(context);
    [image drawInRect:CGRectMake(0, 0, size, size)];
    UIGraphicsPopContext();
    CGContextRelease(context);

    NSInteger covered = 0;
    CGFloat minimum[3] = {1, 1, 1}, maximum[3] = {0, 0, 0};
    for (NSInteger i = 0; i < size * size; i++) {
        CGFloat alpha = pixels[4 * i + 3];
        if (alpha < 128) continue;
        covered++;
        for (NSInteger j = 0; j < 3; j++) {
            CGFloat value = pixels[4 * i + j] / alpha;
            minimum[j] = MIN(minimum[j], value);
            maximum[j] = MAX(maximum[j], value);
        }
    }
    BOOL isPlain = YES;
    for (NSInteger j = 0; j < 3; j++) {
        if (maximum[j] - minimum[j] > 0.15) isPlain = NO;
    }
    if (isPlain) return UYEIconKindPlain;
    return covered > size * size * 0.65 ? UYEIconKindPhoto : UYEIconKindColored;
}

static UYEIconKind kindOf(UIImage *image) {
    NSNumber *kind = objc_getAssociatedObject(image, kKindKey);
    if (!kind) {
        kind = @(findKind(image));
        objc_setAssociatedObject(image, kKindKey, kind, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return kind.integerValue;
}

static UIImage *resized(UIImage *image, CGSize size, BOOL isRound) {
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect bounds = {CGPointZero, size};
        if (isRound) [[UIBezierPath bezierPathWithOvalInRect:bounds] addClip];
        CGFloat scale = MAX(size.width / image.size.width, size.height / image.size.height);
        CGSize filled = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((size.width - filled.width) / 2, (size.height - filled.height) / 2, filled.width, filled.height)];
    }];
}

static UIImage *iconFor(UIImage *image) {
    if (!image || image.size.width < 1 || image.size.height < 1) return nil;
    UIImage *icon = objc_getAssociatedObject(image, kIconKey);
    if (icon) return icon;

    UYEIconKind kind = kindOf(image);
    icon = image;
    CGFloat side = MAX(image.size.width, image.size.height);
    if (kind == UYEIconKindPhoto) {
        CGFloat photoSide = MIN(side, kPhotoSize);
        icon = resized(image, CGSizeMake(photoSide, photoSide), YES);
    } else if (side > kIconSize) {
        icon = resized(image, CGSizeMake(image.size.width * kIconSize / side, image.size.height * kIconSize / side), NO);
    }
    icon = [icon imageWithRenderingMode:kind == UYEIconKindPlain ? UIImageRenderingModeAlwaysTemplate : UIImageRenderingModeAlwaysOriginal];
    // The same object again next time, it is compared with the one of the item
    if (icon != image) objc_setAssociatedObject(image, kIconKey, icon, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return icon;
}

static UIImage *imageBesideButton(UYEItemView *itemView, UIButton *button, BOOL onlyPhotos) {
    UIImageView *imageView = (UIImageView *)findView(itemView, 3, ^BOOL(UIView *view) {
        if (![view isKindOfClass:[UIImageView class]] || !isVisible(view) || view.bounds.size.width < 14) return NO;
        UIImage *image = ((UIImageView *)view).image;
        if (!image || (button && [view isDescendantOfView:button])) return NO;
        return !onlyPhotos || kindOf(image) == UYEIconKindPhoto;
    });
    return imageView.image;
}

static UIImage *imageOf(UYEItemView *itemView, BOOL isSelected) {
    UIButton *button = buttonOf(itemView);
    return imageBesideButton(itemView, button, YES)
        ?: [button imageForState:isSelected ? UIControlStateSelected : UIControlStateNormal]
        ?: button.imageView.image
        ?: imageBesideButton(itemView, button, NO);
}

#pragma mark - Badges

// nil without one, an empty string for a dot
static NSString *badgeOf(UYEItemView *itemView) {
    UIView *badge = [itemView respondsToSelector:@selector(indicatorDot)] ? [itemView indicatorDot] : nil;
    if (!badge.superview || !isVisible(badge)) {
        Class dotClass = NSClassFromString(@"YTPivotBarIndicatorView");
        Class countClass = NSClassFromString(@"YTCountView");
        badge = findView(itemView, 3, ^BOOL(UIView *view) {
            BOOL isBadge = view.tag == kNotificationsBadgeTag || (dotClass && [view isKindOfClass:dotClass]) || (countClass && [view isKindOfClass:countClass]);
            return isBadge && isVisible(view);
        });
    }
    if (!badge) return nil;
    UILabel *label = [badge isKindOfClass:[UILabel class]] ? (UILabel *)badge : (UILabel *)findView(badge, 2, ^BOOL(UIView *view) {
        return [view isKindOfClass:[UILabel class]] && isVisible(view);
    });
    return label.text ?: @"";
}

#pragma mark - Long press

static UILongPressGestureRecognizer *longPressOf(UIView *view) {
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if ([recognizer isKindOfClass:[UILongPressGestureRecognizer class]] && recognizer.enabled) return (UILongPressGestureRecognizer *)recognizer;
    }
    return nil;
}

static UILongPressGestureRecognizer *longPressOfItem(UYEItemView *itemView) {
    UIView *view = longPressOf(itemView) ? itemView : findView(itemView, 2, ^BOOL(UIView *subview) {
        return longPressOf(subview) != nil;
    });
    return longPressOf(view);
}

static BOOL hasLongPress(UYEItemView *itemView) {
    id<UYEPivotItemRenderer> renderer = rendererOf(itemView);
    if ([renderer respondsToSelector:@selector(hasOnLongPress)] && ![renderer hasOnLongPress]) return NO;
    return [itemView respondsToSelector:@selector(doLongPress)] || longPressOfItem(itemView);
}

// The app's recognizer gets no touches below the glass, so its action is called with the one of the glass
static void performLongPress(UYEItemView *itemView, UIGestureRecognizer *recognizer) {
    if ([itemView respondsToSelector:@selector(doLongPress)]) {
        [itemView doLongPress];
        return;
    }
    @try {
        for (id entry in [longPressOfItem(itemView) valueForKey:@"_targets"]) {
            Ivar targetIvar = class_getInstanceVariable(object_getClass(entry), "_target");
            Ivar actionIvar = class_getInstanceVariable(object_getClass(entry), "_action");
            if (!targetIvar || !actionIvar) continue;
            id target = object_getIvar(entry, targetIvar);
            SEL action = *(SEL *)((uint8_t *)(__bridge void *)entry + ivar_getOffset(actionIvar));
            NSMethodSignature *signature = action ? [target methodSignatureForSelector:action] : nil;
            if (signature.numberOfArguments == 2) {
                ((void (*)(id, SEL))objc_msgSend)(target, action);
            } else if (signature.numberOfArguments == 3) {
                ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
            }
        }
    } @catch (NSException *exception) {
        UYTDebugWarn(@"[UYETabBar] The long press failed: %@", exception.reason);
    }
}

// Not the tab bar itself, that would replace UIKit's own implementation
@implementation UYETabBarPress
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    UYEItemView *itemView = [self.tabBar itemViewAtPoint:[recognizer locationInView:self.tabBar]];
    return itemView && ![self.tabBar isDisabled:itemView] && hasLongPress(itemView);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
@end

#pragma mark -

@implementation UYETabBar

+ (void)updateInPivotBar:(UIView<UYEPivotBar> *)pivotBar {
    NSArray<UYEItemView *> *itemViews = hasNoGlass ? nil : itemViewsOf(pivotBar);
    UIView *contentView = contentViewOf(pivotBar, itemViews.firstObject);
    if (itemViews.count == 0 || !contentView) {
        [self showAppBar:pivotBar];
        return;
    }

    UYETabBar *tabBar = tabBarOf(pivotBar);
    if (!tabBar) {
        tabBar = [[UYETabBar alloc] initWithFrame:CGRectZero];
        tabBar.pivotBar = pivotBar;
        [tabBar setUp];
        [pivotBar addSubview:tabBar];
    }
    [self hideAppBar:pivotBar contentView:contentView];
    if (pivotBar.subviews.lastObject != tabBar) [pivotBar bringSubviewToFront:tabBar];

    [tabBar updateItems:itemViews];
    CGRect target = [contentView convertRect:contentView.bounds toView:pivotBar];
    if (CGRectGetHeight(target) > kGlassHeight + 12) {
        // It also contains the space below the tabs
        CGRect tabs = CGRectNull;
        for (UYEItemView *itemView in itemViews) tabs = CGRectUnion(tabs, [itemView convertRect:itemView.bounds toView:pivotBar]);
        if (!CGRectIsEmpty(tabs)) target = tabs;
    }
    [tabBar alignWithRect:target];
}

+ (void)updateLaterInPivotBar:(UIView *)pivotBar {
    [pivotBar setNeedsLayout];
    __weak UIView *weakBar = pivotBar;
    for (NSNumber *delay in @[@1, @3, @8]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakBar setNeedsLayout];
        });
    }
}

+ (void)updateItemsInPivotBar:(UIView *)pivotBar {
    UYETabBar *tabBar = tabBarOf(pivotBar);
    if (tabBar.itemViews) [tabBar updateItems:tabBar.itemViews];
}

+ (void)removeBackgroundOfPivotBar:(UIView *)pivotBar {
    if (!pivotBar.layer.backgroundColor || !tabBarOf(pivotBar)) return;
    // Kept for the case that the app's bar is needed again
    objc_setAssociatedObject(pivotBar, kBackgroundKey, [UIColor colorWithCGColor:pivotBar.layer.backgroundColor], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // The themes replace clear and nil by their color as well, so only the layer is changed
    pivotBar.layer.backgroundColor = NULL;
}

+ (BOOL)pivotBar:(UIView *)pivotBar containsPoint:(CGPoint)point {
    UYETabBar *tabBar = tabBarOf(pivotBar);
    return tabBar && [tabBar pointInside:[tabBar convertPoint:point fromView:pivotBar] withEvent:nil];
}

+ (CGFloat)margin {
    return glassMargin;
}

#pragma mark - The app's own bar

+ (void)hideAppBar:(UIView *)pivotBar contentView:(UIView *)contentView {
    // The app's own ways to choose a tab
    NSHashTable<UIGestureRecognizer *> *recognizers = objc_getAssociatedObject(pivotBar, kRecognizersKey);
    if (!recognizers) {
        recognizers = [NSHashTable weakObjectsHashTable];
        objc_setAssociatedObject(pivotBar, kRecognizersKey, recognizers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIGestureRecognizer *recognizer in [pivotBar.gestureRecognizers ?: @[] arrayByAddingObjectsFromArray:contentView.gestureRecognizers ?: @[]]) {
        BOOL isOwn = [recognizer isKindOfClass:[UIPanGestureRecognizer class]] || [recognizer isKindOfClass:[UITapGestureRecognizer class]];
        if (!isOwn || !recognizer.enabled) continue;
        recognizer.enabled = NO;
        [recognizers addObject:recognizer];
    }

    NSHashTable<UIView *> *hiddenViews = objc_getAssociatedObject(pivotBar, kHiddenViewsKey);
    if (!hiddenViews) {
        hiddenViews = [NSHashTable weakObjectsHashTable];
        objc_setAssociatedObject(pivotBar, kHiddenViewsKey, hiddenViews, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [hiddenViews addObject:contentView];
    // Its material can also be beside the content
    for (UIView *subview in pivotBar.subviews) {
        NSString *name = NSStringFromClass([subview class]);
        BOOL isMaterial = [subview isKindOfClass:[UIVisualEffectView class]] || [name isEqualToString:@"YTFrostedGlassView"] || [name isEqualToString:@"YTGlassContainerView"];
        if (isMaterial) [hiddenViews addObject:subview];
    }
    for (UIView *view in hiddenViews) {
        if (view.alpha != 0) view.alpha = 0;
    }

    [self removeBackgroundOfPivotBar:pivotBar];
}

+ (void)showAppBar:(UIView *)pivotBar {
    UYETabBar *tabBar = tabBarOf(pivotBar);
    if (!tabBar) return;
    [tabBar removeFromSuperview];
    NSHashTable<UIView *> *hiddenViews = objc_getAssociatedObject(pivotBar, kHiddenViewsKey);
    for (UIView *view in hiddenViews) view.alpha = 1;
    NSHashTable<UIGestureRecognizer *> *recognizers = objc_getAssociatedObject(pivotBar, kRecognizersKey);
    for (UIGestureRecognizer *recognizer in recognizers) recognizer.enabled = YES;
    UIColor *color = objc_getAssociatedObject(pivotBar, kBackgroundKey);
    if (color) pivotBar.layer.backgroundColor = color.CGColor;
    objc_setAssociatedObject(pivotBar, kHiddenViewsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(pivotBar, kRecognizersKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(pivotBar, kBackgroundKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Setup

- (void)setUp {
    self.delegate = self;
    self.tintColor = UYETheme.textColor;
    [UYETheme applyToView:self];

    self.press = [[UYETabBarPress alloc] init];
    self.press.tabBar = self;
    UILongPressGestureRecognizer *recognizer = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(uye_didLongPress:)];
    recognizer.delegate = self.press;
    [self addGestureRecognizer:recognizer];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(uye_updateSoon) name:UYEOfflineModeDidChange object:nil];
    [center addObserver:self selector:@selector(uye_updateSoon) name:UYEThemeDidChange object:nil];
    [center addObserver:self selector:@selector(uye_updateSoon) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)uye_updateSoon {
    [self.pivotBar setNeedsLayout];
}

#pragma mark - Items

- (void)updateItems:(NSArray<UYEItemView *> *)itemViews {
    if (self.items.count != itemViews.count) {
        NSMutableArray<UITabBarItem *> *items = [NSMutableArray array];
        for (NSUInteger index = 0; index < itemViews.count; index++) [items addObject:[[UITabBarItem alloc] init]];
        [self setItems:items animated:NO];
    }
    self.itemViews = itemViews;

    UITabBarItem *selectedItem;
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (NSUInteger index = 0; index < itemViews.count; index++) {
        UYEItemView *itemView = itemViews[index];
        UITabBarItem *item = self.items[index];
        NSString *identifier = identifierOf(itemView);
        [identifiers addObject:identifier ?: @"?"];

        UIImage *icon = iconFor(imageOf(itemView, NO));
        if (!icon && [identifier isEqualToString:kAccountTab]) icon = [UIImage systemImageNamed:@"person.crop.circle"];

        // Without a title if the labels are turned off
        NSString *title = titleOf(itemView);
        NSString *label = [self labelOfItemView:itemView] ?: title;
        if (itemViews.count > kMaxTitles && icon) title = nil;
        if (title != item.title && ![title isEqualToString:item.title]) item.title = title;
        item.accessibilityLabel = label;

        UIImage *selectedIcon = iconFor(imageOf(itemView, YES)) ?: icon;
        if (icon != item.image && ![icon isEqual:item.image]) item.image = icon;
        if (selectedIcon != item.selectedImage && ![selectedIcon isEqual:item.selectedImage]) item.selectedImage = selectedIcon;

        BOOL isEnabled = ![self isDisabled:itemView];
        if (item.enabled != isEnabled) item.enabled = isEnabled;

        NSString *badge = badgeOf(itemView);
        if (badge != item.badgeValue && ![badge isEqualToString:item.badgeValue]) item.badgeValue = badge;

        if (isItemSelected(itemView)) selectedItem = item;
    }
    if (selectedItem && self.selectedItem != selectedItem) self.selectedItem = selectedItem;

    NSString *description = [identifiers componentsJoinedByString:@", "];
    if (![description isEqualToString:self.identifiers]) {
        self.identifiers = description;
        UYTDebugInfo(@"[UYETabBar] Tabs: %@", description);
    }
}

// While offline, but not if there is no other tab to go to
- (BOOL)isDisabled:(UYEItemView *)itemView {
    if (![UYEOfflineMode isTabDisabled:identifierOf(itemView)]) return NO;
    for (UYEItemView *other in self.itemViews) {
        if ([identifierOf(other) isEqualToString:kUYEDownloadsBrowseID]) return YES;
    }
    return NO;
}

- (NSString *)labelOfItemView:(UYEItemView *)itemView {
    id<UYEPivotItemRenderer> renderer = rendererOf(itemView);
    id<UYEPivotItemRenderer> data = [renderer respondsToSelector:@selector(accessibility)] ? [renderer accessibility] : nil;
    data = [data respondsToSelector:@selector(accessibilityData)] ? [data accessibilityData] : nil;
    NSString *label = [data respondsToSelector:@selector(label)] ? [data label] : nil;
    if (label.length > 0) return label;
    if (itemView.accessibilityLabel.length > 0) return itemView.accessibilityLabel;
    label = buttonOf(itemView).accessibilityLabel;
    return label.length > 0 ? label : nil;
}

- (void)tabBar:(UITabBar *)tabBar didSelectItem:(UITabBarItem *)item {
    NSUInteger index = [self.items indexOfObjectIdenticalTo:item];
    if (index < self.itemViews.count && !self.ignoresTaps) {
        UYEItemView *itemView = self.itemViews[index];
        if ([itemView respondsToSelector:@selector(doTap)]) {
            [itemView doTap];
        } else {
            [controlOf(itemView) sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    }

    // The app doesn't always open the tab. Creating a video never is one.
    BOOL isCreate = index < self.itemViews.count && [identifierOf(self.itemViews[index]) isEqualToString:@"FEuploads"];
    [self updateItemsAfter:isCreate || self.ignoresTaps ? 0.1 : 0.6];
}

- (void)updateItemsAfter:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf.itemViews) [weakSelf updateItems:weakSelf.itemViews];
    });
}

- (UYEItemView *)itemViewAtPoint:(CGPoint)point {
    UIView *glass = [self glassInView:self];
    if (!glass || self.itemViews.count == 0) return nil;
    CGRect frame = [glass convertRect:glass.bounds toView:self];
    if (!CGRectContainsPoint(frame, point)) return nil;
    NSInteger count = self.itemViews.count;
    NSInteger index = (NSInteger)((point.x - CGRectGetMinX(frame)) * count / CGRectGetWidth(frame));
    if (self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) index = count - 1 - index;
    return self.itemViews[MAX(0, MIN(index, count - 1))];
}

// Such as the one that switches the account
- (void)uye_didLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        UYEItemView *itemView = [self itemViewAtPoint:[recognizer locationInView:self]];
        if (!itemView) return;
        self.ignoresTaps = YES; // When the finger is lifted
        performLongPress(itemView, recognizer);
    } else if (recognizer.state != UIGestureRecognizerStateChanged) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            weakSelf.ignoresTaps = NO;
            if (weakSelf.itemViews) [weakSelf updateItems:weakSelf.itemViews];
        });
    }
}

#pragma mark - Position

- (UIView *)glassInView:(UIView *)view {
    UIView *glass;
    for (UIView *subview in view.subviews) {
        UIView *found = [NSStringFromClass([subview class]) containsString:@"Platter"] ? subview : [self glassInView:subview];
        BOOL isLarger = CGRectGetWidth(found.bounds) > CGRectGetWidth(glass.bounds);
        if (CGRectGetHeight(found.bounds) > 30 && (!glass || isLarger)) glass = found;
    }
    return glass;
}

// The pages beside it can be touched
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *glass = [self glassInView:self];
    if (!glass) return [super pointInside:point withEvent:event];
    return CGRectContainsPoint(CGRectInset([glass convertRect:glass.bounds toView:self], -4, -4), point);
}

// The themes color everything in the app's bar that looks like a material
- (void)removeThemeFromView:(UIView *)view {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:[UIVisualEffectView class]]) {
            UIView *contentView = ((UIVisualEffectView *)subview).contentView;
            if (contentView.backgroundColor) contentView.backgroundColor = nil;
        }
        [self removeThemeFromView:subview];
    }
}

// Its glass goes where the app expects its own one, as the pages and the player leave space for it
- (void)alignWithRect:(CGRect)target {
    UIView *pivotBar = self.pivotBar;
    if (!pivotBar.window || CGRectIsEmpty(target)) return;

    CGFloat width = CGRectGetWidth(pivotBar.window.bounds);
    CGRect frame = CGRectMake(CGRectGetMidX(target) - width / 2, CGRectGetMidY(target) - kGlassHeight / 2 + self.offset, width, kBarHeight);
    if (!CGRectEqualToRect(self.frame, frame)) self.frame = frame;
    [self layoutIfNeeded];
    if (APP_THEME_IDX != 0) [self removeThemeFromView:self];

    UIView *glass = [self glassInView:self];
    if (!glass) {
        [self searchGlassAgain];
        return;
    }
    self.searches = 0;
    // It is much narrower with few tabs or in landscape, and scaled while it is touched
    CGFloat margin = CGRectGetMinX([glass convertRect:glass.bounds toView:self]);
    if (CGAffineTransformIsIdentity(glass.transform) && margin >= 8 && margin <= 40) glassMargin = margin;

    CGFloat difference = CGRectGetMidY(target) - CGRectGetMidY([glass convertRect:glass.bounds toView:pivotBar]);
    if (fabs(difference) < 0.5 || fabs(self.offset + difference) > kGlassHeight) return;
    self.offset += difference;
    self.frame = CGRectOffset(self.frame, 0, difference);
}

// Without glass the bar has the old design, which doesn't fit above the app's
- (void)searchGlassAgain {
    self.searches++;
    if (self.searches > 4) {
        hasNoGlass = YES;
        logReason(@"the system's bar has no glass");
        [UYETabBar showAppBar:self.pivotBar];
        return;
    }
    __weak UIView *weakBar = self.pivotBar;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakBar setNeedsLayout];
    });
}

@end
