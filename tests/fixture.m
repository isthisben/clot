#import "../src/clot.h"
#import <poll.h>
#import <AVFoundation/AVFoundation.h>

// Separate process. The test driver advances the app and receives the position
// of the resulting local mouse event. It can only animate this specific view.
int main(int argc, const char **argv) {
    @autoreleasepool {
        id activity =
            [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                                         reason:@"Updating a test window"];
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(32, 48, DemoW, DemoH)
                                                  styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        w.releasedWhenClosed = NO;
        w.animationBehavior = NSWindowAnimationBehaviorNone;
        w.ignoresMouseEvents = YES;
        w.title = [NSString stringWithFormat:@"clot test %d", getpid()];
        if (argc == 3 && !strcmp(argv[1], "--title")) w.title = @(argv[2]);
        Studio *v = [[Studio alloc] initWithFrame:NSMakeRect(0, 0, DemoW, DemoH)];
        w.contentView = v;
        v.wantsLayer = YES;
        [v advance:0];
        // A completely covered window can be throttled by WindowServer.
        // Leave only a tiny corner on screen, without activating the app.
        // The benchmark verifies the full animated window in the decoded MP4.
        BOOL benchmark = argc == 2 && !strcmp(argv[1], "--benchmark");
        if (benchmark) {
            NSScreen *screen = NSScreen.screens.firstObject;
            for (NSScreen *s in NSScreen.screens)
                if (NSMaxX(s.frame) > NSMaxX(screen.frame) ||
                    (NSMaxX(s.frame) == NSMaxX(screen.frame) && NSMinY(s.frame) < NSMinY(screen.frame)))
                    screen = s;
            w.hasShadow = NO;
            [w setFrameOrigin:NSMakePoint(NSMaxX(screen.frame) - 4, NSMinY(screen.frame) - DemoH + 4)];
            for (NSScreen *s in NSScreen.screens) {
                NSRect overlap = NSIntersectionRect(s.frame, w.frame);
                if (NSWidth(overlap) > 4 || NSHeight(overlap) > 4) return 4;
            }
            [w orderFrontRegardless];
        } else if (argc == 2 && !strcmp(argv[1], "--cover")) {
            // Hide the built-in demo, which opens at the same position.
            [w orderFrontRegardless];
        } else {
            [w orderBack:nil];
        }
        [w display];
        [CATransaction flush];
        // An optional low-level signal belongs to this window's process.
        // Leave the system volume and device settings alone.
        AVAudioPlayer *player = nil;
        if (argc == 2 && strncmp(argv[1], "--", 2)) {
            player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:@(argv[1])]
                                                            error:NULL];
            player.numberOfLoops = -1;
            if (![player play]) return 2;
        }
        printf("%ld\n", w.windowNumber);
        fflush(stdout);
        double until = Now() + 75;
        while (Now() < until) {
            @autoreleasepool {
                [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.001]];
                struct pollfd fd = {.fd = 0, .events = POLLIN};
                if (poll(&fd, 1, 3) <= 0) continue;
                char line[80];
                if (!fgets(line, sizeof(line), stdin)) break;
                if (!strncmp(line, "move", 4)) {
                    [w setFrameOrigin:NSMakePoint(56, 76)];
                    puts("{}");
                    fflush(stdout);
                    continue;
                }
                NSInteger count = v.clicks;
                [v advance:atof(line)];
                [v display];
                [CATransaction flush];
                printf("{\"x\":%.6f,\"y\":%.6f,\"click\":%s}\n", v.pointer.x, v.pointer.y,
                       v.clicks != count ? "true" : "false");
                fflush(stdout);
            }
        }
        [player stop];
        [w close];
        [NSProcessInfo.processInfo endActivity:activity];
        return 0;
    }
}
