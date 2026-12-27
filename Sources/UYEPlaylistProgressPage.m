#import "UYEAutoDownloader.h"
#import "uYouPlus.h"
#import "UYEDownloadCell.h"
#import "UYEDownloadManager.h"
#import "UYEGlass.h"
#import "UYEOfflineMode.h"

static const NSTimeInterval kRefreshDelay = 0.3;
static NSString *const kDownloadCell = @"download";
static NSString *const kItemCell = @"item";

typedef NS_ENUM(NSInteger, UYEPlaylistSection) {
    UYEPlaylistSectionFailed,
    UYEPlaylistSectionActive,
    UYEPlaylistSectionSaved,
    UYEPlaylistSectionCount
};

@interface UYEPlaylistProgressPage () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIButton *retryButton;
@property (nonatomic, strong) UIButton *mainButton; // Stops it, or closes the page at the end
@property (nonatomic) BOOL isAtEnd;
@property (nonatomic) BOOL willRefresh;
@property (nonatomic, copy) NSArray<UYEDownload *> *failed;
@property (nonatomic, copy) NSArray<UYEDownload *> *active;
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *saved;
@end

@implementation UYEPlaylistProgressPage

+ (void)presentFrom:(UIViewController *)controller {
    if ([controller isKindOfClass:self] || [controller.presentedViewController isKindOfClass:self]) return;
    UYEPlaylistProgressPage *page = [[self alloc] init];
    page.modalPresentationStyle = UIModalPresentationPageSheet;
    [UYETheme applyToController:page];
    [controller presentViewController:page animated:YES completion:nil];
}

- (UILabel *)labelWithStyle:(UIFontTextStyle)style color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    return label;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UYETheme.backgroundColor;

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 80;
    self.tableView.allowsSelection = NO;
    self.tableView.sectionHeaderTopPadding = 0;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.tableView registerClass:[UYEDownloadCell class] forCellReuseIdentifier:kDownloadCell];
    [self.tableView registerClass:[UYEOfflineItemCell class] forCellReuseIdentifier:kItemCell];
    [self.view addSubview:self.tableView];

    [self makeHeader];

    UIButton *closeButton = [UYEGlass buttonWithTitle:nil icon:@"xmark" size:14 isProminent:NO];
    closeButton.accessibilityLabel = LOC(@"UYE_PLAYLIST_CLOSE");
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [closeButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:closeButton];
    [NSLayoutConstraint activateConstraints:@[
        [closeButton.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14],
        [closeButton.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [closeButton.widthAnchor constraintEqualToConstant:36],
        [closeButton.heightAnchor constraintEqualToConstant:36]
    ]];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(refreshSoon) name:UYEPlaylistDownloaderDidChange object:nil];
    [center addObserver:self selector:@selector(refreshSoon) name:UYEDownloadsDidChange object:nil];
    [center addObserver:self selector:@selector(refreshSoon) name:UYEOfflineModeDidChange object:nil];
    [center addObserver:self selector:@selector(downloadDidProgress:) name:UYEDownloadDidProgress object:nil];
    [self refresh];
}

// It scrolls with the list, there isn't much space in landscape
- (void)makeHeader {
    self.titleLabel = [self labelWithStyle:UIFontTextStyleHeadline color:UYETheme.textColor];
    self.countLabel = [self labelWithStyle:UIFontTextStyleLargeTitle color:UYETheme.textColor];
    self.statusLabel = [self labelWithStyle:UIFontTextStyleSubheadline color:UYETheme.secondaryTextColor];
    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.progressTintColor = UYETheme.accentColor;
    self.progressView.trackTintColor = UYETheme.separatorColor;

    self.retryButton = [UYEGlass buttonWithTitle:LOC(@"UYE_PLAYLIST_RETRY") icon:@"arrow.clockwise" size:16 isProminent:YES];
    [self.retryButton addTarget:self action:@selector(retry) forControlEvents:UIControlEventTouchUpInside];
    self.mainButton = [UYEGlass buttonWithTitle:LOC(@"UYE_PLAYLIST_STOP") icon:@"stop.fill" size:16 isProminent:NO];
    [self.mainButton addTarget:self action:@selector(tapMain) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.retryButton, self.mainButton]];
    buttons.spacing = 12;
    buttons.distribution = UIStackViewDistributionFillEqually;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.countLabel, self.progressView, self.statusLabel, buttons]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    [stack setCustomSpacing:4 afterView:self.titleLabel];
    [stack setCustomSpacing:20 afterView:self.statusLabel];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    self.headerView = [[UIView alloc] init];
    [self.headerView addSubview:stack];
    // The table changes its size before the content fits
    NSLayoutConstraint *trailing = [stack.trailingAnchor constraintEqualToAnchor:self.headerView.safeAreaLayoutGuide.trailingAnchor constant:-24];
    NSLayoutConstraint *bottom = [stack.bottomAnchor constraintEqualToAnchor:self.headerView.bottomAnchor constant:-16];
    trailing.priority = bottom.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.headerView.topAnchor constant:22],
        [stack.leadingAnchor constraintEqualToAnchor:self.headerView.safeAreaLayoutGuide.leadingAnchor constant:24],
        trailing,
        bottom,
        [self.titleLabel.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor constant:-72], // Beside the button that closes it
        [self.progressView.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [self.mainButton.heightAnchor constraintEqualToConstant:44],
        [self.mainButton.widthAnchor constraintGreaterThanOrEqualToConstant:130]
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self sizeHeader];
}

// A table doesn't do that by itself
- (void)sizeHeader {
    CGFloat width = CGRectGetWidth(self.tableView.bounds);
    if (width <= 0) return;
    CGSize size = [self.headerView systemLayoutSizeFittingSize:CGSizeMake(width, 0) withHorizontalFittingPriority:UILayoutPriorityRequired verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    BOOL fits = fabs(CGRectGetHeight(self.headerView.frame) - size.height) < 1 && fabs(CGRectGetWidth(self.headerView.frame) - width) < 1;
    if (fits && self.tableView.tableHeaderView) return;
    self.headerView.frame = CGRectMake(0, 0, width, size.height);
    self.tableView.tableHeaderView = self.headerView;
}

#pragma mark - Content

- (void)refreshSoon {
    if (self.willRefresh) return;
    self.willRefresh = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRefreshDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.willRefresh = NO;
        [weakSelf refresh];
    });
}

- (void)refresh {
    if (self.isBeingDismissed) return;
    UYEPlaylistDownloader *playlist = [UYEPlaylistDownloader sharedInstance];
    NSMutableDictionary<NSString *, UYEDownload *> *downloads = [NSMutableDictionary dictionary];
    for (UYEDownload *download in [UYEDownloadManager sharedManager].downloads) {
        if (download.request.kind == playlist.kind && download.request.videoID) downloads[download.request.videoID] = download;
    }

    NSMutableArray<UYEDownload *> *failed = [NSMutableArray array], *started = [NSMutableArray array], *others = [NSMutableArray array];
    NSMutableArray<UYEOfflineItem *> *saved = [NSMutableArray array];
    for (NSString *videoID in playlist.videoIDs) {
        UYEDownload *download = downloads[videoID];
        if (!download) {
            UYEOfflineItem *item = [UYEOfflineLibrary itemForVideoID:videoID kind:playlist.kind];
            if (item) [saved addObject:item];
        } else if (download.state == UYEDownloadStateFailed) {
            [failed addObject:download];
        } else if (download.state == UYEDownloadStateQueued || download.state == UYEDownloadStateWaitingForNetwork || download.state == UYEDownloadStatePaused) {
            [others addObject:download];
        } else {
            [started addObject:download];
        }
    }
    self.failed = failed;
    self.active = [started arrayByAddingObjectsFromArray:others];
    self.saved = saved;
    [self.tableView reloadData];
    [self refreshHeader];
}

- (NSString *)statusText {
    UYEPlaylistDownloader *playlist = [UYEPlaylistDownloader sharedInstance];
    if (!playlist.isRunning) {
        if (playlist.failedCount == 0) return [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_FINISHED"), (long)playlist.finishedCount];
        return [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_FINISHED_WITH_ERRORS"), (long)playlist.finishedCount, (long)playlist.failedCount];
    }
    NSUInteger pausedCount = 0, waitingCount = 0;
    for (UYEDownload *download in self.active) {
        if (download.state == UYEDownloadStatePaused) pausedCount++;
        if (download.state == UYEDownloadStateWaitingForNetwork) waitingCount++;
    }
    if (self.active.count > 0 && pausedCount == self.active.count) return LOC(@"UYE_PLAYLIST_PAUSED");
    if (waitingCount > 0 && UYEOfflineMode.isOn) return LOC(@"UYE_PLAYLIST_OFFLINE_MODE");
    if (waitingCount > 0) return UYEOfflineMode.isConnected ? LOC(@"UYE_PLAYLIST_WAITING_WIFI") : LOC(@"UYE_PLAYLIST_WAITING_NETWORK");
    if (playlist.failedCount > 0) return [NSString stringWithFormat:LOC(@"UYE_PLAYLIST_FAILED_COUNT"), (long)playlist.failedCount];
    return LOC(@"UYE_PLAYLIST_IN_BACKGROUND");
}

- (void)refreshHeader {
    UYEPlaylistDownloader *playlist = [UYEPlaylistDownloader sharedInstance];
    self.titleLabel.text = playlist.playlistTitle ?: LOC(@"UYE_DOWNLOAD_PLAYLIST");
    self.countLabel.text = [NSString stringWithFormat:@"%ld / %ld", (long)playlist.finishedCount, (long)playlist.totalCount];
    self.statusLabel.text = [self statusText];
    [self.progressView setProgress:playlist.progress animated:self.view.window != nil];

    BOOL isAtEnd = !playlist.isRunning;
    if (isAtEnd != self.isAtEnd) {
        self.isAtEnd = isAtEnd;
        [UYEGlass setTitle:isAtEnd ? LOC(@"UYE_PLAYLIST_DONE") : LOC(@"UYE_PLAYLIST_STOP") icon:isAtEnd ? nil : @"stop.fill" ofButton:self.mainButton];
    }
    BOOL hidesRetry = playlist.failedCount == 0;
    if (self.retryButton.hidden != hidesRetry) self.retryButton.hidden = hidesRetry;
    [self sizeHeader];
}

- (void)downloadDidProgress:(NSNotification *)notification {
    NSUInteger row = [self.active indexOfObjectIdenticalTo:notification.object];
    if (row == NSNotFound) return;
    [self.progressView setProgress:[UYEPlaylistDownloader sharedInstance].progress animated:YES];
    UYEDownloadCell *cell = (UYEDownloadCell *)[self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:UYEPlaylistSectionActive]];
    if ([cell isKindOfClass:[UYEDownloadCell class]]) [cell showDownload:self.active[row]];
}

#pragma mark - Actions

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)retry {
    [[UYEPlaylistDownloader sharedInstance] retryFailed];
}

- (void)tapMain {
    if (self.isAtEnd) {
        [self close];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"UYE_PLAYLIST_STOP_TITLE") message:LOC(@"UYE_PLAYLIST_STOP_MESSAGE") preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_STOP") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [[UYEPlaylistDownloader sharedInstance] stop];
        [weakSelf close];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PLAYLIST_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [UYETheme applyToController:alert];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return UYEPlaylistSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == UYEPlaylistSectionFailed) return self.failed.count;
    return section == UYEPlaylistSectionActive ? self.active.count : self.saved.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == UYEPlaylistSectionSaved) {
        UYEOfflineItemCell *cell = [tableView dequeueReusableCellWithIdentifier:kItemCell forIndexPath:indexPath];
        [cell showItem:self.saved[indexPath.row] withFolder:NO];
        return cell;
    }

    UYEDownloadCell *cell = [tableView dequeueReusableCellWithIdentifier:kDownloadCell forIndexPath:indexPath];
    UYEDownload *download = indexPath.section == UYEPlaylistSectionFailed ? self.failed[indexPath.row] : self.active[indexPath.row];
    [cell showDownload:download];
    cell.didTapMain = ^{
        UYEDownloadManager *manager = [UYEDownloadManager sharedManager];
        if (download.state == UYEDownloadStatePaused || download.state == UYEDownloadStateFailed) {
            [manager resume:download];
        } else {
            [manager pause:download];
        }
    };
    cell.didTapCancel = ^{
        [[UYEDownloadManager sharedManager] cancel:download];
    };
    return cell;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSInteger count = [self tableView:tableView numberOfRowsInSection:section];
    if (count == 0) return nil;
    NSString *format = LOC(@"UYE_PLAYLIST_SAVED");
    if (section == UYEPlaylistSectionFailed) format = LOC(@"UYE_PLAYLIST_FAILED");
    if (section == UYEPlaylistSectionActive) format = LOC(@"UYE_PLAYLIST_ACTIVE");

    UILabel *label = [self labelWithStyle:UIFontTextStyleHeadline color:UYETheme.textColor];
    label.textAlignment = NSTextAlignmentNatural;
    label.text = [NSString stringWithFormat:format, (long)count];
    label.accessibilityTraits = UIAccessibilityTraitHeader;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *view = [[UIView alloc] init];
    view.backgroundColor = UYETheme.backgroundColor;
    [view addSubview:label];
    NSLayoutConstraint *trailing = [label.trailingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.trailingAnchor constant:-16];
    trailing.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:view.topAnchor constant:10],
        [label.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:-6],
        [label.leadingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.leadingAnchor constant:16],
        trailing
    ]];
    return view;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return [self tableView:tableView numberOfRowsInSection:section] > 0 ? UITableViewAutomaticDimension : 0;
}

- (CGFloat)tableView:(UITableView *)tableView estimatedHeightForHeaderInSection:(NSInteger)section {
    return [self tableView:tableView numberOfRowsInSection:section] > 0 ? 38 : 0;
}

@end
