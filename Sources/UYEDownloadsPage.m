#import "UYEDownloadsPage.h"
#import "UYEAutoDownloader.h"
#import "UYEDownloadCell.h"
#import "UYEDownloadManager.h"
#import "UYEFolderBar.h"
#import "UYEGlass.h"
#import "UYEOfflineMode.h"
#import "UYEOfflinePlayer.h"
#import "UYTLog.h"
#import "uYouPlus.h"
#import <Photos/Photos.h>

static const CGFloat kMargin = 16;
static const CGFloat kSpacing = 12;
static const CGFloat kOfflineModeHeight = 44;
static const CGFloat kSelectionBarHeight = 52;

// The sections of the table
static NSString *const kDownloads = @"downloads";
static NSString *const kTools = @"tools"; // Folders and buttons, a single row
static NSString *const kItems = @"items";
static NSString *const kEmpty = @"empty";

// The rows. Those of downloads and saved items continue with the identifier or the path.
static NSString *const kDownloadPrefix = @"d/";
static NSString *const kItemPrefix = @"i/";
static NSString *const kPlaylistRow = @"playlist";
static NSString *const kToolsRow = @"tools";
static NSString *const kNothingSavedRow = @"nothing";
static NSString *const kEmptyFolderRow = @"folder";
static NSString *const kNoResultsRow = @"search";
static NSString *const kPasteRow = @"paste";

@interface UYEDownloadsSource : UITableViewDiffableDataSource<NSString *, NSString *>
@end

@implementation UYEDownloadsSource
// Only what can be edited has swipe actions and can be selected
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return [[self itemIdentifierForIndexPath:indexPath] hasPrefix:kItemPrefix];
}
@end

#pragma mark - Links

static BOOL matches(NSString *text, NSString *pattern) {
    return text.length > 0 && [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

// Finds what a link or an ID leads to. A link can have both.
static void readLink(NSString *text, NSString **videoID, NSString **playlistID, BOOL *isShort) {
    NSString *link;
    for (NSString *word in [text componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if (matches(word, @"^[A-Za-z0-9_-]{11}$")) *videoID = word;
        if (matches(word, @"^(VL)?(PL|UU|FL|OLAK5uy_)[A-Za-z0-9_-]{10,}$")) *playlistID = word;
        if ([word containsString:@"youtu"] && [word containsString:@"/"]) link = word; // Apps share it after the title
    }
    if (!link) return;
    *videoID = *playlistID = nil; // Was only a word of the title

    if (![link containsString:@"://"]) link = [@"https://" stringByAppendingString:link];
    NSURLComponents *components = [NSURLComponents componentsWithString:link];
    if (![components.host.lowercaseString containsString:@"youtu"]) return;
    NSArray<NSString *> *path = [components.path componentsSeparatedByString:@"/"]; // Starts with an empty one
    NSString *video;
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name isEqualToString:@"v"]) video = item.value;
        if ([item.name isEqualToString:@"list"] && item.value.length > 0) *playlistID = item.value;
    }
    if ([components.host.lowercaseString hasSuffix:@"youtu.be"] && path.count > 1) video = path[1];
    if (path.count > 2 && [@[@"shorts", @"live", @"embed", @"v"] containsObject:path[1]]) video = path[2];
    if (matches(video, @"^[A-Za-z0-9_-]{11}$")) *videoID = video;
    *isShort = path.count > 2 && [path[1] isEqualToString:@"shorts"];
}

#pragma mark - Page

@interface UYEDownloadsPage () <UITableViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UYEDownloadsSource *source;
@property (nonatomic, copy) NSArray<NSString *> *sections; // Those that the table shows
@property (nonatomic) CGFloat topInset;
@property (nonatomic) BOOL needsReload;
@property (nonatomic) BOOL isReloadScheduled;

@property (nonatomic, copy) NSString *folder; // nil shows the items of all folders
@property (nonatomic, copy) NSArray<NSString *> *folders;
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *folderItems;
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *items; // Those that match the search
@property (nonatomic, copy) NSDictionary<NSString *, UYEOfflineItem *> *itemsByPath;
@property (nonatomic, copy) NSDictionary<NSString *, UYEDownload *> *downloadsByID;

@property (nonatomic, strong) UISearchTextField *searchField;
@property (nonatomic, strong) UISwitch *offlineSwitch;
@property (nonatomic, strong) UILabel *offlineLabel;

@property (nonatomic, strong) UITableViewCell *toolsCell; // Always the same, so that the folders stay where they are
@property (nonatomic, strong) UIStackView *chips;
@property (nonatomic, strong) UYEFolderBar *folderBar; // Instead of most chips with Liquid Glass
@property (nonatomic, strong) UILabel *totalLabel;
@property (nonatomic, copy) NSString *totalText; // Without the free space
@property (nonatomic, copy) NSString *freeSpaceText;
@property (nonatomic, strong) UIStackView *itemButtons;

@property (nonatomic, strong) UIView *selectionBar;
@property (nonatomic, strong) UILabel *selectionLabel;
@property (nonatomic) BOOL isSelecting;
@property (nonatomic, strong) NSMutableSet<NSString *> *selectedPaths;
@end

@implementation UYEDownloadsPage

- (void)viewDidLoad {
    [super viewDidLoad];
    [UYETheme applyToController:self];
    self.view.backgroundColor = UYETheme.backgroundColor;
    self.selectedPaths = [NSMutableSet set];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = UYETheme.backgroundColor;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.sectionHeaderTopPadding = 0;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 86;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.delegate = self;
    [self.tableView registerClass:[UYEDownloadCell class] forCellReuseIdentifier:@"download"];
    [self.tableView registerClass:[UYEOfflineItemCell class] forCellReuseIdentifier:@"item"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"text"];
    [self.tableView registerClass:[UYEDownloadsHeader class] forHeaderFooterViewReuseIdentifier:@"header"];
    [self.view addSubview:self.tableView];

    __weak typeof(self) weakSelf = self;
    self.source = [[UYEDownloadsSource alloc] initWithTableView:self.tableView cellProvider:^UITableViewCell *(UITableView *tableView, NSIndexPath *indexPath, NSString *row) {
        return [weakSelf cellForRow:row atIndexPath:indexPath] ?: [[UITableViewCell alloc] init];
    }];
    self.source.defaultRowAnimation = UITableViewRowAnimationFade;

    [self setUpHeader];
    [self setUpTools];
    [self setUpSelectionBar];
    [self reloadAnimated:NO];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(setNeedsReload) name:UYEOfflineLibraryDidChange object:nil];
    [center addObserver:self selector:@selector(downloadsDidChange:) name:UYEDownloadsDidChange object:nil];
    [center addObserver:self selector:@selector(downloadDidProgress:) name:UYEDownloadDidProgress object:nil];
    [center addObserver:self selector:@selector(playlistDidChange) name:UYEPlaylistDownloaderDidChange object:nil];
    [center addObserver:self selector:@selector(playerDidChange) name:UYEOfflinePlayerDidChange object:nil];
    [center addObserver:self selector:@selector(offlineModeDidChange) name:UYEOfflineModeDidChange object:nil];
    [center addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadAnimated:NO];
    [self updateFreeSpace];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self updateBars];
    // The app may only show its header after that
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        [self updateBars];
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateBars];
    if (self.needsReload) [self setNeedsReload]; // Changed while it wasn't visible
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.searchField resignFirstResponder];
}

- (void)scrollToTop {
    [self.searchField resignFirstResponder];
    [self.tableView setContentOffset:CGPointMake(0, -self.tableView.adjustedContentInset.top) animated:YES];
}

#pragma mark - Bars

// What the app shows on top of this page: its header and the tab bar, whatever they belong to
- (void)findBarsIn:(UIView *)view top:(CGFloat *)top bottom:(CGFloat *)bottom {
    if (view == self.view || view.hidden || view.alpha < 0.01 || [view isKindOfClass:[UIScrollView class]]) return;

    static NSArray<Class> *topBars, *bottomBars;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray *classes = [NSMutableArray array];
        for (NSString *name in @[@"YTHeaderView", @"YTNavigationBar"]) {
            if (NSClassFromString(name)) [classes addObject:NSClassFromString(name)];
        }
        topBars = [classes copy];
        [classes removeAllObjects];
        for (NSString *name in @[@"YTPivotBarView", @"YTFloatingPivotBarView", @"YTWatchMiniBarView", @"YTNGWatchMiniBarView"]) {
            if (NSClassFromString(name)) [classes addObject:NSClassFromString(name)];
        }
        bottomBars = [classes copy];
    });

    CGFloat height = CGRectGetHeight(self.view.bounds);
    for (Class class in topBars) {
        if (![view isKindOfClass:class]) continue;
        CGRect frame = [view convertRect:view.bounds toView:self.view];
        BOOL isAtTop = CGRectGetMinY(frame) < 1 && CGRectGetMaxY(frame) < height / 2 && CGRectGetWidth(frame) > 0;
        if (isAtTop) *top = MAX(*top, CGRectGetMaxY(frame));
        return;
    }
    for (Class class in bottomBars) {
        if (![view isKindOfClass:class]) continue;
        // The floating one is larger than what is visible of it
        if ([view isKindOfClass:NSClassFromString(@"YTFloatingPivotBarView")] && [view respondsToSelector:@selector(contentView)]) {
            UIView *contentView = [(UITableViewCell *)view contentView];
            if ([contentView isKindOfClass:[UIView class]] && CGRectGetHeight(contentView.bounds) > 0) view = contentView;
        }
        CGRect frame = [view convertRect:view.bounds toView:self.view];
        BOOL isAtBottom = CGRectGetMinY(frame) > height / 2 && CGRectGetMinY(frame) < height && CGRectGetHeight(frame) > 0;
        if (isAtBottom) *bottom = MAX(*bottom, height - CGRectGetMinY(frame));
        return;
    }
    for (UIView *subview in view.subviews) [self findBarsIn:subview top:top bottom:bottom];
}

// Next to the page, the header may have another class
- (CGFloat)heightOfHeaderAbove {
    CGFloat top = 0;
    CGSize size = self.view.bounds.size;
    for (UIView *view = self.view; view.superview; view = view.superview) {
        NSArray<UIView *> *siblings = view.superview.subviews;
        for (NSUInteger i = [siblings indexOfObjectIdenticalTo:view] + 1; i < siblings.count; i++) {
            UIView *sibling = siblings[i];
            if (sibling.hidden || sibling.alpha < 0.01) continue;
            CGRect frame = [sibling convertRect:sibling.bounds toView:self.view];
            BOOL isHeader = CGRectGetMinY(frame) < 1 && CGRectGetMaxY(frame) < 180 && CGRectGetWidth(frame) >= size.width * 0.9;
            if (isHeader) top = MAX(top, CGRectGetMaxY(frame));
        }
    }
    return top;
}

- (void)updateBars {
    UIView *superview = self.view.superview;
    if (!self.view.window || !superview || CGRectIsEmpty(self.view.bounds)) return;

    CGFloat top = 0, bottom = 0;
    [self findBarsIn:self.view.window top:&top bottom:&bottom];
    top = MAX(top, [self heightOfHeaderAbove]);

    // What iOS already leaves free, without what was added here before
    CGFloat safeTop = MAX(0, superview.safeAreaInsets.top - CGRectGetMinY(self.view.frame));
    CGFloat safeBottom = MAX(0, superview.safeAreaInsets.bottom - (CGRectGetHeight(superview.bounds) - CGRectGetMaxY(self.view.frame)));
    UIEdgeInsets insets = UIEdgeInsetsMake(MAX(0, top - safeTop), 0, MAX(0, bottom - safeBottom) + UYEOfflineBar.visibleHeight, 0);
    UIEdgeInsets old = self.additionalSafeAreaInsets;
    if (fabs(old.top - insets.top) > 0.5 || fabs(old.bottom - insets.bottom) > 0.5) self.additionalSafeAreaInsets = insets;
}

// Stays at the top if it was there
- (void)scrollViewDidChangeAdjustedContentInset:(UIScrollView *)scrollView {
    CGFloat oldTop = self.topInset;
    self.topInset = scrollView.adjustedContentInset.top;
    if (scrollView.isTracking || scrollView.isDecelerating || scrollView.contentOffset.y > 1 - oldTop) return;
    scrollView.contentOffset = CGPointMake(0, -self.topInset);
}

#pragma mark - Changes

// Many changes at once need a single update, and none while the page isn't visible
- (void)setNeedsReload {
    self.needsReload = YES;
    if (self.isReloadScheduled) return;
    self.isReloadScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isReloadScheduled = NO;
        if (!self.needsReload || !self.view.window) return;
        [self reloadAnimated:YES];
        [self updateFreeSpace];
    });
}

- (void)downloadsDidChange:(NSNotification *)notification {
    UYEDownload *download = notification.object;
    if (download && self.downloadsByID[download.identifier] == download) {
        [self updateCellOfDownload:download];
        [self updateDownloadsHeader];
        [self updateRowHeights]; // The text of another state can need more lines
    } else {
        [self setNeedsReload];
    }
}

- (void)downloadDidProgress:(NSNotification *)notification {
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return;
    [self updateCellOfDownload:notification.object];
}

- (void)updateCellOfDownload:(UYEDownload *)download {
    if (!download || !self.view.window) return;
    UYEDownloadCell *cell = (UYEDownloadCell *)[self visibleCellOfRow:[kDownloadPrefix stringByAppendingString:download.identifier]];
    if ([cell isKindOfClass:[UYEDownloadCell class]]) [cell showDownload:download];
}

- (UITableViewCell *)visibleCellOfRow:(NSString *)row {
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows) {
        if ([[self.source itemIdentifierForIndexPath:indexPath] isEqualToString:row]) return [self.tableView cellForRowAtIndexPath:indexPath];
    }
    return nil;
}

- (void)playlistDidChange {
    BOOL isShown = [self.source indexPathForItemIdentifier:kPlaylistRow] != nil;
    if (isShown != [UYEPlaylistDownloader sharedInstance].isRunning) {
        [self setNeedsReload];
    } else if (isShown && self.view.window) {
        [self showPlaylistInCell:(UYEDownloadCell *)[self visibleCellOfRow:kPlaylistRow]];
    }
}

- (void)playerDidChange {
    if (!self.view.window) return;
    [self updateVisibleCells];
    // The mini player observes this as well, and comes or goes
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateBars];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        [self updateBars];
    });
}

- (void)offlineModeDidChange {
    [self updateOfflineMode];
    if (self.view.window) [self updateVisibleCells]; // Says why downloads are waiting
}

- (void)appDidBecomeActive {
    if (!self.view.window) return;
    [self updateVisibleCells];
    [self updateFreeSpace];
}

- (void)updateVisibleCells {
    for (NSIndexPath *indexPath in self.tableView.indexPathsForVisibleRows) {
        NSString *row = [self.source itemIdentifierForIndexPath:indexPath];
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:indexPath];
        if (row && cell) [self updateCell:cell ofRow:row];
    }
}

#pragma mark - Content

- (void)reloadAnimated:(BOOL)animated {
    self.needsReload = NO;
    NSArray<NSString *> *folders = UYEFolderPicker.folders;
    if (self.folder.length > 0 && ![folders containsObject:self.folder]) self.folder = nil;

    self.folderItems = [UYEOfflineLibrary itemsInFolder:self.folder];
    NSString *search = [self.searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSMutableArray<UYEOfflineItem *> *items = [NSMutableArray array];
    NSMutableDictionary<NSString *, UYEOfflineItem *> *itemsByPath = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *itemRows = [NSMutableArray array];
    for (UYEOfflineItem *item in self.folderItems) {
        if (itemsByPath[item.path] || (search.length > 0 && ![item matchesSearch:search])) continue;
        [items addObject:item];
        itemsByPath[item.path] = item;
        [itemRows addObject:[kItemPrefix stringByAppendingString:item.path]];
    }
    self.items = items;
    self.itemsByPath = itemsByPath;

    NSMutableDictionary<NSString *, UYEDownload *> *downloadsByID = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *downloadRows = [NSMutableArray array];
    if ([UYEPlaylistDownloader sharedInstance].isRunning) [downloadRows addObject:kPlaylistRow];
    for (UYEDownload *download in [UYEDownloadManager sharedManager].downloads) {
        if (downloadsByID[download.identifier]) continue;
        downloadsByID[download.identifier] = download;
        [downloadRows addObject:[kDownloadPrefix stringByAppendingString:download.identifier]];
    }
    self.downloadsByID = downloadsByID;

    NSDiffableDataSourceSnapshot<NSString *, NSString *> *snapshot = [[NSDiffableDataSourceSnapshot alloc] init];
    if (downloadRows.count > 0) {
        [snapshot appendSectionsWithIdentifiers:@[kDownloads]];
        [snapshot appendItemsWithIdentifiers:downloadRows intoSectionWithIdentifier:kDownloads];
    }
    [snapshot appendSectionsWithIdentifiers:@[kTools]];
    [snapshot appendItemsWithIdentifiers:@[kToolsRow] intoSectionWithIdentifier:kTools];
    if (itemRows.count > 0) {
        [snapshot appendSectionsWithIdentifiers:@[kItems]];
        [snapshot appendItemsWithIdentifiers:itemRows intoSectionWithIdentifier:kItems];
    } else {
        NSArray<NSString *> *rows = @[self.folder ? kEmptyFolderRow : kNothingSavedRow, kPasteRow];
        if (self.folderItems.count > 0) rows = @[kNoResultsRow];
        [snapshot appendSectionsWithIdentifiers:@[kEmpty]];
        [snapshot appendItemsWithIdentifiers:rows intoSectionWithIdentifier:kEmpty];
    }

    CGFloat oldHeight = [self heightOfTools];
    [self updateFolders:folders];
    [self updateTotal];
    self.sections = snapshot.sectionIdentifiers;
    [self.source applySnapshot:snapshot animatingDifferences:animated && self.view.window != nil];
    if (oldHeight != [self heightOfTools]) [self updateRowHeights];

    // The rows that stayed, whose content may have changed
    [self updateVisibleCells];
    [self updateDownloadsHeader];
    if (self.isSelecting) [self restoreSelection];
}

// Asks for them again without a change of the rows
- (void)updateRowHeights {
    if (!self.view.window) return;
    [UIView performWithoutAnimation:^{
        [self.tableView performBatchUpdates:^{} completion:nil];
    }];
}

- (UITableViewCell *)cellForRow:(NSString *)row atIndexPath:(NSIndexPath *)indexPath {
    if ([row isEqualToString:kToolsRow]) return self.toolsCell;
    NSString *identifier = @"text";
    if ([row isEqualToString:kPlaylistRow] || [row hasPrefix:kDownloadPrefix]) identifier = @"download";
    if ([row hasPrefix:kItemPrefix]) identifier = @"item";
    UITableViewCell *cell = [self.tableView dequeueReusableCellWithIdentifier:identifier forIndexPath:indexPath];
    [self updateCell:cell ofRow:row];
    return cell;
}

- (void)updateCell:(UITableViewCell *)cell ofRow:(NSString *)row {
    if ([row hasPrefix:kItemPrefix]) {
        UYEOfflineItem *item = self.itemsByPath[[row substringFromIndex:kItemPrefix.length]];
        if (item && [cell isKindOfClass:[UYEOfflineItemCell class]]) [(UYEOfflineItemCell *)cell showItem:item withFolder:self.folder == nil];
        return;
    }
    if ([cell isKindOfClass:[UYEDownloadCell class]]) {
        UYEDownloadCell *downloadCell = (UYEDownloadCell *)cell;
        if ([row isEqualToString:kPlaylistRow]) {
            [self showPlaylistInCell:downloadCell];
            return;
        }
        UYEDownload *download = self.downloadsByID[[row substringFromIndex:kDownloadPrefix.length]];
        if (!download) return;
        [downloadCell showDownload:download];
        __weak typeof(self) weakSelf = self;
        downloadCell.didTapMain = ^{
            BOOL isStopped = download.state == UYEDownloadStatePaused || download.state == UYEDownloadStateFailed;
            isStopped ? [[UYEDownloadManager sharedManager] resume:download] : [[UYEDownloadManager sharedManager] pause:download];
        };
        downloadCell.didTapCancel = ^{
            [weakSelf cancelDownload:download];
        };
        return;
    }
    if (cell != self.toolsCell) [self showRow:row inTextCell:cell];
}

- (void)showRow:(NSString *)row inTextCell:(UITableViewCell *)cell {
    [UYEGlass styleCell:cell isHighlighted:NO];
    BOOL isPaste = [row isEqualToString:kPasteRow];
    UIListContentConfiguration *content = [UIListContentConfiguration cellConfiguration];
    content.textProperties.alignment = UIListContentTextAlignmentCenter;
    content.textProperties.font = [UIFont preferredFontForTextStyle:isPaste ? UIFontTextStyleHeadline : UIFontTextStyleBody];
    content.textProperties.color = isPaste ? UYETheme.accentColor : UYETheme.secondaryTextColor;
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(isPaste ? 12 : 40, kMargin, 12, kMargin);
    if (isPaste) {
        content.text = LOC(@"UYE_PAGE_PASTE_LINK");
    } else if ([row isEqualToString:kNoResultsRow]) {
        content.text = LOC(@"UYE_PAGE_NO_RESULTS");
    } else {
        content.text = [row isEqualToString:kEmptyFolderRow] ? LOC(@"UYE_PAGE_EMPTY_FOLDER") : LOC(@"UYE_PAGE_EMPTY");
    }
    cell.contentConfiguration = content;
    cell.accessibilityTraits = isPaste ? UIAccessibilityTraitButton : UIAccessibilityTraitStaticText;
}

- (void)showPlaylistInCell:(UYEDownloadCell *)cell {
    if (![cell isKindOfClass:[UYEDownloadCell class]]) return;
    UYEPlaylistDownloader *playlist = [UYEPlaylistDownloader sharedInstance];
    NSString *status = LOC(@"UYE_PAGE_PLAYLIST_LOADING");
    float progress = 0;
    if (playlist.totalCount > 0) {
        NSUInteger endedCount = playlist.finishedCount + playlist.failedCount;
        status = [NSString stringWithFormat:LOC(@"UYE_PAGE_PLAYLIST_PROGRESS"), (long)playlist.finishedCount, (long)playlist.totalCount];
        if (playlist.failedCount > 0) status = [NSString stringWithFormat:@"%@ · %@", status, [NSString stringWithFormat:LOC(@"UYE_PAGE_PLAYLIST_FAILED"), (long)playlist.failedCount]];
        progress = MIN(1, (float)endedCount / playlist.totalCount);
    }
    [cell showPlaylistWithTitle:playlist.playlistTitle status:status progress:progress];
}

#pragma mark - Header

- (void)setUpHeader {
    self.searchField = [[UISearchTextField alloc] init];
    self.searchField.placeholder = LOC(@"UYE_PAGE_SEARCH");
    self.searchField.returnKeyType = UIReturnKeySearch;
    self.searchField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchField.delegate = self;
    [self.searchField addTarget:self action:@selector(didChangeSearch) forControlEvents:UIControlEventEditingChanged];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.searchField, [self offlineModeRow]]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = kSpacing;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.tableView.bounds), kSpacing + 36 + kSpacing + kOfflineModeHeight + 8)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [header addSubview:stack];
    // The table can give the header no width at first
    NSLayoutConstraint *trailing = [stack.trailingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.trailingAnchor constant:-kMargin];
    trailing.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:header.topAnchor constant:kSpacing],
        [stack.leadingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.leadingAnchor constant:kMargin],
        trailing,
        [self.searchField.heightAnchor constraintEqualToConstant:36]
    ]];
    self.tableView.tableHeaderView = header;
}

- (UIView *)offlineModeRow {
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"wifi.slash" withConfiguration:configuration]];
    icon.tintColor = UYETheme.textColor;
    icon.contentMode = UIViewContentModeCenter;

    UILabel *title = [[UILabel alloc] init];
    title.text = LOC(@"UYE_PAGE_OFFLINE_MODE");
    title.textColor = UYETheme.textColor;
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.offlineLabel = [[UILabel alloc] init];
    self.offlineLabel.textColor = UYETheme.secondaryTextColor;
    self.offlineLabel.font = [UIFont systemFontOfSize:12];
    self.offlineLabel.adjustsFontSizeToFitWidth = YES;
    self.offlineLabel.minimumScaleFactor = 0.8;
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.offlineLabel]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 1;

    self.offlineSwitch = [[UISwitch alloc] init];
    self.offlineSwitch.onTintColor = UYETheme.accentColor;
    self.offlineSwitch.accessibilityLabel = LOC(@"UYE_PAGE_OFFLINE_MODE");
    [self.offlineSwitch addTarget:self action:@selector(didSwitchOfflineMode) forControlEvents:UIControlEventValueChanged];
    [self.offlineSwitch setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [self.offlineSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, labels, self.offlineSwitch]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    [row.heightAnchor constraintEqualToConstant:kOfflineModeHeight].active = YES;
    [icon.widthAnchor constraintEqualToConstant:26].active = YES;
    [self updateOfflineMode];
    return row;
}

- (void)updateOfflineMode {
    BOOL isOn = UYEOfflineMode.isOn;
    if (self.offlineSwitch.isOn != isOn) [self.offlineSwitch setOn:isOn animated:YES];
    self.offlineLabel.text = isOn || UYEOfflineMode.isConnected ? LOC(@"UYE_PAGE_OFFLINE_MODE_DESC") : LOC(@"UYE_PAGE_NO_CONNECTION");
}

- (void)didSwitchOfflineMode {
    UYEOfflineMode.isOn = self.offlineSwitch.isOn;
}

- (void)didChangeSearch {
    [self reloadAnimated:NO];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

#pragma mark - Header of the downloads

- (UYEDownloadsHeader *)downloadsHeader {
    UYEDownloadsHeader *header = [self.tableView dequeueReusableHeaderFooterViewWithIdentifier:@"header"];
    __weak typeof(self) weakSelf = self;
    header.moreButton.menu = [UIMenu menuWithTitle:@"" children:@[[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weakSelf downloadsMenu] ?: @[]);
    }]]];
    [header.mainButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    [header.mainButton addTarget:self action:@selector(pauseOrResumeAll) forControlEvents:UIControlEventTouchUpInside];
    [self updateHeader:header];
    return header;
}

- (void)updateDownloadsHeader {
    NSUInteger section = [self.sections indexOfObject:kDownloads];
    if (section == NSNotFound || section >= (NSUInteger)self.tableView.numberOfSections) return;
    [self updateHeader:(UYEDownloadsHeader *)[self.tableView headerViewForSection:section]];
}

- (void)updateHeader:(UYEDownloadsHeader *)header {
    if (![header isKindOfClass:[UYEDownloadsHeader class]]) return;
    header.titleLabel.text = [NSString stringWithFormat:LOC(@"UYE_PAGE_DOWNLOADING"), (long)self.downloadsByID.count];
    header.mainButton.hidden = header.moreButton.hidden = self.downloadsByID.count == 0; // Only the playlist
    NSString *title = [self isAnyDownloadActive] ? LOC(@"UYE_PAGE_PAUSE_ALL") : LOC(@"UYE_PAGE_RESUME_ALL");
    if ([title isEqualToString:[header.mainButton titleForState:UIControlStateNormal]]) return;
    [UIView performWithoutAnimation:^{
        [header.mainButton setTitle:title forState:UIControlStateNormal];
        [header.mainButton layoutIfNeeded];
    }];
}

- (BOOL)isAnyDownloadActive {
    for (UYEDownload *download in self.downloadsByID.allValues) {
        if (download.state != UYEDownloadStatePaused && download.state != UYEDownloadStateFailed) return YES;
    }
    return NO;
}

- (void)pauseOrResumeAll {
    [self isAnyDownloadActive] ? [[UYEDownloadManager sharedManager] pauseAll] : [[UYEDownloadManager sharedManager] resumeAll];
}

- (NSArray<UIMenuElement *> *)downloadsMenu {
    UYEDownloadManager *manager = [UYEDownloadManager sharedManager];
    return @[
        [self actionWithTitle:LOC(@"UYE_PAGE_PAUSE_ALL") icon:@"pause" handler:^{ [manager pauseAll]; }],
        [self actionWithTitle:LOC(@"UYE_PAGE_RESUME_ALL") icon:@"play" handler:^{ [manager resumeAll]; }],
        [self destructiveActionWithTitle:LOC(@"UYE_PAGE_CANCEL_ALL") icon:@"xmark" handler:^{
            [self confirm:LOC(@"UYE_PAGE_CANCEL_ALL_MESSAGE") action:LOC(@"UYE_PAGE_CANCEL_ALL") handler:^{
                [manager cancelDownloads:manager.downloads];
            }];
        }]
    ];
}

- (void)cancelDownload:(UYEDownload *)download {
    // There is little to lose at the beginning
    if (download.receivedBytes < 1000 * 1000 || download.state == UYEDownloadStateFailed) {
        [[UYEDownloadManager sharedManager] cancel:download];
        return;
    }
    [self confirm:[NSString stringWithFormat:LOC(@"UYE_PAGE_CANCEL_MESSAGE"), download.title] action:LOC(@"UYE_PAGE_CANCEL_DOWNLOAD") handler:^{
        [[UYEDownloadManager sharedManager] cancel:download];
    }];
}

#pragma mark - Folders and buttons

- (void)setUpTools {
    self.chips = [[UIStackView alloc] init];
    self.chips.spacing = 8;
    self.chips.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.showsHorizontalScrollIndicator = NO;
    scrollView.clipsToBounds = !UYEGlass.isEnabled; // Glass gets larger while it is touched
    [scrollView addSubview:self.chips];

    self.totalLabel = [[UILabel alloc] init];
    self.totalLabel.textColor = UYETheme.secondaryTextColor;
    self.totalLabel.font = [UIFont systemFontOfSize:13];
    self.totalLabel.adjustsFontSizeToFitWidth = YES;
    self.totalLabel.minimumScaleFactor = 0.8;

    UIButton *playButton = [self buttonWithTitle:LOC(@"UYE_PAGE_PLAY") icon:@"play.fill" isProminent:YES action:@selector(playAll)];
    UIButton *shuffleButton = [self buttonWithTitle:LOC(@"UYE_PAGE_SHUFFLE") icon:@"shuffle" isProminent:NO action:@selector(shuffleAll)];
    UIButton *sortButton = [self iconButton:@"arrow.up.arrow.down" label:LOC(@"UYE_PAGE_SORT") menu:@selector(sortMenu)];
    UIButton *selectButton = [self iconButton:@"checkmark.circle" label:LOC(@"UYE_PAGE_SELECT") menu:NULL];
    [selectButton addTarget:self action:@selector(startSelecting) forControlEvents:UIControlEventTouchUpInside];
    UIButton *moreButton = [self iconButton:@"ellipsis" label:LOC(@"UYE_PAGE_MORE") menu:@selector(moreMenu)];

    self.itemButtons = [[UIStackView alloc] initWithArrangedSubviews:@[playButton, shuffleButton]];
    self.itemButtons.spacing = 8;
    UIStackView *iconButtons = [[UIStackView alloc] initWithArrangedSubviews:@[sortButton, selectButton, moreButton]];
    iconButtons.spacing = UYEGlass.isEnabled ? 0 : 8;
    [self.itemButtons addArrangedSubview:[UYEGlass viewAround:iconButtons insets:UIEdgeInsetsMake(0, 4, 0, 4)] ?: iconButtons];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[scrollView, self.totalLabel, self.itemButtons]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = kSpacing;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    self.toolsCell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    [UYEGlass styleCell:self.toolsCell isHighlighted:NO];
    UIView *content = self.toolsCell.contentView;
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:8],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:kMargin],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-kMargin],
        [scrollView.heightAnchor constraintEqualToConstant:36],

        [self.chips.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor],
        [self.chips.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor],
        [self.chips.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor],
        [self.chips.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor],
        [self.chips.heightAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.heightAnchor],

        [self.totalLabel.heightAnchor constraintEqualToConstant:18],
        [self.itemButtons.heightAnchor constraintEqualToConstant:40],
        [playButton.widthAnchor constraintEqualToAnchor:shuffleButton.widthAnchor],
        [sortButton.widthAnchor constraintEqualToConstant:40],
        [selectButton.widthAnchor constraintEqualToConstant:40],
        [moreButton.widthAnchor constraintEqualToConstant:40]
    ]];
}

- (CGFloat)heightOfTools {
    return 8 + 36 + (self.folderItems.count > 0 ? kSpacing + 18 + kSpacing + 40 : 0) + 8;
}

- (UIButton *)buttonWithTitle:(NSString *)title icon:(NSString *)icon isProminent:(BOOL)isProminent action:(SEL)action {
    UIButton *button = [UYEGlass buttonWithTitle:title icon:icon size:14 isProminent:isProminent];
    UIButtonConfiguration *configuration = button.configuration;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(0, 8, 0, 8); // Leaves enough space for the title
    button.configuration = configuration;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

// With glass they share one background
- (UIButton *)iconButton:(NSString *)icon label:(NSString *)label menu:(SEL)menu {
    UIButton *button;
    if (UYEGlass.isEnabled) {
        button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold] forImageInState:UIControlStateNormal];
        [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
        button.tintColor = [UIColor labelColor]; // Follows the glass
    } else {
        button = [UYEGlass buttonWithTitle:nil icon:icon size:14 isProminent:NO];
    }
    button.accessibilityLabel = label;
    if (menu) {
        // They change, so they are looked up each time
        __weak typeof(self) weakSelf = self;
        button.menu = [UIMenu menuWithTitle:@"" children:@[[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
            NSArray<UIMenuElement *> *actions = menu == @selector(sortMenu) ? [weakSelf sortMenu] : [weakSelf moreMenu];
            completion(actions ?: @[]);
        }]]];
        button.showsMenuAsPrimaryAction = YES;
    }
    return button;
}

- (UIAction *)actionWithTitle:(NSString *)title icon:(NSString *)icon handler:(void (^)(void))handler {
    return [UIAction actionWithTitle:title image:icon ? [UIImage systemImageNamed:icon] : nil identifier:nil handler:^(UIAction *action) {
        handler();
    }];
}

- (UIAction *)destructiveActionWithTitle:(NSString *)title icon:(NSString *)icon handler:(void (^)(void))handler {
    UIAction *action = [self actionWithTitle:title icon:icon handler:handler];
    action.attributes = UIMenuElementAttributesDestructive;
    return action;
}

- (NSArray<UIMenuElement *> *)sortMenu {
    NSArray<NSString *> *titles = @[LOC(@"UYE_PAGE_SORT_NEWEST"), LOC(@"UYE_PAGE_SORT_OLDEST"), LOC(@"UYE_PAGE_SORT_TITLE"), LOC(@"UYE_PAGE_SORT_AUTHOR")]; // Same order as UYEOfflineSort
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    [titles enumerateObjectsUsingBlock:^(NSString *title, NSUInteger index, BOOL *stop) {
        UIAction *action = [self actionWithTitle:title icon:nil handler:^{
            UYEOfflineLibrary.sort = (UYEOfflineSort)index;
            [self reloadAnimated:YES];
        }];
        action.state = UYEOfflineLibrary.sort == (UYEOfflineSort)index ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }];
    return actions;
}

- (NSArray<UIMenuElement *> *)moreMenu {
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    NSMutableArray<UIMenuElement *> *destructiveActions = [NSMutableArray array];
    [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_PASTE_LINK") icon:@"link" handler:^{ [self pasteLink]; }]];
    if (self.items.count > 0) [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_SHARE_ALL") icon:@"square.and.arrow.up.on.square" handler:^{ [self shareItems:self.items from:self.itemButtons]; }]];
    [actions addObjectsFromArray:[self folderMenu]];
    // Only those that are listed
    if (self.items.count > 0) [destructiveActions addObject:[self destructiveActionWithTitle:LOC(@"UYE_PAGE_REMOVE_ALL") icon:@"trash" handler:^{ [self confirmDeletingItems:self.items]; }]];
    if (self.folder.length > 0) [destructiveActions insertObject:[self destructiveActionWithTitle:LOC(@"UYE_PAGE_DELETE_FOLDER") icon:@"folder.badge.minus" handler:^{ [self deleteFolder]; }] atIndex:0];
    // Apart from the others
    if (destructiveActions.count > 0) [actions addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:destructiveActions]];
    return actions;
}

- (NSArray<UIMenuElement *> *)folderMenu {
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    if (self.folder.length > 0) [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_RENAME_FOLDER") icon:@"pencil" handler:^{ [self renameFolder]; }]];
    if (self.folders.count > 1) [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_REORDER_FOLDERS") icon:@"arrow.left.arrow.right" handler:^{
        [UYEFolderPicker reorderFoldersFrom:self completion:^{
            [self reloadAnimated:NO];
        }];
    }]];
    return actions;
}

#pragma mark - Summary

static NSString *countOf(NSArray<UYEOfflineItem *> *items) {
    BOOL hasAudio = NO;
    for (UYEOfflineItem *item in items) hasAudio = hasAudio || !item.isVideo;
    if (items.count == 1) return hasAudio ? LOC(@"UYE_PAGE_ONE_ITEM") : LOC(@"UYE_PAGE_ONE_VIDEO");
    return [NSString stringWithFormat:hasAudio ? LOC(@"UYE_PAGE_ITEM_COUNT") : LOC(@"UYE_PAGE_VIDEO_COUNT"), (long)items.count];
}

- (void)updateTotal {
    NSArray<UYEOfflineItem *> *items = self.folderItems;
    self.totalLabel.hidden = self.itemButtons.hidden = items.count == 0;
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:countOf(items)];
    NSString *duration = [UYEOfflineLibrary durationOfItems:items];
    if (duration.length > 0) [parts addObject:duration];
    [parts addObject:[UYEOfflineLibrary sizeOfItems:items]];
    self.totalText = [parts componentsJoinedByString:@" · "];
    [self showTotal];
}

- (void)showTotal {
    self.totalLabel.text = self.freeSpaceText ? [NSString stringWithFormat:@"%@ · %@", self.totalText, self.freeSpaceText] : self.totalText;
}

// iOS can take a while to find out
- (void)updateFreeSpace {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        long long freeSpace = [UYEOfflineLibrary freeSpace];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (freeSpace <= 0) return;
            weakSelf.freeSpaceText = [NSString stringWithFormat:LOC(@"UYE_PAGE_FREE_SPACE"), UYEBytesText(freeSpace)];
            [weakSelf showTotal];
        });
    });
}

#pragma mark - Folders

- (void)updateFolders:(NSArray<NSString *> *)folders {
    self.folders = folders;
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithObjects:LOC(@"UYE_PAGE_ALL_FOLDERS"), [UYEOfflineLibrary displayNameOfFolder:@""], nil];
    for (NSString *folder in folders) [titles addObject:[UYEOfflineLibrary displayNameOfFolder:folder]];
    NSUInteger selectedIndex = 0;
    if (self.folder) selectedIndex = self.folder.length == 0 ? 1 : [folders indexOfObject:self.folder] + 2;

    if (UYEGlass.isEnabled) {
        // Its lens flows from folder to folder, so it has to stay the same view when another one is chosen
        if (![self.folderBar.titles isEqualToArray:titles]) {
            [self removeChips];
            self.folderBar = [[UYEFolderBar alloc] initWithTitles:titles];
            [self.folderBar addTarget:self action:@selector(didChooseFolder:) forControlEvents:UIControlEventValueChanged];
            [self.chips addArrangedSubview:self.folderBar];
            [self.chips addArrangedSubview:[self addFolderButton]];
        }
        self.folderBar.selectedIndex = selectedIndex;
        return;
    }

    [self removeChips];
    [titles enumerateObjectsUsingBlock:^(NSString *title, NSUInteger index, BOOL *stop) {
        UIButton *chip = [UYEGlass buttonWithTitle:title icon:nil size:14 isProminent:index == selectedIndex];
        chip.tag = index;
        if (index == selectedIndex) chip.accessibilityTraits |= UIAccessibilityTraitSelected;
        [chip addTarget:self action:@selector(didTapChip:) forControlEvents:UIControlEventTouchUpInside];
        [self.chips addArrangedSubview:chip];
    }];
    [self.chips addArrangedSubview:[self addFolderButton]];
}

- (void)removeChips {
    for (UIView *chip in self.chips.arrangedSubviews) [chip removeFromSuperview];
}

- (UIButton *)addFolderButton {
    UIButton *button = [UYEGlass buttonWithTitle:nil icon:@"plus" size:14 isProminent:NO];
    button.accessibilityLabel = LOC(@"UYE_PAGE_NEW_FOLDER");
    [button addTarget:self action:@selector(createFolder) forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:44].active = YES;
    return button;
}

- (void)didChooseFolder:(UYEFolderBar *)folderBar {
    [self showFolderAtIndex:folderBar.selectedIndex];
}

- (void)didTapChip:(UIButton *)chip {
    [self showFolderAtIndex:chip.tag];
}

- (void)showFolderAtIndex:(NSInteger)index {
    if (index <= 0) {
        [self showFolder:nil];
    } else if (index == 1) {
        [self showFolder:@""];
    } else if (index - 2 < (NSInteger)self.folders.count) {
        [self showFolder:self.folders[index - 2]];
    }
}

- (void)showFolder:(NSString *)folder {
    [self stopSelecting];
    self.folder = folder;
    [self reloadAnimated:NO];
}

- (void)createFolder {
    [UYEFolderPicker createFolderFrom:self completion:^(NSString *folder) {
        self.searchField.text = nil;
        [self showFolder:folder];
    }];
}

- (void)renameFolder {
    [UYEFolderPicker renameFolder:self.folder from:self completion:^(NSString *folder) {
        [self showFolder:folder];
    }];
}

- (void)deleteFolder {
    NSString *folder = self.folder;
    NSString *title = [NSString stringWithFormat:@"%@: %@", LOC(@"UYE_PAGE_DELETE_FOLDER"), [UYEOfflineLibrary displayNameOfFolder:folder]];
    NSString *message = [NSString stringWithFormat:LOC(@"UYE_PAGE_DELETE_FOLDER_MESSAGE"), [UYEOfflineLibrary displayNameOfFolder:@""]];
    [self confirm:[NSString stringWithFormat:@"%@\n%@", title, message] action:LOC(@"UYE_PAGE_DELETE") handler:^{
        BOOL success = [UYEOfflineLibrary deleteFolder:folder];
        [self showFolder:success ? nil : folder];
        if (!success) UYEShowPageMessage(LOC(@"UYE_PAGE_SOME_FAILED"));
    }];
}

#pragma mark - Dialogs

- (void)presentAlert:(UIAlertController *)alert {
    [UYETheme applyToController:alert];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirm:(NSString *)message action:(NSString *)title handler:(void (^)(void))handler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        handler();
    }]];
    [self presentAlert:alert];
}

- (void)pasteLink {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"UYE_PAGE_PASTE_LINK") message:LOC(@"UYE_PAGE_PASTE_LINK_MESSAGE") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"https://youtu.be/…";
        textField.keyboardType = UIKeyboardTypeURL;
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.clearButtonMode = UITextFieldViewModeAlways;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_DONE") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self openLink:weakAlert.textFields.firstObject.text ?: @""];
    }]];
    [self presentAlert:alert];
}

- (void)openLink:(NSString *)text {
    NSString *videoID, *playlistID;
    BOOL isShort = NO;
    readLink(text, &videoID, &playlistID, &isShort);
    if (videoID && [playlistID hasPrefix:@"RD"]) playlistID = nil; // A mix, which never ends

    void (^downloadVideo)(void) = ^{
        [UYEDownloadSheet presentForVideoID:videoID isShort:isShort title:nil author:nil fromView:self.itemButtons];
    };
    void (^downloadPlaylist)(void) = ^{
        [[UYEPlaylistDownloader sharedInstance] startWithPlaylist:playlistID fromController:self];
    };
    if (videoID && playlistID) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"UYE_PAGE_LINK_HAS_BOTH") message:nil preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_ONLY_VIDEO") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { downloadVideo(); }]];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_WHOLE_PLAYLIST") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { downloadPlaylist(); }]];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
        [self presentAlert:alert];
    } else if (videoID) {
        downloadVideo();
    } else if (playlistID) {
        downloadPlaylist();
    } else if (text.length > 0) {
        UYEShowPageMessage(LOC(@"UYE_PAGE_LINK_INVALID"));
    }
}

#pragma mark - Items

- (void)playItem:(UYEOfflineItem *)item inItems:(NSArray<UYEOfflineItem *> *)items {
    [self.searchField resignFirstResponder];
    [[UYEOfflinePlayer sharedInstance] playItem:item inItems:items];
    if (item.isVideo) [UYEOfflinePlayerPage presentFrom:self];
}

- (void)openItem:(UYEOfflineItem *)item {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    if (player.isActive && [player.currentItem.path isEqualToString:item.path]) {
        if (!player.isPlaying) [player play];
        if (item.isVideo) [UYEOfflinePlayerPage presentFrom:self];
        return;
    }
    // One that was found is followed by the rest of the folder
    [self playItem:item inItems:self.folderItems];
}

- (void)playAll {
    if (self.items.count == 0) return;
    [UYEOfflinePlayer sharedInstance].isShuffled = NO;
    [self playItem:self.items.firstObject inItems:self.items];
}

- (void)shuffleAll {
    if (self.items.count == 0) return;
    [UYEOfflinePlayer sharedInstance].isShuffled = YES;
    [self playItem:self.items[arc4random_uniform((uint32_t)self.items.count)] inItems:self.items];
}

- (void)moveItems:(NSArray<UYEOfflineItem *> *)items {
    if (items.count == 0) return;
    NSSet<NSString *> *folders = [NSSet setWithArray:[items valueForKey:@"folder"]];
    NSString *title = [NSString stringWithFormat:@"%@ (%@)", LOC(@"UYE_PAGE_MOVE"), countOf(items)];
    [UYEFolderPicker presentFrom:self title:title currentFolder:folders.count == 1 ? folders.anyObject : nil completion:^(NSString *folder) {
        BOOL success = [UYEOfflineLibrary moveItems:items toFolder:folder];
        [self stopSelecting];
        [self setNeedsReload];
        UYEShowPageMessage(success ? LOC(@"UYE_PAGE_DONE") : LOC(@"UYE_PAGE_SOME_FAILED"));
    }];
}

- (void)confirmDeletingItems:(NSArray<UYEOfflineItem *> *)items {
    if (items.count == 0) return;
    NSString *name = items.count == 1 ? items.firstObject.title : countOf(items);
    [self confirm:[NSString stringWithFormat:LOC(@"UYE_PAGE_DELETE_MESSAGE"), name] action:LOC(@"UYE_PAGE_DELETE") handler:^{
        BOOL success = [UYEOfflineLibrary removeItems:items];
        [self stopSelecting];
        [self setNeedsReload];
        if (!success) UYEShowPageMessage(LOC(@"UYE_PAGE_SOME_FAILED"));
    }];
}

- (void)renameItem:(UYEOfflineItem *)item {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"UYE_PAGE_RENAME") message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = item.title;
        textField.clearButtonMode = UITextFieldViewModeAlways;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_RENAME") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *title = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (title.length == 0 || [title isEqualToString:item.title]) return;
        if (![UYEOfflineLibrary renameItem:item to:title]) UYEShowPageMessage(LOC(@"UYE_PAGE_SOME_FAILED"));
        [self setNeedsReload];
    }]];
    [self presentAlert:alert];
}

- (void)shareItems:(NSArray<UYEOfflineItem *> *)items from:(UIView *)view {
    if (items.count == 0) return;
    UIActivityViewController *controller = [[UIActivityViewController alloc] initWithActivityItems:[items valueForKey:@"mediaURL"] applicationActivities:nil];
    UIView *source = view.window ? view : self.view;
    controller.popoverPresentationController.sourceView = source;
    controller.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(source.bounds), CGRectGetMidY(source.bounds), 1, 1);
    [UYETheme applyToController:controller];
    [self presentViewController:controller animated:YES completion:nil];
}

- (void)saveToPhotos:(UYEOfflineItem *)item {
    NSURL *url = item.mediaURL;
    // iOS closes apps that ask without giving a reason
    if (![[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSPhotoLibraryAddUsageDescription"]) {
        [self shareItems:@[item] from:nil];
        return;
    }
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
        if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UYEShowPageMessage(LOC(@"UYE_PAGE_PHOTOS_DENIED"));
            });
            return;
        }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
        } completionHandler:^(BOOL success, NSError *error) {
            if (!success) UYTDebugErr(@"[UYEDownloads] Couldn't save to Photos: %@ %ld", error.domain, (long)error.code);
            dispatch_async(dispatch_get_main_queue(), ^{
                UYEShowPageMessage(success ? LOC(@"UYE_PAGE_SAVED_TO_PHOTOS") : LOC(@"UYE_PAGE_PHOTOS_FAILED"));
            });
        }];
    }];
}

- (void)openInYouTube:(UYEOfflineItem *)item {
    NSURL *url = [NSURL URLWithString:[@"youtube://www.youtube.com/watch?v=" stringByAppendingString:item.metadata.videoID]];
    if (!url) return;
    [[UYEOfflinePlayer sharedInstance] deactivate];
    // Not through iOS, which could open another app for YouTube
    UIApplication *application = [UIApplication sharedApplication];
    id<UIApplicationDelegate> delegate = application.delegate;
    if ([delegate respondsToSelector:@selector(application:openURL:options:)] && [delegate application:application openURL:url options:@{}]) return;
    [application openURL:url options:@{} completionHandler:nil];
}

#pragma mark - Selecting

- (void)setUpSelectionBar {
    self.selectionLabel = [[UILabel alloc] init];
    self.selectionLabel.textColor = UYEGlass.isEnabled ? [UIColor labelColor] : UYETheme.textColor;
    self.selectionLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.selectionLabel.adjustsFontSizeToFitWidth = YES;
    self.selectionLabel.minimumScaleFactor = 0.7;

    NSArray<UIButton *> *buttons = @[
        [self barButtonWithIcon:@"xmark" label:LOC(@"UYE_PAGE_CANCEL") action:@selector(stopSelecting)],
        [self barButtonWithIcon:@"checkmark.circle" label:LOC(@"UYE_PAGE_SELECT_ALL") action:@selector(selectAllItems)],
        [self barButtonWithIcon:@"square.and.arrow.up" label:LOC(@"UYE_PAGE_SHARE") action:@selector(shareSelectedItems:)],
        [self barButtonWithIcon:@"folder" label:LOC(@"UYE_PAGE_MOVE") action:@selector(moveSelectedItems)],
        [self barButtonWithIcon:@"trash" label:LOC(@"UYE_PAGE_DELETE") action:@selector(deleteSelectedItems)]
    ];
    buttons[4].tintColor = [UIColor systemRedColor];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    self.selectionBar = [[UIView alloc] init];
    if (UYEGlass.isEnabled) {
        self.selectionLabel.textAlignment = NSTextAlignmentCenter;
        UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:[buttons subarrayWithRange:NSMakeRange(1, 4)]];
        [stack addArrangedSubview:[UYEGlass viewAround:buttons[0] insets:UIEdgeInsetsMake(4, 4, 4, 4)]];
        [stack addArrangedSubview:[UYEGlass viewAround:self.selectionLabel insets:UIEdgeInsetsMake(0, 12, 0, 12)]];
        [stack addArrangedSubview:[UYEGlass viewAround:actions insets:UIEdgeInsetsMake(4, 8, 4, 8)]];
    } else {
        stack.alignment = UIStackViewAlignmentCenter;
        for (UIView *view in @[buttons[0], self.selectionLabel, buttons[1], buttons[2], buttons[3], buttons[4]]) [stack addArrangedSubview:view];
        self.selectionBar.backgroundColor = UYETheme.raisedColor;
        self.selectionBar.layer.cornerRadius = 14;
        self.selectionBar.layer.cornerCurve = kCACornerCurveContinuous;
    }
    self.selectionBar.hidden = YES;
    self.selectionBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.selectionBar addSubview:stack];
    [self.view addSubview:self.selectionBar];

    UILayoutGuide *safeArea = self.view.safeAreaLayoutGuide;
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [self.selectionBar.heightAnchor constraintEqualToConstant:kSelectionBarHeight],
        [self.selectionBar.bottomAnchor constraintEqualToAnchor:safeArea.bottomAnchor constant:-8],
        [self.selectionBar.leadingAnchor constraintEqualToAnchor:safeArea.leadingAnchor constant:kSpacing],
        [self.selectionBar.trailingAnchor constraintEqualToAnchor:safeArea.trailingAnchor constant:-kSpacing],
        [stack.leadingAnchor constraintEqualToAnchor:self.selectionBar.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.selectionBar.trailingAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.selectionBar.centerYAnchor]
    ]];
    for (UIButton *button in buttons) {
        [constraints addObject:[button.widthAnchor constraintEqualToConstant:44]];
        [constraints addObject:[button.heightAnchor constraintEqualToConstant:44]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
}

- (UIButton *)barButtonWithIcon:(NSString *)icon label:(NSString *)label action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = UYEGlass.isEnabled ? [UIColor labelColor] : UYETheme.textColor;
    button.accessibilityLabel = label;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)startSelecting {
    if (self.isSelecting) return;
    self.isSelecting = YES;
    [self.selectedPaths removeAllObjects];
    [self.searchField resignFirstResponder];
    [self.tableView setEditing:NO animated:NO]; // A swiped row counts as editing as well
    [self.tableView setEditing:YES animated:YES];
    self.selectionBar.hidden = NO;
    self.tableView.contentInset = UIEdgeInsetsMake(0, 0, kSelectionBarHeight + 16, 0);
    [self selectionDidChange];
}

- (void)stopSelecting {
    if (!self.isSelecting) return;
    self.isSelecting = NO;
    [self.selectedPaths removeAllObjects];
    [self.tableView setEditing:NO animated:YES];
    self.selectionBar.hidden = YES;
    self.tableView.contentInset = UIEdgeInsetsZero;
}

- (void)selectionDidChange {
    NSArray<UYEOfflineItem *> *items = [self selectedItems];
    self.selectionLabel.text = items.count > 0 ? [NSString stringWithFormat:@"%@ · %@", countOf(items), [UYEOfflineLibrary sizeOfItems:items]] : LOC(@"UYE_PAGE_NOTHING_SELECTED");
}

// Others may be selected from before searching
- (NSArray<UYEOfflineItem *> *)selectedItems {
    NSMutableArray<UYEOfflineItem *> *items = [NSMutableArray array];
    for (UYEOfflineItem *item in self.folderItems) {
        if ([self.selectedPaths containsObject:item.path]) [items addObject:item];
    }
    return items;
}

- (void)restoreSelection {
    self.selectedPaths = [NSMutableSet setWithArray:[[self selectedItems] valueForKey:@"path"]];
    NSSet<NSIndexPath *> *selected = [NSSet setWithArray:self.tableView.indexPathsForSelectedRows ?: @[]];
    for (UYEOfflineItem *item in self.items) {
        NSIndexPath *indexPath = [self.source indexPathForItemIdentifier:[kItemPrefix stringByAppendingString:item.path]];
        BOOL isSelected = [self.selectedPaths containsObject:item.path];
        if (!indexPath || isSelected == [selected containsObject:indexPath]) continue;
        if (isSelected) {
            [self.tableView selectRowAtIndexPath:indexPath animated:NO scrollPosition:UITableViewScrollPositionNone];
        } else {
            [self.tableView deselectRowAtIndexPath:indexPath animated:NO];
        }
    }
    [self selectionDidChange];
}

- (void)selectAllItems {
    NSSet<NSString *> *listedPaths = [NSSet setWithArray:self.itemsByPath.allKeys];
    if ([listedPaths isSubsetOfSet:self.selectedPaths]) {
        [self.selectedPaths minusSet:listedPaths];
    } else {
        [self.selectedPaths unionSet:listedPaths];
    }
    [self restoreSelection];
}

- (void)shareSelectedItems:(UIView *)sender {
    [self shareItems:[self selectedItems] from:sender];
}

- (void)moveSelectedItems {
    [self moveItems:[self selectedItems]];
}

- (void)deleteSelectedItems {
    [self confirmDeletingItems:[self selectedItems]];
}

#pragma mark - Table

- (NSString *)rowAtIndexPath:(NSIndexPath *)indexPath {
    return [self.source itemIdentifierForIndexPath:indexPath];
}

- (UYEOfflineItem *)itemAtIndexPath:(NSIndexPath *)indexPath {
    NSString *row = [self rowAtIndexPath:indexPath];
    return [row hasPrefix:kItemPrefix] ? self.itemsByPath[[row substringFromIndex:kItemPrefix.length]] : nil;
}

- (BOOL)isDownloadsSection:(NSInteger)section {
    return section < (NSInteger)self.sections.count && [self.sections[section] isEqualToString:kDownloads];
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return [self isDownloadsSection:section] ? 44 : CGFLOAT_MIN;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    return [self isDownloadsSection:section] ? [self downloadsHeader] : nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    return nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [[self rowAtIndexPath:indexPath] isEqualToString:kToolsRow] ? [self heightOfTools] : UITableViewAutomaticDimension;
}

- (CGFloat)tableView:(UITableView *)tableView estimatedHeightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [[self rowAtIndexPath:indexPath] isEqualToString:kToolsRow] ? [self heightOfTools] : 86;
}

- (BOOL)canTapRow:(NSString *)row {
    if ([row hasPrefix:kItemPrefix]) return YES;
    return !self.isSelecting && ([row isEqualToString:kPlaylistRow] || [row isEqualToString:kPasteRow]);
}

- (BOOL)tableView:(UITableView *)tableView shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self canTapRow:[self rowAtIndexPath:indexPath]];
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    return [self canTapRow:[self rowAtIndexPath:indexPath]] ? indexPath : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *row = [self rowAtIndexPath:indexPath];
    UYEOfflineItem *item = [self itemAtIndexPath:indexPath];
    if (self.isSelecting) {
        if (item) [self.selectedPaths addObject:item.path];
        [self selectionDidChange];
        return;
    }
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (item) {
        [self openItem:item];
    } else if ([row isEqualToString:kPlaylistRow]) {
        [UYEPlaylistProgressPage presentFrom:self];
    } else if ([row isEqualToString:kPasteRow]) {
        [self pasteLink];
    }
}

- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!self.isSelecting) return;
    UYEOfflineItem *item = [self itemAtIndexPath:indexPath];
    if (item) [self.selectedPaths removeObject:item.path];
    [self selectionDidChange];
}

- (UIContextualAction *)swipeActionWithIcon:(NSString *)icon label:(NSString *)label color:(UIColor *)color handler:(void (^)(void))handler {
    UIContextualAction *action = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:nil handler:^(UIContextualAction *swipeAction, UIView *sourceView, void (^completionHandler)(BOOL)) {
        handler();
        completionHandler(YES);
    }];
    action.image = [UIImage systemImageNamed:icon];
    action.image.accessibilityLabel = label;
    action.backgroundColor = color;
    return action;
}

// To the right for the item itself, the outermost one is first
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    UYEOfflineItem *item = [self itemAtIndexPath:indexPath];
    if (!item) return nil;
    return [UISwipeActionsConfiguration configurationWithActions:@[
        [self swipeActionWithIcon:@"square.and.arrow.up" label:LOC(@"UYE_PAGE_SHARE") color:[UIColor systemBlueColor] handler:^{
            [self shareItem:item];
        }],
        [self swipeActionWithIcon:@"pencil" label:LOC(@"UYE_PAGE_RENAME") color:[UIColor systemOrangeColor] handler:^{
            [self renameItem:item];
        }]
    ]];
}

// To the left for what takes it out of the list
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    UYEOfflineItem *item = [self itemAtIndexPath:indexPath];
    if (!item) return nil;
    return [UISwipeActionsConfiguration configurationWithActions:@[
        [self swipeActionWithIcon:@"trash" label:LOC(@"UYE_PAGE_DELETE") color:[UIColor systemRedColor] handler:^{
            [self confirmDeletingItems:@[item]];
        }],
        [self swipeActionWithIcon:@"folder" label:LOC(@"UYE_PAGE_MOVE") color:[UIColor systemIndigoColor] handler:^{
            [self moveItems:@[item]];
        }]
    ]];
}

- (void)shareItem:(UYEOfflineItem *)item {
    [self shareItems:@[item] from:[self visibleCellOfRow:[kItemPrefix stringByAppendingString:item.path]]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point {
    UYEOfflineItem *item = [self itemAtIndexPath:indexPath];
    if (!item || self.isSelecting) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
        return [weakSelf menuOfItem:item];
    }];
}

- (UIMenu *)menuOfItem:(UYEOfflineItem *)item {
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray arrayWithObject:[self actionWithTitle:LOC(@"UYE_PAGE_PLAY") icon:@"play" handler:^{ [self openItem:item]; }]];
    if (!UYEOfflineMode.isOffline) [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_OPEN_IN_YOUTUBE") icon:@"play.rectangle" handler:^{ [self openInYouTube:item]; }]];
    [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_SHARE") icon:@"square.and.arrow.up" handler:^{ [self shareItem:item]; }]];
    if (item.isVideo) [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_SAVE_TO_PHOTOS") icon:@"photo" handler:^{ [self saveToPhotos:item]; }]];
    [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_MOVE") icon:@"folder" handler:^{ [self moveItems:@[item]]; }]];
    [actions addObject:[self actionWithTitle:LOC(@"UYE_PAGE_RENAME") icon:@"pencil" handler:^{ [self renameItem:item]; }]];
    UIAction *deleteAction = [self destructiveActionWithTitle:LOC(@"UYE_PAGE_DELETE") icon:@"trash" handler:^{ [self confirmDeletingItems:@[item]]; }];
    [actions addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[deleteAction]]];
    return [UIMenu menuWithTitle:@"" children:actions];
}

@end
