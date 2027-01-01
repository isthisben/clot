#import "clot.h"

// Forma is a small, local kinetic-graphics demo. Its controls respond to normal
// AppKit mouse events in the view. The camera reads their positions separately.
static NSColor *Ink(unsigned n) {
    return [NSColor colorWithSRGBRed:(n >> 16) / 255.
                               green:((n >> 8) & 255) / 255.
                                blue:(n & 255) / 255.
                               alpha:1];
}
static void Box(NSRect r, double radius, NSColor *color) {
    [color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius] fill];
}
// AppKit can briefly return nil for a system font during a take, although it is
// nonnull by contract. Look each one up once and keep it.
static NSFont *Font(double size, double weight, BOOL mono) {
    static NSMutableDictionary<NSArray *, NSFont *> *fonts;
    if (!fonts) fonts = [NSMutableDictionary dictionary];
    NSArray *key = @[ @(size), @(weight), @(mono) ];
    NSFont *font = fonts[key];
    if (font) return font;
    font = mono ? [NSFont monospacedSystemFontOfSize:size weight:weight]
                : [NSFont systemFontOfSize:size weight:weight];
    if (font) fonts[key] = font;
    return font;
}
static void Type(NSString *s, double x, double y, double size, double weight, NSColor *ink, BOOL mono) {
    NSMutableDictionary *style = [@{NSForegroundColorAttributeName : ink} mutableCopy];
    // Without a font AppKit draws its default one. That beats losing the take.
    style[NSFontAttributeName] = Font(size, weight, mono);
    [s drawAtPoint:NSMakePoint(x, y) withAttributes:style];
}
static void Line(double x, double y, double u, double v, double width, NSColor *color) {
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(x, y)];
    [path lineToPoint:NSMakePoint(u, v)];
    path.lineWidth = width;
    path.lineCapStyle = NSLineCapStyleRound;
    [color setStroke];
    [path stroke];
}
static double Ease(double t) {
    t = Unit(t);
    return t * t * (3 - 2 * t);
}
static NSRect Tile(int i) {
    return NSMakeRect(804 + 96 * i, 182, 86, 80);
}
static NSRect Swatch(int i) {
    return NSMakeRect(804 + 55 * i, 444, 42, 42);
}
static NSRect Expand(void) {
    return NSMakeRect(697, 315, 40, 40);
}

// Project a closed tube with depth-sorted contour rings. Recompute the curve,
// its tangent and the viewpoint every frame instead of rotating a bitmap.
typedef struct {
    double x, y, z, theta, radius, ratio;
} Rib;
static int Order(const void *p, const void *q) {
    double d = ((Rib *)p)->z - ((Rib *)q)->z;
    return (d > 0) - (d < 0);
}
typedef struct {
    double x, y, z;
} V3;
static V3 Path(int i, double a) {
    double r = 0.58 + .135 * cos(3 * a);
    if (i == 1)
        return (V3){.248 * (sin(a) + 2 * sin(2 * a)), .248 * (cos(a) - 2 * cos(2 * a)), -.34 * sin(3 * a)};
    if (i == 2) return (V3){r * cos(a), r * sin(a), .29 * sin(5 * a)};
    return (V3){.65 * cos(a), .65 * sin(a), .24 * sin(2 * a)};
}
static V3 Project(double phase, int old, int current, double blend, double t) {
    V3 p = Path(old, phase), q = Path(current, phase);
    double x = p.x + (q.x - p.x) * blend, y = p.y + (q.y - p.y) * blend, z = p.z + (q.z - p.z) * blend;
    double pitch = .42 + .31 * sin(.95 * t + .54), roll = .39 * t - .65;
    double v = y * cos(pitch) - z * sin(pitch);
    return (V3){x * cos(roll) - v * sin(roll), x * sin(roll) + v * cos(roll),
                y * sin(pitch) + z * cos(pitch)};
}
static void Sculpture(CGContextRef ctx, CGPoint center, double expand, int old, int current, double blend,
                      double t, NSColor *color) {
    enum { count = 144 };
    Rib ribs[count];
    for (int i = 0; i < count; i++) {
        double a = 2 * M_PI * i / count;
        V3 p = Project(a, old, current, blend, t), q = Project(a + .001, old, current, blend, t);
        double x = q.x - p.x, y = q.y - p.y, z = q.z - p.z;
        double radius = (.201 + .032 * cos(3 * a + t * 1.6)) * (1 + .11 * p.z);
        ribs[i] = (Rib){
            p.x, p.y, p.z, atan2(y, x) + M_PI_2, radius, fmax(.04, fabs(z) / sqrt(x * x + y * y + z * z))};
    }
    double lo = 10, hi = -10, left = 10, right = -10;
    for (int i = 0; i < count; i++) {
        Rib r = ribs[i];
        double u = sin(r.theta), v = cos(r.theta);
        double h = r.radius * hypot(u, v * r.ratio), w = r.radius * hypot(v, u * r.ratio);
        lo = fmin(lo, r.y - h);
        hi = fmax(hi, r.y + h);
        left = fmin(left, r.x - w);
        right = fmax(right, r.x + w);
    }
    // Fit the whole sculpture in the preview as the inspector slides away.
    double size = fmin(264 + 15 * expand, (447 - 48 * expand) / (hi - lo));
    size = fmin(size, (620 - 110 * expand) / (right - left));
    center.x -= size * (left + right) * .5;
    center.y -= size * (hi + lo) * .5;
    qsort(ribs, count, sizeof(Rib), Order);
    CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGContextSetLineWidth(ctx, 1.9);
    for (int i = 0; i < count; i++) {
        Rib r = ribs[i];
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, center.x + size * r.x, center.y + size * r.y);
        CGContextRotateCTM(ctx, r.theta);
        double x = size * r.radius, y = x * r.ratio;
        CGContextAddEllipseInRect(ctx, CGRectMake(-x, -y, x * 2, y * 2));
        CGContextDrawPath(ctx, kCGPathFillStroke);
        CGContextRestoreGState(ctx);
    }
}
static void Icon(int kind, NSPoint center, NSColor *color) {
    NSBezierPath *p = [NSBezierPath bezierPath];
    for (int i = 0; i <= 120; i++) {
        V3 v = Path(kind, i * M_PI / 60);
        NSPoint pt = NSMakePoint(center.x + v.x * 23, center.y + v.y * 23);
        if (!i)
            [p moveToPoint:pt];
        else
            [p lineToPoint:pt];
    }
    p.lineWidth = 2.2;
    [color setStroke];
    [p stroke];
}
static void Slider(NSString *title, NSString *value, double y, double progress) {
    NSColor *black = Ink(0x101010);
    Type(title, 805, y, 16, NSFontWeightMedium, black, NO);
    Type(value, 1038, y + 1, 14, NSFontWeightRegular, Ink(0x606064), YES);
    Box(NSMakeRect(806, y + 37, 270, 4), 2, Ink(0xe6e6e8));
    Box(NSMakeRect(806, y + 37, 270 * progress, 4), 2, black);
    Box(NSMakeRect(798 + 270 * progress, y + 31, 16, 16), 8, black);
    Box(NSMakeRect(802 + 270 * progress, y + 35, 8, 8), 4, NSColor.whiteColor);
}

@implementation Studio {
    int _shape, _previous, _next, _color;
    BOOL _expanded;
    double _change, _opened;
}
- (BOOL)isFlipped {
    return YES;
}
- (void)mouseMoved:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    self.pointer = NSMakePoint(p.x / DemoW, p.y / DemoH);
}
- (void)mouseDown:(NSEvent *)e {
    [self mouseMoved:e];
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    for (int i = 0; i < 3; i++)
        if (NSPointInRect(p, Tile(i))) {
            _previous = _shape;
            _shape = i;
            _change = self.time;
        }
    for (int i = 0; i < 4; i++)
        if (NSPointInRect(p, Swatch(i))) _color = i;
    if (NSPointInRect(p, Expand())) {
        _expanded = YES;
        _opened = self.time;
    }
    self.clicks++;
    self.needsDisplay = YES;
}

- (void)advance:(double)t {
    self.time = t;
    double a = Ease((t - .39) / .84), b = Ease((t - 3.23) / .77), c = Ease((t - 5.92) / 1.04),
           d = Ease((t - 8.32) / .97);
    double x = 451 + 493 * a - 64 * b - 163 * c + 157 * d;
    double y = 371 - 148 * a - 72 * sin(M_PI * a) + 242 * b + 13 * sin(M_PI * b) - 130 * c +
               44 * sin(M_PI * c) - 80 * d;
    NSEvent * (^event)(NSEventType) = ^NSEvent *(NSEventType type) {
        return [NSEvent mouseEventWithType:type
                                  location:NSMakePoint(x, DemoH - y)
                             modifierFlags:0
                                 timestamp:NSProcessInfo.processInfo.systemUptime
                              windowNumber:self.window.windowNumber
                                   context:nil
                               eventNumber:0
                                clickCount:1
                                  pressure:1];
    };
    [self mouseMoved:event(NSEventTypeMouseMoved)];
    if ((_next == 0 && t >= 1.30) || (_next == 1 && t >= 4.08) || (_next == 2 && t >= 7.04)) {
        [self mouseDown:event(NSEventTypeLeftMouseDown)];
        [self mouseUp:event(NSEventTypeLeftMouseUp)];
        _next++;
    }
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    NSColor *black = Ink(0x080809), *gray = Ink(0x68686e), *light = Ink(0xe2e2e4),
            *white = NSColor.whiteColor;
    NSColor *red = Ink(0xe51a31);
    double expand = _expanded ? Ease((self.time - _opened) / .55) : 0;
    NSArray *names = @[ @"Orbit", @"Knot", @"Bloom" ];
    Box(self.bounds, 0, white);
    for (int i = 0; i < 3; i++)
        Box(NSMakeRect(23 + 20 * i, 25, 12, 12), 6, Ink(0xd0d0d3));
    Line(98, 20, 98, 42, 1, light);
    for (int i = 0; i < 3; i++)
        Line(123 + i * 7, 41, 134 + i * 7, 20, 4, black);
    Type(@"Forma", 160, 16, 22, NSFontWeightBold, black, NO);
    Type(@"Kinetic study", 492, 20, 16, NSFontWeightMedium, black, NO);
    Line(609, 29, 614, 34, 1.6, gray);
    Line(614, 34, 619, 29, 1.6, gray);
    Box(NSMakeRect(987, 13, 111, 36), 18, black);
    Type(@"Export", 1007, 21, 15, NSFontWeightSemibold, white, NO);
    Line(1067, 36, 1077, 26, 1.7, white);
    Line(1068, 26, 1077, 26, 1.7, white);
    Line(1077, 26, 1077, 35, 1.7, white);
    Box(NSMakeRect(0, 62, DemoW, 1), 0, light);
    if (expand < 1) {
        [NSGraphicsContext saveGraphicsState];
        CGContextTranslateCTM(NSGraphicsContext.currentContext.CGContext, 350 * expand, 0);
        Type(@"Geometry", 803, 92, 27, NSFontWeightBold, black, NO);
        Type(@"Form", 805, 147, 16, NSFontWeightMedium, black, NO);
        for (int i = 0; i < 3; i++) {
            NSRect tile = Tile(i);
            BOOL checked = i == _shape;
            Box(tile, 11, checked ? black : light);
            Box(NSInsetRect(tile, checked ? 2 : 1, checked ? 2 : 1), 10, checked ? black : white);
            Icon(i, NSMakePoint(NSMidX(tile), NSMinY(tile) + 29), checked ? white : black);
            NSString *title = names[i];
            Type(title, NSMidX(tile) - (i == 2 ? 21 : 17), NSMinY(tile) + 53, 13, NSFontWeightMedium,
                 checked ? white : black, NO);
        }
        Slider(@"Segments", @"144", 294, .70);
        Slider(@"Rotation", @"360°", 359, .44);
        Type(@"Ink", 805, 416, 16, NSFontWeightMedium, black, NO);
        for (int i = 0; i < 4; i++) {
            NSRect r = Swatch(i);
            Box(r, 21, _color == i ? black : white);
            Box(NSInsetRect(r, 2, 2), 19, white);
            Box(NSInsetRect(r, 5, 5), 16,
                i == 1 ? Ink(0xe1e1e4) : (@[ red, white, Ink(0xa6a6aa), black ])[i]);
            if (i == 1) Box(NSInsetRect(r, 6, 6), 15, white);
        }
        Box(NSMakeRect(804, 512, 276, 1), 0, light);
        Type(@"Motion", 803, 539, 22, NSFontWeightBold, black, NO);
        Box(NSMakeRect(1036, 541, 43, 25), 13, black);
        Box(NSMakeRect(1057, 544, 19, 19), 9, white);
        Slider(@"Speed", @"1.0×", 586, .51);
        [NSGraphicsContext restoreGraphicsState];
    }
    double width = 770 + 350 * expand;
    Box(NSMakeRect(0, 63, width, 607), 0, NSColor.blackColor);
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(NSMakeRect(0, 63, width, 607));
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    CGContextSetRGBFillColor(ctx, .17, .17, .17, 1);
    for (int y = 103; y < 634; y += 26)
        for (int x = 36; x < width - 30; x += 26)
            CGContextFillRect(ctx, CGRectMake(x, y, 1.2, 1.2));
    NSColor *ink = (@[ red, white, Ink(0xaaaaaa), Ink(0x555555) ])[_color];
    Sculpture(ctx, CGPointMake(width * .5, 358 - 23 * expand), expand, _previous, _shape,
              Ease((self.time - _change) / .67), self.time, ink);
    Type([NSString stringWithFormat:@"0%d  /  %@", _shape + 1, [names[_shape] uppercaseString]], 35, 102, 14,
         NSFontWeightMedium, white, YES);
    NSRect button = NSOffsetRect(Expand(), width - 770, 0);
    double x = NSMidX(button), y = NSMidY(button);
    Box(button, 10, Ink(0x242426));
    for (int i = -1; i <= 1; i += 2) {
        Line(x + i * 7, y - i * 7, x + i * 7, y - i, 1.6, white);
        Line(x + i * 7, y - i * 7, x + i, y - i * 7, 1.6, white);
    }
    Line(x - 7, y + 7, x + 7, y - 7, 1.6, white);
    Box(NSMakeRect(35, 608, 4, 15), 1, white);
    Box(NSMakeRect(43, 608, 4, 15), 1, white);
    Box(NSMakeRect(68, 614, width - 218, 3), 1, Ink(0x414143));
    Box(NSMakeRect(68, 614, (width - 218) * fmod(self.time / 10, 1), 3), 1, white);
    Box(NSMakeRect(63 + (width - 218) * fmod(self.time / 10, 1), 610, 11, 11), 6, white);
    int f = (int)floor(self.time * 60) % 600;
    Type([NSString stringWithFormat:@"00:%02d:%02d", f / 60, f % 60], width - 119, 605, 16,
         NSFontWeightMedium, white, YES);
    [NSGraphicsContext restoreGraphicsState];
}
@end
