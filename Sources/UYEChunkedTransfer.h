#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Errors of the connection have NSURLErrorDomain
extern NSErrorDomain const UYETransferErrorDomain;

typedef NS_ENUM(NSInteger, UYETransferErrorCode) {
    UYETransferErrorRefused = 1, // The address isn't accepted
    UYETransferErrorExpired,     // The address is too old
    UYETransferErrorChanged,     // It leads to another file than before
    UYETransferErrorServer,
    UYETransferErrorDisk         // With an underlying error
};

// Downloads a file with several connections at once, each asking for a few megabytes. YouTube slows down
// requests for more than about 10 MB, and every connection has its own limit. What is there is remembered next to the
// file, so that it can go on after anything. All transfers share a limited number of connections. Main thread only.
@interface UYEChunkedTransfer : NSObject
// The version changes if the contents do, then it starts again. The length is 0 if it isn't known.
- (instancetype)initWithFileURL:(NSURL *)fileURL version:(NSString *)version length:(long long)length connections:(NSInteger)connections;
@property (atomic, readonly) long long length;
@property (atomic, readonly) long long receivedBytes;
@property (atomic, readonly) BOOL isFinished;
@property (nonatomic) BOOL allowsCellular; // For the next start

// The completion isn't called after -stop. After an error it can be started again, also with another address of the
// same file, and goes on where it was.
- (void)startWithURL:(NSURL *)url completion:(void (^)(NSError * _Nullable error))completion;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
