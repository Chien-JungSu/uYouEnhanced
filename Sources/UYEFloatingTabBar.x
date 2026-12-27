#import "uYouPlus.h"
#import "UYEGlass.h"
#import "UYETabBar.h"
#import <YouTubeHeader/YTPivotBarItemView.h>

@interface YTFloatingPivotBarView : UIView
@end

// The app has a floating tab bar, and its player and pages know about it. The server decides who gets it.
%group FloatingBar
%hook YTColdConfig
- (BOOL)mainAppCoreClientIosEnablePositionedFloatyBars {
    return YES;
}
%end
%end

// What some parts of the code that it shares with YouTube Music read instead
%group FloatingBarExperiment
%hook YTFloatingBarExperiment
+ (BOOL)enableFloatingBottomBar {
    return YES;
}
%end
%end

%group FloatingBarCoreConfig
%hook YTColdConfigCrossPlatformCoreClientGlobalConfigImpl
- (BOOL)iosEnableFloatingBottomBar {
    return YES;
}
%end
%end

// The setting only knows the old bar
static void removeHomeTab(id renderer) {
    if (!IS_ENABLED(kHideHomeTab) || ![renderer respondsToSelector:@selector(itemsArray)]) return;
    NSMutableArray<YTIPivotBarSupportedRenderers *> *items = [(YTIPivotBarRenderer *)renderer itemsArray];
    if (![items isKindOfClass:[NSMutableArray class]] || items.count < 2) return;
    NSUInteger index = [items indexOfObjectPassingTest:^BOOL(YTIPivotBarSupportedRenderers *item, NSUInteger position, BOOL *stop) {
        if (![item respondsToSelector:@selector(pivotBarItemRenderer)]) return NO;
        return [item.pivotBarItemRenderer.pivotIdentifier isEqualToString:@"FEwhat_to_watch"];
    }];
    if (index != NSNotFound) [items removeObjectAtIndex:index];
}

%group TabBar
%hook YTFloatingPivotBarView
- (void)layoutSubviews {
    %orig;
    [UYETabBar updateInPivotBar:self];
}

- (void)setBackgroundColor:(UIColor *)color {
    %orig;
    [UYETabBar removeBackgroundOfPivotBar:self];
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return %orig || [UYETabBar pivotBar:self containsPoint:point];
}
%end
%end

%group TabBarRenderer
%hook YTFloatingPivotBarView
- (void)setRenderer:(id)renderer {
    removeHomeTab(renderer);
    %orig;
    [UYETabBar updateLaterInPivotBar:self];
}
%end
%end

%group TabBarSelection
%hook YTFloatingPivotBarView
- (void)selectItemWithPivotIdentifier:(NSString *)identifier {
    %orig;
    [UYETabBar updateInPivotBar:self];
}
%end
%end

%group TabBarStyle
%hook YTFloatingPivotBarView
- (void)setPivotBarItemStyle:(int)style pivotIdentifier:(NSString *)identifier {
    %orig;
    [self setNeedsLayout];
}
%end
%end

%group TabBarPageStyle
%hook YTFloatingPivotBarView
- (void)pageStyleDidChange:(NSInteger)pageStyle {
    %orig;
    [self setNeedsLayout];
}
%end
%end

// Something new, or another icon
%group TabBarItem
%hook YTPivotBarItemView
- (void)layoutSubviews {
    %orig;
    for (UIView *view = self.superview; view && ![view isKindOfClass:[UIWindow class]]; view = view.superview) {
        if (![view isKindOfClass:%c(YTFloatingPivotBarView)]) continue;
        [UYETabBar updateItemsInPivotBar:view];
        break;
    }
}
%end
%end

%ctor {
    if (!UYEGlass.isTabBarEnabled) return;
    if ([%c(YTColdConfig) instancesRespondToSelector:@selector(mainAppCoreClientIosEnablePositionedFloatyBars)]) %init(FloatingBar);
    if ([%c(YTFloatingBarExperiment) respondsToSelector:@selector(enableFloatingBottomBar)]) %init(FloatingBarExperiment);
    if ([%c(YTColdConfigCrossPlatformCoreClientGlobalConfigImpl) instancesRespondToSelector:@selector(iosEnableFloatingBottomBar)]) %init(FloatingBarCoreConfig);

    Class barClass = %c(YTFloatingPivotBarView);
    if (!barClass) return;
    %init(TabBar);
    if ([barClass instancesRespondToSelector:@selector(setRenderer:)]) %init(TabBarRenderer);
    if ([barClass instancesRespondToSelector:@selector(selectItemWithPivotIdentifier:)]) %init(TabBarSelection);
    if ([barClass instancesRespondToSelector:@selector(setPivotBarItemStyle:pivotIdentifier:)]) %init(TabBarStyle);
    if ([barClass instancesRespondToSelector:@selector(pageStyleDidChange:)]) %init(TabBarPageStyle);
    if (%c(YTPivotBarItemView)) %init(TabBarItem);
}
