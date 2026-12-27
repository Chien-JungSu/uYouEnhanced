#import <UIKit/UIKit.h>
#import "UYEOfflineLibrary.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, UYERepeatMode) {
    UYERepeatModeOff,
    UYERepeatModeAll,
    UYERepeatModeOne
};

// The current item, the queue, playing or paused, repeat, shuffle or rate. On the main thread. Not for the time.
extern NSNotificationName const UYEOfflinePlayerDidChange;
// The time, twice a second while something is loaded, and after seeking
extern NSNotificationName const UYEOfflinePlayerDidProgress;

// Plays saved videos and audio, without the app's own player. Main thread only.
@interface UYEOfflinePlayer : NSObject
+ (instancetype)sharedInstance;

@property (nonatomic, readonly) BOOL isActive; // Has an item and the controls of the system, playing or not
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, strong, readonly, nullable) UYEOfflineItem *currentItem;
@property (nonatomic, copy, readonly) NSArray<UYEOfflineItem *> *queue; // In the order in which it plays
@property (nonatomic, readonly) NSTimeInterval currentTime;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic) UYERepeatMode repeatMode; // Saved
@property (nonatomic) BOOL isShuffled;          // Saved
@property (nonatomic) float rate;               // Of playback, 1 is normal

- (void)playItem:(UYEOfflineItem *)item inItems:(NSArray<UYEOfflineItem *> *)items;
- (void)togglePlaying;
- (void)play;
- (void)pause;
- (void)playNext;
- (void)playPrevious; // Or starts again if it isn't at the beginning
- (void)seekToTime:(NSTimeInterval)time;
- (void)deactivate; // Stops, and gives the controls of the system back to the app

// Called when the app's own player starts to play. This one closes then, unless the other is muted. NO if the app
// should stay silent, because it has no connection and only tries again. Any thread.
+ (BOOL)appShouldPlay:(BOOL)isMuted;

// For the page, the mini player and lists of the queue
@property (nonatomic, strong, readonly) UIView *videoView; // With an AVPlayerLayer. Only one, for whoever added it last
@property (nonatomic, readonly) CGSize videoSize;          // Zero for audio, or if unknown
@property (nonatomic, readonly) BOOL isPlayingExternally;  // The video is on another screen, with AirPlay
@property (nonatomic, strong, readonly, nullable) NSError *error; // Why the current item can't be played
@property (nonatomic, readonly, nullable) UYEOfflineItem *nextItem;     // What playNext plays
@property (nonatomic, readonly, nullable) UYEOfflineItem *previousItem; // nil for the first one
- (void)playQueueIndex:(NSUInteger)index;
- (void)moveItemFromIndex:(NSUInteger)from toIndex:(NSUInteger)to;
- (void)playPreviousItem; // Doesn't start the current one again
- (void)skipBy:(NSTimeInterval)seconds;
// Shows the picture at that time while the slider is moved, playback stops until it ends with seekToTime:
- (void)scrubToTime:(NSTimeInterval)time;

@property (nonatomic, readonly) BOOL isPictureInPicturePossible;
@property (nonatomic, readonly) BOOL isPictureInPictureActive;
@property (nonatomic) BOOL startsPictureInPicture; // By itself, when the app is left
- (void)startPictureInPicture;
- (void)stopPictureInPicture;

// Called by UYEOfflineLibrary. Both are relative to the library.
- (void)didMovePaths:(NSDictionary<NSString *, NSString *> *)paths; // Old to new
- (void)didRemovePaths:(NSSet<NSString *> *)paths;
@end

// The page with the video or the cover, and all controls
@interface UYEOfflinePlayerPage : UIViewController
+ (void)presentFrom:(UIViewController *)controller;
@property (class, nonatomic, readonly) BOOL isVisible;
// Back from Picture in Picture, on top of whatever the app shows
+ (void)restoreWithCompletion:(void (^)(BOOL isVisible))completion;
@end

// The mini player of the saved items, above the tab bar on all tabs. Only visible while UYEOfflinePlayer
// is active.
@interface UYEOfflineBar : NSObject
@property (class, nonatomic, readonly) CGFloat visibleHeight; // The space it takes above the tab bar, 0 if hidden
@property (class, nonatomic, strong, readonly, nullable) UIView *view;
+ (void)update;
@end

// Moving bars next to the item that is playing, in the tint color
@interface UYEPlayingIndicator : UIView
@property (nonatomic) BOOL isAnimating; // Dots otherwise, while it is paused
@end

NS_ASSUME_NONNULL_END
