#import "uYouPlus.h"
#import "UYEDownloadsPage.h"
#import "UYEFeatures.h"
#import "UYEGlass.h"
#import "UYTLog.h"
#import <YouTubeHeader/YTIAccessibilityData.h>
#import <YouTubeHeader/YTIAccessibilitySupportedDatas.h>
#import <YouTubeHeader/YTPivotBarItemView.h>
#import <objc/message.h>

// The app only knows its own icons, so this type is private. 996, 998 and 999 are used by the other tabs.
static const int kIconType = 997;
static NSString *const kTabOrder = @"reorderedTabs"; // uYou's setting

@interface YTPivotBarView : UIView
@end

@interface YTFloatingPivotBarView : UIView
@end

@interface YTPivotBarItemView (UYEDownloadsTab)
- (void)doTap;
@end

@interface settingsReorderTable (UYEDownloadsTab)
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer;
- (NSMutableArray *)currentValues;
@end

// The class of the app's pages, which has a different name in some versions
@interface UYEDownloadsBrowsePage : UIViewController
@end

static __weak UYEDownloadsPage *currentPage;
static BOOL hasOpenedPage;

static id valueOf(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void setValueOf(id object, NSString *setter, id value) {
    SEL selector = NSSelectorFromString(setter);
    if (value && [object respondsToSelector:selector]) ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
}

#pragma mark - Item

// Of an item in the bar's renderer, with either style
static NSString *identifierOfItem(id item) {
    id renderer = valueOf(item, @"pivotBarItemRenderer") ?: valueOf(item, @"pivotBarIconOnlyItemRenderer");
    NSString *identifier = valueOf(renderer, @"pivotIdentifier");
    // GPB returns an empty message instead of nil for some fields
    if ([identifier isKindOfClass:[NSString class]] && identifier.length > 0) return identifier;
    identifier = valueOf(valueOf(item, @"pivotBarIconOnlyItemRenderer"), @"pivotIdentifier");
    return [identifier isKindOfClass:[NSString class]] ? identifier : @"";
}

static BOOL isDownloadsItem(id item) {
    return [identifierOfItem(item) isEqualToString:kUYEDownloadsBrowseID];
}

// The two bars and uYou's setting have different names for the same tab
static NSString *keyOfTab(NSString *identifier) {
    NSString *name = identifier.lowercaseString;
    NSDictionary<NSString *, NSString *> *keys = @{
        @"miro.uyou": @"uyou", @"notifications": @"notifications", @"feshorts": @"shorts", @"feuploads": @"create",
        @"feexplore": @"explore", @"fetrending": @"trending", @"fesubscriptions": @"subscriptions",
        @"feaccount": @"library", @"felibrary": @"library", @"fewhat_to_watch": @"home", @"fetopmost": @"home"
    };
    for (NSString *part in keys) {
        if ([name containsString:part]) return keys[part];
    }
    return name ?: @"";
}

// Where uYou's setting puts it, or at the end
static NSUInteger indexInItems(NSArray *items) {
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (id identifier in [[NSUserDefaults standardUserDefaults] arrayForKey:kTabOrder]) {
        if ([identifier isKindOfClass:[NSString class]]) [order addObject:keyOfTab(identifier)];
    }
    NSUInteger ownPlace = [order indexOfObject:keyOfTab(kUYEDownloadsBrowseID)];
    if (ownPlace == NSNotFound) return items.count;

    NSUInteger index = 0;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSUInteger place = [order indexOfObject:keyOfTab(identifierOfItem(items[i]))];
        if (place != NSNotFound && place < ownPlace) index = i + 1;
    }
    return index;
}

static BOOL usesIconOnlyItems(NSArray *items) {
    NSUInteger iconOnlyCount = 0;
    for (id item in items) {
        if ([valueOf(valueOf(item, @"pivotBarIconOnlyItemRenderer"), @"pivotIdentifier") length] > 0) iconOnlyCount++;
    }
    return iconOnlyCount * 2 > items.count;
}

static id makeItem(BOOL isIconOnly) {
    Class itemClass = isIconOnly ? %c(YTIPivotBarIconOnlyItemRenderer) : %c(YTIPivotBarItemRenderer);
    if (!itemClass || !%c(YTIPivotBarSupportedRenderers) || !%c(YTIIcon) || !%c(YTIBrowseEndpoint) || !%c(YTICommand)) return nil;

    YTIIcon *icon = [[%c(YTIIcon) alloc] init];
    ((void (*)(id, SEL, int))objc_msgSend)(icon, @selector(setIconType:), kIconType);
    YTIBrowseEndpoint *endpoint = [[%c(YTIBrowseEndpoint) alloc] init];
    endpoint.browseId = kUYEDownloadsBrowseID;
    YTICommand *command = [[%c(YTICommand) alloc] init];
    command.browseEndpoint = endpoint;

    NSString *title = LOC(@"UYE_PAGE_TAB_TITLE");
    id item = [[itemClass alloc] init];
    setValueOf(item, @"setPivotIdentifier:", kUYEDownloadsBrowseID);
    setValueOf(item, @"setTargetId:", @"pivot-uye-downloads");
    setValueOf(item, @"setIcon:", icon);
    setValueOf(item, @"setNavigationEndpoint:", command);
    if (!isIconOnly && [%c(YTIFormattedString) respondsToSelector:@selector(formattedStringWithString:)]) {
        setValueOf(item, @"setTitle:", [%c(YTIFormattedString) formattedStringWithString:title]);
    }
    if (%c(YTIAccessibilityData) && %c(YTIAccessibilitySupportedDatas)) {
        YTIAccessibilityData *data = [[%c(YTIAccessibilityData) alloc] init];
        setValueOf(data, @"setLabel:", title);
        YTIAccessibilitySupportedDatas *accessibility = [[%c(YTIAccessibilitySupportedDatas) alloc] init];
        setValueOf(accessibility, @"setAccessibilityData:", data);
        setValueOf(item, @"setAccessibility:", accessibility);
    }

    YTIPivotBarSupportedRenderers *renderers = [[%c(YTIPivotBarSupportedRenderers) alloc] init];
    setValueOf(renderers, isIconOnly ? @"setPivotBarIconOnlyItemRenderer:" : @"setPivotBarItemRenderer:", item);
    return isDownloadsItem(renderers) ? renderers : nil;
}

// The app can give the same renderer to a bar again, so there may be one already
static void updateTab(id renderer, BOOL isFloating) {
    @try {
        NSString *setter;
        NSArray *items;
        for (NSString *name in @[@"itemsArray", @"items", @"pivotBarItemsArray", @"pivotBarItems"]) {
            items = valueOf(renderer, name);
            if (![items isKindOfClass:[NSArray class]]) continue;
            setter = [NSString stringWithFormat:@"set%@%@:", [name substringToIndex:1].uppercaseString, [name substringFromIndex:1]];
            break;
        }
        if (!setter || items.count == 0) return;

        NSMutableArray *newItems = [items mutableCopy];
        id item;
        for (id candidate in items) {
            if (!isDownloadsItem(candidate)) continue;
            item = item ?: candidate;
            [newItems removeObjectIdenticalTo:candidate];
        }
        if (IS_ENABLED(kUYEDownloadsTab)) {
            if (!item) item = makeItem(isFloating && usesIconOnlyItems(items));
            if (item) [newItems insertObject:item atIndex:indexInItems(newItems)];
            if (!item) UYTDebugErr(@"[UYEDownloadsTab] The tab couldn't be made");
        }
        if ([newItems isEqualToArray:items]) return;

        if ([items isKindOfClass:[NSMutableArray class]]) {
            [(NSMutableArray *)items setArray:newItems];
        } else {
            setValueOf(renderer, setter, newItems);
        }
        UYTDebugInfo(@"[UYEDownloadsTab] %lu tabs, floating %d, icon only %d", (unsigned long)newItems.count, isFloating, usesIconOnlyItems(items));
    } @catch (NSException *exception) {
        UYTDebugErr(@"[UYEDownloadsTab] %@", exception.reason);
    }
}

%group LegacyBar
%hook YTPivotBarView
- (void)setRenderer:(id)renderer {
    updateTab(renderer, NO);
    %orig;
}
%end
%end

%group FloatingBar
%hook YTFloatingPivotBarView
- (void)setRenderer:(id)renderer {
    updateTab(renderer, YES);
    %orig;
}
%end
%end

@interface UYEDownloadsTab : NSObject
@end

@implementation UYEDownloadsTab
// Before all other hooks of these methods, which makes this the last one to change the items: the others sort
// them, and don't know this tab. The setting is only read later, its default isn't registered yet.
+ (void)load {
    if ([%c(YTPivotBarView) instancesRespondToSelector:@selector(setRenderer:)]) %init(LegacyBar);
    if ([%c(YTFloatingPivotBarView) instancesRespondToSelector:@selector(setRenderer:)]) %init(FloatingBar);
}
@end

#pragma mark - Icon

static UIImage *tabIcon(UIColor *color, BOOL isSelected) {
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightRegular];
    UIImage *symbol = [UIImage systemImageNamed:isSelected ? @"arrow.down.circle.fill" : @"arrow.down.circle" withConfiguration:configuration];
    symbol = [symbol imageWithTintColor:color ?: [UIColor blackColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
    CGSize size = CGSizeMake(24, 24);
    UIImage *icon = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [symbol drawAtPoint:CGPointMake((size.width - symbol.size.width) / 2, (size.height - symbol.size.height) / 2)];
    }];
    return [icon imageWithRenderingMode:color ? UIImageRenderingModeAlwaysOriginal : UIImageRenderingModeAlwaysTemplate];
}

%group Icon
%hook YTAppPivotBarItemStyle
- (UIImage *)pivotBarItemIconImageWithIconType:(int)type color:(UIColor *)color useNewIcons:(BOOL)isNew selected:(BOOL)isSelected {
    return type == kIconType ? tabIcon(color, isSelected) : %orig;
}
%end
%end

%group IconWithoutState
%hook YTAppPivotBarItemStyle
- (UIImage *)pivotBarItemIconImageWithIconType:(int)type color:(UIColor *)color {
    return type == kIconType ? tabIcon(color, NO) : %orig;
}
%end
%end

#pragma mark - Page

static BOOL leadsToDownloads(id value) {
    if ([value isKindOfClass:[NSString class]]) return [value isEqualToString:kUYEDownloadsBrowseID];
    if ([value isKindOfClass:%c(YTICommand)]) value = valueOf(value, @"browseEndpoint");
    if (![value isKindOfClass:%c(YTIBrowseEndpoint)]) return NO;
    NSString *browseID = valueOf(value, @"browseId");
    return [browseID isKindOfClass:[NSString class]] && [browseID isEqualToString:kUYEDownloadsBrowseID];
}

// The names of what it was opened with changed over the versions
static BOOL isDownloadsController(UIViewController *controller) {
    for (NSString *name in @[@"browseID", @"browseId", @"navEndpoint", @"navigationEndpoint"]) {
        if (leadsToDownloads(valueOf(controller, name))) return YES;
    }
    for (Class class = [controller class]; class && class != [UIViewController class]; class = class_getSuperclass(class)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(class, &count);
        BOOL isFound = NO;
        for (unsigned int i = 0; i < count && !isFound; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || (strcmp(type, "@\"YTICommand\"") && strcmp(type, "@\"YTIBrowseEndpoint\"") && strcmp(type, "@\"NSString\""))) continue;
            isFound = leadsToDownloads(object_getIvar(controller, ivars[i]));
        }
        free(ivars);
        if (isFound) return YES;
    }
    return NO;
}

static UYEDownloadsPage *pageIn(UIViewController *controller) {
    for (UIViewController *child in controller.childViewControllers) {
        if ([child isKindOfClass:[UYEDownloadsPage class]]) return (UYEDownloadsPage *)child;
    }
    return nil;
}

// The app doesn't know this page, tries to load it and shows an error, all behind this
static void coverWithPage(UIViewController *controller) {
    UYEDownloadsPage *page = pageIn(controller);
    if (!page) {
        if (!isDownloadsController(controller)) return;
        page = [[UYEDownloadsPage alloc] init];
        [controller addChildViewController:page];
        page.view.frame = controller.view.bounds;
        page.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        page.view.accessibilityViewIsModal = YES;
        [controller.view addSubview:page.view];
        [page didMoveToParentViewController:controller];
        currentPage = page;
        hasOpenedPage = YES;
        UYTDebugInfo(@"[UYEDownloadsTab] Opened in %@", [controller class]);
    }
    if (!CGRectEqualToRect(page.view.frame, controller.view.bounds)) page.view.frame = controller.view.bounds;
    if (controller.view.subviews.lastObject != page.view) [controller.view bringSubviewToFront:page.view];
}

%group Page
%hook UYEDownloadsBrowsePage
- (void)viewDidLoad {
    %orig;
    coverWithPage(self);
}

- (void)viewWillAppear:(BOOL)animated {
    coverWithPage(self); // It may only know now what it shows
    %orig;
}

- (void)viewDidLayoutSubviews {
    %orig;
    if (pageIn(self)) coverWithPage(self);
}
%end
%end

// The app calls one of these when the tab that is already open is tapped, but only knows its own pages
%group ScrollToTop
%hook UYEDownloadsBrowsePage
- (void)scrollToTop {
    UYEDownloadsPage *page = pageIn(self);
    page ? [page scrollToTop] : %orig;
}
%end
%end

%group ScrollToTopAndRefresh
%hook UYEDownloadsBrowsePage
- (void)scrollToTopAndPullToRefresh {
    UYEDownloadsPage *page = pageIn(self);
    page ? [page scrollToTop] : %orig;
}
%end
%end

#pragma mark - Tap

@interface UYEDownloadsNavigation : UINavigationController
@end

@implementation UYEDownloadsNavigation
- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

// If this version of the app opens tabs in another way, the page can still be used
static void presentPageIfNeeded(UIWindow *window) {
    UIViewController *top = window.rootViewController;
    if (hasOpenedPage || !top) return;
    while (top.presentedViewController) top = top.presentedViewController;
    if (top.isBeingDismissed || [top isKindOfClass:[UYEDownloadsNavigation class]]) return;
    UYTDebugErr(@"[UYEDownloadsTab] The tab didn't open the page, showing it on %@", [top class]);

    UYEDownloadsPage *page = [[UYEDownloadsPage alloc] init];
    UYEDownloadsNavigation *navigation = [[UYEDownloadsNavigation alloc] initWithRootViewController:page];
    page.title = LOC(@"UYE_PAGE_TAB_TITLE");
    page.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:navigation action:@selector(close)];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [UYETheme applyToController:navigation];
    [top presentViewController:navigation animated:YES completion:nil];
}

%group Tap
%hook YTPivotBarItemView
- (void)doTap {
    id renderer = [self respondsToSelector:@selector(renderer)] ? self.renderer : nil;
    if (![valueOf(renderer, @"pivotIdentifier") isEqual:kUYEDownloadsBrowseID]) {
        %orig;
        return;
    }
    BOOL wasVisible = currentPage.viewIfLoaded.window != nil;
    %orig;
    if (wasVisible) {
        [currentPage scrollToTop];
        return;
    }
    __weak UIWindow *window = self.window;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * 3 / 2), dispatch_get_main_queue(), ^{
        presentPageIfNeeded(window);
    });
}
%end
%end

#pragma mark - uYou's setting

// Lets the user move the tab. The table can't show an identifier that was saved but isn't in the defaults.
%group Order
%hook settingsReorderTable
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer {
    BOOL isKnown = ![key isEqual:kTabOrder] || ![items isKindOfClass:[NSArray class]] || ![defaults isKindOfClass:[NSArray class]] || [defaults containsObject:kUYEDownloadsBrowseID];
    BOOL isSaved = [[[NSUserDefaults standardUserDefaults] arrayForKey:kTabOrder] containsObject:kUYEDownloadsBrowseID];
    if (isKnown || (!isSaved && !IS_ENABLED(kUYEDownloadsTab))) return %orig;
    NSArray *newItems = [items arrayByAddingObject:LOC(@"UYE_PAGE_TAB_TITLE")];
    NSArray *newDefaults = [defaults arrayByAddingObject:kUYEDownloadsBrowseID];
    settingsReorderTable *table = %orig(title, newItems, newDefaults, key, header, footer);
    if ([table respondsToSelector:@selector(currentValues)]) {
        NSMutableArray *values = [table currentValues]; // Was saved before there was this tab
        if ([values isKindOfClass:[NSMutableArray class]] && ![values containsObject:kUYEDownloadsBrowseID]) [values addObject:kUYEDownloadsBrowseID];
    }
    return table;
}
%end
%end

%ctor {
    Class orderClass = %c(settingsReorderTable);
    if ([orderClass instancesRespondToSelector:@selector(initWithTitle:items:defaultValues:key:header:footer:)]) %init(Order);
    if (!IS_ENABLED(kUYEDownloadsTab)) return;

    Class styleClass = %c(YTAppPivotBarItemStyle);
    BOOL hasIcon = [styleClass instancesRespondToSelector:@selector(pivotBarItemIconImageWithIconType:color:useNewIcons:selected:)];
    if (hasIcon) %init(Icon);
    if ([styleClass instancesRespondToSelector:@selector(pivotBarItemIconImageWithIconType:color:)]) %init(IconWithoutState);

    Class pageClass = NSClassFromString(@"YTBrowseViewControllerImpl") ?: NSClassFromString(@"YTBrowseViewController");
    if (![pageClass isSubclassOfClass:[UIViewController class]]) pageClass = Nil;
    if (pageClass) %init(Page, UYEDownloadsBrowsePage = pageClass);
    if ([pageClass instancesRespondToSelector:@selector(scrollToTop)]) %init(ScrollToTop, UYEDownloadsBrowsePage = pageClass);
    if ([pageClass instancesRespondToSelector:@selector(scrollToTopAndPullToRefresh)]) %init(ScrollToTopAndRefresh, UYEDownloadsBrowsePage = pageClass);
    BOOL hasTap = [%c(YTPivotBarItemView) instancesRespondToSelector:@selector(doTap)];
    if (hasTap) %init(Tap);
    UYTDebugInfo(@"[UYEDownloadsTab] Hooks: icon %d, page %d, tap %d", hasIcon, pageClass != nil, hasTap);
}
