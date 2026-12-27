#import "UYEGlass.h"
#import "uYouPlus.h"
#import "UYEFeatures.h"
#import "UYTLog.h"
#import <CoreImage/CoreImage.h>
#import <objc/message.h>

NSNotificationName const UYEThemeDidChange = @"UYEThemeDidChange";

@protocol UYEGlassEffect <NSObject>
+ (UIVisualEffect *)effectWithStyle:(NSInteger)style;
@property (nonatomic, getter=isInteractive) BOOL interactive;
@property (nonatomic, copy) UIColor *tintColor;
@end

@protocol UYECornerRadius <NSObject>
+ (id)fixedRadius:(CGFloat)radius;
@end

@protocol UYECornerConfiguration <NSObject>
+ (id)capsuleConfiguration;
+ (id)configurationWithUniformRadius:(id)radius;
@end

@protocol UYECorners <NSObject>
@property (nonatomic, copy) id cornerConfiguration;
@end

@protocol UYEGlassButtonConfiguration <NSObject>
+ (UIButtonConfiguration *)glassButtonConfiguration;
+ (UIButtonConfiguration *)prominentGlassButtonConfiguration;
@end

@protocol UYEColorPalette <NSObject>
+ (id)darkPalette;
+ (id)lightPalette;
@end

@interface UYETheme ()
+ (void)followPlaceOfView:(UIView *)view;
@end

#pragma mark - Views that know their mode

// On a page of the app they get its mode. On a page that has set its own, for example a dark player, they get that.
@interface UYEGlassView : UIVisualEffectView
@end

@implementation UYEGlassView
- (void)didMoveToWindow {
    [super didMoveToWindow];
    [UYETheme followPlaceOfView:self];
}
@end

@interface UYEGlassButton : UIButton
@property (nonatomic) CGFloat fontSize;
@end

@implementation UYEGlassButton
- (void)didMoveToWindow {
    [super didMoveToWindow];
    [UYETheme followPlaceOfView:self];
}
@end

// UITableViewCell's own background can't be used: the OLED and custom themes paint it over
@interface UYECellBackground : UIView
@property (nonatomic, strong) UIView *highlightView;
@end

@implementation UYECellBackground
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    _highlightView = [[UIView alloc] init];
    _highlightView.layer.cornerRadius = 14;
    _highlightView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_highlightView];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.highlightView.frame = CGRectInset(self.bounds, 8, 2);
}
@end

static CGFloat luminanceOf(UIColor *color) {
    CGFloat red = 0, green = 0, blue = 0, alpha = 0;
    if (![color getRed:&red green:&green blue:&blue alpha:&alpha]) return 0;
    return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

@implementation UYEGlass

#pragma mark - Settings

+ (BOOL)isAvailable {
    static BOOL isAvailable;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (@available(iOS 26.0, *)) {
            isAvailable = [NSClassFromString(@"UIGlassEffect") respondsToSelector:@selector(effectWithStyle:)]
                && [UIButtonConfiguration respondsToSelector:@selector(glassButtonConfiguration)]
                && [UIButtonConfiguration respondsToSelector:@selector(prominentGlassButtonConfiguration)];
        }
    });
    return isAvailable;
}

+ (BOOL)isEnabled {
    static BOOL isEnabled;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        isEnabled = self.isAvailable && IS_ENABLED(kUYELiquidGlass);
    });
    return isEnabled;
}

+ (BOOL)isTabBarEnabled {
    static BOOL isEnabled;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        isEnabled = self.isEnabled && IS_ENABLED(kUYEGlassTabBar);
    });
    return isEnabled;
}

+ (BOOL)replacesBackgrounds {
    return self.isEnabled && !UIAccessibilityIsReduceTransparencyEnabled();
}

#pragma mark - Views

+ (UIVisualEffect *)effect {
    if (!self.isEnabled) return nil;
    UIVisualEffect *effect = [(Class<UYEGlassEffect>)NSClassFromString(@"UIGlassEffect") effectWithStyle:0];
    if ([effect respondsToSelector:@selector(setInteractive:)]) ((id<UYEGlassEffect>)effect).interactive = YES;
    return effect;
}

+ (UIVisualEffectView *)viewWithRadius:(CGFloat)radius {
    if (!self.isEnabled) return nil;
    UIVisualEffectView *view = [[UYEGlassView alloc] initWithEffect:[self effect]];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [self setRadius:radius ofView:view];
    return view;
}

+ (void)setRadius:(CGFloat)radius ofView:(UIView *)view {
    if (!self.isEnabled || ![view respondsToSelector:@selector(setCornerConfiguration:)]) return;
    Class<UYECornerConfiguration> configurationClass = NSClassFromString(@"UICornerConfiguration");
    Class<UYECornerRadius> radiusClass = NSClassFromString(@"UICornerRadius");
    if (![configurationClass respondsToSelector:@selector(capsuleConfiguration)]) return;
    if (radius <= 0) {
        ((id<UYECorners>)view).cornerConfiguration = [configurationClass capsuleConfiguration];
    } else if ([configurationClass respondsToSelector:@selector(configurationWithUniformRadius:)] && [radiusClass respondsToSelector:@selector(fixedRadius:)]) {
        ((id<UYECorners>)view).cornerConfiguration = [configurationClass configurationWithUniformRadius:[radiusClass fixedRadius:radius]];
    }
}

+ (UIVisualEffectView *)viewAround:(UIView *)content insets:(UIEdgeInsets)insets {
    UIVisualEffectView *view = [self viewWithRadius:0];
    if (!view) return nil;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [view.contentView addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:view.contentView.topAnchor constant:insets.top],
        [content.bottomAnchor constraintEqualToAnchor:view.contentView.bottomAnchor constant:-insets.bottom],
        [content.leadingAnchor constraintEqualToAnchor:view.contentView.leadingAnchor constant:insets.left],
        [content.trailingAnchor constraintEqualToAnchor:view.contentView.trailingAnchor constant:-insets.right]
    ]];
    return view;
}

+ (UIVisualEffectView *)backgroundWithRadius:(CGFloat)radius color:(UIColor *)color strength:(CGFloat)strength {
    if (!self.isEnabled) return nil;
    // Not a UYEGlassView, the color decides its mode
    UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:nil];
    view.userInteractionEnabled = NO;
    [self setRadius:radius ofView:view];
    [self setColor:color strength:strength ofBackground:view];
    return view;
}

+ (void)setColor:(UIColor *)color strength:(CGFloat)strength ofBackground:(UIVisualEffectView *)view {
    if (!self.isEnabled) return;
    if (UIAccessibilityDarkerSystemColorsEnabled()) strength = MAX(strength, 0.85); // Increase Contrast
    UIUserInterfaceStyle style = (color ? luminanceOf(color) > 0.5 : !UYETheme.isDark) ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark;
    if (view.overrideUserInterfaceStyle != style) view.overrideUserInterfaceStyle = style;

    UIVisualEffect *effect = [(Class<UYEGlassEffect>)NSClassFromString(@"UIGlassEffect") effectWithStyle:0];
    if (color && [effect respondsToSelector:@selector(setTintColor:)]) {
        UIColor *tint = [color colorWithAlphaComponent:strength];
        UIColor *oldTint = [view.effect respondsToSelector:@selector(tintColor)] ? ((id<UYEGlassEffect>)view.effect).tintColor : nil;
        if ([oldTint isEqual:tint]) return; // Called for each layout
        ((id<UYEGlassEffect>)effect).tintColor = tint;
    }
    view.effect = effect;
}

#pragma mark - Buttons

+ (UIButton *)buttonWithTitle:(NSString *)title icon:(NSString *)icon size:(CGFloat)size isProminent:(BOOL)isProminent {
    UIButtonConfiguration *configuration;
    if (self.isEnabled) {
        Class<UYEGlassButtonConfiguration> configurationClass = (Class<UYEGlassButtonConfiguration>)[UIButtonConfiguration class];
        configuration = isProminent ? [configurationClass prominentGlassButtonConfiguration] : [configurationClass glassButtonConfiguration];
    } else {
        configuration = isProminent ? [UIButtonConfiguration filledButtonConfiguration] : [UIButtonConfiguration grayButtonConfiguration];
    }
    // Black and white like the app's own buttons. These two follow the mode of where the button is.
    configuration.baseForegroundColor = isProminent ? [UIColor systemBackgroundColor] : [UIColor labelColor];
    if (isProminent) configuration.baseBackgroundColor = [UIColor labelColor];
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.titleLineBreakMode = NSLineBreakByTruncatingTail;
    configuration.imagePadding = 6;
    CGFloat padding = title ? 14 : 0;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(0, padding, 0, padding);
    configuration.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightSemibold];

    UYEGlassButton *button = [UYEGlassButton buttonWithConfiguration:configuration primaryAction:nil];
    button.fontSize = size;
    [self setTitle:title icon:icon ofButton:button];
    return button;
}

+ (void)setTitle:(NSString *)title icon:(NSString *)icon ofButton:(UIButton *)button {
    UIButtonConfiguration *configuration = button.configuration;
    if (!configuration) return;
    CGFloat size = [button isKindOfClass:[UYEGlassButton class]] ? ((UYEGlassButton *)button).fontSize : [UIFont buttonFontSize];
    NSDictionary *attributes = @{NSFontAttributeName: [UIFont systemFontOfSize:size weight:UIFontWeightSemibold]};
    configuration.attributedTitle = title ? [[NSAttributedString alloc] initWithString:title attributes:attributes] : nil;
    configuration.image = icon ? [UIImage systemImageNamed:icon] : nil;
    button.configuration = configuration;
}

#pragma mark - Content

+ (void)styleCell:(UITableViewCell *)cell isHighlighted:(BOOL)isHighlighted {
    if (![cell.backgroundView isKindOfClass:[UYECellBackground class]]) {
        cell.automaticallyUpdatesBackgroundConfiguration = NO;
        cell.backgroundConfiguration = nil;
        cell.backgroundColor = [UIColor clearColor];
        cell.backgroundView = [[UYECellBackground alloc] init];
        // Instead of the grey ones
        cell.selectedBackgroundView = [[UIView alloc] init];
        cell.multipleSelectionBackgroundView = [[UIView alloc] init];
    }
    cell.configurationUpdateHandler = ^(UITableViewCell *updatedCell, UICellConfigurationState *state) {
        UYECellBackground *background = (UYECellBackground *)updatedCell.backgroundView;
        if (![background isKindOfClass:[UYECellBackground class]]) return;
        BOOL isVisible = isHighlighted || state.isSelected || state.isHighlighted;
        background.highlightView.backgroundColor = isVisible ? [[UIColor labelColor] colorWithAlphaComponent:0.1] : [UIColor clearColor];
    };
    [cell setNeedsUpdateConfiguration];
}

+ (UIImage *)blurredCover:(UIImage *)cover {
    if (cover.size.width <= 0 || cover.size.height <= 0) return nil;

    // It is only colors in the end, so a small one is enough
    CGRect rect = CGRectMake(0, 0, 96, 96);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    UIImage *small = [[[UIGraphicsImageRenderer alloc] initWithSize:rect.size format:format] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [cover drawInRect:rect];
    }];
    if (!small.CGImage) return nil;

    CIImage *image = [[CIImage imageWithCGImage:small.CGImage] imageByClampingToExtent];
    image = [image imageByApplyingFilter:@"CIGaussianBlur" withInputParameters:@{kCIInputRadiusKey: @12}];
    image = [image imageByApplyingFilter:@"CIColorControls" withInputParameters:@{kCIInputSaturationKey: @1.3}];
    static CIContext *context;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        context = [CIContext context];
    });
    CGImageRef result = [context createCGImage:image fromRect:rect];
    if (!result) return nil;
    UIImage *blurred = [UIImage imageWithCGImage:result];
    CGImageRelease(result);
    return blurred;
}

@end

#pragma mark - Theme

typedef NS_ENUM(NSInteger, UYEPageStyle) {
    UYEPageStyleUnknown = -1,
    UYEPageStyleLight = 0,
    UYEPageStyleDark = 1
};

// The last one that was read on the main thread
static _Atomic NSInteger lastPageStyle = UYEPageStyleUnknown;

static NSInteger pageStyleOf(id object) {
    if (![object respondsToSelector:@selector(pageStyle)]) return UYEPageStyleUnknown;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(object, @selector(pageStyle));
}

static NSInteger currentPageStyle(void) {
    Class controllerClass = NSClassFromString(@"YTPageStyleController");
    if ([controllerClass respondsToSelector:@selector(pageStyle)]) return pageStyleOf(controllerClass);

    // Newer versions only have it as a property of the app's view controller
    id<UIApplicationDelegate> delegate = [UIApplication sharedApplication].delegate;
    Ivar ivar = delegate ? class_getInstanceVariable(object_getClass(delegate), "_appViewController") : NULL;
    NSInteger style = pageStyleOf(ivar ? object_getIvar(delegate, ivar) : nil);
    if (style != UYEPageStyleUnknown) return style;

    // The app isn't ready yet
    NSNumber *saved = [[NSUserDefaults standardUserDefaults] objectForKey:@"page_style"];
    if ([saved isKindOfClass:[NSNumber class]]) return saved.integerValue;
    return [UIScreen mainScreen].traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? UYEPageStyleDark : UYEPageStyleLight;
}

static UIColor *paletteColor(BOOL isDark, NSArray<NSString *> *names) {
    Class paletteClass = NSClassFromString(@"YTCommonColorPalette") ?: NSClassFromString(@"YTColorPalette");
    SEL paletteSelector = isDark ? @selector(darkPalette) : @selector(lightPalette);
    if (![paletteClass respondsToSelector:paletteSelector]) return nil;
    id palette = isDark ? [(Class<UYEColorPalette>)paletteClass darkPalette] : [(Class<UYEColorPalette>)paletteClass lightPalette];
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if (![palette respondsToSelector:selector]) continue;
        UIColor *color = ((id (*)(id, SEL))objc_msgSend)(palette, selector);
        if ([color isKindOfClass:[UIColor class]]) return color;
    }
    return nil;
}

static UIColor *mix(UIColor *color, UIColor *other, CGFloat amount) {
    CGFloat c[4], o[4];
    if (![color getRed:&c[0] green:&c[1] blue:&c[2] alpha:&c[3]] || ![other getRed:&o[0] green:&o[1] blue:&o[2] alpha:&o[3]]) return color;
    return [UIColor colorWithRed:c[0] + (o[0] - c[0]) * amount green:c[1] + (o[1] - c[1]) * amount blue:c[2] + (o[2] - c[2]) * amount alpha:1];
}

static UIColor *backgroundOf(BOOL isDark) {
    UIColor *color = paletteColor(isDark, @[@"baseBackground", @"background1", @"brandBackgroundSolid"]);
    CGFloat red, green, blue, alpha;
    if ([color getRed:&red green:&green blue:&blue alpha:&alpha] && alpha > 0.99) return color;
    return [UIColor colorWithWhite:isDark ? 0.06 : 1 alpha:1];
}

// The custom theme can have any color as the dark background
static UIColor *readableColor(UIColor *color, BOOL isDark, CGFloat difference) {
    CGFloat background = luminanceOf(backgroundOf(isDark));
    if (color && fabs(luminanceOf(color) - background) >= difference) return color;
    return [UIColor colorWithWhite:background > 0.5 ? 0.06 : 0.95 alpha:1]; // Low contrast mode changes whiteColor
}

static UIColor *textOf(BOOL isDark) {
    return readableColor(paletteColor(isDark, @[@"textPrimary"]), isDark, 0.35);
}

// It is resolved again when the style of a view changes, which happens together with the app's mode
static UIColor *colorForMode(UIColor *(^provider)(BOOL isDark)) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return provider(UYETheme.isDark);
    }];
}

@implementation UYETheme

// All views and controllers that follow the app
+ (NSHashTable *)followers {
    static NSHashTable *followers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        followers = [NSHashTable weakObjectsHashTable];
    });
    return followers;
}

+ (BOOL)isDark {
    if (![NSThread isMainThread]) {
        NSInteger style = lastPageStyle;
        if (style == UYEPageStyleUnknown) style = [[NSUserDefaults standardUserDefaults] integerForKey:@"page_style"];
        return style == UYEPageStyleDark;
    }
    NSInteger style = currentPageStyle();
    NSInteger oldStyle = lastPageStyle;
    lastPageStyle = style;
    if (oldStyle != UYEPageStyleUnknown && oldStyle != style) {
        // Not while a view is being drawn
        dispatch_async(dispatch_get_main_queue(), ^{ [self modeDidChange]; });
    }
    return style == UYEPageStyleDark;
}

+ (void)modeDidChange {
    UYTDebugInfo(@"[UYETheme] The app is %@ now", self.isDark ? @"dark" : @"light");
    for (id follower in self.followers.allObjects) [self updateFollower:follower];
    [[NSNotificationCenter defaultCenter] postNotificationName:UYEThemeDidChange object:nil];
}

+ (void)updateFollower:(id)follower {
    UIUserInterfaceStyle style = luminanceOf(backgroundOf(self.isDark)) > 0.5 ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark;
    if ([follower isKindOfClass:[UIViewController class]]) {
        ((UIViewController *)follower).overrideUserInterfaceStyle = style;
    } else {
        ((UIView *)follower).overrideUserInterfaceStyle = style;
    }
}

+ (void)applyToController:(UIViewController *)controller {
    [self.followers addObject:controller];
    [self updateFollower:controller];
}

+ (void)applyToView:(UIView *)view {
    [self.followers addObject:view];
    [self updateFollower:view];
}

+ (void)followPlaceOfView:(UIView *)view {
    if (!view.window || [self.followers containsObject:view]) return;
    // The app may set none, or one that differs from its own mode
    for (UIResponder *responder = view.nextResponder; responder && ![responder isKindOfClass:[UIWindow class]]; responder = responder.nextResponder) {
        BOOL hasStyle = [responder isKindOfClass:[UIView class]] || [responder isKindOfClass:[UIViewController class]];
        if (hasStyle && ((UIView *)responder).overrideUserInterfaceStyle != UIUserInterfaceStyleUnspecified) return;
    }
    [self applyToView:view];
}

#pragma mark - Colors

+ (UIColor *)backgroundColor {
    return colorForMode(^UIColor *(BOOL isDark) { return backgroundOf(isDark); });
}

// Not the one of the app, which the themes make as dark as the background
+ (UIColor *)raisedColor {
    return colorForMode(^UIColor *(BOOL isDark) { return mix(backgroundOf(isDark), textOf(isDark), isDark ? 0.1 : 0.055); });
}

+ (UIColor *)textColor {
    return colorForMode(^UIColor *(BOOL isDark) { return textOf(isDark); });
}

+ (UIColor *)secondaryTextColor {
    return colorForMode(^UIColor *(BOOL isDark) {
        UIColor *color = paletteColor(isDark, @[@"textSecondary"]);
        UIColor *readable = readableColor(color, isDark, 0.3);
        return readable == color ? color : mix(backgroundOf(isDark), readable, 0.65);
    });
}

+ (UIColor *)separatorColor {
    return colorForMode(^UIColor *(BOOL isDark) {
        return [textOf(isDark) colorWithAlphaComponent:UIAccessibilityDarkerSystemColorsEnabled() ? 0.4 : 0.14];
    });
}

+ (UIColor *)accentColor {
    return colorForMode(^UIColor *(BOOL isDark) {
        UIColor *color = paletteColor(isDark, @[@"themedBlue", @"callToAction"])
            ?: (isDark ? [UIColor colorWithRed:0.243 green:0.651 blue:1 alpha:1] : [UIColor colorWithRed:0.024 green:0.373 blue:0.831 alpha:1]);
        return readableColor(color, isDark, 0.2);
    });
}

@end

#pragma mark - Changes of the mode

static void checkMode(void) {
    // The app may only react to it later
    for (NSNumber *delay in @[@0, @0.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            (void)UYETheme.isDark;
        });
    }
}

// For methods without a result and with one argument, that is an object or a NSInteger
static void checkModeAfter(NSString *className, NSString *selectorName) {
    Class class = NSClassFromString(className);
    SEL selector = NSSelectorFromString(selectorName);
    if (!class || ![class instancesRespondToSelector:selector]) return;
    __block IMP original = NULL;
    IMP hook = imp_implementationWithBlock(^(id self, void *argument) {
        if (original) ((void (*)(id, SEL, void *))original)(self, selector, argument);
        checkMode();
    });
    IMP result = NULL;
    MSHookMessageEx(class, selector, hook, &result);
    original = result;
}

__attribute__((constructor)) static void watchMode(void) {
    @autoreleasepool {
        checkModeAfter(@"YTPageStyleController", @"setAppThemeSetting:");
        checkModeAfter(@"YTPageStyleControllerImpl", @"setAppThemeSetting:");
        // It can follow the mode of iOS
        checkModeAfter(@"YTAppViewController", @"traitCollectionDidChange:");
        checkModeAfter(@"YTAppViewControllerImpl", @"traitCollectionDidChange:");
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *notification) {
            checkMode();
        }];
        UYTDebugInfo(@"[UYEGlass] available %d, enabled %d, tab bar %d, compatibility mode %d", UYEGlass.isAvailable, UYEGlass.isEnabled, UYEGlass.isTabBarEnabled,
            [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIDesignRequiresCompatibility"] boolValue]);
    }
}
