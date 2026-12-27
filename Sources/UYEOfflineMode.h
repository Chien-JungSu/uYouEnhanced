#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// On the main thread. isOn, isConnected or isOnCellular changed.
extern NSNotificationName const UYEOfflineModeDidChange;

// Offline mode cuts the app's connections, while saved videos can still be played. Also knows the state of the
// network. Main thread only, unless noted.
@interface UYEOfflineMode : NSObject
@property (class, nonatomic) BOOL isOn;                  // Saved. Can be read on any thread
@property (class, nonatomic, readonly) BOOL isAvailable; // It is turned off in the downloads tab, so it needs that
@property (class, nonatomic, readonly) BOOL isConnected;
@property (class, nonatomic, readonly) BOOL isOnCellular; // Or on a connection with a limit
@property (class, nonatomic, readonly) BOOL isOffline;    // isOn, or not connected
+ (void)start;
// The other tabs have nothing to show while offline
+ (BOOL)isTabDisabled:(nullable NSString *)pivotIdentifier;

// The app's own idea of the network and its sessions, see UYEOfflineModeHooks.x. Any thread.
+ (void)addReachabilityController:(id)controller;
+ (void)addSession:(NSURLSession *)session;
@end

// In UYEOfflineModeHooks.x. Main thread only.
@interface UYEOfflineMode (Downloads)
@property (class, nonatomic, readonly) BOOL canOpenDownloads; // NO if the tab isn't in the app's bar
+ (void)openDownloads;
@end

NS_ASSUME_NONNULL_END
