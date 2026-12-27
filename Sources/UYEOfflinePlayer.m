#import "UYEOfflinePlayer.h"
#import <AVKit/AVKit.h>
#import "UYEMediaControl.h"
#import "UYEOfflineMode.h"
#import "UYTLog.h"

NSNotificationName const UYEOfflinePlayerDidChange = @"UYEOfflinePlayerDidChange";
NSNotificationName const UYEOfflinePlayerDidProgress = @"UYEOfflinePlayerDidProgress";

static NSString *const kRepeatKey = @"uyeOfflineRepeat";
static NSString *const kShuffleKey = @"uyeOfflineShuffle";
static NSString *const kOwner = @"player"; // Of the audio session
static const NSTimeInterval kSaveInterval = 5;
static const NSTimeInterval kMinimumPosition = 5; // Before that, or that close to the end, a video starts again
static const NSTimeInterval kEndMargin = 10;
static const NSTimeInterval kErrorDelay = 2; // So that it can be read
static const void *kPlayerContext = &kPlayerContext;
static const void *kPictureContext = &kPictureContext;

// Can be read on any thread, for the hooks of the app's player
static _Atomic BOOL isPlayerActive;
static _Atomic BOOL isPlayerPlaying;

@interface UYEVideoView : UIView
@property (nonatomic, readonly) AVPlayerLayer *playerLayer;
@end

@implementation UYEVideoView

+ (Class)layerClass {
    return [AVPlayerLayer class];
}

- (AVPlayerLayer *)playerLayer {
    return (AVPlayerLayer *)self.layer;
}

@end

static NSUInteger indexOfPath(NSArray<UYEOfflineItem *> *items, NSString *path) {
    if (!path) return NSNotFound;
    return [items indexOfObjectPassingTest:^BOOL(UYEOfflineItem *item, NSUInteger index, BOOL *stop) {
        return [item.path isEqualToString:path];
    }];
}

@interface UYEOfflinePlayer () <AVPictureInPictureControllerDelegate>
@property (nonatomic, strong) AVPlayer *player; // Only made when something is played
@property (nonatomic, strong) id timeObserver;
@property (nonatomic, strong) UYEVideoView *playerView;
@property (nonatomic, strong, readwrite) UYEOfflineItem *currentItem;
@property (nonatomic, strong) NSMutableArray<UYEOfflineItem *> *items; // In playing order
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *unshuffledItems;
@property (nonatomic, strong) MPMediaItemArtwork *artwork;
@property (nonatomic, strong, readwrite) NSError *error;
@property (nonatomic) NSUInteger failuresInARow;
@property (nonatomic) BOOL shouldResume; // After a phone call
@property (nonatomic) BOOL isInBackground;

@property (nonatomic) NSTimeInterval startTime; // A file can't seek until it is loaded, it doesn't play before
@property (nonatomic) NSTimeInterval seekTime; // Until it is there, otherwise -1
@property (nonatomic) NSUInteger seekCount;
@property (nonatomic) BOOL isScrubbing;
@property (nonatomic) BOOL isShowingScrubTime; // One picture at a time
@property (nonatomic) NSTimeInterval scrubTime;
@property (nonatomic) NSTimeInterval savedTime;

@property (nonatomic, strong) AVPictureInPictureController *pictureController;
@property (nonatomic) BOOL isPictureStarting;
@property (nonatomic, readwrite) BOOL isPictureInPictureActive;
@end

@implementation UYEOfflinePlayer
@synthesize rate = _rate;

+ (instancetype)sharedInstance {
    static UYEOfflinePlayer *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

+ (BOOL)appShouldPlay:(BOOL)isMuted {
    if (!isPlayerActive || isMuted) return YES;
    // The state of the connection is only known on the main thread
    BOOL isOffline = NSThread.isMainThread ? UYEOfflineMode.isOffline : UYEOfflineMode.isOn;
    if (isOffline && isPlayerPlaying) return NO;

    if (NSThread.isMainThread) {
        [[self sharedInstance] deactivate];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self sharedInstance] deactivate];
        });
    }
    return YES;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _items = [NSMutableArray array];
    _rate = 1;
    _seekTime = -1;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(didFinishItem:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
    [center addObserver:self selector:@selector(didFailItem:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
    [center addObserver:self selector:@selector(didJump:) name:AVPlayerItemTimeJumpedNotification object:nil];
    [center addObserver:self selector:@selector(didChangeRate:) name:AVPlayerRateDidChangeNotification object:nil];
    [center addObserver:self selector:@selector(didInterrupt:) name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(didChangeRoute:) name:AVAudioSessionRouteChangeNotification object:nil];
    [center addObserver:self selector:@selector(didResetMediaServices) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [center addObserver:self selector:@selector(didEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(willEnterForeground) name:UIApplicationWillEnterForegroundNotification object:nil];
    [center addObserver:self selector:@selector(savePosition) name:UIApplicationWillTerminateNotification object:nil];
    [center addObserver:self selector:@selector(libraryDidChange) name:UYEOfflineLibraryDidChange object:nil];
    return self;
}

#pragma mark - State

- (BOOL)isActive {
    return isPlayerActive && self.currentItem;
}

- (BOOL)isPlaying {
    return isPlayerPlaying;
}

- (NSArray<UYEOfflineItem *> *)queue {
    return [self.items copy];
}

- (BOOL)isLoaded {
    return self.player.currentItem.status == AVPlayerItemStatusReadyToPlay;
}

- (NSTimeInterval)currentTime {
    if (self.isScrubbing) return self.scrubTime;
    if (self.startTime > 0) return self.startTime;
    if (self.seekTime >= 0) return self.seekTime;
    NSTimeInterval time = self.player ? CMTimeGetSeconds(self.player.currentTime) : 0;
    return isfinite(time) && time > 0 ? time : 0;
}

- (NSTimeInterval)duration {
    NSTimeInterval duration = self.isLoaded ? CMTimeGetSeconds(self.player.currentItem.duration) : 0;
    if (!isfinite(duration) || duration <= 0) duration = self.currentItem.metadata.duration;
    return isfinite(duration) && duration > 0 ? duration : 0;
}

- (CGSize)videoSize {
    if (!self.currentItem.isVideo) return CGSizeZero;
    CGSize size = self.isLoaded ? self.player.currentItem.presentationSize : CGSizeZero;
    if (size.width > 0 && size.height > 0) return size;
    UYEMediaMetadata *metadata = self.currentItem.metadata;
    return metadata.width > 0 && metadata.height > 0 ? CGSizeMake(metadata.width, metadata.height) : CGSizeZero;
}

- (BOOL)isPlayingExternally {
    return self.currentItem.isVideo && self.player.isExternalPlaybackActive;
}

- (void)didChange {
    [self updateNowPlayingInfo];
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEOfflinePlayerDidChange object:self];
}

- (void)didProgress {
    if (self.isPlaying && self.isLoaded && self.currentTime > 0) self.failuresInARow = 0;
    if (self.isPlaying && fabs(self.currentTime - self.savedTime) >= kSaveInterval) [self savePosition];
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEOfflinePlayerDidProgress object:self];
}

// Only for videos, music starts from the beginning
- (void)savePosition {
    if (!self.isActive || !self.currentItem.isVideo || !self.isLoaded || self.startTime > 0) return;
    NSTimeInterval time = self.currentTime;
    self.savedTime = time;
    BOOL isWorthIt = time > kMinimumPosition && time < self.duration - kEndMargin;
    self.currentItem.lastPosition = isWorthIt ? time : 0;
}

#pragma mark - Queue

- (NSUInteger)currentIndex {
    return indexOfPath(self.items, self.currentItem.path);
}

- (void)playItem:(UYEOfflineItem *)item inItems:(NSArray<UYEOfflineItem *> *)items {
    if (!item) return;
    NSUInteger index = indexOfPath(items, item.path);
    if (index == NSNotFound) {
        items = @[item];
        index = 0;
    }

    // Goes on if it is the one that is playing already, only what comes next is new
    BOOL isCurrent = self.isActive && !self.error && [item.path isEqualToString:self.currentItem.path];
    if (!isCurrent) [self savePosition];
    self.unshuffledItems = items;
    self.items = [items mutableCopy];
    self.currentItem = items[index];
    if (self.isShuffled) [self shuffle];
    self.failuresInARow = 0;
    if (!isCurrent) [self loadCurrentItem];
    [self play];
}

- (void)playQueueIndex:(NSUInteger)index {
    if (index >= self.items.count) return;
    [self savePosition];
    self.currentItem = self.items[index];
    [self loadCurrentItem];
    [self play];
}

- (void)moveItemFromIndex:(NSUInteger)from toIndex:(NSUInteger)to {
    if (from >= self.items.count || to >= self.items.count || from == to) return;
    UYEOfflineItem *item = self.items[from];
    [self.items removeObjectAtIndex:from];
    [self.items insertObject:item atIndex:to];
    if (!self.isShuffled) self.unshuffledItems = self.items;
    [self didChange];
}

// The current item comes first, followed by all others in random order
- (void)shuffle {
    NSUInteger index = [self currentIndex];
    if (index == NSNotFound) return;
    UYEOfflineItem *item = self.items[index];
    [self.items removeObjectAtIndex:index];
    for (NSUInteger i = self.items.count; i > 1; i--) {
        [self.items exchangeObjectAtIndex:i - 1 withObjectAtIndex:arc4random_uniform((uint32_t)i)];
    }
    [self.items insertObject:item atIndex:0];
}

- (BOOL)isShuffled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kShuffleKey];
}

- (void)setIsShuffled:(BOOL)isShuffled {
    if (self.isShuffled == isShuffled) return;
    [[NSUserDefaults standardUserDefaults] setBool:isShuffled forKey:kShuffleKey];
    if (isShuffled) {
        [self shuffle];
    } else if (self.unshuffledItems) {
        self.items = [self.unshuffledItems mutableCopy];
    }
    [self didChange];
}

- (UYERepeatMode)repeatMode {
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:kRepeatKey];
    return mode >= UYERepeatModeOff && mode <= UYERepeatModeOne ? mode : UYERepeatModeOff;
}

- (void)setRepeatMode:(UYERepeatMode)repeatMode {
    [[NSUserDefaults standardUserDefaults] setInteger:repeatMode forKey:kRepeatKey];
    [self didChange];
}

- (UYEOfflineItem *)nextItem {
    NSUInteger index = [self currentIndex];
    return index == NSNotFound ? nil : self.items[(index + 1) % self.items.count];
}

- (UYEOfflineItem *)previousItem {
    NSUInteger index = [self currentIndex];
    return index == NSNotFound || index == 0 ? nil : self.items[index - 1];
}

#pragma mark - Changes of the library

// The same items, but where they are now. Those that the block returns nil for are removed.
- (void)replaceItems:(UYEOfflineItem *(^)(UYEOfflineItem *item))replacement {
    NSArray<UYEOfflineItem *> *(^replaced)(NSArray<UYEOfflineItem *> *) = ^(NSArray<UYEOfflineItem *> *items) {
        NSMutableArray<UYEOfflineItem *> *newItems = [NSMutableArray array];
        for (UYEOfflineItem *item in items) {
            UYEOfflineItem *newItem = replacement(item);
            if (newItem) [newItems addObject:newItem];
        }
        return newItems;
    };
    self.items = [replaced(self.items) mutableCopy];
    if (self.unshuffledItems) self.unshuffledItems = replaced(self.unshuffledItems);
}

- (void)didMovePaths:(NSDictionary<NSString *, NSString *> *)paths {
    if (paths.count == 0 || !self.currentItem) return;
    NSString *oldPath = self.currentItem.path;
    NSTimeInterval time = self.currentTime;
    [self replaceItems:^UYEOfflineItem *(UYEOfflineItem *item) {
        return paths[item.path] ? [UYEOfflineLibrary itemAtPath:paths[item.path]] ?: item : item;
    }];

    NSString *newPath = paths[oldPath];
    if (newPath) {
        // The player would keep reading the old file
        self.currentItem = [UYEOfflineLibrary itemAtPath:newPath] ?: self.currentItem;
        [self loadCurrentItemAtTime:time];
        [self startPlayer];
    }
    [self didChange];
}

- (void)didRemovePaths:(NSSet<NSString *> *)paths {
    if (paths.count == 0 || !self.currentItem) return;
    BOOL isCurrent = [paths containsObject:self.currentItem.path];
    NSUInteger index = 0; // Number of kept items before the current one
    for (UYEOfflineItem *item in self.items) {
        if ([item.path isEqualToString:self.currentItem.path]) break;
        if (![paths containsObject:item.path]) index++;
    }
    [self replaceItems:^UYEOfflineItem *(UYEOfflineItem *item) {
        return [paths containsObject:item.path] ? nil : item;
    }];

    if (isCurrent) {
        // Without saving the position of something that is gone
        BOOL wasPlaying = self.isPlaying;
        self.currentItem = self.items.count > 0 ? self.items[index % self.items.count] : nil;
        if (!self.currentItem) {
            [self deactivate];
            return;
        }
        [self loadCurrentItem];
        if (wasPlaying) [self startPlayer];
    }
    [self didChange];
}

// Files that the user removed with the Files app, and new titles or covers
- (void)libraryDidChange {
    if (!self.currentItem) return;
    NSMutableDictionary<NSString *, UYEOfflineItem *> *knownItems = [NSMutableDictionary dictionary];
    for (UYEOfflineItem *item in [UYEOfflineLibrary itemsInFolder:nil]) knownItems[item.path] = item;

    NSMutableSet<NSString *> *missingPaths = [NSMutableSet set];
    for (UYEOfflineItem *item in self.items) {
        if (!knownItems[item.path]) [missingPaths addObject:item.path];
    }
    [self didRemovePaths:missingPaths];
    if (!self.currentItem) return;

    UYEOfflineItem *currentItem = knownItems[self.currentItem.path];
    [self replaceItems:^UYEOfflineItem *(UYEOfflineItem *item) {
        return knownItems[item.path];
    }];
    if (!currentItem || currentItem == self.currentItem) return;
    self.currentItem = currentItem;
    [self loadArtwork];
    [self didChange];
}

#pragma mark - Player

- (void)setUpPlayer {
    if (self.player) return;
    AVPlayer *player = [[AVPlayer alloc] init];
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone; // What comes next is decided in didFinishItem
    player.audiovisualBackgroundPlaybackPolicy = AVPlayerAudiovisualBackgroundPlaybackPolicyContinuesIfPossible;
    self.player = player;

    __weak UYEOfflinePlayer *weakSelf = self;
    self.timeObserver = [player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.5, 600) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
        [weakSelf didProgress];
    }];
    for (NSString *keyPath in self.observedKeyPaths) [player addObserver:self forKeyPath:keyPath options:0 context:(void *)kPlayerContext];
    [self updateLayer];
}

- (NSArray<NSString *> *)observedKeyPaths {
    return @[@"currentItem.status", @"currentItem.presentationSize", @"externalPlaybackActive"];
}

- (void)removePlayer {
    if (!self.player) return;
    [self.player pause];
    if (self.timeObserver) [self.player removeTimeObserver:self.timeObserver];
    for (NSString *keyPath in self.observedKeyPaths) [self.player removeObserver:self forKeyPath:keyPath context:(void *)kPlayerContext];
    self.timeObserver = nil;
    self.player = nil;

    if (self.pictureController) {
        [self.pictureController removeObserver:self forKeyPath:@"pictureInPicturePossible" context:(void *)kPictureContext];
        self.pictureController.delegate = nil;
        self.pictureController = nil;
    }
    self.isPictureStarting = NO;
    self.isPictureInPictureActive = NO;
    [self updateLayer];
}

// Where it was left, if it is a video
- (void)loadCurrentItem {
    NSTimeInterval position = self.currentItem.isVideo ? self.currentItem.lastPosition : 0;
    NSTimeInterval duration = self.currentItem.metadata.duration;
    BOOL isNearEnd = duration > 0 && position > duration - kEndMargin;
    [self loadCurrentItemAtTime:position > kMinimumPosition && !isNearEnd ? position : 0];
}

- (void)loadCurrentItemAtTime:(NSTimeInterval)time {
    [self setUpPlayer];
    UYEOfflineItem *item = self.currentItem;
    self.error = nil;
    self.isScrubbing = NO;
    self.isShowingScrubTime = NO;
    self.seekTime = -1;
    self.seekCount++;
    self.savedTime = time;
    self.startTime = time;
    if (time > 0) [self.player pause]; // Until it is there, see didUpdateItem
    [self.player replaceCurrentItemWithPlayerItem:[AVPlayerItem playerItemWithURL:item.mediaURL]];
    [self loadArtwork];

    if (!item.isVideo) {
        [self stopPictureInPicture];
    } else if (!self.pictureController && [AVPictureInPictureController isPictureInPictureSupported]) {
        [self setUpPictureInPicture];
    }
}

- (void)loadArtwork {
    UIImage *cover = [self.currentItem loadCover];
    self.artwork = nil;
    if (cover.size.width <= 0 || cover.size.height <= 0) return;
    self.artwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:cover.size requestHandler:^UIImage *(CGSize size) {
        return cover;
    }];
}

- (void)play {
    if (!self.currentItem) return;

    // First, so that pausing the app's player doesn't deactivate the session
    [UYEMediaControl takeSessionForOwner:kOwner options:0];
    if (!isPlayerActive) {
        isPlayerActive = YES;
        [UYEAppPlayer pause];

        __weak UYEOfflinePlayer *weakSelf = self;
        [UYEMediaControl takeRemoteCommands:@{
            @"playCommand": ^(MPRemoteCommandEvent *event) { [weakSelf play]; },
            @"pauseCommand": ^(MPRemoteCommandEvent *event) { [weakSelf pause]; },
            @"togglePlayPauseCommand": ^(MPRemoteCommandEvent *event) { [weakSelf togglePlaying]; },
            @"nextTrackCommand": ^(MPRemoteCommandEvent *event) { [weakSelf playNext]; },
            @"previousTrackCommand": ^(MPRemoteCommandEvent *event) { [weakSelf playPrevious]; },
            @"changePlaybackPositionCommand": ^(MPRemoteCommandEvent *event) {
                [weakSelf seekToTime:((MPChangePlaybackPositionCommandEvent *)event).positionTime];
            }
        }];
    }

    if (self.error) [self loadCurrentItem]; // Tries it again
    self.shouldResume = NO;
    isPlayerPlaying = YES;
    [self startPlayer];
    [self didChange];
}

// Not while it is meant to go on from somewhere else, or while the slider is moved
- (void)startPlayer {
    if (!self.isPlaying || self.startTime > 0 || self.isScrubbing) return;
    if (@available(iOS 16.0, *)) self.player.defaultRate = self.rate; // For the button of Picture in Picture
    self.player.rate = self.rate;
}

- (void)pause {
    self.shouldResume = NO;
    isPlayerPlaying = NO;
    [self.player pause];
    [self savePosition];
    [self didChange];
}

- (void)togglePlaying {
    self.isPlaying ? [self pause] : [self play];
}

- (void)setRate:(float)rate {
    if (rate <= 0 || rate == _rate) return;
    _rate = rate;
    [self startPlayer];
    [self didChange];
}

- (void)deactivate {
    if (!isPlayerActive) return;
    [self savePosition];
    isPlayerActive = NO;
    isPlayerPlaying = NO;
    self.shouldResume = NO;
    self.isScrubbing = NO;
    [self.player pause];
    [self stopPictureInPicture];
    [self.player replaceCurrentItemWithPlayerItem:nil];

    self.currentItem = nil;
    self.items = [NSMutableArray array];
    self.unshuffledItems = nil;
    self.artwork = nil;
    self.error = nil;
    self.startTime = 0;
    self.seekTime = -1;
    [UYEMediaControl returnRemoteCommands];
    [UYEMediaControl returnSessionOfOwner:kOwner];
    [self didChange];
}

- (void)playNext {
    [self advanceAutomatically:NO];
}

- (void)advanceAutomatically:(BOOL)isAutomatic {
    NSUInteger index = [self currentIndex];
    if (index == NSNotFound) return;

    if (index + 1 < self.items.count) {
        [self playQueueIndex:index + 1];
    } else if (!isAutomatic || self.repeatMode == UYERepeatModeAll) {
        [self playQueueIndex:0];
    } else {
        [self pause];
        [self seekToTime:0];
    }
}

- (void)playPrevious {
    if (self.currentTime > 3) {
        [self seekToTime:0];
    } else {
        [self playPreviousItem];
    }
}

- (void)playPreviousItem {
    NSUInteger index = [self currentIndex];
    if (index == NSNotFound) return;
    if (index == 0) {
        [self seekToTime:0];
    } else {
        [self playQueueIndex:index - 1];
    }
}

#pragma mark - Seeking

- (NSTimeInterval)validTime:(NSTimeInterval)time {
    if (!isfinite(time)) return 0;
    // It might never finish from the very end
    if (self.duration > 0) time = MIN(time, self.duration - 0.3);
    return MAX(0, time);
}

- (void)seekToTime:(NSTimeInterval)time {
    if (!self.currentItem) return;
    time = [self validTime:time];
    self.isScrubbing = NO;
    if (!self.isLoaded) {
        self.startTime = time; // See didUpdateItem
        [self startPlayer];
        [self didProgress];
        return;
    }

    NSUInteger count = ++self.seekCount;
    self.startTime = 0;
    self.seekTime = time;
    [self.player seekToTime:CMTimeMakeWithSeconds(time, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (count != self.seekCount) return;
            self.seekTime = -1;
            [self updateNowPlayingInfo];
            [self didProgress];
        });
    }];
    [self startPlayer];
    [self didProgress];
}

- (void)skipBy:(NSTimeInterval)seconds {
    [self seekToTime:self.currentTime + seconds];
}

- (void)scrubToTime:(NSTimeInterval)time {
    if (!self.currentItem) return;
    self.isScrubbing = YES;
    self.scrubTime = [self validTime:time];
    [self.player pause];
    [self showScrubTime];
}

// The next picture is only asked for when the last one is there, otherwise none would ever be
- (void)showScrubTime {
    if (self.isShowingScrubTime || !self.isLoaded) return;
    self.isShowingScrubTime = YES;
    NSTimeInterval time = self.scrubTime;
    CMTime tolerance = CMTimeMakeWithSeconds(0.25, 600);
    [self.player seekToTime:CMTimeMakeWithSeconds(time, 600) toleranceBefore:tolerance toleranceAfter:tolerance completionHandler:^(BOOL finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isShowingScrubTime = NO;
            if (self.isScrubbing && fabs(self.scrubTime - time) > 0.05) [self showScrubTime];
        });
    }];
}

#pragma mark - Events

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == kPlayerContext) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (object == self.player) [self didUpdateItem];
        });
    } else if (context == kPictureContext) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.currentItem) [self didChange];
        });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

// It is loaded, or can't be
- (void)didUpdateItem {
    AVPlayerItem *item = self.player.currentItem;
    if (!item || !self.currentItem) return;
    if (item.status == AVPlayerItemStatusFailed) {
        [self didFailWithError:item.error];
        return;
    }

    if (self.isLoaded && self.startTime > 0) {
        [self seekToTime:self.startTime]; // Starts it as well
    } else if (self.isLoaded && self.isScrubbing) {
        [self showScrubTime];
    }
    [self didChange];
}

- (void)didFinishItem:(NSNotification *)notification {
    AVPlayerItem *item = notification.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isActive || item != self.player.currentItem || self.isScrubbing) return;
        self.currentItem.lastPosition = 0;
        if (self.repeatMode == UYERepeatModeOne) {
            [self seekToTime:0];
        } else {
            [self advanceAutomatically:YES];
        }
    });
}

- (void)didFailItem:(NSNotification *)notification {
    AVPlayerItem *item = notification.object;
    NSError *error = notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (item == self.player.currentItem) [self didFailWithError:error];
    });
}

- (void)didFailWithError:(NSError *)error {
    if (self.error || !self.currentItem) return;
    self.error = error ?: [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorUnknown userInfo:nil];
    UYTDebugWarn(@"[UYEPlayer] can't play a %@ file: %@ %ld", self.currentItem.path.pathExtension, self.error.domain, (long)self.error.code);
    self.failuresInARow++;
    if (!self.isPlaying || self.failuresInARow >= self.items.count) {
        [self pause];
        return;
    }
    [self didChange];

    // The next one. In the background right away, the app would be suspended without sound.
    AVPlayerItem *item = self.player.currentItem;
    NSTimeInterval delay = self.isInBackground ? 0 : kErrorDelay;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (item == self.player.currentItem && self.error && self.isPlaying) [self advanceAutomatically:YES];
    });
}

// Also with the buttons of Picture in Picture
- (void)didJump:(NSNotification *)notification {
    AVPlayerItem *item = notification.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (item == self.player.currentItem) [self updateNowPlayingInfo];
    });
}

// Picture in Picture and other devices start and stop the player without asking
- (void)didChangeRate:(NSNotification *)notification {
    AVPlayer *player = notification.object;
    NSString *reason = notification.userInfo[AVPlayerRateDidChangeReasonKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (player != self.player || !self.isActive || self.error) return;
        BOOL isWaiting = self.startTime > 0 || self.isScrubbing;
        if (player.rate > 0) {
            if (!self.isPlaying) [self play];
        } else if (self.isPlaying && !isWaiting) {
            if ([reason isEqualToString:AVPlayerRateDidChangeReasonAppBackgrounded]) {
                self.playerView.playerLayer.player = nil;
                [self startPlayer];
                return;
            }
            [self pause];
            self.shouldResume = [reason isEqualToString:AVPlayerRateDidChangeReasonAudioSessionInterrupted];
        }
    });
}

- (void)didInterrupt:(NSNotification *)notification {
    NSUInteger type = [notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    NSUInteger options = [notification.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
    NSNumber *reason = notification.userInfo[AVAudioSessionInterruptionReasonKey];
    // Something that happened while the app was suspended, nothing was playing then
    if (reason && reason.unsignedIntegerValue == AVAudioSessionInterruptionReasonAppWasSuspended) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isActive) return;
        if (type == AVAudioSessionInterruptionTypeBegan) {
            BOOL shouldResume = self.isPlaying || self.shouldResume;
            [self pause];
            self.shouldResume = shouldResume;
        } else if (self.shouldResume && (options & AVAudioSessionInterruptionOptionShouldResume)) {
            [self play];
        }
    });
}

// Unplugged headphones
- (void)didChangeRoute:(NSNotification *)notification {
    if ([notification.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue] != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isActive && self.isPlaying) [self pause];
    });
}

// Players from before don't work anymore
- (void)didResetMediaServices {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.player) return;
        UYTDebugWarn(@"[UYEPlayer] media services were reset");
        NSTimeInterval time = self.currentTime;
        [self removePlayer];
        if (!self.currentItem) return;
        [self loadCurrentItemAtTime:time];
        if (self.isPlaying) {
            [self play];
        } else {
            [self didChange];
        }
    });
}

#pragma mark - Background

- (UIView *)videoView {
    return self.playerView;
}

- (UYEVideoView *)playerView {
    if (!_playerView) {
        _playerView = [[UYEVideoView alloc] init];
        _playerView.backgroundColor = [UIColor blackColor];
        _playerView.userInteractionEnabled = NO;
        _playerView.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    }
    return _playerView;
}

// iOS stops a player with a visible layer in the background, unless it is in Picture in Picture
- (void)updateLayer {
    BOOL isNeeded = !self.isInBackground || self.isPictureStarting || self.isPictureInPictureActive;
    AVPlayer *player = isNeeded ? self.player : nil;
    if (self.playerView.playerLayer.player != player) self.playerView.playerLayer.player = player;
}

- (void)didEnterBackground {
    self.isInBackground = YES;
    if (!self.isActive) return;
    [self savePosition];
    [self updateNowPlayingInfo]; // What was set in the foreground may have been ignored, see uYouPlusPatches.xm
    if (self.startsPictureInPicture && self.isPlaying && self.isPictureInPicturePossible) {
        // Starts by itself around now
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [self updateLayer];
        });
    } else {
        [self updateLayer];
    }
}

- (void)willEnterForeground {
    self.isInBackground = NO;
    [self updateLayer];
    if (UYEOfflinePlayerPage.isVisible) [self stopPictureInPicture]; // The video goes on there
}

- (void)updateNowPlayingInfo {
    if (!self.isActive) return;
    NSMutableDictionary<NSString *, id> *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = self.currentItem.title;
    info[MPMediaItemPropertyArtist] = self.currentItem.author;
    info[MPMediaItemPropertyArtwork] = self.artwork;
    info[MPNowPlayingInfoPropertyMediaType] = @(self.currentItem.isVideo ? MPNowPlayingInfoMediaTypeVideo : MPNowPlayingInfoMediaTypeAudio);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(self.currentTime);
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @(self.rate);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(self.isPlaying ? self.rate : 0);
    if (self.duration > 0) info[MPMediaItemPropertyPlaybackDuration] = @(self.duration);
    [UYEMediaControl setNowPlayingInfo:info];
}

#pragma mark - Picture in Picture

- (void)setUpPictureInPicture {
    AVPictureInPictureController *controller = [[AVPictureInPictureController alloc] initWithPlayerLayer:self.playerView.playerLayer];
    if (!controller) return;
    controller.delegate = self;
    controller.canStartPictureInPictureAutomaticallyFromInline = self.startsPictureInPicture;
    [controller addObserver:self forKeyPath:@"pictureInPicturePossible" options:0 context:(void *)kPictureContext];
    self.pictureController = controller;
}

- (BOOL)isPictureInPicturePossible {
    return self.currentItem.isVideo && self.pictureController.isPictureInPicturePossible;
}

- (void)setStartsPictureInPicture:(BOOL)startsPictureInPicture {
    _startsPictureInPicture = startsPictureInPicture;
    self.pictureController.canStartPictureInPictureAutomaticallyFromInline = startsPictureInPicture;
}

- (void)startPictureInPicture {
    if (self.isPictureInPicturePossible && !self.isPictureInPictureActive) [self.pictureController startPictureInPicture];
}

- (void)stopPictureInPicture {
    if (self.isPictureInPictureActive || self.isPictureStarting) [self.pictureController stopPictureInPicture];
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.isPictureStarting = YES;
    [self updateLayer];
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.isPictureStarting = NO;
    self.isPictureInPictureActive = YES;
    [self didChange];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller failedToStartPictureInPictureWithError:(NSError *)error {
    UYTDebugWarn(@"[UYEPlayer] Picture in Picture failed: %@ %ld", error.domain, (long)error.code);
    self.isPictureStarting = NO;
    self.isPictureInPictureActive = NO;
    [self updateLayer];
    [self didChange];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))completionHandler {
    if (self.isActive) {
        [UYEOfflinePlayerPage restoreWithCompletion:completionHandler];
    } else {
        completionHandler(NO);
    }
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    self.isPictureStarting = NO;
    self.isPictureInPictureActive = NO;
    [self updateLayer];
    [self didChange];
}

@end
