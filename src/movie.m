#import "audio.h"
#import <stdatomic.h>
#import <AVFoundation/AVFoundation.h>
#import <errno.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <unistd.h>

static uint64_t StagingBytes(NSString *directory) {
    NSFileManager *files = NSFileManager.defaultManager;
    uint64_t size = 0;
    for (NSString *entry in [files contentsOfDirectoryAtPath:directory error:NULL]) {
        NSString *path = [directory stringByAppendingPathComponent:entry];
        NSDictionary *info = [files attributesOfItemAtPath:path error:NULL];
        if ([info.fileType isEqual:NSFileTypeRegular]) size += info.fileSize;
    }
    return size;
}

static BOOL OutOfSpace(NSError *error) {
    for (; error; error = error.userInfo[NSUnderlyingErrorKey]) {
        if (([error.domain isEqual:AVFoundationErrorDomain] && error.code == AVErrorDiskFull) ||
            ([error.domain isEqual:NSPOSIXErrorDomain] && error.code == ENOSPC) ||
            ([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileWriteOutOfSpaceError))
            return YES;
    }
    return NO;
}

// A hardware request alone is insufficient. Verify the selected encoder after
// preparation, both in doctor and in every real session.
static OSStatus CreateEncoder(int w, int h, int fps, BOOL hevc, VTCompressionOutputCallback callback,
                              void *owner, VTCompressionSessionRef *out) {
    NSDictionary *spec = @{(id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder : @YES};
    NSDictionary *source = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    OSStatus rc = VTCompressionSessionCreate(
        NULL, w, h, hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec,
        (__bridge CFDictionaryRef)source, NULL, callback, owner, out);
    if (rc) return rc;
    int rate = (w > 1920 ? 58000000 : 19000000) * (hevc ? 0.72 : 1.0) * fmax(0.5, fps / 60.0);
    NSDictionary *properties = @{
        (id)kVTCompressionPropertyKey_RealTime : @YES,
        (id)kVTCompressionPropertyKey_AllowFrameReordering : @NO,
        (id)kVTCompressionPropertyKey_ProfileLevel : hevc ? (id)kVTProfileLevel_HEVC_Main_AutoLevel
                                                          : (id)kVTProfileLevel_H264_High_AutoLevel,
        (id)kVTCompressionPropertyKey_AverageBitRate : @(rate),
        (id)kVTCompressionPropertyKey_MaxKeyFrameInterval : @(2 * fps),
        (id)kVTCompressionPropertyKey_ExpectedFrameRate : @(fps),
        (id)kVTCompressionPropertyKey_ColorPrimaries : (id)kCVImageBufferColorPrimaries_ITU_R_709_2,
        (id)kVTCompressionPropertyKey_TransferFunction : (id)kCVImageBufferTransferFunction_sRGB,
        (id)kVTCompressionPropertyKey_YCbCrMatrix : (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2
    };
    rc = VTSessionSetProperties(*out, (__bridge CFDictionaryRef)properties);
    if (!rc) rc = VTCompressionSessionPrepareToEncodeFrames(*out);
    CFTypeRef used = NULL;
    if (!rc)
        rc = VTSessionCopyProperty(*out, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL,
                                   &used);
    BOOL hardware = used && CFEqual(used, kCFBooleanTrue);
    if (used) CFRelease(used);
    return rc ?: (hardware ? 0 : kVTVideoEncoderNotAvailableNowErr);
}

BOOL HardwareAvailable(BOOL hevc) {
    VTCompressionSessionRef vt = NULL;
    OSStatus rc = CreateEncoder(1920, 1080, 60, hevc, NULL, NULL, &vt);
    if (vt) {
        VTCompressionSessionInvalidate(vt);
        CFRelease(vt);
    }
    return rc == 0;
}

@implementation Movie {
    Settings *_settings;
    VTCompressionSessionRef _vt;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_track;
    atomic_bool _started;
    NSString *_privateDir;
    NSURL *_temp;
    double _sentAt[64];
    double _nextSpaceCheck;
}

- (void)receive:(CMSampleBufferRef)sample status:(OSStatus)status flags:(VTEncodeInfoFlags)flags {
    @synchronized(self) {
        if (self.failure) return;
        if (status || !sample || (flags & kVTEncodeInfo_FrameDropped)) {
            self.failure = [NSString stringWithFormat:@"VideoToolbox dropped a sample (%d).", status];
            return;
        }
        if (CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample),
                          CMTimeMake(_written, _settings.fps)) != 0) {
            self.failure = @"Out-of-order encoder output.";
            return;
        }
        if (!_track) {
            _track =
                [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                   outputSettings:nil
                                                 sourceFormatHint:CMSampleBufferGetFormatDescription(sample)];
            _track.expectsMediaDataInRealTime = YES;
            _track.mediaTimeScale = _settings.fps * 1000;
            if (![_writer canAddInput:_track]) {
                self.failure = @"Cannot mux compressed video.";
                return;
            }
            [_writer addInput:_track];
            if (![_writer startWriting]) {
                self.failure = _writer.error.localizedDescription ?: @"Writer start failed.";
                return;
            }
            [_writer startSessionAtSourceTime:kCMTimeZero];
            atomic_store(&_started, true);
        }
        double limit = Now() + 0.5;
        while (!_track.readyForMoreMediaData && Now() < limit)
            usleep(1000);
        if (!_track.readyForMoreMediaData || ![_track appendSampleBuffer:sample]) {
            self.failure = _writer.error.localizedDescription ?: @"Writer stalled. Check free disk space.";
            return;
        }
        _lastOutput = Now();
        if (!_written) _firstOutput = _lastOutput;
        double latency = _lastOutput - _sentAt[_written % 64];
        _totalEncode += latency;
        _worstEncode = fmax(_worstEncode, latency);
        _written++;
    }
}

static void Encoded(void *ref, void *token, OSStatus status, VTEncodeInfoFlags flags,
                    CMSampleBufferRef sample) {
    @autoreleasepool {
        [(__bridge Movie *)ref receive:sample status:status flags:flags];
    }
}

- (instancetype)initWithSettings:(Settings *)settings {
    if (!(self = [super init])) return nil;
    _settings = settings;
    NSString *dir = settings.path.stringByDeletingLastPathComponent;
    char *template = strdup([[dir stringByAppendingPathComponent:@".clot.XXXXXX"] fileSystemRepresentation]);
    if (!template || !mkdtemp(template)) {
        free(template);
        self.failure = @"Cannot create a private recording in that directory.";
        return self;
    }
    _privateDir = [NSFileManager.defaultManager stringWithFileSystemRepresentation:template
                                                                            length:strlen(template)];
    free(template);
    _temp = [NSURL fileURLWithPath:[_privateDir stringByAppendingPathComponent:@"take.mp4"]];
    NSError *error = nil;
    _writer = [[AVAssetWriter alloc] initWithURL:_temp fileType:AVFileTypeMPEG4 error:&error];
    if (!_writer) {
        self.failure = error.localizedDescription;
        return self;
    }
    if (settings.audio) {
        _sound = [[AudioMix alloc] initWithMode:settings.audio];
        if (!_sound.input || ![_writer canAddInput:_sound.input]) {
            self.failure = @"Cannot add stereo AAC to this movie.";
            return self;
        }
        [_writer addInput:_sound.input];
    }
    _writer.shouldOptimizeForNetworkUse = YES;
    // The default 600-tick movie clock rounds the final duration at rates
    // such as 59 Hz, even when the video track has exact presentation times.
    _writer.movieTimeScale = settings.fps * 1000;
    OSStatus rc = CreateEncoder(settings.width, settings.height, settings.fps, settings.hevc, Encoded,
                                (__bridge void *)self, &_vt);
    _hardware = !rc;
    if (rc)
        self.failure = [NSString
            stringWithFormat:@"Hardware %@ unavailable (%d).", settings.hevc ? @"HEVC" : @"H.264", rc];
    return self;
}

- (BOOL)runningOutOfSpace {
    double now = Now();
    if (!_submitted || now < _nextSpaceCheck) return NO;
    _nextSpaceCheck = now + .25;
    struct statfs volume;
    if (statfs(_privateDir.fileSystemRepresentation, &volume)) return NO;
    uint64_t available = volume.f_bavail * volume.f_bsize;
    uint64_t staged = StagingBytes(_privateDir);
    // The fast-start mux can hold the staged movie and the final file at once.
    // Leave a margin for queued samples and the next capacity check.
    return staged && available <= staged + 8 * 1024 * 1024;
}

- (BOOL)append:(BOOL (^)(CVPixelBufferRef))paint {
    if (self.failure || _stoppedForSpace) return NO;
    if ([self runningOutOfSpace]) {
        _stoppedForSpace = YES;
        return NO;
    }
    @synchronized(self) {
        if (_submitted - _written >= 64) {
            self.failure = @"Encoder queue full.";
            return NO;
        }
    }
    CVPixelBufferRef pb = NULL;
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(_vt);
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb)) {
        self.failure = @"No encoder surface.";
        return NO;
    }
    if (!paint(pb)) {
        CVPixelBufferRelease(pb);
        self.failure = @"Metal composition failed.";
        return NO;
    }
    double sent = Now();
    @synchronized(self) {
        _sentAt[_submitted % 64] = sent;
    }
    OSStatus rc = VTCompressionSessionEncodeFrame(_vt, pb, CMTimeMake(_submitted, _settings.fps),
                                                  CMTimeMake(1, _settings.fps), NULL, NULL, NULL);
    CVPixelBufferRelease(pb);
    if (rc) {
        self.failure = [NSString stringWithFormat:@"Encode failed (%d).", rc];
        return NO;
    }
    _submitted++;
    return YES;
}

// Do not wait on the video callback lock to feed the other writer input.
// Keep a short window for skew between independently delivered SCK packets.
- (void)flushAudio {
    if (!atomic_load(&_started) || self.failure) return;
    // A submitted frame can represent up to a second of future video at 1 fps.
    double elapsed = Now() - CMTimeGetSeconds(_sound.origin);
    int64_t end = llround(fmin(elapsed, (double)_submitted / _settings.fps) * AudioRate) - AudioRate / 5;
    if (end - _sound.written < 1024) return;
    NSString *issue = [_sound drainTo:end];
    if (issue) self.failure = issue;
}

- (BOOL)validTimeline {
    // Read the actual muxed sample table before making the file visible.
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:_temp
                                            options:@{AVURLAssetPreferPreciseDurationAndTimingKey : @YES}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track || track.naturalSize.width != _settings.width || track.naturalSize.height != _settings.height)
        return NO;
    CMTime duration = CMTimeMake(_written, _settings.fps);
    if (CMTimeCompare(asset.duration, duration) != 0) return NO;
    if (_sound) {
        AVAssetTrack *audio = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!audio || !audio.formatDescriptions.count) return NO;
        const AudioStreamBasicDescription *format = CMAudioFormatDescriptionGetStreamBasicDescription(
            (__bridge CMFormatDescriptionRef)audio.formatDescriptions.firstObject);
        if (!format || format->mFormatID != kAudioFormatMPEG4AAC || format->mSampleRate != AudioRate ||
            format->mChannelsPerFrame != 2 || fabs(CMTimeGetSeconds(audio.timeRange.start)) > .002 ||
            fabs(CMTimeGetSeconds(CMTimeSubtract(audio.timeRange.duration, duration))) > .025)
            return NO;
    }
    AVAssetReader *r = [[AVAssetReader alloc] initWithAsset:asset error:NULL];
    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:nil];
    out.alwaysCopiesSampleData = NO;
    if (![r canAddOutput:out]) return NO;
    [r addOutput:out];
    if (![r startReading]) return NO;
    NSInteger n = 0;
    CMSampleBufferRef s;
    while ((s = [out copyNextSampleBuffer])) {
        // Passthrough reads also return zero-sample edit and drain markers.
        if (!CMSampleBufferGetNumSamples(s)) {
            CFRelease(s);
            continue;
        }
        double pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(s));
        CFRelease(s);
        if (!isfinite(pts) || fabs(pts - (double)n / _settings.fps) > 0.00004) return NO;
        n++;
    }
    return r.status == AVAssetReaderStatusCompleted && n == _written;
}

- (void)retainOutOfSpaceFiles {
    if (_writer.status != AVAssetWriterStatusFailed || !OutOfSpace(_writer.error)) return;
    // AVAssetWriter can remove a temporary sidecar when released. Only report
    // files that remain afterward, without treating them as a finished movie.
    _track = nil;
    _writer = nil;
    NSDictionary *output = [NSFileManager.defaultManager attributesOfItemAtPath:_temp.path error:NULL];
    if (_written && [output.fileType isEqual:NSFileTypeRegular] && output.fileSize) {
        _stagingPath = _privateDir;
        _privateDir = nil;
    } else
        self.failure = [self.failure stringByAppendingString:@"\nNo recording file could be saved."];
}

- (void)finish {
    if (_vt) {
        OSStatus rc = VTCompressionSessionCompleteFrames(_vt, kCMTimeInvalid);
        if (rc && !self.failure) self.failure = @"Encoder flush failed.";
        VTCompressionSessionInvalidate(_vt);
    }
    if (!_written || _written != _submitted || self.failure) {
        self.failure = self.failure ?: @"Incomplete sample count.";
        [self retainOutOfSpaceFiles];
        if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
        return;
    }
    [_track markAsFinished];
    if (_sound) {
        CMTime duration = CMTimeMake(_written, _settings.fps);
        int64_t end = CMTimeConvertScale(duration, AudioRate, kCMTimeRoundingMethod_Default).value;
        double deadline = Now() + 3;
        while (_sound.written < end && Now() < deadline && _writer.status == AVAssetWriterStatusWriting) {
            NSString *issue = [_sound drainTo:end];
            if (issue) {
                self.failure = issue;
                break;
            }
            if (_sound.written < end) usleep(1000);
        }
        if (_sound.written != end) {
            self.failure = self.failure ?: _writer.error.localizedDescription ?: @"Audio writer stalled.";
            [self retainOutOfSpaceFiles];
            if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
            return;
        }
        [_sound.input markAsFinished];
        [_writer endSessionAtSourceTime:duration];
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [_writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) ||
        _writer.status != AVAssetWriterStatusCompleted) {
        self.failure = _writer.error.localizedDescription ?: @"Mux timeout.";
        [self retainOutOfSpaceFiles];
        return;
    }
    if (![self validTimeline]) {
        self.failure = @"MP4 sample verification failed.";
        return;
    }
    // The movie has passed verification. A late filename collision should
    // cost neither writer its work. Both renames are exclusive and atomic.
    const char *source = _temp.fileSystemRepresentation;
    BOOL protected = chmod(source, 0600) == 0;
    if (protected && !renamex_np(source, _settings.path.fileSystemRepresentation, RENAME_EXCL)) return;
    NSString *name = [NSString stringWithFormat:@"clot-recovered-%@.mp4", NSUUID.UUID.UUIDString];
    NSString *alternate =
        [_settings.path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
    if (protected && !renamex_np(source, alternate.fileSystemRepresentation, RENAME_EXCL)) {
        _settings.path = alternate;
        return;
    }
    // If even the second rename fails, leave the take in its mode-0700
    // directory and tell the caller where it is. Never delete a verified take.
    _settings.path = _temp.path;
    _privateDir = nil;
    if (access(source, R_OK))
        self.failure =
            [NSString stringWithFormat:@"Cannot access the finished recording at %@.", _settings.path];
}

- (void)dealloc {
    if (_vt) {
        VTCompressionSessionInvalidate(_vt);
        CFRelease(_vt);
    }
    // AVAssetWriter can keep a sibling .sb- file while fast-start atoms are
    // relocated. Dispose of the writer before removing its private staging area.
    _track = nil;
    _writer = nil;
    if (_privateDir) [NSFileManager.defaultManager removeItemAtPath:_privateDir error:NULL];
}
@end
