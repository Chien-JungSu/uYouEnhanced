#import "UYEVideoResolver.h"
#import "UYEMediaMerger.h"
#import "UYTLog.h"
#import "uYouPlus.h"
#import <VideoToolbox/VideoToolbox.h>

NSErrorDomain const UYEErrorDomain = @"UYEErrorDomain";

NSError *UYEMakeError(UYEErrorCode code, NSString *message, NSError *underlyingError) {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:message ?: @"" forKey:NSLocalizedDescriptionKey];
    info[NSUnderlyingErrorKey] = underlyingError;
    return [NSError errorWithDomain:UYEErrorDomain code:code userInfo:info];
}

@interface UYEQualityOption ()
@property (nonatomic, copy, readwrite) NSString *optionID;
@property (nonatomic, readwrite) UYEMediaKind kind;
@property (nonatomic, readwrite) NSInteger height;
@property (nonatomic, readwrite) NSInteger fps;
@property (nonatomic, readwrite) BOOL isHDR;
@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, copy, readwrite) NSString *codec;
@property (nonatomic, readwrite) long long size;
@property (nonatomic, readwrite) BOOL needsVideoConversion;
@property (nonatomic, readwrite) BOOL needsAudioConversion;
@property (nonatomic, strong, readwrite) UYTStreamFormat *videoFormat;
@property (nonatomic, strong, readwrite) UYTStreamFormat *audioFormat;
@end

@implementation UYEQualityOption

- (BOOL)needsConversion {
    return self.needsVideoConversion || self.needsAudioConversion;
}

@end

@interface UYEVideoInfo ()
@property (nonatomic, copy, readwrite) NSString *videoID;
@property (nonatomic, copy, readwrite) NSString *title;
@property (nonatomic, copy, readwrite) NSString *author;
@property (nonatomic, copy, readwrite) NSString *channelID;
@property (nonatomic, readwrite) NSTimeInterval duration;
@property (nonatomic, copy, readwrite) NSURL *thumbnailURL;
@property (nonatomic, copy, readwrite) NSDate *date;
@property (nonatomic, copy, readwrite) NSArray<UYEQualityOption *> *videoOptions;
@property (nonatomic, copy, readwrite) NSArray<UYEQualityOption *> *audioOptions;
@end

@implementation UYEVideoInfo

- (UYEQualityOption *)optionWithID:(NSString *)optionID {
    if (!optionID.length) return nil;
    for (UYEQualityOption *option in self.videoOptions) if ([option.optionID isEqualToString:optionID]) return option;
    for (UYEQualityOption *option in self.audioOptions) if ([option.optionID isEqualToString:optionID]) return option;
    return nil;
}

- (UYEQualityOption *)optionForKind:(UYEMediaKind)kind maximumHeight:(NSInteger)height {
    if (kind == UYEMediaKindAudio) return self.audioOptions.firstObject;
    if (height <= 0) height = NSIntegerMax;

    UYEQualityOption *best = nil, *nextPlayable = nil, *nextConverted = nil;
    for (UYEQualityOption *option in self.videoOptions) { // From high to low
        if (option.height > height) {
            // The last ones are the closest
            if (option.needsConversion) nextConverted = option;
            else nextPlayable = option;
        } else if (!option.needsConversion) {
            // SDR looks right everywhere, HDR only on some screens
            if (!best || (option.height == best.height && best.isHDR && !option.isHDR)) best = option;
        }
    }
    if (best || nextPlayable) return best ?: nextPlayable;
    for (UYEQualityOption *option in self.videoOptions) if (option.height <= height) return option;
    return nextConverted;
}

@end

#pragma mark - Formats

static NSString *codecOfFormat(UYTStreamFormat *format) {
    NSString *mimeType = format.mimeType.lowercaseString;
    if ([mimeType containsString:@"avc1"] || [mimeType containsString:@"avc3"]) return @"H.264";
    if ([mimeType containsString:@"hvc1"] || [mimeType containsString:@"hev1"]) return @"HEVC";
    if ([mimeType containsString:@"av01"]) return @"AV1";
    if ([mimeType containsString:@"vp9"] || [mimeType containsString:@"vp09"]) return @"VP9";
    if ([mimeType containsString:@"mp4a"]) return @"AAC";
    if ([mimeType containsString:@"opus"]) return @"Opus";
    return @"";
}

static BOOL isMP4(UYTStreamFormat *format) {
    return [format.mimeType.lowercaseString containsString:@"/mp4"];
}

static BOOL canDecodeAV1(void) {
    static BOOL canDecode;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        canDecode = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);
    });
    return canDecode;
}

// AVFoundation doesn't play WebM, and VP9 not even in an MP4
static BOOL canPlay(UYTStreamFormat *format) {
    if (!isMP4(format)) return NO;
    NSString *codec = codecOfFormat(format);
    if ([codec isEqualToString:@"AV1"]) return canDecodeAV1();
    return [@[@"H.264", @"HEVC", @"AAC"] containsObject:codec];
}

// Of the label, because the height of wide or vertical videos is another one
static NSInteger resolutionOfFormat(UYTStreamFormat *format) {
    NSRange range = [format.qualityLabel ?: @"" rangeOfString:@"^[0-9]{3,4}(?=p)" options:NSRegularExpressionSearch];
    if (range.location != NSNotFound) return [format.qualityLabel substringWithRange:range].integerValue;
    return MIN(format.width, format.height);
}

static UYTStreamFormat *betterVideo(UYTStreamFormat *a, UYTStreamFormat *b) {
    if (!a || !b) return a ?: b;
    if (a.isUpscaled != b.isUpscaled) return a.isUpscaled ? b : a;
    if (canPlay(a) != canPlay(b)) return canPlay(a) ? a : b;
    NSArray *codecs = @[@"H.264", @"HEVC", @"AV1", @"VP9"];
    if (!canPlay(a)) codecs = @[@"VP9", @"AV1"]; // FFmpeg can always decode the first one
    NSUInteger rankA = [codecs indexOfObject:codecOfFormat(a)], rankB = [codecs indexOfObject:codecOfFormat(b)];
    if (rankA != rankB) return rankA < rankB ? a : b;
    return b.bitrate > a.bitrate ? b : a;
}

static BOOL isBetterAudio(UYTStreamFormat *a, UYTStreamFormat *b) {
    if (!b) return YES;
    if (a.isOriginalAudio != b.isOriginalAudio) return a.isOriginalAudio;
    if (a.isDRCAudio != b.isDRCAudio) return !a.isDRCAudio;
    if (canPlay(a) != canPlay(b)) return canPlay(a);
    return a.bitrate > b.bitrate;
}

static BOOL isUsable(UYTStreamFormat *format, NSTimeInterval duration) {
    if (!format.url.length || format.isSegmented || format.isProtected || !codecOfFormat(format).length) return NO;
    // Some are cut off, see is_damaged in yt-dlp
    return format.duration <= 0 || duration <= 0 || format.duration >= duration / 2;
}

static NSArray<UYEQualityOption *> *audioOptionsForFormats(NSArray<UYTStreamFormat *> *formats) {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *format in formats) if (isBetterAudio(format, best)) best = format;
    if (!best) return @[];

    // The other bitrates of the same track
    NSMutableDictionary<NSNumber *, UYTStreamFormat *> *formatsByItag = [NSMutableDictionary dictionary];
    for (UYTStreamFormat *format in formats) {
        if (format.isOriginalAudio != best.isOriginalAudio || format.isDRCAudio != best.isDRCAudio || canPlay(format) != canPlay(best)) continue;
        // Several languages, and none is marked as the original one
        if (formatsByItag[@(format.itag)]) continue;
        formatsByItag[@(format.itag)] = format;
    }
    formatsByItag[@(best.itag)] = best;
    NSArray *sorted = [formatsByItag.allValues sortedArrayUsingComparator:^NSComparisonResult(UYTStreamFormat *a, UYTStreamFormat *b) {
        return [@(b.bitrate) compare:@(a.bitrate)];
    }];

    BOOL needsConversion = !canPlay(best);
    if (needsConversion) {
        if (![UYEMediaMerger canConvertAudio]) return @[];
        sorted = @[best];
    }

    NSMutableArray<UYEQualityOption *> *options = [NSMutableArray array];
    for (UYTStreamFormat *format in sorted) {
        UYEQualityOption *option = [[UYEQualityOption alloc] init];
        option.kind = UYEMediaKindAudio;
        option.optionID = [NSString stringWithFormat:@"audio-%ld", (long)format.itag];
        double seconds = format.duration;
        double bitrate = seconds > 0 && format.contentLength > 0 ? format.contentLength * 8 / seconds : format.bitrate;
        // What it is meant to be, 129.5 are 128
        NSInteger kbps = lround(bitrate / 1000);
        for (NSNumber *usual in @[@48, @64, @96, @128, @160, @192, @256, @320, @384]) {
            if (ABS(kbps - usual.integerValue) <= usual.integerValue / 16) kbps = usual.integerValue;
        }
        option.label = [NSString stringWithFormat:@"%ld kbps", (long)kbps];
        option.codec = codecOfFormat(format);
        option.size = format.contentLength;
        option.needsAudioConversion = needsConversion;
        option.audioFormat = format;
        [options addObject:option];
    }
    return options;
}

static UYEQualityOption *videoOption(UYTStreamFormat *format, UYTStreamFormat *audio) {
    UYEQualityOption *option = [[UYEQualityOption alloc] init];
    option.kind = UYEMediaKindVideo;
    option.height = resolutionOfFormat(format);
    option.fps = format.fps > 1 ? format.fps : 30; // It is wrong for some muxed ones
    option.isHDR = format.isHDR;
    BOOL isFast = option.fps > 30;
    option.optionID = [NSString stringWithFormat:@"%ldp%@%@", (long)option.height, isFast ? @"60" : @"", option.isHDR ? @"-hdr" : @""];
    option.label = [NSString stringWithFormat:@"%ldp%@%@", (long)option.height, isFast ? @(option.fps).stringValue : @"", option.isHDR ? @" HDR" : @""];
    option.codec = codecOfFormat(format);
    option.needsVideoConversion = !canPlay(format);
    option.needsAudioConversion = audio && !canPlay(audio);
    option.videoFormat = format;
    option.audioFormat = audio;
    BOOL isSizeKnown = format.contentLength > 0 && (!audio || audio.contentLength > 0);
    option.size = isSizeKnown ? format.contentLength + audio.contentLength : 0;
    return option;
}

static NSArray<UYEQualityOption *> *videoOptionsForFormats(NSArray<UYTStreamFormat *> *formats, UYTStreamFormat *audio) {
    NSMutableDictionary<NSString *, UYTStreamFormat *> *formatsByQuality = [NSMutableDictionary dictionary];
    for (UYTStreamFormat *format in formats) {
        if (resolutionOfFormat(format) <= 0) continue;
        if (!canPlay(format) && ![UYEMediaMerger canConvertVideoWithMimeType:format.mimeType isHDR:format.isHDR]) continue;
        NSString *key = [NSString stringWithFormat:@"%ld %d %d", (long)resolutionOfFormat(format), format.fps > 30, format.isHDR];
        formatsByQuality[key] = betterVideo(formatsByQuality[key], format);
    }

    NSMutableArray<UYEQualityOption *> *options = [NSMutableArray array];
    BOOL hasOriginal = NO;
    for (UYTStreamFormat *format in formatsByQuality.allValues) hasOriginal |= !format.isUpscaled;
    for (UYTStreamFormat *format in formatsByQuality.allValues) {
        // Only larger, not better
        if (format.isUpscaled && hasOriginal) continue;
        [options addObject:videoOption(format, format.hasAudio ? nil : audio)];
    }
    [options sortUsingComparator:^NSComparisonResult(UYEQualityOption *a, UYEQualityOption *b) {
        if (a.height != b.height) return a.height > b.height ? NSOrderedAscending : NSOrderedDescending;
        if (a.isHDR != b.isHDR) return a.isHDR ? NSOrderedAscending : NSOrderedDescending;
        return [@(b.fps) compare:@(a.fps)];
    }];
    return options;
}

#pragma mark - Errors

static NSError *errorForDetails(UYTVideoDetails *details, NSError *error) {
    // The reasons are in English, because the requests ask for that
    NSString *reason = details.playabilityReason.lowercaseString ?: @"";
    NSString *status = details.playabilityStatus;
    if (details.isUpcoming || [status isEqualToString:@"LIVE_STREAM_OFFLINE"]) return UYEMakeError(UYEErrorUpcoming, LOC(@"UYE_ERROR_UPCOMING"), nil);
    if (details.isLive || [reason containsString:@"live stream"]) return UYEMakeError(UYEErrorLive, LOC(@"UYE_ERROR_LIVE"), nil);

    if (status && ![status isEqualToString:@"OK"]) {
        if ([reason containsString:@"not a bot"]) return UYEMakeError(UYEErrorRefused, LOC(@"UYE_ERROR_REFUSED"), nil);
        if ([reason containsString:@"your age"] || [reason containsString:@"age-restricted"]) return UYEMakeError(UYEErrorAge, LOC(@"UYE_ERROR_AGE"), nil);
        if ([reason containsString:@"private"]) return UYEMakeError(UYEErrorPrivate, LOC(@"UYE_ERROR_PRIVATE"), nil);
        if ([reason containsString:@"country"]) return UYEMakeError(UYEErrorRegion, LOC(@"UYE_ERROR_REGION"), nil);
        if ([status isEqualToString:@"LOGIN_REQUIRED"] || [reason containsString:@"payment"] || [reason containsString:@"member"] ||
            [reason containsString:@"premium"]) return UYEMakeError(UYEErrorSignIn, LOC(@"UYE_ERROR_SIGN_IN"), nil);
        return UYEMakeError(UYEErrorUnavailable, LOC(@"UYE_ERROR_UNAVAILABLE"), nil);
    }

    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        return UYEMakeError(UYEErrorConnection, LOC(@"UYE_ERROR_CONNECTION"), error);
    }
    return UYEMakeError(UYEErrorRefused, LOC(@"UYE_ERROR_REFUSED"), error);
}

@implementation UYEVideoResolver

+ (void)resolveVideoID:(NSString *)videoID isShort:(BOOL)isShort completion:(void (^)(UYEVideoInfo *, NSError *))completion {
    void (^finish)(UYEVideoInfo *, NSError *) = ^(UYEVideoInfo *info, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) UYTDebugWarn(@"[UYEResolver] %@: error %ld, %@", videoID, (long)error.code, error.userInfo[NSUnderlyingErrorKey] ?: error.localizedDescription);
            completion(info, error);
        });
    };

    if (![videoID isKindOfClass:[NSString class]] || [videoID rangeOfString:@"^[A-Za-z0-9_-]{11}$" options:NSRegularExpressionSearch].location == NSNotFound) {
        finish(nil, UYEMakeError(UYEErrorUnavailable, LOC(@"UYE_ERROR_UNAVAILABLE"), nil));
        return;
    }

    NSDate *date = [NSDate date];
    [UYTDownloadPipeline fetchFormatsAndDetailsForVideoID:videoID completion:^(NSArray<UYTStreamFormat *> *formats, UYTVideoDetails *details, NSError *error) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (!formats.count || details.isLive || details.isUpcoming) {
                finish(nil, errorForDetails(details, error));
                return;
            }
            UYEVideoInfo *info = [self infoForVideoID:videoID formats:formats details:details];
            info.date = date;
            if (!info.videoOptions.count && !info.audioOptions.count) {
                UYTDebugErr(@"[UYEResolver] %@: none of the %lu formats can be used", videoID, (unsigned long)formats.count);
                finish(nil, UYEMakeError(UYEErrorNoFormats, LOC(@"UYE_ERROR_NO_FORMATS"), nil));
                return;
            }
            UYTDebugInfo(@"[UYEResolver] %@: %@ and %@ after %.1f s", videoID, [[info.videoOptions valueForKey:@"optionID"] componentsJoinedByString:@" "],
                         [[info.audioOptions valueForKey:@"optionID"] componentsJoinedByString:@" "], -date.timeIntervalSinceNow);
            finish(info, nil);
        });
    }];
}

+ (UYEVideoInfo *)infoForVideoID:(NSString *)videoID formats:(NSArray<UYTStreamFormat *> *)formats details:(UYTVideoDetails *)details {
    UYEVideoInfo *info = [[UYEVideoInfo alloc] init];
    info.videoID = videoID;
    info.title = details.title;
    info.author = details.author;
    info.channelID = details.channelID;
    info.duration = details.duration;
    info.thumbnailURL = details.thumbnailURL ? [NSURL URLWithString:details.thumbnailURL] : nil;

    NSMutableArray<UYTStreamFormat *> *videos = [NSMutableArray array], *audios = [NSMutableArray array], *muxed = [NSMutableArray array];
    for (UYTStreamFormat *format in formats) {
        if (!isUsable(format, details.duration)) continue;
        if (format.hasVideo && format.hasAudio) [muxed addObject:format];
        else if (format.hasVideo) [videos addObject:format];
        else [audios addObject:format];
        if (info.duration <= 0) info.duration = format.duration;
    }

    info.audioOptions = audioOptionsForFormats(audios);
    UYTStreamFormat *audio = info.audioOptions.firstObject.audioFormat;
    // Without any audio stream it is a silent video, unless there is a file with sound
    NSArray *options = audio || (!audios.count && !muxed.count) ? videoOptionsForFormats(videos, audio) : @[];
    info.videoOptions = options.count ? options : videoOptionsForFormats(muxed, nil);
    return info;
}

@end
