#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, UYEMediaKind) {
    UYEMediaKindVideo, // .mp4
    UYEMediaKindAudio  // .m4a
};

typedef NS_ENUM(NSInteger, UYEOfflineSort) {
    UYEOfflineSortNewest,
    UYEOfflineSortOldest,
    UYEOfflineSortTitle,
    UYEOfflineSortAuthor
};

// What is known about a video when it is saved. Kept next to its file.
@interface UYEMediaMetadata : NSObject
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic) UYEMediaKind kind;
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *author;
@property (nonatomic, copy, nullable) NSString *channelID;
@property (nonatomic) NSTimeInterval duration; // 0 if unknown
@property (nonatomic) NSInteger width;  // 0 for audio
@property (nonatomic) NSInteger height; // 0 for audio
@property (nonatomic) NSInteger fps;    // 0 for audio
@property (nonatomic) BOOL isShort;
- (NSDictionary<NSString *, id> *)dictionary;
+ (nullable instancetype)metadataWithDictionary:(nullable NSDictionary *)dictionary;
@end

// A saved video or its audio
@interface UYEOfflineItem : NSObject
@property (nonatomic, copy, readonly) NSString *path; // Relative to the library, "Folder/Title [videoID].mp4"
@property (nonatomic, copy, readonly) NSDate *date;   // When it was saved
@property (nonatomic, readonly) long long size;       // With its cover and metadata
@property (nonatomic, strong, readonly) UYEMediaMetadata *metadata;
@property (nonatomic, readonly) NSString *title;
@property (nonatomic, readonly) NSString *author;     // Empty if unknown
@property (nonatomic, readonly) NSString *folder;     // Empty for the default folder
@property (nonatomic, readonly) BOOL isVideo;
@property (nonatomic, readonly) NSURL *mediaURL;
@property (nonatomic, readonly) NSURL *coverURL;
@property (nonatomic) NSTimeInterval lastPosition;    // Where it was stopped, saved. 0 if it was finished
- (nullable UIImage *)loadCover; // Reads the file
- (BOOL)matchesSearch:(NSString *)text;
@end

// On the main thread, after anything in the library changed
extern NSNotificationName const UYEOfflineLibraryDidChange;

// The files in Documents/uYouEnhanced. Items directly in it belong to the default folder, whose name is
// an empty string, and its subdirectories are the other folders. Main thread only, unless noted.
@interface UYEOfflineLibrary : NSObject
@property (class, nonatomic) UYEOfflineSort sort;

// Sorted, nil for the items of all folders
+ (NSArray<UYEOfflineItem *> *)itemsInFolder:(nullable NSString *)folder;
+ (nullable UYEOfflineItem *)itemForVideoID:(NSString *)videoID kind:(UYEMediaKind)kind;
+ (nullable UYEOfflineItem *)itemForVideoID:(NSString *)videoID; // A video rather than its audio
+ (nullable UYEOfflineItem *)itemAtPath:(NSString *)path;

+ (NSString *)sizeOfItems:(NSArray<UYEOfflineItem *> *)items;     // "12.3 MB"
+ (NSString *)durationOfItems:(NSArray<UYEOfflineItem *> *)items; // "1 hr, 5 min"
+ (long long)freeSpace; // For important files, any thread

// Without the default folder
+ (NSArray<NSString *> *)folders;
+ (NSString *)displayNameOfFolder:(NSString *)folder;
+ (NSURL *)URLOfFolder:(NSString *)folder;
// Returns the existing folder if there is one with that name, or nil if the name can't be used.
// Characters that aren't allowed are replaced.
+ (nullable NSString *)createFolder:(NSString *)name;
+ (nullable NSString *)renameFolder:(NSString *)folder to:(NSString *)name; // The new name, or nil
+ (BOOL)deleteFolder:(NSString *)folder; // Its items are moved to the default folder. NO if something had to stay.

// Moves a finished file into the library, replacing the same video of the same kind. Any thread.
+ (nullable UYEOfflineItem *)addFileAtURL:(NSURL *)fileURL
                                 metadata:(UYEMediaMetadata *)metadata
                                    cover:(nullable NSData *)cover // JPEG
                                   folder:(nullable NSString *)folder
                                    error:(NSError **)error;

// These also tell the player. Return NO if some file couldn't be changed.
+ (BOOL)moveItems:(NSArray<UYEOfflineItem *> *)items toFolder:(NSString *)folder;
+ (BOOL)renameItem:(UYEOfflineItem *)item to:(NSString *)title;
+ (BOOL)removeItems:(NSArray<UYEOfflineItem *> *)items;
@end

NS_ASSUME_NONNULL_END
