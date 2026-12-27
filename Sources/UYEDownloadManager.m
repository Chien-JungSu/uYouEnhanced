#import "UYEDownloadManager.h"
#import "UYEAutoDownloader.h"
#import "UYEChunkedTransfer.h"
#import "UYEFeatures.h"
#import "UYEKeepAlive.h"
#import "UYEMediaMerger.h"
#import "UYEOfflineMode.h"
#import "UYTLog.h"
#import "uYouPlus.h"
#import <AVFoundation/AVFoundation.h>
#import <sys/stat.h>

NSNotificationName const UYEDownloadsDidChange = @"UYEDownloadsDidChange";
NSNotificationName const UYEDownloadDidProgress = @"UYEDownloadDidProgress";
NSNotificationName const UYEDownloadDidEnd = @"UYEDownloadDidEnd";

static const NSInteger kMaxDownloads = 2;    // At the same time
static const NSInteger kMaxProcessing = 3;   // Others don't start then, because their parts need space
static const NSInteger kMaxAttempts = 5;     // Without getting anywhere
static const NSInteger kMaxNetworkAttempts = 8;
static const NSTimeInterval kInfoAge = 30 * 60;
static const NSTimeInterval kSpeedTime = 5;
static const NSTimeInterval kWaitingTime = 5 * 60; // How long the app stays awake if there is nothing it can do
static const long long kSpareSpace = 200000000;

static double uptime(void) {
    return [NSProcessInfo processInfo].systemUptime;
}

static NSString *keyOf(NSString *videoID, UYEMediaKind kind) {
    return [NSString stringWithFormat:@"%ld %@", (long)kind, videoID];
}

static NSString *stringAt(NSDictionary *dictionary, NSString *key) {
    NSString *value = dictionary[key];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSNumber *numberAt(NSDictionary *dictionary, NSString *key) {
    NSNumber *value = dictionary[key];
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}

static BOOL isMissingNetwork(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
    return error.code == NSURLErrorNotConnectedToInternet || error.code == NSURLErrorDataNotAllowed || error.code == NSURLErrorInternationalRoamingOff;
}

#pragma mark - Request

@implementation UYEDownloadRequest

+ (instancetype)requestWithVideoID:(NSString *)videoID kind:(UYEMediaKind)kind {
    UYEDownloadRequest *request = [[self alloc] init];
    request.videoID = videoID ?: @"";
    request.kind = kind;
    return request;
}

- (id)copyWithZone:(NSZone *)zone {
    UYEDownloadRequest *copy = [[[self class] allocWithZone:zone] init];
    copy.videoID = self.videoID ?: @"";
    copy.kind = self.kind;
    copy.isShort = self.isShort;
    copy.maximumHeight = self.maximumHeight;
    copy.optionID = self.optionID;
    copy.folder = self.folder;
    copy.source = self.source;
    copy.allowsCellular = self.allowsCellular;
    copy.title = self.title;
    copy.author = self.author;
    copy.thumbnailURL = self.thumbnailURL;
    copy.info = self.info;
    return copy;
}

@end

#pragma mark - Download

// One of the files that are put together in the end
@interface UYEDownloadStream : NSObject
@property (nonatomic) BOOL isVideo;
@property (nonatomic) NSInteger itag;
@property (nonatomic) long long length; // 0 if unknown
@property (nonatomic, copy) NSString *lastModified;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, strong) UYEChunkedTransfer *transfer;
@property (nonatomic, copy) NSURL *url; // nil if it needs a new one
@end

@implementation UYEDownloadStream

// Otherwise the parts wouldn't fit together
- (BOOL)isSameAs:(UYTStreamFormat *)format {
    BOOL isKnown = self.length > 0 && self.lastModified.length > 0;
    return isKnown && self.itag == format.itag && self.length == format.contentLength && [self.lastModified isEqualToString:format.lastModified];
}

- (void)setUpTransferInFolder:(NSURL *)folderURL connections:(NSInteger)connections {
    NSString *version = [NSString stringWithFormat:@"%ld/%@", (long)self.itag, self.lastModified];
    self.transfer = [[UYEChunkedTransfer alloc] initWithFileURL:[folderURL URLByAppendingPathComponent:self.fileName] version:version length:self.length connections:connections];
}

// What is still needed on the disk. Files are allocated completely when they are started.
- (long long)missingSpaceInFolder:(NSURL *)folderURL {
    struct stat info;
    if (stat([folderURL URLByAppendingPathComponent:self.fileName].fileSystemRepresentation, &info) != 0) return self.length;
    return MAX(self.length - (long long)info.st_blocks * 512, 0);
}

@end

@interface UYEDownload ()
@property (nonatomic, copy, readwrite) NSString *identifier;
@property (nonatomic, copy, readwrite) UYEDownloadRequest *request;
@property (nonatomic, readwrite) UYEDownloadState state;
@property (nonatomic, copy, readwrite) NSString *title;
@property (nonatomic, copy, readwrite) NSString *author;
@property (nonatomic, copy, readwrite) NSURL *thumbnailURL;
@property (nonatomic, copy, readwrite) NSString *qualityLabel;
@property (nonatomic, readwrite) double progress;
@property (nonatomic, readwrite) long long receivedBytes;
@property (nonatomic, readwrite) long long expectedBytes;
@property (nonatomic, readwrite) double bytesPerSecond;
@property (nonatomic, strong, readwrite) NSError *error;
@property (nonatomic, strong, readwrite) UYEOfflineItem *item;

// Saved as well
@property (nonatomic, copy) NSString *channelID;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic, copy) NSString *optionID; // That was chosen
@property (nonatomic) NSInteger width;
@property (nonatomic) NSInteger height;
@property (nonatomic) NSInteger fps;
@property (nonatomic) BOOL isHDR;
@property (nonatomic) BOOL convertsVideo;
@property (nonatomic) BOOL convertsAudio;
@property (nonatomic, copy) NSArray<UYEDownloadStream *> *streams;
@property (nonatomic) NSInteger processingCount; // How often it was started without coming to an end
@property (nonatomic, copy) NSDictionary *record; // All of it, nil if something has changed

@property (nonatomic) NSUInteger run; // Another one whenever something is started or stopped, so that late results are ignored
@property (nonatomic, strong) UYEVideoInfo *info;
@property (nonatomic, copy) NSURL *shownThumbnailURL; // Of the response, which is larger
@property (nonatomic, strong) NSDate *resolveDate;
@property (nonatomic) NSInteger clientIndex;
@property (nonatomic) double retryTime; // 0 if it doesn't have to wait
@property (nonatomic) NSInteger attempts;
@property (nonatomic) NSInteger networkAttempts;
@property (nonatomic) long long bytesAtFailure;
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *samples; // Time and bytes
@property (nonatomic, strong) UYEMediaMerger *merger;
@property (nonatomic) double lastProgressTime;
@property (nonatomic) BOOL isLoadingCover;
@property (nonatomic) BOOL isMerged; // Only waits for the cover
@property (nonatomic) BOOL isSaving;
@property (nonatomic) BOOL isRemoved;
@end

@implementation UYEDownload

- (BOOL)isActive {
    return self.state != UYEDownloadStatePaused && self.state != UYEDownloadStateFailed && self.state != UYEDownloadStateFinished;
}

- (BOOL)isWaiting {
    return self.state == UYEDownloadStateQueued || self.state == UYEDownloadStateWaitingForNetwork;
}

- (BOOL)hasAllParts {
    for (UYEDownloadStream *stream in self.streams) if (!stream.transfer.isFinished) return NO;
    return self.streams.count > 0;
}

- (BOOL)hasAddresses {
    for (UYEDownloadStream *stream in self.streams) if (!stream.url && !stream.transfer.isFinished) return NO;
    return self.streams.count > 0;
}

- (UYEDownloadStream *)streamWithVideo:(BOOL)isVideo {
    for (UYEDownloadStream *stream in self.streams) if (stream.isVideo == isVideo) return stream;
    return nil;
}

- (void)updateBytes {
    long long received = 0, expected = 0;
    BOOL isKnown = self.streams.count > 0;
    for (UYEDownloadStream *stream in self.streams) {
        received += stream.transfer.receivedBytes;
        expected += stream.transfer.length;
        if (stream.transfer.length <= 0) isKnown = NO;
    }
    self.receivedBytes = received;
    self.expectedBytes = isKnown ? expected : 0;
    if (self.state != UYEDownloadStateProcessing) self.progress = isKnown ? MIN((double)received / expected, 1) : 0;
}

- (void)updateSpeedAt:(double)time {
    if (!self.samples) self.samples = [NSMutableArray array];
    // It started again
    if (self.receivedBytes < self.samples.lastObject[1].longLongValue) [self.samples removeAllObjects];
    [self.samples addObject:@[@(time), @(self.receivedBytes)]];
    while (self.samples.count > 2 && time - self.samples[1][0].doubleValue >= kSpeedTime) [self.samples removeObjectAtIndex:0];
    double seconds = time - self.samples.firstObject[0].doubleValue;
    self.bytesPerSecond = seconds > 0.4 ? (self.receivedBytes - self.samples.firstObject[1].longLongValue) / seconds : 0;
}

#pragma mark - Saving

- (NSDictionary *)currentRecord {
    if (self.record) return self.record;

    UYEDownloadRequest *request = self.request;
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    record[@"id"] = self.identifier;
    record[@"videoID"] = request.videoID;
    record[@"kind"] = @(request.kind);
    record[@"isShort"] = @(request.isShort);
    record[@"maximumHeight"] = @(request.maximumHeight);
    record[@"requestedOption"] = request.optionID;
    record[@"folder"] = request.folder;
    record[@"source"] = @(request.source);
    record[@"allowsCellular"] = @(request.allowsCellular);
    record[@"requestedTitle"] = request.title;
    record[@"requestedAuthor"] = request.author;
    record[@"thumbnail"] = self.thumbnailURL.absoluteString;

    record[@"isPaused"] = @(self.state == UYEDownloadStatePaused);
    if (self.state == UYEDownloadStateFailed) {
        record[@"error"] = @(self.error.code);
        record[@"errorMessage"] = self.error.localizedDescription ?: @"";
    }
    if (self.processingCount) record[@"processingCount"] = @(self.processingCount);

    if (self.streams.count) {
        record[@"title"] = self.title;
        record[@"author"] = self.author;
        record[@"channelID"] = self.channelID;
        record[@"duration"] = @(self.duration);
        record[@"option"] = self.optionID;
        record[@"label"] = self.qualityLabel;
        record[@"width"] = @(self.width);
        record[@"height"] = @(self.height);
        record[@"fps"] = @(self.fps);
        record[@"isHDR"] = @(self.isHDR);
        record[@"convertsVideo"] = @(self.convertsVideo);
        record[@"convertsAudio"] = @(self.convertsAudio);
        NSMutableArray *streams = [NSMutableArray array];
        for (UYEDownloadStream *stream in self.streams) {
            NSMutableDictionary *streamRecord = [NSMutableDictionary dictionary];
            streamRecord[@"isVideo"] = @(stream.isVideo);
            streamRecord[@"itag"] = @(stream.itag);
            streamRecord[@"length"] = @(stream.length);
            streamRecord[@"lastModified"] = stream.lastModified;
            streamRecord[@"fileName"] = stream.fileName;
            [streams addObject:streamRecord];
        }
        record[@"streams"] = streams;
    }
    self.record = record;
    return self.record;
}

+ (UYEDownload *)downloadWithRecord:(NSDictionary *)record folder:(NSURL *(^)(NSString *identifier))folder {
    if (![record isKindOfClass:[NSDictionary class]]) return nil;
    NSString *identifier = stringAt(record, @"id"), *videoID = stringAt(record, @"videoID");
    if (![[NSUUID alloc] initWithUUIDString:identifier ?: @""] || !videoID) return nil;

    UYEDownloadRequest *request = [UYEDownloadRequest requestWithVideoID:videoID kind:numberAt(record, @"kind").integerValue == UYEMediaKindAudio ? UYEMediaKindAudio : UYEMediaKindVideo];
    request.isShort = numberAt(record, @"isShort").boolValue;
    request.maximumHeight = numberAt(record, @"maximumHeight").integerValue;
    request.optionID = stringAt(record, @"requestedOption");
    request.folder = stringAt(record, @"folder");
    request.source = numberAt(record, @"source").integerValue;
    request.allowsCellular = numberAt(record, @"allowsCellular").boolValue;
    request.title = stringAt(record, @"requestedTitle");
    request.author = stringAt(record, @"requestedAuthor");
    NSString *thumbnail = stringAt(record, @"thumbnail");
    request.thumbnailURL = thumbnail ? [NSURL URLWithString:thumbnail] : nil;

    UYEDownload *download = [[UYEDownload alloc] init];
    download.identifier = identifier;
    download.request = request;
    download.title = stringAt(record, @"title") ?: request.title ?: videoID;
    download.author = stringAt(record, @"author") ?: request.author;
    download.thumbnailURL = request.thumbnailURL;
    download.channelID = stringAt(record, @"channelID");
    download.duration = numberAt(record, @"duration").doubleValue;
    download.optionID = stringAt(record, @"option");
    download.qualityLabel = stringAt(record, @"label");
    download.width = numberAt(record, @"width").integerValue;
    download.height = numberAt(record, @"height").integerValue;
    download.fps = numberAt(record, @"fps").integerValue;
    download.isHDR = numberAt(record, @"isHDR").boolValue;
    download.convertsVideo = numberAt(record, @"convertsVideo").boolValue;
    download.convertsAudio = numberAt(record, @"convertsAudio").boolValue;
    download.processingCount = numberAt(record, @"processingCount").integerValue;

    NSArray *streamRecords = record[@"streams"];
    NSMutableArray<UYEDownloadStream *> *streams = [NSMutableArray array];
    if ([streamRecords isKindOfClass:[NSArray class]]) {
        for (NSDictionary *streamRecord in streamRecords) {
            if (![streamRecord isKindOfClass:[NSDictionary class]] || !stringAt(streamRecord, @"fileName")) continue;
            UYEDownloadStream *stream = [[UYEDownloadStream alloc] init];
            stream.isVideo = numberAt(streamRecord, @"isVideo").boolValue;
            stream.itag = numberAt(streamRecord, @"itag").integerValue;
            stream.length = numberAt(streamRecord, @"length").longLongValue;
            stream.lastModified = stringAt(streamRecord, @"lastModified");
            stream.fileName = stringAt(streamRecord, @"fileName").lastPathComponent;
            [streams addObject:stream];
        }
    }
    download.streams = streams;
    [download setUpTransfersInFolder:folder(identifier)];

    NSNumber *errorCode = numberAt(record, @"error");
    if (numberAt(record, @"isPaused").boolValue) {
        download.state = UYEDownloadStatePaused;
    } else if (errorCode) {
        download.state = UYEDownloadStateFailed;
        download.error = UYEMakeError(errorCode.integerValue, stringAt(record, @"errorMessage"), nil);
    } else if (download.processingCount >= 3) {
        // The app was closed every time, maybe because of this
        download.state = UYEDownloadStateFailed;
        download.error = UYEMakeError(UYEErrorProcessing, LOC(@"UYE_ERROR_PROCESSING"), nil);
        UYTDebugErr(@"[UYEDownloads] %@ is not processed again", videoID);
    }
    [download updateBytes];
    download.bytesAtFailure = download.receivedBytes;
    return download;
}

- (void)setUpTransfersInFolder:(NSURL *)folderURL {
    for (UYEDownloadStream *stream in self.streams) {
        // The sound is much smaller, so the picture gets most of the connections
        if (!stream.transfer) [stream setUpTransferInFolder:folderURL connections:stream.isVideo ? 6 : (self.streams.count > 1 ? 2 : 4)];
    }
}

@end

#pragma mark - Manager

@interface UYEDownloadManager ()
@property (nonatomic, strong) NSMutableArray<UYEDownload *> *list;
@property (nonatomic, copy) NSArray<UYEDownload *> *listCopy; // nil if the list has changed
@property (nonatomic, strong) NSMutableDictionary<NSString *, UYEDownload *> *downloadsByKey;
@property (nonatomic, strong) NSURL *folderURL;
@property (nonatomic, strong) dispatch_queue_t fileQueue;

@property (nonatomic) BOOL isReady; // NO right after the launch
@property (nonatomic) BOOL willSchedule;
@property (nonatomic) BOOL willSave;
@property (nonatomic) BOOL willNotify;
@property (nonatomic) BOOL hasListChanged;
@property (nonatomic, strong) NSHashTable<UYEDownload *> *changedDownloads;

@property (nonatomic, strong) NSTimer *timer; // Only while there is something to do
@property (nonatomic) double busyTime;        // When something was running last
@property (nonatomic) long long freeSpace;    // For a moment, because asking takes a while
@property (nonatomic) double freeSpaceTime;
@property (nonatomic) NSInteger refusals;     // YouTube didn't answer the last requests
@property (nonatomic) double resolveTime;     // When it can be asked again, 0 for now

@property (nonatomic) NSUInteger activityNumber; // 0 without an activity
@property (nonatomic) NSUInteger activityFinishedCount;
@property (nonatomic) BOOL hasActivityFailed;
@property (nonatomic) double activityTime;
@end

@implementation UYEDownloadManager

+ (NSURL *)folderURL {
    NSURL *supportURL = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [supportURL URLByAppendingPathComponent:@"uYouEnhanced/Downloads" isDirectory:YES];
}

+ (NSURL *)listURL {
    return [[self folderURL] URLByAppendingPathComponent:@"downloads.plist"];
}

+ (void)load {
    // The ones that aren't finished go on
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[self listURL].path]) [self sharedManager];
    }];
}

+ (instancetype)sharedManager {
    static UYEDownloadManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[self alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.list = [NSMutableArray array];
    self.downloadsByKey = [NSMutableDictionary dictionary];
    self.changedDownloads = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    self.folderURL = [UYEDownloadManager folderURL];
    self.fileQueue = dispatch_queue_create("uye.downloads", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    [self loadList];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(settingsDidChange) name:UYEOfflineModeDidChange object:nil];
    [center addObserver:self selector:@selector(scheduleSoon) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(save) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(willTerminate) name:UIApplicationWillTerminateNotification object:nil];
    [center addObserver:self selector:@selector(playlistDidChange) name:UYEPlaylistDownloaderDidChange object:nil];
    __weak UYEDownloadManager *weakSelf = self;
    UYEDownloadActivity.stopHandler = ^{
        [weakSelf pauseAll];
    };
    return self;
}

#pragma mark - List

- (NSArray<UYEDownload *> *)downloads {
    if (!self.listCopy) self.listCopy = self.list;
    return self.listCopy;
}

- (NSUInteger)activeCount {
    NSUInteger count = 0;
    for (UYEDownload *download in self.list) if ([download isActive]) count++;
    return count;
}

- (UYEDownload *)downloadForVideoID:(NSString *)videoID kind:(UYEMediaKind)kind {
    return videoID ? self.downloadsByKey[keyOf(videoID, kind)] : nil;
}

- (UYEDownload *)addRequest:(UYEDownloadRequest *)request {
    UYEDownload *existing = [self downloadForVideoID:request.videoID kind:request.kind];
    if (existing) return existing;

    UYEDownload *download = [[UYEDownload alloc] init];
    download.identifier = [NSUUID UUID].UUIDString;
    download.request = request;
    download.info = request.info;
    download.request.info = nil; // It is only used once
    download.title = request.title.length ? request.title : download.request.videoID;
    download.author = request.author;
    download.thumbnailURL = request.thumbnailURL;
    [self addToList:download];
    if (request.source == UYEDownloadSourceManual) self.isReady = YES;

    [self listDidChange];
    [self scheduleSoon];
    return download;
}

- (void)addToList:(UYEDownload *)download {
    [self.list addObject:download];
    self.downloadsByKey[keyOf(download.request.videoID, download.request.kind)] = download;
    self.listCopy = nil;
}

- (void)removeFromList:(NSArray<UYEDownload *> *)downloads {
    for (UYEDownload *download in downloads) {
        download.isRemoved = YES;
        [self.downloadsByKey removeObjectForKey:keyOf(download.request.videoID, download.request.kind)];
        [self.changedDownloads removeObject:download];
        if (download.streams.count) [self deleteFolderOf:download];
    }
    if (downloads.count == 1) {
        [self.list removeObjectIdenticalTo:downloads.firstObject];
    } else {
        [self.list filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UYEDownload *download, NSDictionary *bindings) {
            return !download.isRemoved;
        }]];
    }
    [self listDidChange];
}

- (void)cancel:(UYEDownload *)download {
    if (download) [self cancelDownloads:@[download]];
}

- (void)cancelDownloads:(NSArray<UYEDownload *> *)downloads {
    NSMutableArray<UYEDownload *> *cancelled = [NSMutableArray array];
    for (UYEDownload *download in downloads) {
        if (download.isRemoved || [self downloadForVideoID:download.request.videoID kind:download.request.kind] != download) continue;
        [self stop:download];
        [cancelled addObject:download];
    }
    if (!cancelled.count) return;
    UYTDebugInfo(@"[UYEDownloads] Cancelled %@", cancelled.count == 1 ? cancelled.firstObject.request.videoID : @(cancelled.count));
    [self removeFromList:cancelled];
    [self scheduleSoon];
}

- (void)pause:(UYEDownload *)download {
    // There is almost nothing left to do while it is saved
    if (download.isRemoved || download.isSaving || ![download isActive]) return;
    [self stop:download];
    download.retryTime = 0;
    [self change:download to:UYEDownloadStatePaused];
    [self scheduleSoon];
}

- (void)resume:(UYEDownload *)download {
    if (download.isRemoved || !download) return;
    download.retryTime = 0;
    [self scheduleSoon];
    if ([download isActive]) return;

    if (download.state == UYEDownloadStateFailed) {
        // Maybe because of its parts
        if (download.error.code == UYEErrorProcessing) [self removePartsOf:download];
        download.error = nil;
        download.attempts = download.networkAttempts = 0;
        download.processingCount = 0;
        self.resolveTime = 0;
    }
    self.isReady = YES;
    [self change:download to:UYEDownloadStateQueued];
}

- (void)pauseAll {
    for (UYEDownload *download in self.downloads) [self pause:download];
}

- (void)resumeAll {
    for (UYEDownload *download in self.downloads) [self resume:download];
}

#pragma mark - Notifications

- (void)change:(UYEDownload *)download to:(UYEDownloadState)state {
    if (download.state == state) return;
    download.state = state;
    [download updateBytes];
    if (state != UYEDownloadStateDownloading) {
        download.bytesPerSecond = 0;
        [download.samples removeAllObjects];
    }
    [self didChange:download];
}

- (void)didChange:(UYEDownload *)download {
    download.record = nil;
    [self.changedDownloads addObject:download];
    [self notifySoon];
    [self saveSoon];
}

- (void)listDidChange {
    self.listCopy = nil;
    self.hasListChanged = YES;
    [self notifySoon];
    [self saveSoon];
}

// All changes of a moment at once, there can be thousands
- (void)notifySoon {
    if (self.willNotify) return;
    self.willNotify = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.willNotify = NO;
        NSArray<UYEDownload *> *downloads = self.changedDownloads.allObjects;
        BOOL isForAll = self.hasListChanged || downloads.count > 4;
        [self.changedDownloads removeAllObjects];
        self.hasListChanged = NO;

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        if (isForAll) [center postNotificationName:UYEDownloadsDidChange object:nil];
        else for (UYEDownload *download in downloads) [center postNotificationName:UYEDownloadsDidChange object:download];
    });
}

- (void)didProgress:(UYEDownload *)download {
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEDownloadDidProgress object:download];
}

#pragma mark - Files

- (NSURL *)folderOf:(NSString *)identifier {
    return [self.folderURL URLByAppendingPathComponent:identifier isDirectory:YES];
}

- (NSURL *)coverURLOf:(UYEDownload *)download {
    return [[self folderOf:download.identifier] URLByAppendingPathComponent:@"cover.jpg"];
}

- (BOOL)createFolderOf:(UYEDownload *)download error:(NSError **)error {
    // Also readable while the device is locked. Files get it from their folder.
    NSDictionary *attributes = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
    return [[NSFileManager defaultManager] createDirectoryAtURL:[self folderOf:download.identifier] withIntermediateDirectories:YES attributes:attributes error:error];
}

- (void)deleteFolderOf:(UYEDownload *)download {
    // Something may still write there for a moment, so it gets another name first
    NSURL *oldURL = [self folderOf:download.identifier], *newURL = [self folderOf:[NSUUID UUID].UUIDString];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    BOOL isMoved = [fileManager moveItemAtURL:oldURL toURL:newURL error:nil];
    dispatch_async(self.fileQueue, ^{
        [fileManager removeItemAtURL:isMoved ? newURL : oldURL error:nil];
    });
}

- (void)removePartsOf:(UYEDownload *)download {
    if (download.streams.count) [self deleteFolderOf:download];
    download.streams = @[];
    [download updateBytes];
    download.bytesAtFailure = 0;
    [self didChange:download];
}

- (void)loadList {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    [fileManager createDirectoryAtURL:self.folderURL withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
    [self.folderURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];

    NSData *data = [NSData dataWithContentsOfURL:[UYEDownloadManager listURL]];
    NSArray *records = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil] : nil;
    if (![records isKindOfClass:[NSArray class]]) records = @[];
    NSMutableSet<NSString *> *identifiers = [NSMutableSet set];
    for (NSDictionary *record in records) {
        UYEDownload *download = [UYEDownload downloadWithRecord:record folder:^NSURL *(NSString *identifier) {
            return [self folderOf:identifier];
        }];
        if (!download || [self downloadForVideoID:download.request.videoID kind:download.request.kind]) continue;
        [self addToList:download];
        [identifiers addObject:download.identifier];
    }
    if (self.list.count) UYTDebugInfo(@"[UYEDownloads] %lu from before, %lu of them go on", (unsigned long)self.list.count, (unsigned long)self.activeCount);

    // Left over if the app was closed at the wrong moment
    NSMutableArray<NSURL *> *unknownURLs = [NSMutableArray array];
    for (NSURL *url in [fileManager contentsOfDirectoryAtURL:self.folderURL includingPropertiesForKeys:nil options:0 error:nil]) {
        NSString *name = url.lastPathComponent;
        if ([[NSUUID alloc] initWithUUIDString:name] && ![identifiers containsObject:name]) [unknownURLs addObject:url];
    }
    if (unknownURLs.count) {
        dispatch_async(self.fileQueue, ^{
            for (NSURL *url in unknownURLs) [fileManager removeItemAtURL:url error:nil];
        });
    }

    // The app has enough to do while it starts
    self.isReady = self.activeCount == 0;
    if (self.isReady) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        self.isReady = YES;
        [self scheduleSoon];
    });
}

- (void)saveSoon {
    if (self.willSave) return;
    self.willSave = YES;
    // In the background the app can be suspended as soon as everything is done
    BOOL isInBackground = [UIApplication sharedApplication].applicationState == UIApplicationStateBackground;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, isInBackground ? 0 : NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        if (self.willSave) [self save];
    });
}

- (void)save {
    self.willSave = NO;
    NSMutableArray<NSDictionary *> *records = [NSMutableArray arrayWithCapacity:self.list.count];
    for (UYEDownload *download in self.list) [records addObject:[download currentRecord]];
    NSURL *url = [UYEDownloadManager listURL];
    dispatch_async(self.fileQueue, ^{
        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:records format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
        if (![data writeToURL:url options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:&error]) {
            UYTDebugErr(@"[UYEDownloads] Can't save the list: %@ %ld", error.domain, (long)error.code);
        }
    });
}

- (void)willTerminate {
    for (UYEDownload *download in self.list) for (UYEDownloadStream *stream in download.streams) [stream.transfer stop];
    [self save];
    dispatch_sync(self.fileQueue, ^{});
}

#pragma mark - Deciding what runs

- (BOOL)isCellularAllowedFor:(UYEDownload *)download {
    return download.request.allowsCellular || IS_ENABLED(kUYECellularDownload);
}

- (BOOL)isNetworkAllowedFor:(UYEDownload *)download {
    if (UYEOfflineMode.isOffline) return NO;
    return !UYEOfflineMode.isOnCellular || [self isCellularAllowedFor:download];
}

- (void)settingsDidChange {
    // The network may be another one now, so try everything again
    self.resolveTime = 0;
    for (UYEDownload *download in self.list) {
        download.retryTime = 0;
        download.networkAttempts = 0;
    }
    [self scheduleSoon];
}

- (void)scheduleSoon {
    if (self.willSchedule) return;
    self.willSchedule = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.willSchedule = NO;
        [self schedule];
    });
}

- (void)schedule {
    if (!self.isReady) return;
    NSArray<UYEDownload *> *downloads = self.downloads;
    NSInteger runningCount = 0, processingCount = 0;
    for (UYEDownload *download in downloads) {
        if (download.state == UYEDownloadStateProcessing) processingCount++;
        if (download.state != UYEDownloadStateResolving && download.state != UYEDownloadStateDownloading) continue;
        if ([self isNetworkAllowedFor:download]) {
            runningCount++;
        } else {
            [self stop:download];
            [self change:download to:UYEDownloadStateWaitingForNetwork];
        }
    }

    double now = uptime();
    for (NSNumber *isManual in @[@YES, @NO]) { // The user waits for these
        for (UYEDownload *download in downloads) {
            if (![download isWaiting] || download.isRemoved || (download.request.source == UYEDownloadSourceManual) != isManual.boolValue) continue;

            BOOL hasAllParts = [download hasAllParts];
            if (!hasAllParts && ![self isNetworkAllowedFor:download]) {
                [self change:download to:UYEDownloadStateWaitingForNetwork];
                continue;
            }
            BOOL canStart = download.retryTime <= now && processingCount < kMaxProcessing;
            if (!hasAllParts) canStart = canStart && runningCount < kMaxDownloads && (now >= self.resolveTime || [download hasAddresses]);
            if (!canStart) {
                [self change:download to:UYEDownloadStateQueued];
                continue;
            }
            [self start:download];
            if (download.state == UYEDownloadStateFailed) return; // Comes back here soon. Without space, thousands could fail.
            if (download.state == UYEDownloadStateProcessing) processingCount++;
            else if (![download isWaiting] && [download isActive]) runningCount++;
        }
    }
    [self updateBackgroundWork];
}

// Whatever it is doing. What is there already stays.
- (void)stop:(UYEDownload *)download {
    download.run++;
    for (UYEDownloadStream *stream in download.streams) [stream.transfer stop];
    [download.merger cancel];
    download.merger = nil;
    download.isMerged = NO;
    if (download.state == UYEDownloadStateProcessing) download.processingCount = 0;
}

- (void)download:(UYEDownload *)download retryAfter:(NSTimeInterval)delay {
    [self stop:download];
    download.retryTime = delay > 0 ? uptime() + delay : 0;
    [self change:download to:UYEDownloadStateQueued];
    [self scheduleSoon];
}

- (void)fail:(UYEDownload *)download error:(NSError *)error {
    [self stop:download];
    download.error = error;
    download.info = nil;
    download.retryTime = 0;
    [self change:download to:UYEDownloadStateFailed];
    self.hasActivityFailed = YES;
    UYTDebugErr(@"[UYEDownloads] %@ failed: %ld, %@", download.request.videoID, (long)error.code, error.userInfo[NSUnderlyingErrorKey] ?: error.localizedDescription);
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEDownloadDidEnd object:download];
    [self scheduleSoon];
}

- (void)failWithoutSpace:(UYEDownload *)download {
    [self fail:download error:UYEMakeError(UYEErrorNoSpace, LOC(@"UYE_ERROR_NO_SPACE"), nil)];
}

- (void)start:(UYEDownload *)download {
    download.retryTime = 0;
    if ([download hasAllParts]) {
        [self process:download];
        return;
    }
    if ([download hasAddresses]) {
        [self startTransfersOf:download];
        return;
    }

    [self updateFreeSpace];
    if (self.freeSpace > 0 && self.freeSpace < kSpareSpace) {
        [self failWithoutSpace:download]; // Before asking YouTube, which would be for nothing
        return;
    }
    UYEVideoInfo *info = download.info;
    download.info = nil;
    if (info && -info.date.timeIntervalSinceNow < kInfoAge && [info.videoID isEqualToString:download.request.videoID]) {
        [self download:download didResolve:info];
        return;
    }

    NSUInteger run = ++download.run;
    [self change:download to:UYEDownloadStateResolving];
    [UYEVideoResolver resolveVideoID:download.request.videoID isShort:download.request.isShort completion:^(UYEVideoInfo *newInfo, NSError *error) {
        if (download.run != run) return;
        if (newInfo) {
            self.refusals = 0;
            [self download:download didResolve:newInfo];
        } else {
            [self download:download didNotResolve:error];
        }
    }];
}

#pragma mark - Resolving

- (void)download:(UYEDownload *)download didNotResolve:(NSError *)error {
    if (UYEOfflineMode.isOffline) {
        [self download:download retryAfter:0]; // Has to wait then, which isn't its fault
        return;
    }
    BOOL isRefused = error.code == UYEErrorRefused, isConnection = error.code == UYEErrorConnection;
    if (isRefused) {
        // The others wouldn't get anything else at the moment
        self.refusals++;
        self.resolveTime = uptime() + MIN(10 * pow(2, self.refusals - 1), 600);
        UYTDebugWarn(@"[UYEDownloads] YouTube doesn't answer, waiting %.0f s", self.resolveTime - uptime());
    }
    download.attempts++;
    if ((!isRefused && !isConnection) || download.attempts >= (isRefused ? 3 : kMaxNetworkAttempts)) {
        [self fail:download error:error];
        return;
    }
    [self download:download retryAfter:isConnection ? MIN(3 * pow(2, download.attempts - 1), 60) : 0];
}

- (void)download:(UYEDownload *)download didResolve:(UYEVideoInfo *)info {
    UYEDownloadRequest *request = download.request;
    UYEQualityOption *option = [info optionWithID:download.optionID];
    if (!option && download.receivedBytes > 0 && ++download.attempts < 3) {
        // Another client answered, that doesn't know the quality of the parts that are there
        [self download:download retryAfter:5];
        return;
    }
    if (!option) option = [info optionWithID:request.optionID];
    if (option.kind != request.kind) option = nil;
    if (!option) {
        NSInteger height = request.maximumHeight > 0 ? request.maximumHeight : [[NSUserDefaults standardUserDefaults] integerForKey:kUYEDownloadHeight];
        option = [info optionForKind:request.kind maximumHeight:height];
    }
    NSError *error = nil;
    if (!option) {
        [self fail:download error:UYEMakeError(UYEErrorNoFormats, LOC(@"UYE_ERROR_NO_FORMATS"), nil)];
        return;
    }
    if (![self createFolderOf:download error:&error]) {
        [self fail:download error:UYEMakeError(UYEErrorTransfer, LOC(@"UYE_ERROR_TRANSFER"), error)];
        return;
    }

    // The app shows them in the user's language, which YouTube isn't asked for here
    download.title = request.title.length ? request.title : (info.title.length ? info.title : request.videoID);
    download.author = request.author.length ? request.author : info.author;
    download.thumbnailURL = request.thumbnailURL ?: info.thumbnailURL;
    download.shownThumbnailURL = info.thumbnailURL;
    download.channelID = info.channelID;
    download.duration = info.duration;
    download.optionID = option.optionID;
    download.qualityLabel = option.label;
    download.width = option.videoFormat.width;
    download.height = option.videoFormat.height > 0 ? option.videoFormat.height : option.height;
    download.fps = option.fps;
    download.isHDR = option.isHDR;
    download.convertsVideo = option.needsVideoConversion;
    download.convertsAudio = option.needsAudioConversion;
    download.resolveDate = info.date;
    download.clientIndex = (option.videoFormat ?: option.audioFormat).videoDetails.clientIndex;

    NSMutableArray<UYEDownloadStream *> *streams = [NSMutableArray array];
    for (NSNumber *isVideo in @[@YES, @NO]) {
        UYTStreamFormat *format = isVideo.boolValue ? option.videoFormat : option.audioFormat;
        if (!format) continue;
        UYEDownloadStream *stream = [download streamWithVideo:isVideo.boolValue];
        if (![stream isSameAs:format]) {
            if (stream.transfer.receivedBytes > 0) UYTDebugWarn(@"[UYEDownloads] %@: another file than before, starting again with itag %ld", request.videoID, (long)format.itag);
            stream = [[UYEDownloadStream alloc] init];
            stream.isVideo = isVideo.boolValue;
            stream.itag = format.itag;
            stream.length = format.contentLength;
            stream.lastModified = format.lastModified;
            BOOL isWebM = [format.mimeType.lowercaseString containsString:@"webm"];
            stream.fileName = isVideo.boolValue ? (isWebM ? @"video.webm" : @"video.mp4") : (isWebM ? @"audio.webm" : @"audio.m4a");
        }
        stream.url = [NSURL URLWithString:format.url];
        if (!stream.url) {
            [self fail:download error:UYEMakeError(UYEErrorNoFormats, LOC(@"UYE_ERROR_NO_FORMATS"), nil)];
            return;
        }
        [streams addObject:stream];
    }
    NSMutableSet<NSString *> *fileNames = [NSMutableSet setWithArray:[download.streams valueForKey:@"fileName"]];
    [fileNames minusSet:[NSSet setWithArray:[streams valueForKey:@"fileName"]]];
    for (NSString *fileName in fileNames) {
        NSURL *url = [[self folderOf:download.identifier] URLByAppendingPathComponent:fileName];
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        [[NSFileManager defaultManager] removeItemAtURL:[url URLByAppendingPathExtension:@"plist"] error:nil];
    }
    download.streams = streams;
    [download setUpTransfersInFolder:[self folderOf:download.identifier]];
    [download updateBytes];
    download.bytesAtFailure = MIN(download.bytesAtFailure, download.receivedBytes);
    [self didChange:download];
    UYTDebugInfo(@"[UYEDownloads] %@: %@ %@ with itags %@, client %ld, %lld of %lld bytes are there", request.videoID, option.optionID, option.codec,
                 [[streams valueForKey:@"itag"] componentsJoinedByString:@"+"], (long)download.clientIndex, download.receivedBytes, download.expectedBytes);

    if ([download hasAllParts]) [self process:download];
    else [self startTransfersOf:download];
}

#pragma mark - Transferring

- (long long)neededSpaceOf:(UYEDownload *)download {
    long long space = 0;
    for (UYEDownloadStream *stream in download.streams) {
        space += [stream missingSpaceInFolder:[self folderOf:download.identifier]];
        // Of the result. A converted one is there in pieces first.
        space += stream.isVideo && download.convertsVideo ? 2 * [UYEMediaMerger sizeAfterConverting:stream.length] : stream.length;
    }
    return space;
}

- (void)updateFreeSpace {
    double now = uptime();
    if (self.freeSpaceTime > 0 && now - self.freeSpaceTime < 1) return;
    self.freeSpaceTime = now;
    self.freeSpace = [UYEOfflineLibrary freeSpace]; // 0 if unknown
}

- (void)startTransfersOf:(UYEDownload *)download {
    [self updateFreeSpace];
    long long freeSpace = self.freeSpace, needed = [self neededSpaceOf:download] + kSpareSpace, neededByOthers = 0;
    for (UYEDownload *other in self.list) {
        if (other != download && (other.state == UYEDownloadStateDownloading || other.state == UYEDownloadStateProcessing)) neededByOthers += [self neededSpaceOf:other];
    }
    if (freeSpace > 0 && freeSpace < needed) {
        UYTDebugWarn(@"[UYEDownloads] %@ needs %lld bytes, %lld are free", download.request.videoID, needed, freeSpace);
        [self failWithoutSpace:download];
        return;
    }
    if (freeSpace > 0 && freeSpace < needed + neededByOthers) {
        [self download:download retryAfter:15]; // There is more once the others are finished
        return;
    }

    NSUInteger run = ++download.run;
    [self change:download to:UYEDownloadStateDownloading];
    for (UYEDownloadStream *stream in download.streams) {
        if (stream.transfer.isFinished) continue;
        stream.transfer.allowsCellular = [self isCellularAllowedFor:download];
        [stream.transfer startWithURL:stream.url completion:^(NSError *error) {
            if (download.run == run) [self download:download stream:stream didEnd:error];
        }];
    }
    [self loadCoverOf:download];
}

- (void)download:(UYEDownload *)download stream:(UYEDownloadStream *)stream didEnd:(NSError *)error {
    [download updateBytes];
    if (!error) {
        if ([download hasAllParts]) [self process:download];
        return;
    }

    [self stop:download];
    if (download.receivedBytes - download.bytesAtFailure > 1000000) download.attempts = download.networkAttempts = 0;
    download.bytesAtFailure = download.receivedBytes;
    if (UYEOfflineMode.isOffline) {
        [self download:download retryAfter:0]; // Has to wait then, which isn't its fault
        return;
    }
    if (isMissingNetwork(error)) {
        // Known here a bit earlier than in UYEOfflineMode, or this kind of network isn't allowed
        download.networkAttempts++;
        [self download:download retryAfter:MIN(3 * pow(2, download.networkAttempts - 1), 60)];
        return;
    }

    BOOL isTransferError = [error.domain isEqualToString:UYETransferErrorDomain];
    if (isTransferError && error.code == UYETransferErrorDisk) {
        NSInteger number = ((NSError *)error.userInfo[NSUnderlyingErrorKey]).code;
        if (number == ENOSPC || number == EDQUOT) [self failWithoutSpace:download];
        else [self fail:download error:UYEMakeError(UYEErrorTransfer, LOC(@"UYE_ERROR_TRANSFER"), error)];
        return;
    }

    // Everything else may work with new addresses
    for (UYEDownloadStream *other in download.streams) other.url = nil;
    BOOL isRefused = isTransferError && error.code == UYETransferErrorRefused;
    // Old addresses, or those of another network, are refused anyway
    if (isRefused && -download.resolveDate.timeIntervalSinceNow < 120) [UYTDownloadPipeline mediaHostRejectedClient:download.clientIndex];
    if (isTransferError && error.code == UYETransferErrorChanged) stream.lastModified = nil; // Starts again

    download.attempts++;
    UYTDebugWarn(@"[UYEDownloads] %@: attempt %ld ended with %@ %ld", download.request.videoID, (long)download.attempts, error.domain, (long)error.code);
    if (download.attempts >= (isTransferError ? kMaxAttempts : kMaxNetworkAttempts)) {
        if (isRefused) [self fail:download error:UYEMakeError(UYEErrorRefused, LOC(@"UYE_ERROR_REFUSED"), error)];
        else if (isTransferError) [self fail:download error:UYEMakeError(UYEErrorTransfer, LOC(@"UYE_ERROR_TRANSFER"), error)];
        else [self fail:download error:UYEMakeError(UYEErrorConnection, LOC(@"UYE_ERROR_CONNECTION"), error)];
        return;
    }
    [self download:download retryAfter:download.attempts > 1 ? MIN(2 * pow(2, download.attempts - 1), 30) : 0];
}

#pragma mark - Cover

- (void)loadCoverOf:(UYEDownload *)download {
    if (download.isLoadingCover || [[NSFileManager defaultManager] fileExistsAtPath:[self coverURLOf:download].path]) return;

    // Not every video has all of them. The first ones of Shorts are vertical.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    if (download.request.isShort) [names addObjectsFromArray:@[@"oardefault", @"oar2"]];
    [names addObjectsFromArray:@[@"maxresdefault", @"hq720", @"", @"sddefault", @"hqdefault"]];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *name in names) {
        NSURL *url = download.shownThumbnailURL;
        if (name.length) url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/%@.jpg", download.request.videoID, name]];
        if (url) [urls addObject:url];
    }
    download.isLoadingCover = YES;
    [self loadCoverOf:download from:urls];
}

- (void)loadCoverOf:(UYEDownload *)download from:(NSArray<NSURL *> *)urls {
    if (!urls.count || download.isRemoved) {
        [self didLoadCoverOf:download];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:urls.firstObject cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:15];
    request.allowsCellularAccess = [self isCellularAllowedFor:download];
    NSURL *coverURL = [self coverURLOf:download];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        const uint8_t *bytes = data.bytes;
        BOOL isJPEG = data.length > 1000 && bytes[0] == 0xFF && bytes[1] == 0xD8;
        BOOL isFound = isJPEG && [response isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)response).statusCode == 200;
        if (isFound) [data writeToURL:coverURL atomically:YES];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (isFound) [self didLoadCoverOf:download];
            else [self loadCoverOf:download from:[urls subarrayWithRange:NSMakeRange(1, urls.count - 1)]];
        });
    }] resume];
}

- (void)didLoadCoverOf:(UYEDownload *)download {
    download.isLoadingCover = NO;
    if (download.isMerged) [self saveInLibrary:download];
}

static NSData *pictureOfVideo(NSURL *url, NSTimeInterval duration) {
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset assetWithURL:url]];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(1280, 1280);
    CGImageRef image = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(MIN(duration / 10, 30), 600) actualTime:NULL error:nil];
    if (!image) return nil;
    NSData *data = UIImageJPEGRepresentation([UIImage imageWithCGImage:image], 0.85);
    CGImageRelease(image);
    return data;
}

#pragma mark - Processing

- (void)process:(UYEDownload *)download {
    NSURL *folderURL = [self folderOf:download.identifier];
    UYEDownloadStream *video = [download streamWithVideo:YES], *audio = [download streamWithVideo:NO];
    UYEMediaMerger *merger = [[UYEMediaMerger alloc] init];
    merger.videoURL = video ? [folderURL URLByAppendingPathComponent:video.fileName] : nil;
    merger.audioURL = audio ? [folderURL URLByAppendingPathComponent:audio.fileName] : nil;
    merger.outputURL = [folderURL URLByAppendingPathComponent:video ? @"output.mp4" : @"output.m4a"];
    merger.duration = download.duration;
    merger.convertsVideo = download.convertsVideo;
    merger.convertsAudio = download.convertsAudio;
    merger.isHDR = download.isHDR;
    merger.fps = download.fps;

    NSUInteger run = ++download.run;
    download.merger = merger;
    download.progress = 0;
    download.processingCount++;
    [self change:download to:UYEDownloadStateProcessing];
    [self save];
    [self scheduleSoon]; // There is room for the next one
    [merger startWithProgress:^(double progress) {
        if (download.run != run) return;
        download.progress = progress;
        double now = uptime();
        if (now - download.lastProgressTime < 0.3) return;
        download.lastProgressTime = now;
        [self didProgress:download];
    } completion:^(NSError *error) {
        if (download.run != run) return;
        download.merger = nil;
        if (error) {
            [self fail:download error:error];
            return;
        }
        download.progress = 1;
        download.isMerged = YES;
        if (!download.isLoadingCover) {
            [self saveInLibrary:download];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (download.run == run && download.isMerged) [self saveInLibrary:download];
        });
    }];
}

- (void)saveInLibrary:(UYEDownload *)download {
    download.isMerged = NO;
    download.isSaving = YES;
    UYEMediaMetadata *metadata = [[UYEMediaMetadata alloc] init];
    metadata.videoID = download.request.videoID;
    metadata.kind = download.request.kind;
    metadata.title = download.title;
    metadata.author = download.author;
    metadata.channelID = download.channelID;
    metadata.duration = download.duration;
    metadata.width = download.width;
    metadata.height = download.height;
    metadata.fps = download.fps;
    metadata.isShort = download.request.isShort;

    BOOL isVideo = metadata.kind == UYEMediaKindVideo;
    NSURL *fileURL = [[self folderOf:download.identifier] URLByAppendingPathComponent:isVideo ? @"output.mp4" : @"output.m4a"];
    NSURL *coverURL = [self coverURLOf:download];
    NSString *folder = download.request.folder;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *cover = [NSData dataWithContentsOfURL:coverURL];
        if (!cover && isVideo) cover = pictureOfVideo(fileURL, metadata.duration);
        NSError *error = nil;
        UYEOfflineItem *item = [UYEOfflineLibrary addFileAtURL:fileURL metadata:metadata cover:cover folder:folder error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            download.isSaving = NO;
            if (download.isRemoved) return;
            if (item) {
                [self finish:download item:item];
            } else if ([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileWriteOutOfSpaceError) {
                [self failWithoutSpace:download];
            } else {
                [self fail:download error:UYEMakeError(UYEErrorProcessing, LOC(@"UYE_ERROR_PROCESSING"), error)];
            }
        });
    });
}

- (void)finish:(UYEDownload *)download item:(UYEOfflineItem *)item {
    download.run++;
    download.item = item;
    download.state = UYEDownloadStateFinished;
    self.activityFinishedCount++;
    [self removeFromList:@[download]];
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEDownloadDidEnd object:download];
    [self scheduleSoon];
}

#pragma mark - Meanwhile

- (void)tick {
    double now = uptime();
    BOOL isDue = self.resolveTime > 0 && now >= self.resolveTime;
    if (isDue) self.resolveTime = 0;
    for (UYEDownload *download in self.downloads) {
        if (download.retryTime > 0 && now >= download.retryTime) {
            download.retryTime = 0;
            isDue = YES;
        }
        if (download.state != UYEDownloadStateDownloading) continue;
        [download updateBytes];
        [download updateSpeedAt:now];
        [self didProgress:download];
    }
    if (isDue) [self scheduleSoon];
    [self updateBackgroundWork];
}

- (void)updateBackgroundWork {
    double now = uptime();
    BOOL isBusy = NO, isActive = NO, isConverting = NO, hasToRetry = self.resolveTime > 0;
    for (UYEDownload *download in self.list) {
        if (![download isActive]) continue;
        isActive = YES;
        if (![download isWaiting] && !download.merger.isWaitingForForeground) isBusy = YES;
        if (download.retryTime > 0) hasToRetry = YES;
        if (download.state == UYEDownloadStateProcessing && download.convertsVideo) isConverting = YES;
    }
    UYEScreen.staysOn = isConverting; // Which stops when the device is locked

    if (isBusy) self.busyTime = now;
    BOOL staysAwake = isActive && (isBusy || (self.busyTime > 0 && now - self.busyTime < kWaitingTime));
    staysAwake ? [UYEKeepAlive start] : [UYEKeepAlive stop];
    [self updateActivityAt:now];

    BOOL needsTimer = isActive && (staysAwake || hasToRetry || self.activityNumber > 0);
    if (needsTimer && !self.timer) {
        __weak UYEDownloadManager *weakSelf = self;
        self.timer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
            [weakSelf tick];
        }];
        [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    } else if (!needsTimer) {
        [self.timer invalidate];
        self.timer = nil;
    }
}

#pragma mark - Activity

- (void)playlistDidChange {
    if (self.activityNumber > 0) [self scheduleSoon]; // It may be this one's turn again, or its end
}

// Only for what the user asked for. UYEPlaylistDownloader shows its own.
- (void)updateActivityAt:(double)now {
    if ([UYEPlaylistDownloader sharedInstance].isRunning) return;
    if (self.activityNumber > 0 && self.activityNumber != UYEDownloadActivity.number) self.activityNumber = 0; // Replaced by that one

    NSUInteger count = 0;
    double progress = 0;
    BOOL hasManual = NO, isWaitingForForeground = NO;
    UYEDownload *current = nil, *first = nil;
    for (UYEDownload *download in self.list) {
        if (![download isActive]) continue;
        count++;
        if (!first) first = download;
        if (download.request.source == UYEDownloadSourceManual) hasManual = YES;
        if (![download isWaiting] && !current) current = download;
        if (download.merger.isWaitingForForeground) isWaitingForForeground = YES;
        double share = download.convertsVideo ? 0.3 : 0.95; // Converting takes longer than everything before
        progress += download.state == UYEDownloadStateProcessing ? share + (1 - share) * download.progress : share * download.progress;
    }

    if (count == 0) {
        if (self.activityNumber > 0) [UYEDownloadActivity endWithSuccess:self.activityFinishedCount > 0 && !self.hasActivityFailed];
        self.activityNumber = 0;
        return;
    }
    if (self.activityNumber == 0) {
        if (!hasManual || !current || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        [UYEDownloadActivity startWithTitle:LOC(@"UYE_ACTIVITY_TITLE")];
        self.activityNumber = UYEDownloadActivity.number;
        self.activityFinishedCount = 0;
        self.hasActivityFailed = NO;
    } else if (now - self.activityTime < 1) {
        return;
    }
    self.activityTime = now;

    NSString *subtitle = count > 1 ? [NSString stringWithFormat:LOC(@"UYE_ACTIVITY_REMAINING"), (long)count] : (current ?: first).title;
    if (isWaitingForForeground) subtitle = LOC(@"UYE_ACTIVITY_OPEN_APP");
    [UYEDownloadActivity updateWithSubtitle:subtitle progress:(self.activityFinishedCount + progress) / (self.activityFinishedCount + count)];
}

@end
