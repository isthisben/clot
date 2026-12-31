#pragma once
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <signal.h>

enum { DemoW = 1120, DemoH = 670 };
typedef NS_OPTIONS(unsigned, AudioMode) {
    AudioNone = 0,
    AudioSystem = 1,
    AudioMic = 2,
    AudioBoth = AudioSystem | AudioMic
};
static inline NSArray<NSString *> *AudioModes(void) {
    return @[ @"none", @"system", @"mic", @"both" ];
}
typedef NS_ENUM(unsigned, Theme) { Blood, Minimal, MacOS };
static inline double Now(void) {
    return CACurrentMediaTime();
}
static inline double Unit(double x) {
    return fmin(1, fmax(0, x));
}
static inline BOOL Number(id v) {
    return [v isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)v) != CFBooleanGetTypeID() &&
           isfinite([v doubleValue]);
}
static inline NSDictionary *Problem(NSString *why) {
    return @{@"error" : why ?: @"Recording failed"};
}
static inline void Pump(double seconds) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}
static inline BOOL WaitFor(double seconds, BOOL (^test)(void)) {
    double until = Now() + seconds;
    while (!test() && Now() < until)
        Pump(0.002);
    return test();
}

extern volatile sig_atomic_t ClotInterrupted;
void PrepareApp(void);
BOOL ScreenLocked(void);
NSString *OneLine(NSString *s, NSUInteger limit);
SCShareableContent *Discover(BOOL own, NSString **error);
NSArray<SCWindow *> *Windows(SCShareableContent *content);
NSDictionary *Describe(SCWindow *w);
SCWindow *Select(NSArray<SCWindow *> *windows, NSString *query, NSString **error);
SCWindow *Choose(NSArray<SCWindow *> *windows, BOOL agent, NSString **error);
BOOL MatchApp(SCWindow *w, NSString *query);
CGRect Bounds(uint32_t wid, pid_t pid);

@interface Settings : NSObject
@property int width, height, fps;
@property Theme theme;
@property AudioMode audio;
@property BOOL hevc, human, demo, display, agent;
@property double duration;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSArray<NSDictionary *> *blur;
@property (nonatomic, strong) SCWindow *window;
@property (nonatomic, strong) SCDisplay *screen;
@end

// Demo interaction stays in this NSView. No desktop events are ever posted.
@interface Studio : NSView
@property NSPoint pointer;
@property NSInteger clicks;
@property double time;
- (void)advance:(double)t;
@end

typedef struct {
    CGRect box;
    CGPoint cursor, focus, pan;
    double zoom, clickAge;
    Theme theme;
} Scene;
@interface Renderer : NSObject
- (instancetype)initWithBlur:(NSArray<NSDictionary *> *)regions;
- (BOOL)paint:(Scene)scene from:(CVPixelBufferRef)source to:(CVPixelBufferRef)output;
@end

BOOL HardwareAvailable(BOOL hevc);
@class AudioMix;
@interface Movie : NSObject
@property (nonatomic, readonly) AudioMix *sound;
- (void)flushAudio;
@property (atomic, copy) NSString *failure;
@property (nonatomic, readonly) NSString *stagingPath;
@property (readonly) BOOL stoppedForSpace;
@property (readonly) NSInteger submitted;
@property (readonly) NSInteger written;
@property (readonly) BOOL hardware;
@property (readonly) double firstOutput, lastOutput, totalEncode, worstEncode;
- (instancetype)initWithSettings:(Settings *)settings;
- (BOOL)append:(BOOL (^)(CVPixelBufferRef output))paint;
- (void)finish;
@end

@interface Recorder : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, readonly) Settings *settings;
@property (nonatomic, readonly) NSMutableDictionary *summary;
@property (nonatomic, readonly) double start;
@property (nonatomic, readonly) NSInteger clicks;
@property (nonatomic, readonly) BOOL done;
- (NSDictionary *)begin:(Settings *)settings;
- (void)tick;
- (void)cue:(CGPoint)point click:(BOOL)click;
- (NSDictionary *)end;
@end
