#import "uYouPlus.h"
#import "UYEGlass.h"
#import <YouTubeHeader/GOODialogView.h>
#import <YouTubeHeader/YTAlertView.h>

// Liquid Glass for what the app shows for a moment: messages at the bottom, dialogs and hints. The menus are
// in UYEGlassSheets.x. The glass keeps some of the color of the background that it replaces, as some of them
// are dark in light mode or the other way round. So the texts of the app remain readable and aren't changed.
// A background that isn't found stays as it is.

@interface MDCSnackbarMessageView : UIView
@property (nonatomic, readonly) UIView *glassEffectView; // The background, a flat color
- (void)setCornerRadius:(CGFloat)radius;
@end

@interface GOOHUDMessageViewDefault : UIView
@property (nonatomic, readonly) UIView *containerView;
@end

@interface YTHUDSnackbarMessageView : UIView
@end

@interface YTHUDCollapsingSnackbarMessageView : UIView
@end

@interface GOODialogViewAction (UYEGlass)
@property (nonatomic, readonly) UIButton *button;
@property (nonatomic, readonly) int style;
@end

@interface YTBubbleHintView : UIView
@end

static const CGFloat kMessageRadius = 22;
static const CGFloat kDialogRadius = 28;
static const CGFloat kHintRadius = 16;
static const CGFloat kButtonHeight = 40;
static const CGFloat kMessageStrength = 0.75;
static const CGFloat kDialogStrength = 0.5;
static const int kDefaultStyle = 0;
static const int kCancelStyle = 1;

static const void *kGlassKey = &kGlassKey;
static const void *kCapsuleKey = &kCapsuleKey;
static const void *kRetryKey = &kRetryKey;

#pragma mark - Helpers

static UIVisualEffectView *glassOf(UIView *view) {
    return view ? objc_getAssociatedObject(view, kGlassKey) : nil;
}

static id objectOfIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(object, ivar) : nil;
}

static UIColor *opaqueColorOf(CALayer *layer) {
    CGColorRef color = layer.backgroundColor;
    if (!color || CGColorGetPattern(color) || CGColorGetAlpha(color) < 0.5) return nil;
    return [UIColor colorWithCGColor:color];
}

// Behind everything else in the view, once. Without a new color it only gets its size.
static void addGlass(UIView *view, CGRect frame, CGFloat radius, UIColor *color, CGFloat strength) {
    UIVisualEffectView *glass = glassOf(view);
    if (!glass) {
        glass = [UYEGlass backgroundWithRadius:radius color:color strength:strength];
        if (!glass) return;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(view, kGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [view insertSubview:glass atIndex:0];
    } else if (color) {
        [UYEGlass setColor:color strength:strength ofBackground:glass];
    }
    if (!CGRectEqualToRect(glass.frame, frame)) glass.frame = frame;
}

// Removes the colors that fill the whole root, whichever layer has them, and returns the one that was visible
static UIColor *takeBackground(CALayer *layer, CALayer *root) {
    if ([layer.delegate isKindOfClass:[UIVisualEffectView class]]) return nil;
    CGSize size = [root convertRect:layer.bounds fromLayer:layer].size;
    if (size.width < root.bounds.size.width * 0.95 || size.height < root.bounds.size.height * 0.95) return nil;

    UIColor *color = opaqueColorOf(layer);
    if (color) layer.backgroundColor = NULL;
    for (CALayer *sublayer in [layer.sublayers copy]) {
        color = takeBackground(sublayer, root) ?: color;
    }
    return color;
}

static BOOL isSameColor(UIColor *first, UIColor *second) {
    CGFloat a[4], b[4];
    if (![first getRed:&a[0] green:&a[1] blue:&a[2] alpha:&a[3]] || ![second getRed:&b[0] green:&b[1] blue:&b[2] alpha:&b[3]]) return NO;
    return fabs(a[0] - b[0]) < 0.02 && fabs(a[1] - b[1]) < 0.02 && fabs(a[2] - b[2]) < 0.02;
}

// Labels and contents that repeat the color of what they are on
static void removeColor(UIColor *color, CALayer *layer, NSInteger depth) {
    for (CALayer *sublayer in [layer.sublayers copy]) {
        if ([sublayer.delegate isKindOfClass:[UIVisualEffectView class]]) continue;
        UIColor *ownColor = opaqueColorOf(sublayer);
        if (ownColor && isSameColor(ownColor, color)) sublayer.backgroundColor = NULL;
        if (depth > 0) removeColor(color, sublayer, depth - 1);
    }
}

#pragma mark - Messages

%group MaterialSnackbar
%hook MDCSnackbarMessageView
- (void)layoutSubviews {
    %orig;
    if (!UYEGlass.replacesBackgrounds && !glassOf(self)) return;
    UIView *background = self.glassEffectView;
    if ([background isKindOfClass:[UIVisualEffectView class]] && ((UIVisualEffectView *)background).effect) return; // The app does it itself
    UIColor *color = opaqueColorOf(background.layer);
    if (!background || (!color && !glassOf(self))) return;
    background.hidden = YES;
    // Only once, it may need a new layout
    if (!glassOf(self) && [self respondsToSelector:@selector(setCornerRadius:)]) [self setCornerRadius:kMessageRadius];
    addGlass(self, self.bounds, kMessageRadius, color, kMessageStrength);
}
%end
%end

%group MaterialSnackbarShadow
%hook MDCSnackbarMessageView
// The glass has its own
- (BOOL)shouldDrawLegacyShadow {
    return UYEGlass.replacesBackgrounds ? NO : %orig;
}
%end
%end

%group HUD
%hook GOOHUDMessageViewDefault
- (void)layoutSubviews {
    %orig;
    if (!UYEGlass.replacesBackgrounds && !glassOf(self.containerView)) return;
    UIView *container = self.containerView;
    UIColor *color = opaqueColorOf(container.layer);
    if (!container || (!color && !glassOf(container))) return;
    addGlass(container, container.bounds, kMessageRadius, color, kMessageStrength);
    container.layer.backgroundColor = NULL;
    container.layer.cornerRadius = kMessageRadius;
    self.layer.shadowOpacity = 0;
}
%end
%end

// The server describes the content of these
static void styleServerMessage(UIView *view) {
    if (!UYEGlass.replacesBackgrounds && !glassOf(view)) return;
    UIView *content = objectOfIvar(view, "_contentView");
    if (![content isKindOfClass:[UIView class]] || CGRectIsEmpty(content.bounds)) return;

    UIColor *color = takeBackground(content.layer, content.layer);
    if (color || glassOf(view)) {
        addGlass(view, [view convertRect:content.bounds fromView:content], kMessageRadius, color, kMessageStrength);
        view.layer.backgroundColor = NULL;
        content.layer.cornerRadius = kMessageRadius;
    } else if (!objc_getAssociatedObject(view, kRetryKey)) {
        // It may not be there yet
        objc_setAssociatedObject(view, kRetryKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak UIView *weakView = view;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakView setNeedsLayout]; });
    }
}

%group ServerSnackbar
%hook YTHUDSnackbarMessageView
- (void)layoutSubviews {
    %orig;
    styleServerMessage(self);
}
%end
%end

%group CollapsingSnackbar
%hook YTHUDCollapsingSnackbarMessageView
- (void)layoutSubviews {
    %orig;
    styleServerMessage(self);
}
%end
%end

#pragma mark - Dialogs

// The buttons are only text. The newer ones, YTQTMButton, are capsules already.
static void styleButtons(NSArray<GOODialogViewAction *> *actions, BOOL isDark) {
    Class buttonClass = %c(GOODialogActionMDCButton);
    if (!buttonClass || ![actions isKindOfClass:[NSArray class]]) return;
    NSMutableArray<GOODialogViewAction *> *mainActions = [NSMutableArray array];
    for (GOODialogViewAction *action in actions) {
        if (![action respondsToSelector:@selector(button)] || ![action respondsToSelector:@selector(style)]) return;
        if (action.style == kDefaultStyle) [mainActions addObject:action];
    }

    // Of the dialog, which can be dark in light mode
    UIColor *textColor = [UIColor colorWithWhite:isDark ? 0.95 : 0.06 alpha:1];
    UIColor *inverseColor = [UIColor colorWithWhite:isDark ? 0.06 : 1 alpha:1];
    BOOL isContrastHigh = UIAccessibilityDarkerSystemColorsEnabled();
    for (GOODialogViewAction *action in actions) {
        UIButton *button = action.button;
        if (![button isMemberOfClass:buttonClass]) continue;
        // None stands out if there are several
        BOOL isMain = mainActions.count == 1 && action == mainActions.firstObject;

        UIView *capsule = objc_getAssociatedObject(button, kCapsuleKey);
        if (!capsule) {
            capsule = [[UIView alloc] init];
            capsule.userInteractionEnabled = NO;
            capsule.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            objc_setAssociatedObject(button, kCapsuleKey, capsule, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [button insertSubview:capsule atIndex:0];
        }
        CGRect bounds = button.bounds;
        capsule.frame = CGRectInset(bounds, 0, MAX(0, (bounds.size.height - kButtonHeight) / 2));
        capsule.layer.cornerRadius = MIN(capsule.bounds.size.height, capsule.bounds.size.width) / 2;
        capsule.backgroundColor = isMain ? textColor : [textColor colorWithAlphaComponent:isContrastHigh ? 0.25 : 0.12];

        // Destructive ones keep their own color
        if (action.style != kDefaultStyle && action.style != kCancelStyle) continue;
        UIColor *color = isMain ? inverseColor : textColor;
        [button setTitleColor:color forState:UIControlStateNormal];
        button.imageView.tintColor = color;
    }
}

static void styleButtonsOf(GOODialogView *view) {
    UIVisualEffectView *glass = glassOf(view);
    if (glass && [view respondsToSelector:@selector(actions)]) styleButtons([view actions], glass.overrideUserInterfaceStyle == UIUserInterfaceStyleDark);
}

%group Dialog
%hook GOODialogView
- (void)layoutSubviews {
    %orig;
    // The menus use the same view, but aren't alerts
    if (![self.superview isKindOfClass:%c(YTAlertView)]) return;
    if (!UYEGlass.replacesBackgrounds && !glassOf(self)) return;
    UIColor *color = opaqueColorOf(self.layer);
    if (!color && !glassOf(self)) return;

    addGlass(self, self.bounds, kDialogRadius, color, kDialogStrength);
    if (color) {
        removeColor(color, self.layer, 3);
        self.layer.backgroundColor = NULL; // The OLED theme makes it black again if the color of the view is set
    }
    self.layer.cornerRadius = kDialogRadius;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;
    styleButtonsOf(self);
}
%end
%end

%group DialogButtons
%hook GOODialogView
- (void)updateButtonColors {
    %orig;
    styleButtonsOf(self);
}
%end
%end

%group DialogColor
%hook GOOModalView
- (void)setDialogBackgroundColor:(UIColor *)color {
    %orig;
    for (UIView *view in self.subviews) {
        if ([view isKindOfClass:%c(GOODialogView)]) [view setNeedsLayout];
    }
}
%end
%end

#pragma mark - Hints

%group HintColor
%hook YTBubbleHintView
- (void)updateHintColor {
    %orig;
    UIView *background = objectOfIvar(self, "_backgroundView");
    if (![background isKindOfClass:[UIView class]] || (!UYEGlass.replacesBackgrounds && !glassOf(background))) return;
    UIColor *color = opaqueColorOf(background.layer);
    if (!color) return;
    // The arrow is a picture and keeps its color
    addGlass(background, background.bounds, kHintRadius, color, kMessageStrength);
    background.layer.backgroundColor = NULL;
}
%end
%end

%group HintCorners
%hook YTBubbleHintView
- (CGFloat)bubbleHintCornerRadius {
    return UYEGlass.replacesBackgrounds ? kHintRadius : %orig;
}
%end
%end

%ctor {
    if (!UYEGlass.isEnabled) return;
    Class snackbarClass = %c(MDCSnackbarMessageView);
    if ([snackbarClass instancesRespondToSelector:@selector(glassEffectView)]) {
        %init(MaterialSnackbar);
        if ([snackbarClass instancesRespondToSelector:@selector(shouldDrawLegacyShadow)]) %init(MaterialSnackbarShadow);
    }
    if ([%c(GOOHUDMessageViewDefault) instancesRespondToSelector:@selector(containerView)]) %init(HUD);
    if (%c(YTHUDSnackbarMessageView)) %init(ServerSnackbar);
    if (%c(YTHUDCollapsingSnackbarMessageView)) %init(CollapsingSnackbar);
    if (%c(YTAlertView) && %c(GOODialogView)) {
        %init(Dialog);
        if ([%c(GOODialogView) instancesRespondToSelector:@selector(updateButtonColors)]) %init(DialogButtons);
        if ([%c(GOOModalView) instancesRespondToSelector:@selector(setDialogBackgroundColor:)]) %init(DialogColor);
    }
    Class hintClass = %c(YTBubbleHintView);
    if ([hintClass instancesRespondToSelector:@selector(updateHintColor)]) %init(HintColor);
    if ([hintClass instancesRespondToSelector:@selector(bubbleHintCornerRadius)]) %init(HintCorners);
}
