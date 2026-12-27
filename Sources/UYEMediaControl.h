#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>

NS_ASSUME_NONNULL_BEGIN

// Shares the audio session and the controls of the lock screen with the app's own player: while they are taken,
// what the app does to them is remembered and applied once they are returned. Main thread only.
@interface UYEMediaControl : NSObject
@property (class, nonatomic, readonly) BOOL isSessionTaken;
// The same as the ones below, for a single owner that has no name
+ (void)takeSessionWithOptions:(AVAudioSessionCategoryOptions)options;
+ (void)returnSession;

// Several owners can have the session at once, each under its own name. What one returns stays with the others,
// and the app only gets it back from the last one. Can be called again to reactivate it, for example after a
// phone call, or to change the options.
// An owner without AVAudioSessionCategoryOptionMixWithOthers decides over the ones with it, and keeps the app
// away from the session. If all of them mix, they only need it to stay active in the background: the app gets the
// session whenever it activates it for playback, so its own videos keep their controls on the lock screen.
+ (void)takeSessionForOwner:(NSString *)owner options:(AVAudioSessionCategoryOptions)options;
+ (void)returnSessionOfOwner:(NSString *)owner;

// Only one owner at a time, does nothing while they are taken. All commands without a handler are turned off.
// The keys are properties of MPRemoteCommandCenter
+ (void)takeRemoteCommands:(NSDictionary<NSString *, void (^)(MPRemoteCommandEvent *)> *)handlers;
+ (void)setNowPlayingInfo:(nullable NSDictionary<NSString *, id> *)info;
+ (void)returnRemoteCommands;
@end

// The players of the app, and the one of uYou's downloads
@interface UYEAppPlayer : NSObject
+ (void)pause;
@end

NS_ASSUME_NONNULL_END
