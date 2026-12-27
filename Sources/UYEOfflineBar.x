#import "UYEOfflinePlayer.h"
#import "UYEGlass.h"
#import "UYETabBar.h"
#import "UYTLog.h"
#import "uYouPlus.h"

static const CGFloat kHeight = 64;
static const CGFloat kFloatingHeight = 58;
static const CGFloat kSpacing = 8; // Around a floating one
static const CGFloat kGlassMargin = 14; // Without the glass tab bar
static const CGFloat kMaximumWidth = 560; // Of a floating one
static const CGFloat kButtonSize = 44;
static const NSInteger kIdleFrameRate = 12; // Enough to notice that something moves

@interface UYEOfflineBar ()
+ (void)follow;
@end

#pragma mark - View

@interface UYEOfflineBarView : UIView
@property (nonatomic, strong) UIVisualEffectView *glass;
@property (nonatomic, strong) UIView *infoView; // Changes with swipes
@property (nonatomic, strong) UIView *videoArea;
@property (nonatomic, strong) UIImageView *coverView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *authorLabel;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UYEOfflineItem *shownItem;
@property (nonatomic) BOOL isFloating;
@end

@implementation UYEOfflineBarView

- (UIButton *)buttonWithIcon:(NSString *)icon size:(CGFloat)size label:(NSString *)label action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium];
    [button setPreferredSymbolConfiguration:configuration forImageInState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = UYETheme.textColor;
    button.accessibilityLabel = label;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:kButtonSize].active = YES;
    [button.heightAnchor constraintEqualToConstant:kButtonSize].active = YES;
    return button;
}

- (UILabel *)labelWithSize:(CGFloat)size weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    // The bar has a fixed height
    label.font = [[UIFontMetrics defaultMetrics] scaledFontForFont:[UIFont systemFontOfSize:size weight:weight] maximumPointSize:size * 1.2];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    [UYETheme applyToView:self];

    UIView *content = self;
    self.glass = [UYEGlass viewWithRadius:0];
    if (self.glass) {
        self.glass.translatesAutoresizingMaskIntoConstraints = YES;
        self.glass.frame = self.bounds;
        self.glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:self.glass];
        content = self.glass.contentView;
    } else {
        self.backgroundColor = UYETheme.raisedColor;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.clipsToBounds = YES;
    }

    self.videoArea = [[UIView alloc] init];
    self.videoArea.clipsToBounds = YES;
    self.videoArea.layer.cornerRadius = self.glass ? 10 : 6;
    self.videoArea.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.2];
    self.coverView = [[UIImageView alloc] initWithFrame:self.videoArea.bounds];
    self.coverView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.coverView.tintColor = [UIColor grayColor];
    [self.videoArea addSubview:self.coverView];

    self.titleLabel = [self labelWithSize:15 weight:UIFontWeightMedium color:UYETheme.textColor];
    self.authorLabel = [self labelWithSize:13 weight:UIFontWeightRegular color:UYETheme.secondaryTextColor];
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.authorLabel]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 1;
    UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[self.videoArea, labels]];
    info.alignment = UIStackViewAlignmentCenter;
    info.spacing = 12;
    info.isAccessibilityElement = YES;
    info.accessibilityTraits = UIAccessibilityTraitButton;
    info.translatesAutoresizingMaskIntoConstraints = NO;
    self.infoView = info;
    UIView *infoArea = [[UIView alloc] init]; // Where it disappears at the edges
    infoArea.clipsToBounds = YES;
    [infoArea setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    [infoArea addSubview:info];

    self.playButton = [self buttonWithIcon:@"play.fill" size:21 label:LOC(@"UYE_PLAYER_PLAY") action:@selector(togglePlaying)];
    UIButton *closeButton = [self buttonWithIcon:@"xmark" size:17 label:LOC(@"UYE_PLAYER_CLOSE") action:@selector(close)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[infoArea, self.playButton, closeButton]];
    stack.alignment = UIStackViewAlignmentCenter;
    [stack setCustomSpacing:8 afterView:infoArea];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:stack];

    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
    self.progressView.progressTintColor = UYETheme.accentColor;
    self.progressView.trackTintColor = [UIColor colorWithWhite:0.5 alpha:0.25];
    self.progressView.isAccessibilityElement = NO;
    self.progressView.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.progressView];

    BOOL isGlass = self.glass != nil;
    // Before it has its size
    NSLayoutConstraint *trailing = [stack.trailingAnchor constraintEqualToAnchor:content.safeAreaLayoutGuide.trailingAnchor constant:isGlass ? -10 : -4];
    NSLayoutConstraint *progressTrailing = [self.progressView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:isGlass ? -28 : 0];
    trailing.priority = progressTrailing.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:content.safeAreaLayoutGuide.leadingAnchor constant:isGlass ? 16 : 12],
        trailing,
        [stack.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [info.topAnchor constraintEqualToAnchor:infoArea.topAnchor],
        [info.bottomAnchor constraintEqualToAnchor:infoArea.bottomAnchor],
        [info.leadingAnchor constraintEqualToAnchor:infoArea.leadingAnchor],
        [info.trailingAnchor constraintEqualToAnchor:infoArea.trailingAnchor],
        [self.videoArea.widthAnchor constraintEqualToConstant:isGlass ? 64 : 75],
        [self.videoArea.heightAnchor constraintEqualToConstant:isGlass ? 36 : 42],
        [self.progressView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:isGlass ? 28 : 0],
        progressTrailing,
        [self.progressView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:isGlass ? -3 : 0]
    ]];

    [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(openPage)]];
    for (NSNumber *direction in @[@(UISwipeGestureRecognizerDirectionUp), @(UISwipeGestureRecognizerDirectionLeft), @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(didSwipe:)];
        swipe.direction = direction.unsignedIntegerValue;
        [self addGestureRecognizer:swipe];
    }
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshTime) name:UYEOfflinePlayerDidProgress object:nil];
    return self;
}

- (void)setIsFloating:(BOOL)isFloating {
    if (isFloating == _isFloating) return;
    _isFloating = isFloating;
    if (!self.glass) self.layer.cornerRadius = isFloating ? 14 : 0;
}

- (void)refresh {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    UYEOfflineItem *item = player.currentItem;
    if (item && item != self.shownItem) {
        UIImage *cover = [item loadCover];
        self.coverView.image = cover ?: [UIImage systemImageNamed:item.isVideo ? @"film" : @"music.note"];
        self.coverView.contentMode = cover ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
        self.titleLabel.text = item.title;
        self.authorLabel.text = item.author;
        self.authorLabel.hidden = item.author.length == 0;
        self.infoView.accessibilityLabel = item.author.length > 0 ? [NSString stringWithFormat:@"%@, %@", item.title, item.author] : item.title;
        self.shownItem = item;
    }
    [self.playButton setImage:[UIImage systemImageNamed:player.isPlaying ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
    self.playButton.accessibilityLabel = player.isPlaying ? LOC(@"UYE_PLAYER_PAUSE") : LOC(@"UYE_PLAYER_PLAY");
    [self refreshTime];

    // There is only one view with the video, the page has it while it is open
    UIView *videoView = player.videoView;
    BOOL showsVideo = item.isVideo && !UYEOfflinePlayerPage.isVisible && !player.isPictureInPictureActive && !player.isPlayingExternally && !player.error;
    if (showsVideo && videoView.superview != self.videoArea) {
        videoView.frame = self.videoArea.bounds;
        videoView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.videoArea insertSubview:videoView belowSubview:self.coverView];
    }
    self.coverView.hidden = showsVideo;
}

- (void)refreshTime {
    if (!self.window) return;
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    self.progressView.progress = player.duration > 0 ? player.currentTime / player.duration : 0;
}

- (void)togglePlaying {
    [[UYEOfflinePlayer sharedInstance] togglePlaying];
}

- (void)close {
    [[UYEOfflinePlayer sharedInstance] deactivate];
}

- (void)openPage {
    UIViewController *controller = self.window.rootViewController;
    if (controller) [UYEOfflinePlayerPage presentFrom:controller];
}

// Left and right for another one, up for the page
- (void)didSwipe:(UISwipeGestureRecognizer *)swipe {
    if (swipe.direction == UISwipeGestureRecognizerDirectionUp) {
        [self openPage];
        return;
    }
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    BOOL isNext = swipe.direction == UISwipeGestureRecognizerDirectionLeft;
    if (isNext ? player.queue.count < 2 : !player.previousItem) return;

    CATransition *transition = [CATransition animation];
    transition.type = kCATransitionPush;
    transition.subtype = isNext ? kCATransitionFromRight : kCATransitionFromLeft;
    transition.duration = 0.25;
    transition.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [self.infoView.layer addAnimation:transition forKey:@"swipe"];
    if (isNext) {
        [player playNext];
    } else {
        [player playPreviousItem];
    }
}

@end

#pragma mark - The app's bars

@interface YTPivotBarView : UIView
@end

@interface YTFloatingPivotBarView : UIView
@end

@interface YTNGWatchMiniBarView : UIView
@end

@interface YTWatchMiniBarViewController : UIViewController
@end

@interface YTWatchFloatingMiniplayerViewController : UIViewController
@end

@protocol UYEAppBar
- (UIView *)contentView;
- (BOOL)isVisible;
@end

static NSHashTable<UIView *> *tabBars;
static NSHashTable *miniPlayers; // Views and view controllers
static UYEOfflineBarView *bar;
static CADisplayLink *displayLink;
static CGRect barFrame;
static CGFloat barAlpha;

static void addTabBar(UIView *tabBar) {
    if (!tabBars) tabBars = [NSHashTable weakObjectsHashTable];
    [tabBars addObject:tabBar];
}

static void addMiniPlayer(id player) {
    if (!miniPlayers) miniPlayers = [NSHashTable weakObjectsHashTable];
    [miniPlayers addObject:player];
}

// Where it is on the screen right now, also while it is animated
static CGRect currentFrame(UIView *view, UIView *container) {
    CALayer *layer = view.layer.presentationLayer ?: view.layer;
    CALayer *containerLayer = view.layer.presentationLayer ? container.layer.presentationLayer : container.layer;
    if (!containerLayer) return [view convertRect:view.bounds toView:container];
    return [layer convertRect:layer.bounds toLayer:containerLayer];
}

// With the views it is in
static CGFloat currentAlpha(UIView *view, UIView *container) {
    CGFloat alpha = 1;
    for (; view && view != container; view = view.superview) {
        if (view.hidden) return 0;
        alpha *= (view.layer.presentationLayer ?: view.layer).opacity;
    }
    return alpha;
}

static BOOL isFloatingTabBar(UIView *tabBar) {
    return [tabBar isKindOfClass:%c(YTFloatingPivotBarView)];
}

// The view that has the size of a page and contains the tab bar somewhere
static UIView *containerOf(UIView *tabBar, UIView **branch) {
    CGFloat height = CGRectGetHeight(tabBar.window.bounds) * 0.6;
    *branch = tabBar;
    for (UIView *view = tabBar.superview; view; view = view.superview) {
        if (CGRectGetHeight(view.bounds) >= height || [view.superview isKindOfClass:[UIWindow class]]) return view;
        *branch = view;
    }
    return nil;
}

static CGRect frameOfTabBar(UIView *tabBar, UIView *container) {
    // The floating one is larger than what is visible of it
    UIView *view = tabBar;
    if (isFloatingTabBar(tabBar) && [tabBar respondsToSelector:@selector(contentView)]) {
        UIView *contentView = [(id<UYEAppBar>)tabBar contentView];
        if ([contentView isKindOfClass:[UIView class]] && CGRectGetHeight(contentView.bounds) > 0) view = contentView;
    }
    CGRect frame = currentFrame(view, container);
    for (UIView *subview in tabBar.subviews) {
        if (![subview isKindOfClass:[UYETabBar class]] || subview.hidden) continue;
        CGFloat top = MIN(CGRectGetMinY(frame), CGRectGetMinY(currentFrame(subview, container)));
        frame.size.height += CGRectGetMinY(frame) - top;
        frame.origin.y = top;
    }
    return frame;
}

// Its view can also fill the screen, with the player somewhere in it
static CGRect frameOfMiniPlayer(UIView *view, UIView *container, NSInteger depth) {
    if (view.hidden || view.layer.opacity < 0.05 || view == bar) return CGRectNull;
    CGRect frame = currentFrame(view, container);
    CGFloat height = CGRectGetHeight(frame);
    if (height < 30 || CGRectGetWidth(frame) < 100) return CGRectNull;
    if (height < CGRectGetHeight(container.bounds) * 0.45) return CGRectIntersectsRect(frame, container.bounds) ? frame : CGRectNull;
    if (depth == 0) return CGRectNull;
    for (UIView *subview in view.subviews.reverseObjectEnumerator) {
        CGRect found = frameOfMiniPlayer(subview, container, depth - 1);
        if (!CGRectIsNull(found)) return found;
    }
    return CGRectNull;
}

#pragma mark - Position

@implementation UYEOfflineBar

+ (UIView *)view {
    return bar;
}

+ (UIView *)currentTabBar {
    UIView *result;
    CGFloat resultAlpha = -1;
    for (UIView *tabBar in tabBars) {
        if (!tabBar.window) continue;
        CGFloat alpha = currentAlpha(tabBar, nil);
        BOOL isBetter = alpha > resultAlpha || (alpha == resultAlpha && isFloatingTabBar(tabBar)); // One can be in the other
        if (!isBetter) continue;
        result = tabBar;
        resultAlpha = alpha;
    }
    return result;
}

+ (BOOL)floatsAbove:(UIView *)tabBar {
    return UYEGlass.isEnabled || isFloatingTabBar(tabBar);
}

+ (CGFloat)visibleHeight {
    if (![UYEOfflinePlayer sharedInstance].isActive) return 0;
    return [self floatsAbove:[self currentTabBar]] ? kFloatingHeight + kSpacing : kHeight;
}

+ (void)update {
    if (![UYEOfflinePlayer sharedInstance].isActive) {
        [displayLink invalidate];
        displayLink = nil;
        [bar removeFromSuperview];
        bar = nil;
        return;
    }
    if (!bar) {
        bar = [[UYEOfflineBarView alloc] initWithFrame:CGRectMake(0, 0, 320, kHeight)];
        barFrame = CGRectNull;
        barAlpha = -1;
    }
    if (!displayLink) {
        // Nothing else tells when the app moves its bars
        displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(follow)];
        displayLink.preferredFramesPerSecond = kIdleFrameRate;
        [displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    [self follow];
    [bar refresh];
}

+ (void)follow {
    UIView *tabBar = [self currentTabBar];
    UIView *branch = nil;
    UIView *container = tabBar ? containerOf(tabBar, &branch) : nil;
    if (!container) {
        // Without a tab bar it is at the bottom
        container = bar.superview.window ? bar.superview : [self mainWindow].rootViewController.viewIfLoaded;
        tabBar = nil;
        branch = nil;
    }
    if (!container) return;

    // The app's player covers it like the tab bar when it opens
    NSArray<UIView *> *subviews = container.subviews;
    if (bar.superview != container || (branch && [subviews indexOfObjectIdenticalTo:bar] < [subviews indexOfObjectIdenticalTo:branch])) {
        if (branch) {
            [container insertSubview:bar aboveSubview:branch];
        } else {
            [container addSubview:bar];
        }
    }

    CGFloat alpha;
    CGRect frame = [self frameAboveTabBar:tabBar container:container alpha:&alpha];
    BOOL isMoving = !CGRectEqualToRect(frame, barFrame) || fabs(alpha - barAlpha) > 0.01;
    displayLink.preferredFramesPerSecond = isMoving ? 0 : kIdleFrameRate;
    if (!isMoving) return;
    barFrame = frame;
    barAlpha = alpha;
    bar.isFloating = [self floatsAbove:tabBar];
    bar.frame = frame;
    bar.alpha = alpha;
    bar.hidden = alpha < 0.05;
    bar.userInteractionEnabled = alpha > 0.5;
}

+ (CGRect)frameAboveTabBar:(UIView *)tabBar container:(UIView *)container alpha:(CGFloat *)alpha {
    CGRect bounds = container.bounds;
    CGRect area = bounds;
    BOOL isFloating = [self floatsAbove:tabBar];
    CGFloat bottom = CGRectGetMaxY(bounds) - container.safeAreaInsets.bottom;
    *alpha = 1;

    if (tabBar) {
        CGRect frame = frameOfTabBar(tabBar, container);
        *alpha = currentAlpha(tabBar, container);
        if (CGRectGetHeight(frame) > CGRectGetWidth(frame)) {
            // Beside the page on iPads
            CGFloat width = CGRectGetWidth(frame);
            if (CGRectGetMidX(frame) < CGRectGetMidX(bounds)) area.origin.x += width;
            area.size.width -= width;
        } else if (CGRectGetHeight(frame) > 0) {
            // Disappears with it, for example below the app's player
            CGFloat visiblePart = (CGRectGetMaxY(bounds) - CGRectGetMinY(frame)) / CGRectGetHeight(frame);
            *alpha *= MIN(MAX((visiblePart - 0.3) / 0.4, 0), 1);
            bottom = MIN(CGRectGetMinY(frame), CGRectGetMaxY(bounds));
        }
    }

    CGFloat margin = 0;
    if (isFloating) margin = UYEGlass.isTabBarEnabled ? UYETabBar.margin : UYEGlass.isEnabled ? kGlassMargin : kSpacing;
    CGFloat height = isFloating ? kFloatingHeight : kHeight;
    CGFloat width = CGRectGetWidth(area) - 2 * margin;
    if (isFloating) width = MIN(width, kMaximumWidth);
    CGFloat x = CGRectGetMidX(area) - width / 2;
    CGRect frame = CGRectMake(x, bottom - (isFloating ? kSpacing : 0) - height, width, height);

    // Above the app's mini player. One that was moved somewhere else isn't in the way.
    for (id player in miniPlayers) {
        BOOL isController = [player isKindOfClass:[UIViewController class]];
        UIView *view = isController ? ((UIViewController *)player).viewIfLoaded : player;
        if (view.window != container.window || currentAlpha(view, nil) < 0.05) continue;
        if (isController && [player respondsToSelector:@selector(isVisible)] && ![(id<UYEAppBar>)player isVisible]) continue;
        CGRect playerFrame = frameOfMiniPlayer(view, container, 4);
        if (CGRectIsNull(playerFrame) || !CGRectIntersectsRect(CGRectInset(playerFrame, 0, -1), frame)) continue;
        frame.origin.y = MIN(CGRectGetMinY(frame), CGRectGetMinY(playerFrame) - (isFloating ? kSpacing : 0) - height);
    }
    if (CGRectGetMinY(frame) < CGRectGetHeight(bounds) * 0.4) *alpha = 0;

    // Without tiny movements
    CGFloat scale = UIScreen.mainScreen.scale;
    frame.origin.x = round(frame.origin.x * scale) / scale;
    frame.origin.y = round(frame.origin.y * scale) / scale;
    return frame;
}

+ (UIWindow *)mainWindow {
    UIWindow *result;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow || !result) result = window;
        }
    }
    return result;
}

@end

#pragma mark - Hooks

%group TabBar
%hook YTPivotBarView
- (void)layoutSubviews {
    %orig;
    addTabBar(self);
}
%end
%end

%group FloatingTabBar
%hook YTFloatingPivotBarView
- (void)layoutSubviews {
    %orig;
    addTabBar(self);
}
%end
%end

%group MiniBar
%hook YTWatchMiniBarViewController
- (void)viewDidLayoutSubviews {
    %orig;
    addMiniPlayer(self);
}
%end
%end

%group NewMiniBar
%hook YTNGWatchMiniBarView
- (void)layoutSubviews {
    %orig;
    addMiniPlayer(self);
}
%end
%end

%group FloatingMiniPlayer
%hook YTWatchFloatingMiniplayerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    addMiniPlayer(self);
}
%end
%end

%ctor {
    if (%c(YTPivotBarView)) %init(TabBar);
    if (%c(YTFloatingPivotBarView)) %init(FloatingTabBar);
    if (!%c(YTPivotBarView) && !%c(YTFloatingPivotBarView)) UYTDebugWarn(@"[UYEOfflineBar] no tab bar, it will be at the bottom");
    if (%c(YTWatchMiniBarViewController)) %init(MiniBar);
    if (%c(YTNGWatchMiniBarView)) %init(NewMiniBar);
    if (%c(YTWatchFloatingMiniplayerViewController)) %init(FloatingMiniPlayer);
    [[NSNotificationCenter defaultCenter] addObserverForName:UYEOfflinePlayerDidChange object:nil queue:nil usingBlock:^(NSNotification *notification) {
        [UYEOfflineBar update];
    }];
}
