#import "UYEOfflinePlayer.h"
#import <AVKit/AVKit.h>
#import <Photos/Photos.h>
#import "UYEDownloadCell.h"
#import "UYEGlass.h"
#import "UYEPlayerIcons.h"
#import "UYTLog.h"
#import "uYouPlus.h"

static const CGFloat kButtonSize = 44;
static const CGFloat kPlayButtonSize = 72;
static const CGFloat kPullDistance = 24;
static const NSTimeInterval kSkippedTime = 10;
static const NSTimeInterval kControlsTime = 3; // Until they disappear
static const CGSize kThumbnailSize = {80, 45};

static UIFont *scaledFont(CGFloat size, UIFontWeight weight) {
    return [[UIFontMetrics defaultMetrics] scaledFontForFont:[UIFont systemFontOfSize:size weight:weight] maximumPointSize:size * 1.4];
}

static UILabel *makeLabel(UIFont *font, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.font = font;
    label.textColor = color;
    label.adjustsFontForContentSizeCategory = YES;
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    return label;
}

static UIButton *iconButton(NSString *icon, CGFloat size, UIColor *color, NSString *label, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium];
    [button setPreferredSymbolConfiguration:configuration forImageInState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = color;
    button.accessibilityLabel = label;
    if (action) [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:kButtonSize].active = YES;
    [button.heightAnchor constraintEqualToConstant:kButtonSize].active = YES;
    return button;
}

// Round, and glass if that is enabled
static UIButton *barButton(NSString *icon, UIColor *color, NSString *label, id target, SEL action) {
    if (!UYEGlass.isEnabled) return iconButton(icon, 20, color, label, target, action);
    UIButton *button = [UYEGlass buttonWithTitle:nil icon:icon size:17 isProminent:NO];
    button.accessibilityLabel = label;
    if (action) [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:kButtonSize].active = YES;
    [button.heightAnchor constraintEqualToConstant:kButtonSize].active = YES;
    return button;
}

static void setSelected(UIButton *button, BOOL isSelected) {
    button.accessibilityTraits = UIAccessibilityTraitButton | (isSelected ? UIAccessibilityTraitSelected : 0);
}

static NSString *timeText(NSTimeInterval time) {
    NSInteger seconds = (NSInteger)MAX(0, time);
    if (seconds >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)(seconds / 3600), (long)(seconds / 60 % 60), (long)(seconds % 60)];
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

static NSString *rateText(float rate) {
    return [NSString stringWithFormat:@"%g×", rate];
}

static BOOL isPad(void) {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

static UIImage *placeholder(UYEOfflineItem *item) {
    return [UIImage systemImageNamed:item.isVideo ? @"film" : @"music.note"];
}

static UIColor *averageColor(UIImage *image) {
    if (!image.CGImage) return nil;
    uint8_t pixel[4] = {0};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixel, 1, 1, 8, 4, colorSpace, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(colorSpace);
    if (!context) return nil;
    CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
    CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), image.CGImage);
    CGContextRelease(context);
    return [UIColor colorWithRed:pixel[0] / 255.0 green:pixel[1] / 255.0 blue:pixel[2] / 255.0 alpha:1.0];
}

#pragma mark - Timeline

// The slider with the times, below it or beside it
@interface UYEPlayerTimeline : UIView
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *elapsedLabel;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UIColor *color;
@property (nonatomic, copy) void (^touchHandler)(void); // It begins or ends to be moved
@end

@implementation UYEPlayerTimeline

- (instancetype)initWithColor:(UIColor *)color secondaryColor:(UIColor *)secondaryColor isRow:(BOOL)isRow {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _color = color;

    _slider = [[UISlider alloc] init];
    _slider.minimumTrackTintColor = color;
    _slider.maximumTrackTintColor = [secondaryColor colorWithAlphaComponent:0.3];
    _slider.accessibilityLabel = LOC(@"UYE_PLAYER_POSITION");
    [_slider addTarget:self action:@selector(didSlide) forControlEvents:UIControlEventValueChanged];
    [_slider addTarget:self action:@selector(didTouch) forControlEvents:UIControlEventTouchDown];
    [_slider addTarget:self action:@selector(didEndSliding) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [self updateThumb];

    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    _elapsedLabel = makeLabel(font, secondaryColor);
    _durationLabel = makeLabel(font, secondaryColor);
    for (UILabel *label in @[_elapsedLabel, _durationLabel]) {
        label.adjustsFontForContentSizeCategory = NO;
        label.isAccessibilityElement = NO; // The slider has them
        [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [label setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    }

    UIStackView *stack;
    if (isRow) {
        stack = [[UIStackView alloc] initWithArrangedSubviews:@[_elapsedLabel, _slider, _durationLabel]];
        stack.alignment = UIStackViewAlignmentCenter;
        stack.spacing = 12;
    } else {
        UIStackView *times = [[UIStackView alloc] initWithArrangedSubviews:@[_elapsedLabel, _durationLabel]];
        times.distribution = UIStackViewDistributionEqualSpacing;
        stack = [[UIStackView alloc] initWithArrangedSubviews:@[_slider, times]];
        stack.axis = UILayoutConstraintAxisVertical;
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor]
    ]];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(refresh) name:UYEOfflinePlayerDidProgress object:nil];
    [center addObserver:self selector:@selector(refresh) name:UYEOfflinePlayerDidChange object:nil];
    [center addObserver:self selector:@selector(updateThumb) name:UYEThemeDidChange object:nil];
    [self refresh];
    return self;
}

- (void)updateThumb {
    if (UYEGlass.isEnabled) return; // The system's one is glass
    CGRect rect = CGRectMake(0, 0, 14, 14);
    UIColor *color = [self.color resolvedColorWithTraitCollection:self.traitCollection];
    UIImage *thumb = [[[UIGraphicsImageRenderer alloc] initWithSize:rect.size] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [color setFill];
        [[UIBezierPath bezierPathWithOvalInRect:rect] fill];
    }];
    [self.slider setThumbImage:thumb forState:UIControlStateNormal];
}

- (void)refresh {
    if (self.slider.isTracking) return;
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    NSTimeInterval duration = player.duration;
    self.slider.maximumValue = duration > 0 ? duration : 1;
    self.slider.enabled = duration > 0 && !player.error;
    self.slider.value = duration > 0 ? player.currentTime : 0;
    [self showTime:player.currentTime];
    self.durationLabel.text = timeText(duration);
}

- (void)showTime:(NSTimeInterval)time {
    self.elapsedLabel.text = timeText(time);
    self.slider.accessibilityValue = [NSString stringWithFormat:@"%@ / %@", timeText(time), timeText([UYEOfflinePlayer sharedInstance].duration)];
}

- (void)didTouch {
    if (self.touchHandler) self.touchHandler();
}

- (void)didSlide {
    if (!self.slider.isTracking) {
        [self didEndSliding]; // VoiceOver changes it without touching it
        return;
    }
    [[UYEOfflinePlayer sharedInstance] scrubToTime:self.slider.value];
    [self showTime:self.slider.value];
}

- (void)didEndSliding {
    [[UYEOfflinePlayer sharedInstance] seekToTime:self.slider.value];
    if (self.touchHandler) self.touchHandler();
}

// Easier to hit, and doesn't move the page
- (BOOL)isSliderAtPoint:(CGPoint)point ofView:(UIView *)view {
    return self.window && CGRectContainsPoint(CGRectInset(self.slider.bounds, -10, -10), [self.slider convertPoint:point fromView:view]);
}

@end

#pragma mark - Stage

// The video with its controls, or the cover. Fills the screen or a part of the page.
@interface UYEPlayerStage : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *videoArea;
@property (nonatomic, strong) UIImageView *coverView;
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UILabel *noteLabel; // Why there is no video
@property (nonatomic, strong) UIView *controls;
@property (nonatomic, strong) UIStackView *topBar; // The rest of the page isn't visible in full screen
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *rateButton;
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *fullscreenButton;
@property (nonatomic, strong) UYEPlayerTimeline *timeline;
@property (nonatomic, strong) UIView *spacer;
@property (nonatomic, strong) UIImageView *skipView;
@property (nonatomic) BOOL isFullscreen;
@property (nonatomic) BOOL showsControls;
@property (nonatomic, copy) void (^fullscreenHandler)(void);
@property (nonatomic, copy) void (^controlsHandler)(void); // They appear or disappear
@end

@implementation UYEPlayerStage

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.clipsToBounds = YES;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark; // Everything is above a video
    self.layer.cornerCurve = kCACornerCurveContinuous;

    // Not whiteColor, the low contrast mode changes that
    UIColor *white = [UIColor colorWithWhite:0.98 alpha:1.0];
    self.videoArea = [[UIView alloc] init];
    self.coverView = [[UIImageView alloc] init];
    self.coverView.clipsToBounds = YES;
    self.coverView.tintColor = [UIColor grayColor];
    self.coverView.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.15];
    self.coverView.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:54];
    self.dimView = [[UIView alloc] init];
    self.dimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5];
    self.controls = [[UIView alloc] init];
    for (UIView *view in @[self.videoArea, self.coverView, self.dimView, self.controls]) {
        view.frame = self.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:view];
    }

    self.noteLabel = makeLabel(scaledFont(15, UIFontWeightMedium), white);
    self.noteLabel.numberOfLines = 0;
    self.noteLabel.textAlignment = NSTextAlignmentCenter;
    self.noteLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self insertSubview:self.noteLabel belowSubview:self.controls];

    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    UIButton *previousButton = iconButton(@"backward.end.fill", 24, white, LOC(@"UYE_PLAYER_PREVIOUS"), player, @selector(playPrevious));
    UIButton *nextButton = iconButton(@"forward.end.fill", 24, white, LOC(@"UYE_PLAYER_NEXT"), player, @selector(playNext));
    self.playButton = iconButton(@"play.fill", 38, white, LOC(@"UYE_PLAYER_PLAY"), player, @selector(togglePlaying));
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[previousButton, self.playButton, nextButton]];
    buttons.spacing = 28;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;
    [self.controls addSubview:buttons];

    UIButton *exitButton = barButton(@"chevron.down", white, LOC(@"UYE_PLAYER_EXIT_FULLSCREEN"), self, @selector(toggleFullscreen));
    self.titleLabel = makeLabel(scaledFont(16, UIFontWeightSemibold), white);
    self.rateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.rateButton.tintColor = white;
    self.menuButton = barButton(@"ellipsis", white, LOC(@"UYE_PLAYER_MORE"), nil, NULL);
    self.topBar = [[UIStackView alloc] initWithArrangedSubviews:@[exitButton, self.titleLabel, self.rateButton, self.menuButton]];
    self.topBar.alignment = UIStackViewAlignmentCenter;
    self.topBar.spacing = 12;

    self.timeline = [[UYEPlayerTimeline alloc] initWithColor:white secondaryColor:white isRow:YES];
    self.spacer = [[UIView alloc] init];
    [self.spacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    self.fullscreenButton = iconButton(@"arrow.up.left.and.arrow.down.right", 17, white, LOC(@"UYE_PLAYER_FULLSCREEN"), self, @selector(toggleFullscreen));
    UIStackView *bottomBar = [[UIStackView alloc] initWithArrangedSubviews:@[self.timeline, self.spacer, self.fullscreenButton]];
    bottomBar.alignment = UIStackViewAlignmentCenter;
    bottomBar.spacing = 8;

    UILayoutGuide *safeArea = self.controls.safeAreaLayoutGuide;
    for (UIView *view in @[self.topBar, bottomBar]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.controls addSubview:view];
        // The stage has no size yet
        NSLayoutConstraint *trailing = [view.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:view == bottomBar ? -4 : -16];
        trailing.priority = UILayoutPriorityRequired - 1;
        [NSLayoutConstraint activateConstraints:@[[view.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:16], trailing]];
    }
    [NSLayoutConstraint activateConstraints:@[
        [buttons.centerXAnchor constraintEqualToAnchor:self.controls.centerXAnchor],
        [buttons.centerYAnchor constraintEqualToAnchor:self.controls.centerYAnchor],
        [self.topBar.topAnchor constraintEqualToAnchor:safeArea.topAnchor constant:10],
        [bottomBar.bottomAnchor constraintEqualToAnchor:safeArea.bottomAnchor constant:-2],
        [self.noteLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [self.noteLabel.topAnchor constraintEqualToAnchor:self.centerYAnchor constant:34],
        [self.noteLabel.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor multiplier:0.85]
    ]];

    self.skipView = [[UIImageView alloc] init];
    self.skipView.tintColor = white;
    self.skipView.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:40 weight:UIImageSymbolWeightMedium];
    self.skipView.alpha = 0;
    [self addSubview:self.skipView];

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(didDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(didTap)];
    [tap requireGestureRecognizerToFail:doubleTap];
    UISwipeGestureRecognizer *swipeLeft = [[UISwipeGestureRecognizer alloc] initWithTarget:player action:@selector(playNext)];
    swipeLeft.direction = UISwipeGestureRecognizerDirectionLeft;
    UISwipeGestureRecognizer *swipeRight = [[UISwipeGestureRecognizer alloc] initWithTarget:player action:@selector(playPreviousItem)];
    swipeRight.direction = UISwipeGestureRecognizerDirectionRight;
    for (UIGestureRecognizer *recognizer in @[doubleTap, tap, swipeLeft, swipeRight]) {
        recognizer.delegate = self;
        [self addGestureRecognizer:recognizer];
    }

    _showsControls = YES;
    [self updateBars];
    return self;
}

- (void)refresh {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    UYEOfflineItem *item = player.currentItem;

    NSString *note;
    if (player.error) {
        note = LOC(@"UYE_PLAYER_ERROR");
    } else if (player.isPictureInPictureActive) {
        note = LOC(@"UYE_PLAYER_IN_PICTURE");
    } else if (player.isPlayingExternally) {
        note = LOC(@"UYE_PLAYER_ON_OTHER_DEVICE");
    }
    self.noteLabel.text = note;
    self.noteLabel.hidden = !note;
    self.coverView.hidden = item.isVideo && !note;
    self.backgroundColor = item.isVideo ? [UIColor blackColor] : [UIColor clearColor];
    self.controls.hidden = !item.isVideo;
    self.titleLabel.text = item.title;
    [self.playButton setImage:[UIImage systemImageNamed:player.isPlaying ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
    self.playButton.accessibilityLabel = player.isPlaying ? LOC(@"UYE_PLAYER_PAUSE") : LOC(@"UYE_PLAYER_PLAY");

    [self updateControls];
    [self hideControlsLater];
}

- (void)attachVideo {
    UIView *videoView = [UYEOfflinePlayer sharedInstance].videoView;
    if (videoView.superview == self.videoArea) return;
    videoView.frame = self.videoArea.bounds;
    videoView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.videoArea addSubview:videoView];
}

- (void)setIsFullscreen:(BOOL)isFullscreen {
    if (isFullscreen == _isFullscreen) return;
    _isFullscreen = isFullscreen;
    [self updateBars];
}

- (void)updateBars {
    self.topBar.hidden = !self.isFullscreen;
    self.timeline.hidden = !self.isFullscreen;
    self.spacer.hidden = self.isFullscreen;
    NSString *icon = self.isFullscreen ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right";
    [self.fullscreenButton setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    self.fullscreenButton.accessibilityLabel = self.isFullscreen ? LOC(@"UYE_PLAYER_EXIT_FULLSCREEN") : LOC(@"UYE_PLAYER_FULLSCREEN");
}

- (void)toggleFullscreen {
    if (self.fullscreenHandler) self.fullscreenHandler();
}

#pragma mark - Controls

- (void)setShowsControls:(BOOL)showsControls {
    if (showsControls != _showsControls) {
        _showsControls = showsControls;
        [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            [self updateControls];
        } completion:nil];
        if (self.controlsHandler) self.controlsHandler();
    }
    [self hideControlsLater];
}

- (void)updateControls {
    BOOL isVideo = [UYEOfflinePlayer sharedInstance].currentItem.isVideo;
    self.controls.alpha = self.showsControls ? 1 : 0;
    self.dimView.alpha = (isVideo && self.showsControls) || !self.noteLabel.hidden ? 1 : 0;
}

- (void)hideControlsLater {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideControls) object:nil];
    if (self.showsControls && self.window) [self performSelector:@selector(hideControls) withObject:nil afterDelay:kControlsTime];
}

- (void)hideControls {
    // They are the only way to go on, or in use
    if (![UYEOfflinePlayer sharedInstance].isPlaying || self.timeline.slider.isTracking || UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) return;
    self.showsControls = NO;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self hideControlsLater]; // Would keep this view until then
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    if ([recognizer isKindOfClass:[UISwipeGestureRecognizer class]] && [UYEOfflinePlayer sharedInstance].currentItem.isVideo) return NO;
    for (UIView *view = touch.view; view && view != self; view = view.superview) {
        if ([view isKindOfClass:[UIControl class]]) return NO;
    }
    return YES;
}

- (void)didTap {
    if ([UYEOfflinePlayer sharedInstance].currentItem.isVideo) self.showsControls = !self.showsControls;
}

- (void)didDoubleTap:(UITapGestureRecognizer *)tap {
    CGSize size = self.bounds.size;
    BOOL isForward = [tap locationInView:self].x > size.width / 2;
    [[UYEOfflinePlayer sharedInstance] skipBy:isForward ? kSkippedTime : -kSkippedTime];

    self.skipView.image = [UIImage systemImageNamed:isForward ? @"goforward.10" : @"gobackward.10"];
    [self.skipView sizeToFit];
    self.skipView.center = CGPointMake(size.width * (isForward ? 0.85 : 0.15), size.height / 2);
    [self.skipView.layer removeAllAnimations];
    self.skipView.alpha = 1;
    [UIView animateWithDuration:0.3 delay:0.4 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.skipView.alpha = 0;
    } completion:nil];
}

@end

#pragma mark - Queue

@interface UYEOfflineQueuePage : UITableViewController
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *items;
@property (nonatomic, copy) NSString *currentPath;
@property (nonatomic) BOOL isPlaying;
@property (nonatomic) BOOL hasAppeared;
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *thumbnails;
@end

@implementation UYEOfflineQueuePage

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LOC(@"UYE_PLAYER_UP_NEXT");
    // Sheets that are not full height are glass
    self.view.backgroundColor = UYEGlass.isEnabled ? [UIColor clearColor] : UYETheme.backgroundColor;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.editing = YES; // Shows the handles to reorder
    self.tableView.allowsSelectionDuringEditing = YES;
    self.tableView.rowHeight = 64;
    self.thumbnails = [[NSCache alloc] init];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem.tintColor = UYETheme.textColor;

    [self refresh];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh) name:UYEOfflinePlayerDidChange object:nil];
}

// Starts at the current item. The sheet only gets its height while it appears.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    NSUInteger index = [self currentIndex];
    if (self.hasAppeared || index == NSNotFound) return;
    [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:index inSection:0] atScrollPosition:UITableViewScrollPositionTop animated:NO];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    self.hasAppeared = YES;
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSUInteger)currentIndex {
    return [self.items indexOfObjectPassingTest:^BOOL(UYEOfflineItem *item, NSUInteger index, BOOL *stop) {
        return [item.path isEqualToString:self.currentPath];
    }];
}

- (void)refresh {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    NSArray<UYEOfflineItem *> *items = player.queue;
    NSString *path = player.currentItem.path;
    // A row that is being moved would be lost
    if (self.isPlaying == player.isPlaying && [items isEqualToArray:self.items] && (path == self.currentPath || [path isEqualToString:self.currentPath])) return;
    self.items = items;
    self.currentPath = path;
    self.isPlaying = player.isPlaying;
    [self.tableView reloadData];
}

// All of the same size, so that the titles start at the same place
static UIImage *thumbnailOf(UYEOfflineItem *item) {
    UIImage *cover = [item loadCover];
    CGRect rect = {CGPointZero, kThumbnailSize};
    UIImage *thumbnail = [[[UIGraphicsImageRenderer alloc] initWithSize:rect.size] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:6] addClip];
        [[UIColor colorWithWhite:0.5 alpha:0.2] setFill];
        UIRectFill(rect);
        UIImage *image = cover;
        CGSize size = image.size;
        if (size.width > 0 && size.height > 0) {
            CGFloat scale = MAX(CGRectGetWidth(rect) / size.width, CGRectGetHeight(rect) / size.height);
            size = CGSizeMake(size.width * scale, size.height * scale);
        } else {
            image = [placeholder(item) imageWithTintColor:[UIColor grayColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
            size = image.size;
        }
        [image drawInRect:CGRectMake((CGRectGetWidth(rect) - size.width) / 2, (CGRectGetHeight(rect) - size.height) / 2, size.width, size.height)];
    }];
    return [thumbnail imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

- (void)showThumbnailOfItem:(UYEOfflineItem *)item inCell:(UITableViewCell *)cell {
    UIImage *thumbnail = [self.thumbnails objectForKey:item.path];
    if (thumbnail) {
        cell.imageView.image = thumbnail;
        return;
    }

    static UIImage *empty;
    if (!empty) empty = [[[UIGraphicsImageRenderer alloc] initWithSize:kThumbnailSize] imageWithActions:^(UIGraphicsImageRendererContext *context) {}];
    cell.imageView.image = empty;
    __weak UYEOfflineQueuePage *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *loaded = thumbnailOf(item);
        dispatch_async(dispatch_get_main_queue(), ^{
            UYEOfflineQueuePage *page = weakSelf;
            if (!page || !loaded) return;
            [page.thumbnails setObject:loaded forKey:item.path];
            for (NSIndexPath *indexPath in page.tableView.indexPathsForVisibleRows) {
                if (indexPath.row >= (NSInteger)page.items.count || ![page.items[indexPath.row].path isEqualToString:item.path]) continue;
                [page.tableView cellForRowAtIndexPath:indexPath].imageView.image = loaded;
            }
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"item"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"item"];
    UYEOfflineItem *item = self.items[indexPath.row];
    BOOL isCurrent = [item.path isEqualToString:self.currentPath];

    [self showThumbnailOfItem:item inCell:cell];
    cell.textLabel.text = item.title;
    cell.textLabel.font = scaledFont(15, isCurrent ? UIFontWeightBold : UIFontWeightRegular);
    cell.textLabel.textColor = isCurrent ? UYEPlayerIcons.activeColor : UYETheme.textColor;
    cell.detailTextLabel.text = item.metadata.duration > 0 ? [[@[timeText(item.metadata.duration), item.author] componentsJoinedByString:@"  "] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] : item.author;
    cell.detailTextLabel.font = scaledFont(13, UIFontWeightRegular);
    cell.detailTextLabel.textColor = UYETheme.secondaryTextColor;

    UYEPlayingIndicator *indicator;
    if (isCurrent) {
        indicator = [[UYEPlayingIndicator alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
        indicator.isAnimating = self.isPlaying;
    }
    cell.editingAccessoryView = indicator;
    [UYEGlass styleCell:cell isHighlighted:isCurrent];
    return cell;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}

// The current item has the moving bars instead of the handle
- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return ![self.items[indexPath.row].path isEqualToString:self.currentPath];
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    // Reloading the table has to wait until it is done with the move
    dispatch_async(dispatch_get_main_queue(), ^{
        [[UYEOfflinePlayer sharedInstance] moveItemFromIndex:from.row toIndex:to.row];
    });
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    if ([self.items[indexPath.row].path isEqualToString:player.currentItem.path]) {
        [player togglePlaying];
    } else {
        [player playQueueIndex:indexPath.row];
    }
}

@end

#pragma mark - Page

@interface UYEOfflinePlayerPage () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIImageView *backgroundView; // The cover, blurred
@property (nonatomic, strong) UIView *veil; // The color of the theme above it
@property (nonatomic, strong) CAGradientLayer *gradient; // Without glass
@property (nonatomic, strong) UIColor *coverColor;

@property (nonatomic, strong) UIView *content; // Everything but the stage, not visible in full screen
@property (nonatomic, strong) UILabel *headerLabel;
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UIView *stageArea; // Where it is outside of full screen
@property (nonatomic, strong) UYEPlayerStage *stage;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *authorLabel;
@property (nonatomic, strong) UYEPlayerTimeline *timeline;
@property (nonatomic, strong) UIButton *shuffleButton;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *repeatButton;
@property (nonatomic, strong) UIButton *rateButton;
@property (nonatomic, strong) UIButton *pictureButton;
@property (nonatomic, strong) AVRoutePickerView *routeView;

@property (nonatomic, strong) UYEOfflineItem *shownItem;
@property (nonatomic) CGFloat shownAspect;
@property (nonatomic) BOOL wantsFullscreen;
@property (nonatomic) UIInterfaceOrientationMask forcedOrientations; // By the button, until the device is held that way
@property (nonatomic) BOOL isPullingUp;
@property (nonatomic) BOOL isClosing;
@end

static __weak UYEOfflinePlayerPage *visiblePage;

@implementation UYEOfflinePlayerPage

+ (BOOL)isVisible {
    return visiblePage != nil;
}

+ (void)presentFrom:(UIViewController *)controller {
    [self presentFrom:controller animated:YES completion:nil];
}

+ (void)presentFrom:(UIViewController *)controller animated:(BOOL)animated completion:(void (^)(void))completion {
    if (visiblePage || !controller.viewIfLoaded.window || ![UYEOfflinePlayer sharedInstance].isActive) return;
    while (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) controller = controller.presentedViewController;

    UYEOfflinePlayerPage *page = [[self alloc] init];
    page.modalPresentationStyle = UIModalPresentationOverFullScreen; // Keeps the list visible while swiping down
    page.modalPresentationCapturesStatusBarAppearance = YES;
    visiblePage = page;
    [controller presentViewController:page animated:animated completion:completion];
}

+ (void)restoreWithCompletion:(void (^)(BOOL isVisible))completion {
    if (visiblePage) {
        completion(YES);
        return;
    }
    UIViewController *controller;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow || !controller) controller = window.rootViewController ?: controller;
        }
    }
    [self presentFrom:controller animated:NO completion:nil];
    // The picture flies to where the video is
    [visiblePage.view layoutIfNeeded];
    completion(visiblePage != nil);
}

#pragma mark - Setup

- (void)viewDidLoad {
    [super viewDidLoad];
    [UYETheme applyToController:self];
    self.view.backgroundColor = UYETheme.backgroundColor;
    self.view.clipsToBounds = YES;

    if (UYEGlass.isEnabled) {
        self.backgroundView = [[UIImageView alloc] init];
        self.backgroundView.contentMode = UIViewContentModeScaleAspectFill;
        self.backgroundView.clipsToBounds = YES;
        self.veil = [[UIView alloc] init]; // Keeps the text readable on any cover
        self.veil.backgroundColor = UYETheme.backgroundColor;
        self.veil.alpha = 0.6;
    }
    self.content = [[UIView alloc] init];
    self.stage = [[UYEPlayerStage alloc] init];
    for (UIView *view in self.backgroundView ? @[self.backgroundView, self.veil, self.content] : @[self.content]) {
        view.frame = self.view.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:view];
    }
    [self.view addSubview:self.stage];
    if (!self.backgroundView) {
        self.gradient = [CAGradientLayer layer];
        [self.view.layer insertSublayer:self.gradient atIndex:0];
    }

    [self setUpContent];

    __weak UYEOfflinePlayerPage *weakSelf = self;
    self.stage.fullscreenHandler = ^{ [weakSelf toggleFullscreen]; };
    self.stage.controlsHandler = ^{ [weakSelf updateBars]; };
    self.stage.timeline.touchHandler = ^{ [weakSelf.stage hideControlsLater]; };
    self.stage.menuButton.showsMenuAsPrimaryAction = YES;
    self.stage.rateButton.showsMenuAsPrimaryAction = YES;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(didPan:)];
    pan.delegate = self;
    [self.view addGestureRecognizer:pan];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(refresh) name:UYEOfflinePlayerDidChange object:nil];
    [center addObserver:self selector:@selector(themeDidChange) name:UYEThemeDidChange object:nil];
    [center addObserver:self selector:@selector(deviceDidRotate) name:UIDeviceOrientationDidChangeNotification object:nil];
    [self refresh];
}

- (void)setUpContent {
    UIColor *color = UYETheme.textColor;
    UIColor *secondaryColor = UYETheme.secondaryTextColor;
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];

    UIButton *closeButton = barButton(@"chevron.down", color, LOC(@"UYE_PLAYER_CLOSE"), self, @selector(close));
    self.menuButton = barButton(@"ellipsis", color, LOC(@"UYE_PLAYER_MORE"), nil, NULL);
    self.menuButton.showsMenuAsPrimaryAction = YES;
    self.headerLabel = makeLabel(scaledFont(14, UIFontWeightSemibold), color);
    self.headerLabel.textAlignment = NSTextAlignmentCenter;
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[closeButton, self.headerLabel, self.menuButton]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 12;

    self.titleLabel = makeLabel(scaledFont(20, UIFontWeightBold), color);
    self.titleLabel.numberOfLines = 2;
    self.authorLabel = makeLabel(scaledFont(15, UIFontWeightRegular), secondaryColor);
    self.timeline = [[UYEPlayerTimeline alloc] initWithColor:color secondaryColor:secondaryColor isRow:NO];

    self.shuffleButton = iconButton(@"shuffle", 20, color, LOC(@"UYE_PLAYER_SHUFFLE"), self, @selector(toggleShuffle));
    UIButton *previousButton = iconButton(@"backward.end.fill", 28, color, LOC(@"UYE_PLAYER_PREVIOUS"), player, @selector(playPrevious));
    self.playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.playButton setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightMedium] forImageInState:UIControlStateNormal];
    self.playButton.tintColor = UYETheme.backgroundColor;
    self.playButton.backgroundColor = color;
    self.playButton.layer.cornerRadius = kPlayButtonSize / 2;
    [self.playButton addTarget:player action:@selector(togglePlaying) forControlEvents:UIControlEventTouchUpInside];
    UIButton *nextButton = iconButton(@"forward.end.fill", 28, color, LOC(@"UYE_PLAYER_NEXT"), player, @selector(playNext));
    self.repeatButton = iconButton(@"repeat", 20, color, LOC(@"UYE_PLAYER_REPEAT"), self, @selector(changeRepeatMode));
    // In line with the texts and the slider
    self.shuffleButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    self.repeatButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentTrailing;
    UIStackView *controls = [[UIStackView alloc] initWithArrangedSubviews:@[self.shuffleButton, previousButton, self.playButton, nextButton, self.repeatButton]];
    controls.distribution = UIStackViewDistributionEqualSpacing;
    controls.alignment = UIStackViewAlignmentCenter;

    self.rateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.rateButton.tintColor = color;
    self.rateButton.showsMenuAsPrimaryAction = YES;
    self.pictureButton = iconButton(@"pip.enter", 19, color, LOC(@"UYE_PLAYER_PICTURE"), self, @selector(togglePictureInPicture));
    self.routeView = [[AVRoutePickerView alloc] init];
    self.routeView.tintColor = color;
    self.routeView.activeTintColor = UYETheme.accentColor;
    UIButton *queueButton = iconButton(@"list.bullet", 19, color, LOC(@"UYE_PLAYER_UP_NEXT"), self, @selector(showQueue));
    UIStackView *extras = [[UIStackView alloc] initWithArrangedSubviews:@[self.rateButton, self.pictureButton, self.routeView, queueButton]];
    extras.alignment = UIStackViewAlignmentCenter;
    extras.distribution = UIStackViewDistributionEqualSpacing;
    extras.spacing = 24;

    UIView *extrasBar = [UYEGlass viewAround:extras insets:UIEdgeInsetsMake(2, 16, 2, 16)] ?: extras;
    UIStackView *extrasRow = [[UIStackView alloc] initWithArrangedSubviews:@[extrasBar]];
    extrasRow.axis = UILayoutConstraintAxisVertical;
    extrasRow.alignment = UIStackViewAlignmentCenter;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.authorLabel, self.timeline, controls, extrasRow]];
    stack.axis = UILayoutConstraintAxisVertical;
    [stack setCustomSpacing:6 afterView:self.titleLabel];
    [stack setCustomSpacing:16 afterView:self.authorLabel];
    [stack setCustomSpacing:14 afterView:self.timeline];
    [stack setCustomSpacing:16 afterView:controls];

    self.stageArea = [[UIView alloc] init];
    self.stageArea.userInteractionEnabled = NO;
    for (UIView *view in @[self.stageArea, header, stack]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.content addSubview:view];
    }

    UILayoutGuide *safeArea = self.content.safeAreaLayoutGuide;
    NSLayoutConstraint *stackWidth = [stack.widthAnchor constraintEqualToAnchor:safeArea.widthAnchor constant:-48];
    // There is less space than that while the video fills the screen in landscape
    NSLayoutConstraint *stackBottom = [stack.bottomAnchor constraintEqualToAnchor:safeArea.bottomAnchor constant:-12];
    stackWidth.priority = stackBottom.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safeArea.topAnchor constant:8],
        [header.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-16],

        [self.stageArea.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12],
        [self.stageArea.bottomAnchor constraintEqualToAnchor:stack.topAnchor constant:-20],
        [self.stageArea.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor],
        [self.stageArea.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor],

        stackWidth,
        stackBottom,
        [stack.widthAnchor constraintLessThanOrEqualToConstant:500],
        [stack.centerXAnchor constraintEqualToAnchor:safeArea.centerXAnchor],

        [self.playButton.widthAnchor constraintEqualToConstant:kPlayButtonSize],
        [self.playButton.heightAnchor constraintEqualToConstant:kPlayButtonSize],
        [self.rateButton.widthAnchor constraintGreaterThanOrEqualToConstant:kButtonSize],
        [self.rateButton.heightAnchor constraintEqualToConstant:kButtonSize],
        [self.routeView.widthAnchor constraintEqualToConstant:kButtonSize],
        [self.routeView.heightAnchor constraintEqualToConstant:kButtonSize]
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    visiblePage = self;
    [self.stage attachVideo];
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [UYEOfflinePlayer sharedInstance].startsPictureInPicture = YES;
    [self refresh]; // Something may have changed on the way
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [UYEOfflinePlayer sharedInstance].startsPictureInPicture = NO;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [UIDevice.currentDevice endGeneratingDeviceOrientationNotifications];
    if (visiblePage == self) visiblePage = nil;
    [UYEOfflineBar update]; // The video goes on there
}

#pragma mark - Content

- (void)refresh {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    UYEOfflineItem *item = player.currentItem;
    if (!player.isActive || !item) {
        [self close];
        return;
    }
    if (item != self.shownItem) [self showItem:item];

    [self.playButton setImage:[UIImage systemImageNamed:player.isPlaying ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
    self.playButton.accessibilityLabel = player.isPlaying ? LOC(@"UYE_PLAYER_PAUSE") : LOC(@"UYE_PLAYER_PLAY");
    [self.shuffleButton setImage:[UYEPlayerIcons shuffleIconActive:player.isShuffled] forState:UIControlStateNormal];
    self.shuffleButton.tintColor = player.isShuffled ? UYEPlayerIcons.activeColor : UYETheme.textColor;
    setSelected(self.shuffleButton, player.isShuffled);
    BOOL repeats = player.repeatMode != UYERepeatModeOff;
    [self.repeatButton setImage:[UYEPlayerIcons repeatIconActive:repeats isOne:player.repeatMode == UYERepeatModeOne] forState:UIControlStateNormal];
    self.repeatButton.tintColor = repeats ? UYEPlayerIcons.activeColor : UYETheme.textColor;
    self.repeatButton.accessibilityLabel = player.repeatMode == UYERepeatModeOne ? LOC(@"UYE_PLAYER_REPEAT_ONE") : LOC(@"UYE_PLAYER_REPEAT");
    setSelected(self.repeatButton, repeats);

    self.pictureButton.hidden = !item.isVideo || ![AVPictureInPictureController isPictureInPictureSupported];
    self.pictureButton.enabled = player.isPictureInPicturePossible || player.isPictureInPictureActive;
    [self.pictureButton setImage:[UIImage systemImageNamed:player.isPictureInPictureActive ? @"pip.exit" : @"pip.enter"] forState:UIControlStateNormal];
    [self updateRate];
    [self.stage refresh];

    // The size of a file without metadata is only known once it is loaded
    if (fabs(self.stageAspect - self.shownAspect) > 0.01) {
        self.shownAspect = self.stageAspect;
        [self applyLayout];
    }
}

- (void)showItem:(UYEOfflineItem *)item {
    BOOL isKindChanged = self.shownItem && self.shownItem.isVideo != item.isVideo;
    BOOL isSameFile = [self.shownItem.path isEqualToString:item.path];
    self.shownItem = item;
    self.titleLabel.text = item.title;
    self.authorLabel.text = item.author;
    self.authorLabel.hidden = item.author.length == 0;
    self.headerLabel.text = [UYEOfflineLibrary displayNameOfFolder:item.folder];
    self.routeView.prioritizesVideoDevices = item.isVideo;

    UIImage *cover = [item loadCover];
    self.stage.coverView.image = cover ?: placeholder(item);
    self.stage.coverView.contentMode = !cover ? UIViewContentModeCenter : item.isVideo ? UIViewContentModeScaleAspectFit : UIViewContentModeScaleAspectFill;
    [self showBackgroundOfCover:cover item:item];
    [self updateMenu];
    if (!isSameFile) self.stage.showsControls = YES;

    if (!isKindChanged) return;
    if (!item.isVideo) self.wantsFullscreen = NO;
    self.forcedOrientations = 0;
    [self updateOrientations]; // Audio is only shown in portrait
    [self applyLayout];
}

- (void)showBackgroundOfCover:(UIImage *)cover item:(UYEOfflineItem *)item {
    self.coverColor = averageColor(cover);
    [self updateGradient];
    if (!self.backgroundView) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *blurred = [UYEGlass blurredCover:cover];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (item != self.shownItem) return;
            [UIView transitionWithView:self.backgroundView duration:0.25 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
                self.backgroundView.image = blurred;
            } completion:nil];
        });
    });
}

- (void)updateGradient {
    if (!self.gradient) return;
    UIColor *color = self.coverColor ?: [UIColor clearColor];
    self.gradient.colors = @[(id)[color colorWithAlphaComponent:self.coverColor ? 0.45 : 0].CGColor, (id)[color colorWithAlphaComponent:0].CGColor];
}

- (void)themeDidChange {
    self.view.backgroundColor = UYETheme.backgroundColor;
    [self updateGradient];
    [self updateBars];
    [self updateRate];
}

- (void)toggleShuffle {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    player.isShuffled = !player.isShuffled;
}

- (void)changeRepeatMode {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    player.repeatMode = (player.repeatMode + 1) % 3;
}

- (void)togglePictureInPicture {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    if (player.isPictureInPictureActive) {
        [player stopPictureInPicture];
    } else {
        [player startPictureInPicture];
    }
}

- (void)updateRate {
    float rate = [UYEOfflinePlayer sharedInstance].rate;
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (NSNumber *number in @[@0.5, @0.75, @1, @1.25, @1.5, @1.75, @2, @3]) {
        UIAction *action = [UIAction actionWithTitle:rateText(number.floatValue) image:nil identifier:nil handler:^(UIAction *sender) {
            [UYEOfflinePlayer sharedInstance].rate = number.floatValue;
        }];
        action.state = number.floatValue == rate ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }
    UIMenu *menu = [UIMenu menuWithTitle:LOC(@"UYE_PLAYER_SPEED") children:actions];
    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightSemibold];
    for (UIButton *button in @[self.rateButton, self.stage.rateButton]) {
        NSString *title = rateText(rate);
        if ([[button titleForState:UIControlStateNormal] isEqualToString:title]) continue; // An open menu would close
        button.titleLabel.font = font;
        [button setTitle:title forState:UIControlStateNormal];
        button.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", LOC(@"UYE_PLAYER_SPEED"), title];
        button.menu = menu;
    }
}

- (void)showQueue {
    if (self.presentedViewController) return;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:[[UYEOfflineQueuePage alloc] initWithStyle:UITableViewStylePlain]];
    [UYETheme applyToController:navigation];

    // Half of the screen, dragging it or its list up makes it large
    UISheetPresentationController *sheet = navigation.sheetPresentationController;
    sheet.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
    sheet.prefersGrabberVisible = YES;
    [self presentViewController:navigation animated:YES completion:nil];
}

#pragma mark - Menu

- (void)updateMenu {
    __weak UYEOfflinePlayerPage *weakSelf = self;
    UYEOfflineItem *item = self.shownItem;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    if (item.isVideo) {
        [actions addObject:[UIAction actionWithTitle:LOC(@"UYE_PLAYER_SAVE_TO_PHOTOS") image:[UIImage systemImageNamed:@"photo.badge.plus"] ?: [UIImage systemImageNamed:@"photo"] identifier:nil handler:^(UIAction *sender) {
            [weakSelf saveToPhotos:item];
        }]];
    }
    [actions addObject:[UIAction actionWithTitle:LOC(@"UYE_PLAYER_SHARE") image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(UIAction *sender) {
        [weakSelf shareItem:item];
    }]];
    UIAction *delete = [UIAction actionWithTitle:LOC(@"UYE_PLAYER_DELETE") image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(UIAction *sender) {
        [weakSelf confirmDeletingItem:item];
    }];
    delete.attributes = UIMenuElementAttributesDestructive;
    [actions addObject:delete];

    UIMenu *menu = [UIMenu menuWithTitle:@"" children:actions];
    self.menuButton.menu = menu;
    self.stage.menuButton.menu = menu;
}

- (void)shareItem:(UYEOfflineItem *)item {
    UIActivityViewController *controller = [[UIActivityViewController alloc] initWithActivityItems:@[item.mediaURL] applicationActivities:nil];
    UIView *source = self.isFullscreen ? self.stage.menuButton : self.menuButton;
    controller.popoverPresentationController.sourceView = source;
    controller.popoverPresentationController.sourceRect = source.bounds;
    [self presentViewController:controller animated:YES completion:nil];
}

- (void)saveToPhotos:(UYEOfflineItem *)item {
    // iOS closes apps that ask without giving a reason
    if (![[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"]) {
        [self shareItem:item];
        return;
    }
    NSURL *url = item.mediaURL;
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
        void (^finish)(NSString *) = ^(NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UYEShowPageMessage(message);
            });
        };
        if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
            finish(LOC(@"UYE_PLAYER_PHOTOS_DENIED"));
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [[PHAssetCreationRequest creationRequestForAsset] addResourceWithType:PHAssetResourceTypeVideo fileURL:url options:nil];
        } completionHandler:^(BOOL success, NSError *error) {
            if (!success) UYTDebugWarn(@"[UYEPlayer] can't save to Photos: %@ %ld", error.domain, (long)error.code);
            finish(success ? LOC(@"UYE_PLAYER_SAVED_TO_PHOTOS") : LOC(@"UYE_PLAYER_PHOTOS_FAILED"));
        }];
    }];
}

- (void)confirmDeletingItem:(UYEOfflineItem *)item {
    NSString *message = [NSString stringWithFormat:LOC(@"UYE_PLAYER_DELETE_MESSAGE"), item.title];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [UYETheme applyToController:alert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYER_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYER_DELETE") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        // The next one plays then, or the page closes
        if (![UYEOfflineLibrary removeItems:@[[UYEOfflineLibrary itemAtPath:item.path] ?: item]]) UYEShowPageMessage(LOC(@"UYE_PLAYER_DELETE_FAILED"));
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Layout

- (BOOL)isVertical {
    CGSize size = [UYEOfflinePlayer sharedInstance].videoSize;
    return size.height > size.width;
}

// There is no space for anything else when a phone is held sideways
- (BOOL)isFullscreen {
    CGSize size = self.view.bounds.size;
    return self.shownItem.isVideo && (self.wantsFullscreen || (!isPad() && size.width > size.height));
}

- (CGFloat)stageAspect {
    CGSize size = self.shownItem.isVideo ? [UYEOfflinePlayer sharedInstance].videoSize : CGSizeZero;
    if (self.shownItem.isVideo && (size.width <= 0 || size.height <= 0)) return 16.0 / 9;
    if (!self.shownItem.isVideo) {
        size = self.stage.coverView.contentMode == UIViewContentModeCenter ? CGSizeZero : self.stage.coverView.image.size;
        if (size.width <= 0 || size.height <= 0) return 1;
    }
    return MIN(MAX(size.width / size.height, 0.4), 3);
}

- (void)layoutStage {
    CGRect frame = self.view.bounds;
    CGFloat radius = 0;
    if (!self.isFullscreen) {
        CGRect area = self.stageArea.frame;
        if (!self.shownItem.isVideo) area = CGRectInset(area, 24, 0);
        CGFloat width = MAX(0, MIN(CGRectGetWidth(area), CGRectGetHeight(area) * self.stageAspect));
        CGFloat height = width / self.stageAspect;
        frame = CGRectIntegral(CGRectMake(CGRectGetMidX(area) - width / 2, CGRectGetMidY(area) - height / 2, width, height));
        // Not if it goes from edge to edge
        if (width < CGRectGetWidth(self.view.bounds) - 1) radius = UYEGlass.isEnabled ? 20 : 10;
    }
    self.stage.bounds = CGRectMake(0, 0, CGRectGetWidth(frame), CGRectGetHeight(frame));
    self.stage.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    self.stage.layer.cornerRadius = radius;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.gradient.frame = CGRectMake(0, 0, CGRectGetWidth(self.view.bounds), CGRectGetHeight(self.view.bounds) * 0.7);
    [self.content layoutIfNeeded];
    [self applyLayout];
}

- (void)applyLayout {
    BOOL isFullscreen = self.isFullscreen;
    self.content.alpha = isFullscreen ? 0 : 1;
    self.content.userInteractionEnabled = !isFullscreen;
    self.content.accessibilityElementsHidden = isFullscreen;
    BOOL isChanged = self.stage.isFullscreen != isFullscreen;
    self.stage.isFullscreen = isFullscreen;
    [self layoutStage];
    if (isChanged) {
        [self.stage layoutIfNeeded];
        [self updateBars];
    }
}

- (void)toggleFullscreen {
    if (!self.shownItem.isVideo) return;
    BOOL isLandscape = CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds);
    BOOL rotates = NO;
    if (self.isFullscreen) {
        self.wantsFullscreen = NO;
        if (!isPad() && isLandscape) rotates = [self rotateTo:UIInterfaceOrientationMaskPortrait];
    } else {
        self.wantsFullscreen = YES;
        if (!isPad() && !isLandscape && !self.isVertical) rotates = [self rotateTo:UIInterfaceOrientationMaskLandscape];
    }

    // Changes together with the rotation, or without it if there is none after all
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, rotates ? (int64_t)(0.6 * NSEC_PER_SEC) : 0), dispatch_get_main_queue(), ^{
        if (self.stage.isFullscreen == self.isFullscreen) return;
        [UIView animateWithDuration:0.3 animations:^{
            [self applyLayout];
        }];
    });
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    // Turning the phone back ends it
    if (!isPad() && size.height > size.width && !self.isVertical) self.wantsFullscreen = NO;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [self.view layoutIfNeeded];
    } completion:nil];
}

#pragma mark - Orientation

// The app may not support all of them. It isn't allowed to have none in common with it.
- (UIInterfaceOrientationMask)orientationsOfApp {
    static BOOL isAsking; // It may ask its view controllers, which leads back to this page
    if (isAsking) return UIInterfaceOrientationMaskAll;
    isAsking = YES;
    UIApplication *application = [UIApplication sharedApplication];
    UIWindow *window = self.viewIfLoaded.window ?: self.presentingViewController.viewIfLoaded.window;
    id<UIApplicationDelegate> delegate = application.delegate;
    UIInterfaceOrientationMask mask;
    if ([delegate respondsToSelector:@selector(application:supportedInterfaceOrientationsForWindow:)]) {
        mask = [delegate application:application supportedInterfaceOrientationsForWindow:window];
    } else {
        mask = [application supportedInterfaceOrientationsForWindow:window];
    }
    isAsking = NO;
    return mask;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIInterfaceOrientationMask mask = UIInterfaceOrientationMaskAll;
    if (!isPad()) mask = self.forcedOrientations ?: [UYEOfflinePlayer sharedInstance].currentItem.isVideo ? UIInterfaceOrientationMaskAllButUpsideDown : UIInterfaceOrientationMaskPortrait;
    UIInterfaceOrientationMask appMask = self.orientationsOfApp;
    return (mask & appMask) ?: appMask ?: mask;
}

- (void)updateOrientations {
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
    } else {
        [UIViewController attemptRotationToDeviceOrientation];
    }
}

// NO if the app doesn't support it
- (BOOL)rotateTo:(UIInterfaceOrientationMask)mask {
    if (!(mask & self.orientationsOfApp) || !self.view.window) return NO;
    self.forcedOrientations = mask;
    if (@available(iOS 16.0, *)) {
        [self setNeedsUpdateOfSupportedInterfaceOrientations];
        UIWindowSceneGeometryPreferencesIOS *preferences = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
        [self.view.window.windowScene requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError *error) {
            UYTDebugWarn(@"[UYEPlayer] can't rotate: %@", error.localizedDescription);
        }];
    } else {
        // There is no other way before iOS 16
        UIInterfaceOrientation orientation = mask == UIInterfaceOrientationMaskPortrait ? UIInterfaceOrientationPortrait : UIInterfaceOrientationLandscapeRight;
        @try {
            [UIDevice.currentDevice setValue:@(orientation) forKey:@"orientation"];
        } @catch (NSException *exception) {
            UYTDebugWarn(@"[UYEPlayer] can't rotate: %@", exception.name);
        }
        [UIViewController attemptRotationToDeviceOrientation];
    }
    return YES;
}

// Once it is held the way that was asked for, it can rotate by itself again
- (void)deviceDidRotate {
    UIDeviceOrientation orientation = UIDevice.currentDevice.orientation;
    BOOL isThere = (self.forcedOrientations == UIInterfaceOrientationMaskLandscape && UIDeviceOrientationIsLandscape(orientation))
        || (self.forcedOrientations == UIInterfaceOrientationMaskPortrait && orientation == UIDeviceOrientationPortrait);
    if (!isThere) return;
    self.forcedOrientations = 0;
    [self updateOrientations];
}

- (void)updateBars {
    [self setNeedsStatusBarAppearanceUpdate];
    [self setNeedsUpdateOfHomeIndicatorAutoHidden];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.isFullscreen || UYETheme.isDark ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
}

- (BOOL)prefersStatusBarHidden {
    return self.isFullscreen && !self.stage.showsControls;
}

- (UIStatusBarAnimation)preferredStatusBarUpdateAnimation {
    return UIStatusBarAnimationFade;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return self.isFullscreen;
}

#pragma mark - Closing

- (void)close {
    if (self.isClosing) return;
    self.isClosing = YES;
    UIView *superview = self.view.superview;
    UIView *bar = UYEOfflineBar.view;
    BOOL isLandscape = !isPad() && CGRectGetWidth(self.view.bounds) > CGRectGetHeight(self.view.bounds);
    if (!superview || !bar.window || bar.hidden || bar.alpha < 0.01 || isLandscape || self.presentedViewController) {
        [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
        // It is still on its way in
        if (!self.presentingViewController || self.isBeingPresented) self.isClosing = NO;
        return;
    }

    // Its top goes to where the mini player is, which appears as the page disappears
    CGRect target = [bar convertRect:bar.bounds toView:superview];
    CGFloat scale = CGRectGetWidth(target) / CGRectGetWidth(self.view.bounds);
    CGFloat x = CGRectGetMidX(target) - self.view.center.x;
    CGFloat y = CGRectGetMinY(target) + CGRectGetHeight(self.view.bounds) * scale / 2 - self.view.center.y;
    self.view.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.view.transform = CGAffineTransformScale(CGAffineTransformMakeTranslation(x, y), scale, scale);
        self.view.layer.cornerRadius = 30;
    } completion:^(BOOL finished) {
        [self.presentingViewController dismissViewControllerAnimated:NO completion:nil];
    }];
    [UIView animateWithDuration:0.17 delay:0.15 options:UIViewAnimationOptionCurveLinear animations:^{
        self.view.alpha = 0;
    } completion:nil];
}

- (BOOL)accessibilityPerformEscape {
    if (self.isFullscreen) {
        [self toggleFullscreen];
    } else {
        [self close];
    }
    return YES;
}

- (BOOL)gestureRecognizerShouldBegin:(UIPanGestureRecognizer *)pan {
    CGPoint velocity = [pan velocityInView:self.view];
    CGPoint point = [pan locationInView:self.view];
    UYEPlayerTimeline *timeline = self.isFullscreen ? self.stage.timeline : self.timeline;
    BOOL isOnSlider = (!self.isFullscreen || self.stage.showsControls) && [timeline isSliderAtPoint:point ofView:self.view];
    return !self.isClosing && !isOnSlider && fabs(velocity.y) > fabs(velocity.x);
}

// Down to close it or to leave full screen, up for full screen or the queue
- (void)didPan:(UIPanGestureRecognizer *)pan {
    CGFloat distance = [pan translationInView:self.view].y;
    if (pan.state == UIGestureRecognizerStateBegan) self.isPullingUp = [pan velocityInView:self.view].y < 0;

    if (self.isPullingUp) {
        if (pan.state != UIGestureRecognizerStateChanged || distance > -kPullDistance) return;
        BOOL isOnVideo = self.shownItem.isVideo && CGRectContainsPoint(self.stage.bounds, [pan locationInView:self.stage]);
        self.isPullingUp = NO;
        pan.enabled = NO; // The rest of the movement is not for the page
        pan.enabled = YES;
        if (self.isFullscreen) return;
        if (isOnVideo) {
            [self toggleFullscreen];
        } else {
            [self showQueue];
        }
        return;
    }

    BOOL isFullscreen = self.isFullscreen;
    UIView *view = isFullscreen ? self.stage : self.view;
    distance = MAX(0, distance);
    BOOL isFarEnough = distance > (isFullscreen ? 80 : 150) || (distance > 0 && [pan velocityInView:self.view].y > 1000);
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat scale = 1 - 0.08 * MIN(distance / 400, 1);
        view.transform = CGAffineTransformScale(CGAffineTransformMakeTranslation(0, distance), scale, scale);
        view.layer.cornerRadius = MIN(distance / 3, 40);
    } else if (pan.state == UIGestureRecognizerStateEnded && isFarEnough && !isFullscreen) {
        [self close];
    } else if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled) {
        [UIView animateWithDuration:0.25 animations:^{
            view.transform = CGAffineTransformIdentity;
            view.layer.cornerRadius = 0;
        }];
        if (isFullscreen && isFarEnough && pan.state == UIGestureRecognizerStateEnded) [self toggleFullscreen];
    }
}

@end
