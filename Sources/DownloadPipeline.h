
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// What a player response says about the video itself
@interface UYTVideoDetails : NSObject
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *author;
@property (nonatomic, copy, nullable) NSString *channelID;
@property (nonatomic, copy, nullable) NSString *thumbnailURL; // The largest one
@property (nonatomic, assign) NSTimeInterval duration;        // 0 if unknown
@property (nonatomic, assign) BOOL isLive;                    // Right now, or its recording isn't ready
@property (nonatomic, assign) BOOL isUpcoming;
@property (nonatomic, copy, nullable) NSString *playabilityStatus; // "OK", "LOGIN_REQUIRED", "UNPLAYABLE", "ERROR"...
@property (nonatomic, copy, nullable) NSString *playabilityReason; // In English
@property (nonatomic, assign) NSInteger clientIndex;          // The client that answered
@end

@interface UYTStreamFormat : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) NSInteger itag;
@property (nonatomic, copy) NSString *mimeType;
@property (nonatomic, assign) BOOL hasVideo;
@property (nonatomic, assign) BOOL hasAudio;
@property (nonatomic, assign) long long bitrate;
@property (nonatomic, copy) NSString *qualityLabel;
@property (nonatomic, assign) NSInteger containerRank; // cached
@property (nonatomic, assign) NSInteger codecRank;     // cached
@property (nonatomic, assign) BOOL isOriginalAudio;    // original-language track (not auto-dubbed)
@property (nonatomic, assign) BOOL isDRCAudio;         // loudness-compressed ("stable volume") variant
@property (nonatomic, assign) long long contentLength; // 0 if unknown
@property (nonatomic, copy, nullable) NSString *lastModified; // Changes if the video is encoded again
@property (nonatomic, assign) NSInteger width;         // 0 for audio
@property (nonatomic, assign) NSInteger height;        // 0 for audio
@property (nonatomic, assign) NSInteger fps;           // 0 for audio
@property (nonatomic, assign) BOOL isHDR;
@property (nonatomic, assign) NSTimeInterval duration; // 0 if unknown
@property (nonatomic, assign) BOOL isUpscaled;         // enlarged by YouTube ("super resolution")
@property (nonatomic, assign) BOOL isSegmented;        // the address only serves pieces, for example of a live stream
@property (nonatomic, assign) BOOL isProtected;        // DRM
@property (nonatomic, strong, nullable) UYTVideoDetails *videoDetails; // of the response it came in
@end

@interface UYTDownloadPipeline : NSObject
+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    isShorts:(BOOL)isShorts
                    progress:(void (^_Nullable)(double fractionComplete, unsigned long long bytesDownloaded))progress
                    completion:(void (^)(NSArray<UYTStreamFormat *> * _Nullable formats, NSError * _Nullable error))completion;
+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<UYTStreamFormat *> * _Nullable formats, NSError * _Nullable error))completion;
+ (nullable UYTStreamFormat *)bestMuxedFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestAudioFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats;
+ (nullable UYTStreamFormat *)bestVideoFormat:(NSArray<UYTStreamFormat *> * _Nullable)formats
                                qualityLabel:(nullable NSString *)qualityLabel;
// Like the ones above, but asks the clients that offer more than 1080p first, and also returns what the response
// says about the video. If all of them fail, these are the details with the most helpful reason.
+ (void)fetchFormatsAndDetailsForVideoID:(NSString *)videoID
                              completion:(void (^)(NSArray<UYTStreamFormat *> *formats, UYTVideoDetails * _Nullable details, NSError * _Nullable error))completion;
// The media host refused an address that this client returned, so ask others first for a while
+ (void)mediaHostRejectedClient:(NSInteger)clientIndex;
@end

void UYTDriveDownloadItemProgressForVideoID(NSString * _Nullable vid, double fractionComplete, unsigned long long bytesDownloaded);
void UYTWriteFinalDownloadProgress(id _Nullable item, NSString * _Nullable filePath);

void UYTStoreResolvedURLs(NSString * _Nullable vid, NSString * _Nullable muxedURL, NSString * _Nullable audioURL, NSString * _Nullable videoURL);
NSString * _Nullable UYTResolvedURLForVideo(NSString * _Nullable vid, BOOL audio);
NSString * _Nullable UYTResolvedVideoURL(NSString * _Nullable vid);
NSString * _Nullable UYTAudioOnlyURL(NSString * _Nullable vid);

void UYTMarkAudioOnly(NSString * _Nullable vid, BOOL audioOnly);
BOOL UYTIsAudioOnly(NSString * _Nullable vid);

void UYTRegisterRemoteURLForVideoID(NSString * _Nullable vid, NSString * _Nullable url);

void UYTRefreshResolvedURLsForVideo(NSString * _Nullable vid);

NS_ASSUME_NONNULL_END