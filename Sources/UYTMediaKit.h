
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(NSInteger, UYTFFBackend) {
    UYTFFBackendNone = 0,
    UYTFFBackendKitNext,
    UYTFFBackendMobile,
};

NSInteger UYTFFActiveBackend(void);

BOOL UYTFFRun(NSArray<NSString *> *arguments);

// Like UYTFFRun, for things that take long. The block is asked a few times a second whether to go on, the progress
// is the position in the output in seconds. Not on the main thread.
BOOL UYTFFRunWhile(NSArray<NSString *> *arguments, BOOL (^shouldContinue)(void), void (^ _Nullable progress)(double seconds));

// Which ones there are depends on how FFmpeg was built. Loads it, so not on the main thread.
BOOL UYTFFHasEncoder(NSString *name);
BOOL UYTFFHasDecoder(NSString *name);

BOOL UYTFileLooksLikeWebm(NSString *path);

BOOL UYTFFConvertWebmAudioToM4a(NSString *webmPath, NSString *m4aPath);

BOOL UYTFFRemuxVideoAudioToMP4(NSString *videoPath, NSString *audioPath, NSString *outputPath);

BOOL UYTFFConvertWebmVideoToMp4(NSString *webmPath, NSString *mp4Path);

BOOL UYTFFSmartRemuxToMP4(NSString *videoPath, NSString *audioPath, NSString *outputPath);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

