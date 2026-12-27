#import "UYEConnectionNotice.h"
#import "uYouPlus.h"
#import "UYEGlass.h"
#import "UYEOfflineMode.h"

typedef NS_ENUM(NSInteger, UYEConnectionState) {
    UYEConnectionOnline,
    UYEConnectionLost,
    UYEConnectionTurnedOff // Offline mode
};

static const NSTimeInterval kDelay = 0.5; // It may only change for a moment
static const NSTimeInterval kDuration = 3;
static const NSTimeInterval kLongDuration = 6; // If it can be tapped
static const CGFloat kTopMargin = 6;
static const CGFloat kHeight = 40;

static UYEConnectionState shownState;
static UIView *notice;
static BOOL opensDownloads; // The notice that is shown
static NSUInteger changeCount;

@implementation UYEConnectionNotice

+ (UYEConnectionState)state {
    if (UYEOfflineMode.isOn) return UYEConnectionTurnedOff;
    return UYEOfflineMode.isConnected ? UYEConnectionOnline : UYEConnectionLost;
}

+ (void)start {
    shownState = [self state];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(didChange) name:UYEOfflineModeDidChange object:nil];
    [center addObserver:self selector:@selector(didChange) name:UIApplicationDidBecomeActiveNotification object:nil];
}

+ (void)didChange {
    NSUInteger count = ++changeCount;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (count == changeCount) [self showIfNeeded];
    });
}

+ (UIWindow *)window {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return nil;
}

// Otherwise once the app is active
+ (void)showIfNeeded {
    UYEConnectionState state = [self state];
    if (state == shownState) return;
    UIWindow *window = [self window];
    if (!window) return;
    shownState = state;

    [self hide:notice];
    NSString *text = LOC(@"UYE_BACK_ONLINE");
    // While offline mode is on the user already is there
    opensDownloads = state == UYEConnectionLost && UYEOfflineMode.canOpenDownloads;
    if (state == UYEConnectionLost) text = opensDownloads ? LOC(@"UYE_NO_CONNECTION_SHOW_DOWNLOADS") : LOC(@"UYE_NO_CONNECTION");
    if (state == UYEConnectionTurnedOff) text = LOC(@"UYE_OFFLINE_MODE_ON");
    UIView *view = [self viewWithText:text icon:state == UYEConnectionOnline ? @"wifi" : @"wifi.slash"];
    notice = view;
    [window addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.topAnchor constant:kTopMargin],
        [view.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [view.widthAnchor constraintLessThanOrEqualToAnchor:window.widthAnchor constant:-40]
    ]];
    [window layoutIfNeeded];

    view.transform = [self hiddenTransformOfView:view];
    [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        view.transform = CGAffineTransformIdentity;
    } completion:nil];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((opensDownloads ? kLongDuration : kDuration) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self hide:view];
    });
}

// Above the screen
+ (CGAffineTransform)hiddenTransformOfView:(UIView *)view {
    return CGAffineTransformMakeTranslation(0, -view.center.y - CGRectGetHeight(view.bounds));
}

+ (UIView *)viewWithText:(NSString *)text icon:(NSString *)icon {
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:icon withConfiguration:configuration]];
    iconView.tintColor = UYETheme.textColor;
    [iconView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [iconView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    label.textColor = UYETheme.textColor;

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, label]];
    content.alignment = UIStackViewAlignmentCenter;
    content.spacing = 8;

    UIView *view = [UYEGlass viewAround:content insets:UIEdgeInsetsMake(0, 18, 0, 18)];
    if (!view) {
        view = [[UIView alloc] init];
        view.translatesAutoresizingMaskIntoConstraints = NO;
        view.backgroundColor = UYETheme.raisedColor;
        view.layer.cornerRadius = kHeight / 2;
        // On a page with the same color
        view.layer.shadowColor = [UIColor blackColor].CGColor;
        view.layer.shadowOpacity = 0.25;
        view.layer.shadowRadius = 8;
        view.layer.shadowOffset = CGSizeMake(0, 2);
        content.translatesAutoresizingMaskIntoConstraints = NO;
        [view addSubview:content];
        [NSLayoutConstraint activateConstraints:@[
            [content.topAnchor constraintEqualToAnchor:view.topAnchor],
            [content.bottomAnchor constraintEqualToAnchor:view.bottomAnchor],
            [content.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:18],
            [content.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-18]
        ]];
    }
    [UYETheme applyToView:view];
    [view.heightAnchor constraintEqualToConstant:kHeight].active = YES;
    [view addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(didTap:)]];
    return view;
}

+ (void)didTap:(UITapGestureRecognizer *)recognizer {
    if (recognizer.view == notice && opensDownloads && UYEOfflineMode.isOffline) [UYEOfflineMode openDownloads];
    [self hide:recognizer.view];
}

+ (void)hide:(UIView *)view {
    if (!view.superview) return;
    if (view == notice) notice = nil;
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState animations:^{
        view.transform = [self hiddenTransformOfView:view];
    } completion:^(BOOL finished) {
        [view removeFromSuperview];
    }];
}

@end
