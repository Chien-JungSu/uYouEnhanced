#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Titles without a common background. The chosen one is below the same lens as in the system's tab
// bar, which flows to another title and can be dragged. Sends UIControlEventValueChanged.
@interface UYEFolderBar : UIControl
- (instancetype)initWithTitles:(NSArray<NSString *> *)titles;
@property (nonatomic, copy, readonly) NSArray<NSString *> *titles;
@property (nonatomic) NSUInteger selectedIndex;
@end

NS_ASSUME_NONNULL_END
