#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Lets the app go on in the background while something is downloaded. Main thread only.
@interface UYEKeepAlive : NSObject
+ (void)start;
+ (void)stop;
@end

// Keeps the device from locking itself, in addition to when the app wants that. Main thread only.
@interface UYEScreen : NSObject
@property (class, nonatomic) BOOL staysOn;
@end

// Shows the progress of the downloads on the lock screen and in the Dynamic Island. Does nothing if iOS
// can't do that, or if it is turned off. Main thread only.
@interface UYEDownloadActivity : NSObject
+ (void)startWithTitle:(NSString *)title; // Only possible in the foreground
+ (void)updateWithSubtitle:(NSString *)subtitle progress:(double)progress;
+ (void)endWithSuccess:(BOOL)success;
// The user stopped it there. It is only shown again after more progress, the next time that the app is open.
@property (class, nonatomic, copy, nullable) void (^stopHandler)(void);
// Changes with every start, to see whether someone else has started one since then
@property (class, nonatomic, readonly) NSUInteger number;
@end

NS_ASSUME_NONNULL_END
