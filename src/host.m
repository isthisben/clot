#import "clot.h"
#import <AVFoundation/AVFoundation.h>
#import <fcntl.h>
#import <poll.h>
#import <signal.h>
#import <sys/stat.h>
#import <unistd.h>

// A standalone command has no .app bundle to carry its microphone usage string.
__attribute__((used, section("__TEXT,__info_plist"))) static const char Info[] =
    "<plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>com.isthisben.clot</string>"
    "<key>NSMicrophoneUsageDescription</key>"
    "<string>Record the default microphone in a local MP4 when mic or both is selected.</string>"
    "</dict></plist>";

static NSString *MicrophoneStatus(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
    case AVAuthorizationStatusAuthorized:
        return @"authorized";
    case AVAuthorizationStatusDenied:
        return @"denied";
    case AVAuthorizationStatusRestricted:
        return @"restricted";
    default:
        return @"not_determined";
    }
}

static NSString *CheckMicrophone(BOOL server) {
    // MCP must never block stdio or trigger a privacy prompt on the user's behalf.
    if (server && ![MicrophoneStatus() isEqual:@"authorized"])
        return @"Microphone access is not authorized. Run clot demo --mic from this host to request it.";
    if ([MicrophoneStatus() isEqual:@"not_determined"]) {
        __block BOOL answered = NO;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                 completionHandler:^(BOOL granted) {
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                         answered = YES;
                                     });
                                 }];
        WaitFor(30, ^BOOL {
            return answered || ClotInterrupted;
        });
    }
    if (![MicrophoneStatus() isEqual:@"authorized"])
        return @"Allow this host in System Settings → Privacy & Security → Microphone, then retry.";
    if (![AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio])
        return @"No default microphone is available.";
    return nil;
}

// Serialized on the main thread. The event tap, stream deliveries, UI and
// request loop all share the same owner. Only Movie sees encoder callbacks.
static Recorder *active;
static NSDictionary *completed;
static NSData *slot, *pendingID;
static NSString *outputDir, *allowedApp;
static uint32_t allowedID;
static pid_t allowedPID;
static double expires;

static void Interrupt(int sig) {
    ClotInterrupted = 1;
}
static NSData *JSON(id object) {
    return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
}
static void PrintJSON(NSDictionary *d) {
    NSData *data = JSON(d);
    fwrite(data.bytes, 1, data.length, stdout);
    putchar('\n');
    fflush(stdout);
}
static BOOL Keys(NSDictionary *args, NSArray *allowed) {
    for (NSString *key in args)
        if (![allowed containsObject:key]) return NO;
    return YES;
}
static BOOL WindowID(id n) {
    return Number(n) && [n doubleValue] >= 1 && [n doubleValue] <= UINT32_MAX &&
           [n doubleValue] == [n unsignedIntValue];
}
static BOOL Allowed(SCWindow *window) {
    if (allowedApp) return MatchApp(window, allowedApp);
    return allowedID && allowedID == window.windowID && allowedPID == window.owningApplication.processID &&
           (!expires || Now() <= expires);
}
static NSString *BindWindow(NSNumber *wid) {
    NSString *issue = nil;
    NSArray *windows = Windows(Discover(NO, &issue));
    if (issue) return issue;
    for (SCWindow *w in windows)
        if (w.windowID == wid.unsignedIntValue) {
            allowedID = w.windowID;
            allowedPID = w.owningApplication.processID;
            return nil;
        }
    return @"The allowed window is unavailable. Run clot windows to find its current ID.";
}
static NSDictionary *List(BOOL server, BOOL pick) {
    if (server && !pick && !allowedApp && (!allowedID || (expires && Now() > expires))) {
        return @{
            @"windows" : @[],
            @"hint" : @"Call list_windows with pick=true for a local choice, or launch clot mcp with "
                      @"--allow-app or --allow-window."
        };
    }
    NSString *issue = nil;
    NSArray *windows = Windows(Discover(NO, &issue));
    if (issue) return Problem(issue);
    if (server && pick) {
        if (allowedApp || (allowedID && !expires)) return Problem(@"This server has a fixed local scope.");
        allowedID = 0;
        allowedPID = 0;
        SCWindow *w = Choose(windows, YES, &issue);
        if (!w) return Problem(issue);
        allowedID = w.windowID;
        allowedPID = w.owningApplication.processID;
        expires = Now() + 300;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (SCWindow *w in windows)
        if (!server || Allowed(w)) [result addObject:Describe(w)];
    return @{@"windows" : result};
}

static NSString *Output(NSString *name, BOOL server, NSString **issue) {
    if (!name) {
        NSDateFormatter *fmt = [NSDateFormatter new];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyyMMdd-HHmmss";
        name = [NSString stringWithFormat:@"clot-%@-%@.mp4", [fmt stringFromDate:NSDate.date],
                                          [NSUUID.UUID.UUIDString substringToIndex:6].lowercaseString];
    }
    if (![name isKindOfClass:NSString.class] || ![name.pathExtension.lowercaseString isEqual:@"mp4"] ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
        *issue = @"Use a new filename ending in .mp4.";
        return nil;
    }
    if (server && ([name containsString:@"/"] || [name hasPrefix:@"~"])) {
        *issue = @"Pass a filename only. The MCP output directory is chosen locally.";
        return nil;
    }
    if (!server) name = name.stringByExpandingTildeInPath;
    NSString *path = name.isAbsolutePath ? name : [outputDir stringByAppendingPathComponent:name];
    NSString *parent = path.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:parent isDirectory:&isDir] || !isDir ||
        (server && ![parent isEqual:outputDir])) {
        *issue = @"The output directory must already exist and be accessible.";
        return nil;
    }
    path = [parent stringByAppendingPathComponent:path.lastPathComponent];
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0 || errno != ENOENT) {
        *issue = @"Output already exists or is inaccessible. Choose another .mp4 file.";
        return nil;
    }
    return path;
}

static NSDictionary *Start(NSDictionary *args, BOOL server, BOOL oneShot) {
    if (active || pendingID) return Problem(@"A recording is already active.");
    if (server &&
        !Keys(args, oneShot
                        ? @[ @"window_id", @"fps", @"res", @"theme", @"duration", @"codec", @"audio", @"blur", @"out" ]
                        : @[
                              @"demo", @"window_id", @"fps", @"res", @"theme", @"duration", @"codec",
                              @"audio", @"blur", @"out"
                          ]))
        return Problem(@"Unexpected recording option.");
    Settings *s = [Settings new];
    NSNumber *fps = args[@"fps"] ?: @60;
    NSNumber *duration = args[@"duration"] ?: (oneShot ? @10 : (server ? @120 : nil));
    NSString *res = args[@"res"] ?: @"1080p", *theme = args[@"theme"] ?: @"blood",
             *codec = args[@"codec"] ?: @"h264";
    if (!Number(fps) || fps.doubleValue != fps.intValue || fps.intValue < 1 || fps.intValue > 60)
        return Problem(@"FPS must be an integer from 1 to 60.");
    if (duration &&
        (!Number(duration) || duration.doubleValue < .1 || duration.doubleValue > (server ? 600 : 86400)))
        return Problem(server ? @"Duration must be 0.1–600 seconds."
                              : @"Duration must be 0.1–86400 seconds.");
    if (![@[ @"1080p", @"4k" ] containsObject:res]) return Problem(@"Resolution must be 1080p or 4k.");
    if (![@[ @"blood", @"minimal", @"macos" ] containsObject:theme])
        return Problem(@"Theme must be blood, minimal or macos.");
    if (![@[ @"h264", @"hevc" ] containsObject:codec]) return Problem(@"Codec must be h264 or hevc.");
    NSUInteger audio = [AudioModes() indexOfObject:args[@"audio"] ?: @"none"];
    if (audio == NSNotFound) return Problem(@"Audio must be none, system, mic or both.");
    s.audio = (AudioMode)audio;
    s.blur = args[@"blur"];
    s.width = [res isEqual:@"4k"] ? 3840 : 1920;
    s.height = s.width * 9 / 16;
    s.fps = fps.intValue;
    s.duration = duration.doubleValue;
    s.hevc = [codec isEqual:@"hevc"];
    s.theme = [theme isEqual:@"minimal"] ? Minimal : ([theme isEqual:@"macos"] ? MacOS : Blood);
    NSNumber *wid = args[@"window_id"];
    s.display = !server && [args[@"display"] boolValue];
    s.demo = (oneShot && !wid) || args[@"demo"] == (__bridge id)kCFBooleanTrue;
    if (server &&
        ((wid && !WindowID(wid)) || (args[@"demo"] && !s.demo) || (s.demo && wid) || (!wid && !s.demo)))
        return Problem(@"Choose exactly one approved window_id or demo=true.");
    s.agent = server;
    s.human = !server && !s.demo && ![args[@"no-pointer"] boolValue];
    NSString *issue = nil;
    s.path = Output(args[@"out"], server, &issue);
    if (!s.path) return Problem(issue);
    if (ScreenLocked()) return Problem(@"Unlock the Mac, then try again.");
    if (!s.demo) {
        SCShareableContent *content = Discover(NO, &issue);
        if (!content) return Problem(issue);
        if (s.display) {
            for (SCDisplay *d in content.displays)
                if (d.displayID == CGMainDisplayID()) s.screen = d;
            if (!s.screen) return Problem(@"The main display is unavailable.");
        } else {
            NSArray *windows = Windows(content);
            if (server) {
                for (SCWindow *w in windows)
                    if (w.windowID == wid.unsignedIntValue && Allowed(w)) s.window = w;
                if (!s.window)
                    return Problem(@"Window unavailable or outside local scope. Use list_windows first.");
            } else {
                s.window = Select(windows, args[@"window"], &issue);
                if (!s.window) return Problem(issue);
            }
        }
    }
    if ((s.audio & AudioMic) && (issue = CheckMicrophone(server))) return Problem(issue);
    if (ClotInterrupted) return Problem(@"Recording cancelled before start.");
    active = [Recorder new];
    NSDictionary *result = [active begin:s];
    if (result[@"error"])
        active = nil;
    else {
        completed = nil;
        // A picker choice authorizes exactly one take. A local command-line
        // allowlist, by contrast, persists until the host exits.
        if (server && wid && expires) {
            allowedID = 0;
            allowedPID = 0;
            expires = 0;
        }
    }
    return result;
}

static NSDictionary *Stop(void) {
    if (active) {
        completed = [active end];
        active = nil;
    }
    return completed ?: Problem(@"No recording in this session.");
}
static void Service(void) {
    if (!active) return;
    @autoreleasepool {
        Pump(.001);
        for (int i = 0; i < 8; i++) {
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                untilDate:NSDate.distantPast
                                                   inMode:NSDefaultRunLoopMode
                                                  dequeue:YES];
            if (!event) break;
            [NSApp sendEvent:event];
        }
        [active tick];
        if (active.done || ClotInterrupted) Stop();
    }
}

static NSDictionary *Command(NSString *op, NSDictionary *a, NSData *rpcID) {
    if (![a isKindOfClass:NSDictionary.class]) return Problem(@"Expected an object for arguments.");
    if ([op isEqual:@"list_windows"]) {
        if (active) return Problem(@"Finish the active take before changing window selection.");
        if (!Keys(a, @[ @"pick" ]) ||
            (a[@"pick"] && a[@"pick"] != (id)kCFBooleanTrue && a[@"pick"] != (id)kCFBooleanFalse))
            return Problem(@"Expected an optional pick boolean.");
        return List(YES, [a[@"pick"] boolValue]);
    }
    if ([op isEqual:@"stop_recording"]) return a.count ? Problem(@"Stop takes no arguments.") : Stop();
    if ([op isEqual:@"move_cursor"] || [op isEqual:@"click_cue"]) {
        if (!active || active.settings.demo) return Problem(@"Cues require an active external window.");
        NSNumber *x = a[@"x"], *y = a[@"y"];
        if (a.count != 2 || !Number(x) || !Number(y) || x.doubleValue < 0 || x.doubleValue > 1 ||
            y.doubleValue < 0 || y.doubleValue > 1)
            return Problem(@"Expected normalized x and y, each between 0 and 1.");
        [active cue:CGPointMake(x.doubleValue, y.doubleValue) click:[op isEqual:@"click_cue"]];
        return @{@"clicks" : @(active.clicks)};
    }
    BOOL oneShot = [op isEqual:@"record_demo"];
    if (!oneShot && ![op isEqual:@"start_recording"]) return Problem(@"Unknown tool.");
    NSDictionary *answer = Start(a, YES, oneShot);
    // Defer only this response. The Blood loop can still serve pings, cues,
    // manual stop and cancellation while the camera runs.
    if (oneShot && !answer[@"error"]) {
        pendingID = rpcID;
        return nil;
    }
    return answer;
}

static int Doctor(BOOL json) {
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *version =
        [NSString stringWithFormat:@"%ld.%ld.%ld", os.majorVersion, os.minorVersion, os.patchVersion];
    BOOL screen = CGPreflightScreenCaptureAccess(), ax = AXIsProcessTrusted();
    BOOL listen = CGPreflightListenEventAccess(), ready = !ScreenLocked();
    BOOL h264 = HardwareAvailable(NO), hevc = HardwareAvailable(YES);
    if (json)
        PrintJSON(@{
            @"macos" : version,
            @"screen_recording" : @(screen),
            @"microphone" : MicrophoneStatus(),
            @"accessibility" : @(ax),
            @"listen_events" : @(listen),
            @"unlocked" : @(ready),
            @"hardware_h264" : @(h264),
            @"hardware_hevc" : @(hevc)
        });
    else {
        printf("macOS %s  ·  Apple Silicon\n", version.UTF8String);
        puts(screen ? "✓ Screen Recording"
                    : "! Screen Recording — Allow your host in Privacy & Security → Screen & System Audio "
                      "Recording, then relaunch.");
        puts(
            ax ? "✓ Accessibility"
               : "· Accessibility off — Optional for clot. Manage it in Privacy & Security → Accessibility.");
        puts(listen ? "✓ Pointer events"
                    : "· Using the mouse counter — Allow Input Monitoring for "
                      "precise clicks.");
        printf("· Microphone (optional) — %s\n", MicrophoneStatus().UTF8String);
        puts(ready ? "✓ Unlocked session" : "! Session locked — Unlock this Mac before capture.");
        puts(h264 ? "✓ VideoToolbox hardware H.264"
                  : "! H.264 — Close other encoders and retry on an Apple Silicon Mac.");
        puts(hevc ? "✓ VideoToolbox hardware HEVC" : "· Optional HEVC unavailable — Use --codec h264.");
    }
    return screen && ready && h264 ? 0 : 1;
}

static NSString *Rate(id value) {
    return Number(value) ? [NSString stringWithFormat:@"%.2f", [value doubleValue]] : @"idle";
}
static int Human(NSString *op, NSDictionary *args) {
    BOOL json = [args[@"json"] boolValue];
    if ([op isEqual:@"doctor"]) return Doctor(json);
    if (args[@"again"] || args[@"remember"]) {
        fprintf(stderr, "clot: --again and --remember are for Linux. Choose a window with --window or --allow-window.\n");
        return 1;
    }
    if ([op isEqual:@"mcp"]) {
        allowedApp = args[@"allow-app"];
        if (args[@"allow-window"]) {
            NSString *why = BindWindow(args[@"allow-window"]);
            if (why) {
                fprintf(stderr, "clot: %s\n", why.UTF8String);
                return 1;
            }
        }
        return 0;
    }
    NSDictionary *r = nil;
    BOOL listing = [op isEqual:@"windows"];
    if (listing)
        r = List(NO, NO);
    else {
        r = Start(args, NO, [op isEqual:@"demo"]);
        if (active) {
            if (!json)
                fprintf(stderr, "● Recording %d×%d at %d fps  ·  Ctrl-C to finish\n", active.settings.width,
                        active.settings.height, active.settings.fps);
            while (active)
                Service();
            r = completed;
        }
    }
    if (json)
        PrintJSON(r);
    else if (r[@"error"]) {
        fprintf(stderr, "clot: %s\n", [r[@"error"] UTF8String]);
        if (r[@"staging_path"])
            fprintf(stderr, "clot: Unfinished recording files are at %s. They may not be playable.\n",
                    [r[@"staging_path"] UTF8String]);
    } else if (listing) {
        printf("%-9s %-22s %-13s %s\n", "ID", "APP", "SIZE (pt)", "TITLE");
        for (NSDictionary *row in r[@"windows"]) {
            NSString *size = [NSString stringWithFormat:@"%@×%@", row[@"width"], row[@"height"]];
            printf("%-9u %-22s %-14s %s\n", [row[@"window_id"] unsignedIntValue],
                   OneLine(row[@"app"], 21).UTF8String, size.UTF8String,
                   OneLine(row[@"title"], 76).UTF8String);
        }
    } else {
        if ([r[@"recovered"] boolValue])
            fprintf(stderr, "clot: requested path unavailable. Saved the recording at a recovery path.\n");
        if (r[@"warning"])
            fprintf(stderr, "clot: saved a partial recording. %s\n", [r[@"warning"] UTF8String]);
        NSString *capture = [r[@"fresh_output_frames"] integerValue] <= 1 ? @"idle" : Rate(r[@"capture_fps"]);
        printf("✓ %s\n  %.2f s  ·  %d×%d  ·  %s capture / %s encode fps  ·  %.2f MB\n",
               [r[@"path"] UTF8String], [r[@"duration_s"] doubleValue], [r[@"width"] intValue],
               [r[@"height"] intValue], capture.UTF8String, Rate(r[@"encode_fps"]).UTF8String,
               [r[@"bytes"] doubleValue] / 1e6);
    }
    return r[@"error"] ? 1 : 0;
}

uint8_t clot_cli(const void *name, size_t n, const void *bytes, size_t len) {
    @autoreleasepool {
        signal(SIGINT, Interrupt);
        signal(SIGTERM, Interrupt);
        signal(SIGPIPE, SIG_IGN);
        // Finish a take on terminal disconnect, but respect nohup's inherited SIG_IGN.
        struct sigaction hup;
        if (sigaction(SIGHUP, NULL, &hup) == 0 && hup.sa_handler == SIG_DFL)
            signal(SIGHUP, Interrupt);
        NSString *op = [[NSString alloc] initWithBytes:name length:n encoding:NSUTF8StringEncoding];
        NSDictionary *args = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:len]
                                                             options:0
                                                               error:NULL];
        if (!args) {
            fprintf(stderr, "clot: invalid command options\n");
            return 2;
        }
        NSString *cwd = NSFileManager.defaultManager.currentDirectoryPath;
        NSString *folder = [args[@"output-dir"] stringByExpandingTildeInPath] ?: cwd;
        if (!folder.isAbsolutePath) folder = [cwd stringByAppendingPathComponent:folder];
        outputDir = folder.stringByResolvingSymlinksInPath;
        BOOL dir = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:outputDir isDirectory:&dir] || !dir) {
            fprintf(stderr, "clot: output directory does not exist\n");
            return 2;
        }
        return (uint8_t)Human(op, args);
    }
}

uint64_t clot_execute(const void *name, size_t n, const void *bytes, size_t len, const void *request,
                      size_t size) {
    @autoreleasepool {
        NSString *op = [[NSString alloc] initWithBytes:name length:n encoding:NSUTF8StringEncoding];
        NSDictionary *args = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:len]
                                                             options:0
                                                               error:NULL];
        NSDictionary *answer = Command(op, args, [NSData dataWithBytes:request length:size]);
        slot = answer ? JSON(answer) : nil;
        return slot.length;
    }
}
// Backpressure must never pin the camera, the local stop button or the
// time limit. Bound a reply to two seconds and keep servicing capture.
uint8_t clot_send(const uint8_t *bytes, size_t count) {
    int flags = fcntl(STDOUT_FILENO, F_GETFL);
    if (flags < 0 || fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) < 0) return 1;
    double deadline = Now() + 2;
    size_t off = 0;
    while (off < count && !ClotInterrupted && Now() < deadline) {
        ssize_t sent = write(STDOUT_FILENO, bytes + off, count - off);
        if (sent > 0) {
            off += sent;
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        if (sent >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) break;
        Service();
        struct pollfd fd = {.fd = STDOUT_FILENO, .events = POLLOUT};
        int rc = poll(&fd, 1, active ? 2 : 25);
        if ((rc < 0 && errno != EINTR) || (rc > 0 && (fd.revents & (POLLERR | POLLHUP | POLLNVAL)))) break;
    }
    fcntl(STDOUT_FILENO, F_SETFL, flags);
    return off == count ? 0 : 1;
}

uint64_t clot_close(void) {
    @autoreleasepool {
        if (active) Stop();
        return 0;
    }
}
uint64_t clot_read(void *dst, size_t cap) {
    if (cap != slot.length) return 0;
    [slot getBytes:dst length:cap];
    slot = nil;
    return cap;
}
uint64_t clot_cancel(const void *request, size_t size) {
    @autoreleasepool {
        if (!pendingID) return 0;
        id expected = [NSJSONSerialization JSONObjectWithData:pendingID
                                                      options:NSJSONReadingFragmentsAllowed
                                                        error:NULL];
        id given = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:request length:size]
                                                   options:NSJSONReadingFragmentsAllowed
                                                     error:NULL];
        if ((Number(given) || [given isKindOfClass:NSString.class]) && [expected isEqual:given]) {
            pendingID = nil;
            Stop();
        }
        return 0;
    }
}
uint64_t clot_deferred(void) {
    @autoreleasepool {
        if (!pendingID || active) return 0;
        pendingID = nil;
        slot = JSON(completed);
        return slot.length;
    }
}

uint64_t clot_line(void) {
    static char data[4096];
    static size_t off, count;
    static NSMutableData *line;
    static BOOL overflow;
    @autoreleasepool {
        if (!line) line = [NSMutableData data];
        for (;;) {
            Service();
            if (pendingID && !active) {
                slot = pendingID;
                return slot.length;
            }
            if (ClotInterrupted) return 0;
            if (off == count) {
                struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
                int rc = poll(&fd, 1, active ? 1 : -1);
                if (rc < 0 && errno == EINTR) continue;
                if (rc < 0) return 0;
                if (!rc) continue;
                ssize_t size = read(STDIN_FILENO, data, sizeof(data));
                if (size < 0 && errno == EINTR) continue;
                if (size <= 0) return 0;
                off = 0;
                count = size;
            }
            char *nl = memchr(data + off, '\n', count - off);
            size_t end = nl ? (size_t)(nl - data) : count;
            if (line.length + end - off > 65536) overflow = YES;
            if (!overflow) [line appendBytes:data + off length:end - off];
            off = end + (nl != NULL);
            if (nl) {
                if (!line.length && !overflow) continue;
                slot = overflow ? [NSData dataWithBytes:"!" length:1] : line;
                line = nil;
                overflow = NO;
                return slot.length;
            }
        }
    }
}
