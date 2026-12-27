#import "UYEAutoDownloader.h"
#import "uYouPlus.h"
#import "UYEDownloadCell.h"
#import "UYEDownloadManager.h"
#import "UYEFeatures.h"
#import "UYEGlass.h"
#import "UYEKeepAlive.h"
#import "UYEOfflineMode.h"
#import "UYTLog.h"

NSNotificationName const UYEPlaylistDownloaderDidChange = @"UYEPlaylistDownloaderDidChange";

static NSString *const kRecordKey = @"uyePlaylistDownload"; // What is left after a restart
static NSString *const kClientVersion = @"2.20261201.00.00";
static const NSUInteger kMaxPages = 100;
static const NSUInteger kMaxVideos = 5000;
static const NSUInteger kFullPage = 100;
static const NSUInteger kMaxAttempts = 3;
static const NSUInteger kRequestsAtOnce = 25;
static const NSTimeInterval kUpdateDelay = 0.3;

#pragma mark - JSON

// Follows the keys, nil if something isn't as expected
static id at(id object, NSString *path) {
    for (NSString *key in [path componentsSeparatedByString:@"."]) {
        if (![object isKindOfClass:[NSDictionary class]]) return nil;
        object = object[key];
    }
    return object;
}

static NSString *stringAt(id object, NSString *path) {
    id string = at(object, path);
    return [string isKindOfClass:[NSString class]] && [string length] > 0 ? string : nil;
}

static NSArray *arrayAt(id object, NSString *path) {
    id array = at(object, path);
    return [array isKindOfClass:[NSArray class]] ? array : @[];
}

static NSString *textAt(id object, NSString *path) {
    id text = at(object, path);
    if ([text isKindOfClass:[NSString class]]) return [text length] > 0 ? text : nil;
    NSString *simple = stringAt(text, @"simpleText") ?: stringAt(text, @"content");
    if (simple) return simple;
    NSMutableString *joined = [NSMutableString string];
    for (id run in arrayAt(text, @"runs")) [joined appendString:stringAt(run, @"text") ?: @""];
    return joined.length > 0 ? joined : nil;
}

// Every value stored under the key, at any depth
static void collectValues(id object, NSString *key, NSMutableArray *values) {
    if ([object isKindOfClass:[NSDictionary class]]) {
        if (object[key]) [values addObject:object[key]];
        for (id value in [object allValues]) collectValues(value, key, values);
    } else if ([object isKindOfClass:[NSArray class]]) {
        for (id value in object) collectValues(value, key, values);
    }
}

static NSArray *valuesIn(id object, NSString *key) {
    NSMutableArray *values = [NSMutableArray array];
    collectValues(object, key, values);
    return values;
}

static BOOL isValidID(NSString *string) {
    static NSCharacterSet *invalid;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    });
    return string.length > 0 && [string rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

#pragma mark - Videos of a playlist

@interface UYEPlaylistVideo : NSObject
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, copy) NSString *playlistID; // That it opens with, suggestions have another one
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *author;
@property (nonatomic) BOOL isShort;
@property (nonatomic) BOOL isAvailable; // Not deleted, private, live or upcoming
@end

@implementation UYEPlaylistVideo
@end

// The older lists, and the one next to a video
static UYEPlaylistVideo *videoFromRenderer(NSDictionary *renderer, BOOL isPanel) {
    UYEPlaylistVideo *video = [[UYEPlaylistVideo alloc] init];
    id watch = at(renderer, @"navigationEndpoint.watchEndpoint"), reel = at(renderer, @"navigationEndpoint.reelWatchEndpoint");
    video.videoID = stringAt(renderer, @"videoId");
    video.playlistID = stringAt(watch ?: reel, @"playlistId");
    video.title = textAt(renderer, @"title");
    video.author = textAt(renderer, @"shortBylineText") ?: textAt(renderer, @"longBylineText");

    NSMutableSet<NSString *> *styles = [NSMutableSet set];
    for (id overlay in valuesIn(renderer[@"thumbnailOverlays"], @"thumbnailOverlayTimeStatusRenderer")) {
        NSString *style = stringAt(overlay, @"style");
        if (style) [styles addObject:style];
    }
    video.isShort = reel != nil || [styles containsObject:@"SHORTS"];

    id playable = renderer[@"isPlayable"];
    BOOL isPlayable = playable ? [playable respondsToSelector:@selector(boolValue)] && [playable boolValue] : isPanel;
    BOOL isLive = [styles containsObject:@"LIVE"] || [styles containsObject:@"UPCOMING"] || renderer[@"upcomingEventData"] || !renderer[@"lengthText"];
    video.isAvailable = isPlayable && !renderer[@"unplayableText"] && !isLive;
    return video;
}

static UYEPlaylistVideo *videoFromLockup(NSDictionary *lockup) {
    id command = at(lockup, @"rendererContext.commandContext.onTap.innertubeCommand");
    id watch = at(command, @"watchEndpoint"), reel = at(command, @"reelWatchEndpoint");
    if (!watch && !reel) return nil;
    UYEPlaylistVideo *video = [[UYEPlaylistVideo alloc] init];
    video.videoID = stringAt(watch ?: reel, @"videoId");
    video.playlistID = stringAt(watch ?: reel, @"playlistId");
    video.isShort = reel != nil;
    video.title = textAt(lockup, @"metadata.lockupMetadataViewModel.title");
    NSArray *lines = valuesIn(at(lockup, @"metadata.lockupMetadataViewModel.metadata"), @"metadataParts");
    NSArray *parts = [lines.firstObject isKindOfClass:[NSArray class]] ? lines.firstObject : nil;
    video.author = textAt(parts.firstObject, @"text");

    // Deleted and private ones have no title, live ones have no duration
    BOOL hasDuration = NO;
    for (id badge in valuesIn(lockup[@"contentImage"], @"thumbnailBadgeViewModel")) {
        NSString *text = textAt(badge, @"text");
        if (text && [[NSCharacterSet decimalDigitCharacterSet] characterIsMember:[text characterAtIndex:0]] && [text containsString:@":"]) hasDuration = YES;
    }
    video.isAvailable = video.title && hasDuration;
    return video;
}

static UYEPlaylistVideo *videoFromShortsLockup(NSDictionary *lockup) {
    id reel = at(lockup, @"onTap.innertubeCommand.reelWatchEndpoint");
    if (!reel) return nil;
    UYEPlaylistVideo *video = [[UYEPlaylistVideo alloc] init];
    video.videoID = stringAt(reel, @"videoId");
    video.playlistID = stringAt(reel, @"playlistId");
    video.title = textAt(lockup, @"overlayMetadata.primaryText");
    video.isShort = YES;
    video.isAvailable = YES;
    return video;
}

// nil if the entry of a list isn't a video
static UYEPlaylistVideo *videoFromEntry(id entry) {
    id content = at(entry, @"richItemRenderer.content");
    if (content) entry = content;
    if (![entry isKindOfClass:[NSDictionary class]]) return nil;

    UYEPlaylistVideo *video;
    id renderer = entry[@"playlistVideoRenderer"], panelRenderer = entry[@"playlistPanelVideoRenderer"];
    if ([renderer isKindOfClass:[NSDictionary class]]) {
        video = videoFromRenderer(renderer, NO);
    } else if ([panelRenderer isKindOfClass:[NSDictionary class]]) {
        video = videoFromRenderer(panelRenderer, YES);
    } else if ([entry[@"lockupViewModel"] isKindOfClass:[NSDictionary class]]) {
        video = videoFromLockup(entry[@"lockupViewModel"]);
    } else if ([entry[@"shortsLockupViewModel"] isKindOfClass:[NSDictionary class]]) {
        video = videoFromShortsLockup(entry[@"shortsLockupViewModel"]);
    }
    return isValidID(video.videoID) ? video : nil;
}

static NSString *tokenFromEntry(id entry) {
    for (NSString *key in @[@"continuationItemRenderer", @"continuationItemViewModel"]) {
        for (id token in valuesIn(at(entry, key), @"token")) {
            if ([token isKindOfClass:[NSString class]]) return token;
        }
    }
    return nil;
}

// A page also has suggestions, so only lists with videos of this playlist count, and only the token in the same
// list leads to its next part
static void findList(id object, NSString *playlistID, BOOL isList, NSMutableArray<UYEPlaylistVideo *> *videos, NSString **token) {
    if ([object isKindOfClass:[NSDictionary class]]) {
        for (id value in [object allValues]) findList(value, playlistID, NO, videos, token);
        return;
    }
    if (![object isKindOfClass:[NSArray class]]) return;

    NSString *foundToken;
    for (id entry in object) {
        UYEPlaylistVideo *video = videoFromEntry(entry);
        if ([video.playlistID isEqualToString:playlistID]) {
            isList = YES;
            [videos addObject:video];
        }
        foundToken = tokenFromEntry(entry) ?: foundToken;
    }
    if (isList) {
        if (foundToken) *token = foundToken;
        return;
    }
    for (id entry in object) findList(entry, playlistID, NO, videos, token);
}

#pragma mark - Reading

typedef NS_ENUM(NSInteger, UYEPlaylistResult) {
    UYEPlaylistResultFound,
    UYEPlaylistResultNotFound, // Or it needs a login
    UYEPlaylistResultNoConnection
};

// Reads a playlist from YouTube's website, without a login. Main thread only.
@interface UYEPlaylistReader : NSObject
@property (nonatomic, copy, readonly) NSString *playlistID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, strong, readonly) NSMutableArray<UYEPlaylistVideo *> *videos; // Without unavailable ones
@property (nonatomic, copy) void (^didProgress)(void);
@property (nonatomic, copy) void (^completion)(UYEPlaylistResult result); // Not called if it is cancelled
- (instancetype)initWithPlaylistID:(NSString *)playlistID videoID:(NSString *)videoID;
- (void)start;
- (void)cancel;
@end

@interface UYEPlaylistReader ()
@property (nonatomic, copy) NSString *startID; // The video that a mix belongs to
@property (nonatomic, strong) NSMutableSet<NSString *> *seenIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *seenTokens;
@property (nonatomic, copy) NSString *language;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic) NSUInteger pageCount;
@end

@implementation UYEPlaylistReader

- (instancetype)initWithPlaylistID:(NSString *)playlistID videoID:(NSString *)videoID {
    self = [super init];
    if (!self) return nil;
    _playlistID = [playlistID copy];
    _startID = [videoID copy];
    _videos = [NSMutableArray array];
    _seenIDs = [NSMutableSet set];
    _seenTokens = [NSMutableSet set];
    _language = [NSLocale preferredLanguages].firstObject ?: @"en"; // Of the titles
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = 20;
    _session = [NSURLSession sessionWithConfiguration:configuration];
    return self;
}

- (void)start {
    // The page of a mix can't be opened, except for the ones that YouTube Music has made
    BOOL isMix = [self.playlistID hasPrefix:@"RD"] && ![self.playlistID hasPrefix:@"RDCLAK"];
    if (isMix) {
        [self readNextFromVideoID:self.startID index:nil];
    } else {
        [self readPage:@{@"browseId": [@"VL" stringByAppendingString:self.playlistID]}];
    }
}

- (void)cancel {
    self.completion = nil;
    self.didProgress = nil;
    [self.session invalidateAndCancel];
}

- (void)finishWithResult:(UYEPlaylistResult)result {
    void (^completion)(UYEPlaylistResult) = self.completion;
    [self cancel];
    if (completion) completion(result);
}

- (void)finish {
    [self finishWithResult:self.videos.count > 0 ? UYEPlaylistResultFound : UYEPlaylistResultNotFound];
}

// NO if there was nothing new
- (BOOL)addVideos:(NSArray<UYEPlaylistVideo *> *)videos {
    NSUInteger oldCount = self.seenIDs.count;
    for (UYEPlaylistVideo *video in videos) {
        if ([self.seenIDs containsObject:video.videoID]) continue;
        [self.seenIDs addObject:video.videoID];
        if (video.isAvailable) [self.videos addObject:video];
    }
    if (self.didProgress) self.didProgress();
    return self.seenIDs.count > oldCount;
}

// The handler is called on a background queue with the response and returns what to do with it on the main
// thread. A response that isn't there is nil, for example of a playlist that doesn't exist.
- (void)request:(NSString *)endpoint body:(NSDictionary *)parameters attempt:(NSUInteger)attempt handler:(void (^)(NSDictionary *json, void (^onMain)(dispatch_block_t)))handler {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/youtubei/v1/%@?prettyPrint=false", endpoint]]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSString *language = self.language;
    NSMutableDictionary *body = [parameters mutableCopy];
    body[@"context"] = @{@"client": @{@"clientName": @"WEB", @"clientVersion": kClientVersion, @"hl": language}};
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    __weak typeof(self) weakSelf = self;
    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        BOOL isRefused = status >= 400 && status < 500 && status != 429;
        if (error || (status != 200 && !isRefused)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!weakSelf.completion) return;
                UYTDebugWarn(@"[UYEPlaylist] %@ failed (try %lu): HTTP %ld %@", endpoint, (unsigned long)attempt, (long)status, error.localizedDescription ?: @"");
                if (attempt >= kMaxAttempts) {
                    [weakSelf finishWithResult:UYEPlaylistResultNoConnection];
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(attempt * 2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (weakSelf.completion) [weakSelf request:endpoint body:parameters attempt:attempt + 1 handler:handler];
                });
            });
            return;
        }
        if (isRefused && ![language isEqualToString:@"en"]) {
            // May be a language that YouTube doesn't have
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.language = @"en";
                if (weakSelf.completion) [weakSelf request:endpoint body:parameters attempt:attempt handler:handler];
            });
            return;
        }
        id json = data && status == 200 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        handler([json isKindOfClass:[NSDictionary class]] ? json : nil, ^(dispatch_block_t block) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weakSelf.completion) block();
            });
        });
    }] resume];
}

#pragma mark - The page of the playlist

- (void)readPage:(NSDictionary *)parameters {
    BOOL isFirst = self.pageCount++ == 0;
    NSString *playlistID = self.playlistID;
    [self request:@"browse" body:parameters attempt:1 handler:^(NSDictionary *json, void (^onMain)(dispatch_block_t)) {
        NSMutableArray<UYEPlaylistVideo *> *videos = [NSMutableArray array];
        NSString *token;
        if (isFirst) {
            findList(json[@"contents"], playlistID, NO, videos, &token);
        } else {
            for (id items in valuesIn(json[@"onResponseReceivedActions"], @"continuationItems")) findList(items, playlistID, YES, videos, &token);
        }
        NSString *title = textAt(json, @"metadata.playlistMetadataRenderer.title");

        onMain(^{
            if (isFirst) self.title = title;
            BOOL hasNew = [self addVideos:videos];
            BOOL hasNextPage = token && ![self.seenTokens containsObject:token] && (hasNew || isFirst);
            if (hasNextPage && self.pageCount < kMaxPages && self.seenIDs.count < kMaxVideos) {
                [self.seenTokens addObject:token];
                [self readPage:@{@"continuation": token}];
            } else if (self.seenIDs.count == 0 || (isFirst && self.seenIDs.count >= kFullPage)) {
                // Some lists have no page, or only the first part of it. For example those with all Shorts of a channel.
                [self readNextFromVideoID:nil index:nil];
            } else {
                [self finish];
            }
        });
    }];
}

#pragma mark - The list next to a video

- (void)readNextFromVideoID:(NSString *)videoID index:(NSNumber *)index {
    self.pageCount++;
    NSString *playlistID = self.playlistID;
    NSMutableDictionary *parameters = [NSMutableDictionary dictionaryWithObject:playlistID forKey:@"playlistId"];
    if (videoID) parameters[@"videoId"] = videoID;
    if (index) parameters[@"playlistIndex"] = index;
    [self request:@"next" body:parameters attempt:1 handler:^(NSDictionary *json, void (^onMain)(dispatch_block_t)) {
        id playlist = at(json, @"contents.twoColumnWatchNextResults.playlist.playlist");
        NSMutableArray<UYEPlaylistVideo *> *videos = [NSMutableArray array];
        NSNumber *lastIndex;
        for (id entry in arrayAt(playlist, @"contents")) {
            UYEPlaylistVideo *video = videoFromEntry(entry);
            if (!video) continue;
            [videos addObject:video];
            id entryIndex = at(entry, @"playlistPanelVideoRenderer.navigationEndpoint.watchEndpoint.index");
            lastIndex = [entryIndex isKindOfClass:[NSNumber class]] ? entryIndex : nil;
        }
        NSString *title = textAt(playlist, @"title");
        id total = at(playlist, @"totalVideos"), infinite = at(playlist, @"isInfinite");
        NSInteger totalCount = [total isKindOfClass:[NSNumber class]] ? [total integerValue] : 0;
        BOOL isInfinite = [infinite isKindOfClass:[NSNumber class]] && [infinite boolValue]; // A mix goes on forever

        onMain(^{
            if (!self.title) self.title = title;
            BOOL hasNew = [self addVideos:videos];
            // The first part can be the same as what the page had
            BOOL goesOn = (hasNew || !index) && !isInfinite && lastIndex && lastIndex.integerValue > index.integerValue;
            BOOL isEnd = totalCount > 0 && lastIndex.integerValue + 1 >= totalCount;
            if (goesOn && !isEnd && self.pageCount < kMaxPages && self.seenIDs.count < kMaxVideos) {
                [self readNextFromVideoID:videos.lastObject.videoID index:lastIndex];
            } else {
                [self finish];
            }
        });
    }];
}

@end

#pragma mark - Downloader

static NSArray<NSString *> *stringsIn(id array) {
    NSMutableArray<NSString *> *strings = [NSMutableArray array];
    for (id value in [array isKindOfClass:[NSArray class]] ? array : @[]) {
        if ([value isKindOfClass:[NSString class]]) [strings addObject:value];
    }
    return strings;
}

static UIViewController *topControllerOf(UIViewController *controller) {
    while (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) controller = controller.presentedViewController;
    return controller;
}

@interface UYEPlaylistDownloader ()
@property (nonatomic, copy, readwrite) NSString *playlistTitle;
@property (nonatomic, readwrite) UYEMediaKind kind;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *videoIDs;
@property (nonatomic, readwrite) NSUInteger finishedCount;
@property (nonatomic, readwrite) NSUInteger failedCount;
@property (nonatomic) NSUInteger activeCount; // Neither saved nor failed yet

// While the list is read
@property (nonatomic, strong) UYEPlaylistReader *reader;
@property (nonatomic, copy) NSString *readTitle;
@property (nonatomic) BOOL isReading;
@property (nonatomic, weak) UIViewController *controller;
@property (nonatomic, strong) UIAlertController *readingAlert;
@property (nonatomic) BOOL isAlertShown; // Once it has appeared

// Of the running playlist
@property (nonatomic, copy) NSString *folder;
@property (nonatomic) NSInteger height;
@property (nonatomic) BOOL allowsCellular;
@property (nonatomic, strong) NSMutableSet<NSString *> *finishedIDs;
@property (nonatomic, strong) NSMutableArray<UYEPlaylistVideo *> *waitingVideos; // Not in the list of downloads yet
@property (nonatomic) BOOL willUpdate;
@property (nonatomic) BOOL hasActivity;
@property (nonatomic) NSTimeInterval lastActivityUpdate;
@end

@implementation UYEPlaylistDownloader

+ (instancetype)sharedInstance {
    static UYEPlaylistDownloader *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _videoIDs = @[];
    _finishedIDs = [NSMutableSet set];
    _waitingVideos = [NSMutableArray array];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(updateSoon) name:UYEDownloadsDidChange object:nil];
    [center addObserver:self selector:@selector(downloadDidProgress:) name:UYEDownloadDidProgress object:nil];
    [center addObserver:self selector:@selector(downloadDidEnd:) name:UYEDownloadDidEnd object:nil];
    [center addObserver:self selector:@selector(updateSoon) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self restore];
    return self;
}

- (BOOL)isRunning {
    return self.isReading || self.activeCount > 0;
}

- (NSUInteger)totalCount {
    return self.videoIDs.count;
}

- (void)notify {
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEPlaylistDownloaderDidChange object:nil];
}

#pragma mark - Messages

- (void)present:(UIAlertController *)alert {
    UIViewController *controller = topControllerOf(self.controller);
    if (!controller.viewIfLoaded.window) {
        UYTDebugWarn(@"[UYEPlaylist] The page was closed, can't ask");
        return;
    }
    [UYETheme applyToController:alert];
    // Only used on iPads, there is nothing to point at
    alert.popoverPresentationController.sourceView = controller.view;
    alert.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(controller.view.bounds), CGRectGetMidY(controller.view.bounds), 0, 0);
    alert.popoverPresentationController.permittedArrowDirections = 0;
    [controller presentViewController:alert animated:YES completion:nil];
}

- (UIAlertController *)alertWithTitle:(NSString *)title message:(NSString *)message {
    return [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [self alertWithTitle:LOC(@"UYE_DOWNLOAD_PLAYLIST") message:message];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:nil]];
    [self present:alert];
}

#pragma mark - Reading the playlist

- (void)startWithPlaylist:(NSString *)playlist fromController:(UIViewController *)controller {
    if (self.isReading) return;
    self.controller = controller;
    if (self.isRunning) {
        [self offerToStop];
        return;
    }

    NSString *videoID;
    NSString *playlistID = [self playlistIDFromText:playlist videoID:&videoID];
    if (!playlistID) {
        [self showMessage:LOC(@"UYE_PLAYLIST_BAD_LINK")];
        return;
    }
    if (UYEOfflineMode.isOffline) {
        [self showMessage:UYEOfflineMode.isOn ? LOC(@"UYE_PLAYLIST_OFFLINE_MODE") : LOC(@"UYE_NO_CONNECTION")];
        return;
    }

    [self forgetPlaylist]; // The last one. What failed stays in the list of downloads.
    self.isReading = YES;
    self.readTitle = nil;
    [self showReadingAlert];
    [self notify];

    // The user's own lists, which only the app can open
    if ([@[@"WL", @"LL", @"LM"] containsObject:playlistID]) {
        [self readOpenPlaylist:playlistID];
        return;
    }

    __weak typeof(self) weakSelf = self;
    self.reader = [[UYEPlaylistReader alloc] initWithPlaylistID:playlistID videoID:videoID];
    self.reader.didProgress = ^{
        [weakSelf showReadCount:weakSelf.reader.videos.count];
    };
    self.reader.completion = ^(UYEPlaylistResult result) {
        [weakSelf didReadPlaylist:playlistID result:result];
    };
    [self.reader start];
}

- (NSString *)playlistIDFromText:(NSString *)text videoID:(NSString **)videoID {
    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *playlistID = text;
    if ([text containsString:@"/"] || [text containsString:@"?"]) {
        playlistID = nil;
        NSURLComponents *components = [NSURLComponents componentsWithString:text];
        for (NSURLQueryItem *item in components.queryItems) {
            if ([item.name isEqualToString:@"list"]) playlistID = item.value;
            if ([item.name isEqualToString:@"v"] && isValidID(item.value)) *videoID = item.value;
        }
        if (!playlistID && [components.path containsString:@"/browse/VL"]) playlistID = components.path.lastPathComponent;
        if (!*videoID && [components.host hasSuffix:@"youtu.be"] && isValidID(components.path.lastPathComponent)) *videoID = components.path.lastPathComponent;
    }
    if ([playlistID hasPrefix:@"VL"]) playlistID = [playlistID substringFromIndex:2];
    return isValidID(playlistID) ? playlistID : nil;
}

- (void)showReadingAlert {
    UIAlertController *alert = [self alertWithTitle:LOC(@"UYE_PLAYLIST_READING") message:nil];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [weakSelf cancelReading];
    }]];
    [UYETheme applyToController:alert];
    self.readingAlert = alert;
    self.isAlertShown = NO;
    [topControllerOf(self.controller) presentViewController:alert animated:YES completion:^{
        weakSelf.isAlertShown = YES;
    }];
}

- (void)showReadCount:(NSUInteger)count {
    if (count > 0) self.readingAlert.message = [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_VIDEO_COUNT"), (long)count];
}

// It can't be dismissed properly while it appears
- (void)closeReadingAlertWithCompletion:(void (^)(void))completion {
    UIAlertController *alert = self.readingAlert;
    if (!self.isAlertShown && alert.presentingViewController) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.readingAlert == alert) [self closeReadingAlertWithCompletion:completion];
        });
        return;
    }
    self.readingAlert = nil;
    if (alert.presentingViewController && !alert.isBeingDismissed) {
        [alert.presentingViewController dismissViewControllerAnimated:YES completion:completion];
    } else {
        completion();
    }
}

- (void)cancelReading {
    if (!self.isReading) return;
    [self.reader cancel];
    self.reader = nil;
    self.readingAlert = nil;
    self.isReading = NO;
    [self notify];
}

// Private ones need the login of the app, so what it has loaded itself is used
- (void)readOpenPlaylist:(NSString *)playlistID {
    UIViewController *page = [UYEOpenPlaylist pageOfPlaylist:playlistID];
    if (!page) {
        [self finishReadingWithVideos:@[] message:LOC(@"UYE_PLAYLIST_PRIVATE")];
        return;
    }
    UYTDebugInfo(@"[UYEPlaylist] Not public, reading its page in the app");
    self.readTitle = page.title ?: page.navigationItem.title;
    UIAlertController *alert = self.readingAlert;
    __weak typeof(self) weakSelf = self;
    [UYEOpenPlaylist readPlaylist:playlistID progress:^BOOL(NSUInteger count) {
        if (!weakSelf.isReading || weakSelf.readingAlert != alert) return NO;
        [weakSelf showReadCount:count];
        return YES;
    } completion:^(NSArray<NSString *> *videoIDs) {
        NSMutableArray<UYEPlaylistVideo *> *videos = [NSMutableArray array];
        for (NSString *videoID in videoIDs) {
            UYEPlaylistVideo *video = [[UYEPlaylistVideo alloc] init];
            video.videoID = videoID;
            [videos addObject:video];
        }
        [weakSelf finishReadingWithVideos:videos message:LOC(@"UYE_PLAYLIST_PRIVATE")];
    }];
}

- (void)didReadPlaylist:(NSString *)playlistID result:(UYEPlaylistResult)result {
    UYEPlaylistReader *reader = self.reader;
    self.reader = nil;
    if (result == UYEPlaylistResultNotFound) {
        [self readOpenPlaylist:playlistID];
        return;
    }
    self.readTitle = reader.title;
    [self finishReadingWithVideos:result == UYEPlaylistResultFound ? reader.videos : @[] message:LOC(@"UYE_PLAYLIST_CANT_READ")];
}

// The message is for the case that there are none
- (void)finishReadingWithVideos:(NSArray<UYEPlaylistVideo *> *)videos message:(NSString *)message {
    UYTDebugInfo(@"[UYEPlaylist] Found %lu video(s)", (unsigned long)videos.count);
    [self closeReadingAlertWithCompletion:^{
        if (!self.isReading) return;
        self.isReading = NO;
        [self notify];
        if (videos.count == 0) {
            [self showMessage:message];
        } else if (self.readTitle.length == 0) {
            [self askForTitleOfVideos:videos];
        } else {
            [self chooseQualityOfVideos:videos];
        }
    }];
}

#pragma mark - Questions

- (void)askForTitleOfVideos:(NSArray<UYEPlaylistVideo *> *)videos {
    UIAlertController *alert = [self alertWithTitle:LOC(@"UYE_PLAYLIST_NAME") message:LOC(@"UYE_PLAYLIST_NAME_MESSAGE")];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = [UYEOfflineLibrary displayNameOfFolder:@""];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"OK") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        self.readTitle = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [self chooseQualityOfVideos:videos];
    }]];
    [self present:alert];
}

- (void)chooseQualityOfVideos:(NSArray<UYEPlaylistVideo *> *)videos {
    NSString *message = [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_CHOOSE_QUALITY"), (long)videos.count];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:self.readTitle.length > 0 ? self.readTitle : nil message:message preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger defaultHeight = [[NSUserDefaults standardUserDefaults] integerForKey:kUYEDownloadHeight];
    for (NSNumber *height in @[@2160, @1440, @1080, @720, @480, @360]) {
        NSString *title = [NSString stringWithFormat:@"%@p", height];
        if (height.integerValue == defaultHeight) title = [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_DEFAULT_QUALITY"), title];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self prepareVideos:videos kind:UYEMediaKindVideo height:height.integerValue];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_AUDIO_ONLY") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self prepareVideos:videos kind:UYEMediaKindAudio height:0];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [self present:sheet];
}

- (void)prepareVideos:(NSArray<UYEPlaylistVideo *> *)videos kind:(UYEMediaKind)kind height:(NSInteger)height {
    NSMutableArray<UYEPlaylistVideo *> *missing = [NSMutableArray array];
    for (UYEPlaylistVideo *video in videos) {
        if (![UYEOfflineLibrary itemForVideoID:video.videoID kind:kind]) [missing addObject:video];
    }
    if (missing.count == 0) {
        [self showMessage:LOC(@"UYE_PLAYLIST_ALREADY_SAVED")];
        return;
    }
    if (!UYEOfflineMode.isOnCellular || IS_ENABLED(kUYECellularDownload)) {
        [self startWithVideos:missing kind:kind height:height allowsCellular:NO];
        return;
    }

    UIAlertController *alert = [self alertWithTitle:LOC(@"UYE_PLAYLIST_CELLULAR") message:[NSString stringWithFormat:LOC(@"UYE_PLAYLIST_CELLULAR_MESSAGE"), (long)missing.count]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_WAIT_FOR_WIFI") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self startWithVideos:missing kind:kind height:height allowsCellular:NO];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_USE_CELLULAR") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self startWithVideos:missing kind:kind height:height allowsCellular:YES];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [self present:alert];
}

- (void)offerToStop {
    NSString *message = [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_RUNNING"), self.playlistTitle ?: LOC(@"UYE_DOWNLOAD_PLAYLIST"), (long)self.finishedCount, (long)self.totalCount];
    UIAlertController *alert = [self alertWithTitle:LOC(@"UYE_DOWNLOAD_PLAYLIST") message:message];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_SHOW_PROGRESS") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIViewController *controller = self.controller;
        if (controller) [UYEPlaylistProgressPage presentFrom:topControllerOf(controller)];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_STOP") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self stop];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [self present:alert];
}

#pragma mark - Downloading

- (void)startWithVideos:(NSArray<UYEPlaylistVideo *> *)videos kind:(UYEMediaKind)kind height:(NSInteger)height allowsCellular:(BOOL)allowsCellular {
    if (self.isRunning) return; // Another one was started meanwhile

    self.playlistTitle = self.readTitle.length > 0 ? self.readTitle : nil;
    self.folder = self.playlistTitle ? [UYEOfflineLibrary createFolder:self.playlistTitle] : nil;
    self.kind = kind;
    self.height = height;
    self.allowsCellular = allowsCellular;
    self.videoIDs = [videos valueForKey:@"videoID"];
    self.waitingVideos = [videos mutableCopy];
    [self.finishedIDs removeAllObjects];
    UYTDebugInfo(@"[UYEPlaylist] Downloading %lu video(s) as %@, mobile data %d", (unsigned long)videos.count,
                 kind == UYEMediaKindAudio ? @"audio" : [NSString stringWithFormat:@"%ldp", (long)height], allowsCellular);
    [self save];
    [self update];

    UIViewController *controller = self.controller;
    if (controller) [UYEPlaylistProgressPage presentFrom:topControllerOf(controller)];
    [self addWaitingVideos];
}

// Not all at once, a playlist can have thousands
- (void)addWaitingVideos {
    if (self.waitingVideos.count == 0) return;

    UYEDownloadManager *manager = [UYEDownloadManager sharedManager];
    NSArray<UYEPlaylistVideo *> *videos = [self.waitingVideos subarrayWithRange:NSMakeRange(0, MIN(self.waitingVideos.count, kRequestsAtOnce))];
    for (UYEPlaylistVideo *video in videos) {
        // Something else may have saved it since the list was read, or since the app was closed
        if ([UYEOfflineLibrary itemForVideoID:video.videoID kind:self.kind]) continue;
        UYEDownloadRequest *request = [UYEDownloadRequest requestWithVideoID:video.videoID kind:self.kind];
        request.source = UYEDownloadSourcePlaylist;
        request.isShort = video.isShort;
        request.maximumHeight = self.height;
        request.folder = self.folder;
        request.allowsCellular = self.allowsCellular;
        request.title = video.title;
        request.author = video.author;
        request.thumbnailURL = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", video.videoID]];
        UYEDownload *download = [manager addRequest:request];
        if (download.state == UYEDownloadStateFailed) [manager resume:download]; // From an earlier try
    }
    [self.waitingVideos removeObjectsInArray:videos];

    if (self.waitingVideos.count == 0) {
        [self save];
        [self updateSoon];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self addWaitingVideos];
    });
}

- (NSDictionary<NSString *, UYEDownload *> *)downloads {
    NSMutableDictionary<NSString *, UYEDownload *> *downloads = [NSMutableDictionary dictionary];
    for (UYEDownload *download in [UYEDownloadManager sharedManager].downloads) {
        if (download.request.kind == self.kind && download.request.videoID) downloads[download.request.videoID] = download;
    }
    return downloads;
}

- (void)updateSoon {
    if (self.willUpdate || self.videoIDs.count == 0) return;
    self.willUpdate = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kUpdateDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.willUpdate = NO;
        [self update];
    });
}

- (void)update {
    if (self.videoIDs.count == 0) return;

    NSDictionary<NSString *, UYEDownload *> *downloads = [self downloads];
    NSSet<NSString *> *waitingIDs = [NSSet setWithArray:[self.waitingVideos valueForKey:@"videoID"]];
    NSMutableArray<NSString *> *videoIDs = [NSMutableArray arrayWithCapacity:self.videoIDs.count];
    NSUInteger oldFinishedCount = self.finishedIDs.count, failedCount = 0, activeCount = 0;
    for (NSString *videoID in self.videoIDs) {
        UYEDownload *download = downloads[videoID];
        if ([self.finishedIDs containsObject:videoID]) {
            // Stays, even if the user has deleted it since then
        } else if (download.state == UYEDownloadStateFailed && download) {
            failedCount++;
        } else if (download || [waitingIDs containsObject:videoID]) {
            activeCount++;
        } else if ([UYEOfflineLibrary itemForVideoID:videoID kind:self.kind]) {
            [self.finishedIDs addObject:videoID];
        } else {
            continue; // The user has cancelled it
        }
        [videoIDs addObject:videoID];
    }

    BOOL wasActive = self.activeCount > 0;
    BOOL hasChanged = videoIDs.count != self.videoIDs.count || self.finishedIDs.count != oldFinishedCount || self.finishedCount != self.finishedIDs.count
        || failedCount != self.failedCount || activeCount != self.activeCount;
    self.videoIDs = videoIDs;
    self.finishedCount = self.finishedIDs.count;
    self.failedCount = failedCount;
    self.activeCount = activeCount;

    if (activeCount > 0) {
        [self updateActivity];
    } else if (wasActive) {
        [self didFinish];
    }
    if (!hasChanged) return;
    [self save];
    [self notify];
}

- (void)didFinish {
    UYTDebugInfo(@"[UYEPlaylist] Finished, %lu saved, %lu failed", (unsigned long)self.finishedCount, (unsigned long)self.failedCount);
    if (self.hasActivity) [UYEDownloadActivity endWithSuccess:self.failedCount == 0];
    self.hasActivity = NO;
    if (self.videoIDs.count == 0 || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    if (self.failedCount == 0) {
        UYEShowPageMessage([NSString stringWithFormat:LOC(@"UYE_PLAYLIST_FINISHED"), (long)self.finishedCount]);
    } else {
        UYEShowPageMessage([NSString stringWithFormat:LOC(@"UYE_PLAYLIST_FINISHED_WITH_ERRORS"), (long)self.finishedCount, (long)self.failedCount]);
    }
}

- (void)forgetPlaylist {
    self.videoIDs = @[];
    self.playlistTitle = nil;
    [self.waitingVideos removeAllObjects];
    [self.finishedIDs removeAllObjects];
    self.finishedCount = self.failedCount = self.activeCount = 0;
    [self save];
}

- (void)stop {
    [self cancelReading];
    if (self.videoIDs.count == 0) return;

    NSMutableArray<UYEDownload *> *own = [NSMutableArray array];
    NSDictionary<NSString *, UYEDownload *> *downloads = [self downloads];
    for (NSString *videoID in self.videoIDs) {
        UYEDownload *download = downloads[videoID];
        if (download.request.source == UYEDownloadSourcePlaylist && download) [own addObject:download];
    }
    UYTDebugInfo(@"[UYEPlaylist] Stopped, %lu saved, %lu cancelled", (unsigned long)self.finishedCount, (unsigned long)own.count);
    if (self.hasActivity) [UYEDownloadActivity endWithSuccess:NO];
    self.hasActivity = NO;
    [self forgetPlaylist];
    if (own.count > 0) [[UYEDownloadManager sharedManager] cancelDownloads:own];
    [self notify];
}

- (void)retryFailed {
    NSDictionary<NSString *, UYEDownload *> *downloads = [self downloads];
    for (NSString *videoID in self.videoIDs) {
        UYEDownload *download = downloads[videoID];
        if (download && download.state == UYEDownloadStateFailed) [[UYEDownloadManager sharedManager] resume:download];
    }
    [self updateSoon];
}

- (void)downloadDidEnd:(NSNotification *)notification {
    UYEDownload *download = notification.object;
    if (![download isKindOfClass:[UYEDownload class]] || download.request.kind != self.kind || ![self.videoIDs containsObject:download.request.videoID]) return;
    if (download.state == UYEDownloadStateFinished) [self.finishedIDs addObject:download.request.videoID];
    [self updateSoon];
}

#pragma mark - Progress

- (double)progress {
    if (self.videoIDs.count == 0) return 0;
    double finished = self.finishedCount;
    for (UYEDownload *download in [self downloads].allValues) {
        if (download.state == UYEDownloadStateDownloading && [self.videoIDs containsObject:download.request.videoID]) finished += MIN(MAX(download.progress, 0), 1);
        if (download.state == UYEDownloadStateProcessing && [self.videoIDs containsObject:download.request.videoID]) finished += 1;
    }
    return MIN(finished / self.videoIDs.count, 1);
}

- (void)downloadDidProgress:(NSNotification *)notification {
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    if (!self.hasActivity || now - self.lastActivityUpdate < 2) return;
    [self updateActivity];
}

- (void)updateActivity {
    if (!self.hasActivity) {
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return; // Only possible in the foreground
        [UYEDownloadActivity startWithTitle:self.playlistTitle ?: LOC(@"UYE_DOWNLOAD_PLAYLIST")];
        self.hasActivity = YES;
    }
    self.lastActivityUpdate = [NSProcessInfo processInfo].systemUptime;
    [UYEDownloadActivity updateWithSubtitle:[NSString stringWithFormat:@"%ld / %ld", (long)self.finishedCount, (long)self.totalCount] progress:self.progress];
}

#pragma mark - After a restart

// Failed ones can still be tried again, so they also count
- (void)save {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (self.videoIDs.count == 0 || (self.waitingVideos.count == 0 && self.finishedIDs.count == self.videoIDs.count)) {
        [defaults removeObjectForKey:kRecordKey];
        return;
    }
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    record[@"title"] = self.playlistTitle;
    record[@"folder"] = self.folder;
    record[@"kind"] = @(self.kind);
    record[@"height"] = @(self.height);
    record[@"allowsCellular"] = @(self.allowsCellular);
    record[@"videoIDs"] = self.videoIDs;
    record[@"finishedIDs"] = self.finishedIDs.allObjects;
    record[@"waitingIDs"] = [self.waitingVideos valueForKey:@"videoID"];
    [defaults setObject:record forKey:kRecordKey];
}

- (void)restore {
    NSDictionary *record = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kRecordKey];
    NSArray<NSString *> *videoIDs = stringsIn(record[@"videoIDs"]);
    if (videoIDs.count == 0) return;

    self.playlistTitle = stringAt(record, @"title");
    self.folder = stringAt(record, @"folder");
    self.kind = [record[@"kind"] integerValue] == UYEMediaKindAudio ? UYEMediaKindAudio : UYEMediaKindVideo;
    self.height = [record[@"height"] integerValue];
    self.allowsCellular = [record[@"allowsCellular"] boolValue];
    self.videoIDs = videoIDs;
    [self.finishedIDs addObjectsFromArray:stringsIn(record[@"finishedIDs"])];
    for (NSString *videoID in stringsIn(record[@"waitingIDs"])) {
        UYEPlaylistVideo *video = [[UYEPlaylistVideo alloc] init];
        video.videoID = videoID;
        [self.waitingVideos addObject:video];
    }
    UYTDebugInfo(@"[UYEPlaylist] Going on with a playlist, %lu of %lu were saved", (unsigned long)self.finishedIDs.count, (unsigned long)videoIDs.count);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self update];
        [self addWaitingVideos];
    });
}

@end

// Only if there is something to go on with
__attribute__((constructor)) static void restorePlaylist(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
        if ([[NSUserDefaults standardUserDefaults] dictionaryForKey:kRecordKey]) [UYEPlaylistDownloader sharedInstance];
    }];
}
