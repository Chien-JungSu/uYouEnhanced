#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Puts the downloaded streams of a video into one file that this device can play. Main thread only, unless noted.
@interface UYEMediaMerger : NSObject
@property (nonatomic, copy, nullable) NSURL *videoURL; // Can have sound itself
@property (nonatomic, copy, nullable) NSURL *audioURL;
@property (nonatomic, copy) NSURL *outputURL;          // .mp4 or .m4a
@property (nonatomic) NSTimeInterval duration;         // 0 if unknown
@property (nonatomic) BOOL convertsVideo;
@property (nonatomic) BOOL convertsAudio;
@property (nonatomic) BOOL isHDR;
@property (nonatomic) NSInteger fps;
@property (atomic, readonly) BOOL isWaitingForForeground; // iOS doesn't let apps convert videos in the background

// The completion is called once, also after -cancel, and then the output may be incomplete
- (void)startWithProgress:(void (^)(double progress))progress completion:(void (^)(NSError * _Nullable error))completion;
- (void)cancel;

// Not on the main thread, because they load FFmpeg
+ (BOOL)canConvertVideoWithMimeType:(NSString *)mimeType isHDR:(BOOL)isHDR;
+ (BOOL)canConvertAudio;

// What the result needs, any thread
+ (long long)sizeAfterConverting:(long long)size;

// Whether a file has the expected tracks and isn't cut off. Not on the main thread.
+ (nullable NSString *)problemOfFileAtURL:(NSURL *)fileURL expectsVideo:(BOOL)expectsVideo expectsAudio:(BOOL)expectsAudio duration:(NSTimeInterval)duration;
@end

NS_ASSUME_NONNULL_END
