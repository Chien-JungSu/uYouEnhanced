#import <Foundation/Foundation.h>

// Settings of the downloader, the offline library, Liquid Glass and offline mode, all in the standard
// user defaults. Their defaults are registered before any %ctor runs, so IS_ENABLED(key) and
// -integerForKey: are right even if the user never opened the settings.

static NSString *const kUYELiquidGlass = @"uyeLiquidGlass_enabled";            // YES, iOS 26 and later
static NSString *const kUYEGlassTabBar = @"uyeGlassTabBar_enabled";            // YES, needs kUYELiquidGlass
static NSString *const kUYEDownloadsTab = @"uyeDownloadsTab_enabled";          // YES
static NSString *const kUYEPlaylistButton = @"uyePlaylistButton_enabled";      // YES
static NSString *const kUYEAutoDownload = @"uyeAutoDownload_enabled";          // NO
static NSString *const kUYEAutoDownloadAudio = @"uyeAutoDownloadAudio_enabled"; // NO, only the audio
static NSString *const kUYECellularDownload = @"uyeCellularDownload_enabled";  // NO, see UYEDownloadRequest.allowsCellular
static NSString *const kUYEOfflineMode = @"uyeOfflineMode_enabled";            // NO, use UYEOfflineMode.isOn
static NSString *const kUYEDownloadHeight = @"uyeDownloadHeight";              // 1080, for downloads that don't ask

// The browse ID and pivot identifier of the downloads tab
static NSString *const kUYEDownloadsBrowseID = @"FEuye_downloads";
