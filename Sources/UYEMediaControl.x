#import "UYEMediaControl.h"
#import <objc/message.h>
#import "UYEOfflinePlayer.h"
#import "UYTLog.h"

static __thread BOOL isOwnCall;

static void performOwnCall(void (^call)(void)) {
    BOOL wasOwnCall = isOwnCall;
    isOwnCall = YES;
    call();
    isOwnCall = wasOwnCall;
}

#pragma mark - State

typedef void (^UYESessionChange)(AVAudioSession *session);

// All of it is guarded by the class. The session itself is only used outside of that, it can take a while and
// ask other threads.
static NSMutableDictionary<NSString *, NSNumber *> *sessionOwners; // Their options
static UYESessionChange appCategoryChange; // The category that the app wants, only while there are owners
static AVAudioSessionMode appMode; // If it was changed without the category since then
static BOOL isAppCategoryForBackground;
static BOOL isAppActive; // What the app asked for last
static BOOL hasAppSession; // The owners only mix, and the session is the app's at the moment

@interface UYECommandTarget : NSObject
@property (nonatomic, strong) MPRemoteCommand *command;
@property (nonatomic, weak) id target;
@property (nonatomic) SEL action;
@end

@implementation UYECommandTarget
@end

static BOOL areCommandsTaken;
static NSMutableArray<UYECommandTarget *> *appTargets;
static NSMapTable<MPRemoteCommand *, NSNumber *> *appEnabledStates;
static NSMutableArray<NSArray *> *ownTargets;
static NSDictionary *appNowPlayingInfo;

static BOOL isForBackground(AVAudioSessionCategory category) {
    return [category isEqualToString:AVAudioSessionCategoryPlayback]
        || [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]
        || [category isEqualToString:AVAudioSessionCategoryMultiRoute];
}

static void applyAppCategory(UYESessionChange change, AVAudioSession *session) {
    if (!change) return;
    change(session);
    if (appMode) [session setMode:appMode error:nil];
}

static BOOL isMixing(NSNumber *options) {
    return (options.unsignedIntegerValue & AVAudioSessionCategoryOptionMixWithOthers) != 0;
}

// nil if all of them mix
static NSNumber *exclusiveOptions(void) {
    for (NSNumber *options in sessionOwners.allValues) {
        if (!isMixing(options)) return options;
    }
    return nil;
}

@interface UYEAppPlayer ()
@property (class, nonatomic, readonly) BOOL isPlaying; // As far as it is known, any thread
@end

@implementation UYEMediaControl

#pragma mark - Audio session

+ (BOOL)isSessionTaken {
    @synchronized (self) {
        return sessionOwners.count > 0;
    }
}

+ (void)takeSessionWithOptions:(AVAudioSessionCategoryOptions)options {
    [self takeSessionForOwner:@"" options:options];
}

+ (void)returnSession {
    [self returnSessionOfOwner:@""];
}

+ (void)takeSessionForOwner:(NSString *)owner options:(AVAudioSessionCategoryOptions)options {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategory category = session.category;
    AVAudioSessionMode mode = session.mode;
    AVAudioSessionRouteSharingPolicy policy = session.routeSharingPolicy;
    AVAudioSessionCategoryOptions oldOptions = session.categoryOptions;

    BOOL isNew;
    @synchronized (self) {
        if (!sessionOwners) sessionOwners = [NSMutableDictionary dictionary];
        if (sessionOwners.count == 0) {
            appCategoryChange = ^(AVAudioSession *audioSession) {
                [audioSession setCategory:category mode:mode routeSharingPolicy:policy options:oldOptions error:nil];
            };
            appMode = nil;
            isAppCategoryForBackground = isForBackground(category);
            hasAppSession = YES;
        }
        isNew = !sessionOwners[owner];
        sessionOwners[owner] = @(options);
    }
    if (isNew) UYTDebugInfo(@"[UYEMediaControl] session taken by '%@', options %lu", owner, (unsigned long)options);
    [self updateSession];
}

+ (void)returnSessionOfOwner:(NSString *)owner {
    UYESessionChange change;
    BOOL isAppPlaying = UYEAppPlayer.isPlaying;
    BOOL staysActive, isAlreadyBack;
    @synchronized (self) {
        if (!sessionOwners[owner]) return;
        [sessionOwners removeObjectForKey:owner];
        change = appCategoryChange;
        isAlreadyBack = hasAppSession;
        staysActive = isAppActive || isAppPlaying;
        if (sessionOwners.count == 0) {
            appCategoryChange = nil;
            hasAppSession = NO;
        }
    }
    UYTDebugInfo(@"[UYEMediaControl] session returned by '%@'", owner);
    if (self.isSessionTaken) {
        [self updateSession];
        return;
    }
    if (isAlreadyBack) return;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    performOwnCall(^{
        // Before the category, which would interrupt the music of other apps
        if (!staysActive) [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
        applyAppCategory(change, session);
        if (staysActive) [session setActive:YES error:nil];
    });
}

// Gives the session to whoever should have it now, and activates it
+ (void)updateSession {
    AVAudioSessionCategoryOptions options;
    UYESessionChange change = nil;
    BOOL isForApp;
    @synchronized (self) {
        if (sessionOwners.count == 0) return;
        NSNumber *exclusive = exclusiveOptions();
        options = (exclusive ?: sessionOwners.allValues.firstObject).unsignedIntegerValue;
        isForApp = !exclusive && isAppActive && isAppCategoryForBackground;
        if (isForApp && !hasAppSession) change = appCategoryChange;
        hasAppSession = isForApp;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    performOwnCall(^{
        NSError *error;
        if (change) {
            applyAppCategory(change, session);
        } else if (!isForApp) {
            BOOL isSame = [session.category isEqualToString:AVAudioSessionCategoryPlayback] && [session.mode isEqualToString:AVAudioSessionModeDefault] && session.categoryOptions == options;
            if (!isSame && ![session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:options error:&error]) {
                UYTDebugWarn(@"[UYEMediaControl] can't set the category: %@", error.localizedDescription);
            }
        }
        if (![session setActive:YES error:&error]) UYTDebugWarn(@"[UYEMediaControl] can't activate the session: %@", error.localizedDescription);
    });
}

// Whether the app may change the category now
static BOOL shouldChangeCategory(AVAudioSessionCategory category, UYESessionChange change) {
    if (isOwnCall) return YES;

    BOOL isForApp;
    BOOL losesSession;
    @synchronized ([UYEMediaControl class]) {
        if (sessionOwners.count == 0) return YES;
        appCategoryChange = [change copy];
        appMode = nil;
        isAppCategoryForBackground = isForBackground(category);
        isForApp = !exclusiveOptions() && isAppActive && isAppCategoryForBackground;
        losesSession = hasAppSession && !isForApp;
        if (isForApp) hasAppSession = YES;
    }
    if (losesSession) [UYEMediaControl updateSession];
    return isForApp;
}

static BOOL shouldChangeMode(AVAudioSessionMode mode) {
    if (isOwnCall) return YES;
    @synchronized ([UYEMediaControl class]) {
        if (sessionOwners.count == 0) return YES;
        appMode = [mode copy];
        return hasAppSession;
    }
}

static BOOL shouldChangeActive(BOOL active) {
    if (isOwnCall) return YES;

    UYESessionChange change = nil;
    BOOL isForApp;
    BOOL losesSession;
    @synchronized ([UYEMediaControl class]) {
        isAppActive = active;
        if (sessionOwners.count == 0) return YES;
        isForApp = active && !exclusiveOptions() && isAppCategoryForBackground;
        losesSession = hasAppSession && !isForApp;
        if (isForApp && !hasAppSession) change = appCategoryChange;
        if (isForApp) hasAppSession = YES;
    }
    if (losesSession) [UYEMediaControl updateSession];
    if (change) {
        performOwnCall(^{
            applyAppCategory(change, [AVAudioSession sharedInstance]);
        });
    }
    return isForApp;
}

// Phone calls and other apps deactivate the session without asking
+ (void)didInterrupt:(NSNotification *)notification {
    if ([notification.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] != AVAudioSessionInterruptionTypeBegan) return;
    @synchronized (self) {
        isAppActive = NO;
    }
}

#pragma mark - Remote commands

+ (NSArray<MPRemoteCommand *> *)allCommands {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    return @[
        center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.stopCommand,
        center.nextTrackCommand, center.previousTrackCommand, center.changePlaybackPositionCommand,
        center.skipForwardCommand, center.skipBackwardCommand, center.seekForwardCommand, center.seekBackwardCommand,
        center.changePlaybackRateCommand, center.changeRepeatModeCommand, center.changeShuffleModeCommand,
        center.likeCommand, center.dislikeCommand, center.bookmarkCommand, center.ratingCommand
    ];
}

+ (void)takeRemoteCommands:(NSDictionary<NSString *, void (^)(MPRemoteCommandEvent *)> *)handlers {
    if (areCommandsTaken) return;

    @synchronized (self) {
        areCommandsTaken = YES;
        appNowPlayingInfo = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
        appEnabledStates = [NSMapTable strongToStrongObjectsMapTable];
        ownTargets = [NSMutableArray array];

        performOwnCall(^{
            for (UYECommandTarget *appTarget in appTargets) {
                id target = appTarget.target;
                if (target) [appTarget.command removeTarget:target action:appTarget.action];
            }

            for (MPRemoteCommand *command in [self allCommands]) {
                [appEnabledStates setObject:@(command.isEnabled) forKey:command];
                command.enabled = NO;
            }

            for (NSString *name in handlers) {
                MPRemoteCommand *command = [[MPRemoteCommandCenter sharedCommandCenter] valueForKey:name];
                void (^handler)(MPRemoteCommandEvent *) = handlers[name];
                id target = [command addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        handler(event);
                    });
                    return MPRemoteCommandHandlerStatusSuccess;
                }];
                command.enabled = YES;
                if (command && target) [ownTargets addObject:@[command, target]];
            }
        });
    }
}

+ (void)setNowPlayingInfo:(NSDictionary<NSString *, id> *)info {
    if (!areCommandsTaken) return;
    performOwnCall(^{
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
    });
}

+ (void)returnRemoteCommands {
    if (!areCommandsTaken) return;

    @synchronized (self) {
        performOwnCall(^{
            for (NSArray *own in ownTargets) [own[0] removeTarget:own[1]];
            for (MPRemoteCommand *command in appEnabledStates) command.enabled = [[appEnabledStates objectForKey:command] boolValue];
            for (UYECommandTarget *appTarget in appTargets) {
                id target = appTarget.target;
                if (target) [appTarget.command addTarget:target action:appTarget.action];
            }
            [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = appNowPlayingInfo;
        });

        areCommandsTaken = NO;
        ownTargets = nil;
        appEnabledStates = nil;
        appNowPlayingInfo = nil;
    }
}

@end

#pragma mark - Hooks

%hook AVAudioSession
- (BOOL)setActive:(BOOL)active error:(NSError **)error {
    return shouldChangeActive(active) ? %orig : YES;
}

- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)error {
    return shouldChangeActive(active) ? %orig : YES;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category error:(NSError **)error {
    BOOL changes = shouldChangeCategory(category, ^(AVAudioSession *session) {
        [session setCategory:category error:nil];
    });
    return changes ? %orig : YES;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    BOOL changes = shouldChangeCategory(category, ^(AVAudioSession *session) {
        [session setCategory:category withOptions:options error:nil];
    });
    return changes ? %orig : YES;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category mode:(AVAudioSessionMode)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    BOOL changes = shouldChangeCategory(category, ^(AVAudioSession *session) {
        [session setCategory:category mode:mode options:options error:nil];
    });
    return changes ? %orig : YES;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category mode:(AVAudioSessionMode)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    BOOL changes = shouldChangeCategory(category, ^(AVAudioSession *session) {
        [session setCategory:category mode:mode routeSharingPolicy:policy options:options error:nil];
    });
    return changes ? %orig : YES;
}

// The app sets it together with the category, which has its own mode while the session is taken
- (BOOL)setMode:(AVAudioSessionMode)mode error:(NSError **)error {
    return shouldChangeMode(mode) ? %orig : YES;
}
%end

%hook MPRemoteCommand
- (void)addTarget:(id)target action:(SEL)action {
    if (isOwnCall) return %orig;

    @synchronized ([UYEMediaControl class]) {
        if (!appTargets) appTargets = [NSMutableArray array];
        [appTargets filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UYECommandTarget *old, NSDictionary *bindings) {
            id oldTarget = old.target;
            return oldTarget && !(old.command == self && oldTarget == target && old.action == action);
        }]];

        UYECommandTarget *appTarget = [[UYECommandTarget alloc] init];
        appTarget.command = self;
        appTarget.target = target;
        appTarget.action = action;
        [appTargets addObject:appTarget];

        if (areCommandsTaken) return;
    }
    %orig;
}

// Handlers can't be removed and added again, they just do nothing while the commands are taken
- (id)addTargetWithHandler:(MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *event))handler {
    if (isOwnCall || !handler) return %orig;
    MPRemoteCommandHandlerStatus (^guardedHandler)(MPRemoteCommandEvent *) = ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        return areCommandsTaken ? MPRemoteCommandHandlerStatusSuccess : handler(event);
    };

    __block id target;
    performOwnCall(^{
        target = %orig(guardedHandler);
    });
    return target;
}

- (void)removeTarget:(id)target action:(SEL)action {
    if (isOwnCall) return %orig;

    @synchronized ([UYEMediaControl class]) {
        [appTargets filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UYECommandTarget *old, NSDictionary *bindings) {
            return !(old.command == self && (!target || old.target == target) && (!action || old.action == action));
        }]];
        if (areCommandsTaken && !target) return; // Would remove the ones of the owner
    }
    %orig;
}

- (void)removeTarget:(id)target {
    if (isOwnCall) return %orig;

    @synchronized ([UYEMediaControl class]) {
        [appTargets filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(UYECommandTarget *old, NSDictionary *bindings) {
            return !(old.command == self && (!target || old.target == target));
        }]];
        if (areCommandsTaken && !target) return;
    }
    %orig;
}

- (void)setEnabled:(BOOL)enabled {
    if (isOwnCall) return %orig;

    @synchronized ([UYEMediaControl class]) {
        if (areCommandsTaken) {
            [appEnabledStates setObject:@(enabled) forKey:self];
            return;
        }
    }
    %orig;
}
%end

%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary *)info {
    if (isOwnCall) return %orig;

    @synchronized ([UYEMediaControl class]) {
        if (areCommandsTaken) {
            appNowPlayingInfo = [info copy];
            return;
        }
    }
    %orig;
}
%end

// The app also gets the buttons as events
%hook YTPlayerViewController
- (void)remoteControlReceivedWithEvent:(UIEvent *)event {
    if (!areCommandsTaken) %orig;
}
%end

#pragma mark - The app's players

// Looked up before they are sent
@protocol UYEAppPlayerMethods
- (BOOL)muted;
- (BOOL)isMuted;
- (void)play;
- (void)pause;
- (id)delegate;
- (id)parentResponder;
+ (id)sharedInstance;
@end

@interface MLHAMQueuePlayer : NSObject
@end

@interface MLAVPlayer : NSObject
@end

@interface HAMPlayerInternal : NSObject
@end

@interface PlayerManager : NSObject
@end

// Guarded by UYEAppPlayer. The ones that were started, and those that weren't paused since then.
static NSHashTable *startedAppPlayers;
static NSHashTable *playingAppPlayers;

static BOOL isMutedPlayer(id player) {
    if ([player respondsToSelector:@selector(muted)]) return [(id<UYEAppPlayerMethods>)player muted];
    if ([player respondsToSelector:@selector(isMuted)]) return [(id<UYEAppPlayerMethods>)player isMuted];
    id video = [player respondsToSelector:@selector(delegate)] ? [(id<UYEAppPlayerMethods>)player delegate] : nil;
    return [video respondsToSelector:@selector(isMuted)] && [(id<UYEAppPlayerMethods>)video isMuted];
}

// NO if it has to stay silent. Previews in the feeds are muted, they play next to the saved videos.
static BOOL appPlayerWillPlay(id player) {
    // First, so that the session stays active when it is returned for this
    @synchronized ([UYEAppPlayer class]) {
        if (!startedAppPlayers) {
            startedAppPlayers = [NSHashTable weakObjectsHashTable];
            playingAppPlayers = [NSHashTable weakObjectsHashTable];
        }
        [startedAppPlayers addObject:player];
        [playingAppPlayers addObject:player];
    }
    if ([UYEOfflinePlayer appShouldPlay:isMutedPlayer(player)]) return YES;
    @synchronized ([UYEAppPlayer class]) {
        [playingAppPlayers removeObject:player];
    }
    return NO;
}

static void appPlayerDidPause(id player) {
    @synchronized ([UYEAppPlayer class]) {
        [playingAppPlayers removeObject:player];
    }
}

// A preview that is opened goes on with sound
static void appPlayerDidUnmute(id player) {
    BOOL isPlaying;
    @synchronized ([UYEAppPlayer class]) {
        isPlaying = [playingAppPlayers containsObject:player];
    }
    if (isPlaying) [UYEOfflinePlayer appShouldPlay:NO];
}

@implementation UYEAppPlayer

+ (BOOL)isPlaying {
    // The app isn't asked with the lock held, it has its own ones
    NSArray *players;
    @synchronized (self) {
        players = playingAppPlayers.allObjects;
    }
    for (id player in players) {
        if (!isMutedPlayer(player)) return YES;
    }
    return NO;
}

// The page of the video if possible, so that its play button is right as well. A player belongs to a video,
// which belongs to a playback controller, which belongs to the page.
+ (void)pausePlayer:(id)player {
    NSMutableArray *owners = [NSMutableArray arrayWithObject:player];
    for (NSUInteger i = 0; i < 2; i++) {
        id owner = owners.lastObject;
        id delegate = [owner respondsToSelector:@selector(delegate)] ? [(id<UYEAppPlayerMethods>)owner delegate] : nil;
        if (!delegate) break;
        [owners addObject:delegate];
    }
    id controller = owners.lastObject;
    id page = [controller respondsToSelector:@selector(parentResponder)] ? [(id<UYEAppPlayerMethods>)controller parentResponder] : nil;
    if ([page isKindOfClass:%c(YTPlayerViewController)]) [owners addObject:page];

    for (id owner in owners.reverseObjectEnumerator) {
        if (![owner respondsToSelector:@selector(pause)]) continue;
        UYTDebugInfo(@"[UYEMediaControl] pausing the app's player with %@", NSStringFromClass([owner class]));
        [(id<UYEAppPlayerMethods>)owner pause];
        return;
    }
    UYTDebugWarn(@"[UYEMediaControl] can't pause %@", NSStringFromClass([player class]));
}

+ (void)pause {
    NSArray *players;
    @synchronized (self) {
        players = startedAppPlayers.allObjects; // Pausing one again does no harm
    }
    for (id player in players) {
        if (!isMutedPlayer(player)) [self pausePlayer:player];
    }

    Class manager = %c(PlayerManager);
    if (![manager respondsToSelector:@selector(sharedInstance)]) return;
    id player = [(Class<UYEAppPlayerMethods>)manager sharedInstance];
    if ([player respondsToSelector:@selector(isPlaying)] && [(AVAudioPlayer *)player isPlaying] && [player respondsToSelector:@selector(pause)]) [(id<UYEAppPlayerMethods>)player pause];
}

@end

%group QueuePlayer
%hook MLHAMQueuePlayer
- (void)play {
    if (appPlayerWillPlay(self)) %orig;
}
%end
%end

%group QueuePlayerPause
%hook MLHAMQueuePlayer
- (void)pause {
    %orig;
    appPlayerDidPause(self);
}
%end
%end

%group QueuePlayerMute
%hook MLHAMQueuePlayer
- (void)setMuted:(BOOL)muted {
    %orig;
    if (!muted) appPlayerDidUnmute(self);
}
%end
%end

// Plays streams of the system, like HLS
%group SystemPlayer
%hook MLAVPlayer
- (void)play {
    if (appPlayerWillPlay(self)) %orig;
}
%end
%end

%group SystemPlayerPause
%hook MLAVPlayer
- (void)pause {
    %orig;
    appPlayerDidPause(self);
}
%end
%end

%group SystemPlayerMute
%hook MLAVPlayer
- (void)setMuted:(BOOL)muted {
    %orig;
    if (!muted) appPlayerDidUnmute(self);
}
%end
%end

// Below the queue player, only used if that one has changed
%group InternalPlayer
%hook HAMPlayerInternal
- (void)play {
    if (appPlayerWillPlay(self)) %orig;
}
%end
%end

// Its downloads play without a connection as well
static void uYouWillPlay(void) {
    if (NSThread.isMainThread) {
        [[UYEOfflinePlayer sharedInstance] deactivate];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UYEOfflinePlayer sharedInstance] deactivate];
        });
    }
}

%group uYouPlayer
%hook PlayerManager
- (void)play {
    uYouWillPlay();
    %orig;
}
%end
%end

%group uYouAudioPlayer
%hook PlayerManager
- (void)playSongAtPath:(id)path source:(id)source {
    uYouWillPlay();
    %orig;
}
%end
%end

%group uYouVideoPlayer
%hook PlayerManager
- (void)playVideoAtPath:(id)path forVC:(id)controller {
    uYouWillPlay();
    %orig;
}
%end
%end

%ctor {
    %init;

    Class queuePlayer = %c(MLHAMQueuePlayer);
    if ([queuePlayer instancesRespondToSelector:@selector(play)]) {
        %init(QueuePlayer);
        if ([queuePlayer instancesRespondToSelector:@selector(pause)]) %init(QueuePlayerPause);
        if ([queuePlayer instancesRespondToSelector:@selector(setMuted:)]) %init(QueuePlayerMute);
    } else if ([%c(HAMPlayerInternal) instancesRespondToSelector:@selector(play)]) {
        UYTDebugWarn(@"[UYEMediaControl] MLHAMQueuePlayer can't be observed, using HAMPlayerInternal");
        %init(InternalPlayer);
    } else {
        UYTDebugErr(@"[UYEMediaControl] the app's player can't be observed");
    }

    Class systemPlayer = %c(MLAVPlayer);
    if ([systemPlayer instancesRespondToSelector:@selector(play)]) %init(SystemPlayer);
    if ([systemPlayer instancesRespondToSelector:@selector(pause)]) %init(SystemPlayerPause);
    if ([systemPlayer instancesRespondToSelector:@selector(setMuted:)]) %init(SystemPlayerMute);

    Class manager = %c(PlayerManager);
    if ([manager instancesRespondToSelector:@selector(play)]) %init(uYouPlayer);
    if ([manager instancesRespondToSelector:@selector(playSongAtPath:source:)]) %init(uYouAudioPlayer);
    if ([manager instancesRespondToSelector:@selector(playVideoAtPath:forVC:)]) %init(uYouVideoPlayer);

    [[NSNotificationCenter defaultCenter] addObserver:[UYEMediaControl class] selector:@selector(didInterrupt:) name:AVAudioSessionInterruptionNotification object:nil];
}
