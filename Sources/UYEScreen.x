#import "UYEKeepAlive.h"
#import <UIKit/UIKit.h>

static BOOL staysOn;
static BOOL isWantedByApp; // While it plays something

@implementation UYEScreen

+ (BOOL)staysOn {
    return staysOn;
}

+ (void)setStaysOn:(BOOL)newValue {
    if (newValue == staysOn) return;
    staysOn = newValue;
    [UIApplication sharedApplication].idleTimerDisabled = isWantedByApp; // Applies both, see below
}

@end

%hook UIApplication
- (void)setIdleTimerDisabled:(BOOL)disabled {
    isWantedByApp = disabled;
    %orig(disabled || staysOn);
}

- (BOOL)isIdleTimerDisabled {
    return staysOn ? isWantedByApp : %orig;
}
%end
