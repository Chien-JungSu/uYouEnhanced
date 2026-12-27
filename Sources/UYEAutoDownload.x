#import "uYouPlus.h"
#import "UYEAutoDownloader.h"
#import "UYEFeatures.h"
#import "UYTLog.h"
#import <YouTubeHeader/YTPlayerViewController.h>

static void playerDidUpdate(YTPlayerViewController *player) {
    if (IS_ENABLED(kUYEAutoDownload)) [[UYEAutoDownloader sharedInstance] playerDidUpdate:player];
}

%group gTime
%hook YTPlayerViewController
- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    playerDidUpdate(self);
}
%end
%end

// Some versions only call this one
%group gMutatedTime
%hook YTPlayerViewController
- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    playerDidUpdate(self);
}
%end
%end

%ctor {
    Class playerClass = %c(YTPlayerViewController);
    BOOL hasTime = [playerClass instancesRespondToSelector:@selector(singleVideo:currentVideoTimeDidChange:)];
    BOOL hasMutatedTime = [playerClass instancesRespondToSelector:@selector(potentiallyMutatedSingleVideo:currentVideoTimeDidChange:)];
    if (hasTime) %init(gTime);
    if (hasMutatedTime) %init(gMutatedTime);
    if (!hasTime && !hasMutatedTime) UYTDebugWarn(@"[UYEAutoDownloader] The player doesn't tell its time, nothing can be downloaded automatically");

    // Has to know what is saved before the user deletes something
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
        if (IS_ENABLED(kUYEAutoDownload)) [UYEAutoDownloader sharedInstance];
    }];
}
