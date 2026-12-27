#import "UYEDownloadCell.h"
#import "UYEGlass.h"
#import "UYEOfflineMode.h"
#import "UYEOfflinePlayer.h"
#import "uYouPlus.h"
#import <YouTubeHeader/GOOHUDManagerInternal.h>
#import <YouTubeHeader/YTHUDMessage.h>

static const CGFloat kCoverPixels = 400; // The width in which covers are kept
static const CGFloat kMargin = 16;

void UYEShowPageMessage(NSString *message) {
    Class messageClass = NSClassFromString(@"YTHUDMessage");
    Class managerClass = NSClassFromString(@"GOOHUDManagerInternal");
    if (![messageClass respondsToSelector:@selector(messageWithText:)] || ![managerClass respondsToSelector:@selector(sharedInstance)]) return;
    GOOHUDManagerInternal *manager = [managerClass sharedInstance];
    if ([manager respondsToSelector:@selector(showMessageMainThread:)]) [manager showMessageMainThread:[messageClass messageWithText:message]];
}

NSString *UYEBytesText(long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

static UIFont *scaledFont(CGFloat size, UIFontWeight weight) {
    return [[UIFontMetrics defaultMetrics] scaledFontForFont:[UIFont systemFontOfSize:size weight:weight] maximumPointSize:size * 1.5];
}

static UILabel *makeLabel(CGFloat size, UIFontWeight weight, UIColor *color, NSInteger lines) {
    UILabel *label = [[UILabel alloc] init];
    label.font = scaledFont(size, weight);
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    label.numberOfLines = lines;
    return label;
}

static UIButton *makeIconButton(NSString *icon) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold] forImageInState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = UYETheme.textColor;
    [button.widthAnchor constraintEqualToConstant:40].active = YES;
    [button.heightAnchor constraintEqualToConstant:44].active = YES;
    return button;
}

#pragma mark - Covers

static NSCache<NSURL *, UIImage *> *coverCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 200;
    });
    return cache;
}

static UIImage *coverFromData(NSData *data) {
    UIImage *image = data ? [UIImage imageWithData:data] : nil;
    CGFloat width = image.size.width, height = image.size.height;
    if (width <= 0 || height <= 0) return nil; // Drawing it with an invalid size crashes
    CGFloat scale = MIN(1, kCoverPixels / width);
    CGRect rect = CGRectMake(0, 0, MAX(1, round(width * scale)), MAX(1, round(height * scale)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:rect.size format:format] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:rect];
    }];
}

// The completion is called on the main thread
static void loadCover(NSURL *url, void (^completion)(UIImage *cover)) {
    static NSOperationQueue *queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = 3;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });

    void (^finish)(NSData *) = ^(NSData *data) {
        UIImage *cover = coverFromData(data);
        if (cover) [coverCache() setObject:cover forKey:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(cover);
        });
    };
    if (url.isFileURL) {
        [queue addOperationWithBlock:^{
            finish([NSData dataWithContentsOfURL:url]);
        }];
        return;
    }
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        finish(error ? nil : data);
    }] resume];
}

@interface UYECoverView ()
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UIView *durationView;
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *playedView;
@property (nonatomic, strong) UIView *playingView;
@property (nonatomic, strong) UYEPlayingIndicator *indicator;
@end

@implementation UYECoverView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = UYETheme.raisedColor;
    self.layer.cornerRadius = 8;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.clipsToBounds = YES;
    self.userInteractionEnabled = NO;

    self.iconView = [[UIImageView alloc] init];
    self.iconView.contentMode = UIViewContentModeCenter;
    self.iconView.tintColor = UYETheme.secondaryTextColor;
    self.imageView = [[UIImageView alloc] init];
    self.imageView.contentMode = UIViewContentModeScaleAspectFill;
    for (UIView *view in @[self.iconView, self.imageView]) {
        view.frame = self.bounds;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:view];
    }

    // On top of a picture, the same in both modes
    self.durationLabel = [[UILabel alloc] init];
    self.durationLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    self.durationLabel.textColor = [UIColor colorWithWhite:0.98 alpha:1.0];
    self.durationView = [[UIView alloc] init];
    self.durationView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.65];
    self.durationView.layer.cornerRadius = 4;
    [self.durationView addSubview:self.durationLabel];
    [self addSubview:self.durationView];

    self.trackView = [[UIView alloc] init];
    self.trackView.backgroundColor = [UIColor colorWithWhite:0.6 alpha:0.6];
    self.playedView = [[UIView alloc] init];
    self.playedView.backgroundColor = UYETheme.accentColor;
    [self.trackView addSubview:self.playedView];
    [self addSubview:self.trackView];
    self.trackView.hidden = YES;
    self.durationView.hidden = YES;
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds), height = CGRectGetHeight(self.bounds);
    self.trackView.frame = CGRectMake(0, height - 3, width, 3);
    self.playedView.frame = CGRectMake(0, 0, width * self.playedPart, 3);
    CGSize size = [self.durationLabel sizeThatFits:self.bounds.size];
    self.durationView.frame = CGRectMake(width - ceil(size.width) - 8 - 4, height - ceil(size.height) - 2 - 6, ceil(size.width) + 8, ceil(size.height) + 2);
    self.durationLabel.frame = CGRectInset(self.durationView.bounds, 4, 1);
}

- (void)setCoverURL:(NSURL *)coverURL {
    BOOL isSame = coverURL == _coverURL || [coverURL isEqual:_coverURL];
    if (isSame && (self.imageView.image || !coverURL)) return;
    _coverURL = [coverURL copy];
    self.imageView.image = coverURL ? [coverCache() objectForKey:coverURL] : nil;
    if (!coverURL || self.imageView.image) return;

    __weak typeof(self) weakSelf = self;
    loadCover(coverURL, ^(UIImage *cover) {
        if ([weakSelf.coverURL isEqual:coverURL]) weakSelf.imageView.image = cover;
    });
}

- (void)setPlaceholderIcon:(NSString *)placeholderIcon {
    _placeholderIcon = [placeholderIcon copy];
    UIImageSymbolConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular];
    self.iconView.image = placeholderIcon ? [UIImage systemImageNamed:placeholderIcon withConfiguration:configuration] : nil;
}

- (void)setDuration:(NSTimeInterval)duration {
    _duration = duration;
    long seconds = lround(MIN(MAX(duration, 0), 360000));
    self.durationLabel.text = seconds >= 3600
        ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", seconds / 3600, seconds / 60 % 60, seconds % 60]
        : [NSString stringWithFormat:@"%ld:%02ld", seconds / 60, seconds % 60];
    self.durationView.hidden = seconds == 0;
    [self setNeedsLayout];
}

- (void)setPlayedPart:(double)playedPart {
    _playedPart = MIN(MAX(playedPart, 0), 1);
    self.trackView.hidden = _playedPart <= 0;
    [self setNeedsLayout];
}

- (void)showPlaying:(BOOL)isPlaying isCurrent:(BOOL)isCurrent {
    if (isCurrent && !self.playingView) {
        self.playingView = [[UIView alloc] initWithFrame:self.bounds];
        self.playingView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.playingView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.5];
        self.indicator = [[UYEPlayingIndicator alloc] init];
        self.indicator.tintColor = [UIColor colorWithWhite:0.98 alpha:1.0]; // The accent color can be as dark as the view behind it
        self.indicator.translatesAutoresizingMaskIntoConstraints = NO;
        [self.playingView addSubview:self.indicator];
        [self insertSubview:self.playingView aboveSubview:self.imageView];
        [NSLayoutConstraint activateConstraints:@[
            [self.indicator.centerXAnchor constraintEqualToAnchor:self.playingView.centerXAnchor],
            [self.indicator.centerYAnchor constraintEqualToAnchor:self.playingView.centerYAnchor],
            [self.indicator.widthAnchor constraintEqualToConstant:22],
            [self.indicator.heightAnchor constraintEqualToConstant:22]
        ]];
    }
    self.playingView.hidden = !isCurrent;
    self.indicator.isAnimating = isCurrent && isPlaying;
}

@end

#pragma mark - Downloads

@interface UYEDownloadCell ()
@property (nonatomic, strong) UYECoverView *coverView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *speedLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIButton *mainButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, copy) NSString *mainIcon;
@end

@implementation UYEDownloadCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    [UYEGlass styleCell:self isHighlighted:NO];

    self.coverView = [[UYECoverView alloc] init];
    self.titleLabel = makeLabel(15, UIFontWeightMedium, UYETheme.textColor, 2);
    self.statusLabel = makeLabel(12, UIFontWeightRegular, UYETheme.secondaryTextColor, 1);
    self.speedLabel = makeLabel(12, UIFontWeightRegular, UYETheme.secondaryTextColor, 1);
    for (UILabel *label in @[self.statusLabel, self.speedLabel]) {
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.8;
    }
    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.progressTintColor = UYETheme.accentColor;
    self.progressView.trackTintColor = UYETheme.separatorColor;

    self.mainButton = makeIconButton(@"pause.fill");
    [self.mainButton addTarget:self action:@selector(tapMain) forControlEvents:UIControlEventTouchUpInside];
    self.cancelButton = makeIconButton(@"xmark");
    self.cancelButton.accessibilityLabel = LOC(@"UYE_PAGE_CANCEL_DOWNLOAD");
    [self.cancelButton addTarget:self action:@selector(tapCancel) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.statusLabel, self.speedLabel, self.progressView]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 3;
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.mainButton, self.cancelButton]];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.coverView, texts, buttons]];
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:stack];

    NSLayoutConstraint *bottom = [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8];
    bottom.priority = UILayoutPriorityRequired - 1; // The table's own height wins while it is measured
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:8],
        bottom,
        [stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:kMargin],
        [stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8],
        [self.coverView.widthAnchor constraintEqualToConstant:96],
        [self.coverView.heightAnchor constraintEqualToConstant:54]
    ]];
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.didTapMain = nil;
    self.didTapCancel = nil;
}

- (void)tapMain {
    if (self.didTapMain) self.didTapMain();
}

- (void)tapCancel {
    if (self.didTapCancel) self.didTapCancel();
}

- (void)setMainIcon:(NSString *)icon label:(NSString *)label {
    self.mainButton.accessibilityLabel = label;
    if ([icon isEqualToString:self.mainIcon]) return;
    self.mainIcon = icon;
    [self.mainButton setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
}

static NSString *remainingTime(UYEDownload *download) {
    if (download.bytesPerSecond < 1 || download.expectedBytes <= download.receivedBytes) return nil;
    NSTimeInterval seconds = (download.expectedBytes - download.receivedBytes) / download.bytesPerSecond;
    if (seconds > 24 * 60 * 60) return nil;
    static NSDateComponentsFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateComponentsFormatter alloc] init];
        formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
        formatter.allowedUnits = NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond;
        formatter.maximumUnitCount = 2;
    });
    NSString *text = [formatter stringFromTimeInterval:MAX(1, ceil(seconds))];
    return text ? [NSString stringWithFormat:LOC(@"UYE_PAGE_TIME_LEFT"), text] : nil;
}

static NSString *statusOf(UYEDownload *download) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (download.request.kind == UYEMediaKindAudio) [parts addObject:LOC(@"UYE_PAGE_AUDIO")];
    if (download.qualityLabel.length > 0) [parts addObject:download.qualityLabel];

    NSString *bytes;
    if (download.expectedBytes > 0) {
        bytes = [NSString stringWithFormat:LOC(@"UYE_PAGE_BYTES_OF"), UYEBytesText(download.receivedBytes), UYEBytesText(download.expectedBytes)];
    } else if (download.receivedBytes > 0) {
        bytes = UYEBytesText(download.receivedBytes);
    }

    switch (download.state) {
        case UYEDownloadStateQueued:
            [parts addObject:LOC(@"UYE_PAGE_STATE_QUEUED")];
            break;
        case UYEDownloadStateWaitingForNetwork:
            if (UYEOfflineMode.isOn) {
                [parts addObject:LOC(@"UYE_PAGE_STATE_OFFLINE_MODE")];
            } else {
                [parts addObject:UYEOfflineMode.isConnected ? LOC(@"UYE_PAGE_STATE_WIFI") : LOC(@"UYE_PAGE_STATE_NETWORK")];
            }
            break;
        case UYEDownloadStateResolving:
            [parts addObject:LOC(@"UYE_PAGE_STATE_PREPARING")];
            break;
        case UYEDownloadStateDownloading:
            if (bytes) [parts addObject:bytes];
            break;
        case UYEDownloadStateProcessing:
            [parts addObject:[NSString stringWithFormat:LOC(@"UYE_PAGE_STATE_PROCESSING"), (long)(download.progress * 100)]];
            break;
        case UYEDownloadStatePaused:
            [parts addObject:LOC(@"UYE_PAGE_STATE_PAUSED")];
            if (bytes) [parts addObject:bytes];
            break;
        case UYEDownloadStateFailed:
            return download.error.localizedDescription ?: LOC(@"UYE_PAGE_STATE_FAILED");
        case UYEDownloadStateFinished:
            [parts addObject:LOC(@"UYE_PAGE_DONE")];
            break;
    }
    return [parts componentsJoinedByString:@" · "];
}

static NSString *speedOf(UYEDownload *download) {
    if (download.bytesPerSecond < 1) return @" "; // Keeps the height
    NSString *speed = [UYEBytesText((long long)download.bytesPerSecond) stringByAppendingString:@"/s"];
    NSString *time = remainingTime(download);
    return time ? [NSString stringWithFormat:@"%@ · %@", speed, time] : speed;
}

- (void)showDownload:(UYEDownload *)download {
    self.coverView.placeholderIcon = download.request.kind == UYEMediaKindAudio ? @"waveform" : @"film";
    self.coverView.coverURL = download.thumbnailURL;
    self.titleLabel.text = download.title;
    self.statusLabel.text = statusOf(download);
    self.statusLabel.numberOfLines = download.state == UYEDownloadStateFailed ? 4 : 1;
    self.statusLabel.textColor = download.state == UYEDownloadStateFailed ? [UIColor systemRedColor] : UYETheme.secondaryTextColor;
    self.speedLabel.hidden = download.state != UYEDownloadStateDownloading;
    self.speedLabel.text = speedOf(download);
    self.progressView.hidden = download.state == UYEDownloadStateFailed;
    self.progressView.progress = MIN(MAX(download.progress, 0), 1);

    if (download.state == UYEDownloadStateFailed) {
        [self setMainIcon:@"arrow.clockwise" label:LOC(@"UYE_PAGE_RETRY")];
    } else if (download.state == UYEDownloadStatePaused) {
        [self setMainIcon:@"play.fill" label:LOC(@"UYE_PAGE_RESUME")];
    } else {
        [self setMainIcon:@"pause.fill" label:LOC(@"UYE_PAGE_PAUSE")];
    }
    self.mainButton.hidden = self.cancelButton.hidden = NO;
    self.mainButton.enabled = download.state != UYEDownloadStateProcessing && download.state != UYEDownloadStateFinished;
    self.accessoryType = UITableViewCellAccessoryNone;
}

- (void)showPlaylistWithTitle:(NSString *)title status:(NSString *)status progress:(float)progress {
    self.coverView.placeholderIcon = @"square.stack.3d.down.right";
    self.coverView.coverURL = nil;
    self.titleLabel.text = title ?: LOC(@"UYE_PAGE_PLAYLIST");
    self.statusLabel.text = status;
    self.statusLabel.numberOfLines = 1;
    self.speedLabel.hidden = YES;
    self.statusLabel.textColor = UYETheme.secondaryTextColor;
    self.progressView.hidden = NO;
    self.progressView.progress = progress;
    self.mainButton.hidden = self.cancelButton.hidden = YES;
    self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
}

@end

#pragma mark - Saved items

@interface UYEOfflineItemCell ()
@property (nonatomic, strong) UYECoverView *coverView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *authorLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@end

@implementation UYEOfflineItemCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.coverView = [[UYECoverView alloc] init];
    self.titleLabel = makeLabel(15, UIFontWeightMedium, UYETheme.textColor, 2);
    self.authorLabel = makeLabel(13, UIFontWeightRegular, UYETheme.secondaryTextColor, 1);
    self.detailLabel = makeLabel(12, UIFontWeightRegular, UYETheme.secondaryTextColor, 1);
    self.detailLabel.lineBreakMode = NSLineBreakByTruncatingMiddle; // Keeps the size visible

    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[self.titleLabel, self.authorLabel, self.detailLabel]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 2;
    [texts setCustomSpacing:4 afterView:self.titleLabel];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.coverView, texts]];
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:stack];

    NSLayoutConstraint *bottom = [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-7];
    bottom.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:7],
        bottom,
        [stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:kMargin],
        [stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-kMargin],
        [self.coverView.widthAnchor constraintEqualToConstant:128],
        [self.coverView.heightAnchor constraintEqualToConstant:72]
    ]];
    return self;
}

static NSString *qualityOf(UYEOfflineItem *item) {
    UYEMediaMetadata *metadata = item.metadata;
    if (!item.isVideo) return LOC(@"UYE_PAGE_AUDIO");
    // YouTube names vertical videos after their width
    NSInteger height = metadata.width > 0 ? MIN(metadata.width, metadata.height) : metadata.height;
    if (height <= 0) return nil;
    return [NSString stringWithFormat:metadata.fps > 30 ? @"%ldp%ld" : @"%ldp", (long)height, (long)metadata.fps];
}

- (void)showItem:(UYEOfflineItem *)item withFolder:(BOOL)showsFolder {
    UYEOfflinePlayer *player = [UYEOfflinePlayer sharedInstance];
    BOOL isCurrent = player.isActive && [player.currentItem.path isEqualToString:item.path];

    self.coverView.placeholderIcon = item.isVideo ? @"film" : @"waveform";
    self.coverView.coverURL = item.coverURL;
    self.coverView.duration = item.metadata.duration;
    self.coverView.playedPart = item.metadata.duration > 0 ? item.lastPosition / item.metadata.duration : 0;
    [self.coverView showPlaying:player.isPlaying isCurrent:isCurrent];

    self.titleLabel.text = item.title;
    self.authorLabel.text = item.author;
    self.authorLabel.hidden = item.author.length == 0;

    NSMutableArray<NSString *> *details = [NSMutableArray array];
    NSString *quality = qualityOf(item);
    if (quality) [details addObject:quality];
    if (showsFolder && item.folder.length > 0) [details addObject:[UYEOfflineLibrary displayNameOfFolder:item.folder]];
    [details addObject:UYEBytesText(item.size)];
    self.detailLabel.text = [details componentsJoinedByString:@" · "];
    [UYEGlass styleCell:self isHighlighted:isCurrent];
}

@end

#pragma mark - Header of the downloads

@implementation UYEDownloadsHeader

- (instancetype)initWithReuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithReuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.backgroundConfiguration = [UIBackgroundConfiguration clearConfiguration];

    _titleLabel = makeLabel(17, UIFontWeightBold, UYETheme.textColor, 1);
    _mainButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _mainButton.titleLabel.font = scaledFont(14, UIFontWeightSemibold);
    _mainButton.tintColor = UYETheme.accentColor;
    [_mainButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_mainButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _moreButton = makeIconButton(@"ellipsis");
    _moreButton.accessibilityLabel = LOC(@"UYE_PAGE_MORE");
    _moreButton.showsMenuAsPrimaryAction = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _mainButton, _moreButton]];
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 4;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:stack];
    NSLayoutConstraint *trailing = [stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8];
    trailing.priority = UILayoutPriorityRequired - 1; // The table gives it no width at first
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:kMargin],
        trailing
    ]];
    return self;
}

@end
