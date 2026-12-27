#import "UYEDownloadsPage.h"
#import "UYEDownloadCell.h"
#import "UYEGlass.h"
#import "uYouPlus.h"

static NSString *const kFolderOrder = @"uyeFolderOrder";

static void saveFolderOrder(NSArray<NSString *> *folders) {
    [[NSUserDefaults standardUserDefaults] setObject:folders forKey:kFolderOrder];
}

#pragma mark - Order

@interface UYEFolderOrderPage : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *folders;
@property (nonatomic, copy) void (^completion)(void);
@end

@implementation UYEFolderOrderPage

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = LOC(@"UYE_PAGE_REORDER_FOLDERS");
    self.folders = [UYEFolderPicker.folders mutableCopy];
    self.tableView.backgroundColor = UYETheme.backgroundColor;
    self.tableView.separatorColor = UYETheme.separatorColor;
    self.tableView.editing = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.folders.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"folder"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"folder"];
    cell.backgroundColor = [UIColor clearColor];
    cell.textLabel.text = [UYEOfflineLibrary displayNameOfFolder:self.folders[indexPath.row]];
    cell.textLabel.textColor = UYETheme.textColor;
    cell.imageView.image = [UIImage systemImageNamed:@"folder"];
    cell.imageView.tintColor = UYETheme.secondaryTextColor;
    return cell;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    NSString *folder = self.folders[source.row];
    [self.folders removeObjectAtIndex:source.row];
    [self.folders insertObject:folder atIndex:destination.row];
    saveFolderOrder(self.folders);
    self.completion();
}

@end

#pragma mark - Choosing

@implementation UYEFolderPicker

+ (NSArray<NSString *> *)folders {
    NSArray<NSString *> *folders = [UYEOfflineLibrary folders];
    NSArray *order = [[NSUserDefaults standardUserDefaults] arrayForKey:kFolderOrder];
    if (order.count == 0) return folders;

    NSMutableArray<NSString *> *sorted = [NSMutableArray array];
    for (NSString *folder in order) {
        if ([folders containsObject:folder] && ![sorted containsObject:folder]) [sorted addObject:folder];
    }
    // New ones are last
    for (NSString *folder in folders) {
        if (![sorted containsObject:folder]) [sorted addObject:folder];
    }
    return sorted;
}

+ (void)present:(UIAlertController *)alert from:(UIViewController *)controller {
    while (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) controller = controller.presentedViewController;
    [UYETheme applyToController:alert];
    UIPopoverPresentationController *popover = alert.popoverPresentationController;
    popover.sourceView = controller.view;
    popover.sourceRect = CGRectMake(CGRectGetMidX(controller.view.bounds), CGRectGetMidY(controller.view.bounds), 1, 1);
    popover.permittedArrowDirections = 0;
    [controller presentViewController:alert animated:YES completion:nil];
}

+ (void)presentFrom:(UIViewController *)controller title:(NSString *)title currentFolder:(NSString *)currentFolder completion:(void (^)(NSString *))completion {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *folder in [@[@""] arrayByAddingObjectsFromArray:self.folders]) {
        NSString *name = [UYEOfflineLibrary displayNameOfFolder:folder];
        if ([folder isEqualToString:currentFolder]) name = [@"✓ " stringByAppendingString:name];
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            completion(folder);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:[@"+ " stringByAppendingString:LOC(@"UYE_PAGE_NEW_FOLDER")] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self createFolderFrom:controller completion:completion];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [self present:sheet from:controller];
}

+ (void)askNameWithTitle:(NSString *)title text:(NSString *)text from:(UIViewController *)controller completion:(void (^)(NSString *name))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = text;
        textField.clearButtonMode = UITextFieldViewModeAlways;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_DONE") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        completion(weakAlert.textFields.firstObject.text ?: @"");
    }]];
    [self present:alert from:controller];
}

+ (void)createFolderFrom:(UIViewController *)controller completion:(void (^)(NSString *))completion {
    [self askNameWithTitle:LOC(@"UYE_PAGE_NEW_FOLDER") text:nil from:controller completion:^(NSString *name) {
        NSString *folder = [UYEOfflineLibrary createFolder:name];
        if (folder) {
            completion(folder);
        } else {
            UYEShowPageMessage(LOC(@"UYE_PAGE_FOLDER_NAME_INVALID"));
        }
    }];
}

+ (void)renameFolder:(NSString *)folder from:(UIViewController *)controller completion:(void (^)(NSString *))completion {
    [self askNameWithTitle:LOC(@"UYE_PAGE_RENAME_FOLDER") text:[UYEOfflineLibrary displayNameOfFolder:folder] from:controller completion:^(NSString *name) {
        // It keeps its place
        NSMutableArray<NSString *> *folders = [self.folders mutableCopy];
        NSUInteger index = [folders indexOfObject:folder];
        NSString *newFolder = [UYEOfflineLibrary renameFolder:folder to:name];
        if (!newFolder) {
            UYEShowPageMessage(LOC(@"UYE_PAGE_FOLDER_NAME_INVALID"));
            return;
        }
        if (index != NSNotFound && [[NSUserDefaults standardUserDefaults] arrayForKey:kFolderOrder].count > 0) {
            folders[index] = newFolder;
            saveFolderOrder(folders);
        }
        completion(newFolder);
    }];
}

+ (void)reorderFoldersFrom:(UIViewController *)controller completion:(void (^)(void))completion {
    UYEFolderOrderPage *page = [[UYEFolderOrderPage alloc] initWithStyle:UITableViewStylePlain];
    page.completion = completion;
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:page];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    navigation.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
    [UYETheme applyToController:navigation];
    [controller presentViewController:navigation animated:YES completion:nil];
}

@end
