#import "UYEFeatures.h"

@interface UYEFeatures : NSObject
@end

@implementation UYEFeatures

// The runtime calls this before the constructors of the library, where the hooks are set up
+ (void)load {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        kUYELiquidGlass: @YES,
        kUYEGlassTabBar: @YES,
        kUYEDownloadsTab: @YES,
        kUYEPlaylistButton: @YES,
        kUYEAutoDownload: @NO,
        kUYEAutoDownloadAudio: @NO,
        kUYECellularDownload: @NO,
        kUYEOfflineMode: @NO,
        kUYEDownloadHeight: @1080,
    }];
}

@end
