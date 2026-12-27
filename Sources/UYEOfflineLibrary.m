#import "UYEOfflineLibrary.h"
#import <AVFoundation/AVFoundation.h>
#import <sys/stat.h>
#import "UYEOfflinePlayer.h"
#import "UYTLog.h"
#import "uYouPlus.h"

NSNotificationName const UYEOfflineLibraryDidChange = @"UYEOfflineLibraryDidChange";

static NSString *const kSortKey = @"uyeOfflineSort";
static NSString *const kPositionsKey = @"uyeOfflinePositions";
static const NSUInteger kMaximumDepth = 4; // Of folders in folders, which only the Files app can create
static const size_t kMaximumTitleBytes = 180; // A name can have 255, with the video ID and the extensions
static const NSUInteger kMaximumFolderLength = 60;
static const CGFloat kCoverWidth = 640;

// Titles and names come from the network, the user and the file system, which decomposes them. All paths are
// compared in this form.
static NSString *normalized(NSString *text) {
    return text.precomposedStringWithCanonicalMapping;
}

static BOOL isVideoExtension(NSString *extension) {
    return [@[@"mp4", @"m4v", @"mov"] containsObject:extension.lowercaseString];
}

static BOOL isMediaFile(NSString *name) {
    NSString *extension = name.pathExtension.lowercaseString;
    return isVideoExtension(extension) || [@[@"m4a", @"mp3", @"aac", @"wav", @"aif", @"aiff", @"flac", @"caf"] containsObject:extension];
}

// Next to "Title [videoID].mp4", with its whole name, so that the video and its audio have their own ones and
// pictures of the user are left alone
static NSString *coverName(NSString *name) {
    return [name stringByAppendingString:@".jpg"];
}

static NSString *metadataName(NSString *name) {
    return [name stringByAppendingString:@".json"];
}

static NSRange rangeOfVideoID(NSString *name) {
    static NSRegularExpression *expression;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        expression = [NSRegularExpression regularExpressionWithPattern:@"\\s*\\[([A-Za-z0-9_-]{11})\\](?: \\(\\d+\\))?$" options:0 error:nil];
    });
    NSTextCheckingResult *result = [expression firstMatchInString:name options:0 range:NSMakeRange(0, name.length)];
    return result ? [result rangeAtIndex:1] : NSMakeRange(NSNotFound, 0);
}

// Without what can't be in a file name, or would be shown as something else
static NSString *safeName(NSString *text) {
    // Half of a character pair can't be a file name, and raises an exception
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    text = [[NSString alloc] initWithData:data ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
    NSMutableString *name = [normalized(text) mutableCopy];
    for (NSString *character in @[@"/", @":", @"\\"]) {
        [name replaceOccurrencesOfString:character withString:@"-" options:NSLiteralSearch range:NSMakeRange(0, name.length)];
    }
    NSMutableCharacterSet *separators = [NSMutableCharacterSet controlCharacterSet];
    [separators formUnionWithCharacterSet:[NSCharacterSet illegalCharacterSet]];
    [separators formUnionWithCharacterSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Control characters as well, but they belong to emojis and words
    [separators removeCharactersInString:@"\u200c\u200d"];
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *word in [name componentsSeparatedByCharactersInSet:separators]) {
        if (word.length > 0) [words addObject:word];
    }
    NSString *result = [words componentsJoinedByString:@" "];
    while ([result hasPrefix:@"."]) result = [result substringFromIndex:1]; // Would be hidden
    return [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

static NSString *shortened(NSString *name, size_t maximumBytes) {
    if (name.length == 0) return name;
    while (strlen(name.fileSystemRepresentation) > maximumBytes) {
        NSRange last = [name rangeOfComposedCharacterSequenceAtIndex:name.length - 1];
        name = [name substringToIndex:last.location];
        if (name.length == 0) break;
    }
    return [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

// Atomic, and replaces the target
static BOOL replaceFile(NSURL *source, NSURL *target, NSError **error) {
    if (rename(source.fileSystemRepresentation, target.fileSystemRepresentation) == 0) return YES;
    int code = errno;
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
    return NO;
}

static NSURL *temporaryURL(NSString *extension) {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:extension]]];
}

// Without case, accents and the difference between traditional and simplified Chinese
static NSString *searchable(NSString *text) {
    text = text.precomposedStringWithCompatibilityMapping;
    text = [text stringByApplyingTransform:@"Hant-Hans" reverse:NO] ?: text;
    text = [text stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
    return text.precomposedStringWithCanonicalMapping;
}

#pragma mark - Metadata

@implementation UYEMediaMetadata

- (instancetype)init {
    self = [super init];
    if (self) _videoID = @"";
    return self;
}

- (NSDictionary<NSString *, id> *)dictionary {
    NSMutableDictionary<NSString *, id> *dictionary = [NSMutableDictionary dictionary];
    dictionary[@"videoID"] = self.videoID ?: @"";
    dictionary[@"kind"] = self.kind == UYEMediaKindAudio ? @"audio" : @"video";
    dictionary[@"title"] = self.title;
    dictionary[@"author"] = self.author;
    dictionary[@"channelID"] = self.channelID;
    if (isfinite(self.duration) && self.duration > 0) dictionary[@"duration"] = @(self.duration);
    if (self.width > 0) dictionary[@"width"] = @(self.width);
    if (self.height > 0) dictionary[@"height"] = @(self.height);
    if (self.fps > 0) dictionary[@"fps"] = @(self.fps);
    if (self.isShort) dictionary[@"isShort"] = @YES;
    return dictionary;
}

+ (instancetype)metadataWithDictionary:(NSDictionary *)dictionary {
    if (![dictionary isKindOfClass:[NSDictionary class]]) return nil;
    NSString *(^text)(NSString *) = ^NSString *(NSString *key) {
        id value = dictionary[key];
        return [value isKindOfClass:[NSString class]] ? value : nil;
    };
    double (^number)(NSString *) = ^double(NSString *key) {
        id value = dictionary[key];
        double result = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0;
        return isfinite(result) && result > 0 ? result : 0;
    };
    if (!text(@"videoID")) return nil;

    UYEMediaMetadata *metadata = [[self alloc] init];
    metadata.videoID = text(@"videoID");
    metadata.kind = [text(@"kind") isEqualToString:@"audio"] ? UYEMediaKindAudio : UYEMediaKindVideo;
    metadata.title = text(@"title");
    metadata.author = text(@"author");
    metadata.channelID = text(@"channelID");
    metadata.duration = number(@"duration");
    metadata.width = (NSInteger)number(@"width");
    metadata.height = (NSInteger)number(@"height");
    metadata.fps = (NSInteger)number(@"fps");
    metadata.isShort = number(@"isShort") > 0;
    return metadata;
}

@end

#pragma mark - Items

@interface UYEOfflineItem ()
@property (nonatomic, copy, readwrite) NSString *path;
@property (nonatomic, copy, readwrite) NSDate *date;
@property (nonatomic, readwrite) long long size;
@property (nonatomic, strong, readwrite) UYEMediaMetadata *metadata;
@property (nonatomic) BOOL hasMetadata; // A file, not only what the name says
@property (nonatomic) BOOL isChecked; // Its file was read because it has no metadata
@property (nonatomic, copy) NSString *signature; // Changes with its files
@property (nonatomic, copy) NSString *searchableText;
@end

// Guarded by UYEOfflineLibrary, like everything that is static in here
static NSMutableDictionary<NSString *, NSNumber *> *positions;

@implementation UYEOfflineItem

- (NSString *)title {
    if (self.metadata.title.length > 0) return self.metadata.title;
    NSString *name = self.path.lastPathComponent.stringByDeletingPathExtension;
    NSRange videoID = rangeOfVideoID(name);
    if (videoID.location == NSNotFound) return name;
    NSString *title = [[name substringToIndex:videoID.location - 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    return title.length > 0 ? title : name;
}

- (NSString *)author {
    return self.metadata.author ?: @"";
}

- (NSString *)folder {
    return self.path.stringByDeletingLastPathComponent;
}

- (BOOL)isVideo {
    return self.metadata.kind == UYEMediaKindVideo;
}

- (NSURL *)mediaURL {
    return [[UYEOfflineLibrary URLOfFolder:@""] URLByAppendingPathComponent:self.path isDirectory:NO];
}

- (NSURL *)coverURL {
    return [[UYEOfflineLibrary URLOfFolder:@""] URLByAppendingPathComponent:coverName(self.path) isDirectory:NO];
}

- (NSURL *)metadataURL {
    return [[UYEOfflineLibrary URLOfFolder:@""] URLByAppendingPathComponent:metadataName(self.path) isDirectory:NO];
}

- (UIImage *)loadCover {
    return [UIImage imageWithContentsOfFile:self.coverURL.path];
}

// Every word must be somewhere in the title or author
- (BOOL)matchesSearch:(NSString *)text {
    if (!self.searchableText) self.searchableText = searchable([NSString stringWithFormat:@"%@\n%@", self.title, self.author]);
    for (NSString *word in [searchable(text) componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if (word.length > 0 && ![self.searchableText containsString:word]) return NO;
    }
    return YES;
}

// Stays when it is moved, renamed or replaced
- (NSString *)positionKey {
    return self.metadata.videoID.length > 0 ? [NSString stringWithFormat:@"%@.%@", self.metadata.videoID, self.isVideo ? @"video" : @"audio"] : self.path;
}

static void loadPositions(void) {
    if (positions) return;
    positions = [NSMutableDictionary dictionary];
    [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kPositionsKey] enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        if ([value isKindOfClass:[NSNumber class]]) positions[key] = value;
    }];
}

static void setPosition(NSString *key, NSNumber *position) {
    @synchronized ([UYEOfflineLibrary class]) {
        loadPositions();
        if (position == positions[key] || [position isEqual:positions[key]]) return;
        positions[key] = position;
        [[NSUserDefaults standardUserDefaults] setObject:[positions copy] forKey:kPositionsKey];
    }
}

- (NSTimeInterval)lastPosition {
    @synchronized ([UYEOfflineLibrary class]) {
        loadPositions();
        return positions[self.positionKey].doubleValue;
    }
}

- (void)setLastPosition:(NSTimeInterval)lastPosition {
    BOOL hasPosition = isfinite(lastPosition) && lastPosition > 0;
    setPosition(self.positionKey, hasPosition ? @(round(lastPosition * 10) / 10) : nil);
}

@end

#pragma mark - Library

@interface UYELibraryFolder : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) long long modificationTime;
@property (nonatomic, copy) NSArray<UYEOfflineItem *> *items;
@property (nonatomic, copy) NSArray<NSString *> *subfolders;
@end

@implementation UYELibraryFolder
@end

static NSDictionary<NSString *, UYELibraryFolder *> *knownFolders;
// Made of them when they are needed
static NSDictionary<NSString *, UYEOfflineItem *> *itemsByPath;
static NSDictionary<NSString *, UYEOfflineItem *> *itemsByVideoID;
static NSMutableDictionary<NSString *, NSArray<UYEOfflineItem *> *> *sortedItems;

@implementation UYEOfflineLibrary

+ (void)initialize {
    if (self != [UYEOfflineLibrary class]) return;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(checkForChanges) name:UIApplicationDidBecomeActiveNotification object:nil];
}

+ (UYEOfflineSort)sort {
    NSInteger sort = [[NSUserDefaults standardUserDefaults] integerForKey:kSortKey];
    return sort >= UYEOfflineSortNewest && sort <= UYEOfflineSortAuthor ? sort : UYEOfflineSortNewest;
}

+ (void)setSort:(UYEOfflineSort)sort {
    if (sort == self.sort) return;
    [[NSUserDefaults standardUserDefaults] setInteger:sort forKey:kSortKey];
    [self notify];
}

+ (void)notify {
    if (NSThread.isMainThread) {
        [[NSNotificationCenter defaultCenter] postNotificationName:UYEOfflineLibraryDidChange object:nil];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self notify];
        });
    }
}

#pragma mark - Reading

+ (NSURL *)URLOfFolder:(NSString *)folder {
    static NSURL *libraryURL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
        libraryURL = [documentsURL URLByAppendingPathComponent:@"uYouEnhanced" isDirectory:YES];
    });
    return folder.length > 0 ? [libraryURL URLByAppendingPathComponent:folder isDirectory:YES] : libraryURL;
}

// Changes when something is added, removed or renamed in it. -1 if it isn't a folder.
static long long modificationTime(NSURL *url) {
    struct stat info;
    if (stat(url.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode)) return -1;
    return (long long)info.st_mtimespec.tv_sec * 1000000000 + info.st_mtimespec.tv_nsec;
}

// Reads only the folders that have changed. Everything below is called with the class locked.
+ (void)refresh {
    if ([self readChangedFolders]) {
        // That changes some of them again
        if ([self recoverMetadata]) [self readChangedFolders];
        [self checkUnknownItems];
    }
}

+ (BOOL)readChangedFolders {
    BOOL isChanged = NO;
    NSMutableDictionary<NSString *, UYELibraryFolder *> *folders = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithObject:@""];
    while (names.count > 0) {
        NSString *name = names.lastObject;
        [names removeLastObject];
        long long time = modificationTime([self URLOfFolder:name]); // Before it is read, so that no change is missed
        if (time < 0) continue;

        UYELibraryFolder *folder = knownFolders[name];
        if (!folder || folder.modificationTime != time) {
            UYELibraryFolder *newFolder = [self readFolder:name previous:folder];
            if (newFolder) {
                newFolder.modificationTime = time;
                folder = newFolder;
                isChanged = YES;
            } else if (!folder) {
                continue;
            }
        }
        folders[name] = folder;
        [names addObjectsFromArray:folder.subfolders];
    }

    if (!isChanged && folders.count == knownFolders.count) return NO;
    knownFolders = folders;
    itemsByPath = nil;
    itemsByVideoID = nil;
    sortedItems = [NSMutableDictionary dictionary];
    return YES;
}

+ (UYELibraryFolder *)readFolder:(NSString *)name previous:(UYELibraryFolder *)previous {
    NSError *error;
    NSArray<NSURLResourceKey> *keys = @[NSURLIsDirectoryKey, NSURLFileSizeKey, NSURLCreationDateKey, NSURLContentModificationDateKey];
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:[self URLOfFolder:name] includingPropertiesForKeys:keys options:NSDirectoryEnumerationSkipsHiddenFiles error:&error];
    if (!urls) {
        UYTDebugWarn(@"[UYELibrary] can't read a folder: %@", error.localizedDescription);
        return nil;
    }

    NSMutableArray<NSString *> *subfolders = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSDictionary<NSURLResourceKey, id> *> *files = [NSMutableDictionary dictionary];
    for (NSURL *url in urls) {
        NSDictionary<NSURLResourceKey, id> *values = [url resourceValuesForKeys:keys error:nil];
        NSString *fileName = normalized(url.lastPathComponent);
        if (!values || fileName.length == 0) continue;
        if (![values[NSURLIsDirectoryKey] boolValue]) {
            files[fileName] = values;
        } else if (name.pathComponents.count < kMaximumDepth) {
            [subfolders addObject:[name stringByAppendingPathComponent:fileName]];
        }
    }

    NSMutableDictionary<NSString *, UYEOfflineItem *> *previousItems = [NSMutableDictionary dictionary];
    for (UYEOfflineItem *item in previous.items) previousItems[item.path] = item;

    NSMutableArray<UYEOfflineItem *> *items = [NSMutableArray array];
    for (NSString *fileName in files) {
        if (!isMediaFile(fileName)) continue;
        NSDictionary<NSURLResourceKey, id> *media = files[fileName];
        NSDictionary<NSURLResourceKey, id> *cover = files[coverName(fileName)];
        NSDictionary<NSURLResourceKey, id> *json = files[metadataName(fileName)];
        NSString *path = [name stringByAppendingPathComponent:fileName];

        // Reading it again would take most of the time
        NSString *signature = [NSString stringWithFormat:@"%@ %f %@ %@ %f", media[NSURLFileSizeKey], [media[NSURLCreationDateKey] timeIntervalSince1970], cover[NSURLFileSizeKey], json[NSURLFileSizeKey], [json[NSURLContentModificationDateKey] timeIntervalSince1970]];
        UYEOfflineItem *item = previousItems[path];
        if (![item.signature isEqualToString:signature]) {
            item = [self itemWithPath:path hasMetadata:json != nil];
            item.signature = signature;
            item.date = media[NSURLCreationDateKey] ?: media[NSURLContentModificationDateKey] ?: [NSDate distantPast];
            item.size = [media[NSURLFileSizeKey] longLongValue] + [cover[NSURLFileSizeKey] longLongValue] + [json[NSURLFileSizeKey] longLongValue];
        }
        [items addObject:item];
    }

    UYELibraryFolder *folder = [[UYELibraryFolder alloc] init];
    folder.name = name;
    folder.items = items;
    folder.subfolders = subfolders;
    return folder;
}

+ (UYEOfflineItem *)itemWithPath:(NSString *)path hasMetadata:(BOOL)hasMetadata {
    UYEOfflineItem *item = [[UYEOfflineItem alloc] init];
    item.path = path;
    if (hasMetadata) {
        NSData *data = [NSData dataWithContentsOfURL:item.metadataURL];
        item.metadata = data ? [UYEMediaMetadata metadataWithDictionary:[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]] : nil;
        item.hasMetadata = item.metadata != nil;
    }
    if (!item.metadata) {
        // Added by the user, or it lost its metadata
        item.metadata = [[UYEMediaMetadata alloc] init];
        NSString *name = path.lastPathComponent.stringByDeletingPathExtension;
        NSRange videoID = rangeOfVideoID(name);
        if (videoID.location != NSNotFound) item.metadata.videoID = [name substringWithRange:videoID];
    }
    item.metadata.kind = isVideoExtension(path.pathExtension) ? UYEMediaKindVideo : UYEMediaKindAudio;
    return item;
}

// A video that is moved with the Files app leaves its cover and metadata where it was
+ (BOOL)recoverMetadata {
    BOOL isRecovered = NO;
    NSFileManager *manager = [NSFileManager defaultManager];
    for (UYELibraryFolder *folder in knownFolders.allValues) {
        for (UYEOfflineItem *item in folder.items) {
            if (item.hasMetadata || item.isChecked) continue;
            NSString *fileName = item.path.lastPathComponent;
            for (NSString *otherFolder in knownFolders) {
                if ([otherFolder isEqualToString:folder.name]) continue;
                NSURL *otherURL = [self URLOfFolder:otherFolder];
                NSURL *json = [otherURL URLByAppendingPathComponent:metadataName(fileName)];
                if (![manager fileExistsAtPath:json.path] || [manager fileExistsAtPath:[otherURL URLByAppendingPathComponent:fileName].path]) continue;
                replaceFile([otherURL URLByAppendingPathComponent:coverName(fileName)], item.coverURL, nil);
                if (replaceFile(json, item.metadataURL, nil)) isRecovered = YES;
                break;
            }
        }
    }
    return isRecovered;
}

// Files without metadata are listed anyway, their duration and size are only read once and saved with them
+ (void)checkUnknownItems {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("uye.library", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });

    NSMutableArray<UYEOfflineItem *> *items = [NSMutableArray array];
    for (UYELibraryFolder *folder in knownFolders.allValues) {
        for (UYEOfflineItem *item in folder.items) {
            if (item.hasMetadata || item.isChecked) continue;
            item.isChecked = YES;
            [items addObject:item];
        }
    }
    if (items.count == 0) return;
    UYTDebugInfo(@"[UYELibrary] %lu files without metadata", (unsigned long)items.count);

    dispatch_async(queue, ^{
        for (UYEOfflineItem *item in items) {
            @autoreleasepool {
                [self checkItem:item];
            }
        }
        [self notify];
    });
}

+ (void)checkItem:(UYEOfflineItem *)item {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:item.mediaURL options:nil];
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
    if (!isfinite(duration) || duration <= 0) return;

    UYEMediaMetadata *metadata = [UYEMediaMetadata metadataWithDictionary:item.metadata.dictionary];
    metadata.title = item.title;
    metadata.duration = duration;
    NSData *cover;
    AVAssetTrack *track = item.isVideo ? [asset tracksWithMediaType:AVMediaTypeVideo].firstObject : nil;
    if (track) {
        CGSize size = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
        metadata.width = (NSInteger)fabs(size.width);
        metadata.height = (NSInteger)fabs(size.height);
        metadata.fps = (NSInteger)lroundf(track.nominalFrameRate);
        if (![[NSFileManager defaultManager] fileExistsAtPath:item.coverURL.path]) {
            AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
            generator.appliesPreferredTrackTransform = YES;
            generator.maximumSize = CGSizeMake(kCoverWidth, kCoverWidth);
            CGImageRef image = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(MIN(duration / 10, 10), 600) actualTime:NULL error:nil];
            if (image) cover = UIImageJPEGRepresentation([UIImage imageWithCGImage:image], 0.8);
            CGImageRelease(image);
        }
    }

    @synchronized (self) {
        // It may be gone by now, or have been replaced by a download
        NSFileManager *manager = [NSFileManager defaultManager];
        if (![manager fileExistsAtPath:item.mediaURL.path] || [manager fileExistsAtPath:item.metadataURL.path]) return;
        [cover writeToURL:item.coverURL options:NSDataWritingAtomic error:nil];
        [self writeMetadata:metadata toURL:item.metadataURL error:nil];
    }
}

// Files that were added or removed with the Files app while this one was in the background
+ (void)checkForChanges {
    BOOL isChanged;
    @synchronized (self) {
        if (!knownFolders) return;
        NSDictionary *folders = knownFolders;
        [self refresh];
        isChanged = folders != knownFolders;
    }
    if (isChanged) [self notify];
}

+ (NSArray<UYEOfflineItem *> *)itemsInFolder:(NSString *)folder {
    @synchronized (self) {
        [self refresh];
        if (folder) folder = normalized(folder);
        UYEOfflineSort sort = self.sort;
        NSString *key = [NSString stringWithFormat:@"%ld %@", (long)sort, folder ? [@"/" stringByAppendingString:folder] : @""];
        NSArray<UYEOfflineItem *> *sorted = sortedItems[key];
        if (sorted) return sorted;

        NSMutableArray<UYEOfflineItem *> *items = [NSMutableArray array];
        if (folder) {
            [items addObjectsFromArray:knownFolders[folder].items ?: @[]];
        } else {
            for (UYELibraryFolder *knownFolder in knownFolders.allValues) [items addObjectsFromArray:knownFolder.items];
        }
        [items sortUsingComparator:^NSComparisonResult(UYEOfflineItem *a, UYEOfflineItem *b) {
            NSComparisonResult result = NSOrderedSame;
            if (sort == UYEOfflineSortNewest) result = [b.date compare:a.date];
            if (sort == UYEOfflineSortOldest) result = [a.date compare:b.date];
            if (sort == UYEOfflineSortAuthor) result = [a.author localizedStandardCompare:b.author];
            if (result == NSOrderedSame) result = [a.title localizedStandardCompare:b.title];
            return result == NSOrderedSame ? [a.path compare:b.path] : result;
        }];
        sorted = [items copy];
        sortedItems[key] = sorted;
        return sorted;
    }
}

static NSString *videoIDKey(NSString *videoID, UYEMediaKind kind) {
    return [NSString stringWithFormat:@"%@ %ld", videoID, (long)kind];
}

+ (UYEOfflineItem *)itemForVideoID:(NSString *)videoID kind:(UYEMediaKind)kind {
    if (videoID.length == 0) return nil;
    @synchronized (self) {
        [self refresh];
        if (!itemsByVideoID) {
            NSMutableDictionary<NSString *, UYEOfflineItem *> *items = [NSMutableDictionary dictionary];
            for (UYELibraryFolder *folder in knownFolders.allValues) {
                for (UYEOfflineItem *item in folder.items) {
                    if (item.metadata.videoID.length > 0) items[videoIDKey(item.metadata.videoID, item.metadata.kind)] = item;
                }
            }
            itemsByVideoID = items;
        }
        return itemsByVideoID[videoIDKey(videoID, kind)];
    }
}

+ (UYEOfflineItem *)itemForVideoID:(NSString *)videoID {
    return [self itemForVideoID:videoID kind:UYEMediaKindVideo] ?: [self itemForVideoID:videoID kind:UYEMediaKindAudio];
}

+ (UYEOfflineItem *)itemAtPath:(NSString *)path {
    if (path.length == 0) return nil;
    @synchronized (self) {
        [self refresh];
        if (!itemsByPath) {
            NSMutableDictionary<NSString *, UYEOfflineItem *> *items = [NSMutableDictionary dictionary];
            for (UYELibraryFolder *folder in knownFolders.allValues) {
                for (UYEOfflineItem *item in folder.items) items[item.path] = item;
            }
            itemsByPath = items;
        }
        return itemsByPath[normalized(path)];
    }
}

+ (NSString *)sizeOfItems:(NSArray<UYEOfflineItem *> *)items {
    long long size = 0;
    for (UYEOfflineItem *item in items) size += item.size;
    return [NSByteCountFormatter stringFromByteCount:size countStyle:NSByteCountFormatterCountStyleFile];
}

+ (NSString *)durationOfItems:(NSArray<UYEOfflineItem *> *)items {
    NSTimeInterval duration = 0;
    for (UYEOfflineItem *item in items) duration += item.metadata.duration;
    NSDateComponentsFormatter *formatter = [[NSDateComponentsFormatter alloc] init];
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleShort;
    formatter.allowedUnits = duration < 60 ? NSCalendarUnitSecond : NSCalendarUnitHour | NSCalendarUnitMinute;
    return [formatter stringFromTimeInterval:duration] ?: @"";
}

+ (long long)freeSpace {
    NSURL *home = [NSURL fileURLWithPath:NSHomeDirectory()];
    NSNumber *space;
    [home getResourceValue:&space forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (space.longLongValue > 0) return space.longLongValue;
    return [[[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:nil][NSFileSystemFreeSize] longLongValue];
}

#pragma mark - Folders

+ (NSArray<NSString *> *)folders {
    @synchronized (self) {
        [self refresh];
        NSMutableArray<NSString *> *folders = [knownFolders.allKeys mutableCopy] ?: [NSMutableArray array];
        [folders removeObject:@""];
        return [folders sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    }
}

+ (NSString *)displayNameOfFolder:(NSString *)folder {
    return folder.length > 0 ? folder : LOC(@"UYE_LIBRARY_DEFAULT_FOLDER");
}

+ (NSString *)validFolderName:(NSString *)name {
    name = safeName(name);
    if (name.length > kMaximumFolderLength) name = [name substringWithRange:[name rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, kMaximumFolderLength)]];
    name = shortened(name, kMaximumTitleBytes);
    return name.length > 0 ? name : nil;
}

+ (NSString *)existingFolder:(NSString *)name {
    if ([name localizedCaseInsensitiveCompare:LOC(@"UYE_LIBRARY_DEFAULT_FOLDER")] == NSOrderedSame) return @"";
    for (NSString *folder in [self folders]) {
        if ([name localizedCaseInsensitiveCompare:folder] == NSOrderedSame) return folder;
    }
    return nil;
}

+ (BOOL)createURLOfFolder:(NSString *)folder error:(NSError **)error {
    return [[NSFileManager defaultManager] createDirectoryAtURL:[self URLOfFolder:folder] withIntermediateDirectories:YES attributes:nil error:error];
}

+ (NSString *)createFolder:(NSString *)name {
    name = [self validFolderName:name];
    if (!name) return nil;

    @synchronized (self) {
        NSString *existing = [self existingFolder:name];
        if (existing) return existing;
        NSError *error;
        if (![self createURLOfFolder:name error:&error]) {
            UYTDebugWarn(@"[UYELibrary] can't create a folder: %@", error.localizedDescription);
            return nil;
        }
    }
    [self notify];
    return name;
}

+ (NSString *)renameFolder:(NSString *)folder to:(NSString *)name {
    name = [self validFolderName:name];
    folder = normalized(folder);
    if (!name || folder.length == 0) return nil;

    NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
    @synchronized (self) {
        name = [folder.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
        if ([name isEqualToString:folder]) return folder;

        // Only the case may be changed to something that exists
        NSString *existing = [self existingFolder:name];
        if (existing && ![existing isEqualToString:folder]) return nil;

        [self refresh];
        NSDictionary<NSString *, UYELibraryFolder *> *folders = knownFolders;
        NSError *error;
        if (![[NSFileManager defaultManager] moveItemAtURL:[self URLOfFolder:folder] toURL:[self URLOfFolder:name] error:&error]) {
            UYTDebugWarn(@"[UYELibrary] can't rename a folder: %@", error.localizedDescription);
            return nil;
        }
        for (NSString *key in folders) {
            if (![key isEqualToString:folder] && ![key hasPrefix:[folder stringByAppendingString:@"/"]]) continue;
            for (UYEOfflineItem *item in folders[key].items) {
                paths[item.path] = [name stringByAppendingPathComponent:[item.path substringFromIndex:folder.length + 1]];
            }
        }
        [self movePositions:paths];
    }
    [self didMovePaths:paths];
    return name;
}

+ (BOOL)deleteFolder:(NSString *)folder {
    folder = normalized(folder);
    if (folder.length == 0) return NO;
    if (![self moveItems:[self itemsInFolder:folder] toFolder:@""]) return NO;

    BOOL success = YES;
    @synchronized (self) {
        // Whatever the user has put into it stays, except for covers and metadata without a video
        NSFileManager *manager = [NSFileManager defaultManager];
        NSURL *url = [self URLOfFolder:folder];
        for (NSString *name in [manager contentsOfDirectoryAtPath:url.path error:nil]) {
            BOOL isOurs = [@[@"json", @"jpg"] containsObject:name.pathExtension] && isMediaFile(name.stringByDeletingPathExtension);
            if (!isOurs && ![name isEqualToString:@".DS_Store"]) success = NO;
        }
        NSError *error;
        if (success && ![manager removeItemAtURL:url error:&error]) {
            UYTDebugWarn(@"[UYELibrary] can't remove a folder: %@", error.localizedDescription);
            success = NO;
        }
    }
    [self notify];
    return success;
}

#pragma mark - Adding

+ (BOOL)writeMetadata:(UYEMediaMetadata *)metadata toURL:(NSURL *)url error:(NSError **)error {
    NSData *data = [NSJSONSerialization dataWithJSONObject:metadata.dictionary options:NSJSONWritingPrettyPrinted error:error];
    return [data writeToURL:url options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:error];
}

// The name of a file for that title. Never the one of another item, that would delete it.
+ (NSString *)freeNameForTitle:(NSString *)title videoID:(NSString *)videoID extension:(NSString *)extension inFolder:(NSString *)folder currentPath:(NSString *)currentPath {
    NSString *name = shortened(safeName(title), kMaximumTitleBytes);
    if (videoID.length > 0) name = [NSString stringWithFormat:@"%@ [%@]", name, safeName(videoID)];
    name = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (name.length == 0) name = @"Video";

    NSString *freeName = name;
    for (NSUInteger number = 2; ; number++) {
        NSString *path = [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", freeName, extension]];
        if ([path isEqualToString:currentPath] || ![[NSFileManager defaultManager] fileExistsAtPath:[[self URLOfFolder:@""] URLByAppendingPathComponent:path].path]) return path.lastPathComponent;
        freeName = [NSString stringWithFormat:@"%@ (%lu)", name, (unsigned long)number];
    }
}

+ (UYEOfflineItem *)addFileAtURL:(NSURL *)fileURL metadata:(UYEMediaMetadata *)metadata cover:(NSData *)cover folder:(NSString *)folder error:(NSError **)error {
    NSFileManager *manager = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![manager fileExistsAtPath:fileURL.path isDirectory:&isDirectory] || isDirectory) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError userInfo:nil];
        return nil;
    }

    // Everything that needs space or can fail comes first, only renaming is left in the library itself
    NSURL *newMetadata = temporaryURL(@"json");
    NSURL *newCover = cover.length > 0 ? temporaryURL(@"jpg") : nil;
    if (![self writeMetadata:metadata toURL:newMetadata error:error]) return nil;
    if (newCover && ![cover writeToURL:newCover options:NSDataWritingAtomic error:error]) {
        [manager removeItemAtURL:newMetadata error:nil];
        return nil;
    }
    // The date is when it was saved. It also has to be readable while the device is locked.
    NSDate *now = [NSDate date];
    [manager setAttributes:@{NSFileCreationDate: now, NSFileModificationDate: now, NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:fileURL.path error:nil];

    UYEOfflineItem *item;
    NSString *oldPath;
    @synchronized (self) {
        folder = normalized(folder ?: @"");
        UYEOfflineItem *oldItem = [self itemForVideoID:metadata.videoID kind:metadata.kind];
        oldPath = oldItem.path;

        NSString *extension = metadata.kind == UYEMediaKindAudio ? @"m4a" : @"mp4";
        NSString *name = [self freeNameForTitle:metadata.title ?: @"" videoID:metadata.videoID extension:extension inFolder:folder currentPath:oldPath];
        NSString *path = [folder stringByAppendingPathComponent:name];
        NSURL *root = [self URLOfFolder:@""];
        NSURL *coverURL = [root URLByAppendingPathComponent:coverName(path)];

        // From here on it is complete, or the old one is still there
        BOOL success = [self createURLOfFolder:folder error:error] && replaceFile(fileURL, [root URLByAppendingPathComponent:path], error);
        if (!success) {
            [manager removeItemAtURL:newMetadata error:nil];
            if (newCover) [manager removeItemAtURL:newCover error:nil];
            return nil;
        }
        NSError *renameError;
        if (!replaceFile(newMetadata, [root URLByAppendingPathComponent:metadataName(path)], &renameError)) UYTDebugWarn(@"[UYELibrary] can't save the metadata: %@", renameError.localizedDescription);
        if (newCover) {
            replaceFile(newCover, coverURL, nil);
        } else if (![path isEqualToString:oldPath]) {
            // The old cover of the same video is better than none
            if (!oldItem || !replaceFile(oldItem.coverURL, coverURL, nil)) [manager removeItemAtURL:coverURL error:nil];
        }

        if (oldItem && ![path isEqualToString:oldPath]) [self removeFilesOfItem:oldItem error:nil];
        item = [self itemAtPath:path];
        UYTDebugInfo(@"[UYELibrary] saved %@ (%@), %lld bytes%@", metadata.videoID, extension, item.size, oldItem ? @", replaced the old one" : @"");
    }

    // The player has the old file open if it is playing
    NSString *newPath = item.path;
    void (^finish)(void) = ^{
        if (oldPath && newPath) {
            [self didMovePaths:@{oldPath: newPath}];
        } else {
            [self notify];
        }
    };
    if (NSThread.isMainThread) {
        finish();
    } else {
        dispatch_async(dispatch_get_main_queue(), finish);
    }

    if (!item && error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
    return item;
}

#pragma mark - Changing

+ (void)didMovePaths:(NSDictionary<NSString *, NSString *> *)paths {
    if (paths.count > 0) [[UYEOfflinePlayer sharedInstance] didMovePaths:paths];
    [self notify];
}

// Those of files without a video ID
+ (void)movePositions:(NSDictionary<NSString *, NSString *> *)paths {
    loadPositions();
    for (NSString *path in paths) {
        NSNumber *position = positions[path];
        if (!position) continue;
        setPosition(path, nil);
        setPosition(paths[path], position);
    }
}

// The media first, without it the others mean nothing
+ (BOOL)removeFilesOfItem:(UYEOfflineItem *)item error:(NSError **)error {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSError *removeError;
    if (![manager removeItemAtURL:item.mediaURL error:&removeError] && [manager fileExistsAtPath:item.mediaURL.path]) {
        if (error) *error = removeError;
        return NO;
    }
    [manager removeItemAtURL:item.metadataURL error:nil];
    [manager removeItemAtURL:item.coverURL error:nil];
    return YES;
}

// Returns the new path, or nil if it failed. With the class locked.
+ (NSString *)moveItem:(UYEOfflineItem *)item toFolder:(NSString *)folder title:(NSString *)title {
    NSString *name = [self freeNameForTitle:title videoID:item.metadata.videoID extension:item.path.pathExtension inFolder:folder currentPath:item.path];
    NSString *path = [folder stringByAppendingPathComponent:name];
    if ([path isEqualToString:item.path]) return path;

    NSFileManager *manager = [NSFileManager defaultManager];
    NSURL *root = [self URLOfFolder:@""];
    NSError *error;
    if (![manager moveItemAtURL:item.mediaURL toURL:[root URLByAppendingPathComponent:path] error:&error]) {
        UYTDebugWarn(@"[UYELibrary] can't move an item: %@", error.localizedDescription);
        return nil;
    }
    // Leftover ones there would belong to something that is gone
    NSURL *coverURL = [root URLByAppendingPathComponent:coverName(path)];
    NSURL *metadataURL = [root URLByAppendingPathComponent:metadataName(path)];
    if (!replaceFile(item.coverURL, coverURL, nil)) [manager removeItemAtURL:coverURL error:nil];
    if (!replaceFile(item.metadataURL, metadataURL, nil)) [manager removeItemAtURL:metadataURL error:nil];
    return path;
}

+ (BOOL)moveItems:(NSArray<UYEOfflineItem *> *)items toFolder:(NSString *)folder {
    folder = normalized(folder);
    BOOL success = YES;
    NSMutableDictionary<NSString *, NSString *> *paths = [NSMutableDictionary dictionary];
    @synchronized (self) {
        if (![self createURLOfFolder:folder error:nil]) return NO;
        for (UYEOfflineItem *item in items) {
            if ([item.folder isEqualToString:folder]) continue;
            // Keeps the name of files that were added by the user
            NSString *name = item.path.lastPathComponent.stringByDeletingPathExtension;
            NSString *path = [self moveItem:item toFolder:folder title:item.metadata.videoID.length > 0 ? item.title : name];
            if (path) {
                paths[item.path] = path;
            } else {
                success = NO;
            }
        }
        [self movePositions:paths];
    }
    if (paths.count > 0) [self didMovePaths:paths];
    return success;
}

+ (BOOL)renameItem:(UYEOfflineItem *)item to:(NSString *)title {
    title = [[title componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] componentsJoinedByString:@" "];
    title = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (title.length == 0) return NO;
    if ([title isEqualToString:item.title]) return YES;

    NSString *path;
    @synchronized (self) {
        path = [self moveItem:item toFolder:item.folder title:title];
        if (!path) return NO;
        UYEMediaMetadata *metadata = [UYEMediaMetadata metadataWithDictionary:item.metadata.dictionary];
        metadata.title = title;
        NSError *error;
        if (![self writeMetadata:metadata toURL:[[self URLOfFolder:@""] URLByAppendingPathComponent:metadataName(path)] error:&error]) {
            UYTDebugWarn(@"[UYELibrary] can't save the new title: %@", error.localizedDescription);
        }
        [self movePositions:@{item.path: path}];
    }
    [self didMovePaths:@{item.path: path}];
    return YES;
}

+ (BOOL)removeItems:(NSArray<UYEOfflineItem *> *)items {
    BOOL success = YES;
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    @synchronized (self) {
        for (UYEOfflineItem *item in items) {
            NSError *error;
            if ([self removeFilesOfItem:item error:&error]) {
                setPosition(item.positionKey, nil);
                [paths addObject:item.path];
            } else {
                UYTDebugWarn(@"[UYELibrary] can't remove an item: %@", error.localizedDescription);
                success = NO;
            }
        }
    }
    if (paths.count > 0) {
        [[UYEOfflinePlayer sharedInstance] didRemovePaths:paths];
        [self notify];
    }
    return success;
}

@end
