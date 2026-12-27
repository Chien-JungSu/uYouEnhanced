#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The shuffle and repeat buttons, with a dot below while they are on
@interface UYEPlayerIcons : NSObject
@property (class, nonatomic, readonly) UIColor *activeColor;
+ (UIImage *)shuffleIconActive:(BOOL)isActive;
+ (UIImage *)repeatIconActive:(BOOL)isActive isOne:(BOOL)isOne;
@end

NS_ASSUME_NONNULL_END
