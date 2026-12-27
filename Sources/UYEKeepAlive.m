#import "UYEKeepAlive.h"
#import "UYEMediaControl.h"
#import "UYTLog.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>

#pragma mark - Silence

static NSString *const kOwner = @"UYEKeepAlive";

static BOOL isStarted;
static AVAudioPlayer *silencePlayer;
static NSTimer *watchdog; // Only while it plays
static UIBackgroundTaskIdentifier backgroundTask;

// One second of 16 bit mono samples at 8 kHz, all zero
static NSData *silentWAV(void) {
    const uint32_t sampleRate = 8000, dataSize = sampleRate * 2;
    struct __attribute__((packed)) {
        char riff[4]; uint32_t riffSize; char wave[4];
        char fmt[4]; uint32_t fmtSize; uint16_t format, channels; uint32_t rate, byteRate; uint16_t blockAlign, bits;
        char data[4]; uint32_t dataSize;
    } header = {
        {'R', 'I', 'F', 'F'}, 36 + dataSize, {'W', 'A', 'V', 'E'},
        {'f', 'm', 't', ' '}, 16, 1, 1, sampleRate, sampleRate * 2, 2, 16,
        {'d', 'a', 't', 'a'}, dataSize
    };

    NSMutableData *wav = [NSMutableData dataWithBytes:&header length:sizeof(header)];
    [wav increaseLengthBy:dataSize];
    return wav;
}

@implementation UYEKeepAlive

+ (void)initialize {
    if (self == [UYEKeepAlive class]) backgroundTask = UIBackgroundTaskInvalid;
}

// An open app doesn't need it, so the audio session isn't touched before the app is left
+ (void)start {
    if (isStarted) return;
    isStarted = YES;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    // The first one still counts as open, which is the best moment to start playing. The second one is for downloads
    // that start in between.
    [center addObserver:self selector:@selector(willLeave) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(willLeave) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(rest) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(didInterrupt:) name:AVAudioSessionInterruptionNotification object:nil];
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) [self willLeave];
}

+ (void)stop {
    if (!isStarted) return;
    isStarted = NO;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self rest];
}

+ (void)willLeave {
    // Half a minute without any sound, in case it can't be played
    if (backgroundTask == UIBackgroundTaskInvalid) {
        backgroundTask = [[UIApplication sharedApplication] beginBackgroundTaskWithName:kOwner expirationHandler:^{
            [self endBackgroundTask];
        }];
    }
    [self play];
}

+ (void)rest {
    [watchdog invalidate];
    watchdog = nil;
    [silencePlayer stop];
    [UYEMediaControl returnSessionOfOwner:kOwner];
    [self endBackgroundTask];
}

+ (void)endBackgroundTask {
    if (backgroundTask == UIBackgroundTaskInvalid) return;
    [[UIApplication sharedApplication] endBackgroundTask:backgroundTask];
    backgroundTask = UIBackgroundTaskInvalid;
}

+ (void)play {
    if (!silencePlayer) {
        silencePlayer = [[AVAudioPlayer alloc] initWithData:silentWAV() error:nil];
        silencePlayer.numberOfLoops = -1;
    }
    [UYEMediaControl takeSessionForOwner:kOwner options:AVAudioSessionCategoryOptionMixWithOthers];
    BOOL isPlaying = [silencePlayer play];
    if (watchdog) return;

    if (!isPlaying) UYTDebugWarn(@"[UYEKeepAlive] iOS doesn't let the app play in the background");
    // Phone calls and media service resets stop it
    watchdog = [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer) {
        if (!silencePlayer.isPlaying) [self play];
    }];
}

// Can be posted on another thread
+ (void)didInterrupt:(NSNotification *)notification {
    if ([notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] != AVAudioSessionInterruptionTypeEnded) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (watchdog) [self play];
    });
}

@end

#pragma mark - Activity

// Of iOS 26, the system shows it by itself
@protocol UYEContinuedTask
@property (nonatomic, strong, readonly) NSProgress *progress;
@property (nonatomic, copy) void (^expirationHandler)(void);
- (void)updateTitle:(NSString *)title subtitle:(NSString *)subtitle;
- (void)setTaskCompletedWithSuccess:(BOOL)success;
@end

@protocol UYEContinuedTaskRequest
- (instancetype)initWithIdentifier:(NSString *)identifier title:(NSString *)title subtitle:(NSString *)subtitle;
@property (nonatomic) NSInteger strategy;
@end

@protocol UYETaskScheduler
+ (id<UYETaskScheduler>)sharedScheduler;
- (BOOL)registerForTaskWithIdentifier:(NSString *)identifier usingQueue:(dispatch_queue_t)queue launchHandler:(void (^)(id<UYEContinuedTask> task))launchHandler;
- (BOOL)submitTaskRequest:(id)request error:(NSError **)error;
@end

static const int64_t kProgressUnits = 1000;
static const NSTimeInterval kStuckTime = 60; // After that the system ends it by itself

static void (^activityStopHandler)(void);
static NSUInteger activityNumber;
static NSString *activityTitle; // nil if there is none
static NSString *activitySubtitle;
static double activityProgress;
static double lastProgressTime;
static id<UYEContinuedTask> task;
static NSString *taskIdentifier; // Of the last request
static BOOL wasStopped;

static double uptime(void) {
    return [NSProcessInfo processInfo].systemUptime;
}

@implementation UYEDownloadActivity

+ (void (^)(void))stopHandler {
    return activityStopHandler;
}

+ (void)setStopHandler:(void (^)(void))stopHandler {
    activityStopHandler = [stopHandler copy];
}

+ (NSUInteger)number {
    return activityNumber;
}

+ (void)startWithTitle:(NSString *)title {
    [self endWithSuccess:YES];
    activityNumber++;
    activityTitle = [title copy] ?: @"";
    activitySubtitle = @"";
    activityProgress = 0;
    [self submit];
}

+ (void)updateWithSubtitle:(NSString *)subtitle progress:(double)progress {
    if (!activityTitle) return;
    progress = isnan(progress) ? 0 : MIN(MAX(progress, 0), 1);
    BOOL hasChanged = ![activitySubtitle isEqualToString:subtitle];
    activitySubtitle = [subtitle copy] ?: @"";
    if (progress != activityProgress) {
        BOOL goesOn = progress > activityProgress;
        activityProgress = progress;
        lastProgressTime = uptime();
        task.progress.completedUnitCount = (int64_t)(progress * kProgressUnits);
        if (goesOn && wasStopped && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) [self submit];
    }
    if (hasChanged) [task updateTitle:activityTitle subtitle:activitySubtitle];
}

+ (void)endWithSuccess:(BOOL)success {
    activityTitle = nil;
    if (success) task.progress.completedUnitCount = kProgressUnits;
    [self endTaskWithSuccess:success];
    wasStopped = NO;
}

+ (void)endTaskWithSuccess:(BOOL)success {
    id<UYEContinuedTask> endedTask = task;
    task = nil;
    taskIdentifier = nil; // One that hasn't started yet ends as soon as it does
    [endedTask setTaskCompletedWithSuccess:success];
}

#pragma mark - System task

// Has to be permitted in the app's Info.plist. The bundle ID may be another one after signing, so what is there
// decides.
+ (NSArray<NSString *> *)possibleIdentifiers {
    NSArray *permitted = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"BGTaskSchedulerPermittedIdentifiers"];
    if (![permitted isKindOfClass:[NSArray class]]) return @[];

    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    NSString *name = [NSUUID UUID].UUIDString;
    NSMutableOrderedSet<NSString *> *identifiers = [NSMutableOrderedSet orderedSet];
    for (NSString *identifier in permitted) {
        if (![identifier isKindOfClass:[NSString class]] || ![identifier hasSuffix:@".*"]) continue;
        NSString *prefix = [identifier substringToIndex:identifier.length - 1];
        if ([prefix hasSuffix:@".uye."]) [identifiers addObject:[prefix stringByAppendingString:name]];
        else if (bundleID && [prefix isEqualToString:[bundleID stringByAppendingString:@"."]]) [identifiers addObject:[NSString stringWithFormat:@"%@uye.%@", prefix, name]];
    }
    return identifiers.array;
}

+ (void)submit {
    wasStopped = NO;
    lastProgressTime = uptime();
    if (@available(iOS 26.0, *)) {
        dlopen("/System/Library/Frameworks/BackgroundTasks.framework/BackgroundTasks", RTLD_LAZY);
        Class<UYETaskScheduler> schedulerClass = NSClassFromString(@"BGTaskScheduler");
        Class requestClass = NSClassFromString(@"BGContinuedProcessingTaskRequest");
        if (!schedulerClass || !requestClass) return;

        for (NSString *identifier in [self possibleIdentifiers]) {
            @try { // It throws for some mistakes
                id<UYETaskScheduler> scheduler = [schedulerClass sharedScheduler];
                taskIdentifier = identifier;
                BOOL isRegistered = [scheduler registerForTaskWithIdentifier:identifier usingQueue:dispatch_get_main_queue() launchHandler:^(id<UYEContinuedTask> newTask) {
                    [self didStartTask:newTask identifier:identifier];
                }];
                if (!isRegistered) continue;

                id<UYEContinuedTaskRequest> request = [(id<UYEContinuedTaskRequest>)[requestClass alloc] initWithIdentifier:identifier title:activityTitle subtitle:activitySubtitle];
                request.strategy = 0; // Fails if it can't start now
                NSError *error;
                if ([scheduler submitTaskRequest:request error:&error]) return;
                UYTDebugWarn(@"[UYEActivity] %@ %ld", error.domain, (long)error.code);
            } @catch (NSException *exception) {
                UYTDebugWarn(@"[UYEActivity] %@: %@", exception.name, exception.reason);
            }
        }
        taskIdentifier = nil;
    }
}

+ (void)didStartTask:(id<UYEContinuedTask>)newTask identifier:(NSString *)identifier {
    if (![identifier isEqualToString:taskIdentifier]) { // Already ended
        [newTask setTaskCompletedWithSuccess:YES];
        return;
    }

    task = newTask;
    task.progress.totalUnitCount = kProgressUnits;
    task.progress.completedUnitCount = (int64_t)(activityProgress * kProgressUnits);
    [task updateTitle:activityTitle subtitle:activitySubtitle];
    task.expirationHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([identifier isEqualToString:taskIdentifier]) [self didExpire];
        });
    };
}

// Stopped by the user, or by the system because nothing happened for a while. The downloads can go on without it.
+ (void)didExpire {
    BOOL isStuck = uptime() - lastProgressTime > kStuckTime;
    UYTDebugInfo(@"[UYEActivity] %@", isStuck ? @"Ended by the system" : @"Stopped by the user");
    [self endTaskWithSuccess:NO];
    wasStopped = YES;
    if (!isStuck && activityStopHandler) activityStopHandler();
}

@end
