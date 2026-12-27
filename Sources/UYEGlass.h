#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Liquid Glass for the pages of this tweak and parts of the app, since iOS 26. Its classes are looked up at
// runtime. Without it (isEnabled is NO) the methods that return something optional return nil and the others
// do nothing, so everything needs a fallback.
@interface UYEGlass : NSObject
@property (class, nonatomic, readonly) BOOL isAvailable; // Whether iOS has it
// The settings. Read once, pages that are open can't change their design.
@property (class, nonatomic, readonly) BOOL isEnabled;
@property (class, nonatomic, readonly) BOOL isTabBarEnabled;

+ (nullable UIVisualEffect *)effect;
+ (nullable UIVisualEffectView *)viewWithRadius:(CGFloat)radius; // A radius of 0 is a capsule
+ (void)setRadius:(CGFloat)radius ofView:(UIView *)view;
// Pins the content to the edges of a new capsule
+ (nullable UIVisualEffectView *)viewAround:(UIView *)content insets:(UIEdgeInsets)insets;

// Always return a button, a filled or tinted one without glass. The icon is the name of an SF Symbol.
// They need setTitle:icon:ofButton: to change what they show.
+ (UIButton *)buttonWithTitle:(nullable NSString *)title icon:(nullable NSString *)icon size:(CGFloat)size isProminent:(BOOL)isProminent;
+ (void)setTitle:(nullable NSString *)title icon:(nullable NSString *)icon ofButton:(UIButton *)button;

// Highlights a row of a table that has no background otherwise
+ (void)styleCell:(UITableViewCell *)cell isHighlighted:(BOOL)isHighlighted;

// For the background of a page. Any thread.
+ (nullable UIImage *)blurredCover:(nullable UIImage *)cover;

// For the hooks that replace the app's own backgrounds. NO if there is no glass, or if the user wants less
// transparency: the opaque ones of the app are right then.
@property (class, nonatomic, readonly) BOOL replacesBackgrounds;
// Behind content of the app, doesn't react to touches. The color of the background it replaces keeps the text
// on it readable, the strength is how much of it is left (0 to 1).
+ (nullable UIVisualEffectView *)backgroundWithRadius:(CGFloat)radius color:(nullable UIColor *)color strength:(CGFloat)strength;
+ (void)setColor:(nullable UIColor *)color strength:(CGFloat)strength ofBackground:(UIVisualEffectView *)view;
@end

// The app's mode changed, on the main thread. The colors of UYETheme and the style of what was given to
// applyToController: follow by themselves, it is only needed for things like CGColors and images.
extern NSNotificationName const UYEThemeDidChange;

// The colors of the app's theme for the pages of this tweak, including OLED and custom themes. The app has
// its own light and dark mode, which can differ from the one of iOS.
@interface UYETheme : NSObject
@property (class, nonatomic, readonly) BOOL isDark;
@property (class, nonatomic, readonly) UIColor *backgroundColor;
@property (class, nonatomic, readonly) UIColor *raisedColor; // Of rows, fields and buttons on the background
@property (class, nonatomic, readonly) UIColor *textColor;
@property (class, nonatomic, readonly) UIColor *secondaryTextColor;
@property (class, nonatomic, readonly) UIColor *separatorColor;
@property (class, nonatomic, readonly) UIColor *accentColor; // For progress and what is selected
// Sets overrideUserInterfaceStyle, so that system controls match
+ (void)applyToController:(UIViewController *)controller;
// The same for a view that is added to a page of the app. Views of UYEGlass do that by themselves.
+ (void)applyToView:(UIView *)view;
@end

NS_ASSUME_NONNULL_END
