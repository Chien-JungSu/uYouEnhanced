#import <UIKit/UIKit.h>
#import "UYEOfflineLibrary.h"

NS_ASSUME_NONNULL_BEGIN

// Saves videos that are watched, if kUYEAutoDownload is on. Main thread only.
@interface UYEAutoDownloader : NSObject
+ (instancetype)sharedInstance;
- (void)settingsDidChange;
// With title and author in the language of the app, nil if that player doesn't have them. For any view controller.
+ (nullable id)detailsOfVideoID:(NSString *)videoID inPlayer:(nullable UIViewController *)player;
- (void)playerDidUpdate:(UIViewController *)player; // All the time while something plays, see UYEAutoDownload.x
@end

// Saves all videos of a playlist into a folder with its name. Main thread only.
extern NSNotificationName const UYEPlaylistDownloaderDidChange;

@interface UYEPlaylistDownloader : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly) BOOL isRunning; // Reads the list, or some of its videos aren't saved yet
@property (nonatomic, copy, readonly, nullable) NSString *playlistTitle;
@property (nonatomic, readonly) NSUInteger totalCount;
@property (nonatomic, readonly) NSUInteger finishedCount;
@property (nonatomic, readonly) NSUInteger failedCount;

// The ID of a playlist with or without "VL", or a link to one. Asks for the quality first, and offers to stop
// if one is running already.
- (void)startWithPlaylist:(NSString *)playlist fromController:(UIViewController *)controller;
- (void)stop; // What is saved stays

// For UYEPlaylistProgressPage. The videos of the last playlist are kept until the next one is read.
@property (nonatomic, readonly) UYEMediaKind kind;
@property (nonatomic, copy, readonly) NSArray<NSString *> *videoIDs;
@property (nonatomic, readonly) double progress; // Of all videos, 0 to 1
- (void)retryFailed;
@end

// The progress of UYEPlaylistDownloader
@interface UYEPlaylistProgressPage : UIViewController
+ (void)presentFrom:(UIViewController *)controller;
@end

// The playlists whose pages the app has opened. That is how those that need a login are read, without
// using the login: the app loads them, and only the IDs of their videos are remembered.
// Main thread only, unless noted.
@interface UYEOpenPlaylist : NSObject
+ (void)addPage:(NSData *)data; // Any thread, a response that the app got
+ (void)setPage:(nullable UIViewController *)page ofPlaylist:(NSString *)playlistID; // nil once it is closed
+ (nullable UIViewController *)pageOfPlaylist:(NSString *)playlistID;
// The app loads long ones in parts, so this scrolls to the end. The progress handler returns NO to cancel it,
// the completion isn't called then.
+ (void)readPlaylist:(NSString *)playlistID
            progress:(BOOL (^)(NSUInteger count))progress
          completion:(void (^)(NSArray<NSString *> *videoIDs))completion;
@end

NS_ASSUME_NONNULL_END
