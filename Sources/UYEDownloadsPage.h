#import <UIKit/UIKit.h>
#import "UYEOfflineLibrary.h"

NS_ASSUME_NONNULL_BEGIN

// The downloads tab: what is being downloaded, and the offline library with its folders
@interface UYEDownloadsPage : UIViewController
- (void)scrollToTop;
@end

// Asks which quality to download
@interface UYEDownloadSheet : NSObject
// The view is where it was tapped, for the popover on iPads. Title and author are shown until the real ones are
// known. Returns NO if it can't be shown.
+ (BOOL)presentForVideoID:(NSString *)videoID
                  isShort:(BOOL)isShort
                    title:(nullable NSString *)title
                   author:(nullable NSString *)author
                 fromView:(nullable UIView *)view;
// With a last row for the menu that it replaces, which is called after the sheet was closed
+ (BOOL)presentForVideoID:(NSString *)videoID
                  isShort:(BOOL)isShort
                    title:(nullable NSString *)title
                   author:(nullable NSString *)author
                 fromView:(nullable UIView *)view
             originalMenu:(nullable void (^)(void))originalMenu;
@end

// A list of folders to choose from, with a way to create one
@interface UYEFolderPicker : NSObject
+ (void)presentFrom:(UIViewController *)controller
              title:(nullable NSString *)title
      currentFolder:(nullable NSString *)folder
         completion:(void (^)(NSString *folder))completion; // Not called if it is cancelled

// UYEOfflineLibrary's folders in the order that the user chose
@property (class, nonatomic, readonly) NSArray<NSString *> *folders;
// Not called if it is cancelled, or if the name can't be used
+ (void)createFolderFrom:(UIViewController *)controller completion:(void (^)(NSString *folder))completion;
+ (void)renameFolder:(NSString *)folder from:(UIViewController *)controller completion:(void (^)(NSString *folder))completion;
+ (void)reorderFoldersFrom:(UIViewController *)controller completion:(void (^)(void))completion;
@end

NS_ASSUME_NONNULL_END
