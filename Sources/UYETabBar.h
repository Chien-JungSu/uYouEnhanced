#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The system's tab bar, whose glass flows from tab to tab. It lies above the floating tab bar of the
// app and has the same items, the app still does everything else. If the app's bar isn't as expected,
// it stays visible instead.
@interface UYETabBar : UITabBar
+ (void)updateInPivotBar:(UIView *)pivotBar;
// Shortly after now, the photo of the account is loaded later
+ (void)updateLaterInPivotBar:(UIView *)pivotBar;
// Only what the tabs show, without a new layout
+ (void)updateItemsInPivotBar:(UIView *)pivotBar;
// The themes give the whole bar their color
+ (void)removeBackgroundOfPivotBar:(UIView *)pivotBar;
// Where it is visible, it is larger than that
+ (BOOL)pivotBar:(UIView *)pivotBar containsPoint:(CGPoint)point;
// The space beside its glass, for what floats above it
+ (CGFloat)margin;
@end

NS_ASSUME_NONNULL_END
