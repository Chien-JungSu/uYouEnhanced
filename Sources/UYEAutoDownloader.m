#import "UYEAutoDownloader.h"
#import "uYouPlus.h"
#import "UYEDownloadCell.h"
#import "UYEDownloadManager.h"
#import "UYEFeatures.h"
#import "UYEOfflineMode.h"
#import "UYTLog.h"
#import <YouTubeHeader/YTPlayerViewController.h>
#import <objc/message.h>

static const NSTimeInterval kRequiredTime = 30; // Or half of a shorter video
static const NSTimeInterval kUpdateInterval = 1;
static const NSTimeInterval kMaxGap = 3; // It was paused if there was no update for longer

// The app's classes change, so nothing is sent that they don't have
static id objectOf(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static BOOL flagOf(id object, SEL selector) {
    return [object respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static CGFloat timeOf(id object, SEL selector) {
    CGFloat time = [object respondsToSelector:selector] ? ((CGFloat (*)(id, SEL))objc_msgSend)(object, selector) : 0;
    return isfinite(time) ? time : 0;
}

static NSString *stringOf(id object, SEL selector) {
    id string = objectOf(object, selector);
    return [string isKindOfClass:[NSString class]] && [string length] > 0 ? string : nil;
}

// Not the previews in the feeds, and not Shorts. They have other controls.
static BOOL isMainPlayer(UIViewController *player) {
    if (flagOf(player, @selector(isInlinePlaybackActive))) return NO;
    id overlayView = objectOf(objectOf(player, @selector(playerView)), @selector(overlayView));
    if ([overlayView isKindOfClass:NSClassFromString(@"YTMainAppVideoPlayerOverlayView")]) return YES;
    return [objectOf(player, @selector(activeVideoPlayerOverlay)) isKindOfClass:NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController")];
}

static BOOL isInShorts(UIViewController *player) {
    for (UIViewController *parent = player.parentViewController; parent; parent = parent.parentViewController) {
        NSString *name = NSStringFromClass([parent class]);
        if ([name containsString:@"Reel"] || [name containsString:@"Shorts"]) return YES;
    }
    return NO;
}

// The title and so on, nil if the app doesn't have them where they are expected
static id detailsOf(UIViewController *player, NSString *videoID) {
    id data = objectOf(objectOf(objectOf(player, @selector(activeVideo)), @selector(singleVideo)), @selector(playbackData));
    id details = objectOf(objectOf(objectOf(data, @selector(playerResponse)), @selector(playerData)), @selector(videoDetails));
    return [stringOf(details, @selector(videoId)) isEqualToString:videoID] ? details : nil;
}

@interface UYEAutoDownloader ()
@property (nonatomic, copy) NSString *videoID; // The one that is watched
@property (nonatomic) NSTimeInterval watchedTime;
@property (nonatomic) NSTimeInterval lastUpdate;
@property (nonatomic) CGFloat lastPosition;
// Everything that was watched long enough, or was saved or in the list of downloads since the app was started.
// What the user deletes or cancels isn't downloaded again.
@property (nonatomic, strong) NSMutableSet<NSString *> *knownIDs;
@property (nonatomic) BOOL willUpdateKnownIDs;
@end

@implementation UYEAutoDownloader

+ (id)detailsOfVideoID:(NSString *)videoID inPlayer:(UIViewController *)player {
    return detailsOf(player, videoID);
}

+ (instancetype)sharedInstance {
    static UYEAutoDownloader *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _knownIDs = [NSMutableSet set];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(listDidChange:) name:UYEOfflineLibraryDidChange object:nil];
    [center addObserver:self selector:@selector(listDidChange:) name:UYEDownloadsDidChange object:nil];
    [center addObserver:self selector:@selector(downloadDidEnd:) name:UYEDownloadDidEnd object:nil];
    [self updateKnownIDs];
    return self;
}

- (void)listDidChange:(NSNotification *)notification {
    if (notification.object || self.willUpdateKnownIDs || !IS_ENABLED(kUYEAutoDownload)) return;
    self.willUpdateKnownIDs = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.willUpdateKnownIDs = NO;
        [self updateKnownIDs];
    });
}

- (void)updateKnownIDs {
    if (!IS_ENABLED(kUYEAutoDownload)) return;
    for (UYEOfflineItem *item in [UYEOfflineLibrary itemsInFolder:nil]) {
        if (item.metadata.videoID) [self.knownIDs addObject:item.metadata.videoID];
    }
    for (UYEDownload *download in [UYEDownloadManager sharedManager].downloads) [self.knownIDs addObject:download.request.videoID];
}

- (void)settingsDidChange {
    if (IS_ENABLED(kUYEAutoDownload)) {
        [self updateKnownIDs];
        return;
    }
    self.videoID = nil;
    NSMutableArray<UYEDownload *> *waiting = [NSMutableArray array];
    for (UYEDownload *download in [UYEDownloadManager sharedManager].downloads) {
        BOOL isWaiting = download.state == UYEDownloadStateQueued || download.state == UYEDownloadStateWaitingForNetwork;
        if (isWaiting && download.request.source == UYEDownloadSourceAuto) [waiting addObject:download];
    }
    if (waiting.count > 0) [[UYEDownloadManager sharedManager] cancelDownloads:waiting];
}

#pragma mark - Watching

- (void)playerDidUpdate:(UIViewController *)player {
    if (![NSThread isMainThread] || !IS_ENABLED(kUYEAutoDownload) || !isMainPlayer(player)) return;

    // The current one is the ad while there is one
    NSString *videoID = stringOf(player, @selector(contentVideoID));
    if (!videoID || flagOf(player, @selector(isPlayingAd)) || ![stringOf(player, @selector(currentVideoID)) isEqualToString:videoID]) return;

    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    CGFloat position = timeOf(player, @selector(currentVideoMediaTime));
    if (![videoID isEqualToString:self.videoID]) {
        self.videoID = videoID;
        self.watchedTime = 0;
        self.lastUpdate = now;
        self.lastPosition = position;
        return;
    }

    NSTimeInterval gap = now - self.lastUpdate;
    if (gap < kUpdateInterval) return;
    CGFloat watched = position - self.lastPosition;
    self.lastUpdate = now;
    self.lastPosition = position;
    // Not after a pause or when the user moved to another position
    if (gap > kMaxGap || watched <= 0 || watched > gap * 4 || [self.knownIDs containsObject:videoID]) return;

    self.watchedTime += watched;
    CGFloat duration = timeOf(player, @selector(currentVideoTotalMediaTime));
    if (duration <= 0 || self.watchedTime < MIN(kRequiredTime, duration / 2)) return;
    if (UYEOfflineMode.isOn) return;

    [self.knownIDs addObject:videoID];
    if (!isInShorts(player)) [self downloadVideoID:videoID details:detailsOf(player, videoID)];
}

- (void)downloadVideoID:(NSString *)videoID details:(id)details {
    if (flagOf(details, @selector(isLive)) || [UYEOfflineLibrary itemForVideoID:videoID]) return;
    UYEDownloadManager *manager = [UYEDownloadManager sharedManager];
    if ([manager downloadForVideoID:videoID kind:UYEMediaKindVideo] || [manager downloadForVideoID:videoID kind:UYEMediaKindAudio]) return;

    UYEMediaKind kind = IS_ENABLED(kUYEAutoDownloadAudio) ? UYEMediaKindAudio : UYEMediaKindVideo;
    UYEDownloadRequest *request = [UYEDownloadRequest requestWithVideoID:videoID kind:kind];
    request.source = UYEDownloadSourceAuto;
    request.title = stringOf(details, @selector(title));
    request.author = stringOf(details, @selector(author));
    request.thumbnailURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID]];
    UYTDebugInfo(@"[UYEAutoDownloader] %@ was watched, %@", videoID, kind == UYEMediaKindAudio ? @"saving its audio" : @"saving it");
    [manager addRequest:request];
}

#pragma mark - Result

- (void)downloadDidEnd:(NSNotification *)notification {
    UYEDownload *download = notification.object;
    if (![download isKindOfClass:[UYEDownload class]] || download.request.source != UYEDownloadSourceAuto) return;

    BOOL isFinished = download.state == UYEDownloadStateFinished;
    NSError *error = download.error;
    if (!isFinished && [error.domain isEqualToString:UYEErrorDomain] && (error.code == UYEErrorLive || error.code == UYEErrorUpcoming)) {
        // Can't be saved, and the user didn't ask for it
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UYEDownloadManager sharedManager] cancel:download];
        });
        return;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    UYEShowPageMessage([NSString stringWithFormat:LOC(isFinished ? @"UYE_AUTO_DOWNLOAD_DONE" : @"UYE_AUTO_DOWNLOAD_FAILED"), download.title]);
}

@end
