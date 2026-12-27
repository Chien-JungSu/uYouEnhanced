#import "uYouPlus.h"
#import "UYEAutoDownloader.h"
#import "UYEFeatures.h"
#import "UYEGlass.h"
#import "UYEOfflinePlayer.h"
#import "UYTLog.h"
#import <objc/message.h>
#import <objc/runtime.h>

static const NSUInteger kMaxPlaylists = 100; // Each card of a playlist in a feed also counts
static const NSTimeInterval kReadInterval = 0.6;
static const NSUInteger kMaxIdleSteps = 10; // The app needs some time to load the next part
static const NSUInteger kMaxSteps = 1500;
static const CGFloat kButtonSize = 40;

#pragma mark - Videos of the open playlist

static BOOL isIDCharacter(uint8_t character) {
    return (character >= '0' && character <= '9') || (character >= 'A' && character <= 'Z') || (character >= 'a' && character <= 'z')
        || character == '-' || character == '_';
}

static NSString *IDAt(const uint8_t *bytes, NSUInteger length) {
    for (NSUInteger i = 0; i < length; i++) {
        if (!isIDCharacter(bytes[i])) return nil;
    }
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSASCIIStringEncoding];
}

// Every video in a playlist opens with a command that has the IDs of both (fields 1 and 2) and its index
// (field 3). They are found wherever they are in the message, so it doesn't matter how the page is built.
static void findVideos(NSData *data, void (^handler)(NSString *videoID, NSString *playlistID, BOOL isFirst)) {
    const uint8_t *bytes = data.bytes;
    const uint8_t *end = bytes + data.length;
    const uint8_t videoTag[] = {0x0a, 11};
    const uint8_t *position = bytes;
    while (position && end - position > 15 && (position = memmem(position, end - position, videoTag, sizeof(videoTag)))) {
        const uint8_t *video = position + 2;
        const uint8_t *playlist = video + 13;
        position++;
        if (end - playlist < 2 || video[11] != 0x12) continue;
        NSUInteger length = video[12];
        if (length < 2 || length > 64 || (NSUInteger)(end - playlist) < length) continue;
        NSString *videoID = IDAt(video, 11);
        NSString *playlistID = videoID ? IDAt(playlist, length) : nil;
        if (!playlistID) continue;
        const uint8_t *index = playlist + length;
        handler(videoID, playlistID, end - index >= 2 && index[0] == 0x18 && index[1] == 0);
    }
}

static NSMutableDictionary<NSString *, NSMutableOrderedSet<NSString *> *> *videosOfPlaylists;
static NSMutableOrderedSet<NSString *> *recentPlaylists; // The oldest first
static __weak UIViewController *openPage;
static NSString *openPlaylistID;

static UIScrollView *listIn(UIView *view, CGFloat minimumWidth) {
    UIScrollView *best = [view isKindOfClass:[UIScrollView class]] && CGRectGetWidth(view.bounds) >= minimumWidth ? (UIScrollView *)view : nil;
    for (UIView *subview in view.subviews) {
        UIScrollView *list = listIn(subview, minimumWidth);
        if (list && (!best || list.contentSize.height > best.contentSize.height)) best = list;
    }
    return best;
}

@implementation UYEOpenPlaylist

+ (void)initialize {
    if (self != [UYEOpenPlaylist class]) return;
    videosOfPlaylists = [NSMutableDictionary dictionary];
    recentPlaylists = [NSMutableOrderedSet orderedSet];
}

+ (void)addPage:(NSData *)data {
    [self addData:data isResponse:YES];
}

+ (void)addData:(NSData *)data isResponse:(BOOL)isResponse {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("uye.playlists", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    data = [data copy];
    dispatch_async(queue, ^{
        NSMutableDictionary<NSString *, NSMutableOrderedSet<NSString *> *> *videos = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *started = [NSMutableSet set];
        findVideos(data, ^(NSString *videoID, NSString *playlistID, BOOL isFirst) {
            if (!videos[playlistID]) videos[playlistID] = [NSMutableOrderedSet orderedSet];
            [videos[playlistID] addObject:videoID];
            if (isFirst) [started addObject:playlistID];
        });
        if (videos.count == 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [videos enumerateKeysAndObjectsUsingBlock:^(NSString *playlistID, NSMutableOrderedSet<NSString *> *videoIDs, BOOL *stop) {
                // The page was loaded again, so what isn't in it anymore was removed. A feed only has the first video.
                BOOL isReload = isResponse && videoIDs.count > 1 && [started containsObject:playlistID];
                [self addVideoIDs:videoIDs toPlaylist:playlistID isReload:isReload];
            }];
        });
    });
}

+ (void)addVideoIDs:(NSMutableOrderedSet<NSString *> *)videoIDs toPlaylist:(NSString *)playlistID isReload:(BOOL)isReload {
    NSMutableOrderedSet<NSString *> *known = videosOfPlaylists[playlistID];
    if (!known || isReload) {
        videosOfPlaylists[playlistID] = videoIDs;
    } else {
        [known unionOrderedSet:videoIDs];
    }
    [recentPlaylists removeObject:playlistID];
    [recentPlaylists addObject:playlistID];
    while (recentPlaylists.count > kMaxPlaylists) {
        NSString *oldest = recentPlaylists.firstObject;
        [recentPlaylists removeObjectAtIndex:0];
        if ([oldest isEqualToString:openPlaylistID]) {
            [recentPlaylists addObject:oldest];
        } else {
            [videosOfPlaylists removeObjectForKey:oldest];
        }
    }
}

+ (void)setPage:(UIViewController *)page ofPlaylist:(NSString *)playlistID {
    if (!page && ![playlistID isEqualToString:openPlaylistID]) return;
    openPage = page;
    openPlaylistID = page ? [playlistID copy] : nil;
}

+ (UIViewController *)pageOfPlaylist:(NSString *)playlistID {
    UIViewController *page = openPage;
    return [playlistID isEqualToString:openPlaylistID] && page.viewIfLoaded.window ? page : nil;
}

// What the lists of the page show, in case the responses can't be read
+ (void)addListsOfPage:(UIViewController *)page {
    if (class_getInstanceVariable([page class], "_sectionRenderers")) {
        @try {
            NSArray *renderers = [page valueForKey:@"_sectionRenderers"];
            for (id renderer in [renderers isKindOfClass:[NSArray class]] ? renderers : @[]) {
                NSData *data = [renderer respondsToSelector:@selector(data)] ? [renderer data] : nil;
                if ([data isKindOfClass:[NSData class]]) [self addData:data isResponse:NO];
            }
        } @catch (NSException *exception) {
            UYTDebugWarn(@"[UYEPlaylist] Can't read a list: %@", exception.reason);
        }
    }
    for (UIViewController *child in page.childViewControllers) [self addListsOfPage:child];
}

+ (void)readPlaylist:(NSString *)playlistID progress:(BOOL (^)(NSUInteger))progress completion:(void (^)(NSArray<NSString *> *))completion {
    __weak UIViewController *page = [self pageOfPlaylist:playlistID];
    UIView *view = page.viewIfLoaded;
    __weak UIScrollView *list = view ? listIn(view, CGRectGetWidth(view.bounds) / 2) : nil;
    CGPoint oldOffset = list.contentOffset;
    __block NSUInteger lastCount = 0, idleSteps = 0, steps = 0;

    [NSTimer scheduledTimerWithTimeInterval:kReadInterval repeats:YES block:^(NSTimer *timer) {
        NSArray<NSString *> *videoIDs = videosOfPlaylists[playlistID].array ?: @[];
        BOOL isCancelled = !progress(videoIDs.count);
        idleSteps = videoIDs.count > lastCount ? 0 : idleSteps + 1;
        lastCount = videoIDs.count;
        steps++;

        BOOL isOpen = [self pageOfPlaylist:playlistID] == page && page;
        if (isCancelled || !isOpen || idleSteps >= kMaxIdleSteps || steps >= kMaxSteps) {
            [timer invalidate];
            if (isOpen) [list setContentOffset:oldOffset animated:NO];
            if (!isCancelled) completion([videoIDs copy]);
            return;
        }
        if (idleSteps == kMaxIdleSteps - 4) [self addListsOfPage:page];

        UIEdgeInsets insets = list.adjustedContentInset;
        CGFloat top = -insets.top;
        CGFloat bottom = MAX(top, list.contentSize.height + insets.bottom - CGRectGetHeight(list.bounds));
        // The app only reacts if it moves
        [list setContentOffset:CGPointMake(oldOffset.x, MAX(top, bottom - 60)) animated:NO];
        [list setContentOffset:CGPointMake(oldOffset.x, bottom) animated:NO];
    }];
}

@end

%group gResponses
%hook YTIBrowseResponse
- (id)initWithData:(NSData *)data extensionRegistry:(id)registry error:(NSError **)error {
    if (data.length > 0 && IS_ENABLED(kUYEPlaylistButton)) [UYEOpenPlaylist addPage:data];
    return %orig;
}
%end
%end

#pragma mark - Page

static NSString *playlistIDFromBrowseID(id browseID) {
    if (![browseID isKindOfClass:[NSString class]] || ![browseID hasPrefix:@"VL"] || [browseID length] < 4) return nil;
    return [browseID substringFromIndex:2];
}

static id valueOf(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

// Of a browse ID, or a command that opens one
static NSString *playlistIDFromObject(id object) {
    id endpoint = valueOf(object, @selector(browseEndpoint)) ?: object;
    return playlistIDFromBrowseID(object) ?: playlistIDFromBrowseID(valueOf(endpoint, @selector(browseId))) ?: playlistIDFromBrowseID(valueOf(endpoint, @selector(browseID)));
}

// nil for other pages
static NSString *playlistIDOfPage(UIViewController *page) {
    for (NSString *name in @[@"navEndpoint", @"navigationEndpoint", @"browseId", @"browseID"]) {
        NSString *playlistID = playlistIDFromObject(valueOf(page, NSSelectorFromString(name)));
        if (playlistID) return playlistID;
    }
    for (Class class = object_getClass(page); class && class != [UIViewController class]; class = class_getSuperclass(class)) {
        NSString *playlistID;
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(class, &count);
        for (unsigned int i = 0; i < count && !playlistID; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            const char *name = ivar_getName(ivars[i]);
            // Only what can be one, others may not be safe to read
            BOOL isCommand = type && (strcmp(type, "@\"YTICommand\"") == 0 || strcmp(type, "@\"YTIBrowseEndpoint\"") == 0 || strcmp(type, "@\"YTBrowseRequest\"") == 0);
            BOOL isBrowseID = type && name && strcmp(type, "@\"NSString\"") == 0 && strcasestr(name, "browse");
            if (isCommand || isBrowseID) playlistID = playlistIDFromObject(object_getIvar(page, ivars[i]));
        }
        free(ivars);
        if (playlistID) return playlistID;
    }
    return nil;
}

#pragma mark - Button

static char kButtonKey; // Of the page
static char kNeighborKey; // Of the app's buttons
static Class navigationButtonsClass;

static UIView *navigationButtonsIn(UIView *view, NSUInteger depth) {
    if (view.hidden || view.alpha < 0.01) return nil;
    if ([view isKindOfClass:navigationButtonsClass]) return view;
    if (depth == 0) return nil;
    for (UIView *subview in view.subviews.reverseObjectEnumerator) {
        UIView *buttons = navigationButtonsIn(subview, depth - 1);
        if (buttons) return buttons;
    }
    return nil;
}

// The ones in the header of this page
static UIView *navigationButtonsOfPage(UIViewController *page) {
    if (!navigationButtonsClass) return nil;
    for (UIView *view = page.view; view && ![view isKindOfClass:[UIWindow class]]; view = view.superview) {
        UIView *buttons = navigationButtonsIn(view, 6);
        if (buttons) return buttons.superview ? buttons : nil;
    }
    return nil;
}

// To the left of the app's buttons. NO if there is no space.
static BOOL placeBeside(UIButton *button, UIView *neighbor) {
    UIView *container = neighbor.superview;
    CGRect visible = CGRectNull;
    for (UIView *view in neighbor.subviews) {
        if (view.hidden || view.alpha < 0.01 || CGRectGetWidth(view.bounds) < 8) continue;
        visible = CGRectUnion(visible, [neighbor convertRect:view.frame toView:container]);
    }
    if (CGRectIsNull(visible)) {
        visible = neighbor.frame;
        visible.origin.x = CGRectGetMaxX(visible);
        visible.size.width = 0;
    }
    CGRect frame = CGRectMake(CGRectGetMinX(visible) - kButtonSize - 4, CGRectGetMidY(visible) - kButtonSize / 2, kButtonSize, kButtonSize);
    if (CGRectGetMinX(frame) < CGRectGetWidth(container.bounds) / 3 || !CGRectContainsRect(CGRectInset(container.bounds, 0, -8), frame)) return NO;
    if (!CGRectEqualToRect(button.frame, frame)) button.frame = frame;
    return YES;
}

static void removeButton(UIViewController *page) {
    UIButton *button = objc_getAssociatedObject(page, &kButtonKey);
    [button removeFromSuperview];
    objc_setAssociatedObject(page, &kButtonKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static UIButton *makeButton(UIViewController *page, NSString *playlistID) {
    UIButton *button;
    if (UYEGlass.isEnabled) {
        button = [UYEGlass buttonWithTitle:nil icon:@"arrow.down.to.line" size:16 isProminent:NO];
    } else {
        button = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
        [button setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:configuration] forState:UIControlStateNormal];
        button.tintColor = UYETheme.textColor;
        [UYETheme applyToView:button];
    }
    button.accessibilityLabel = LOC(@"UYE_DOWNLOAD_PLAYLIST");
    __weak UIViewController *weakPage = page;
    [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
        if (weakPage) [[UYEPlaylistDownloader sharedInstance] startWithPlaylist:playlistID fromController:weakPage];
    }] forControlEvents:UIControlEventTouchUpInside];
    return button;
}

// The last try puts it onto the page itself, if the app's header has no place for it
static void showButton(UIViewController *page, NSString *playlistID, BOOL isLastTry) {
    if (!page.viewIfLoaded.window || [UYEOpenPlaylist pageOfPlaylist:playlistID] != page) return;
    UIButton *button = objc_getAssociatedObject(page, &kButtonKey);
    if (button.superview) return;
    if (!button) {
        button = makeButton(page, playlistID);
        objc_setAssociatedObject(page, &kButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UIView *neighbor = navigationButtonsOfPage(page);
    if (neighbor && placeBeside(button, neighbor)) {
        button.translatesAutoresizingMaskIntoConstraints = YES;
        [neighbor.superview addSubview:button];
        // It moves with them, see below
        objc_setAssociatedObject(neighbor, &kNeighborKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UYTDebugInfo(@"[UYEPlaylist] Page of a playlist, the button is in its header");
        return;
    }
    if (!isLastTry) return;

    UYTDebugInfo(@"[UYEPlaylist] Page of a playlist, the button is on it because the header is %@", neighbor ? @"too small" : @"not found");
    if (!UYEGlass.isEnabled) {
        button.backgroundColor = UYETheme.raisedColor;
        button.layer.cornerRadius = 26;
    }
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [page.view addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintEqualToConstant:52],
        [button.heightAnchor constraintEqualToConstant:52],
        [button.trailingAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        // Above the tabs and the small player
        [button.bottomAnchor constraintEqualToAnchor:page.view.safeAreaLayoutGuide.bottomAnchor constant:-130 - UYEOfflineBar.visibleHeight]
    ]];
}

%group gPage
%hook UYEBrowsePage
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!IS_ENABLED(kUYEPlaylistButton)) return;
    UIViewController *page = (UIViewController *)self;
    NSString *playlistID = playlistIDOfPage(page);
    if (!playlistID) return;

    [UYEOpenPlaylist setPage:page ofPlaylist:playlistID];
    showButton(page, playlistID, NO);
    // The header may not be ready yet
    __weak UIViewController *weakPage = page;
    for (NSNumber *delay in @[@0.6, @2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakPage) showButton(weakPage, playlistID, delay.doubleValue > 1);
        });
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    UIViewController *page = (UIViewController *)self;
    NSString *playlistID = playlistIDOfPage(page);
    if (playlistID && [UYEOpenPlaylist pageOfPlaylist:playlistID] == page) [UYEOpenPlaylist setPage:nil ofPlaylist:playlistID];
    removeButton(page);
}
%end
%end

%group gNavigationButtons
%hook YTRightNavigationButtons
- (void)layoutSubviews {
    %orig;
    UIButton *button = objc_getAssociatedObject(self, &kNeighborKey);
    if (!button) return;
    if (button.superview && button.superview == ((UIView *)self).superview) {
        placeBeside(button, (UIView *)self);
    } else {
        objc_setAssociatedObject(self, &kNeighborKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}
%end
%end

%ctor {
    Class pageClass = NSClassFromString(@"YTBrowseViewControllerImpl") ?: NSClassFromString(@"YTBrowseViewController");
    navigationButtonsClass = NSClassFromString(@"YTRightNavigationButtons");
    Class responseClass = NSClassFromString(@"YTIBrowseResponse");
    BOOL hasResponses = [responseClass instancesRespondToSelector:@selector(initWithData:extensionRegistry:error:)];
    if ([pageClass isSubclassOfClass:[UIViewController class]]) %init(gPage, UYEBrowsePage = pageClass);
    if (navigationButtonsClass) %init(gNavigationButtons);
    if (hasResponses) %init(gResponses);
    UYTDebugInfo(@"[UYEPlaylist] Hooks: page %@, header buttons %d, responses %d", pageClass ? NSStringFromClass(pageClass) : @"not found",
                 navigationButtonsClass != nil, hasResponses);
}
