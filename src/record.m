#import "clot.h"
#import "motion.h"
#import "audio.h"

@implementation Recorder {
    NSWindow *_window;
    Studio *_studio;
    SCStream *_stream;
    CVPixelBufferRef _latest;
    Movie *_movie;
    Renderer *_renderer;
    NSString *_failure;
    id _activity;
    NSStatusItem *_stopButton;
    CFMachPortRef _tap;
    CFRunLoopSourceRef _tapSource;
    uint32_t _target;
    pid_t _pid;
    uint64_t _clickSerial;
    CGRect _bounds;
    double _nextDraw;
    double _requested, _lastCheck, _firstSource, _lastSource, _worstGap, _clickTime;
    NSInteger _captured, _idle, _fresh, _lastCount, _late, _visible, _limit;
    CGPoint _aim, _focus;
    Spring _zoom, _panX, _panY, _mouseX, _mouseY;
    BOOL _active, _pointerVisible;
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (stream == self->_stream) self->_failure = error.localizedDescription;
    });
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sample
                   ofType:(SCStreamOutputType)type {
    if (stream != _stream) return;
    if (type != SCStreamOutputTypeScreen) {
        if (_active && _movie.submitted && !_failure)
            _failure = [_movie.sound capture:sample microphone:type == SCStreamOutputTypeMicrophone];
        return;
    }
    if (_done) return;
    NSArray *a = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, NO);
    NSNumber *status = a.firstObject[SCStreamFrameInfoStatus];
    if (status && (status.integerValue == SCFrameStatusIdle || status.integerValue == SCFrameStatusStarted)) {
        if (_active) _idle++;
        return;
    }
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (!pixels || !status || status.integerValue != SCFrameStatusComplete) {
        switch ((SCFrameStatus)status.integerValue) {
        case SCFrameStatusStopped:
            _failure = @"The selected source closed or stopped sharing.";
            break;
        case SCFrameStatusBlank:
            _failure = @"The screen went blank.";
            break;
        case SCFrameStatusSuspended:
            _failure = @"macOS suspended screen capture.";
            break;
        default:
            _failure = @"ScreenCaptureKit stopped sending usable frames.";
            break;
        }
        return;
    }
    if (_latest) CVPixelBufferRelease(_latest);
    _latest = CVPixelBufferRetain(pixels);
    if (!_active) return;
    double now = Now();
    if (!_captured)
        _firstSource = now;
    else
        _worstGap = fmax(_worstGap, now - _lastSource);
    _lastSource = now;
    _captured++;
}

- (void)stopFromMenu:(id)sender {
    _done = YES;
}

- (void)releaseCapture {
    _active = NO;
    if (_tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
        CFRelease(_tapSource);
        _tapSource = NULL;
    }
    if (_tap) {
        CFMachPortInvalidate(_tap);
        CFRelease(_tap);
        _tap = NULL;
    }
    if (_stopButton) {
        [NSStatusBar.systemStatusBar removeStatusItem:_stopButton];
        _stopButton = nil;
    }
    SCStream *stream = _stream;
    _stream = nil;
    if (stream) {
        __block BOOL done = NO;
        [stream stopCaptureWithCompletionHandler:^(NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                done = YES;
            });
        }];
        WaitFor(2, ^{
            return done;
        });
    }
    if (_latest) {
        CVPixelBufferRelease(_latest);
        _latest = NULL;
    }
    [_window orderOut:nil];
    [_window close];
    _window = nil;
    if (_activity) {
        [NSProcessInfo.processInfo endActivity:_activity];
        _activity = nil;
    }
}

- (NSString *)openStream {
    if (_settings.demo) {
        _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(32, 48, DemoW, DemoH)
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
        _window.releasedWhenClosed = NO;
        _window.animationBehavior = NSWindowAnimationBehaviorNone;
        _window.ignoresMouseEvents = YES;
        _studio = [[Studio alloc] initWithFrame:NSMakeRect(0, 0, DemoW, DemoH)];
        _window.contentView = _studio;
        _studio.wantsLayer = YES;
        [_studio advance:0];
        // macOS stops delivering frames once a window is completely covered.
        _window.level = NSFloatingWindowLevel;
        [_window orderFrontRegardless];
        [_window display];
        [CATransaction flush];
        Pump(.075);
        NSString *why = nil;
        SCShareableContent *content = Discover(YES, &why);
        if (!content) return why;
        for (SCWindow *w in content.windows)
            if (w.windowID == _window.windowNumber) {
                _settings.window = w;
                break;
            }
    }
    SCContentFilter *filter = nil;
    if (_settings.display && _settings.screen) {
        _bounds = _settings.screen.frame;
        filter = [[SCContentFilter alloc] initWithDisplay:_settings.screen excludingWindows:@[]];
    } else if (_settings.window) {
        _target = _settings.window.windowID;
        _pid = _settings.window.owningApplication.processID;
        _bounds = _settings.window.frame;
        filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:_settings.window];
    }
    if (!filter || _bounds.size.width < 2 || _bounds.size.height < 2)
        return @"The selected source is unavailable.";
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    double scale =
        fmin(fmax(1, filter.pointPixelScale), fmin(4608 / _bounds.size.width, 2592 / _bounds.size.height));
    cfg.width = MAX(2, round(_bounds.size.width * scale));
    cfg.height = MAX(2, round(_bounds.size.height * scale));
    cfg.pixelFormat = kCVPixelFormatType_32BGRA;
    cfg.colorSpaceName = kCGColorSpaceSRGB;
    cfg.showsCursor = NO;
    cfg.showMouseClicks = NO;
    cfg.capturesAudio = (_settings.audio & AudioSystem) != 0;
    cfg.captureMicrophone = (_settings.audio & AudioMic) != 0;
    if (cfg.capturesAudio) {
        cfg.sampleRate = AudioRate;
        cfg.channelCount = 2;
    }
    cfg.queueDepth = 4;
    cfg.ignoreShadowsSingleWindow = YES;
    cfg.ignoreGlobalClipSingleWindow = YES;
    cfg.includeChildWindows = NO;
    cfg.scalesToFit = YES;
    cfg.preservesAspectRatio = NO; // Recompute the letterbox from live window geometry.
    cfg.minimumFrameInterval = kCMTimeZero;
    cfg.streamName = @"clot";
    if (ClotInterrupted) return @"Recording cancelled before start.";
    _stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
    NSError *attach = nil;
    if (![_stream addStreamOutput:self
                             type:SCStreamOutputTypeScreen
               sampleHandlerQueue:dispatch_get_main_queue()
                            error:&attach])
        return attach.localizedDescription ?: @"Could not attach screen output.";
    if (cfg.capturesAudio && ![_stream addStreamOutput:self
                                                  type:SCStreamOutputTypeAudio
                                    sampleHandlerQueue:dispatch_get_main_queue()
                                                 error:&attach])
        return attach.localizedDescription ?: @"Could not attach system audio.";
    if (cfg.captureMicrophone && ![_stream addStreamOutput:self
                                                      type:SCStreamOutputTypeMicrophone
                                        sampleHandlerQueue:dispatch_get_main_queue()
                                                     error:&attach])
        return attach.localizedDescription ?: @"Could not attach microphone.";
    __block NSError *issue = nil;
    [_stream startCaptureWithCompletionHandler:^(NSError *e) {
        if (e)
            dispatch_async(dispatch_get_main_queue(), ^{
                issue = e;
            });
    }];
    WaitFor(5, ^BOOL {
        return self->_latest || issue || self->_failure || ClotInterrupted;
    });
    if (ClotInterrupted) return @"Recording cancelled before start.";
    if (issue || _failure || !_latest)
        return issue.localizedDescription ?: _failure ?: @"No complete screen frame. Check the Mac is awake and unlocked.";
    return nil;
}

// The system pointer is sampled only for human takes. Both the current hit
// window and the event location must belong to the selected source.
- (CGPoint)normalized:(CGPoint)p {
    if (!CGRectContainsPoint(_bounds, p)) return CGPointMake(-1, -1);
    if (_target) {
        NSPoint cocoa = NSMakePoint(p.x, NSMaxY(NSScreen.screens.firstObject.frame) - p.y);
        if ([NSWindow windowNumberAtPoint:cocoa belowWindowWithWindowNumber:0] != _target)
            return CGPointMake(-1, -1);
    }
    return CGPointMake((p.x - _bounds.origin.x) / _bounds.size.width,
                       (p.y - _bounds.origin.y) / _bounds.size.height);
}

static CGEventRef Click(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *ctx) {
    Recorder *r = (__bridge Recorder *)ctx;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (r->_tap) CGEventTapEnable(r->_tap, true);
    } else if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown) {
        CGPoint p = [r normalized:CGEventGetLocation(event)];
        if (p.x >= 0) [r cue:p click:YES];
    }
    return event;
}

- (void)observe {
    if (_settings.human && CGPreflightListenEventAccess()) {
        CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventRightMouseDown);
        _tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly, mask,
                                Click, (__bridge void *)self);
        if (_tap) {
            _tapSource = CFMachPortCreateRunLoopSource(NULL, _tap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
            CGEventTapEnable(_tap, true);
        }
    }
    if (_settings.human && !_tap)
        _clickSerial =
            CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseDown);
    _stopButton = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = _stopButton.button;
    button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    button.title = @"◼ Stop clot  00:00:00";
    button.accessibilityLabel = @"Stop clot recording";
    button.toolTip = @"Stop recording · minutes, seconds, frames";
    button.target = self;
    button.action = @selector(stopFromMenu:);
}

- (NSDictionary *)begin:(Settings *)settings {
    _requested = Now();
    _settings = settings;
    _limit = settings.duration > 0 ? MAX(1, llround(settings.duration * settings.fps)) : 0;
    NSActivityOptions options = NSActivityUserInitiated | NSActivityIdleDisplaySleepDisabled;
    _activity = [NSProcessInfo.processInfo beginActivityWithOptions:options reason:@"Recording video"];
    PrepareApp();
    _renderer = [[Renderer alloc] initWithBlur:settings.blur];
    if (!_renderer) _failure = @"Could not initialize Metal or the requested blur regions.";
    if (!_failure) _movie = [[Movie alloc] initWithSettings:settings];
    if (!_failure) _failure = _movie.failure ?: [self openStream];
    if (_failure) {
        [self releaseCapture];
        return Problem(_failure);
    }
    _aim = CGPointMake(-1, -1);
    _zoom.value = 1;
    _clickTime = -100;
    _lastCount = -1;
    [self observe];
    // The first half-second of AppKit status-item animation can throttle
    // main-queue deliveries. Keep it outside both presentation timelines.
    Pump(.55);
    if (ClotInterrupted) {
        [self releaseCapture];
        return Problem(@"Recording cancelled before start.");
    }
    _start = Now();
    _movie.sound.origin = CMTimeMakeWithSeconds(_start, 1000000000);
    if (_limit && _movie.sound) _movie.sound.stop = llround((double)_limit * AudioRate / settings.fps);
    _lastCheck = _start;
    _active = YES;
    [self tick];
    if (_failure || _movie.failure) return [self end];
    _summary = [@{
        @"backend" : @"ScreenCaptureKit",
        @"path" : settings.path,
        @"window_id" : @(_target),
        @"width" : @(settings.width),
        @"height" : @(settings.height),
        @"fps" : @(settings.fps),
        @"codec" : settings.hevc ? @"hevc" : @"h264",
        @"hardware" : @(_movie.hardware),
        @"recording_id" : NSUUID.UUID.UUIDString,
        @"input" : _studio ? @"demo"
        : settings.human   ? (_tap ? @"event_tap" : @"mouse_counter")
                           : (settings.agent ? @"cues" : @"hidden")
    } mutableCopy];
    if (settings.audio) _summary[@"audio"] = AudioModes()[settings.audio];
    return _summary;
}

- (void)cue:(CGPoint)p click:(BOOL)click {
    _aim = p;
    if (!_pointerVisible || click) {
        _mouseX = (Spring){p.x, 0};
        _mouseY = (Spring){p.y, 0};
    }
    if (click) {
        _clicks++;
        _clickTime = (double)_movie.submitted / _settings.fps;
        _focus = p;
    }
}

- (void)samplePointer {
    if (_studio) {
        [self cue:_studio.pointer click:_studio.clicks > _clicks];
    } else if (_settings.human) {
        CGEventRef event = CGEventCreate(NULL);
        CGPoint p = event ? [self normalized:CGEventGetLocation(event)] : CGPointMake(-1, -1);
        if (event) CFRelease(event);
        uint64_t serial = _tap ? _clickSerial
                               : CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState,
                                                                  kCGEventLeftMouseDown);
        [self cue:p click:(serial != _clickSerial && p.x >= 0)];
        _clickSerial = serial;
    }
}

- (void)tick {
    if (!_active || _done) return;
    if (_movie.sound) [_movie flushAudio];
    if (_failure || _movie.failure) {
        _done = YES;
        return;
    }
    double now = Now(), elapsed = now - _start, dt = 1.0 / _settings.fps;
    if (_limit && _movie.submitted >= _limit) {
        _done = elapsed >= _limit * dt;
        return;
    }
    // Let the real AppKit canvas animate independently of the output clock.
    // Coalesce missed drawing deadlines instead of queueing obsolete views.
    if (_studio && elapsed >= _nextDraw) {
        double rate = _settings.fps * 1.5;
        _nextDraw = (floor(elapsed * rate) + 1) / rate;
        [_studio advance:elapsed];
        [_studio display];
        [CATransaction flush];
    }
    double t = _movie.submitted * dt;
    if (elapsed < t) return;
    // Let an active source finish a pending delivery before reusing a frame.
    // Keep servicing the run loop and never move the next frame's deadline.
    if (_captured == _lastCount && now - _lastSource < .065 && elapsed < t + fmin(.006, dt * .36)) return;
    if (elapsed - t > dt) _late++;
    if (elapsed - t > 1.5) {
        _failure = @"Cannot maintain the requested rate. Try a lower resolution or frame rate.";
        _done = YES;
        return;
    }
    if (now - _lastCheck > .10) {
        _lastCheck = now;
        if (ScreenLocked()) _failure = @"The screen was locked during capture.";
        if (_target && !_studio) {
            _bounds = Bounds(_target, _pid);
            if (CGRectIsEmpty(_bounds)) _failure = @"The selected window closed or left the screen.";
        }
        if (_studio && now - (_lastSource ?: _start) > 1.25)
            _failure = @"The demo stopped receiving live window frames.";
        if (_failure) {
            _done = YES;
            return;
        }
    }
    // Keep the frame clock and the local stop control visible during agent
    // recordings too. A single-window capture never contains the menu bar.
    NSInteger frame = _movie.submitted, seconds = frame / _settings.fps;
    _stopButton.button.title = [NSString
        stringWithFormat:@"◼ Stop clot%@  %02ld:%02ld:%02ld", _settings.audio & AudioMic ? @" + mic" : @"",
                         (long)(seconds / 60), (long)(seconds % 60), (long)(frame % _settings.fps)];
    [self samplePointer];
    double w = _settings.width, h = _settings.height;
    double factor = fmin(.89 * w / _bounds.size.width, .855 * h / _bounds.size.height);
    double bw = round(factor * _bounds.size.width), bh = round(factor * _bounds.size.height);
    double age = t - _clickTime, amount = age < 1.38 ? .46 : 0;
    Scene c = {.box = CGRectMake(round((w - bw) / 2), round((h - bh) / 2), bw, bh),
               .theme = _settings.theme,
               .clickAge = age,
               .focus = _focus,
               .cursor = CGPointMake(-1, -1)};
    c.zoom = Step(&_zoom, 1 + amount, 10.6, dt);
    c.pan = CGPointMake(Step(&_panX, amount * Framing(_focus.x), 10.6, dt),
                        Step(&_panY, amount * VerticalFraming(_focus.y), 10.6, dt));
    _pointerVisible = _aim.x >= 0;
    if (_pointerVisible) {
        c.cursor = CGPointMake(Step(&_mouseX, _aim.x, 49, dt), Step(&_mouseY, _aim.y, 49, dt));
    }
    if (![_movie append:^BOOL(CVPixelBufferRef output) {
            return [self->_renderer paint:c from:self->_latest to:output];
        }]) {
        _done = YES;
        return;
    }
    if (_pointerVisible) _visible++;
    if (_captured != _lastCount) _fresh++;
    _lastCount = _captured;
}

- (NSDictionary *)end {
    double stopped = Now();
    _done = YES;
    // Give in-flight packets a bounded chance to cover the last video frame.
    // Do not admit sound recorded beyond an early manual stop.
    AudioMix *mix = _movie.sound;
    if (mix) {
        mix.stop = llround(fmin(stopped - _start, (double)_movie.submitted / _settings.fps) * AudioRate);
        if (!_failure && !_movie.failure)
            WaitFor(.25, ^BOOL {
                return mix.complete || self->_failure || self->_movie.failure;
            });
    }
    [self releaseCapture];
    // A vanished source stops sampling immediately. Keep any frames already
    // accepted by a healthy encoder and explicitly mark the shorter result.
    if (_failure && (!_summary || !_movie.submitted))
        _movie.failure = _failure;
    else if (_failure)
        _summary[@"warning"] = _failure;
    [_movie finish];
    if (_movie.failure) {
        if (_movie.stagingPath) return @{@"error" : _movie.failure, @"staging_path" : _movie.stagingPath};
        return Problem(_movie.failure);
    }
    if (![_settings.path isEqual:_summary[@"path"]]) {
        _summary[@"requested_path"] = _summary[@"path"];
        _summary[@"path"] = _settings.path;
        _summary[@"recovered"] = @YES;
    }
    NSInteger n = _movie.written;
    if (mix) {
        NSDictionary *captured = mix.capturedFrames;
        _summary[@"audio_frames"] = captured;
        // A valid AAC timeline can contain inserted silence. Surface a
        // missing source or material loss even when the file is playable.
        int64_t minimum = MAX(1, mix.stop - MIN(AudioRate / 10, mix.stop * 15 / 100));
        if (!_summary[@"warning"]) {
            if ((_settings.audio & AudioMic) && [captured[@"mic"] longLongValue] < minimum)
                _summary[@"warning"] = @"Microphone samples were missing. Gaps were filled with silence.";
            else if ((_settings.audio & AudioSystem) && [captured[@"system"] longLongValue] < minimum)
                _summary[@"warning"] = @"System audio samples were missing. Gaps were filled with silence.";
        }
    }
    if (_movie.stoppedForSpace) {
        NSString *warning = @"Stopped early to leave disk space for finishing the recording.";
        if (_summary[@"warning"]) warning = [warning stringByAppendingFormat:@" %@", _summary[@"warning"]];
        _summary[@"warning"] = warning;
    }
    double capSpan = _lastSource - _firstSource, encSpan = _movie.lastOutput - _movie.firstOutput;
    NSNumber *bytes = [NSFileManager.defaultManager attributesOfItemAtPath:_settings.path
                                                                     error:NULL][NSFileSize];
    [_summary addEntriesFromDictionary:@{
        @"frames" : @(n),
        @"duration_s" : @((double)n / _settings.fps),
        @"bytes" : bytes ?: @0,
        @"capture_frames" : @(_captured),
        @"fresh_output_frames" : @(_fresh),
        @"reused_frames" : @(n - _fresh),
        @"idle_samples" : @(_idle),
        @"late_by_frame" : @(_late),
        @"clicks" : @(_clicks),
        @"pointer_frames" : @(_visible),
        @"capture_span_s" : @(capSpan),
        @"capture_fps" : capSpan > 0 ? @((_captured - 1) / capSpan) : NSNull.null,
        @"largest_source_gap_ms" : @(1000 * _worstGap),
        @"encode_span_s" : @(encSpan),
        @"encode_fps" : encSpan > 0 ? @((n - 1) / encSpan) : NSNull.null,
        @"mean_submit_to_mux_ms" : @(1000 * _movie.totalEncode / n),
        @"max_submit_to_mux_ms" : @(1000 * _movie.worstEncode),
        @"record_s" : @(stopped - _start),
        @"finalize_s" : @(Now() - stopped),
        @"wall_s" : @(Now() - _requested)
    }];
    return _summary;
}
@end
