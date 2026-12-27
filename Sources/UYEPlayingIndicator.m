#import "UYEOfflinePlayer.h"
#import "UYEGlass.h"

static const CGFloat kBarWidth = 2.5;
static const CGFloat kBarSpacing = 3;
static const CGFloat kBarHeight = 14;
static const CGFloat kDotHeight = kBarWidth;

@interface UYEPlayingIndicator ()
@property (nonatomic, copy) NSArray<CALayer *> *bars;
@end

@implementation UYEPlayingIndicator

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.tintColor = UYETheme.accentColor;

    NSMutableArray<CALayer *> *bars = [NSMutableArray array];
    for (NSUInteger index = 0; index < 3; index++) {
        CALayer *bar = [CALayer layer];
        bar.cornerRadius = kBarWidth / 2;
        bar.anchorPoint = CGPointMake(0.5, 1);
        bar.bounds = CGRectMake(0, 0, kBarWidth, kDotHeight);
        [self.layer addSublayer:bar];
        [bars addObject:bar];
    }
    self.bars = bars;
    [self updateColor];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(updateAnimation) name:UIApplicationWillEnterForegroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(updateColor) name:UYEThemeDidChange object:nil];
    return self;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(3 * kBarWidth + 2 * kBarSpacing, kBarHeight);
}

- (void)tintColorDidChange {
    [super tintColorDidChange];
    [self updateColor];
}

- (void)updateColor {
    UIColor *color = [self.tintColor resolvedColorWithTraitCollection:self.traitCollection];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *bar in self.bars) bar.backgroundColor = color.CGColor;
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self.bars enumerateObjectsUsingBlock:^(CALayer *bar, NSUInteger index, BOOL *stop) {
        CGFloat x = CGRectGetMidX(self.bounds) + ((CGFloat)index - 1) * (kBarWidth + kBarSpacing);
        bar.position = CGPointMake(x, CGRectGetMidY(self.bounds) + kBarHeight / 2);
    }];
    [CATransaction commit];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self updateAnimation]; // Views without a window lose their animations
}

- (void)setIsAnimating:(BOOL)isAnimating {
    if (isAnimating == _isAnimating) return;
    _isAnimating = isAnimating;
    [self animateChange];
}

- (NSArray<NSNumber *> *)heightsOfBar:(NSUInteger)index {
    NSArray<NSArray<NSNumber *> *> *heights = @[
        @[@12, @4, @9, @3, @14, @6, @12],
        @[@6, @13, @4, @11, @7, @14, @6],
        @[@14, @7, @12, @5, @10, @3, @14]
    ];
    return heights[index];
}

- (void)setHeight:(CGFloat)height ofBar:(CALayer *)bar {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    bar.bounds = CGRectMake(0, 0, kBarWidth, height);
    [CATransaction commit];
}

- (void)moveBar:(CALayer *)bar index:(NSUInteger)index afterDelay:(NSTimeInterval)delay {
    CAKeyframeAnimation *animation = [CAKeyframeAnimation animationWithKeyPath:@"bounds.size.height"];
    animation.values = [self heightsOfBar:index];
    animation.duration = 2.0 + index * 0.3; // So that it doesn't look like it repeats
    animation.repeatCount = HUGE_VALF;
    animation.calculationMode = kCAAnimationCubic;
    if (delay > 0) animation.beginTime = [bar convertTime:CACurrentMediaTime() fromLayer:nil] + delay;
    [bar addAnimation:animation forKey:@"moving"];
}

- (void)updateAnimation {
    [self.bars enumerateObjectsUsingBlock:^(CALayer *bar, NSUInteger index, BOOL *stop) {
        [bar removeAllAnimations];
        [self setHeight:self.isAnimating ? [self heightsOfBar:index][0].doubleValue : kDotHeight ofBar:bar];
        if (self.isAnimating && self.window && !UIAccessibilityIsReduceMotionEnabled()) [self moveBar:bar index:index afterDelay:0];
    }];
}

// When paused, all bars grow to the same height and then shrink to dots together
- (void)animateChange {
    if (!self.window || UIAccessibilityIsReduceMotionEnabled()) {
        [self updateAnimation];
        return;
    }

    [self.bars enumerateObjectsUsingBlock:^(CALayer *bar, NSUInteger index, BOOL *stop) {
        CGFloat height = CGRectGetHeight((bar.presentationLayer ?: bar).bounds);
        CGFloat newHeight = self.isAnimating ? [self heightsOfBar:index][0].doubleValue : kDotHeight;
        [bar removeAllAnimations];
        [self setHeight:newHeight ofBar:bar];

        CAKeyframeAnimation *change = [CAKeyframeAnimation animationWithKeyPath:@"bounds.size.height"];
        if (self.isAnimating) {
            change.values = @[@(height), @(newHeight)];
            change.duration = 0.25;
        } else {
            change.values = @[@(height), @(kBarHeight), @(kBarHeight), @(newHeight)];
            change.keyTimes = @[@0, @0.4, @0.5, @1];
            change.duration = 0.6;
        }
        CAMediaTimingFunction *timing = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        change.timingFunctions = self.isAnimating ? @[timing] : @[timing, timing, timing];
        [bar addAnimation:change forKey:@"change"];
        if (self.isAnimating) [self moveBar:bar index:index afterDelay:change.duration];
    }];
}

@end
