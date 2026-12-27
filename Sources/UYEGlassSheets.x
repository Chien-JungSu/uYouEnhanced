#import "uYouPlus.h"
#import "UYEGlass.h"

// The app's menus and bottom sheets on Liquid Glass. All of them, those of the tweaks included, end up in a
// YTBottomSheetController that has a YTActionSheetDialogViewController:
//   YTSheetContainerView > (view port) > sheet, which is dragged > scroll view > dialog view and header
// The glass lies behind the sheet and only covers the part of it that can be seen, the sheet itself is longer
// than that. Its size and layout remain the app's, as many of its menus come from the server. A sheet with
// another structure stays as it is. Small menus that point at a button are GOOPopoverMenuViews.

static const CGFloat kSheetRadius = 28;
static const CGFloat kPopoverRadius = 20;
static const CGFloat kFadeHeight = 12;
static const CGFloat kStrength = 0.4; // Of the sheet's own color

static const void *kGlassKey = &kGlassKey;
static const void *kFadeKey = &kFadeKey;
static const void *kPaperKey = &kPaperKey;

@interface YTDialogContainerScrollView : UIScrollView
- (UIView *)dialogView;
- (UIView *)headerView;
@end

@interface YTActionSheetDialogViewController : UIViewController
@end

@interface YTDraggableView : UIView
@end

@interface YTSheetContainerView : UIView
- (UIView *)sheet;
- (UIView *)contentView;
@end

@interface YTBottomSheetController : UIViewController
- (UIViewController *)contentViewController;
@end

@interface GOOPopoverView : UIView
@end

@protocol UYEElevatedLayer <NSObject>
- (void)setElevation:(CGFloat)elevation;
@end

static id valueOfIvar(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(object, ivar) : nil;
}

static UIView *viewOfIvar(id object, const char *name) {
    UIView *view = valueOfIvar(object, name);
    return [view isKindOfClass:[UIView class]] ? view : nil;
}

static UIVisualEffectView *glassOf(UIView *view) {
    return view ? objc_getAssociatedObject(view, kGlassKey) : nil;
}

static UIVisualEffectView *addGlass(UIView *view, CGFloat radius) {
    UIVisualEffectView *glass = glassOf(view);
    if (glass || !UYEGlass.replacesBackgrounds) return glass;
    glass = [UYEGlass backgroundWithRadius:radius color:nil strength:kStrength];
    if (glass) objc_setAssociatedObject(view, kGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return glass;
}

#pragma mark - Opaque backgrounds

static BOOL getComponents(CGColorRef color, CGFloat components[4]) {
    return color && CGColorGetPattern(color) == NULL
        && [[UIColor colorWithCGColor:color] getRed:&components[0] green:&components[1] blue:&components[2] alpha:&components[3]];
}

// The color of the sheet itself. Wide areas can also have a similar one: almost black or almost white.
static BOOL isPaper(CGColorRef color, UIColor *paper, BOOL isWide) {
    CGFloat c[4], p[4];
    if (!getComponents(color, c) || c[3] < 0.9 || !getComponents(paper.CGColor, p)) return NO;
    if (fabs(c[0] - p[0]) < 0.01 && fabs(c[1] - p[1]) < 0.01 && fabs(c[2] - p[2]) < 0.01) return YES;
    CGFloat brightest = MAX(MAX(c[0], c[1]), c[2]), darkest = MIN(MIN(c[0], c[1]), c[2]);
    BOOL isPaperLight = p[0] + p[1] + p[2] > 1.5;
    return isWide && brightest - darkest < 0.06 && (isPaperLight ? darkest > 0.94 : brightest < 0.25);
}

static void clearLayer(CALayer *layer) {
    id owner = layer.delegate;
    if ([owner isKindOfClass:[UIView class]]) {
        ((UIView *)owner).opaque = NO;
        ((UIView *)owner).backgroundColor = [UIColor clearColor];
    }
    layer.backgroundColor = NULL; // The themes replace the clear color of some views
}

// Rows, headers and element views bring the sheet's color along. Separators are thin or translucent and
// buttons are narrower or have another color, these stay.
static void clearPaper(CALayer *layer, UIColor *paper, CGFloat width, NSInteger depth) {
    if ([layer.delegate isKindOfClass:[UIVisualEffectView class]]) return;
    CGSize size = layer.bounds.size;
    if (layer.backgroundColor && size.height > 4 && isPaper(layer.backgroundColor, paper, size.width >= width - 2)) clearLayer(layer);
    if (depth == 0) return;
    for (CALayer *sublayer in [layer.sublayers copy]) {
        clearPaper(sublayer, paper, width, depth - 1);
    }
}

static UIColor *paperOf(UIView *view) {
    return objc_getAssociatedObject(view, kPaperKey) ?: [UIColor colorWithCGColor:UYETheme.backgroundColor.CGColor];
}

// The owner is what has the glass
static void clearBase(UIView *view, UIView *owner) {
    if (!view) return;
    CGFloat components[4];
    if (getComponents(view.layer.backgroundColor, components) && components[3] > 0.9) {
        UIColor *paper = [UIColor colorWithCGColor:view.layer.backgroundColor];
        objc_setAssociatedObject(owner, kPaperKey, paper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [UYEGlass setColor:paper strength:kStrength ofBackground:glassOf(owner)];
    }
    if (view.layer.backgroundColor) clearLayer(view.layer);
    if (view.layer.shadowOpacity != 0) view.layer.shadowOpacity = 0; // Would be one of the text now
}

#pragma mark - Bottom sheets

static YTDialogContainerScrollView *scrollViewOf(YTSheetContainerView *container) {
    UIView *view = [container contentView];
    BOOL isExpected = [view isKindOfClass:%c(YTDialogContainerScrollView)] && [view respondsToSelector:@selector(dialogView)] && [view respondsToSelector:@selector(headerView)];
    return isExpected ? (YTDialogContainerScrollView *)view : nil;
}

static void updateGlass(YTSheetContainerView *container) {
    UIVisualEffectView *glass = glassOf(container);
    UIView *sheet = [container sheet];
    UIView *host = sheet.superview; // The view port or the container
    if (!glass || !host) return;

    NSArray<UIView *> *views = host.subviews;
    NSUInteger index = glass.superview == host ? [views indexOfObjectIdenticalTo:glass] : NSNotFound;
    if (index == NSNotFound || index + 1 != [views indexOfObjectIdenticalTo:sheet]) [host insertSubview:glass belowSubview:sheet];

    CGRect frame = CGRectIntersection(sheet.frame, host.bounds);
    BOOL isHidden = CGRectIsNull(frame) || frame.size.height < 1 || frame.size.width < 1;
    if (glass.hidden != isHidden) glass.hidden = isHidden;
    if (isHidden) return;
    // At the bottom of the screen the round corners are below it
    UIWindow *window = host.window;
    if (window && CGRectGetMaxY([host convertRect:frame toView:window]) > CGRectGetMaxY(window.bounds) - 1) frame.size.height += kSheetRadius * 1.5;
    if (!CGRectEqualToRect(glass.frame, frame)) glass.frame = frame;
}

// The header and the footer stay in place while the rows scroll. They were opaque, so now the rows have to
// end there.
static void updateFade(YTSheetContainerView *container) {
    if (!glassOf(container)) return;
    YTDialogContainerScrollView *scrollView = scrollViewOf(container);
    UIView *dialogView = [scrollView dialogView];
    UIView *headerView = [scrollView headerView];
    UIView *footerView = viewOfIvar(container, "_stickyFooterView");
    if (!dialogView) return;

    CGRect bounds = dialogView.bounds;
    CGFloat top = 0, bottom = bounds.size.height;
    if (headerView.superview == scrollView && dialogView.superview == scrollView && !headerView.hidden) {
        top = MAX(0, CGRectGetMaxY(headerView.frame) - CGRectGetMinY(dialogView.frame));
    }
    if (footerView.superview && !footerView.hidden && footerView.bounds.size.height > 0) {
        bottom = MIN(bottom, [dialogView convertPoint:CGPointZero fromView:footerView].y);
    }

    CAGradientLayer *fade = objc_getAssociatedObject(dialogView, kFadeKey);
    BOOL isTopCut = top > 0.5, isBottomCut = bottom < bounds.size.height - 0.5;
    if ((!isTopCut && !isBottomCut) || bottom - top < 2 * kFadeHeight) {
        if (fade && dialogView.layer.mask == fade) dialogView.layer.mask = nil;
        return;
    }
    if (dialogView.layer.mask && dialogView.layer.mask != fade) return; // The app's own

    if (!fade) {
        fade = [CAGradientLayer layer];
        objc_setAssociatedObject(dialogView, kFadeKey, fade, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGFloat height = bottom - top;
    CGFloat topFade = isTopCut ? MIN(kFadeHeight, top) / height : 0;
    CGFloat bottomFade = isBottomCut ? kFadeHeight / height : 0;
    id opaque = (id)[UIColor blackColor].CGColor, clear = (id)[UIColor clearColor].CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    fade.frame = CGRectMake(bounds.origin.x, bounds.origin.y + top, bounds.size.width, height);
    fade.colors = @[isTopCut ? clear : opaque, opaque, opaque, isBottomCut ? clear : opaque];
    fade.locations = @[@0, @(topFade), @(1 - bottomFade), @1];
    if (dialogView.layer.mask != fade) dialogView.layer.mask = fade;
    [CATransaction commit];
}

static void styleContainer(YTSheetContainerView *container) {
    if (!glassOf(container)) return;
    UIView *sheet = [container sheet];
    UIView *footerView = viewOfIvar(container, "_stickyFooterView");
    YTDialogContainerScrollView *scrollView = scrollViewOf(container);
    CGFloat width = sheet.bounds.size.width;

    // From the back to the front, the last one is what was visible
    clearBase(sheet, container);
    clearBase(scrollView, container);
    clearBase([scrollView headerView], container);
    clearBase([scrollView dialogView], container);
    if (width > 0) {
        clearPaper(sheet.layer, paperOf(container), width, 12);
        if (footerView) clearPaper(footerView.layer, paperOf(container), width, 8);
    }
    updateGlass(container);
    updateFade(container);
}

// Only sheets of the kind above have this content, others keep the app's design
static YTSheetContainerView *containerOfController(id controller) {
    if (![controller isKindOfClass:%c(YTBottomSheetController)] || ![controller respondsToSelector:@selector(contentViewController)]) return nil;
    YTSheetContainerView *container = valueOfIvar(controller, "_sheetContainer");
    if (![container isKindOfClass:%c(YTSheetContainerView)]) return nil;
    if (![container respondsToSelector:@selector(sheet)] || ![container respondsToSelector:@selector(contentView)]) return nil;
    if (![[controller contentViewController] isKindOfClass:%c(YTActionSheetDialogViewController)]) return nil;
    if (![container sheet].superview || !scrollViewOf(container)) return nil;
    return addGlass(container, kSheetRadius) ? container : nil;
}

static YTSheetContainerView *containerOfView(UIView *view, NSInteger depth) {
    Class containerClass = %c(YTSheetContainerView);
    for (NSInteger i = 0; i < depth && view; i++, view = view.superview) {
        if ([view isKindOfClass:containerClass]) return glassOf(view) ? (YTSheetContainerView *)view : nil;
    }
    return nil;
}

static void styleController(id controller) {
    YTSheetContainerView *container = containerOfController(controller);
    if (container) styleContainer(container);
}

%group Sheets

%hook YTBottomSheetController
- (void)viewDidLayoutSubviews {
    %orig;
    styleController(self);
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    styleController(self);
}
%end

%hook YTSheetContainerView
- (void)layoutSubviews {
    %orig;
    styleContainer(self);
}
%end

%hook YTDialogContainerScrollView
// Also called while it scrolls
- (void)layoutSubviews {
    %orig;
    YTSheetContainerView *container = containerOfView(self.superview, 4);
    if (!container) return;
    clearPaper(self.layer, paperOf(container), self.bounds.size.width, 11);
    updateFade(container);
}
%end

%end

%group SheetDragging
%hook YTDraggableView
- (void)setCenter:(CGPoint)center {
    %orig;
    YTSheetContainerView *container = containerOfView(self.superview, 4);
    if (container) {
        updateGlass(container);
        updateFade(container);
    }
}

- (void)setFrame:(CGRect)frame {
    %orig;
    YTSheetContainerView *container = containerOfView(self.superview, 4);
    if (container) {
        updateGlass(container);
        updateFade(container);
    }
}
%end
%end

%group SheetFooter
%hook YTSheetContainerView
- (void)addStickyFooter:(UIView *)footerView {
    %orig;
    if (glassOf(self)) [self setNeedsLayout];
}
%end
%end

%group SheetAnimation
%hook YTSheetContainerView
// For each frame of the sheet's animation
- (void)sheetBehaviorDidUpdate {
    %orig;
    updateGlass(self);
    updateFade(self);
}
%end
%end

// The colors are set again when the theme changes or something is added
%group DialogTheme
%hook YTActionSheetDialogViewController
- (void)applyColorPaletteTheme {
    %orig;
    styleController(self.parentViewController);
}
%end
%end

%group DefaultSheetTheme
%hook YTDefaultSheetController
- (void)applyColorPaletteTheme {
    %orig;
    styleController(valueOfIvar(self, "_containerViewController"));
}
%end
%end

%group ActionSheetTheme
%hook YTActionSheetController
- (void)applyColorPaletteTheme {
    %orig;
    styleController(valueOfIvar(self, "_containerViewController"));
}
%end
%end

// The OLED and custom themes color all element views of a menu each time they are laid out
%group ThemedElements
%hook _ASDisplayView
- (void)layoutSubviews {
    %orig;
    if (!self.layer.backgroundColor) return;
    YTSheetContainerView *container = containerOfView(self.superview, 24);
    if (!container) return;
    BOOL isWide = self.bounds.size.width >= [container sheet].bounds.size.width - 2;
    if (isPaper(self.layer.backgroundColor, paperOf(container), isWide) || isPaper(self.layer.backgroundColor, UYETheme.backgroundColor, NO)) clearLayer(self.layer);
}
%end
%end

#pragma mark - Popover menus

%group Popovers
%hook GOOPopoverView
- (void)layoutSubviews {
    %orig;
    if (![self isKindOfClass:%c(GOOPopoverMenuView)]) return;
    UIView *contentView = viewOfIvar(self, "_contentView");
    if (!contentView) return;
    UIVisualEffectView *glass = addGlass(self, kPopoverRadius);
    if (!glass) return;

    if (glass.superview != self) [self insertSubview:glass atIndex:0];
    if (!CGRectEqualToRect(glass.frame, self.bounds)) glass.frame = self.bounds;
    // The view's backgroundColor is only a value that it draws its arrow with, the menus have none
    self.layer.backgroundColor = NULL;
    if ([self.layer respondsToSelector:@selector(setElevation:)]) [(id<UYEElevatedLayer>)self.layer setElevation:0];

    contentView.clipsToBounds = YES;
    contentView.layer.cornerRadius = kPopoverRadius;
    contentView.layer.cornerCurve = kCACornerCurveContinuous;
    clearBase(contentView, self);
    clearPaper(contentView.layer, paperOf(self), contentView.bounds.size.width, 8);
}
%end
%end

%ctor {
    if (!UYEGlass.isEnabled) return;
    if (%c(YTBottomSheetController) && %c(YTSheetContainerView) && %c(YTDialogContainerScrollView) && %c(YTActionSheetDialogViewController)) {
        %init(Sheets);
        if (%c(YTDraggableView)) %init(SheetDragging);
        Class containerClass = %c(YTSheetContainerView);
        if ([containerClass instancesRespondToSelector:@selector(addStickyFooter:)]) %init(SheetFooter);
        if ([containerClass instancesRespondToSelector:@selector(sheetBehaviorDidUpdate)]) %init(SheetAnimation);
        SEL theme = @selector(applyColorPaletteTheme);
        if ([%c(YTActionSheetDialogViewController) instancesRespondToSelector:theme]) %init(DialogTheme);
        if ([%c(YTDefaultSheetController) instancesRespondToSelector:theme]) %init(DefaultSheetTheme);
        if ([%c(YTActionSheetController) instancesRespondToSelector:theme]) %init(ActionSheetTheme);
        if (APP_THEME_IDX == 2 || APP_THEME_IDX == 3) %init(ThemedElements);
    }
    if (%c(GOOPopoverView) && %c(GOOPopoverMenuView)) %init(Popovers);
}
