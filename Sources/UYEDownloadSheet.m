#import "UYEDownloadsPage.h"
#import "UYEDownloadCell.h"
#import "UYEDownloadManager.h"
#import "UYEFeatures.h"
#import "UYEGlass.h"
#import "UYEOfflineMode.h"
#import "UYEOfflinePlayer.h"
#import "UYEVideoResolver.h"
#import "UYTLog.h"
#import "uYouPlus.h"

static NSString *const kLastFolder = @"uyeLastDownloadFolder";
static const CGFloat kMargin = 16;
static const NSTimeInterval kMenuInterval = 0.1;

#pragma mark - Rows

@interface UYESheetRow : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *icon;
@property (nonatomic, strong) UIColor *color; // Of the icon, and the title if it isn't nil
@property (nonatomic) BOOL isPreferred;
@property (nonatomic) BOOL isLoading;
@property (nonatomic, copy) void (^handler)(void);
@end

@implementation UYESheetRow
+ (instancetype)rowWithTitle:(NSString *)title detail:(NSString *)detail icon:(NSString *)icon handler:(void (^)(void))handler {
    UYESheetRow *row = [[self alloc] init];
    row.title = title;
    row.detail = detail;
    row.icon = icon;
    row.handler = handler;
    return row;
}
@end

@interface UYESheetSection : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSArray<UYESheetRow *> *rows;
@end

@implementation UYESheetSection
@end

#pragma mark - Sheet

@interface UYEDownloadSheetPage : UIViewController <UITableViewDataSource, UITableViewDelegate, UIAdaptivePresentationControllerDelegate>
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic) BOOL isShort;
@property (nonatomic, copy) NSString *videoTitle;
@property (nonatomic, copy) NSString *author;
@property (nonatomic, copy) void (^originalMenu)(void);

@property (nonatomic, strong) UYEVideoInfo *info;
@property (nonatomic, copy) NSString *errorText;
@property (nonatomic, copy) NSString *folder;

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UYECoverView *coverView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *authorLabel;
@property (nonatomic, copy) NSArray<UYESheetSection *> *sections;

@property (nonatomic) CFTimeInterval presentationTime;
@property (nonatomic) BOOL didChoose;
@property (nonatomic) BOOL isClosing; // By the user or by itself, unlike when the app closes what is below
@property (nonatomic) BOOL isClosed;
@property (nonatomic) BOOL wasPresentedAgain;
- (void)present;
@end

static __weak UYEDownloadSheetPage *currentSheet;

static UIWindow *mainWindow(void) {
    UIApplication *application = [UIApplication sharedApplication];
    id<UIApplicationDelegate> delegate = application.delegate;
    UIWindow *window = [delegate respondsToSelector:@selector(window)] ? delegate.window : nil;
    if (window.rootViewController && window.windowScene) return window;
    for (UIScene *scene in application.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow && candidate.rootViewController) return candidate;
        }
    }
    return nil;
}

@implementation UYEDownloadSheetPage

#pragma mark - Presentation

- (void)present {
    BOOL isPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    self.modalPresentationStyle = isPad ? UIModalPresentationFormSheet : UIModalPresentationPageSheet;
    if (isPad) self.preferredContentSize = CGSizeMake(440, 620);
    UISheetPresentationController *sheet = self.sheetPresentationController;
    sheet.detents = @[[UISheetPresentationControllerDetent mediumDetent], [UISheetPresentationControllerDetent largeDetent]];
    sheet.prefersGrabberVisible = YES;
    sheet.prefersEdgeAttachedInCompactHeight = YES;
    sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = YES;
    self.presentationController.delegate = self;
    [UYETheme applyToController:self];
    [self presentWithAttempts:8];
}

static BOOL isMenuOfApp(UIViewController *controller) {
    NSString *name = NSStringFromClass([controller class]);
    return ![name hasPrefix:@"UYE"] && ([name containsString:@"Sheet"] || [name containsString:@"Menu"]);
}

// The menu that it was chosen in closes by itself, and would take the sheet with it
- (void)presentWithAttempts:(NSInteger)attempts {
    UIViewController *top = mainWindow().rootViewController;
    while (top.presentedViewController) {
        UIViewController *presented = top.presentedViewController;
        if (attempts > 0 && (presented.isBeingDismissed || isMenuOfApp(presented))) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMenuInterval * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self presentWithAttempts:attempts - 1];
            });
            return;
        }
        top = presented;
    }
    self.presentationTime = CACurrentMediaTime();
    [top presentViewController:self animated:YES completion:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.presentingViewController || self.isClosing) return;
        UYTDebugErr(@"[UYEDownloadSheet] Couldn't be shown on %@", [top class]);
        self.isClosed = YES;
    });
}

- (void)presentationControllerWillDismiss:(UIPresentationController *)presentationController {
    self.isClosing = YES;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.presentingViewController) return;
        if (!self.isClosing && !self.wasPresentedAgain && CACurrentMediaTime() - self.presentationTime < 1.5) {
            UYTDebugWarn(@"[UYEDownloadSheet] Was closed by the app, showing it again");
            self.wasPresentedAgain = YES;
            [self presentWithAttempts:8];
            return;
        }
        self.isClosed = YES;
    });
}

- (void)closeThen:(void (^)(void))completion {
    self.didChoose = YES;
    self.isClosing = YES;
    [self.presentingViewController dismissViewControllerAnimated:YES completion:completion];
}

- (void)close {
    [self closeThen:nil];
}

#pragma mark - Views

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UYEGlass.isEnabled ? [UIColor clearColor] : UYETheme.backgroundColor;
    if (UYEGlass.isEnabled) {
        // Behind it is the glass of the sheet, or nothing
        UIVisualEffectView *background = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        background.frame = self.view.bounds;
        background.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:background];
    }

    NSString *folder = [[NSUserDefaults standardUserDefaults] stringForKey:kLastFolder] ?: @"";
    self.folder = [UYEFolderPicker.folders containsObject:folder] ? folder : @"";

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStyleGrouped];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.sectionHeaderTopPadding = 0;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"row"];
    [self.view addSubview:self.tableView];
    [self setUpHeader];
    [self updateHeader];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(downloadsDidChange:) name:UYEDownloadsDidChange object:nil];
    [self resolve];
}

- (void)setUpHeader {
    self.coverView = [[UYECoverView alloc] init];
    self.coverView.placeholderIcon = @"film";
    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.titleLabel.textColor = UYETheme.textColor;
    self.titleLabel.numberOfLines = 2;
    self.authorLabel = [[UILabel alloc] init];
    self.authorLabel.font = [UIFont systemFontOfSize:13];
    self.authorLabel.textColor = UYETheme.secondaryTextColor;

    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.authorLabel]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 3;
    UIButton *closeButton = [UYEGlass buttonWithTitle:nil icon:@"xmark" size:12 isProminent:NO];
    closeButton.accessibilityLabel = LOC(@"UYE_PAGE_CANCEL");
    [closeButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.view.bounds), 104)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.coverView, labels, closeButton]];
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:stack];
    // The table can give the header no width at first
    NSLayoutConstraint *trailing = [stack.trailingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.trailingAnchor constant:-kMargin];
    trailing.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:header.topAnchor constant:26], // Below the grabber
        [stack.leadingAnchor constraintEqualToAnchor:header.safeAreaLayoutGuide.leadingAnchor constant:kMargin],
        trailing,
        [stack.heightAnchor constraintEqualToConstant:63],
        [self.coverView.widthAnchor constraintEqualToConstant:112],
        [self.coverView.heightAnchor constraintEqualToConstant:63],
        [closeButton.widthAnchor constraintEqualToConstant:32],
        [closeButton.heightAnchor constraintEqualToConstant:32]
    ]];
    self.tableView.tableHeaderView = header;
}

// The app has them in the user's language, which YouTube isn't asked for here
- (NSString *)shownTitle {
    return self.videoTitle.length > 0 ? self.videoTitle : self.info.title;
}

- (NSString *)shownAuthor {
    return self.author.length > 0 ? self.author : self.info.author;
}

- (void)updateHeader {
    NSString *title = [self shownTitle];
    NSString *author = [self shownAuthor];
    self.titleLabel.text = title.length > 0 ? title : LOC(@"UYE_SHEET_TITLE");
    self.authorLabel.text = author;
    self.authorLabel.hidden = author.length == 0;
    self.coverView.duration = self.info.duration;
    self.coverView.coverURL = self.info.thumbnailURL ?: [self defaultThumbnailURL];
}

- (NSURL *)defaultThumbnailURL {
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", self.videoID]];
}

#pragma mark - Qualities

- (void)resolve {
    self.errorText = nil;
    self.info = nil;
    if (UYEOfflineMode.isOffline) {
        self.errorText = UYEOfflineMode.isOn ? LOC(@"UYE_SHEET_OFFLINE_MODE") : LOC(@"UYE_PAGE_NO_CONNECTION");
        [self reload];
        return;
    }
    [self reload];

    __weak typeof(self) weakSelf = self;
    [UYEVideoResolver resolveVideoID:self.videoID isShort:self.isShort completion:^(UYEVideoInfo *info, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        BOOL hasOptions = info.videoOptions.count + info.audioOptions.count > 0;
        strongSelf.info = hasOptions ? info : nil;
        if (!hasOptions) strongSelf.errorText = error.localizedDescription ?: LOC(@"UYE_SHEET_FAILED");
        [strongSelf updateHeader];
        [strongSelf reload];
    }];
}

- (void)downloadsDidChange:(NSNotification *)notification {
    UYEDownload *download = notification.object;
    if (!download || [download.request.videoID isEqualToString:self.videoID]) [self reload];
}

- (void)reload {
    NSMutableArray<UYESheetSection *> *sections = [NSMutableArray array];
    void (^add)(NSString *, NSArray<UYESheetRow *> *) = ^(NSString *title, NSArray<UYESheetRow *> *rows) {
        if (rows.count == 0) return;
        UYESheetSection *section = [[UYESheetSection alloc] init];
        section.title = title;
        section.rows = rows;
        [sections addObject:section];
    };
    __weak typeof(self) weakSelf = self;

    add(nil, [self statusRows]);
    if (self.errorText) {
        UYESheetRow *message = [UYESheetRow rowWithTitle:self.errorText detail:nil icon:@"exclamationmark.triangle" handler:nil];
        message.color = [UIColor systemRedColor];
        UYESheetRow *retry = [UYESheetRow rowWithTitle:LOC(@"UYE_PAGE_RETRY") detail:nil icon:@"arrow.clockwise" handler:^{ [weakSelf resolve]; }];
        add(nil, @[message, retry]);
    } else if (!self.info) {
        UYESheetRow *loading = [UYESheetRow rowWithTitle:LOC(@"UYE_SHEET_LOADING") detail:nil icon:nil handler:nil];
        loading.isLoading = YES;
        add(nil, @[loading]);
    } else {
        NSInteger height = [[NSUserDefaults standardUserDefaults] integerForKey:kUYEDownloadHeight];
        UYEQualityOption *preferred = [self.info optionForKind:UYEMediaKindVideo maximumHeight:height];
        add(nil, @[[UYESheetRow rowWithTitle:LOC(@"UYE_SHEET_FOLDER") detail:[UYEOfflineLibrary displayNameOfFolder:self.folder] icon:@"folder" handler:^{ [weakSelf chooseFolder]; }]]);
        add(LOC(@"UYE_SHEET_VIDEO"), [self rowsForOptions:self.info.videoOptions preferred:preferred]);
        add(LOC(@"UYE_PAGE_AUDIO"), [self rowsForOptions:self.info.audioOptions preferred:nil]);
    }
    if (self.originalMenu) {
        add(nil, @[[UYESheetRow rowWithTitle:LOC(@"UYE_SHEET_UYOU_MENU") detail:nil icon:@"ellipsis.circle" handler:^{ [weakSelf showOriginalMenu]; }]]);
    }
    self.sections = sections;
    [self.tableView reloadData];
}

- (NSArray<UYESheetRow *> *)statusRows {
    NSMutableArray<UYESheetRow *> *rows = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *kind in @[@(UYEMediaKindVideo), @(UYEMediaKindAudio)]) {
        BOOL isVideo = kind.integerValue == UYEMediaKindVideo;
        UYEOfflineItem *item = [UYEOfflineLibrary itemForVideoID:self.videoID kind:kind.integerValue];
        if (item) {
            NSString *detail = [NSString stringWithFormat:@"%@ · %@", [UYEOfflineLibrary displayNameOfFolder:item.folder], UYEBytesText(item.size)];
            UYESheetRow *row = [UYESheetRow rowWithTitle:isVideo ? LOC(@"UYE_SHEET_VIDEO_SAVED") : LOC(@"UYE_SHEET_AUDIO_SAVED") detail:detail icon:@"play.circle.fill" handler:^{ [weakSelf playItem:item]; }];
            row.color = UYETheme.accentColor;
            [rows addObject:row];
        }
        UYEDownload *download = [[UYEDownloadManager sharedManager] downloadForVideoID:self.videoID kind:kind.integerValue];
        if (download) {
            NSString *title = isVideo ? LOC(@"UYE_SHEET_VIDEO_DOWNLOADING") : LOC(@"UYE_SHEET_AUDIO_DOWNLOADING");
            if (download.state == UYEDownloadStatePaused) title = LOC(@"UYE_PAGE_STATE_PAUSED");
            if (download.state == UYEDownloadStateFailed) title = LOC(@"UYE_PAGE_STATE_FAILED");
            [rows addObject:[UYESheetRow rowWithTitle:title detail:download.qualityLabel icon:@"arrow.down.circle.dotted" handler:nil]];
        }
    }
    return rows;
}

- (NSArray<UYESheetRow *> *)rowsForOptions:(NSArray<UYEQualityOption *> *)options preferred:(UYEQualityOption *)preferred {
    NSMutableArray<UYESheetRow *> *rows = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (UYEQualityOption *option in options) {
        NSMutableArray<NSString *> *details = [NSMutableArray array];
        if (option.codec.length > 0) [details addObject:option.codec];
        if (option.size > 0) [details addObject:UYEBytesText(option.size)];
        if (option.needsConversion) [details addObject:LOC(@"UYE_SHEET_NEEDS_CONVERSION")];
        UYESheetRow *row = [UYESheetRow rowWithTitle:option.label detail:[details componentsJoinedByString:@" · "] icon:option.kind == UYEMediaKindAudio ? @"waveform" : @"arrow.down.circle" handler:^{ [weakSelf chooseOption:option]; }];
        row.isPreferred = preferred && [option.optionID isEqualToString:preferred.optionID];
        [rows addObject:row];
    }
    return rows;
}

#pragma mark - Actions

- (void)chooseFolder {
    __weak typeof(self) weakSelf = self;
    [UYEFolderPicker presentFrom:self title:LOC(@"UYE_SHEET_FOLDER") currentFolder:self.folder completion:^(NSString *folder) {
        weakSelf.folder = folder;
        [[NSUserDefaults standardUserDefaults] setObject:folder forKey:kLastFolder];
        [weakSelf reload];
    }];
}

- (void)chooseOption:(UYEQualityOption *)option {
    if (!UYEOfflineMode.isOnCellular || IS_ENABLED(kUYECellularDownload)) {
        [self downloadOption:option allowsCellular:NO];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"UYE_SHEET_CELLULAR") message:nil preferredStyle:UIAlertControllerStyleAlert];
    if (option.size > 0) alert.message = UYEBytesText(option.size);
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_SHEET_CELLULAR_NOW") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self downloadOption:option allowsCellular:YES];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_SHEET_CELLULAR_WAIT") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self downloadOption:option allowsCellular:NO];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"UYE_PAGE_CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [UYETheme applyToController:alert];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)downloadOption:(UYEQualityOption *)option allowsCellular:(BOOL)allowsCellular {
    UYEDownloadRequest *request = [UYEDownloadRequest requestWithVideoID:self.videoID kind:option.kind];
    request.isShort = self.isShort;
    request.maximumHeight = option.height;
    request.optionID = option.optionID;
    request.folder = self.folder;
    request.source = UYEDownloadSourceManual;
    request.allowsCellular = allowsCellular;
    request.title = [self shownTitle];
    request.author = [self shownAuthor];
    request.thumbnailURL = self.info.thumbnailURL ?: [self defaultThumbnailURL];
    request.info = self.info;

    UYEDownloadManager *manager = [UYEDownloadManager sharedManager];
    UYEDownload *existing = [manager downloadForVideoID:self.videoID kind:option.kind];
    BOOL isRunning = existing.state == UYEDownloadStateDownloading || existing.state == UYEDownloadStateProcessing;
    BOOL isSame = existing && isRunning && [existing.request.optionID isEqualToString:option.optionID] && [existing.request.folder ?: @"" isEqualToString:self.folder];
    if (!isSame) {
        if (existing) [manager cancel:existing]; // The manager only keeps one of each kind
        [manager addRequest:request];
    }
    UYTDebugInfo(@"[UYEDownloadSheet] Chose %@ %@ for %@", option.label, option.codec, self.videoID);

    BOOL waits = UYEOfflineMode.isOnCellular && !allowsCellular && !IS_ENABLED(kUYECellularDownload);
    [self closeThen:^{
        UYEShowPageMessage(waits ? LOC(@"UYE_SHEET_WAITS") : LOC(@"UYE_SHEET_STARTED"));
    }];
}

- (void)playItem:(UYEOfflineItem *)item {
    UIViewController *controller = self.presentingViewController;
    [self closeThen:^{
        [[UYEOfflinePlayer sharedInstance] playItem:item inItems:@[item]];
        if (item.isVideo && controller) [UYEOfflinePlayerPage presentFrom:controller];
    }];
}

- (void)showOriginalMenu {
    [self closeThen:self.originalMenu];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.sections[section].rows.count;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return self.sections[section].title ? 34 : 6;
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    NSString *title = self.sections[section].title;
    if (!title) return nil;
    UIView *view = [[UIView alloc] init];
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = UYETheme.secondaryTextColor;
    label.accessibilityTraits = UIAccessibilityTraitHeader;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:view.safeAreaLayoutGuide.leadingAnchor constant:kMargin],
        [label.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:-4]
    ]];
    return view;
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section {
    return CGFLOAT_MIN;
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UYESheetRow *row = self.sections[indexPath.section].rows[indexPath.row];
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row" forIndexPath:indexPath];
    [UYEGlass styleCell:cell isHighlighted:row.isPreferred];

    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
    content.text = row.title;
    content.textProperties.color = row.color ?: UYETheme.textColor;
    content.textProperties.font = [UIFont preferredFontForTextStyle:row.isPreferred ? UIFontTextStyleHeadline : UIFontTextStyleBody];
    content.secondaryText = row.detail;
    content.secondaryTextProperties.color = UYETheme.secondaryTextColor;
    content.secondaryTextProperties.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    content.prefersSideBySideTextAndSecondaryText = YES;
    content.image = row.icon ? [UIImage systemImageNamed:row.icon] : nil;
    content.imageProperties.tintColor = row.color ?: (row.isPreferred ? UYETheme.accentColor : UYETheme.secondaryTextColor);
    content.imageProperties.reservedLayoutSize = CGSizeMake(28, 0);
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(12, 20, 12, 20);
    cell.contentConfiguration = content;

    UIActivityIndicatorView *spinner;
    if (row.isLoading) {
        spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [spinner startAnimating];
    }
    cell.accessoryView = spinner;
    cell.accessibilityTraits = row.handler ? UIAccessibilityTraitButton : UIAccessibilityTraitStaticText;
    if (row.isPreferred) cell.accessibilityTraits |= UIAccessibilityTraitSelected;
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    return self.sections[indexPath.section].rows[indexPath.row].handler != nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    void (^handler)(void) = self.sections[indexPath.section].rows[indexPath.row].handler;
    if (handler && !self.didChoose) handler();
}

@end

#pragma mark - UYEDownloadSheet

@implementation UYEDownloadSheet

+ (BOOL)presentForVideoID:(NSString *)videoID isShort:(BOOL)isShort title:(NSString *)title author:(NSString *)author fromView:(UIView *)view {
    return [self presentForVideoID:videoID isShort:isShort title:title author:author fromView:view originalMenu:nil];
}

+ (BOOL)presentForVideoID:(NSString *)videoID isShort:(BOOL)isShort title:(NSString *)title author:(NSString *)author fromView:(UIView *)view originalMenu:(void (^)(void))originalMenu {
    if (videoID.length == 0 || !mainWindow()) return NO;
    // The app can send the same command in several ways, and nothing else can be tapped while there is a sheet
    UYEDownloadSheetPage *current = currentSheet;
    BOOL isOpen = current.presentingViewController && !current.isClosing;
    if (current && !current.isClosed && (isOpen || [current.videoID isEqualToString:videoID])) return YES;

    UYEDownloadSheetPage *sheet = [[UYEDownloadSheetPage alloc] init];
    sheet.videoID = videoID;
    sheet.isShort = isShort;
    sheet.videoTitle = title;
    sheet.author = author;
    sheet.originalMenu = originalMenu;
    currentSheet = sheet;
    [sheet present];
    return YES;
}

@end
