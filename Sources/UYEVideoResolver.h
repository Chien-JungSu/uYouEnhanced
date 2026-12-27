#import <Foundation/Foundation.h>
#import "DownloadPipeline.h"
#import "UYEOfflineLibrary.h"

NS_ASSUME_NONNULL_BEGIN

// All with a message for the user. Errors of the connection keep NSURLErrorDomain.
extern NSErrorDomain const UYEErrorDomain;

typedef NS_ENUM(NSInteger, UYEErrorCode) {
    UYEErrorUnavailable = 1, // Deleted, or doesn't exist
    UYEErrorPrivate,
    UYEErrorSignIn,          // Also for members or buyers only
    UYEErrorAge,
    UYEErrorRegion,
    UYEErrorLive,            // Or its recording isn't ready
    UYEErrorUpcoming,
    UYEErrorRefused,         // YouTube blocks this connection or client, may work later
    UYEErrorNoFormats,       // Nothing that can be saved on this device
    UYEErrorNoSpace,
    UYEErrorTransfer,
    UYEErrorProcessing,      // Merging, converting or saving
    UYEErrorConnection       // Also with an underlying error
};

NSError *UYEMakeError(UYEErrorCode code, NSString *message, NSError * _Nullable underlyingError);

// One row of the quality sheet
@interface UYEQualityOption : NSObject
@property (nonatomic, copy, readonly) NSString *optionID; // Stable for a video, survives resolving it again
@property (nonatomic, readonly) UYEMediaKind kind;
@property (nonatomic, readonly) NSInteger height; // 0 for audio
@property (nonatomic, readonly) NSInteger fps;    // 0 for audio
@property (nonatomic, readonly) BOOL isHDR;
@property (nonatomic, copy, readonly) NSString *label;       // "1080p60", "2160p HDR", "128 kbps"
@property (nonatomic, copy, readonly) NSString *codec;       // "H.264", "AV1", "VP9", "AAC", "Opus"
@property (nonatomic, readonly) long long size;              // Of all streams, 0 if unknown
@property (nonatomic, readonly) BOOL needsConversion;        // This device can't play it as it is, which takes a while
@property (nonatomic, readonly) BOOL needsVideoConversion;   // Because of the picture, not only the sound
@property (nonatomic, readonly) BOOL needsAudioConversion;
@property (nonatomic, strong, readonly, nullable) UYTStreamFormat *videoFormat;
@property (nonatomic, strong, readonly, nullable) UYTStreamFormat *audioFormat; // nil if videoFormat has sound
@end

@interface UYEVideoInfo : NSObject
@property (nonatomic, copy, readonly) NSString *videoID;
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly, nullable) NSString *author;
@property (nonatomic, copy, readonly, nullable) NSString *channelID;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, copy, readonly, nullable) NSURL *thumbnailURL;
@property (nonatomic, copy, readonly) NSDate *date; // When it was resolved, the addresses expire
@property (nonatomic, copy, readonly) NSArray<UYEQualityOption *> *videoOptions; // Best first, one per height, fps and HDR
@property (nonatomic, copy, readonly) NSArray<UYEQualityOption *> *audioOptions; // Best first
- (nullable UYEQualityOption *)optionWithID:(nullable NSString *)optionID;
// The best one up to that height that doesn't need to be converted, else the closest
- (nullable UYEQualityOption *)optionForKind:(UYEMediaKind)kind maximumHeight:(NSInteger)height;
@end

@interface UYEVideoResolver : NSObject
// Any thread, the completion is called on the main thread. The error has a message for the user. Live
// streams fail.
+ (void)resolveVideoID:(NSString *)videoID
               isShort:(BOOL)isShort
            completion:(void (^)(UYEVideoInfo * _Nullable info, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
