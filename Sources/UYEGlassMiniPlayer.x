#import "uYouPlus.h"
#import "UYEGlass.h"
#import "BigYTMiniPlayer.h"
#import "UYTLog.h"

// Glass behind the app's floating mini player. Only its background is replaced: the layout, the video and all
// gestures remain the app's, so its options (a larger or the old one) work as before. This is only done for a
// round bar whose background is found. The docked bar and the card that is filled by the video stay as they are.

static const CGFloat kStrength = 0.4; // Of its own color
static const CGFloat kMinimumRadius = 8;

static const void *kGlassKey = &kGlassKey;
static const void *kColorsKey = &kColorsKey;

static BOOL isBar(CGSize size) {
    return size.height > 40 && size.height < 120 && size.width > 3 * size.height;
}

// The views that are as large as the root, from the back to the front
static void collectBackgrounds(UIView *view, UIView *root, NSInteger depth, NSMutableArray<UIView *> *result) {
    if (view.hidden || view.alpha < 0.01 || [view isKindOfClass:[UIVisualEffectView class]]) return;
    CGSize size = view.bounds.size, rootSize = root.bounds.size;
    if (size.width < rootSize.width * 0.95 || size.height < rootSize.height * 0.95) return;
    [result addObject:view];
    if (depth == 0) return;
    for (UIView *subview in view.subviews) collectBackgrounds(subview, root, depth - 1, result);
}

static UIColor *opaqueColorOf(UIView *view) {
    CGColorRef color = view.layer.backgroundColor;
    if (!color || CGColorGetPattern(color) || CGColorGetAlpha(color) < 0.7) return nil;
    return [UIColor colorWithCGColor:color];
}

static void removeGlass(UIView *root) {
    UIVisualEffectView *glass = objc_getAssociatedObject(root, kGlassKey);
    if (!glass) return;
    [glass removeFromSuperview];
    NSMapTable<UIView *, UIColor *> *colors = objc_getAssociatedObject(root, kColorsKey);
    for (UIView *view in colors) {
        if (!view.layer.backgroundColor) view.layer.backgroundColor = [colors objectForKey:view].CGColor;
    }
    objc_setAssociatedObject(root, kGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(root, kColorsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void updateGlass(UIView *root) {
    // While it opens, and if it is shown in another way
    if (!isBar(root.bounds.size) || !UYEGlass.replacesBackgrounds) {
        removeGlass(root);
        return;
    }
    // One of them is in the other
    for (UIView *view = root.superview; view; view = view.superview) {
        if (objc_getAssociatedObject(view, kGlassKey)) return;
    }

    NSMutableArray<UIView *> *views = [NSMutableArray array];
    collectBackgrounds(root, root, 3, views);
    UIView *roundView;
    UIColor *color;
    for (UIView *view in views) {
        if (!roundView && view.layer.cornerRadius >= kMinimumRadius) roundView = view;
        color = opaqueColorOf(view) ?: color;
    }

    UIVisualEffectView *glass = objc_getAssociatedObject(root, kGlassKey);
    if (!roundView || (!color && !glass)) return;
    CGFloat radius = roundView.layer.cornerRadius;
    if (radius > CGRectGetHeight(roundView.bounds) / 2 - 1) radius = 0; // A capsule
    if (!glass) {
        glass = [UYEGlass backgroundWithRadius:radius color:color strength:kStrength];
        if (!glass) return;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(root, kGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(root, kColorsKey, [NSMapTable weakToStrongObjectsMapTable], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UYTDebugInfo(@"[UYEGlass] The mini player has glass, behind %@", NSStringFromClass([roundView class]));
    } else if (color) {
        [UYEGlass setColor:color strength:kStrength ofBackground:glass];
    }
    if (glass.superview != roundView) [roundView insertSubview:glass atIndex:0];
    if (!CGRectEqualToRect(glass.frame, roundView.bounds)) glass.frame = roundView.bounds;

    NSMapTable<UIView *, UIColor *> *colors = objc_getAssociatedObject(root, kColorsKey);
    for (UIView *view in views) {
        UIColor *ownColor = opaqueColorOf(view);
        if (!ownColor) continue;
        [colors setObject:ownColor forKey:view];
        view.layer.backgroundColor = NULL;
    }
}

%group MiniPlayer
%hook YTWatchFloatingMiniplayerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    updateGlass(self.view);
}
%end
%end

%group MiniBar
%hook YTNGWatchMiniBarView
- (void)layoutSubviews {
    %orig;
    updateGlass(self);
}
%end
%end

%ctor {
    if (!UYEGlass.isEnabled) return;
    if (%c(YTWatchFloatingMiniplayerViewController)) %init(MiniPlayer);
    if (%c(YTNGWatchMiniBarView)) %init(MiniBar);
}
