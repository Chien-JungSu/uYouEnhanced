#import <UIKit/UIKit.h>
#import "UYEDownloadManager.h"

NS_ASSUME_NONNULL_BEGIN

// A short message of the app at the bottom of the screen. Main thread only.
void UYEShowPageMessage(NSString *message);
NSString *UYEBytesText(long long bytes);

// The picture of a video, 16:9, with what is known about it. Loads it in the background.
@interface UYECoverView : UIView
@property (nonatomic, copy, nullable) NSURL *coverURL; // A file or not
@property (nonatomic, copy, nullable) NSString *placeholderIcon;
@property (nonatomic) NSTimeInterval duration; // Hidden if it is 0
@property (nonatomic) double playedPart; // 0 to 1, for the line at the bottom
- (void)showPlaying:(BOOL)isPlaying isCurrent:(BOOL)isCurrent;
@end

// A running download, or the playlist that is being downloaded
@interface UYEDownloadCell : UITableViewCell
@property (nonatomic, copy, nullable) void (^didTapMain)(void);   // Pause, resume or try again
@property (nonatomic, copy, nullable) void (^didTapCancel)(void);
- (void)showDownload:(UYEDownload *)download;
- (void)showPlaylistWithTitle:(nullable NSString *)title status:(NSString *)status progress:(float)progress;
@end

@interface UYEOfflineItemCell : UITableViewCell
- (void)showItem:(UYEOfflineItem *)item withFolder:(BOOL)showsFolder;
@end

// The title above the running downloads
@interface UYEDownloadsHeader : UITableViewHeaderFooterView
@property (nonatomic, strong, readonly) UILabel *titleLabel;
@property (nonatomic, strong, readonly) UIButton *mainButton;
@property (nonatomic, strong, readonly) UIButton *moreButton;
@end

NS_ASSUME_NONNULL_END
