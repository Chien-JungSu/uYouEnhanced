#import "UYEMediaMerger.h"
#import "UYEOfflineLibrary.h"
#import "UYEVideoResolver.h"
#import "UYTFileSize.h"
#import "UYTLog.h"
#import "UYTMediaKit.h"
#import "uYouPlus.h"
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>

// Videos are converted in pieces, so that not everything is lost when the app has to stop in between
static const NSInteger kPieceSeconds = 30;

static atomic_bool isInBackground;
static atomic_int backgroundCount;

@interface UYEMediaMerger ()
@property (nonatomic, copy) void (^progressHandler)(double progress);
@property (nonatomic, copy) void (^completionHandler)(NSError *error);
@property (atomic) BOOL isCancelled;
@property (atomic, readwrite) BOOL isWaitingForForeground;
@end

@implementation UYEMediaMerger

+ (void)initialize {
    if (self != [UYEMediaMerger class]) return;
    void (^update)(void) = ^{
        atomic_store(&isInBackground, [UIApplication sharedApplication].applicationState == UIApplicationStateBackground);
    };
    if ([NSThread isMainThread]) update();
    else dispatch_async(dispatch_get_main_queue(), update);

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
        atomic_store(&isInBackground, true);
        atomic_fetch_add(&backgroundCount, 1);
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
        atomic_store(&isInBackground, false);
    }];
}

#pragma mark - What is possible

+ (NSArray<NSString *> *)videoEncodersForHDR:(BOOL)isHDR {
    // Only the hardware is fast enough, and only HEVC can keep HDR
    NSArray *encoders = isHDR ? @[@"hevc_videotoolbox"] : @[@"hevc_videotoolbox", @"h264_videotoolbox"];
    return [encoders filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *name, NSDictionary *bindings) {
        return UYTFFHasEncoder(name);
    }]];
}

+ (BOOL)canConvertVideoWithMimeType:(NSString *)mimeType isHDR:(BOOL)isHDR {
    // The AV1 decoder of FFmpeg itself needs a device that could play it anyway
    BOOL isVP9 = [mimeType.lowercaseString containsString:@"vp9"] || [mimeType.lowercaseString containsString:@"vp09"];
    BOOL isAV1 = [mimeType.lowercaseString containsString:@"av01"];
    if (!(isVP9 && UYTFFHasDecoder(@"vp9")) && !(isAV1 && UYTFFHasDecoder(@"libdav1d"))) return NO;
    return [self videoEncodersForHDR:isHDR].count > 0;
}

+ (BOOL)canConvertAudio {
    return UYTFFHasDecoder(@"opus") && UYTFFHasEncoder(@"aac");
}

+ (long long)sizeAfterConverting:(long long)size {
    return size / 10 * 18;
}

+ (NSString *)problemOfFileAtURL:(NSURL *)fileURL expectsVideo:(BOOL)expectsVideo expectsAudio:(BOOL)expectsAudio duration:(NSTimeInterval)duration {
    if (UYTSizeOfFile(fileURL.path) < 1024) return @"empty";

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    NSArray *keys = @[@"tracks", @"duration", @"playable"];
    dispatch_semaphore_t loaded = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:keys completionHandler:^{
        dispatch_semaphore_signal(loaded);
    }];
    if (dispatch_semaphore_wait(loaded, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)) != 0) return @"can't be loaded";
    for (NSString *key in keys) {
        NSError *error = nil;
        if ([asset statusOfValueForKey:key error:&error] != AVKeyValueStatusLoaded) return [NSString stringWithFormat:@"%@: %@", key, error];
    }

    if (!asset.isPlayable) return @"not playable";
    if (expectsVideo && ![asset tracksWithMediaType:AVMediaTypeVideo].count) return @"no video";
    if (expectsAudio && ![asset tracksWithMediaType:AVMediaTypeAudio].count) return @"no sound";
    double seconds = CMTimeGetSeconds(asset.duration);
    if (!(seconds > 0)) return @"no duration";
    if (duration > 0 && seconds < duration * 0.95 - 2) return [NSString stringWithFormat:@"only %.1f of %.1f s", seconds, duration];
    return nil;
}

#pragma mark - Running

- (void)startWithProgress:(void (^)(double))progress completion:(void (^)(NSError *))completion {
    static dispatch_queue_t mergeQueue, convertQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // One after the other, but a merged one doesn't have to wait until another is converted
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        mergeQueue = dispatch_queue_create("uye.merge", attributes);
        convertQueue = dispatch_queue_create("uye.convert", attributes);
    });

    self.progressHandler = progress;
    self.completionHandler = completion;
    dispatch_async(self.convertsVideo ? convertQueue : mergeQueue, ^{
        NSError *error = nil;
        @autoreleasepool {
            if (!self.isCancelled) error = [self run];
        }
        if (self.isCancelled) error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^handler)(NSError *) = self.completionHandler;
            self.completionHandler = nil;
            self.progressHandler = nil;
            if (handler) handler(error);
        });
    });
}

- (void)cancel {
    self.isCancelled = YES;
}

- (void)report:(double)progress {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.progressHandler && !self.isCancelled) self.progressHandler(MIN(MAX(progress, 0), 1));
    });
}

- (BOOL)runFFmpeg:(NSArray<NSString *> *)arguments from:(double)from to:(double)to seconds:(double)seconds {
    return UYTFFRunWhile(arguments, ^BOOL{
        return !self.isCancelled;
    }, ^(double position) {
        if (seconds > 0) [self report:from + (to - from) * MIN(position / seconds, 1)];
    });
}

- (NSError *)run {
    NSDate *date = [NSDate date];
    NSArray<NSURL *> *pieces = nil;
    if (self.convertsVideo) {
        pieces = [self convertVideo];
        if (!pieces) return [self failure];
    } else if (self.videoURL) {
        pieces = @[self.videoURL];
    }

    NSString *problem = [self mergeWithFFmpeg:pieces];
    if (self.isCancelled) return nil;
    if (problem) {
        UYTDebugWarn(@"[UYEMerger] FFmpeg: %@, trying AVFoundation", problem);
        problem = [self mergeWithAVFoundation:pieces];
        if (self.isCancelled) return nil;
    }
    if (problem) {
        UYTDebugErr(@"[UYEMerger] AVFoundation: %@", problem);
        return [self failure];
    }
    UYTDebugInfo(@"[UYEMerger] %@ is ready after %.1f s", self.outputURL.lastPathComponent, -date.timeIntervalSinceNow);
    return nil;
}

- (NSError *)failure {
    [[NSFileManager defaultManager] removeItemAtURL:self.outputURL error:nil];
    if ([UYEOfflineLibrary freeSpace] < 50000000) return UYEMakeError(UYEErrorNoSpace, LOC(@"UYE_ERROR_NO_SPACE"), nil);
    return UYEMakeError(UYEErrorProcessing, LOC(@"UYE_ERROR_PROCESSING"), nil);
}

- (NSString *)problemOfOutput {
    // With both streams or a file with sound, there has to be some
    BOOL expectsAudio = self.audioURL != nil;
    return [UYEMediaMerger problemOfFileAtURL:self.outputURL expectsVideo:self.videoURL != nil expectsAudio:expectsAudio duration:self.duration];
}

#pragma mark - Merging

- (NSString *)mergeWithFFmpeg:(NSArray<NSURL *> *)pieces {
    NSMutableArray<NSString *> *arguments = [NSMutableArray array];
    if (self.convertsVideo) {
        NSURL *listURL = [self.outputURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"pieces.txt"];
        NSMutableString *list = [NSMutableString stringWithString:@"ffconcat version 1.0\n"];
        for (NSURL *piece in pieces) {
            // Without the inpoint, all pieces but the first one would start a bit too early
            [list appendFormat:@"file '%@'\ninpoint 0\n", piece.lastPathComponent];
            if (piece != pieces.lastObject) [list appendFormat:@"duration %ld\n", (long)kPieceSeconds];
        }
        if (![list writeToURL:listURL atomically:YES encoding:NSUTF8StringEncoding error:nil]) return @"can't write the list";
        [arguments addObjectsFromArray:@[@"-f", @"concat", @"-safe", @"0", @"-i", listURL.path]];
    } else if (pieces.count) {
        [arguments addObjectsFromArray:@[@"-i", pieces.firstObject.path]];
    }
    if (self.audioURL) [arguments addObjectsFromArray:@[@"-i", self.audioURL.path]];

    if (pieces.count) [arguments addObjectsFromArray:@[@"-map", @"0:v:0"]];
    if (self.audioURL) [arguments addObjectsFromArray:@[@"-map", pieces.count ? @"1:a:0" : @"0:a:0"]];
    else if (!self.convertsVideo) [arguments addObjectsFromArray:@[@"-map", @"0:a:0?"]];
    [arguments addObjectsFromArray:@[@"-c", @"copy"]];
    if (self.convertsAudio) [arguments addObjectsFromArray:@[@"-c:a", @"aac", @"-b:a", @"160k"]];
    if (self.convertsVideo && [pieces.firstObject.lastPathComponent hasPrefix:@"hevc"]) [arguments addObjectsFromArray:@[@"-tag:v", @"hvc1"]];
    [arguments addObjectsFromArray:@[@"-movflags", @"+faststart", @"-y", self.outputURL.path]];

    if (![self runFFmpeg:arguments from:self.convertsVideo ? 0.95 : 0 to:1 seconds:self.duration]) return @"failed";
    return [self problemOfOutput];
}

- (NSString *)mergeWithAVFoundation:(NSArray<NSURL *> *)pieces {
    [[NSFileManager defaultManager] removeItemAtURL:self.outputURL error:nil];
    AVMutableComposition *composition = [AVMutableComposition composition];
    NSError *error = nil;

    AVMutableCompositionTrack *videoTrack = nil;
    for (NSUInteger i = 0; i < pieces.count; i++) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:pieces[i] options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (!track) return @"no video";
        if (!videoTrack) {
            videoTrack = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
            videoTrack.preferredTransform = track.preferredTransform;
        }
        CMTime start = CMTimeMake((int64_t)i * kPieceSeconds, 1);
        if (![videoTrack insertTimeRange:track.timeRange ofTrack:track atTime:start error:&error]) return error.localizedDescription ?: @"can't add the video";
    }

    NSURL *audioURL = self.audioURL ?: (self.convertsVideo ? nil : self.videoURL);
    if (audioURL) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!track && self.audioURL) return @"no sound";
        if (track) {
            AVMutableCompositionTrack *audioTrack = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (![audioTrack insertTimeRange:track.timeRange ofTrack:track atTime:kCMTimeZero error:&error]) return error.localizedDescription ?: @"can't add the sound";
        }
    }

    BOOL isVideo = pieces.count > 0;
    AVFileType type = isVideo ? AVFileTypeMPEG4 : AVFileTypeAppleM4A;
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetPassthrough];
    if (!isVideo && ![session.supportedFileTypes containsObject:type]) {
        session = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetAppleM4A];
    }
    if (![session.supportedFileTypes containsObject:type]) return @"unsupported";
    session.outputURL = self.outputURL;
    session.outputFileType = type;
    session.shouldOptimizeForNetworkUse = YES;

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [session exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC)) != 0) {
        if (self.isCancelled) [session cancelExport];
        [self report:self.convertsVideo ? 0.95 + 0.05 * session.progress : session.progress];
    }
    if (session.status != AVAssetExportSessionStatusCompleted) return session.error.description ?: @"failed";
    return [self problemOfOutput];
}

#pragma mark - Converting

- (NSArray<NSURL *> *)convertVideo {
    for (NSString *encoder in [UYEMediaMerger videoEncodersForHDR:self.isHDR]) {
        NSArray<NSURL *> *pieces = [self convertVideoWithEncoder:encoder];
        if (pieces || self.isCancelled) return pieces;
        UYTDebugWarn(@"[UYEMerger] Can't convert with %@", encoder);
    }
    return nil;
}

- (NSArray<NSURL *> *)convertVideoWithEncoder:(NSString *)encoder {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    BOOL isHEVC = [encoder hasPrefix:@"hevc"];
    // The last one is longer, so that it is never too short to have a picture
    NSInteger count = MAX((NSInteger)(self.duration / kPieceSeconds), 1);
    double bitrate = self.duration > 0 ? UYTSizeOfFile(self.videoURL.path) * 8 / self.duration : 12000000;
    bitrate = MIN(MAX(bitrate * (isHEVC ? 1.3 : 1.7), 1000000), 80000000);

    NSURL *folderURL = self.outputURL.URLByDeletingLastPathComponent;
    NSURL *unfinishedURL = [folderURL URLByAppendingPathComponent:@"unfinished.mp4"];
    NSMutableArray<NSURL *> *pieces = [NSMutableArray array];
    BOOL hasFailed = NO;

    while ((NSInteger)pieces.count < count) {
        NSInteger index = pieces.count;
        BOOL isLast = index == count - 1;
        double progress = (double)index / count * 0.95;
        [self report:progress];

        NSURL *pieceURL = [folderURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%ld.mp4", isHEVC ? @"hevc" : @"h264", (long)index]];
        if ([fileManager fileExistsAtPath:pieceURL.path]) { // From an earlier attempt
            [pieces addObject:pieceURL];
            continue;
        }

        while (atomic_load(&isInBackground) && !self.isCancelled) {
            self.isWaitingForForeground = YES;
            [NSThread sleepForTimeInterval:0.5];
        }
        self.isWaitingForForeground = NO;
        if (self.isCancelled) return nil;
        int oldBackgroundCount = atomic_load(&backgroundCount);

        NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithArray:@[@"-threads", @"4"]]; // More need a lot of memory for 4K
        if (index > 0) [arguments addObjectsFromArray:@[@"-ss", @(index * kPieceSeconds).stringValue]];
        if (!isLast) [arguments addObjectsFromArray:@[@"-t", @(kPieceSeconds + 1).stringValue]];
        [arguments addObjectsFromArray:@[@"-i", self.videoURL.path, @"-map", @"0:v:0"]];
        // Unlike -t, this never includes the first picture of the next piece
        if (!isLast) [arguments addObjectsFromArray:@[@"-vf", [NSString stringWithFormat:@"trim=end=%ld", (long)kPieceSeconds]]];
        [arguments addObjectsFromArray:@[@"-c:v", encoder, @"-b:v", [NSString stringWithFormat:@"%.0f", bitrate], @"-g", @(MAX(self.fps, 24) * 4).stringValue]];
        if (isHEVC) [arguments addObjectsFromArray:@[@"-profile:v", self.isHDR ? @"main10" : @"main", @"-tag:v", @"hvc1"]];
        [arguments addObjectsFromArray:@[@"-pix_fmt", self.isHDR ? @"p010le" : @"yuv420p", @"-y", unfinishedURL.path]];

        double seconds = isLast ? self.duration - index * kPieceSeconds : kPieceSeconds;
        BOOL isConverted = [self runFFmpeg:arguments from:progress to:(double)(index + 1) / count * 0.95 seconds:seconds] && UYTSizeOfFile(unfinishedURL.path) > 1024;
        if (isConverted && [fileManager moveItemAtURL:unfinishedURL toURL:pieceURL error:nil]) {
            hasFailed = NO;
            [pieces addObject:pieceURL];
            continue;
        }
        [fileManager removeItemAtURL:unfinishedURL error:nil];
        if (self.isCancelled) return nil;

        // The hardware is taken away in the background, so that doesn't count
        if (atomic_load(&isInBackground) || atomic_load(&backgroundCount) != oldBackgroundCount) continue;
        if (hasFailed || index == 0) return nil;
        hasFailed = YES;
    }
    return pieces;
}

@end
