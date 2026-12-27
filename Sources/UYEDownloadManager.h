#import <Foundation/Foundation.h>
#import "UYEOfflineLibrary.h"
#import "UYEVideoResolver.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, UYEDownloadSource) {
    UYEDownloadSourceManual,
    UYEDownloadSourceAuto,
    UYEDownloadSourcePlaylist
};

typedef NS_ENUM(NSInteger, UYEDownloadState) {
    UYEDownloadStateQueued,            // Waits for others to finish
    UYEDownloadStateWaitingForNetwork, // No connection, offline mode, or mobile data isn't allowed
    UYEDownloadStateResolving,
    UYEDownloadStateDownloading,
    UYEDownloadStateProcessing,        // Merging or converting
    UYEDownloadStatePaused,            // By the user
    UYEDownloadStateFailed,            // See error
    UYEDownloadStateFinished           // See item, no longer in the list
};

@interface UYEDownloadRequest : NSObject <NSCopying>
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic) UYEMediaKind kind;
@property (nonatomic) BOOL isShort;
// The best quality up to this height, 0 for the setting kUYEDownloadHeight. Ignored if optionID is found.
@property (nonatomic) NSInteger maximumHeight;
@property (nonatomic, copy, nullable) NSString *optionID; // Of the UYEQualityOption that was chosen
@property (nonatomic, copy, nullable) NSString *folder;   // Created if needed, nil for the default folder
@property (nonatomic) UYEDownloadSource source;
@property (nonatomic) BOOL allowsCellular; // For this one, even if kUYECellularDownload is off
// As the app shows them, in the user's language. Those of YouTube's response are used if they are missing.
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *author;
@property (nonatomic, copy, nullable) NSURL *thumbnailURL;
// Used once if it is recent, instead of resolving again
@property (nonatomic, strong, nullable) UYEVideoInfo *info;
+ (instancetype)requestWithVideoID:(NSString *)videoID kind:(UYEMediaKind)kind;
@end

@interface UYEDownload : NSObject
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy, readonly) UYEDownloadRequest *request;
@property (nonatomic, readonly) UYEDownloadState state;
@property (nonatomic, copy, readonly) NSString *title; // The video ID if unknown
@property (nonatomic, copy, readonly, nullable) NSString *author;
@property (nonatomic, copy, readonly, nullable) NSURL *thumbnailURL;
@property (nonatomic, copy, readonly, nullable) NSString *qualityLabel; // "1080p60", nil until resolved
@property (nonatomic, readonly) double progress; // 0 to 1, of the current state while processing
@property (nonatomic, readonly) long long receivedBytes;
@property (nonatomic, readonly) long long expectedBytes; // 0 if unknown
@property (nonatomic, readonly) double bytesPerSecond;   // Over the last seconds
@property (nonatomic, strong, readonly, nullable) NSError *error; // With a message for the user
@property (nonatomic, strong, readonly, nullable) UYEOfflineItem *item; // Once finished
@end

// Object: the UYEDownload, nil if the list itself changed. A state changed, or something was added or removed.
extern NSNotificationName const UYEDownloadsDidChange;
// Object: the UYEDownload. At most a few times a second.
extern NSNotificationName const UYEDownloadDidProgress;
// Object: the UYEDownload, whose state is finished or failed
extern NSNotificationName const UYEDownloadDidEnd;

// Downloads videos into UYEOfflineLibrary: in several parts at once, continuing after interruptions and
// restarts of the app. Doesn't use uYou. Everything is called, and notifies, on the main thread.
@interface UYEDownloadManager : NSObject
+ (instancetype)sharedManager;
@property (nonatomic, copy, readonly) NSArray<UYEDownload *> *downloads; // Without finished ones, oldest first
@property (nonatomic, readonly) NSUInteger activeCount; // Not paused and not failed

// Returns the existing one if the same video and kind is already in the list
- (UYEDownload *)addRequest:(UYEDownloadRequest *)request;
- (nullable UYEDownload *)downloadForVideoID:(NSString *)videoID kind:(UYEMediaKind)kind;

- (void)pause:(UYEDownload *)download;
- (void)resume:(UYEDownload *)download; // Also tries a failed one again
- (void)cancel:(UYEDownload *)download; // Also removes a failed one
- (void)pauseAll;
- (void)resumeAll;
- (void)cancelDownloads:(NSArray<UYEDownload *> *)downloads;

// Tells it that kUYECellularDownload or the network changed. UYEOfflineModeDidChange is observed anyway.
- (void)settingsDidChange;
@end

NS_ASSUME_NONNULL_END
