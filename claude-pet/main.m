#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>   // global hotkey (RegisterEventHotKey) — no accessibility permission needed

// ─── Shared "hide both pets" flag ────────────────────────────────────────────
// Both pets (this Clawd pet + the Codex ring pet) watch this file. Clawd owns
// the single menu-bar control + the ⌥⌘P hotkey; flipping the flag hides/shows
// BOTH together. File content "1" = hidden, anything else = visible.
static NSString *petsHiddenFlagPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".desktop-pets-hidden"];
}
static BOOL petsWantHidden(void) {
    NSString *s = [NSString stringWithContentsOfFile:petsHiddenFlagPath()
                                            encoding:NSUTF8StringEncoding error:nil];
    return [[s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            isEqualToString:@"1"];
}
static void petsSetHidden(BOOL hidden) {
    [(hidden ? @"1" : @"0") writeToFile:petsHiddenFlagPath()
                             atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// ─── Display ─────────────────────────────────────────────────────────────────
#define FRAME_W    150       // outer window width (75% of 200×240 asset) = base/min size
#define FRAME_H    180       // outer window height = base/min size
#define MAX_SCALE  2.5       // largest the pet can be dragged to (× of base)
#define GRIP_ZONE  24        // bottom-right resize hit zone, in base coords
#define PET_W       67       // pet sprite display width (inside cutout)
#define PET_H       73       // pet sprite display height
#define PET_X       41       // pet x-offset inside frame (cutout center)
#define PET_Y       53       // pet y-offset inside frame (Cocoa bottom-origin)
#define WIN_LEVEL  1000
#define FPS         10
#define POLL_SEC    0.5    // state-file poll interval
#define IDLE_AFTER  30.0   // seconds of silence → idle
#define DATA_POLL   3.0    // tokens/rate-limit data file poll interval

// Gauge fill rectangles (display coords, Cocoa bottom-origin, scaled to 150×180)
#define GAUGE_W       7
#define GAUGE_H      78
#define GAUGE_Y      50
#define GAUGE_L_X    21
#define GAUGE_R_X   123

// ─── Animation states ────────────────────────────────────────────────────────
typedef NS_ENUM(NSInteger, PetState) {
    kIdle = 0, kRunRight, kRunLeft, kWaving, kJumping,
    kFailed, kWaiting, kRunning, kReview, kStateCount
};

static const char *kStateNames[kStateCount] = {
    "idle","run_right","run_left","waving","jumping",
    "failed","waiting","running","review"
};
static const int kMaxFrames[kStateCount] = {6,8,8,4,5,8,6,6,6};

// Brief "one-shot" states that snap back to kWaiting afterwards
static BOOL isOneShot(PetState s) { return s==kWaving || s==kJumping || s==kFailed; }

// ─── Helpers ─────────────────────────────────────────────────────────────────
static NSString *stateFilePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".clawd-pet-activity.json"];
}
static NSString *posFilePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".clawd-pet-state.json"];
}
static NSPoint loadPosition(void) {
    NSData *d = [NSData dataWithContentsOfFile:posFilePath()];
    if (d) {
        NSDictionary *m = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (m[@"x"] && m[@"y"])
            return NSMakePoint([m[@"x"] doubleValue],[m[@"y"] doubleValue]);
    }
    NSRect sc = [[NSScreen mainScreen] frame];
    return NSMakePoint(sc.size.width - FRAME_W - 80,
                       (sc.size.height - FRAME_H) / 2.0);
}
static CGFloat loadScale(void) {
    NSData *d = [NSData dataWithContentsOfFile:posFilePath()];
    if (d) {
        NSDictionary *m = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([m isKindOfClass:[NSDictionary class]] && m[@"scale"]) {
            CGFloat s = [m[@"scale"] doubleValue];
            if (s < 1.0) s = 1.0;
            if (s > MAX_SCALE) s = MAX_SCALE;
            return s;
        }
    }
    return 1.0;
}
static void savePosition(NSPoint p, CGFloat scale) {
    NSDictionary *d = @{@"x":@(p.x),@"y":@(p.y),@"scale":@(scale)};
    [[NSJSONSerialization dataWithJSONObject:d options:0 error:nil]
        writeToFile:posFilePath() atomically:YES];
}

@class PetController;
@class GripView;

// ─── Info banner (Rick-style 2-line stacked label) ──────────────────────────
@interface InfoBanner : NSView {
    NSString *_pct;     // e.g. "5h 84%"
    NSString *_time;    // e.g. "4h14m"
    NSColor  *_color;
}
- (void)setPct:(NSString *)p time:(NSString *)t color:(NSColor *)c;
@end

@implementation InfoBanner
- (void)setPct:(NSString *)p time:(NSString *)t color:(NSColor *)c {
    _pct = [p copy];
    _time = [t copy];
    _color = c;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirty {
    NSRect b = [self bounds];
    NSColor *salmon = _color ?: [NSColor colorWithCalibratedRed:232/255.0 green:149/255.0 blue:109/255.0 alpha:1.0];
    // Solid black background to mask whatever's under us
    [[NSColor blackColor] setFill]; NSRectFill(b);
    // 2-px outlined banner
    [salmon setStroke];
    NSBezierPath *p = [NSBezierPath bezierPathWithRect:NSInsetRect(b, 1, 1)];
    [p setLineWidth:1.5];
    [p stroke];
    // Two stacked text lines
    NSFont *f = [NSFont fontWithName:@"Menlo-Bold" size:10];
    NSDictionary *attrs = @{ NSFontAttributeName: f,
                             NSForegroundColorAttributeName: salmon,
                             NSParagraphStyleAttributeName: ({
                                NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
                                [ps setAlignment:NSTextAlignmentCenter]; ps;
                             }) };
    CGFloat mid = b.size.height / 2.0;
    NSRect topR = NSMakeRect(0, mid + 1, b.size.width, mid - 2);
    NSRect botR = NSMakeRect(0, 1,        b.size.width, mid - 2);
    [(_pct  ?: @"wait") drawInRect:topR withAttributes:attrs];
    [(_time ?: @"")     drawInRect:botR withAttributes:attrs];
}
@end

// ─── Gauge view (draws colored fill bars inside the frame channels) ─────────
@interface GaugeView : NSView {
    CGFloat _fill;     // 0.0 - 1.0
    NSColor *_color;
}
- (void)setFill:(CGFloat)fill color:(NSColor *)color;
@end

@implementation GaugeView
- (void)setFill:(CGFloat)fill color:(NSColor *)color {
    if (fill < 0) fill = 0; if (fill > 1) fill = 1;
    _fill = fill;
    _color = color;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirty {
    NSRect b = [self bounds];
    int totalSegs = 10;
    CGFloat segH  = b.size.height / totalSegs;
    CGFloat gap   = 1.0;
    int filled    = (int)round(_fill * totalSegs);
    // Empty segments — VERY dark so the gauge doesn't look "filled" with neutral grey
    NSColor *empty = [NSColor colorWithCalibratedWhite:0.14 alpha:1.0];
    for (int i = 0; i < totalSegs; i++) {
        NSRect seg = NSMakeRect(b.origin.x,
                                b.origin.y + i * segH,
                                b.size.width,
                                segH - gap);
        if (i < filled) {
            [(_color ?: [NSColor orangeColor]) setFill];
            NSRectFill(seg);
        }
        // else: leave empty (transparent), or paint very dark
        else {
            [empty setFill];
            NSRectFill(seg);
        }
    }
}
@end

// ─── Draggable view ──────────────────────────────────────────────────────────
@interface PetView : NSView {
    NSPoint        _ds;               // move: mouse-down location (window coords)
    BOOL           _resizing;         // YES while dragging the corner grip
    NSPoint        _resizeStartMouse; // global mouse at resize start
    NSRect         _resizeStartFrame; // window frame at resize start
    PetController *_ctrl;
}
- (void)setController:(PetController *)ctrl;
@end

// ─── Controller ──────────────────────────────────────────────────────────────
@interface PetController : NSObject {
    NSWindow    *_win;
    NSImageView *_iv;          // pet sprite layer
    NSImageView *_frameIV;     // token-indicator frame layer
    NSImage     *_frameImg;
    NSImage     *_frames[kStateCount][8];
    PetState     _state, _prevState;
    int          _frameIdx;
    int          _oneShotCount;
    NSTimeInterval _lastActivity;
    BOOL         _dragging;
    // Dynamic overlay views (drawn on top of frame)
    GaugeView   *_gauge5h;
    GaugeView   *_gaugeW;
    NSTextField *_lblDollar;   // $X.XX in top box
    InfoBanner  *_banner5h;    // bottom-left: "5h 84%" / "4h14m"
    InfoBanner  *_bannerW;     // bottom-right: "W 96%" / "5d"
    // Last known values (so we trigger failed anim on threshold crossings)
    CGFloat      _last5hUsed;
    // Menu bar toggle
    NSStatusItem *_statusItem;
    BOOL          _hidden;
    NSMenuItem   *_hideItem;       // the "Hide/Show Both Pets" menu item (title updates)
    CGFloat       _scale;          // current size multiplier (1.0 = min/default)
    GripView     *_grip;           // bottom-right resize handle
}
- (void)animTick:(NSTimer *)t;
- (void)pollState:(NSTimer *)t;
- (void)pollData:(NSTimer *)t;
- (void)startDrag:(CGFloat)dx;
- (void)endDrag;
- (void)applyScale:(CGFloat)k anchorFrame:(NSRect)startFrame;
- (void)saveState;
- (void)toggleBothPets:(id)sender;
- (void)openDashboard:(id)sender;
- (void)quit:(id)sender;
@end

// ─── PetView implementation ───────────────────────────────────────────────────
@implementation PetView
- (void)setController:(PetController *)ctrl { _ctrl = ctrl; }
- (void)mouseDown:(NSEvent *)e {
    NSPoint pWin = [e locationInWindow];
    NSPoint p = [self convertPoint:pWin fromView:nil];  // base coords (0..150, 0..180)
    NSRect b = [self bounds];
    // Bottom-right corner grip = high x, low y (visual bottom-right). Start a resize.
    if (p.x >= b.size.width - GRIP_ZONE && p.y <= GRIP_ZONE) {
        _resizing = YES;
        _resizeStartMouse = [NSEvent mouseLocation];     // global screen coords
        _resizeStartFrame = [[self window] frame];
    } else {
        _resizing = NO;
        _ds = pWin;
    }
}
- (void)mouseDragged:(NSEvent *)e {
    if (_resizing) {
        NSPoint m = [NSEvent mouseLocation];
        CGFloat dx = m.x - _resizeStartMouse.x;          // drag right = bigger
        CGFloat dy = m.y - _resizeStartMouse.y;          // drag down (negative) = bigger
        CGFloat delta = (dx - dy) / 2.0;                 // either direction enlarges
        CGFloat k = (_resizeStartFrame.size.width + delta) / (CGFloat)FRAME_W;
        if (k < 1.0) k = 1.0;
        if (k > MAX_SCALE) k = MAX_SCALE;
        if (_ctrl) [_ctrl applyScale:k anchorFrame:_resizeStartFrame];
        return;
    }
    NSPoint l = [e locationInWindow];
    CGFloat dx = l.x - _ds.x;
    NSRect  f  = [[self window] frame];
    [[self window] setFrameOrigin:NSMakePoint(f.origin.x + dx,
                                              f.origin.y + l.y - _ds.y)];
    if (_ctrl) [_ctrl startDrag:dx];
}
- (void)mouseUp:(NSEvent *)e {
    if (_ctrl) [_ctrl saveState];
    if (_resizing) { _resizing = NO; return; }
    if (_ctrl) [_ctrl endDrag];
}
@end

// ─── Resize grip (subtle bottom-right handle, click passes through to PetView) ──
@interface GripView : NSView
@end
@implementation GripView
- (NSView *)hitTest:(NSPoint)p { return nil; }   // visual only; PetView handles drag
- (void)drawRect:(NSRect)dirty {
    NSColor *salmon = [NSColor colorWithCalibratedRed:232/255.0 green:149/255.0 blue:109/255.0 alpha:0.65];
    [salmon setStroke];
    NSRect b = [self bounds];
    // three short diagonal lines forming a corner grip
    for (int i = 0; i < 3; i++) {
        CGFloat off = 3.0 + i * 4.0;
        NSBezierPath *ln = [NSBezierPath bezierPath];
        [ln setLineWidth:1.0];
        [ln moveToPoint:NSMakePoint(b.size.width - off, 2.0)];
        [ln lineToPoint:NSMakePoint(b.size.width - 2.0, off)];
        [ln stroke];
    }
}
@end

// Carbon global-hotkey callback → toggle both pets (fires on ⌥⌘P anywhere).
static OSStatus PetsHotKeyHandler(EventHandlerCallRef next, EventRef ev, void *userData) {
    (void)next; (void)ev;
    PetController *ctrl = (__bridge PetController *)userData;
    [ctrl toggleBothPets:nil];
    return noErr;
}

@implementation PetController

- (instancetype)init {
    self = [super init];
    if (!self) return nil;

    // Load all sprite frames
    NSBundle *bundle = [NSBundle mainBundle];
    for (int s = 0; s < kStateCount; s++) {
        for (int f = 0; f < kMaxFrames[s]; f++) {
            NSString *name = [NSString stringWithFormat:@"%s_%02d",kStateNames[s],f];
            NSString *path = [bundle pathForResource:name ofType:@"png"];
            if (path) {
                _frames[s][f] = [[NSImage alloc] initWithContentsOfFile:path];
                if (_frames[s][f])
                    [_frames[s][f] setSize:NSMakeSize(PET_W, PET_H)];
            }
        }
    }

    // Load token-indicator frame asset
    NSString *framePath = [bundle pathForResource:@"clawd-frame" ofType:@"png"];
    if (framePath) {
        _frameImg = [[NSImage alloc] initWithContentsOfFile:framePath];
        if (_frameImg) [_frameImg setSize:NSMakeSize(FRAME_W, FRAME_H)];
    }

    _state      = kIdle;
    _prevState  = kWaiting;
    _frameIdx   = 0;
    _lastActivity = [NSDate timeIntervalSinceReferenceDate];

    // Window sized to fit the full token-indicator frame, scaled to saved size
    _scale       = loadScale();
    NSPoint pos  = loadPosition();
    NSRect  rect = NSMakeRect(pos.x, pos.y, FRAME_W * _scale, FRAME_H * _scale);
    _win = [[NSWindow alloc]
        initWithContentRect:rect
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [_win setLevel:WIN_LEVEL];
    [_win setBackgroundColor:[NSColor clearColor]];
    [_win setOpaque:NO];
    [_win setHasShadow:NO];
    [_win setIgnoresMouseEvents:NO];
    [_win setCollectionBehavior:
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorStationary];

    // Pet sprite — centered inside the frame cutout
    _iv = [[NSImageView alloc] initWithFrame:NSMakeRect(PET_X, PET_Y, PET_W, PET_H)];
    [_iv setImageScaling:NSImageScaleAxesIndependently];
    [_iv setImage:_frames[kIdle][0]];

    // Token-indicator frame — fills the whole window, sits on top of pet
    _frameIV = [[NSImageView alloc] initWithFrame:NSMakeRect(0,0,FRAME_W,FRAME_H)];
    [_frameIV setImageScaling:NSImageScaleAxesIndependently];
    [_frameIV setImage:_frameImg];

    PetView *pv = [[PetView alloc] initWithFrame:NSMakeRect(0,0,FRAME_W,FRAME_H)];
    [pv setController:self];
    [pv addSubview:_iv];        // pet behind
    [pv addSubview:_frameIV];   // frame in front (transparent center lets pet show through)

    // Gauge fill views (drawn on top of the frame, inside the channel cutouts)
    _gauge5h = [[GaugeView alloc] initWithFrame:
        NSMakeRect(GAUGE_L_X, GAUGE_Y, GAUGE_W, GAUGE_H)];
    _gaugeW  = [[GaugeView alloc] initWithFrame:
        NSMakeRect(GAUGE_R_X, GAUGE_Y, GAUGE_W, GAUGE_H)];
    [pv addSubview:_gauge5h];
    [pv addSubview:_gaugeW];

    // Dynamic text overlays
    NSColor *salmon = [NSColor colorWithCalibratedRed:232/255.0 green:149/255.0 blue:109/255.0 alpha:1.0];

    // $ amount — sits close to the asset's "$" symbol (which ends at x≈58). LEFT-aligned.
    // The $ box spans Cocoa y=144-168 (24 tall). NSTextField draws toward bottom of its frame,
    // so we raise the frame so glyphs sit visually centered.
    _lblDollar = [[NSTextField alloc] initWithFrame:NSMakeRect(60, 153, 60, 14)];
    [_lblDollar setBezeled:NO]; [_lblDollar setDrawsBackground:NO]; [_lblDollar setEditable:NO]; [_lblDollar setSelectable:NO];
    [_lblDollar setAlignment:NSTextAlignmentLeft];
    [_lblDollar setTextColor:salmon];
    [_lblDollar setFont:[NSFont fontWithName:@"Menlo-Bold" size:11]];
    [_lblDollar setStringValue:@"..."];
    [pv addSubview:_lblDollar];

    // Bottom-left info banner — covers and replaces the asset's small "5h" box
    _banner5h = [[InfoBanner alloc] initWithFrame:NSMakeRect(5, 5, 65, 32)];
    [_banner5h setPct:@"5h --" time:@"" color:salmon];
    [pv addSubview:_banner5h];

    // Bottom-right info banner — covers and replaces the asset's small "W" box
    _bannerW  = [[InfoBanner alloc] initWithFrame:NSMakeRect(FRAME_W-70, 5, 65, 32)];
    [_bannerW setPct:@"W --"  time:@"" color:salmon];
    [pv addSubview:_bannerW];

    // Resize grip — frontmost, bottom-right corner (visual only; PetView drives drag)
    _grip = [[GripView alloc] initWithFrame:NSMakeRect(FRAME_W - GRIP_ZONE, 0, GRIP_ZONE, GRIP_ZONE)];
    [pv addSubview:_grip];

    [_win setContentView:pv];
    // Keep the content coordinate system fixed at base size; the (possibly
    // larger) window frame then scales the whole pet uniformly. This is what
    // makes the sprite, gauges, banners, and text all grow together.
    [pv setBounds:NSMakeRect(0, 0, FRAME_W, FRAME_H)];
    [_win orderFrontRegardless];

    // ─── Menu bar toggle ────────────────────────────────────────────────
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [_statusItem.button setTitle:@"🦑"];
    NSMenu *m = [[NSMenu alloc] init];
    NSMenuItem *di = [[NSMenuItem alloc] initWithTitle:@"Open Usage Dashboard" action:@selector(openDashboard:) keyEquivalent:@"d"];
    [di setTarget:self];
    [m addItem:di];
    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *hi = [[NSMenuItem alloc] initWithTitle:@"Hide Both Pets  (⌥⌘P)" action:@selector(toggleBothPets:) keyEquivalent:@""];
    [hi setTarget:self];
    [m addItem:hi];
    _hideItem = hi;
    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *qi = [[NSMenuItem alloc] initWithTitle:@"Quit Both Pets" action:@selector(quit:) keyEquivalent:@"q"];
    [qi setTarget:self];
    [m addItem:qi];
    [_statusItem setMenu:m];

    // ─── Global hotkey: ⌥⌘P hides/shows BOTH pets ───────────────────────
    // Carbon RegisterEventHotKey is system-wide and needs NO accessibility
    // permission, so it works instantly (even over a fullscreen movie).
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&PetsHotKeyHandler, 1, &spec, (__bridge void *)self, NULL);
    EventHotKeyID hkID; hkID.signature = 'PETS'; hkID.id = 1;
    EventHotKeyRef hkRef;
    RegisterEventHotKey(kVK_ANSI_P, cmdKey | optionKey, hkID,
                        GetApplicationEventTarget(), 0, &hkRef);

    // ─── Restore hidden state across restarts ───────────────────────────
    _hidden = petsWantHidden();
    if (_hidden) {
        [_win orderOut:nil];
        [_hideItem setTitle:@"Show Both Pets  (⌥⌘P)"];
    }

    // Animation timer (10 fps)
    [NSTimer scheduledTimerWithTimeInterval:(1.0/FPS)
                                     target:self selector:@selector(animTick:)
                                   userInfo:nil repeats:YES];
    // State poll timer (0.5 s)
    [NSTimer scheduledTimerWithTimeInterval:POLL_SEC
                                     target:self selector:@selector(pollState:)
                                   userInfo:nil repeats:YES];
    // Data poll timer (rate-limits + tokens, 3 s)
    [NSTimer scheduledTimerWithTimeInterval:DATA_POLL
                                     target:self selector:@selector(pollData:)
                                   userInfo:nil repeats:YES];
    // Fire once immediately so we don't show "--" for the first 3 seconds
    [self pollData:nil];

    return self;
}

- (void)setStateTo:(PetState)newState {
    if (newState == _state) return;
    // Don't interrupt a one-shot unless it's a drag direction change
    if (isOneShot(_state) && _oneShotCount > 0 && !isOneShot(newState)
        && newState != kRunLeft && newState != kRunRight) return;

    _prevState    = _state;
    _state        = newState;
    _frameIdx     = 0;
    _oneShotCount = isOneShot(newState) ? kMaxFrames[newState] : 0;
}

- (void)animTick:(NSTimer *)t {
    int total = kMaxFrames[_state];
    NSImage *img = _frames[_state][_frameIdx];
    if (img) [_iv setImage:img];

    _frameIdx = (_frameIdx + 1) % total;

    // One-shot: count down frames, then revert
    if (isOneShot(_state)) {
        _oneShotCount--;
        if (_oneShotCount <= 0)
            [self setStateTo:_prevState];
    }
}

- (void)startDrag:(CGFloat)dx {
    if (!_dragging) { _prevState = _state; _dragging = YES; }
    [self setStateTo:(dx > 0 ? kRunRight : kRunLeft)];
}

- (void)endDrag {
    _dragging = NO;
    [self setStateTo:_prevState];
}

- (void)applyScale:(CGFloat)k anchorFrame:(NSRect)startFrame {
    if (k < 1.0) k = 1.0;
    if (k > MAX_SCALE) k = MAX_SCALE;
    _scale = k;
    CGFloat w = FRAME_W * k, h = FRAME_H * k;
    CGFloat topY = startFrame.origin.y + startFrame.size.height;  // keep top edge fixed
    NSRect nf = NSMakeRect(startFrame.origin.x, topY - h, w, h);
    [_win setFrame:nf display:YES];
    // Re-assert the base coordinate system so content scales to fill the frame.
    [[_win contentView] setBounds:NSMakeRect(0, 0, FRAME_W, FRAME_H)];
}

- (void)saveState {
    if (_win) savePosition([_win frame].origin, _scale);
}

- (void)toggleBothPets:(id)sender {
    _hidden = !_hidden;
    petsSetHidden(_hidden);                  // flip the shared flag → the Codex ring pet reacts too
    if (_hidden) [_win orderOut:nil];        // hide this (Clawd) pet immediately
    else         [_win orderFrontRegardless];
    [_hideItem setTitle:_hidden ? @"Show Both Pets  (⌥⌘P)" : @"Hide Both Pets  (⌥⌘P)"];
}

- (void)openDashboard:(id)sender {
    // Prefer the local server (has the live "Refresh now" button). If the
    // server isn't up, fall back to the standalone file:// snapshot.
    NSURL *served   = [NSURL URLWithString:@"http://127.0.0.1:18791/dashboard.html"];
    NSURL *checkURL = [NSURL URLWithString:@"http://127.0.0.1:18791/api/status"];
    NSURLRequest *req = [NSURLRequest requestWithURL:checkURL
                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                     timeoutInterval:1.0];
    NSURLResponse *resp = nil;
    [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:nil];
    if (resp) {
        [[NSWorkspace sharedWorkspace] openURL:served];
    } else {
        // The dashboard needs a local server (it fetches rollup.json, which
        // file:// won't allow). Tell the user how to start it.
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Dashboard isn't running";
        a.informativeText = @"Start it from the repo's dashboard folder:\n\n"
                             "    python3 aggregator.py && python3 -m http.server 18791\n\n"
                             "Then choose Open Dashboard again.";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

- (void)quit:(id)sender {
    // Quit BOTH pets: stop the Codex ring pet, then quit self.
    system("/usr/bin/pkill -f 'CodexPetLimitRings.app/Contents/MacOS/CodexPetLimitRings' >/dev/null 2>&1");
    [NSApp terminate:nil];
}

- (void)pollData:(NSTimer *)t {
    NSString *rlPath = [NSHomeDirectory() stringByAppendingPathComponent:@".clawd-pet-rate-limits.json"];
    NSString *tkPath = [NSHomeDirectory() stringByAppendingPathComponent:@".clawd-pet-tokens.json"];

    NSColor *salmon = [NSColor colorWithCalibratedRed:232/255.0 green:149/255.0 blue:109/255.0 alpha:1.0];
    NSColor *amber  = [NSColor colorWithCalibratedRed:212/255.0 green:168/255.0 blue: 67/255.0 alpha:1.0];
    NSColor *red    = [NSColor colorWithCalibratedRed:204/255.0 green: 76/255.0 blue: 51/255.0 alpha:1.0];

    // Rate-limits file (from CC statusline)
    NSData *rlData = [NSData dataWithContentsOfFile:rlPath];
    if (rlData) {
        NSDictionary *rl = [NSJSONSerialization JSONObjectWithData:rlData options:0 error:nil];
        if (rl) {
            NSDictionary *fh = rl[@"five_hour"];
            if (fh && fh != (id)[NSNull null] && fh[@"used_pct"] && fh[@"used_pct"] != [NSNull null]) {
                CGFloat used = [fh[@"used_pct"] doubleValue];
                CGFloat left = 100.0 - used;
                NSColor *c = (left < 25) ? red : (left < 50 ? amber : salmon);
                [_gauge5h setFill:(left/100.0) color:c];
                NSString *pctStr  = [NSString stringWithFormat:@"5h %.0f%%", left];
                NSString *timeStr = @"";
                if (fh[@"resets_at"] && fh[@"resets_at"] != [NSNull null]) {
                    NSString *rs = fh[@"resets_at"];
                    NSDateFormatter *df = [[NSDateFormatter alloc] init];
                    [df setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss'Z'"];
                    [df setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
                    NSDate *resetDate = [df dateFromString:rs];
                    if (resetDate) {
                        NSTimeInterval secs = [resetDate timeIntervalSinceNow];
                        if (secs > 0) {
                            int h = (int)(secs / 3600);
                            int m = (int)((secs - h*3600) / 60);
                            timeStr = h > 0 ? [NSString stringWithFormat:@"%dh%02dm", h, m]
                                            : [NSString stringWithFormat:@"%dm", m];
                        } else { timeStr = @"0m"; }
                    }
                }
                [_banner5h setPct:pctStr time:timeStr color:c];
                if (left < 25 && _last5hUsed < 75) {
                    if (!_dragging) [self setStateTo:kFailed];
                }
                _last5hUsed = used;
            } else {
                [_banner5h setPct:@"5h --" time:@"wait" color:salmon];
                [_gauge5h setFill:0 color:salmon];
            }
            NSDictionary *sw = rl[@"seven_day"];
            if (sw && sw != (id)[NSNull null] && sw[@"used_pct"] && sw[@"used_pct"] != [NSNull null]) {
                CGFloat used = [sw[@"used_pct"] doubleValue];
                CGFloat left = 100.0 - used;
                NSColor *c = (left < 25) ? red : (left < 50 ? amber : salmon);
                [_gaugeW setFill:(left/100.0) color:c];
                NSString *pctStr  = [NSString stringWithFormat:@"W %.0f%%", left];
                NSString *timeStr = @"";
                if (sw[@"resets_at"] && sw[@"resets_at"] != [NSNull null]) {
                    NSString *rs = sw[@"resets_at"];
                    NSDateFormatter *df = [[NSDateFormatter alloc] init];
                    [df setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss'Z'"];
                    [df setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
                    NSDate *resetDate = [df dateFromString:rs];
                    if (resetDate) {
                        NSTimeInterval secs = [resetDate timeIntervalSinceNow];
                        if (secs > 0) {
                            int d = (int)(secs / 86400);
                            int h = (int)((secs - d*86400) / 3600);
                            timeStr = d > 0 ? [NSString stringWithFormat:@"%dd%dh", d, h]
                                            : [NSString stringWithFormat:@"%dh", h];
                        } else { timeStr = @"0h"; }
                    }
                }
                [_bannerW setPct:pctStr time:timeStr color:c];
            } else {
                [_bannerW setPct:@"W --" time:@"wait" color:salmon];
                [_gaugeW setFill:0 color:salmon];
            }
        }
    }

    // Tokens file (from token-tracker.py) — for $ display
    NSData *tkData = [NSData dataWithContentsOfFile:tkPath];
    if (tkData) {
        NSDictionary *tk = [NSJSONSerialization JSONObjectWithData:tkData options:0 error:nil];
        if (tk && tk[@"cost_week_usd"]) {
            CGFloat cost = [tk[@"cost_week_usd"] doubleValue];
            // Always show exact rounded-dollar value (no "k" abbreviation)
            [_lblDollar setStringValue:[NSString stringWithFormat:@"%.0f", cost]];
        }
    }
}

- (void)pollState:(NSTimer *)t {
    // Sync visibility to the shared flag every tick, so hide/show works no
    // matter what flips it (menu, ⌥⌘P hotkey, or anything else).
    BOOL wantHidden = petsWantHidden();
    if (wantHidden != _hidden) {
        _hidden = wantHidden;
        if (_hidden) [_win orderOut:nil]; else [_win orderFrontRegardless];
        [_hideItem setTitle:_hidden ? @"Show Both Pets  (⌥⌘P)" : @"Hide Both Pets  (⌥⌘P)"];
    }
    if (_dragging) return;   // don't override drag animation
    NSData *data = [NSData dataWithContentsOfFile:stateFilePath()];
    if (!data) return;

    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!d) return;

    NSTimeInterval ts = [d[@"ts"] doubleValue];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval age = now - ts;

    // Stale → idle
    if (age > IDLE_AFTER) { [self setStateTo:kIdle]; return; }

    _lastActivity = now;
    NSString *stateStr = d[@"state"];
    PetState  newState = _state;

    if      ([stateStr isEqual:@"running"])   newState = kRunning;
    else if ([stateStr isEqual:@"review"])    newState = kReview;
    else if ([stateStr isEqual:@"waiting"])   newState = kWaiting;
    else if ([stateStr isEqual:@"waving"])    newState = kWaving;
    else if ([stateStr isEqual:@"jumping"])   newState = kJumping;
    else if ([stateStr isEqual:@"failed"])    newState = kFailed;
    else if ([stateStr isEqual:@"idle"])      newState = kIdle;

    [self setStateTo:newState];
}

@end

// ─── Entry ───────────────────────────────────────────────────────────────────
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        PetController *ctrl = [[PetController alloc] init];
        (void)ctrl;
        [app run];
    }
    return 0;
}
