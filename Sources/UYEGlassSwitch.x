#import "uYouPlus.h"
#import "UYEGlass.h"
#import <objc/message.h>

// The switches of the app's settings, which those of the tweaks use as well, are drawn by the app in the old
// Material style. This puts the one of iOS, which has a thumb of Liquid Glass, in place of its parts. The
// app's switch is still there: it keeps the value, sends the actions and is what VoiceOver reads.

@interface ABCSwitch : UIControl
@property (nonatomic, strong) UIColor *onTintColor;
@property (nonatomic, assign, readwrite, getter=isOn) BOOL on;
- (void)setOn:(BOOL)on animated:(BOOL)animated userGenerated:(BOOL)isUserGenerated;
@end

static const void *kSwitchKey = &kSwitchKey;

static UISwitch *switchOf(ABCSwitch *view) {
    return objc_getAssociatedObject(view, kSwitchKey);
}

static CGSize switchSize(void) {
    static CGSize size;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        size = [[UISwitch alloc] init].frame.size;
    });
    return size;
}

// The app's own setters always use the size of the old switch
static void setRectOfSuper(ABCSwitch *view, SEL selector, CGRect rect) {
    rect.size = switchSize();
    struct objc_super receiver = {view, class_getSuperclass(%c(ABCSwitch))};
    ((void (*)(struct objc_super *, SEL, CGRect))objc_msgSendSuper)(&receiver, selector, rect);
}

// The thumb is white, it wouldn't be visible on a white track
static UIColor *trackColor(UIColor *color) {
    CGFloat red = 0, green = 0, blue = 0, alpha = 0;
    if ([color getRed:&red green:&green blue:&blue alpha:&alpha] && MIN(MIN(red, green), blue) < 0.75) return color;
    return UYETheme.accentColor;
}

// Whatever changed the value: the user, the row it is in, or an action that set it back
static void updateValue(ABCSwitch *view, BOOL animated) {
    UISwitch *control = switchOf(view);
    if (control && control.isOn != view.isOn) [control setOn:view.isOn animated:animated];
}

static void addSwitch(ABCSwitch *view) {
    if (switchOf(view)) return;
    NSMutableArray<UIView *> *parts = [NSMutableArray array];
    for (NSString *name in @[@"_trackView", @"_thumbShadowView", @"_thumbView"]) {
        Ivar ivar = class_getInstanceVariable(%c(ABCSwitch), name.UTF8String);
        const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
        UIView *part = type && type[0] == '@' ? object_getIvar(view, ivar) : nil;
        if (![part isKindOfClass:[UIView class]]) return; // Would show both
        [parts addObject:part];
    }
    for (UIView *part in parts) part.hidden = YES;

    UISwitch *control = [[UISwitch alloc] init];
    control.onTintColor = trackColor(view.onTintColor);
    control.on = view.isOn;
    control.enabled = view.isEnabled;
    [UYETheme applyToView:control];
    [control addTarget:view action:@selector(uye_didSwitch:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(view, kSwitchKey, control, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [view addSubview:control];
    view.frame = view.frame;
}

%group Switch
%hook ABCSwitch

- (void)commonInit {
    %orig;
    addSwitch(self);
}

%new(v@:@)
- (void)uye_didSwitch:(UISwitch *)control {
    if (control.isOn != self.isOn) [self setOn:control.isOn animated:YES userGenerated:YES];
    updateValue(self, YES);
}

- (void)setOn:(BOOL)on animated:(BOOL)animated userGenerated:(BOOL)isUserGenerated {
    %orig;
    updateValue(self, animated);
}

- (void)setOnTintColor:(UIColor *)color {
    %orig;
    switchOf(self).onTintColor = trackColor(color);
}

- (void)setEnabled:(BOOL)isEnabled {
    %orig;
    switchOf(self).enabled = isEnabled;
}

- (void)setFrame:(CGRect)frame {
    if (switchOf(self)) setRectOfSuper(self, _cmd, frame);
    else %orig;
}

- (void)setBounds:(CGRect)bounds {
    if (switchOf(self)) setRectOfSuper(self, _cmd, bounds);
    else %orig;
}

- (CGSize)intrinsicContentSize {
    return switchOf(self) ? switchSize() : %orig;
}

- (CGSize)sizeThatFits:(CGSize)size {
    return switchOf(self) ? switchSize() : %orig;
}

- (void)layoutSubviews {
    %orig;
    UISwitch *control = switchOf(self);
    if (!control) return;
    // It is mirrored for languages from right to left, as iOS's own already is
    if (!CGAffineTransformIsIdentity(self.layer.affineTransform)) self.layer.affineTransform = CGAffineTransformIdentity;
    control.frame = self.bounds;
    updateValue(self, NO);
}

%end
%end

// Other ways to set it, in case they don't use the one above
%group SwitchSetter
%hook ABCSwitch
- (void)setOn:(BOOL)on {
    %orig;
    updateValue(self, NO);
}
%end
%end

%group SwitchAnimatedSetter
%hook ABCSwitch
- (void)setOn:(BOOL)on animated:(BOOL)animated {
    %orig;
    updateValue(self, animated);
}
%end
%end

// The ripple around the old thumb
%group SwitchInk
%hook ABCSwitch
- (BOOL)inkTouchController:(id)controller shouldProcessInkTouchesAtTouchLocation:(CGPoint)location {
    return switchOf(self) ? NO : %orig;
}
%end
%end

%ctor {
    if (!UYEGlass.isEnabled) return;
    Class switchClass = %c(ABCSwitch);
    for (NSString *name in @[@"commonInit", @"isOn", @"onTintColor", @"setOnTintColor:", @"setOn:animated:userGenerated:"]) {
        if (![switchClass instancesRespondToSelector:NSSelectorFromString(name)]) return;
    }
    %init(Switch);
    if ([switchClass instancesRespondToSelector:@selector(setOn:)]) %init(SwitchSetter);
    if ([switchClass instancesRespondToSelector:@selector(setOn:animated:)]) %init(SwitchAnimatedSetter);
    if ([switchClass instancesRespondToSelector:@selector(inkTouchController:shouldProcessInkTouchesAtTouchLocation:)]) %init(SwitchInk);
}
