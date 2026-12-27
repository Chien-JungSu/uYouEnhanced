#import "uYouPlus.h"
#import "UYEConnectionNotice.h"
#import "UYEFeatures.h"
#import "UYEOfflineMode.h"
#import "UYTLog.h"
#import <YouTubeHeader/YTPivotBarItemView.h>

static const CGFloat kDisabledAlpha = 0.3;

#pragma mark - Network

%group gReachability
%hook YTReachabilityController
- (id)initWithReachability:(id)reachability {
    id controller = %orig;
    if (controller) [UYEOfflineMode addReachabilityController:controller];
    return controller;
}
%end
%end

%group gSessions
%hook NSURLSession
+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    NSURLSession *session = %orig;
    [UYEOfflineMode addSession:session];
    return session;
}

+ (NSURLSession *)sessionWithConfiguration:(NSURLSessionConfiguration *)configuration delegate:(id)delegate delegateQueue:(NSOperationQueue *)queue {
    NSURLSession *session = %orig;
    [UYEOfflineMode addSession:session];
    return session;
}
%end
%end

#pragma mark - Status

// The app's own bar at the bottom, UYEConnectionNotice says the same. The app moves everything up for it, so
// it never gets to know about it.
%group gNetworkStatus
%hook UYENetworkStatusDelegate
- (void)slimNetworkStatusController:(id)controller statusBarVisible:(BOOL)isVisible animated:(BOOL)isAnimated {
}
%end
%end

#pragma mark - Tabs

@interface YTPivotBarViewController : UIViewController
- (NSString *)selectedPivotIdentifier;
- (void)selectItemWithPivotIdentifier:(NSString *)pivotIdentifier;
@end

@interface YTPivotBarItemView (UYEOfflineMode)
- (void)doTap;
@end

static NSHashTable<YTPivotBarItemView *> *itemViews;
static NSHashTable<YTPivotBarItemView *> *disabledItemViews;
static __weak YTPivotBarViewController *pivotBarViewController;
static BOOL opensDownloads = YES; // Until the first tab was chosen after the launch

static NSString *identifierOfItemView(YTPivotBarItemView *itemView) {
    id renderer = [itemView respondsToSelector:@selector(renderer)] ? itemView.renderer : nil;
    NSString *identifier = [renderer respondsToSelector:@selector(pivotIdentifier)] ? [renderer pivotIdentifier] : nil;
    return [identifier isKindOfClass:[NSString class]] && identifier.length > 0 ? identifier : nil;
}

static YTPivotBarItemView *downloadsItemView(void) {
    for (YTPivotBarItemView *itemView in itemViews) {
        if ([identifierOfItemView(itemView) isEqualToString:kUYEDownloadsBrowseID]) return itemView;
    }
    return nil;
}

// If the downloads tab couldn't be added, the others stay as they are
static BOOL isDisabled(YTPivotBarItemView *itemView) {
    return [UYEOfflineMode isTabDisabled:identifierOfItemView(itemView)] && downloadsItemView();
}

static void updateItemViews(void) {
    for (YTPivotBarItemView *itemView in itemViews) {
        BOOL disabled = isDisabled(itemView);
        if (!disabled && ![disabledItemViews containsObject:itemView]) continue;
        itemView.alpha = disabled ? kDisabledAlpha : 1;
        itemView.userInteractionEnabled = !disabled; // For items without the methods below
        if (disabled) {
            [disabledItemViews addObject:itemView];
        } else {
            [disabledItemViews removeObject:itemView];
        }
    }
}

@implementation UYEOfflineMode (Downloads)

+ (BOOL)canOpenDownloads {
    if (!downloadsItemView().window) return NO;
    return [pivotBarViewController respondsToSelector:@selector(selectItemWithPivotIdentifier:)] || [%c(YTPivotBarItemView) instancesRespondToSelector:@selector(doTap)];
}

+ (void)openDownloads {
    if (!self.canOpenDownloads) return;
    YTPivotBarViewController *controller = pivotBarViewController;
    if ([controller respondsToSelector:@selector(selectedPivotIdentifier)] && [[controller selectedPivotIdentifier] isEqualToString:kUYEDownloadsBrowseID]) return;
    if ([controller respondsToSelector:@selector(selectItemWithPivotIdentifier:)]) {
        UYTDebugInfo(@"[UYEOfflineMode] Opening the downloads");
        [controller selectItemWithPivotIdentifier:kUYEDownloadsBrowseID];
    } else {
        UYTDebugInfo(@"[UYEOfflineMode] Opening the downloads like a tap");
        [downloadsItemView() doTap]; // Only once at launch, it ends opensDownloads
    }
}

@end

// The other tabs have nothing to show, so the app doesn't start with them
static void openDownloadsIfNeeded(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (opensDownloads && UYEOfflineMode.isOffline && UYEOfflineMode.isAvailable) [UYEOfflineMode openDownloads];
    });
}

%group gItemViews
%hook YTPivotBarItemView
- (void)setRenderer:(id)renderer {
    %orig;
    [itemViews addObject:self];
    updateItemViews(); // All of them, this can be the downloads tab
    if (opensDownloads) openDownloadsIfNeeded();
}
%end
%end

%group gTap
%hook YTPivotBarItemView
- (void)doTap {
    if (isDisabled(self)) return;
    opensDownloads = NO;
    %orig;
}
%end
%end

%group gLongPress
%hook YTPivotBarItemView
- (void)doLongPress {
    if (!isDisabled(self)) %orig;
}
%end
%end

%group gPivotBar
%hook YTPivotBarViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    pivotBarViewController = self;
    if (opensDownloads) openDownloadsIfNeeded();
}
%end
%end

%ctor {
    itemViews = [NSHashTable weakObjectsHashTable];
    disabledItemViews = [NSHashTable weakObjectsHashTable];

    %init(gSessions);
    Class reachabilityClass = %c(YTReachabilityController);
    BOOL hasReachability = [reachabilityClass instancesRespondToSelector:@selector(initWithReachability:)];
    if (hasReachability) %init(gReachability);

    Class statusClass = nil;
    for (NSString *name in @[@"YTAppViewControllerImpl", @"YTAppViewController", @"YTContentViewController", @"YTMainWindowViewController", @"YTWatchWhileViewController"]) {
        Class candidate = NSClassFromString(name);
        if (![candidate instancesRespondToSelector:@selector(slimNetworkStatusController:statusBarVisible:animated:)]) continue;
        statusClass = candidate;
        break;
    }
    if (statusClass) %init(gNetworkStatus, UYENetworkStatusDelegate = statusClass);

    Class itemClass = %c(YTPivotBarItemView);
    BOOL hasItems = [itemClass instancesRespondToSelector:@selector(setRenderer:)];
    BOOL hasTap = [itemClass instancesRespondToSelector:@selector(doTap)];
    if (hasItems) %init(gItemViews);
    if (hasTap) %init(gTap);
    if ([itemClass instancesRespondToSelector:@selector(doLongPress)]) %init(gLongPress);
    if (%c(YTPivotBarViewController)) %init(gPivotBar);
    UYTDebugInfo(@"[UYEOfflineMode] Hooks: reachability %d, status bar %@, tabs %d, tap %d, tab controller %d", hasReachability,
                 statusClass ? NSStringFromClass(statusClass) : @"not found", hasItems, hasTap, %c(YTPivotBarViewController) != nil);

    [UYEOfflineMode start];
    [UYEConnectionNotice start];

    [[NSNotificationCenter defaultCenter] addObserverForName:UYEOfflineModeDidChange object:nil queue:nil usingBlock:^(NSNotification *notification) {
        updateItemViews();
        openDownloadsIfNeeded();
    }];
    // Later the user stays on the page that is open, even if the connection is lost
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        opensDownloads = NO;
    });
}
