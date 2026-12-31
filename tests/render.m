#import "../src/clot.h"
#import "../src/motion.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <assert.h>
#import <sys/mount.h>
#import <unistd.h>

// This isolated test uses generated patches, never WindowServer. Its outputs
// live in .build and cannot serve as capture or throughput evidence.
static CVPixelBufferRef Surface(int w, int h) {
    CVPixelBufferRef pb = NULL;
    NSDictionary *attrs =
        @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
          (id)kCVPixelBufferMetalCompatibilityKey : @YES};
    assert(!CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &pb));
    return pb;
}
static void Save(CVPixelBufferRef image, NSString *path) {
    CGImageRef frame = NULL;
    assert(!VTCreateCGImageFromCVPixelBuffer(image, NULL, &frame));
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef out =
        CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(out, frame, NULL);
    assert(CGImageDestinationFinalize(out));
    CGImageRelease(frame);
    CFRelease(out);
}
static void Preview(NSString *folder, Renderer *r) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, DemoW, DemoH)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    Studio *v = [[Studio alloc] initWithFrame:NSMakeRect(0, 0, DemoW, DemoH)];
    window.contentView = v;
    CVPixelBufferRef src = Surface(DemoW * 2, DemoH * 2), dst = Surface(1920, 1080);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    for (int i = 0; i < 4; i++) {
        @autoreleasepool {
            double t = (double[]){.3, 1.9, 4.7, 9.8}[i];
            if (i == 1) [v advance:1.31];
            if (i == 2) [v advance:4.09];
            if (i == 3) [v advance:7.05];
            [v advance:t];
            CVPixelBufferLockBaseAddress(src, 0);
            CGContextRef ctx = CGBitmapContextCreate(
                CVPixelBufferGetBaseAddress(src), DemoW * 2, DemoH * 2, 8, CVPixelBufferGetBytesPerRow(src),
                rgb, kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGContextScaleCTM(ctx, 2, -2);
            CGContextTranslateCTM(ctx, 0, -DemoH);
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx
                                                                                       flipped:YES];
            [v drawRect:v.bounds];
            [NSGraphicsContext restoreGraphicsState];
            CGContextRelease(ctx);
            CVPixelBufferUnlockBaseAddress(src, 0);
            double z = (i == 1 || i == 2) ? .46 : 0;
            Scene c = {.box = CGRectMake(188, 78, 1544, 924),
                       .cursor = v.pointer,
                       .focus = v.pointer,
                       .pan = CGPointMake(z * Framing(v.pointer.x), z * VerticalFraming(v.pointer.y)),
                       .zoom = 1 + z,
                       .clickAge = i == 1 ? .18 : 3,
                       .theme = Blood};
            assert([r paint:c from:src to:dst]);
            Save(dst,
                 [folder stringByAppendingPathComponent:[NSString stringWithFormat:@"design-%d.png", i]]);
        }
    }
    CGColorSpaceRelease(rgb);
    CVPixelBufferRelease(src);
    CVPixelBufferRelease(dst);
}

static const uint8_t *Pixel(CVPixelBufferRef image, int x, int y) {
    return (uint8_t *)CVPixelBufferGetBaseAddress(image) + y * CVPixelBufferGetBytesPerRow(image) + x * 4;
}

static void CheckTreatment(Renderer *r, CVPixelBufferRef src) {
    // Opaque neutral gray makes a second cursor, a missing mask, or a stale
    // click ring detectable without an SCK stream or a screenshot baseline.
    CVPixelBufferLockBaseAddress(src, 0);
    for (int y = 0; y < 600; y++) {
        uint32_t *p = (uint32_t *)Pixel(src, 0, y);
        for (int x = 0; x < 800; x++)
            p[x] = 0xff808080;
    }
    CVPixelBufferUnlockBaseAddress(src, 0);
    CVPixelBufferRef output = Surface(1920, 1080);
    Scene scene = {.box = CGRectMake(180, 80, 1560, 920),
                   .cursor = {-1, -1},
                   .focus = {.5, .5},
                   .zoom = 1,
                   .clickAge = 3};
    for (int i = 0; i < 3; i++) {
        scene.theme = i;
        assert([r paint:scene from:src to:output]);
        CVPixelBufferLockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
        const uint8_t *left = Pixel(output, 0, 0), *right = Pixel(output, 1919, 0);
        const uint8_t *edge = Pixel(output, 181, 81), *mid = Pixel(output, 965, 552);
        assert(mid[0] == 128 && mid[1] == 128 && mid[2] == 128 && mid[3] == 255);
        assert(memcmp(edge, mid, 3));
        if (i == Minimal) {
            assert(!memcmp(left, right, 3));
            assert(Pixel(output, 960, 1018)[1] + 30 < left[1]);
        } else {
            assert(memcmp(left, right, 3));
            if (i == Blood) assert(right[2] > 4 * right[1]);
            if (i == MacOS) assert(left[0] > left[2]);
        }
        CVPixelBufferUnlockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
    }
    scene.theme = Blood;
    scene.cursor = scene.focus;
    scene.clickAge = .18;
    assert([r paint:scene from:src to:output]);
    CVPixelBufferLockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
    assert(Pixel(output, 965, 552)[1] < 30);
    const uint8_t *ring = Pixel(output, 1007, 540);
    assert(ring[2] > ring[1] + 65);
    CVPixelBufferUnlockBaseAddress(output, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(output);
    puts("ok • three backdrops, rounded mask, shadow, cursor isolation and click ring");
}

// Orthogonal high-frequency stripes exercise both Gaussian passes. The red
// step must turn into a smooth ramp, not a flat replacement or a pixel grid.
static void CheckBlur(Renderer *plain, CVPixelBufferRef src) {
    CVPixelBufferLockBaseAddress(src, 0);
    for (int y = 0; y < 600; y++) {
        uint32_t *p = (uint32_t *)Pixel(src, 0, y);
        for (int x = 0; x < 800; x++)
            p[x] = 0xff000000 | ((x >= 300) << 16) * 255 | ((y & 8) ? 0xff00 : 0) | ((x & 8) ? 255 : 0);
    }
    CVPixelBufferUnlockBaseAddress(src, 0);
    NSDictionary *first = @{@"x" : @.25, @"y" : @.25, @"w" : @.25, @"h" : @.25};
    NSDictionary *last = @{@"x" : @.625, @"y" : @.5, @"w" : @.125, @"h" : @.25};
    NSMutableArray *regions = [NSMutableArray arrayWithObject:first];
    // Six overlapping regions inside the first, plus a disjoint eighth.
    for (int i = 0; i < 6; i++)
        [regions addObject:@{@"x" : @(.25 + .02 * i), @"y" : @.25, @"w" : @.125, @"h" : @.125}];
    [regions addObject:last];
    Renderer *blur = [[Renderer alloc] initWithBlur:regions];
    assert(blur && ![[Renderer alloc] initWithBlur:[regions arrayByAddingObject:first]]);
    CVPixelBufferRef ref = Surface(1024, 768), dst = Surface(1024, 768);
    Scene c = {.box = CGRectMake(112, 84, 800, 600), .cursor = {-1, -1}, .clickAge = 3};
    for (int i = 0; i < 4; i++) {
        c.zoom = (double[]){1, 1.2, 1.46, 1}[i];
        c.pan = (CGPoint[]){{0, 0}, {.04, .08}, {.23, .17}, {0, 0}}[i];
        assert([plain paint:c from:src to:ref] && [blur paint:c from:src to:dst]);
        CVPixelBufferLockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(dst, kCVPixelBufferLock_ReadOnly);
        int a = 0, b = 0, sharp = 0, ramp = 0;
        for (int y = 0; y < 768; y++) {
            double v = ((y + .5 - 84) / 600 + c.pan.y) / c.zoom;
            for (int x = 0; x < 1024; x++) {
                double u = ((x + .5 - 112) / 800 + c.pan.x) / c.zoom;
                BOOL left = u >= .25 && u < .5 && v >= .25 && v < .5;
                BOOL right = u >= .625 && u < .75 && v >= .5 && v < .75;
                const uint8_t *p = Pixel(dst, x, y), *q = Pixel(ref, x, y);
                if (!left && !right) {
                    assert(!memcmp(p, q, 4));
                    if (p[0] == 255 && p[1] == 0) sharp++;
                    continue;
                }
                a += left;
                b += right;
                assert(abs(p[0] - 128) < 5 && abs(p[1] - 128) < 5 && p[3] == 255);
                if (left && v >= .36 && v < .365) {
                    int delta = p[2] - Pixel(dst, x - 1, y)[2];
                    assert(delta >= 0 && delta <= 8);
                    if (p[2] > 15 && p[2] < 240) ramp++;
                    if (u < .30) assert(p[2] < 3);
                    if (u > .45) assert(p[2] > 252);
                }
            }
        }
        assert(a >= 30000 && b >= 15000 && sharp > 30000 && ramp > 100);
        CVPixelBufferUnlockBaseAddress(dst, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(ref, kCVPixelBufferLock_ReadOnly);
    }
    CVPixelBufferRelease(ref);
    CVPixelBufferRelease(dst);
    puts("ok • eight source masks, two-axis blur, smooth ramp and pixel-identical exterior through "
         "zoom/pan/reset");
}

static void CheckExclusiveSave(NSString *dir, Renderer *r, CVPixelBufferRef src) {
    @autoreleasepool {
        Settings *s = [Settings new];
        s.width = 1920;
        s.height = 1080;
        s.fps = 60;
        NSString *original = [dir stringByAppendingPathComponent:@"contested.mp4"];
        s.path = original;
        NSData *marker = [@"another writer" dataUsingEncoding:NSUTF8StringEncoding];
        Movie *m = [[Movie alloc] initWithSettings:s];
        Scene scene = {.box = CGRectMake(200, 80, 1520, 920), .cursor = {-1, -1}, .zoom = 1, .clickAge = 3};
        assert([m append:^BOOL(CVPixelBufferRef dst) {
            return [r paint:scene from:src to:dst];
        }]);
        assert([marker writeToFile:s.path options:NSDataWritingWithoutOverwriting error:NULL]);
        [m finish];
        assert(!m.failure && [s.path.lastPathComponent hasPrefix:@"clot-recovered-"]);
        assert([[NSData dataWithContentsOfFile:original] isEqualToData:marker]);
        assert([NSFileManager.defaultManager fileExistsAtPath:s.path]);
        puts("ok • a filename race preserves both the other writer and the verified take");
    }
}

static BOOL PaintTiles(CVPixelBufferRef buffer, uint32_t frame) {
    if (CVPixelBufferLockBaseAddress(buffer, 0)) return NO;
    size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    for (size_t y = 0; y < height; y += 8) {
        uint32_t *row = (uint32_t *)(base + y * stride);
        for (size_t x = 0; x < width; x += 8) {
            uint32_t tile = (uint32_t)((y / 8) * (width / 8) + x / 8);
            uint32_t color = ((tile + 1) * 0x9e3779b9u) ^ ((frame + 1) * 0x85ebca6bu);
            color = (color ^ (color >> 16)) * 0x7feb352du;
            color = 0xff000000u | ((color ^ (color >> 15)) & 0xffffffu);
            for (size_t dx = 0; dx < 8; dx++) row[x + dx] = color;
        }
        for (size_t dy = 1; dy < 8; dy++) memcpy(base + (y + dy) * stride, row, width * sizeof *row);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return YES;
}

@interface OutOfSpaceWriter : NSObject
@end

@implementation OutOfSpaceWriter
- (AVAssetWriterStatus)status {
    return AVAssetWriterStatusFailed;
}
- (NSError *)error {
    return [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorDiskFull userInfo:nil];
}
@end

static void CheckFailedOutput(NSString *dir) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *folder = [dir stringByAppendingPathComponent:@"failed-writes"];
    assert([files createDirectoryAtPath:folder withIntermediateDirectories:NO attributes:nil error:NULL]);
    for (int hasData = 0; hasData < 2; hasData++) {
        NSString *staging = nil, *reportedPath = nil, *output = nil;
        @autoreleasepool {
            Settings *s = [Settings new];
            s.width = 1920;
            s.height = 1080;
            s.fps = 60;
            s.path = [folder stringByAppendingPathComponent:@"take.mp4"];
            Movie *m = [[Movie alloc] initWithSettings:s];
            assert(!m.failure);
            // Some system writers leave a partial movie after ENOSPC, others
            // leave an empty file. Exercise both post-failure states.
            [m setValue:[OutOfSpaceWriter new] forKey:@"writer"];
            [m setValue:@1 forKey:@"written"];
            m.failure = @"Disk Full";
            staging = [m valueForKey:@"privateDir"];
            output = [staging stringByAppendingPathComponent:@"take.mp4"];
            NSData *bytes = hasData ? [@"partial" dataUsingEncoding:NSUTF8StringEncoding] : NSData.data;
            assert([bytes writeToFile:output options:0 error:NULL]);
            [m finish];
            assert(m.failure && ![files fileExistsAtPath:s.path]);
            reportedPath = m.stagingPath;
        }
        if (hasData)
            assert([reportedPath isEqual:staging] && [files attributesOfItemAtPath:output error:NULL].fileSize);
        else
            assert(!reportedPath && ![files fileExistsAtPath:staging]);
    }
}

static int CheckLowSpace(NSString *dir) {
    struct statfs volume;
    assert(!statfs(dir.fileSystemRepresentation, &volume));
    assert(volume.f_blocks * volume.f_bsize <= 80 * 1024 * 1024);
    Settings *s = [Settings new];
    s.width = 2048;
    s.height = 1152;
    s.fps = 60;
    s.path = [dir stringByAppendingPathComponent:@"take.mp4"];
    Movie *m = [[Movie alloc] initWithSettings:s];
    assert(m.hardware && !m.failure);
    const int limit = 960;
    for (int frame = 0; frame < limit; frame++) {
        if (![m append:^BOOL(CVPixelBufferRef dst) {
                return PaintTiles(dst, (uint32_t)frame);
            }])
            break;
        usleep(14000);
    }
    [m finish];
    if (m.failure) {
        fprintf(stderr, "%s\n", m.failure.UTF8String);
        return 1;
    }
    assert(m.stoppedForSpace && m.written > 0 && m.written < limit && m.written == m.submitted);
    CheckFailedOutput(dir);
    printf("%ld\n", m.written);
    return 0;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--low-space")) return CheckLowSpace(@(argv[2]));
        assert(argc == 2);
        PrepareApp();
        Renderer *r = [Renderer new];
        assert(r);
        NSString *dir = [@(argv[1]) stringByStandardizingPath];
        Preview(dir, r);
        CVPixelBufferRef src = Surface(800, 600);
        CheckTreatment(r, src);
        CheckBlur(r, src);
        CheckExclusiveSave(dir, r, src);
        for (int i = 0; i < 5; i++) {
            @autoreleasepool {
                Settings *s = [Settings new];
                s.fps = (int[]){60, 30, 24, 59, 1}[i];
                int count = i == 4 ? 1 : 20;
                s.width = i == 1 ? 3840 : 1920;
                s.height = s.width * 9 / 16;
                s.hevc = i == 2;
                s.path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"patch-%d.mp4", i]];
                Movie *m = [[Movie alloc] initWithSettings:s];
                assert(!m.failure && m.hardware);
                for (int j = 0; j < count; j++) {
                    @autoreleasepool {
                        CVPixelBufferLockBaseAddress(src, 0);
                        memset(CVPixelBufferGetBaseAddress(src), 60 + j * 8,
                               600 * CVPixelBufferGetBytesPerRow(src));
                        CVPixelBufferUnlockBaseAddress(src, 0);
                        Scene scene = {.box = CGRectMake(s.width * .20, 70, s.width * .60, s.height - 140),
                                       .theme = i % 3,
                                       .cursor = {.5, .4},
                                       .focus = {.5, .4},
                                       .clickAge = j / 60.,
                                       .zoom = 1};
                        assert([m append:^BOOL(CVPixelBufferRef dst) {
                            return [r paint:scene from:src to:dst];
                        }]);
                    }
                }
                [m finish];
                if (m.failure) fprintf(stderr, "%s\n", m.failure.UTF8String);
                assert(!m.failure && m.written == count);
                printf("ok • %d×%d %s at %d fps, %d hardware samples\n", s.width, s.height,
                       s.hevc ? "HEVC" : "H.264", s.fps, count);
            }
        }
        CVPixelBufferRelease(src);
        return 0;
    }
}
