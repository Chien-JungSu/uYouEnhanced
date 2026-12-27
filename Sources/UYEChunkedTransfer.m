#import "UYEChunkedTransfer.h"
#import "UYTLog.h"
#import <fcntl.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

NSErrorDomain const UYETransferErrorDomain = @"UYETransferErrorDomain";

static const NSInteger kMaxConnections = 8;        // Of all transfers together
static const long long kMaxChunk = 8 << 20;        // yt-dlp has found that YouTube slows down more than 10 MB
static const long long kMinChunk = 1 << 20;
static const NSTimeInterval kStallTimeout = 10;    // Without any data
static const NSTimeInterval kResponseTimeout = 15; // Connecting takes longer
static const NSTimeInterval kSaveInterval = 5;
static const NSInteger kMaxFailures = 8;           // In a row, without getting anywhere
static const NSTimeInterval kMaxRetryDelay = 30;

// Everything but the public methods runs here, also what the sessions call
static dispatch_queue_t transferQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("uye.transfer", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    return queue;
}

static double currentTime(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
}

static NSError *transferError(UYETransferErrorCode code, NSString *description) {
    return [NSError errorWithDomain:UYETransferErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSError *diskError(int number) {
    NSError *underlyingError = [NSError errorWithDomain:NSPOSIXErrorDomain code:number userInfo:nil];
    return [NSError errorWithDomain:UYETransferErrorDomain code:UYETransferErrorDisk userInfo:@{
        NSLocalizedDescriptionKey: underlyingError.localizedDescription, NSUnderlyingErrorKey: underlyingError
    }];
}

// One request
@interface UYETransferPart : NSObject
@property (nonatomic, weak) UYEChunkedTransfer *transfer;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic) NSInteger lane;
@property (nonatomic) long long start;
@property (nonatomic) long long offset; // Where the next data belongs
@property (nonatomic) long long end;    // Exclusive. Another part can take over the rest, then it gets smaller
@property (nonatomic) BOOL isAccepted;
@property (nonatomic) double startTime;
@property (nonatomic) double lastTime;  // When something was received
@end

@implementation UYETransferPart
@end

@interface UYEChunkedTransfer ()
@property (atomic, readwrite) long long length;
@property (atomic, readwrite) long long receivedBytes;
@property (atomic, readwrite) BOOL isFinished;
@property (nonatomic, copy) NSURL *fileURL;
@property (nonatomic, copy) NSString *version;
@property (nonatomic) NSInteger connections;
@property (nonatomic) NSUInteger run; // Main thread

@property (nonatomic, copy) void (^completion)(NSError *error); // nil if it isn't running
@property (nonatomic, copy) NSURL *url;
@property (nonatomic, strong) NSDate *expiryDate;
@property (nonatomic) BOOL usesCellular;
@property (nonatomic) int file;
@property (nonatomic, strong) NSMutableIndexSet *missing; // Bytes that aren't in the file yet, nil if the length isn't known
@property (nonatomic, strong) NSMutableArray<UYETransferPart *> *parts;
@property (nonatomic) BOOL isSequential;    // The server doesn't support ranges
@property (nonatomic) NSInteger allowedConnections;
@property (nonatomic) long long chunkLimit;
@property (nonatomic) NSInteger failures;
@property (nonatomic) long long bytesSinceFailure;
@property (nonatomic) double retryTime;
@property (nonatomic) double saveTime;
@property (nonatomic) BOOL hasLoggedProtocol;

- (BOOL)canStartPartAt:(double)time;
- (UYETransferPart *)nextPartAt:(double)time;
- (NSURLRequest *)requestForPart:(UYETransferPart *)part;
- (BOOL)part:(UYETransferPart *)part acceptsResponse:(NSHTTPURLResponse *)response;
- (void)part:(UYETransferPart *)part didReceiveData:(NSData *)data;
- (void)part:(UYETransferPart *)part didEndWithError:(NSError *)error;
- (void)checkAt:(double)time;
@end

#pragma mark - Connections

// Each lane is a session of its own. Requests of one session would share a single connection if the server speaks
// HTTP/2 or HTTP/3, and then they aren't any faster than one.
@interface UYEConnectionPool : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableArray<UYEChunkedTransfer *> *transfers;
@property (nonatomic, strong) NSMapTable<NSURLSessionTask *, UYETransferPart *> *parts;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSURLSession *> *sessions;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *hosts; // That a lane was connected to
@property (nonatomic, strong) NSOperationQueue *operationQueue;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic) double tickTime;
@property (nonatomic) NSInteger limit;
@property (nonatomic) NSInteger refusals; // Too many requests
@property (nonatomic) NSInteger successes;
@property (nonatomic) double pauseEnd;
@end

@implementation UYEConnectionPool

+ (instancetype)sharedPool {
    static UYEConnectionPool *pool;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pool = [[self alloc] init];
        pool.transfers = [NSMutableArray array];
        pool.parts = [NSMapTable strongToStrongObjectsMapTable];
        pool.sessions = [NSMutableDictionary dictionary];
        pool.hosts = [NSMutableDictionary dictionary];
        pool.operationQueue = [[NSOperationQueue alloc] init];
        pool.operationQueue.maxConcurrentOperationCount = 1;
        pool.operationQueue.underlyingQueue = transferQueue();
        pool.limit = kMaxConnections;
    });
    return pool;
}

- (NSURLSession *)sessionOfLane:(NSInteger)lane {
    NSURLSession *session = self.sessions[@(lane)];
    if (session) return session;

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.URLCache = nil;
    configuration.HTTPCookieStorage = nil;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 30; // Usually noticed earlier, see -tick
    configuration.waitsForConnectivity = NO;
    session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:self.operationQueue];
    self.sessions[@(lane)] = session;
    return session;
}

- (void)addTransfer:(UYEChunkedTransfer *)transfer {
    if (![self.transfers containsObject:transfer]) [self.transfers addObject:transfer];
    if (!self.timer) {
        self.tickTime = currentTime();
        self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, transferQueue());
        dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
        __weak UYEConnectionPool *weakSelf = self;
        dispatch_source_set_event_handler(self.timer, ^{
            [weakSelf tick];
        });
        dispatch_resume(self.timer);
    }
    [self schedule];
}

- (void)removeTransfer:(UYEChunkedTransfer *)transfer {
    [self.transfers removeObject:transfer];
    if (!self.transfers.count) {
        if (self.timer) dispatch_source_cancel(self.timer);
        self.timer = nil;
        for (NSURLSession *session in self.sessions.allValues) [session finishTasksAndInvalidate];
        [self.sessions removeAllObjects];
        [self.hosts removeAllObjects];
        return;
    }
    // Not directly, because the transfer may be about to start again
    dispatch_async(transferQueue(), ^{
        [self schedule];
    });
}

- (void)tick {
    double time = currentTime();
    BOOL wasSuspended = time - self.tickTime > 5;
    self.tickTime = time;
    if (wasSuspended) {
        // iOS usually closes the connections of a suspended app, so don't wait long to see whether they still work
        for (UYETransferPart *part in self.parts.objectEnumerator) part.lastTime = time - kStallTimeout / 2;
    }
    for (UYEChunkedTransfer *transfer in [self.transfers copy]) [transfer checkAt:time];
    [self schedule];
}

// Starts as many parts as possible. The transfer with the fewest connections is always next.
- (void)schedule {
    double time = currentTime();
    if (time < self.pauseEnd) return;

    NSMutableArray<UYEChunkedTransfer *> *candidates = [self.transfers mutableCopy];
    while ((NSInteger)self.parts.count < self.limit) {
        UYEChunkedTransfer *next = nil;
        for (UYEChunkedTransfer *transfer in candidates) {
            if ([transfer canStartPartAt:time] && (!next || transfer.parts.count < next.parts.count)) next = transfer;
        }
        if (!next) return;

        UYETransferPart *part = [next nextPartAt:time];
        if (!part) {
            [candidates removeObject:next];
            continue;
        }
        [self startPart:part ofTransfer:next time:time];
    }
}

- (void)startPart:(UYETransferPart *)part ofTransfer:(UYEChunkedTransfer *)transfer time:(double)time {
    NSMutableIndexSet *lanes = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, kMaxConnections)];
    for (UYETransferPart *other in self.parts.objectEnumerator) [lanes removeIndex:other.lane];
    // Its connection may still be open
    NSString *host = transfer.url.host;
    NSUInteger lane = [lanes indexPassingTest:^BOOL(NSUInteger index, BOOL *stop) {
        return [self.hosts[@(index)] isEqualToString:host];
    }];
    part.lane = lane != NSNotFound ? lane : lanes.firstIndex;
    self.hosts[@(part.lane)] = host;

    part.transfer = transfer;
    part.startTime = part.lastTime = time;
    part.task = [[self sessionOfLane:part.lane] dataTaskWithRequest:[transfer requestForPart:part]];
    [transfer.parts addObject:part];
    [self.parts setObject:part forKey:part.task];
    [part.task resume];
}

// The task doesn't tell anything after this
- (void)dropPart:(UYETransferPart *)part {
    [self.parts removeObjectForKey:part.task];
    [part.transfer.parts removeObjectIdenticalTo:part];
    [part.task cancel];
}

- (void)didRefuseWithRetryAfter:(NSTimeInterval)delay {
    double time = currentTime();
    if (time < self.pauseEnd) return; // The same for all that were running
    self.refusals++;
    self.successes = 0;
    self.limit = MAX(self.limit / 2, 1);
    if (!(delay > 0)) delay = pow(2, self.refusals);
    self.pauseEnd = time + MIN(delay, 120);
    UYTDebugWarn(@"[UYETransfer] Too many requests, waiting %.0f s, then %ld connections", MIN(delay, 120), (long)self.limit);
}

- (void)didSucceed {
    self.refusals = 0;
    if (self.limit < kMaxConnections && ++self.successes >= 4) {
        self.successes = 0;
        self.limit++;
    }
}

#pragma mark - Session delegate

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    NSMutableURLRequest *newRequest = [request mutableCopy];
    [newRequest setValue:[task.originalRequest valueForHTTPHeaderField:@"Range"] forHTTPHeaderField:@"Range"];
    completionHandler(newRequest);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    UYETransferPart *part = [self.parts objectForKey:task];
    part.lastTime = currentTime();
    BOOL isAccepted = part && [response isKindOfClass:[NSHTTPURLResponse class]] &&
                      [part.transfer part:part acceptsResponse:(NSHTTPURLResponse *)response];
    completionHandler(isAccepted ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
    if (!isAccepted) [self schedule];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    UYETransferPart *part = [self.parts objectForKey:task];
    if (!part.isAccepted) return;
    part.lastTime = currentTime();
    [part.transfer part:part didReceiveData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    UYEChunkedTransfer *transfer = [self.parts objectForKey:task].transfer;
    NSString *protocol = metrics.transactionMetrics.lastObject.networkProtocolName;
    if (!transfer || transfer.hasLoggedProtocol || !protocol) return;
    transfer.hasLoggedProtocol = YES;
    UYTDebugInfo(@"[UYETransfer] %@ uses %@", transfer.fileURL.lastPathComponent, protocol);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    UYETransferPart *part = [self.parts objectForKey:task];
    if (!part) return;
    UYEChunkedTransfer *transfer = part.transfer;
    [self dropPart:part];
    [transfer part:part didEndWithError:error];
    [self schedule];
}

@end

#pragma mark - Transfer

@implementation UYEChunkedTransfer

- (instancetype)initWithFileURL:(NSURL *)fileURL version:(NSString *)version length:(long long)length connections:(NSInteger)connections {
    self = [super init];
    if (!self) return nil;
    self.fileURL = fileURL;
    self.version = version;
    self.length = MAX(length, 0);
    self.connections = MIN(MAX(connections, 1), kMaxConnections);
    self.parts = [NSMutableArray array];
    self.file = -1;
    [self load];
    return self;
}

#pragma mark - What is there

- (NSURL *)stateURL {
    return [self.fileURL URLByAppendingPathExtension:@"plist"];
}

- (void)load {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:[self stateURL]];
    long long length = [state[@"length"] longLongValue];
    struct stat info;
    BOOL isThere = [state[@"version"] isEqual:self.version] && length > 0 && (self.length == 0 || self.length == length) &&
                   stat(self.fileURL.fileSystemRepresentation, &info) == 0 && info.st_size == length;
    if (isThere) {
        self.length = length;
        self.missing = [NSMutableIndexSet indexSet];
        for (NSArray<NSNumber *> *range in state[@"missing"]) {
            [self.missing addIndexesInRange:NSMakeRange(range[0].unsignedIntegerValue, range[1].unsignedIntegerValue)];
        }
        self.receivedBytes = length - (long long)self.missing.count;
        self.isFinished = self.missing.count == 0;
    } else {
        [self forgetEverything];
    }
}

- (void)forgetEverything {
    self.missing = self.length > 0 ? [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, (NSUInteger)self.length)] : nil;
    self.receivedBytes = 0;
    self.isFinished = NO;
}

- (void)save {
    self.saveTime = currentTime();
    if (!self.missing || self.isSequential) return;

    NSMutableArray *missing = [NSMutableArray array];
    [self.missing enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
        [missing addObject:@[@(range.location), @(range.length)]];
    }];
    // The state must never claim something that isn't on the disk
    if (self.file >= 0) fsync(self.file);
    [@{@"version": self.version, @"length": @(self.length), @"missing": missing} writeToURL:[self stateURL] error:nil];
}

// Returns an error number
- (int)openFile {
    if (self.file < 0) {
        self.file = open(self.fileURL.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        if (self.file < 0) return errno;
    }
    if (self.isSequential) return ftruncate(self.file, 0) == 0 ? 0 : errno;
    if (self.length <= 0) return 0;

    struct stat info;
    if (fstat(self.file, &info) != 0) return errno;
    if (info.st_size == self.length) return 0;

    [self forgetEverything];
    [[NSFileManager defaultManager] removeItemAtURL:[self stateURL] error:nil];
    if (ftruncate(self.file, 0) != 0) return errno;
#ifdef F_PREALLOCATE
    // Better now than in the middle
    fstore_t store = {.fst_flags = F_ALLOCATEALL, .fst_posmode = F_PEOFPOSMODE, .fst_offset = 0, .fst_length = self.length};
    if (fcntl(self.file, F_PREALLOCATE, &store) == -1 && errno == ENOSPC) return ENOSPC;
#endif
    return ftruncate(self.file, self.length) == 0 ? 0 : errno;
}

#pragma mark - Running

- (void)startWithURL:(NSURL *)url completion:(void (^)(NSError *))completion {
    NSUInteger run = ++self.run;
    BOOL usesCellular = self.allowsCellular;
    dispatch_async(transferQueue(), ^{
        [self end];
        self.url = url;
        self.usesCellular = usesCellular;
        self.expiryDate = nil;
        for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
            if ([item.name isEqualToString:@"expire"] && item.value.doubleValue > 0) {
                self.expiryDate = [NSDate dateWithTimeIntervalSince1970:item.value.doubleValue];
            }
        }
        self.allowedConnections = self.connections;
        self.chunkLimit = kMaxChunk;
        self.failures = 0;
        self.bytesSinceFailure = 0;
        self.retryTime = 0;
        self.isSequential = NO;
        self.saveTime = currentTime();
        self.completion = ^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (run == self.run) completion(error);
            });
        };

        if (self.isFinished) {
            [self finishWithError:nil];
            return;
        }
        int number = [self openFile];
        if (number != 0) {
            [self finishWithError:diskError(number)];
            return;
        }
        [[UYEConnectionPool sharedPool] addTransfer:self];
    });
}

- (void)stop {
    self.run++;
    dispatch_async(transferQueue(), ^{
        [self end];
    });
}

- (void)end {
    if (!self.completion) return;
    self.completion = nil;
    for (UYETransferPart *part in [self.parts copy]) [[UYEConnectionPool sharedPool] dropPart:part];
    if (self.isSequential && !self.isFinished) self.receivedBytes = 0;
    else [self save];
    if (self.file >= 0) close(self.file);
    self.file = -1;
    [[UYEConnectionPool sharedPool] removeTransfer:self];
}

- (void)finishWithError:(NSError *)error {
    void (^completion)(NSError *) = self.completion;
    [self end];
    if (error) UYTDebugWarn(@"[UYETransfer] %@ stopped at %lld of %lld: %@ %ld %@", self.fileURL.lastPathComponent, self.receivedBytes,
                            self.length, error.domain, (long)error.code, error.localizedDescription);
    if (completion) completion(error);
}

- (void)checkAt:(double)time {
    for (UYETransferPart *part in [self.parts copy]) {
        if (time - part.lastTime < (part.isAccepted ? kStallTimeout : kResponseTimeout)) continue;
        [[UYEConnectionPool sharedPool] dropPart:part];
        [self part:part didEndWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];
        if (!self.completion) return;
    }
    if (time - self.saveTime > kSaveInterval) [self save];
}

#pragma mark - Parts

- (BOOL)canStartPartAt:(double)time {
    return self.completion && time >= self.retryTime && (NSInteger)self.parts.count < self.allowedConnections;
}

- (UYETransferPart *)partFrom:(long long)start to:(long long)end {
    UYETransferPart *part = [[UYETransferPart alloc] init];
    part.start = part.offset = start;
    part.end = end;
    return part;
}

// nil if there is nothing to do for another connection
- (UYETransferPart *)nextPartAt:(double)time {
    if (self.expiryDate && self.expiryDate.timeIntervalSinceNow < 30) {
        [self finishWithError:transferError(UYETransferErrorExpired, @"expired")];
        return nil;
    }
    if (self.isSequential) return self.parts.count ? nil : [self partFrom:0 to:LLONG_MAX];
    // The first response tells the length
    if (!self.missing) return self.parts.count ? nil : [self partFrom:0 to:self.chunkLimit];

    NSMutableIndexSet *free = [self.missing mutableCopy];
    for (UYETransferPart *part in self.parts) {
        if (part.end > part.offset) [free removeIndexesInRange:NSMakeRange((NSUInteger)part.offset, (NSUInteger)(part.end - part.offset))];
    }
    if (free.count) {
        __block NSRange range;
        [free enumerateRangesUsingBlock:^(NSRange first, BOOL *stop) {
            range = first;
            *stop = YES;
        }];
        long long chunk = MIN(MAX(self.length / self.connections, kMinChunk), self.chunkLimit);
        // No tiny rest
        if ((long long)range.length < chunk + kMinChunk / 2) chunk = range.length;
        return [self partFrom:range.location to:range.location + chunk];
    }

    // Everything is requested. Help the one that would take longest, instead of waiting for it.
    UYETransferPart *slowest = nil;
    double longest = 1;
    for (UYETransferPart *part in self.parts) {
        if (part.end - part.offset < kMinChunk || time - part.startTime < 0.3) continue;
        double speed = MAX((part.offset - part.start) / (time - part.startTime), 1);
        double seconds = (part.end - part.offset) / speed;
        if (seconds <= longest) continue;
        longest = seconds;
        slowest = part;
    }
    if (!slowest) return nil;
    long long middle = slowest.offset + (slowest.end - slowest.offset) / 2;
    UYETransferPart *part = [self partFrom:middle to:slowest.end];
    slowest.end = middle;
    return part;
}

- (NSURLRequest *)requestForPart:(UYETransferPart *)part {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:self.url];
    if (!self.isSequential) [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", part.start, part.end - 1] forHTTPHeaderField:@"Range"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    request.allowsCellularAccess = self.usesCellular;
    request.allowsExpensiveNetworkAccess = self.usesCellular;
    request.allowsConstrainedNetworkAccess = self.usesCellular;
    return request;
}

- (BOOL)part:(UYETransferPart *)part acceptsResponse:(NSHTTPURLResponse *)response {
    NSInteger status = response.statusCode;
    if (status == 401 || status == 403 || status == 404 || status == 410) {
        [self finishWithError:transferError(UYETransferErrorRefused, [NSString stringWithFormat:@"HTTP %ld", (long)status])];
        return NO;
    }
    if (status == 416) {
        [self finishWithError:transferError(UYETransferErrorChanged, @"HTTP 416")];
        return NO;
    }
    if (status == 429 || status == 503) {
        [[UYEConnectionPool sharedPool] didRefuseWithRetryAfter:[response valueForHTTPHeaderField:@"Retry-After"].doubleValue];
        [self failPart:part error:transferError(UYETransferErrorServer, [NSString stringWithFormat:@"HTTP %ld", (long)status])];
        return NO;
    }
    if (status != 200 && status != 206) {
        [self failPart:part error:transferError(UYETransferErrorServer, [NSString stringWithFormat:@"HTTP %ld", (long)status])];
        return NO;
    }
    if ([response.MIMEType hasPrefix:@"text/"]) { // Some page instead of the file
        [self finishWithError:transferError(UYETransferErrorRefused, @"text")];
        return NO;
    }

    // Go there directly from now on
    NSURL *url = part.task.currentRequest.URL;
    if (url.host && ![url.host isEqualToString:self.url.host]) self.url = url;

    if (self.isSequential) {
        // The length of a file that is sent as a whole
        if (response.expectedContentLength > 0 && status == 200) part.end = response.expectedContentLength;
        if (self.length > 0 && part.end != LLONG_MAX && part.end != self.length) {
            [self finishWithError:transferError(UYETransferErrorChanged, @"other length")];
            return NO;
        }
        part.isAccepted = YES;
        return YES;
    }

    long long first = -1, last = -1, total = -1;
    int count = sscanf([response valueForHTTPHeaderField:@"Content-Range"].UTF8String ?: "", "bytes %lld-%lld/%lld", &first, &last, &total);
    if (status == 200 || (count < 3 && !self.missing)) {
        [self becomeSequential];
        return NO;
    }
    if (count < 2 || first != part.start || last < first) {
        [self failPart:part error:transferError(UYETransferErrorServer, @"wrong range")];
        return NO;
    }

    if (!self.missing) {
        self.length = total;
        [self forgetEverything];
        int number = [self openFile];
        if (number != 0) {
            [self finishWithError:diskError(number)];
            return NO;
        }
    } else if (count == 3 && total != self.length) {
        [self finishWithError:transferError(UYETransferErrorChanged, @"other length")];
        return NO;
    }
    part.end = MIN(part.end, last + 1);
    part.isAccepted = YES;
    return YES;
}

- (void)becomeSequential {
    UYTDebugWarn(@"[UYETransfer] %@: no ranges, using one connection", self.fileURL.lastPathComponent);
    for (UYETransferPart *part in [self.parts copy]) [[UYEConnectionPool sharedPool] dropPart:part];
    self.isSequential = YES;
    [self forgetEverything];
    [[NSFileManager defaultManager] removeItemAtURL:[self stateURL] error:nil];
    int number = [self openFile];
    if (number != 0) [self finishWithError:diskError(number)];
}

- (void)part:(UYETransferPart *)part didReceiveData:(NSData *)data {
    NSUInteger length = (NSUInteger)MIN((long long)data.length, part.end - part.offset);
    __block int number = 0;
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
        NSUInteger done = 0, count = range.location < length ? MIN(range.length, length - range.location) : 0;
        while (done < count) {
            ssize_t written = pwrite(self.file, (const char *)bytes + done, count - done, part.offset + (long long)(range.location + done));
            if (written > 0) {
                done += written;
            } else if (written == 0 || errno != EINTR) {
                number = written == 0 ? EIO : errno;
                *stop = YES;
                return;
            }
        }
    }];
    if (number != 0) {
        [self finishWithError:diskError(number)];
        return;
    }

    if (self.missing) [self.missing removeIndexesInRange:NSMakeRange((NSUInteger)part.offset, length)];
    part.offset += length;
    self.receivedBytes += length;
    self.bytesSinceFailure += length;
    if (self.bytesSinceFailure > 256 << 10) self.failures = 0;

    // Someone else gets the rest
    if (part.offset == part.end && part.task.countOfBytesReceived < part.task.countOfBytesExpectedToReceive) {
        [[UYEConnectionPool sharedPool] dropPart:part];
        [self part:part didEndWithError:nil];
        [[UYEConnectionPool sharedPool] schedule];
    }
}

- (void)part:(UYETransferPart *)part didEndWithError:(NSError *)error {
    if (!self.completion) return;
    BOOL isUnknownEnd = part.end == LLONG_MAX;
    if (!part.isAccepted || (isUnknownEnd ? error != nil : part.offset < part.end)) {
        [self failPart:part error:error ?: transferError(UYETransferErrorServer, @"incomplete")];
        return;
    }

    [[UYEConnectionPool sharedPool] didSucceed];
    self.allowedConnections = MIN(self.allowedConnections + 1, self.connections);
    self.chunkLimit = MIN(self.chunkLimit * 2, kMaxChunk);

    if (self.isSequential) {
        self.length = part.offset;
        self.missing = [NSMutableIndexSet indexSet];
        self.isFinished = YES;
        self.isSequential = NO;
        [self finishWithError:nil];
    } else if (!self.missing.count) {
        self.isFinished = YES;
        [self finishWithError:nil];
    }
}

- (void)failPart:(UYETransferPart *)part error:(NSError *)error {
    [[UYEConnectionPool sharedPool] dropPart:part];
    if (self.isSequential) {
        self.receivedBytes = 0;
        if (self.file >= 0) ftruncate(self.file, 0);
    }

    // The network is gone, or this kind isn't allowed
    NSArray *offlineCodes = @[@(NSURLErrorNotConnectedToInternet), @(NSURLErrorDataNotAllowed), @(NSURLErrorInternationalRoamingOff)];
    if ([error.domain isEqualToString:NSURLErrorDomain] && [offlineCodes containsObject:@(error.code)]) {
        [self finishWithError:error];
        return;
    }

    // The others that were running usually fail for the same reason
    double time = currentTime();
    if (time < self.retryTime) return;
    self.failures++;
    self.bytesSinceFailure = 0;
    if (self.failures > kMaxFailures) {
        [self finishWithError:error];
        return;
    }
    double delay = MIN(0.5 * pow(2, self.failures - 1), kMaxRetryDelay) * (0.8 + arc4random_uniform(400) / 1000.0);
    self.retryTime = time + delay;
    self.allowedConnections = MAX(self.allowedConnections - 1, 1);
    self.chunkLimit = MAX(self.chunkLimit / 2, kMinChunk);
    UYTDebugInfo(@"[UYETransfer] %@: %@ %ld, again in %.1f s with %ld connections", self.fileURL.lastPathComponent, error.domain,
                 (long)error.code, delay, (long)self.allowedConnections);
}

@end
