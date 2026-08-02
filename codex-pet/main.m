#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#import <sqlite3.h>
#import <math.h>

static NSString * const RingsVisibleKey = @"CodexPetLimitRings.ringsVisible";
static NSString * const HelperOwnsRickKey = @"CodexPetLimitRings.helperOwnsRick";
static NSString * const DrawHelperRickKey = @"CodexPetLimitRings.drawHelperRick";
static NSTimeInterval const PetPollInterval = 0.20;
static NSTimeInterval const UsagePollInterval = 3.0;
static NSTimeInterval const LastPetFrameGraceInterval = 2.0;
static CGFloat const NormalPetWidth = 80.0;
static CGFloat const FallbackPetWidth = 87.0;
static CGFloat const FallbackPetHeight = 95.0;
static CGFloat const OversizedPetRepairThreshold = 96.0;
static CGFloat const CodexAvatarWindowDefaultWidth = 356.0;
static CGFloat const CodexAvatarWindowDefaultHeight = 320.0;
static CGFloat const CodexMascotDefaultLeft = 248.0;
static CGFloat const CodexMascotDefaultTop = 98.0;
static CGFloat const CodexMascotDefaultWidth = 80.0;
static CGFloat const CodexMascotDefaultHeight = 87.0;
static CGFloat const ChatGPTAvatarWindowWidth = 408.0;
static CGFloat const ChatGPTAvatarWindowHeight = 400.0;
static CGFloat const ChatGPTMascotCenterLeft = 203.5;
static CGFloat const ChatGPTMascotCenterTop = 61.0;
static CGFloat const ChatGPTMascotVisualCenterFromAnchorX = 57.0;

@protocol RingViewDragDelegate <NSObject>
- (void)ringViewMouseDown:(NSEvent *)event;
- (void)ringViewMouseDragged:(NSEvent *)event;
- (void)ringViewMouseUp:(NSEvent *)event;
@end

@interface UsageState : NSObject
@property(nonatomic) double shortRemaining;
@property(nonatomic) double weeklyRemaining;
@property(nonatomic) double shortResetAfterSeconds;
@property(nonatomic) double weeklyResetAfterSeconds;
@property(nonatomic) double observedAt;
@property(nonatomic, copy) NSString *source;
@property(nonatomic, copy) NSString *planType;
@property(nonatomic) double costWeekUSD;
@end

@implementation UsageState
@end

static NSString *HomePath(void) {
    return NSHomeDirectory();
}

// Shared "hide both pets" flag, written by the Clawd pet's menu/⌥⌘P hotkey.
// "1" = hide. When set, this Codex ring pet hides its portal too, so one
// control takes down both pets together.
static BOOL petsWantHidden(void) {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@".desktop-pets-hidden"];
    NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    return [[s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            isEqualToString:@"1"];
}

static NSString *CodexHome(void) {
    NSString *env = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_HOME"];
    if (env.length > 0) {
        return env;
    }
    return [HomePath() stringByAppendingPathComponent:@".codex"];
}

static NSDictionary *ReadJSONFile(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) {
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

static NSDictionary *ResolvedStoredAvatarBounds(NSDictionary *stateRoot);
static BOOL CurrentAvatarWindowUsesChatGPTLayout(void);

static CGFloat RickAutoAlignDY(void) {
    if (CurrentAvatarWindowUsesChatGPTLayout()) {
        // The current ChatGPT canvas has a dedicated measured mascot profile.
        // Applying the old Codex fallback nudge would move the portal 68pt low.
        return 0.0;
    }
    NSDictionary *root = ReadJSONFile([CodexHome() stringByAppendingPathComponent:@".codex-global-state.json"]);
    NSDictionary *nested = [root[@"electron-persisted-atom-state"] isKindOfClass:[NSDictionary class]]
        ? root[@"electron-persisted-atom-state"]
        : nil;
    NSDictionary *stateRoot = [nested[@"electron-avatar-overlay-bounds"] isKindOfClass:[NSDictionary class]]
        ? nested
        : root;
    NSDictionary *bounds = ResolvedStoredAvatarBounds(stateRoot);
    NSDictionary *mascot = [bounds[@"mascot"] isKindOfClass:[NSDictionary class]]
        ? bounds[@"mascot"]
        : nil;
    NSString *placement = [bounds[@"placement"] isKindOfClass:[NSString class]]
        ? bounds[@"placement"]
        : @"";
    NSNumber *top = [mascot[@"top"] isKindOfClass:[NSNumber class]]
        ? mascot[@"top"]
        : nil;
    CGFloat mascotTop = top ? top.doubleValue : CodexMascotDefaultTop;
    NSDictionary *anchor = [bounds[@"anchor"] isKindOfClass:[NSDictionary class]]
        ? bounds[@"anchor"]
        : nil;
    NSNumber *anchorX = [anchor[@"x"] isKindOfClass:[NSNumber class]] ? anchor[@"x"] : nil;
    NSNumber *anchorY = [anchor[@"y"] isKindOfClass:[NSNumber class]] ? anchor[@"y"] : nil;
    NSNumber *anchorWidth = [anchor[@"width"] isKindOfClass:[NSNumber class]] ? anchor[@"width"] : nil;
    NSNumber *anchorHeight = [anchor[@"height"] isKindOfClass:[NSNumber class]] ? anchor[@"height"] : nil;

    if (!bounds || !mascot || placement.length == 0) {
        // Codex may fail or delay writing .codex-global-state.json. In that
        // state the helper uses the live 356x320 avatar window plus default
        // mascot offsets, which needs the same visual compensation as the
        // expanded bottom-end layout.
        return 68.0;
    }
    if (anchorX && anchorY && anchorWidth && anchorHeight &&
        anchorWidth.doubleValue > 0 && anchorHeight.doubleValue > 0) {
        // The persisted absolute anchor is already the stable pet frame. The
        // legacy dy rules below only compensate fallback math that rebuilds the
        // pet frame from the outer Electron window plus mascot offsets.
        return 0.0;
    }
    if ([placement isEqualToString:@"bottom-end"]) {
        // Current Codex builds report the expanded bottom-end avatar as
        // mascot_top≈109; that rect already tracks the real Rick. Compact
        // bottom-end (top≈8) and older/stale 80-104pt layouts need the legacy
        // compensation to keep the portal on the native animated Rick.
        return mascotTop >= 105.0 ? 0.0 : ((mascotTop <= 20.0 || mascotTop >= 80.0) ? 68.0 : 0.0);
    }
    if ([placement isEqualToString:@"top-end"] || mascotTop > 160.0) {
        return 45.0;
    }
    return 0.0;
}

static BOOL RickManualAlignAllowed(void) {
    NSString *env = [[[NSProcessInfo processInfo] environment] objectForKey:@"RICK_PET_ALLOW_MANUAL_ALIGN"];
    if (env.length == 0) {
        return NO;
    }
    NSString *lower = env.lowercaseString;
    return [lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"];
}

// Live alignment correction read from ~/.rick-pet-align.json.
// Production stays in auto mode so a stale tuning file cannot silently move
// Rick away from the portal after install or a future Codex layout change.
static void RickAlignOffset(CGFloat *dx, CGFloat *dy) {
    *dx = 0.0;
    *dy = RickAutoAlignDY();
    NSString *path = [HomePath() stringByAppendingPathComponent:@".rick-pet-align.json"];
    NSDictionary *d = ReadJSONFile(path);
    if (![d isKindOfClass:[NSDictionary class]]) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [@"{\"dx\":0,\"mode\":\"auto\"}\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        return;
    }
    NSString *mode = [d[@"mode"] isKindOfClass:[NSString class]] ? d[@"mode"] : @"auto";
    id x = d[@"dx"];
    id y = d[@"dy"];

    if (![mode isEqualToString:@"manual"] || !RickManualAlignAllowed()) {
        BOOL shouldRepair = ![mode isEqualToString:@"auto"];
        if ([x isKindOfClass:[NSNumber class]] && fabs([x doubleValue]) > 0.01) {
            shouldRepair = YES;
        }
        if (shouldRepair) {
            [@"{\"dx\":0,\"mode\":\"auto\"}\n" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        return;
    }

    if ([x isKindOfClass:[NSNumber class]]) {
        *dx = [x doubleValue];
    }
    if ([y isKindOfClass:[NSNumber class]]) {
        *dy = [y doubleValue];
    }
}

static NSString *RickPositionPath(void) {
    return [HomePath() stringByAppendingPathComponent:@".rick-pet-position.json"];
}

static BOOL HelperOwnsRick(void) {
    NSString *env = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_HELPER_OWNS_RICK"];
    if (env.length > 0) {
        NSString *lower = env.lowercaseString;
        return [lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"];
    }
    return [[NSUserDefaults standardUserDefaults] boolForKey:HelperOwnsRickKey];
}

static BOOL DrawHelperRick(void) {
    NSString *env = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_DRAW_HELPER_RICK"];
    if (env.length > 0) {
        NSString *lower = env.lowercaseString;
        return [lower isEqualToString:@"1"] || [lower isEqualToString:@"true"] || [lower isEqualToString:@"yes"];
    }
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:DrawHelperRickKey];
    return stored ? [[NSUserDefaults standardUserDefaults] boolForKey:DrawHelperRickKey] : NO;
}

static NSNumber *NumberValue(id value) {
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}

static NSDictionary *DictionaryValue(id value) {
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

static BOOL PositiveRectDictionary(NSDictionary *rect) {
    NSNumber *width = NumberValue(rect[@"width"]);
    NSNumber *height = NumberValue(rect[@"height"]);
    return width && height && width.doubleValue > 0 && height.doubleValue > 0;
}

static BOOL StoredBoundsHasAvatarGeometry(NSDictionary *bounds) {
    if (![bounds isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    if (PositiveRectDictionary(DictionaryValue(bounds[@"anchor"]))) {
        return YES;
    }
    NSDictionary *mascot = DictionaryValue(bounds[@"mascot"]);
    return PositiveRectDictionary(mascot) &&
        NumberValue(mascot[@"left"]) && NumberValue(mascot[@"top"]);
}

static NSDictionary *ResolvedStoredAvatarBounds(NSDictionary *stateRoot) {
    NSDictionary *top = DictionaryValue(stateRoot[@"electron-avatar-overlay-bounds"]);
    if (!top || StoredBoundsHasAvatarGeometry(top)) {
        return top;
    }

    NSDictionary *displayBounds = DictionaryValue(top[@"displayBounds"]);
    NSNumber *displayWidth = NumberValue(displayBounds[@"width"]);
    NSNumber *displayHeight = NumberValue(displayBounds[@"height"]);
    if (displayWidth && displayHeight) {
        NSString *resolutionKey = [NSString stringWithFormat:@"%.0fx%.0f",
                                   displayWidth.doubleValue,
                                   displayHeight.doubleValue];
        NSDictionary *byResolution = DictionaryValue(top[@"byResolution"]);
        NSDictionary *candidate = DictionaryValue(byResolution[resolutionKey]);
        if (StoredBoundsHasAvatarGeometry(candidate)) {
            return candidate;
        }
    }

    NSNumber *displayID = NumberValue(top[@"displayId"]);
    if (displayID) {
        NSDictionary *byDisplayID = DictionaryValue(top[@"byDisplayId"]);
        NSDictionary *candidate = DictionaryValue(byDisplayID[displayID.stringValue]);
        if (StoredBoundsHasAvatarGeometry(candidate)) {
            return candidate;
        }
    }
    return top;
}

static BOOL AvatarOverlayIsOpen(void) {
    NSDictionary *root = ReadJSONFile([CodexHome() stringByAppendingPathComponent:@".codex-global-state.json"]);
    NSDictionary *nested = DictionaryValue(root[@"electron-persisted-atom-state"]);
    NSDictionary *stateRoot = DictionaryValue(nested[@"electron-avatar-overlay-bounds"])
        ? nested
        : root;
    id openValue = stateRoot[@"electron-avatar-overlay-open"];
    return ![openValue isKindOfClass:[NSNumber class]] || [openValue boolValue];
}

static BOOL IsCodexAvatarOwner(NSString *owner) {
    return [owner isEqualToString:@"Codex"] || [owner isEqualToString:@"ChatGPT"];
}

static CGRect RectFromWindowBounds(NSDictionary *bounds) {
    NSNumber *x = NumberValue(bounds[@"X"]);
    NSNumber *y = NumberValue(bounds[@"Y"]);
    NSNumber *width = NumberValue(bounds[@"Width"]);
    NSNumber *height = NumberValue(bounds[@"Height"]);
    if (!x || !y || !width || !height) {
        return CGRectNull;
    }
    return CGRectMake(x.doubleValue, y.doubleValue, width.doubleValue, height.doubleValue);
}

typedef struct {
    CGRect bounds;
} LiveCodexAvatarWindow;

static BOOL IsChatGPTAvatarWindowBounds(CGRect bounds) {
    return !CGRectIsNull(bounds) &&
        fabs(CGRectGetWidth(bounds) - ChatGPTAvatarWindowWidth) <= 4.0 &&
        fabs(CGRectGetHeight(bounds) - ChatGPTAvatarWindowHeight) <= 4.0;
}

static CGRect DefaultMascotFrameForLiveBounds(CGRect bounds) {
    if (IsChatGPTAvatarWindowBounds(bounds)) {
        return CGRectMake(CGRectGetMinX(bounds) + ChatGPTMascotCenterLeft - CodexMascotDefaultWidth / 2.0,
                          CGRectGetMinY(bounds) + ChatGPTMascotCenterTop - CodexMascotDefaultHeight / 2.0,
                          CodexMascotDefaultWidth,
                          CodexMascotDefaultHeight);
    }
    return CGRectMake(CGRectGetMinX(bounds) + CodexMascotDefaultLeft,
                      CGRectGetMinY(bounds) + CodexMascotDefaultTop,
                      CodexMascotDefaultWidth,
                      CodexMascotDefaultHeight);
}

static CGRect ChatGPTMascotFrameForLiveBounds(CGRect bounds, NSNumber *persistedAnchorX) {
    CGFloat centerX = persistedAnchorX
        ? persistedAnchorX.doubleValue + ChatGPTMascotVisualCenterFromAnchorX
        : CGRectGetMinX(bounds) + ChatGPTMascotCenterLeft;
    return CGRectMake(centerX - CodexMascotDefaultWidth / 2.0,
                      CGRectGetMinY(bounds) + ChatGPTMascotCenterTop - CodexMascotDefaultHeight / 2.0,
                      CodexMascotDefaultWidth,
                      CodexMascotDefaultHeight);
}

static LiveCodexAvatarWindow LiveCodexAvatarWindowInfo(CGSize expectedSize) {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
                                                                    kCGNullWindowID));
    LiveCodexAvatarWindow best = { CGRectNull };
    CGFloat bestScore = CGFLOAT_MAX;
    for (NSDictionary *window in windows) {
        NSString *owner = [window[(NSString *)kCGWindowOwnerName] isKindOfClass:[NSString class]]
            ? window[(NSString *)kCGWindowOwnerName]
            : @"";
        if (!IsCodexAvatarOwner(owner)) {
            continue;
        }

        NSNumber *layer = NumberValue(window[(NSString *)kCGWindowLayer]);
        if (!layer || layer.integerValue <= 0) {
            continue;
        }

        CGRect rect = RectFromWindowBounds(DictionaryValue(window[(NSString *)kCGWindowBounds]));
        if (CGRectIsNull(rect)) {
            continue;
        }
        CGFloat width = CGRectGetWidth(rect);
        CGFloat height = CGRectGetHeight(rect);
        if (width < 100.0 || width > 500.0 || height < 100.0 || height > 500.0) {
            continue;
        }

        CGFloat score = 0.0;
        if (expectedSize.width > 0.0 && expectedSize.height > 0.0) {
            score = fabs(width - expectedSize.width) + fabs(height - expectedSize.height);
            if (score > 80.0) {
                continue;
            }
        } else {
            score = fabs(width - 356.0) + fabs(height - 320.0);
        }

        if (score < bestScore) {
            bestScore = score;
            best.bounds = rect;
        }
    }
    return best;
}

static BOOL CurrentAvatarWindowUsesChatGPTLayout(void) {
    LiveCodexAvatarWindow live = LiveCodexAvatarWindowInfo(CGSizeZero);
    return IsChatGPTAvatarWindowBounds(live.bounds);
}

static BOOL ExternalFloatingWindowOverlaps(CGRect topLeftRect) {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
                                                                    kCGNullWindowID));
    NSInteger floatingLevel = CGWindowLevelForKey(kCGFloatingWindowLevelKey);
    for (NSDictionary *window in windows) {
        NSString *owner = [window[(NSString *)kCGWindowOwnerName] isKindOfClass:[NSString class]]
            ? window[(NSString *)kCGWindowOwnerName]
            : @"";
        if ([owner isEqualToString:@"Codex Pet Limit Rings"] ||
            [owner isEqualToString:@"Codex"] ||
            [owner isEqualToString:@"ChatGPT"] ||
            [owner isEqualToString:@"Window Server"] ||
            [owner isEqualToString:@"Dock"]) {
            continue;
        }

        NSNumber *layer = NumberValue(window[(NSString *)kCGWindowLayer]);
        if (!layer || layer.integerValue < floatingLevel) {
            continue;
        }

        CGRect rect = RectFromWindowBounds(DictionaryValue(window[(NSString *)kCGWindowBounds]));
        if (CGRectIsNull(rect) || (CGRectGetHeight(rect) <= 50.0 && CGRectGetMinY(rect) <= 2.0)) {
            continue;
        }
        if (CGRectIntersectsRect(rect, topLeftRect)) {
            return YES;
        }
    }
    return NO;
}

static NSDictionary *FirstDictionary(NSDictionary *root, NSArray<NSString *> *keys) {
    if (![root isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    for (NSString *key in keys) {
        NSDictionary *value = DictionaryValue(root[key]);
        if (value) {
            return value;
        }
    }
    return nil;
}

static NSNumber *FirstNumber(NSDictionary *root, NSArray<NSString *> *keys) {
    if (![root isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    for (NSString *key in keys) {
        NSNumber *value = NumberValue(root[key]);
        if (value) {
            return value;
        }
    }
    return nil;
}

static double ReadRickCostWeekUSD(void) {
    NSString *path = [HomePath() stringByAppendingPathComponent:@".rick-pet-tokens.json"];
    NSDictionary *d = ReadJSONFile(path);
    if (!d) { return -1.0; }
    NSNumber *cost = NumberValue(d[@"cost_week_usd"]);
    return cost ? cost.doubleValue : -1.0;
}

static UsageState *EmptyUsageState(void) {
    UsageState *state = [UsageState new];
    state.shortRemaining = 0;
    state.weeklyRemaining = 0;
    state.shortResetAfterSeconds = -1;
    state.weeklyResetAfterSeconds = -1;
    state.observedAt = 0;
    state.source = @"waiting";
    state.planType = @"unknown";
    state.costWeekUSD = -1.0;
    return state;
}

static double ResetAfterSeconds(NSDictionary *window, BOOL preferAbsoluteTime) {
    if (![window isKindOfClass:[NSDictionary class]]) {
        return -1;
    }

    if (preferAbsoluteTime) {
        NSNumber *resetAt = FirstNumber(window, @[@"reset_at", @"resets_at"]);
        if (resetAt) {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            return fmax(0, resetAt.doubleValue - now);
        }
    }

    NSNumber *resetAfter = FirstNumber(window, @[@"reset_after_seconds"]);
    if (resetAfter) {
        return fmax(0, resetAfter.doubleValue);
    }

    NSNumber *resetAt = FirstNumber(window, @[@"reset_at", @"resets_at"]);
    if (resetAt) {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        return fmax(0, resetAt.doubleValue - now);
    }

    return -1;
}

static double WindowSeconds(NSDictionary *window, double fallback) {
    NSNumber *minutes = FirstNumber(window, @[@"window_minutes"]);
    if (minutes && minutes.doubleValue > 0) {
        return minutes.doubleValue * 60.0;
    }
    NSNumber *seconds = FirstNumber(window, @[@"limit_window_seconds", @"window_seconds"]);
    if (seconds && seconds.doubleValue > 0) {
        return seconds.doubleValue;
    }
    return fallback;
}

static BOOL WindowHasUsage(NSDictionary *window) {
    return FirstNumber(window, @[@"used_percent", @"remaining_percent"]) != nil;
}

static double RemainingPercent(NSDictionary *window) {
    NSNumber *remaining = FirstNumber(window, @[@"remaining_percent"]);
    NSNumber *used = FirstNumber(window, @[@"used_percent"]);
    double value = remaining ? remaining.doubleValue : 100.0 - used.doubleValue;
    return fmax(0, fmin(100, value));
}

static NSString *FormatResetDuration(double seconds) {
    if (seconds < 0 || !isfinite(seconds)) {
        return @"--";
    }
    if (seconds <= 0) {
        return @"now";
    }

    if (seconds >= 24.0 * 60.0 * 60.0) {
        NSInteger totalHours = (NSInteger)ceil(seconds / 3600.0);
        NSInteger days = totalHours / 24;
        NSInteger hours = totalHours % 24;
        return [NSString stringWithFormat:@"%ldd%ldh", (long)days, (long)hours];
    }

    NSInteger totalMinutes = (NSInteger)ceil(seconds / 60.0);
    NSInteger hours = totalMinutes / 60;
    NSInteger minutes = totalMinutes % 60;
    if (hours > 0) {
        return [NSString stringWithFormat:@"%ldh%02ldm", (long)hours, (long)minutes];
    }
    return [NSString stringWithFormat:@"%ldm", (long)minutes];
}

static UsageState *UsageFromWindows(NSDictionary *root, BOOL live) {
    NSDictionary *rate = live
        ? FirstDictionary(root, @[@"rate_limit", @"rate_limits"])
        : FirstDictionary(root, @[@"rate_limits", @"rate_limit"]);
    if (!rate) {
        return nil;
    }

    NSDictionary *primary = FirstDictionary(rate, @[@"primary_window", @"primary"]);
    NSDictionary *secondary = FirstDictionary(rate, @[@"secondary_window", @"secondary"]);
    NSDictionary *shortWindow = nil;
    NSDictionary *weeklyWindow = nil;

    for (NSDictionary *window in @[primary ?: @{}, secondary ?: @{}]) {
        if (!WindowHasUsage(window)) {
            continue;
        }
        double duration = WindowSeconds(window, -1);
        if (duration >= 24.0 * 60.0 * 60.0) {
            weeklyWindow = window;
        } else if (duration > 0) {
            shortWindow = window;
        }
    }

    // Older payloads did not always declare window duration. Preserve their
    // positional contract only when duration-based classification could not.
    if (!shortWindow && !weeklyWindow && WindowHasUsage(primary) && WindowHasUsage(secondary)) {
        shortWindow = primary;
        weeklyWindow = secondary;
    } else if (!weeklyWindow && WindowHasUsage(secondary) && secondary != shortWindow) {
        weeklyWindow = secondary;
    }

    // Weekly usage is the durable account limit. OpenAI currently omits the
    // 5-hour window for some accounts, but may restore it later. In that state
    // the truthful short-window display is 100%; a real 5-hour window will be
    // detected automatically by its duration when it returns.
    if (!weeklyWindow) {
        return nil;
    }

    UsageState *state = [UsageState new];
    state.shortRemaining = shortWindow ? RemainingPercent(shortWindow) : 100.0;
    state.weeklyRemaining = RemainingPercent(weeklyWindow);
    state.shortResetAfterSeconds = shortWindow
        ? ResetAfterSeconds(shortWindow, !live)
        : 5.0 * 60.0 * 60.0;
    state.weeklyResetAfterSeconds = ResetAfterSeconds(weeklyWindow, !live);
    state.source = live ? @"live" : @"cached";
    state.planType = [root[@"plan_type"] isKindOfClass:[NSString class]] ? root[@"plan_type"] : @"unknown";

    if (!live && shortWindow && state.shortResetAfterSeconds <= 0) {
        state.shortRemaining = 100;
        state.shortResetAfterSeconds = WindowSeconds(shortWindow, 5.0 * 60.0 * 60.0);
        state.source = @"cached-reset";
    }
    if (!live && state.weeklyResetAfterSeconds <= 0) {
        state.weeklyRemaining = 100;
        state.weeklyResetAfterSeconds = WindowSeconds(weeklyWindow, 7.0 * 24.0 * 60.0 * 60.0);
        state.source = @"cached-reset";
    }
    return state;
}

static UsageState *SafeUsageFromWindows(NSDictionary *root, BOOL live) {
    @try {
        return UsageFromWindows(root, live);
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSString *AccessToken(void) {
    NSDictionary *auth = ReadJSONFile([CodexHome() stringByAppendingPathComponent:@"auth.json"]);
    NSDictionary *tokens = [auth[@"tokens"] isKindOfClass:[NSDictionary class]] ? auth[@"tokens"] : nil;
    NSString *token = [tokens[@"access_token"] isKindOfClass:[NSString class]] ? tokens[@"access_token"] : nil;
    return token.length > 0 ? token : nil;
}

static UsageState *ReadLiveUsage(void) {
    NSString *token = AccessToken();
    if (token.length == 0) {
        return nil;
    }

    NSURL *url = [NSURL URLWithString:@"https://chatgpt.com/backend-api/wham/usage"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:8.0];
    request.HTTPMethod = @"GET";
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block NSData *resultData = nil;
    __block NSHTTPURLResponse *resultResponse = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resultData = data;
        resultResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        dispatch_semaphore_signal(sema);
    }];
    [task resume];

    if (dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9.0 * NSEC_PER_SEC))) != 0) {
        [task cancel];
        return nil;
    }
    if (resultResponse.statusCode < 200 || resultResponse.statusCode >= 300 || !resultData) {
        return nil;
    }
    id json = [NSJSONSerialization JSONObjectWithData:resultData options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? SafeUsageFromWindows(json, YES) : nil;
}

static NSString *ExtractRateLimitJSON(NSString *body) {
    NSRange marker = [body rangeOfString:@"{\"type\":\"codex.rate_limits\""];
    if (marker.location == NSNotFound) {
        return nil;
    }

    NSUInteger depth = 0;
    BOOL inString = NO;
    BOOL escaped = NO;
    NSUInteger end = NSNotFound;

    for (NSUInteger i = marker.location; i < body.length; i++) {
        unichar ch = [body characterAtIndex:i];
        if (escaped) {
            escaped = NO;
            continue;
        }
        if (ch == '\\') {
            escaped = YES;
            continue;
        }
        if (ch == '"') {
            inString = !inString;
            continue;
        }
        if (inString) {
            continue;
        }
        if (ch == '{') {
            depth++;
        } else if (ch == '}') {
            if (depth > 0) {
                depth--;
                if (depth == 0) {
                    end = i + 1;
                    break;
                }
            }
        }
    }

    if (end == NSNotFound) {
        return nil;
    }
    return [body substringWithRange:NSMakeRange(marker.location, end - marker.location)];
}

static UsageState *ReadCachedUsage(void) {
    NSString *codexHome = CodexHome();
    NSString *logsPath = [codexHome stringByAppendingPathComponent:@"logs_2.sqlite"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:logsPath]) {
        logsPath = [codexHome stringByAppendingPathComponent:@"logs_1.sqlite"];
    }

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(logsPath.UTF8String, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        return nil;
    }

    const char *sql =
        "SELECT feedback_log_body, ts "
        "FROM logs "
        "WHERE feedback_log_body LIKE '%\"type\":\"codex.rate_limits\"%' "
        "ORDER BY ts DESC, ts_nanos DESC, id DESC "
        "LIMIT 1";
    sqlite3_stmt *stmt = NULL;
    UsageState *state = nil;

    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW) {
        const unsigned char *text = sqlite3_column_text(stmt, 0);
        if (text) {
            NSString *body = [NSString stringWithUTF8String:(const char *)text];
            NSString *jsonString = ExtractRateLimitJSON(body);
            NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                state = SafeUsageFromWindows(json, NO);
                if (state) {
                    state.observedAt = sqlite3_column_double(stmt, 1);
                }
            }
        }
    }

    if (stmt) {
        sqlite3_finalize(stmt);
    }
    sqlite3_close(db);
    return state;
}

static UsageState *UsageFromSessionLine(NSString *line) {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *event = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![event isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    NSDictionary *payload = DictionaryValue(event[@"payload"]);
    NSDictionary *rate = DictionaryValue(payload[@"rate_limits"]);
    NSString *limitID = [rate[@"limit_id"] isKindOfClass:[NSString class]] ? rate[@"limit_id"] : nil;
    if (![limitID isEqualToString:@"codex"]) {
        return nil;
    }
    UsageState *state = SafeUsageFromWindows(payload, NO);
    if (state) {
        state.source = @"session";
        NSString *timestamp = [event[@"timestamp"] isKindOfClass:[NSString class]] ? event[@"timestamp"] : nil;
        if (timestamp.length > 0) {
            static NSDateFormatter *formatter = nil;
            static dispatch_once_t onceToken;
            dispatch_once(&onceToken, ^{
                formatter = [NSDateFormatter new];
                formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX";
            });
            NSDate *date = [formatter dateFromString:timestamp];
            state.observedAt = date ? date.timeIntervalSince1970 : 0;
        }
        NSString *plan = [rate[@"plan_type"] isKindOfClass:[NSString class]] ? rate[@"plan_type"] : nil;
        state.planType = plan ?: @"unknown";
    }
    return state;
}

static UsageState *ReadSessionUsage(void) {
    NSString *sessionsPath = [CodexHome() stringByAppendingPathComponent:@"sessions"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *enumerator = [fm enumeratorAtURL:[NSURL fileURLWithPath:sessionsPath]
                                includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLIsRegularFileKey]
                                                   options:NSDirectoryEnumerationSkipsHiddenFiles
                                              errorHandler:nil];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-(24.0 * 60.0 * 60.0)];
    for (NSURL *url in enumerator) {
        if (![url.pathExtension isEqualToString:@"jsonl"]) {
            continue;
        }
        NSNumber *regular = nil;
        NSDate *modified = nil;
        [url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
        [url getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
        if (![regular boolValue] || !modified || [modified compare:cutoff] == NSOrderedAscending) {
            continue;
        }
        [files addObject:@{@"path": url.path, @"modified": modified}];
    }
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"modified"] compare:a[@"modified"]];
    }];

    NSUInteger maxFiles = MIN((NSUInteger)8, files.count);
    for (NSUInteger i = 0; i < maxFiles; i++) {
        NSString *path = files[i][@"path"];
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!handle) {
            continue;
        }
        unsigned long long size = [handle seekToEndOfFile];
        unsigned long long bytes = MIN(size, (unsigned long long)(2 * 1024 * 1024));
        [handle seekToFileOffset:size - bytes];
        NSData *data = [handle readDataToEndOfFile];
        [handle closeFile];
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (chunk.length == 0) {
            continue;
        }
        NSArray<NSString *> *lines = [chunk componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        for (NSInteger lineIndex = (NSInteger)lines.count - 1; lineIndex >= 0; lineIndex--) {
            NSString *line = lines[(NSUInteger)lineIndex];
            if ([line rangeOfString:@"\"rate_limits\""].location == NSNotFound) {
                continue;
            }
            UsageState *state = UsageFromSessionLine(line);
            if (state) {
                return state;
            }
        }
    }
    return nil;
}

static UsageState *ReadUsage(void) {
    UsageState *state = ReadLiveUsage();
    if (state) {
        state.costWeekUSD = ReadRickCostWeekUSD();
        return state;
    }
    UsageState *sessionState = ReadSessionUsage();
    UsageState *cachedState = ReadCachedUsage();
    if (sessionState && cachedState) {
        BOOL cacheIsResetFallback = [cachedState.source isEqualToString:@"cached-reset"];
        UsageState *shortSource = sessionState;
        if (!cacheIsResetFallback &&
            cachedState.shortResetAfterSeconds > 0 &&
            cachedState.observedAt >= sessionState.observedAt) {
            shortSource = cachedState;
        }

        UsageState *weeklySource = sessionState;
        if (!cacheIsResetFallback &&
            cachedState.weeklyResetAfterSeconds > 0 &&
            cachedState.observedAt >= sessionState.observedAt) {
            weeklySource = cachedState;
        }

        UsageState *merged = [UsageState new];
        merged.shortRemaining = shortSource.shortRemaining;
        merged.shortResetAfterSeconds = shortSource.shortResetAfterSeconds;
        merged.weeklyRemaining = weeklySource.weeklyRemaining;
        merged.weeklyResetAfterSeconds = weeklySource.weeklyResetAfterSeconds;
        merged.observedAt = fmax(sessionState.observedAt, cachedState.observedAt);
        merged.planType = cachedState.planType.length > 0 && ![cachedState.planType isEqualToString:@"unknown"]
            ? cachedState.planType
            : sessionState.planType;
        merged.source = shortSource == weeklySource ? shortSource.source : @"mixed";
        // BUG FIX 2026-05-17: was missing costWeekUSD assignment on merged path,
        // causing pet to show "$0.00" whenever both session+cached data existed.
        merged.costWeekUSD = ReadRickCostWeekUSD();
        return merged;
    }
    UsageState *result = cachedState ?: sessionState;
    if (result) {
        result.costWeekUSD = ReadRickCostWeekUSD();
    }
    return result;
}

static NSColor *RingColor(double remaining, BOOL weekly) {
    if (remaining < 25.0) {
        return [NSColor colorWithCalibratedRed:1.00 green:0.16 blue:0.11 alpha:0.96];
    }
    if (remaining < 50.0) {
        return [NSColor colorWithCalibratedRed:1.00 green:0.67 blue:0.10 alpha:0.96];
    }
    if (remaining < 75.0) {
        return [NSColor colorWithCalibratedRed:0.77 green:1.00 blue:0.16 alpha:0.96];
    }
    return weekly
        ? [NSColor colorWithCalibratedRed:0.27 green:0.94 blue:0.98 alpha:0.92]
        : [NSColor colorWithCalibratedRed:0.16 green:1.00 blue:0.58 alpha:0.98];
}

static NSPoint PointOnCircle(NSPoint center, CGFloat radius, CGFloat degrees) {
    CGFloat radians = degrees * (CGFloat)M_PI / 180.0;
    return NSMakePoint(center.x + cos(radians) * radius, center.y + sin(radians) * radius);
}

static CGFloat ClampCGFloat(CGFloat value, CGFloat minValue, CGFloat maxValue) {
    return fmax(minValue, fmin(maxValue, value));
}

static CGFloat PortalWave(CGFloat degrees, double phase, CGFloat seed) {
    CGFloat radians = degrees * (CGFloat)M_PI / 180.0;
    return sin(radians * 3.0 + phase * 1.3 + seed) * 0.58
        + sin(radians * 7.0 - phase * 2.0 + seed * 0.73) * 0.28
        + sin(radians * 13.0 + phase * 1.6 + seed * 1.91) * 0.14;
}

static NSBezierPath *WavyCirclePath(NSPoint center, CGFloat radius, double phase, CGFloat seed, CGFloat amplitude, NSInteger steps) {
    NSBezierPath *path = [NSBezierPath bezierPath];
    for (NSInteger i = 0; i <= steps; i++) {
        CGFloat degrees = (CGFloat)i / (CGFloat)steps * 360.0;
        CGFloat r = radius + PortalWave(degrees, phase, seed) * amplitude;
        NSPoint p = PointOnCircle(center, r, degrees);
        if (i == 0) {
            [path moveToPoint:p];
        } else {
            [path lineToPoint:p];
        }
    }
    [path closePath];
    return path;
}

static NSBezierPath *WavyDonutPath(NSPoint center,
                                   CGFloat outerRadius,
                                   CGFloat innerRadius,
                                   double phase,
                                   CGFloat seed,
                                   CGFloat outerAmplitude,
                                   CGFloat innerAmplitude) {
    NSInteger steps = 180;
    NSBezierPath *path = [NSBezierPath bezierPath];
    for (NSInteger i = 0; i <= steps; i++) {
        CGFloat degrees = (CGFloat)i / (CGFloat)steps * 360.0;
        CGFloat r = outerRadius + PortalWave(degrees, phase, seed) * outerAmplitude;
        NSPoint p = PointOnCircle(center, r, degrees);
        if (i == 0) {
            [path moveToPoint:p];
        } else {
            [path lineToPoint:p];
        }
    }
    for (NSInteger i = steps; i >= 0; i--) {
        CGFloat degrees = (CGFloat)i / (CGFloat)steps * 360.0;
        CGFloat r = innerRadius + PortalWave(degrees, phase, seed + 6.0) * innerAmplitude;
        [path lineToPoint:PointOnCircle(center, r, degrees)];
    }
    [path closePath];
    return path;
}

static void FillPathWithGlow(NSBezierPath *path, NSColor *color, CGFloat glow) {
    [NSGraphicsContext saveGraphicsState];
    if (glow > 0) {
        NSShadow *shadow = [NSShadow new];
        shadow.shadowBlurRadius = glow;
        shadow.shadowColor = [color colorWithAlphaComponent:0.70];
        shadow.shadowOffset = NSZeroSize;
        [shadow set];
    }
    [color setFill];
    [path fill];
    [NSGraphicsContext restoreGraphicsState];
}

static void StrokePathWithGlow(NSBezierPath *path, NSColor *color, CGFloat width, CGFloat glow) {
    [NSGraphicsContext saveGraphicsState];
    if (glow > 0) {
        NSShadow *shadow = [NSShadow new];
        shadow.shadowBlurRadius = glow;
        shadow.shadowColor = [color colorWithAlphaComponent:0.72];
        shadow.shadowOffset = NSZeroSize;
        [shadow set];
    }
    path.lineWidth = width;
    path.lineJoinStyle = NSLineJoinStyleRound;
    path.lineCapStyle = NSLineCapStyleRound;
    [color setStroke];
    [path stroke];
    [NSGraphicsContext restoreGraphicsState];
}

static void DrawWavyArc(NSPoint center,
                        CGFloat radius,
                        CGFloat startDegrees,
                        CGFloat sweepDegrees,
                        double phase,
                        CGFloat seed,
                        CGFloat amplitude,
                        CGFloat width,
                        NSColor *color,
                        CGFloat glow) {
    NSInteger steps = MAX(18, (NSInteger)(fabs(sweepDegrees) / 3.0));
    NSBezierPath *path = [NSBezierPath bezierPath];
    for (NSInteger i = 0; i <= steps; i++) {
        CGFloat t = (CGFloat)i / (CGFloat)steps;
        CGFloat degrees = startDegrees - sweepDegrees * t;
        CGFloat r = radius + PortalWave(degrees, phase, seed) * amplitude;
        NSPoint p = PointOnCircle(center, r, degrees);
        if (i == 0) {
            [path moveToPoint:p];
        } else {
            [path lineToPoint:p];
        }
    }
    StrokePathWithGlow(path, color, width, glow);
}

static void DrawCircle(NSPoint center, CGFloat diameter, NSColor *color, CGFloat glow) {
    NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - diameter / 2.0,
                                                                             center.y - diameter / 2.0,
                                                                             diameter,
                                                                             diameter)];
    FillPathWithGlow(circle, color, glow);
}

static void DrawDrip(NSPoint anchor, CGFloat length, CGFloat width, NSColor *color, double phase, CGFloat seed) {
    CGFloat wobble = sin(phase * 2.4 + seed) * width * 0.22;
    NSRect stem = NSMakeRect(anchor.x - width / 2.0 + wobble,
                             anchor.y - length,
                             width,
                             length + 2.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:stem xRadius:width / 2.0 yRadius:width / 2.0];
    [path appendBezierPath:[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(stem) - width * 0.78,
                                                                              NSMinY(stem) - width * 0.40,
                                                                              width * 1.56,
                                                                              width * 1.56)]];
    FillPathWithGlow(path, color, 6.0);
}

static void DrawSpark(NSPoint point, CGFloat size, NSColor *color) {
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(point.x - size * 0.55, point.y)];
    [path lineToPoint:NSMakePoint(point.x - size * 0.05, point.y + size * 0.36)];
    [path lineToPoint:NSMakePoint(point.x - size * 0.20, point.y + size)];
    [path lineToPoint:NSMakePoint(point.x + size * 0.20, point.y + size * 0.28)];
    [path lineToPoint:NSMakePoint(point.x + size * 0.62, point.y + size * 0.34)];
    StrokePathWithGlow(path, color, fmax(1.3, size * 0.16), 5.0);
}

static NSString *PortalAssetStateName(double remaining) {
    if (remaining < 25.0) {
        return @"collapsed";
    }
    if (remaining < 50.0) {
        return @"wrecked";
    }
    if (remaining < 75.0) {
        return @"buzzed";
    }
    return @"stable";
}

static NSImage *PortalAssetImage(NSString *stateName) {
    static NSMutableDictionary<NSString *, NSImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    NSImage *cached = cache[stateName];
    if (cached) {
        return cached;
    }

    NSString *resource = [NSString stringWithFormat:@"rick-portal-%@", stateName];
    NSString *path = [[NSBundle mainBundle] pathForResource:resource ofType:@"png"];
    if (!path) {
        return nil;
    }
    NSImage *image = [[NSImage alloc] initWithContentsOfFile:path];
    if (image) {
        cache[stateName] = image;
    }
    return image;
}

static NSImage *RickSceneAssetImage(NSString *stateName) {
    static NSMutableDictionary<NSString *, NSImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    NSImage *cached = cache[stateName];
    if (cached) {
        return cached;
    }

    NSString *resource = [NSString stringWithFormat:@"rick-scene-%@", stateName];
    NSString *path = [[NSBundle mainBundle] pathForResource:resource ofType:@"png"];
    if (!path) {
        return nil;
    }
    NSImage *image = [[NSImage alloc] initWithContentsOfFile:path];
    if (image) {
        cache[stateName] = image;
    }
    return image;
}

static NSImage *RickCharacterAssetImage(NSString *stateName) {
    static NSMutableDictionary<NSString *, NSImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    NSImage *cached = cache[stateName];
    if (cached) {
        return cached;
    }

    NSString *resource = [NSString stringWithFormat:@"rick-character-%@", stateName];
    NSString *path = [[NSBundle mainBundle] pathForResource:resource ofType:@"png"];
    if (!path) {
        return nil;
    }
    NSImage *image = [[NSImage alloc] initWithContentsOfFile:path];
    if (image) {
        cache[stateName] = image;
    }
    return image;
}

// ── Ricklet spritesheet animation ─────────────────────────────────────────────
// Spritesheet: ~/.codex/pets/ricklet/spritesheet.webp
// Grid: 192×208 per frame, 8 cols × 9 rows = 72 frames
// Row mapping (matched by visual inspection):
//   row 0 → idle/blinking    (stable  ≥ 75%)
//   row 1 → running          (buzzed  50-74%)
//   row 8 → worried/thinking (wrecked 25-49%)
//   row 5 → distressed/cry   (collapsed < 25%) ← failed trigger
static const NSInteger kSSFrameW  = 192;
static const NSInteger kSSFrameH  = 208;
static const NSInteger kSSCols    = 8;

static NSInteger RowForStateName(NSString *stateName) {
    if ([stateName isEqualToString:@"collapsed"]) return 5;
    if ([stateName isEqualToString:@"wrecked"])   return 8;
    if ([stateName isEqualToString:@"buzzed"])    return 1;
    return 0;  // stable
}

static NSInteger FrameCountForRow(NSInteger row) {
    // Rows 3, 4, 6, 7 have empty frames; rows 0,1,2,5,8 fill all 8
    switch (row) {
        case 3: return 4;
        case 4: return 6;
        case 6: return 6;
        case 7: return 6;
        default: return 8;
    }
}

static CGImageRef LoadSpritesheetCGImage(void) {
    static CGImageRef cached = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                          @".codex/pets/ricklet/spritesheet.webp"];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) { return; }
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!src) { return; }
        cached = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        CFRelease(src);
    });
    return cached;
}

static NSImage *LoadSpritesheetNSImage(void) {
    static NSImage *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                          @".codex/pets/ricklet/spritesheet.webp"];
        cached = [[NSImage alloc] initWithContentsOfFile:path];
    });
    return cached;
}

// Draw one frame from the spritesheet into charRect.
// Uses NSImage to handle coordinate system automatically (matching how
// portal and character assets are drawn elsewhere in this file).
static void DrawSpritesheetFrame(CGContextRef ctx, NSRect charRect,
                                 NSInteger row, NSInteger col) {
    NSImage *sheet = LoadSpritesheetNSImage();
    if (sheet) {
        NSRect sourceRect = NSMakeRect(col * kSSFrameW, row * kSSFrameH,
                                       kSSFrameW, kSSFrameH);
        [sheet drawInRect:charRect
                 fromRect:sourceRect
                operation:NSCompositingOperationSourceOver
                 fraction:1.0
           respectFlipped:NO
                    hints:@{ NSImageHintInterpolation: @(NSImageInterpolationNone) }];
        return;
    }

    CGImageRef ss = LoadSpritesheetCGImage();
    if (!ss) { return; }
    CGRect src = CGRectMake(col * kSSFrameW, row * kSSFrameH,
                            kSSFrameW, kSSFrameH);
    CGImageRef frame = CGImageCreateWithImageInRect(ss, src);
    if (!frame) { return; }
    NSImage *img = [[NSImage alloc] initWithCGImage:frame size:NSMakeSize(kSSFrameW, kSSFrameH)];
    CGImageRelease(frame);
    [img drawInRect:charRect
           fromRect:NSZeroRect
          operation:NSCompositingOperationSourceOver
           fraction:1.0
     respectFlipped:NO
              hints:@{ NSImageHintInterpolation: @(NSImageInterpolationNone) }];
}
// ──────────────────────────────────────────────────────────────────────────────

@interface RingView : NSView
@property(nonatomic, strong) UsageState *state;
@property(nonatomic) double phase;
@property(nonatomic, weak) id<RingViewDragDelegate> dragDelegate;
@property(nonatomic) BOOL drawHelperRick;
// Spritesheet animation state (driven by RingApp.tick)
@property(nonatomic) NSInteger ssRow;
@property(nonatomic) NSInteger ssFrame;
@end

@implementation RingView

- (BOOL)isOpaque {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    [self.dragDelegate ringViewMouseDown:event];
}

- (void)mouseDragged:(NSEvent *)event {
    [self.dragDelegate ringViewMouseDragged:event];
}

- (void)mouseUp:(NSEvent *)event {
    [self.dragDelegate ringViewMouseUp:event];
}

- (void)drawAssetPortalInBounds:(NSRect)bounds
                          state:(UsageState *)state
                          scale:(CGFloat)scale
                         center:(NSPoint)center {
    double shortRemaining = fmax(0, fmin(100, state.shortRemaining));
    double weeklyRemaining = fmax(0, fmin(100, state.weeklyRemaining));
    NSString *assetState = PortalAssetStateName(shortRemaining);
    NSImage *image = PortalAssetImage(assetState);
    if (!image) {
        return;
    }

    CGFloat side = NSWidth(bounds);
    CGFloat pulse = 1.0 + sin(self.phase * 1.8) * 0.006;
    // Use the passed-in center (bottom square center), not bounds midpoint.
    NSRect artRect = NSMakeRect(center.x - side * pulse / 2.0,
                                center.y - side * pulse / 2.0,
                                side * pulse,
                                side * pulse);
    [image drawInRect:artRect
             fromRect:NSZeroRect
            operation:NSCompositingOperationSourceOver
             fraction:1.0
       respectFlipped:NO
                hints:@{ NSImageHintInterpolation: @(NSImageInterpolationHigh) }];

    if (self.drawHelperRick) {
        // Draw the animated helper Rick directly over the native Rick while
        // keeping the portal center transparent. The helper window remains
        // click-through in default mode, so native Codex still owns drag.
        CGFloat charWidth = side * 0.42;
        CGFloat charHeight = charWidth * ((CGFloat)kSSFrameH / (CGFloat)kSSFrameW);
        CGFloat charBreath = sin(self.phase * 0.9) * scale * 0.5;
        NSRect charRect = NSMakeRect(center.x - charWidth / 2.0,
                                     center.y - charHeight * 0.52 + charBreath,
                                     charWidth,
                                     charHeight);
        DrawSpritesheetFrame([[NSGraphicsContext currentContext] CGContext],
                             charRect,
                             self.ssRow,
                             self.ssFrame);
    }

    BOOL collapsed = shortRemaining < 25.0;
    BOOL wrecked = shortRemaining < 50.0 && shortRemaining >= 25.0;
    NSColor *textColor = collapsed
        ? [NSColor colorWithCalibratedRed:1.00 green:0.50 blue:0.18 alpha:1.0]
        : wrecked
            ? [NSColor colorWithCalibratedRed:0.95 green:1.00 blue:0.20 alpha:1.0]
            : [NSColor colorWithCalibratedRed:0.82 green:1.00 blue:0.22 alpha:1.0];
    NSDictionary *(^labelAttributes)(CGFloat, NSColor *, CGFloat) = ^NSDictionary *(CGFloat fontSize, NSColor *color, CGFloat strokeWidth) {
        return @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:fontSize weight:NSFontWeightHeavy],
            NSForegroundColorAttributeName: color,
            NSStrokeColorAttributeName: [[NSColor blackColor] colorWithAlphaComponent:0.82],
            NSStrokeWidthAttributeName: @(strokeWidth)
        };
    };
    NSDictionary *(^shineAttributes)(CGFloat) = ^NSDictionary *(CGFloat fontSize) {
        return @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:fontSize weight:NSFontWeightHeavy],
            NSForegroundColorAttributeName: [[NSColor whiteColor] colorWithAlphaComponent:0.18],
            NSStrokeWidthAttributeName: @(0)
        };
    };

    NSColor *resetTextColor = collapsed
        ? [NSColor colorWithCalibratedRed:1.00 green:0.72 blue:0.30 alpha:1.0]
        : [NSColor colorWithCalibratedRed:0.72 green:1.00 blue:0.16 alpha:1.0];
    void (^drawAssetLabel)(NSString *, NSString *, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL) = ^(NSString *primaryLabel, NSString *resetLabel, CGFloat yRatio, CGFloat maxWidthRatio, CGFloat maxHeightRatio, CGFloat fontScale, CGFloat lineGapScale, BOOL stressed) {
        CGFloat primaryFontSize = ClampCGFloat(side * 0.058 * fontScale, 8.6, 18.0 * fontScale);
        CGFloat resetFontSize = ClampCGFloat(side * 0.041 * fontScale, 6.8, 12.5 * fontScale);
        CGFloat lineGap = 1.0 * scale * lineGapScale;
        // Bright red when over weekly pace — deliberate clash so it WARNS.
        // (Per user feedback: blendy amber wasn't alarming enough.)
        NSColor *primaryColor = stressed
            ? [NSColor colorWithCalibratedRed:1.00 green:0.30 blue:0.20 alpha:1.0]
            : textColor;
        NSColor *resetColor = stressed
            ? [NSColor colorWithCalibratedRed:1.00 green:0.40 blue:0.25 alpha:0.92]
            : resetTextColor;
        NSDictionary *primaryAttrs = labelAttributes(primaryFontSize, primaryColor, -2.2);
        NSDictionary *resetAttrs = labelAttributes(resetFontSize, resetColor, -1.7);
        NSSize primarySize = [primaryLabel sizeWithAttributes:primaryAttrs];
        NSSize resetSize = [resetLabel sizeWithAttributes:resetAttrs];
        CGFloat maxWidth = side * maxWidthRatio;
        CGFloat maxHeight = side * maxHeightRatio;
        CGFloat totalHeight = primarySize.height + resetSize.height + lineGap;
        while ((fmax(primarySize.width, resetSize.width) > maxWidth || totalHeight > maxHeight) && primaryFontSize > 8.0 && resetFontSize > 6.2) {
            primaryFontSize -= 0.5;
            resetFontSize -= 0.35;
            lineGap = fmax(0.0, lineGap - 0.08 * scale);
            primaryAttrs = labelAttributes(primaryFontSize, primaryColor, -2.2);
            resetAttrs = labelAttributes(resetFontSize, resetColor, -1.7);
            primarySize = [primaryLabel sizeWithAttributes:primaryAttrs];
            resetSize = [resetLabel sizeWithAttributes:resetAttrs];
            totalHeight = primarySize.height + resetSize.height + lineGap;
        }
        NSDictionary *primaryShineAttrs = shineAttributes(primaryFontSize);
        NSDictionary *resetShineAttrs = shineAttributes(resetFontSize);
        // Labels are positioned within the portal's square (bottom of view), not full bounds.
        CGFloat labelCenterY = (center.y - side / 2.0) + side * yRatio;
        NSPoint primaryPoint = NSMakePoint(center.x - primarySize.width / 2.0,
                                           labelCenterY + totalHeight / 2.0 - primarySize.height);
        NSPoint resetPoint = NSMakePoint(center.x - resetSize.width / 2.0,
                                         labelCenterY - totalHeight / 2.0);
        // Glow: red for collapsed AND for over-pace (deliberate alarm)
        NSColor *glow = (collapsed || stressed)
            ? [NSColor colorWithCalibratedRed:1.00 green:0.20 blue:0.08 alpha:0.40]
            : [NSColor colorWithCalibratedRed:0.68 green:1.00 blue:0.04 alpha:0.46];
        NSShadow *shadow = [NSShadow new];
        shadow.shadowBlurRadius = 8.0 * scale;
        shadow.shadowColor = glow;
        shadow.shadowOffset = NSZeroSize;
        [NSGraphicsContext saveGraphicsState];
        [shadow set];
        [primaryLabel drawAtPoint:primaryPoint withAttributes:primaryAttrs];
        [resetLabel drawAtPoint:resetPoint withAttributes:resetAttrs];
        [NSGraphicsContext restoreGraphicsState];
        [primaryLabel drawAtPoint:NSMakePoint(primaryPoint.x, primaryPoint.y + 1.0 * scale) withAttributes:primaryShineAttrs];
        [resetLabel drawAtPoint:NSMakePoint(resetPoint.x, resetPoint.y + 0.8 * scale) withAttributes:resetShineAttrs];
    };

    drawAssetLabel([NSString stringWithFormat:@"5h %.0f%%", shortRemaining],
                   FormatResetDuration(state.shortResetAfterSeconds),
                   0.875, 0.245, 0.155, 0.90, 0.70,
                   NO);

    // Over-pace detection for W: red only when usage runs more than one day's
    // fair share (~14.3%) AHEAD of the linear weekly pace. The one-day grace
    // stops the pill flagging red for normal usage right after the weekly reset
    // (when expected≈0). On pace or under → green.
    double _wUsed = 100.0 - weeklyRemaining;
    double _weekTot = 7.0 * 24.0 * 3600.0;
    double _wReset = state.weeklyResetAfterSeconds;
    double _wExpected = (_wReset > 0 && _wReset < _weekTot)
        ? ((_weekTot - _wReset) / _weekTot) * 100.0 : 0.0;
    double _wGrace = 100.0 / 7.0;
    BOOL wOverPace = _wUsed > (_wExpected + _wGrace);

    drawAssetLabel([NSString stringWithFormat:@"W %.0f%%", weeklyRemaining],
                   FormatResetDuration(state.weeklyResetAfterSeconds),
                   0.245, 0.245, 0.155, 1.00, 1.00,
                   wOverPace);

    // Weekly $ cost — rendered in its own rounded-rect pill box above the ring.
    if (state.costWeekUSD >= 0) {
        // Whole-dollar display (%.0f rounds .5+ up, .4- down). Sub-dollar
        // values show 2 decimals so $0.05 isn't misread as $0.
        NSString *costStr;
        if (state.costWeekUSD < 1.0) {
            costStr = [NSString stringWithFormat:@"$%.2f", state.costWeekUSD];
        } else {
            costStr = [NSString stringWithFormat:@"$%.0f", state.costWeekUSD];
        }

        // Larger font + wider padding so the $ pill is roughly the same
        // horizontal size as the 5h pill (easier to read at a glance).
        CGFloat costFontSize = ClampCGFloat(side * 0.060, 10.0, 14.0);
        NSDictionary *costAttrs = labelAttributes(costFontSize, textColor, -2.0);
        NSSize costSize = [costStr sizeWithAttributes:costAttrs];

        CGFloat padH = 8.0 * scale;
        CGFloat padV = 1.6 * scale;
        CGFloat pillW = costSize.width + padH * 2;
        CGFloat pillH = costSize.height + padV * 2;
        // Pill sits just above the 5h label. Keep the barely-touching original
        // design instead of floating it high in the top strip.
        CGFloat portalTop = (center.y - side / 2.0) + side;
        CGFloat pillCenterY = portalTop - 6.0 * scale;
        NSRect pillRect = NSMakeRect(center.x - pillW / 2.0,
                                     pillCenterY - pillH / 2.0,
                                     pillW, pillH);
        CGFloat cornerRadius = pillH * 0.45;

        // Portal-toned pill — solid dark olive green matching the portal's
        // darker drip areas, so it reads as part of the same ooze aesthetic.
        NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:pillRect
                                                             xRadius:cornerRadius
                                                             yRadius:cornerRadius];
        NSColor *fillTop = collapsed
            ? [NSColor colorWithCalibratedRed:0.22 green:0.08 blue:0.02 alpha:0.94]
            : [NSColor colorWithCalibratedRed:0.10 green:0.20 blue:0.04 alpha:0.94];
        NSColor *fillBot = collapsed
            ? [NSColor colorWithCalibratedRed:0.14 green:0.04 blue:0.01 alpha:0.94]
            : [NSColor colorWithCalibratedRed:0.05 green:0.12 blue:0.02 alpha:0.94];
        NSGradient *pillGradient = [[NSGradient alloc] initWithStartingColor:fillBot
                                                                 endingColor:fillTop];
        [pillGradient drawInBezierPath:pill angle:90.0];

        // Very faint inner rim — matches the portal's natural edge highlight
        NSColor *rimColor = collapsed
            ? [NSColor colorWithCalibratedRed:0.55 green:0.20 blue:0.05 alpha:0.35]
            : [NSColor colorWithCalibratedRed:0.30 green:0.50 blue:0.08 alpha:0.35];
        [rimColor setStroke];
        [pill setLineWidth:0.6 * scale];
        [pill stroke];

        // Text with glow
        NSPoint costPoint = NSMakePoint(center.x - costSize.width / 2.0,
                                        pillCenterY - costSize.height / 2.0);
        NSColor *glow = collapsed
            ? [NSColor colorWithCalibratedRed:1.00 green:0.20 blue:0.08 alpha:0.40]
            : [NSColor colorWithCalibratedRed:0.68 green:1.00 blue:0.04 alpha:0.46];
        NSShadow *costShadow = [NSShadow new];
        costShadow.shadowBlurRadius = 5.0 * scale;
        costShadow.shadowColor = glow;
        costShadow.shadowOffset = NSZeroSize;
        [NSGraphicsContext saveGraphicsState];
        [costShadow set];
        [costStr drawAtPoint:costPoint withAttributes:costAttrs];
        [NSGraphicsContext restoreGraphicsState];

        // Shine highlight layer
        NSDictionary *costShineAttrs = shineAttributes(costFontSize);
        [costStr drawAtPoint:NSMakePoint(costPoint.x, costPoint.y + 1.0 * scale)
              withAttributes:costShineAttrs];
    }

    NSColor *particleColor = collapsed
        ? [NSColor colorWithCalibratedRed:1.0 green:0.30 blue:0.06 alpha:0.70]
        : [NSColor colorWithCalibratedRed:0.78 green:1.00 blue:0.05 alpha:0.62];
    for (NSInteger i = 0; i < 7; i++) {
        CGFloat angle = 22.0 + i * 49.0 + sin(self.phase * 1.6 + i) * 6.0;
        CGFloat radius = side * (0.420 + (i % 3) * 0.020) + sin(self.phase * 2.1 + i) * 2.0 * scale;
        NSPoint p = PointOnCircle(center, radius, angle);
        CGFloat d = (0.9 + (i % 3) * 0.55) * scale;
        DrawCircle(p, d, particleColor, 2.0 * scale);
    }

    if (collapsed || wrecked) {
        NSColor *spark = collapsed
            ? [NSColor colorWithCalibratedRed:1.0 green:0.38 blue:0.08 alpha:0.85]
            : [NSColor colorWithCalibratedRed:1.0 green:0.82 blue:0.12 alpha:0.75];
        DrawSpark(PointOnCircle(center, side * 0.43, 22.0 + sin(self.phase) * 5.0), 7.0 * scale, spark);
        DrawSpark(PointOnCircle(center, side * 0.42, 154.0 + cos(self.phase) * 5.0), 6.0 * scale, spark);
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    UsageState *state = self.state ?: EmptyUsageState();
    NSRect bounds = self.bounds;
    // Portal/pet live in the bottom square of the view. Width = portal side.
    CGFloat side = NSWidth(bounds);
    // Center the portal on the BOTTOM square, not the (taller) view midpoint.
    NSPoint center = NSMakePoint(NSMidX(bounds), NSMinY(bounds) + side / 2.0);
    CGFloat scale = side / 226.0;
    CGFloat outerRadius = side * 0.382;
    CGFloat portalWidth = side * 0.070;
    CGFloat innerRadius = outerRadius - portalWidth - side * 0.010;
    CGFloat cyanRadius = innerRadius - side * 0.015;
    double shortRemaining = fmax(0, fmin(100, state.shortRemaining));
    double weeklyRemaining = fmax(0, fmin(100, state.weeklyRemaining));
    double stress = (100.0 - shortRemaining) / 100.0;

    [[NSColor clearColor] setFill];
    NSRectFill(bounds);

    NSString *assetState = PortalAssetStateName(shortRemaining);
    if (PortalAssetImage(assetState)) {
        [self drawAssetPortalInBounds:bounds state:state scale:scale center:center];
        return;
    }

    BOOL collapsed = shortRemaining < 25.0;
    BOOL wrecked = shortRemaining < 50.0 && !collapsed;
    BOOL buzzed = shortRemaining < 75.0 && !wrecked && !collapsed;
    NSColor *portalMain = collapsed
        ? [NSColor colorWithCalibratedRed:1.00 green:0.18 blue:0.08 alpha:0.82]
        : wrecked
            ? [NSColor colorWithCalibratedRed:1.00 green:0.58 blue:0.08 alpha:0.80]
            : [NSColor colorWithCalibratedRed:0.48 green:1.00 blue:0.06 alpha:0.78];
    NSColor *portalHot = collapsed
        ? [NSColor colorWithCalibratedRed:1.00 green:0.40 blue:0.10 alpha:0.98]
        : wrecked
            ? [NSColor colorWithCalibratedRed:1.00 green:0.82 blue:0.10 alpha:0.98]
            : [NSColor colorWithCalibratedRed:0.74 green:1.00 blue:0.05 alpha:0.98];
    NSColor *portalDeep = collapsed
        ? [NSColor colorWithCalibratedRed:0.34 green:0.03 blue:0.02 alpha:0.66]
        : [NSColor colorWithCalibratedRed:0.03 green:0.22 blue:0.03 alpha:0.62];
    NSColor *portalGreen = [NSColor colorWithCalibratedRed:0.20 green:1.00 blue:0.36 alpha:0.88];
    NSColor *cyanHot = [NSColor colorWithCalibratedRed:0.20 green:1.00 blue:0.94 alpha:0.96];
    NSColor *cyanDim = [NSColor colorWithCalibratedRed:0.04 green:0.42 blue:0.35 alpha:0.44];

    NSBezierPath *outerGlow = WavyDonutPath(center, outerRadius + 9.0 * scale, outerRadius - portalWidth, self.phase, 0.5, 8.0 * scale, 4.0 * scale);
    FillPathWithGlow(outerGlow, [portalMain colorWithAlphaComponent:0.20], 22.0 * scale);

    NSBezierPath *portalShadow = WavyDonutPath(center, outerRadius + 5.0 * scale, innerRadius + 1.0 * scale, self.phase, 2.2, 7.5 * scale, 4.5 * scale);
    FillPathWithGlow(portalShadow, portalDeep, 3.0 * scale);

    NSBezierPath *portalBody = WavyDonutPath(center, outerRadius + 4.0 * scale, innerRadius + 7.0 * scale, self.phase, 5.4, 8.0 * scale, 3.5 * scale);
    FillPathWithGlow(portalBody, [portalMain colorWithAlphaComponent:0.44], 13.0 * scale);

    NSBezierPath *portalInnerSlime = WavyDonutPath(center, outerRadius - 4.0 * scale, innerRadius + 13.0 * scale, self.phase + 1.1, 8.0, 5.0 * scale, 2.5 * scale);
    FillPathWithGlow(portalInnerSlime, [portalGreen colorWithAlphaComponent:collapsed ? 0.18 : 0.31], 7.0 * scale);

    StrokePathWithGlow(WavyCirclePath(center, outerRadius + 6.0 * scale, self.phase, 1.0, 6.0 * scale, 156),
                       [portalHot colorWithAlphaComponent:0.72],
                       3.2 * scale,
                       10.0 * scale);
    StrokePathWithGlow(WavyCirclePath(center, innerRadius + 5.5 * scale, self.phase + 0.4, 4.0, 3.0 * scale, 148),
                       [portalDeep colorWithAlphaComponent:0.74],
                       4.0 * scale,
                       2.0 * scale);

    CGFloat shortSweep = (CGFloat)(shortRemaining / 100.0 * 360.0);
    DrawWavyArc(center, outerRadius + 3.0 * scale, 90.0 + self.phase * 18.0, shortSweep, self.phase, 9.0, 5.2 * scale, 8.5 * scale, [portalHot colorWithAlphaComponent:0.95], 14.0 * scale);
    DrawWavyArc(center, outerRadius - 7.0 * scale, 82.0 - self.phase * 12.0, shortSweep, self.phase + 0.8, 11.0, 3.5 * scale, 4.2 * scale, [portalGreen colorWithAlphaComponent:collapsed ? 0.25 : 0.60], 8.0 * scale);

    for (NSInteger i = 0; i < 14; i++) {
        CGFloat segmentStart = 9.0 + i * 26.0 + sin(self.phase * 1.7 + i) * 5.0;
        CGFloat segmentLength = 8.0 + (i % 5) * 4.0 + sin(self.phase + i * 0.6) * 2.0;
        CGFloat radius = outerRadius + (i % 3 - 1) * 5.0 * scale;
        NSColor *segmentColor = (i % 4 == 0) ? portalHot : portalGreen;
        DrawWavyArc(center,
                    radius,
                    segmentStart,
                    segmentLength,
                    self.phase,
                    (CGFloat)i * 1.31,
                    2.8 * scale,
                    (3.3 + (i % 2) * 1.4) * scale,
                    [segmentColor colorWithAlphaComponent:(collapsed ? 0.36 : 0.54)],
                    5.0 * scale);
    }

    CGFloat weeklySweep = (CGFloat)(weeklyRemaining / 100.0 * 360.0);
    StrokePathWithGlow(WavyCirclePath(center, cyanRadius, self.phase + 0.2, 13.0, 2.3 * scale, 154),
                       cyanDim,
                       7.0 * scale,
                       3.5 * scale);
    DrawWavyArc(center, cyanRadius, 90.0 - self.phase * 16.0, weeklySweep, self.phase + 1.4, 14.0, 2.2 * scale, 5.7 * scale, cyanHot, 9.0 * scale);
    DrawWavyArc(center, cyanRadius - 4.0 * scale, 104.0 + self.phase * 10.0, weeklySweep * 0.92, self.phase + 2.0, 15.2, 1.6 * scale, 2.0 * scale, [[NSColor whiteColor] colorWithAlphaComponent:0.30], 3.0 * scale);

    CGFloat dripAngles[] = {188, 211, 236, 263, 292, 318, 342, 26, 150};
    for (NSInteger i = 0; i < 9; i++) {
        CGFloat angle = dripAngles[i] + sin(self.phase * 1.1 + i) * 3.0;
        NSPoint anchor = PointOnCircle(center, outerRadius + 3.0 * scale, angle);
        CGFloat length = (10.0 + (i % 4) * 6.0 + stress * 22.0 + sin(self.phase * 1.8 + i) * 3.0) * scale;
        CGFloat width = (4.0 + (i % 3) * 1.6 + stress * 2.5) * scale;
        NSColor *dripColor = (wrecked && i % 3 == 0) || collapsed ? portalMain : portalHot;
        DrawDrip(anchor, length, width, [dripColor colorWithAlphaComponent:0.74], self.phase, (CGFloat)i);
    }

    for (NSInteger i = 0; i < 18; i++) {
        CGFloat angle = 18.0 + i * 21.0 + sin(self.phase * 0.8 + i * 1.6) * 7.0;
        CGFloat radius = outerRadius + (17.0 + (i % 4) * 7.0 + sin(self.phase + i) * 2.5) * scale;
        NSPoint p = PointOnCircle(center, radius, angle);
        CGFloat d = (2.0 + (i % 5) * 1.35 + stress * 1.6) * scale;
        NSColor *dropColor = (collapsed && i % 3 == 0) ? portalMain : portalHot;
        DrawCircle(p, d, [dropColor colorWithAlphaComponent:(i % 2 == 0 ? 0.78 : 0.48)], 5.0 * scale);
    }

    if (buzzed || wrecked || collapsed) {
        NSInteger count = collapsed ? 6 : (wrecked ? 5 : 4);
        for (NSInteger i = 0; i < count; i++) {
            CGFloat x = center.x + (31.0 + i * 5.0 + sin(self.phase * 2.4 + i) * 2.5) * scale;
            CGFloat y = center.y + (8.0 - i * 2.4 + sin(self.phase * 3.0 + i) * 2.0) * scale;
            CGFloat d = (2.0 + (i % 3) * 1.1) * scale;
            DrawCircle(NSMakePoint(x, y), d, [portalGreen colorWithAlphaComponent:0.46], 2.5 * scale);
        }
    }

    if (wrecked || collapsed) {
        NSColor *moodLine = wrecked
            ? [NSColor colorWithCalibratedRed:1.00 green:0.86 blue:0.10 alpha:0.82]
            : [NSColor colorWithCalibratedRed:0.80 green:1.00 blue:0.10 alpha:0.62];
        for (NSInteger s = 0; s < 2; s++) {
            NSPoint spiralCenter = NSMakePoint(center.x + (s == 0 ? -36.0 : 35.0) * scale,
                                               center.y + (36.0 + sin(self.phase + s) * 2.0) * scale);
            NSBezierPath *spiral = [NSBezierPath bezierPath];
            for (NSInteger i = 0; i < 28; i++) {
                CGFloat t = (CGFloat)i / 27.0;
                CGFloat angle = (t * 650.0 + self.phase * 34.0) * (CGFloat)M_PI / 180.0;
                CGFloat r = (1.0 + t * 5.0) * scale;
                NSPoint p = NSMakePoint(spiralCenter.x + cos(angle) * r, spiralCenter.y + sin(angle) * r);
                if (i == 0) {
                    [spiral moveToPoint:p];
                } else {
                    [spiral lineToPoint:p];
                }
            }
            StrokePathWithGlow(spiral, moodLine, 1.0 * scale, 2.5 * scale);
        }

        NSPoint droolAnchor = NSMakePoint(center.x + 11.0 * scale, center.y + 1.0 * scale);
        DrawDrip(droolAnchor, (10.0 + stress * 10.0) * scale, 3.4 * scale, [portalGreen colorWithAlphaComponent:0.62], self.phase, 20.0);
    }

    if (collapsed) {
        NSColor *warning = [NSColor colorWithCalibratedRed:1.0 green:0.38 blue:0.08 alpha:0.88];
        DrawSpark(PointOnCircle(center, outerRadius + 22.0 * scale, 158.0 + sin(self.phase) * 4.0), 10.0 * scale, warning);
        DrawSpark(PointOnCircle(center, outerRadius + 24.0 * scale, 22.0 + sin(self.phase + 1.0) * 4.0), 10.0 * scale, warning);
        for (NSInteger i = 0; i < 5; i++) {
            NSBezierPath *smoke = [NSBezierPath bezierPath];
            CGFloat x = center.x + (-46.0 + i * 23.0 + sin(self.phase * 1.4 + i) * 2.0) * scale;
            CGFloat y = center.y + (3.0 + i % 2 * 12.0) * scale;
            [smoke moveToPoint:NSMakePoint(x, y)];
            [smoke curveToPoint:NSMakePoint(x + 6.0 * scale, y + 21.0 * scale)
                   controlPoint1:NSMakePoint(x - 10.0 * scale, y + 8.0 * scale)
                   controlPoint2:NSMakePoint(x + 16.0 * scale, y + 10.0 * scale)];
            StrokePathWithGlow(smoke, [portalGreen colorWithAlphaComponent:0.28], 1.3 * scale, 2.8 * scale);
        }
        NSBezierPath *puddle = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - 25.0 * scale,
                                                                                  center.y - 52.0 * scale,
                                                                                  50.0 * scale,
                                                                                  9.0 * scale)];
        FillPathWithGlow(puddle, [portalGreen colorWithAlphaComponent:0.28], 4.0 * scale);
    }

    NSDictionary *labelAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:ClampCGFloat(side * 0.073, 13.0, 19.0) weight:NSFontWeightHeavy],
        NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1 alpha:0.94],
        NSStrokeColorAttributeName: [[NSColor blackColor] colorWithAlphaComponent:0.55],
        NSStrokeWidthAttributeName: @(-2.0)
    };

    void (^drawLabel)(NSString *, NSColor *, CGFloat, BOOL, BOOL) = ^(NSString *label, NSColor *color, CGFloat y, BOOL top, BOOL stressed) {
        NSSize textSize = [label sizeWithAttributes:labelAttrs];
        CGFloat padX = 14.0 * scale;
        CGFloat padY = 6.0 * scale;
        CGFloat pillHeight = textSize.height + padY * 2.0;
        NSRect pill = NSMakeRect(center.x - textSize.width / 2.0 - padX,
                                 y,
                                 textSize.width + padX * 2.0,
                                 pillHeight);
        NSBezierPath *background = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:pillHeight * 0.34 yRadius:pillHeight * 0.34];
        FillPathWithGlow(background, [[NSColor colorWithCalibratedRed:0.04 green:0.16 blue:0.03 alpha:0.84] blendedColorWithFraction:((collapsed || stressed) ? 0.45 : 0.18) ofColor:color], 11.0 * scale);
        StrokePathWithGlow(background, [color colorWithAlphaComponent:0.95], 2.3 * scale, 9.0 * scale);

        for (NSInteger i = 0; i < 5; i++) {
            CGFloat bx = NSMinX(pill) + (10.0 + i * (NSWidth(pill) - 20.0) / 4.0) + sin(self.phase * 1.7 + i) * 1.6 * scale;
            CGFloat by = top ? NSMaxY(pill) - 2.0 * scale : NSMinY(pill) + 1.0 * scale;
            DrawCircle(NSMakePoint(bx, by), (4.0 + (i % 2) * 2.2) * scale, [color colorWithAlphaComponent:0.62], 5.0 * scale);
        }
        NSInteger dripCount = top ? 3 : 4;
        for (NSInteger i = 0; i < dripCount; i++) {
            CGFloat x = NSMinX(pill) + NSWidth(pill) * (0.18 + i * (0.64 / MAX(1, dripCount - 1)));
            CGFloat len = (8.0 + (i % 3) * 6.0 + stress * 5.0) * scale;
            DrawDrip(NSMakePoint(x, NSMinY(pill) + 2.0 * scale), len, (4.6 + i % 2) * scale, [color colorWithAlphaComponent:0.74], self.phase, (CGFloat)i + (top ? 30.0 : 40.0));
        }

        [label drawAtPoint:NSMakePoint(NSMidX(pill) - textSize.width / 2.0,
                                       NSMidY(pill) - textSize.height / 2.0 + 0.5 * scale)
            withAttributes:labelAttrs];
    };

    CGFloat labelHeight = [@"5h 100%" sizeWithAttributes:labelAttrs].height + 12.0 * scale;
    CGFloat topY = ClampCGFloat(center.y + outerRadius - labelHeight * 0.45, NSHeight(bounds) - labelHeight - 2.0 * scale, NSHeight(bounds) - labelHeight - 2.0 * scale);
    CGFloat bottomY = ClampCGFloat(center.y - outerRadius - labelHeight * 0.55, 2.0 * scale, NSHeight(bounds) - labelHeight - 2.0 * scale);
    drawLabel([NSString stringWithFormat:@"5h %.0f%%", shortRemaining],
              collapsed || wrecked ? portalHot : [NSColor colorWithCalibratedRed:0.68 green:1.00 blue:0.04 alpha:1.0],
              topY,
              YES,
              NO);
    // PACE COLOR (2026-05-27): W pill turns red when over weekly fair-share
    // pace. Uses stressed=YES which raises the pill-fill blend factor from
    // 0.18 to 0.45 so the color actually shows through visually.
    double weeklyUsed = 100.0 - weeklyRemaining;
    double weekTotalSeconds = 7.0 * 24.0 * 3600.0;
    double wResetAfter = state.weeklyResetAfterSeconds;
    double elapsedFrac = (wResetAfter > 0 && wResetAfter < weekTotalSeconds)
        ? (weekTotalSeconds - wResetAfter) / weekTotalSeconds
        : 0.0;
    double expectedUsed = elapsedFrac * 100.0;
    // Grace of one day's fair share (~14.3%): you may run up to a full day ahead
    // of the linear weekly pace before the pill warns. Without this, ANY usage
    // right after the weekly reset (when expected≈0) trips red — which is wrong,
    // you're entitled to your daily share. Red only when meaningfully over pace.
    double gracePct = 100.0 / 7.0;
    BOOL overPace = weeklyUsed > (expectedUsed + gracePct);

    NSColor *wPillColor;
    if (collapsed) {
        wPillColor = [NSColor colorWithCalibratedRed:1.00 green:0.42 blue:0.12 alpha:1.0];
    } else if (overPace) {
        wPillColor = [NSColor colorWithCalibratedRed:1.00 green:0.20 blue:0.10 alpha:1.0];
    } else {
        wPillColor = [NSColor colorWithCalibratedRed:0.68 green:1.00 blue:0.04 alpha:1.0];
    }
    drawLabel([NSString stringWithFormat:@"W %.0f%%", weeklyRemaining],
              wPillColor,
              bottomY,
              NO,
              overPace);
}

@end

@interface RingApp : NSObject <RingViewDragDelegate>
@property(nonatomic, strong) NSPanel *panel;
@property(nonatomic, strong) RingView *ringView;
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSMenuItem *summaryItem;
@property(nonatomic, strong) NSMenuItem *showItem;
@property(nonatomic, strong) NSTimer *petTimer;
@property(nonatomic, strong) NSTimer *usageTimer;
@property(nonatomic, strong) NSTimer *animationTimer;
@property(nonatomic, strong) UsageState *state;
@property(nonatomic) NSRect currentPetFrame;
@property(nonatomic) CGRect lastPetTopLeftFrame;
@property(nonatomic) NSTimeInterval lastPetSeenAt;
@property(nonatomic) NSTimeInterval lastResizeRepairAt;
@property(nonatomic) BOOL petDragActive;
@property(nonatomic) NSPoint petDragStartMouse;
@property(nonatomic) CGPoint petDragStartWindowTopLeft;
@property(nonatomic) CGPoint petDragStartCenterTopLeft;
@property(nonatomic) CGPoint currentVisualCenterTopLeft;
@property(nonatomic) BOOL manualPositionActive;
@property(nonatomic) CGPoint manualCenterTopLeft;
@property(nonatomic) BOOL helperOwnsRick;
@property(nonatomic) BOOL nativeDragFollowActive;
@property(nonatomic) NSPoint nativeDragStartMouse;
@property(nonatomic) CGPoint nativeDragStartCenterTopLeft;
@property(nonatomic) CGPoint nativeDragCenterTopLeft;
@property(nonatomic, strong) id nativeMouseDownMonitor;
@property(nonatomic, strong) id nativeMouseDraggedMonitor;
@property(nonatomic, strong) id nativeMouseUpMonitor;
@property(nonatomic) AXUIElementRef petDragWindow;
// Character-hide: when "hide both" is active we move the ChatGPT character
// window off-screen (via Accessibility) and remember where it was.
@property(nonatomic) BOOL charHidden;
@property(nonatomic) CGPoint charSavedPos;
@property(nonatomic) BOOL visible;
// Spritesheet animation tracking
@property(nonatomic) NSInteger ssCurrentRow;
@property(nonatomic) NSInteger ssCurrentFrame;
@property(nonatomic) NSInteger ssTickCount;
@end

@implementation RingApp

- (instancetype)init {
    self = [super init];
    if (!self) {
        return nil;
    }

    _state = EmptyUsageState();
    id storedVisible = [[NSUserDefaults standardUserDefaults] objectForKey:RingsVisibleKey];
    _visible = storedVisible ? [[NSUserDefaults standardUserDefaults] boolForKey:RingsVisibleKey] : YES;
    _helperOwnsRick = HelperOwnsRick();
    _ssCurrentRow   = 0;
    _ssCurrentFrame = 0;
    _ssTickCount    = 0;

    _ringView = [[RingView alloc] initWithFrame:NSMakeRect(0, 0, 226, 226)];
    _ringView.state = _state;
    _ringView.drawHelperRick = DrawHelperRick();
    _ringView.ssRow = _ssCurrentRow;
    _ringView.ssFrame = _ssCurrentFrame;
    _ringView.dragDelegate = self;
    _lastPetTopLeftFrame = CGRectNull;
    _lastPetSeenAt = 0;
    _lastResizeRepairAt = 0;
    NSDictionary *savedPosition = ReadJSONFile(RickPositionPath());
    NSNumber *savedCenterX = NumberValue(savedPosition[@"centerX"]);
    NSNumber *savedCenterY = NumberValue(savedPosition[@"centerY"]);
    if (_helperOwnsRick && savedCenterX && savedCenterY) {
        _manualPositionActive = YES;
        _manualCenterTopLeft = CGPointMake(savedCenterX.doubleValue, savedCenterY.doubleValue);
    }
    _panel = [[NSPanel alloc] initWithContentRect:_ringView.frame
                                        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
    _panel.contentView = _ringView;
    _panel.backgroundColor = [NSColor clearColor];
    _panel.opaque = NO;
    _panel.hasShadow = NO;
    // Default production mode: Codex owns the real animated Rick and the helper
    // is click-through, so dragging hits the native pet. The helper-drawn Rick
    // and helper-owned drag mode are preserved as explicit opt-in fallbacks.
    _panel.ignoresMouseEvents = !_helperOwnsRick;
    _panel.level = CGWindowLevelForKey(kCGFloatingWindowLevelKey) + 1;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorStationary |
        NSWindowCollectionBehaviorIgnoresCycle |
        NSWindowCollectionBehaviorFullScreenAuxiliary;
    return self;
}

- (AXUIElementRef)copyCodexPetAXWindow {
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *nm = app.localizedName ?: @"";
        // The pet character app renamed itself Codex → ChatGPT; match either.
        if (![nm isEqualToString:@"Codex"] && ![nm isEqualToString:@"ChatGPT"]) {
            continue;
        }
        AXUIElementRef appElement = AXUIElementCreateApplication(app.processIdentifier);
        if (!appElement) {
            continue;
        }
        CFArrayRef windows = NULL;
        AXError err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute, (CFTypeRef *)&windows);
        CFRelease(appElement);
        if (err != kAXErrorSuccess || !windows) {
            continue;
        }
        for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
            AXUIElementRef window = (AXUIElementRef)CFArrayGetValueAtIndex(windows, i);
            CFTypeRef sizeValue = NULL;
            if (AXUIElementCopyAttributeValue(window, kAXSizeAttribute, &sizeValue) != kAXErrorSuccess || !sizeValue) {
                continue;
            }
            CGSize size = CGSizeZero;
            BOOL ok = AXValueGetValue(sizeValue, kAXValueCGSizeType, &size);
            CFRelease(sizeValue);
            if (ok && size.width > 100.0 && size.width < 420.0 && size.height > 100.0 && size.height < 420.0) {
                CFRetain(window);
                CFRelease(windows);
                return window;
            }
        }
        CFRelease(windows);
    }
    return NULL;
}

- (CGPoint)positionForAXWindow:(AXUIElementRef)window {
    CFTypeRef posValue = NULL;
    CGPoint position = CGPointZero;
    if (window && AXUIElementCopyAttributeValue(window, kAXPositionAttribute, &posValue) == kAXErrorSuccess && posValue) {
        AXValueGetValue(posValue, kAXValueCGPointType, &position);
        CFRelease(posValue);
    }
    return position;
}

- (void)setAXWindow:(AXUIElementRef)window position:(CGPoint)position {
    if (!window) {
        return;
    }
    AXValueRef value = AXValueCreate(kAXValueCGPointType, &position);
    if (!value) {
        return;
    }
    AXUIElementSetAttributeValue(window, kAXPositionAttribute, value);
    CFRelease(value);
}

// Hide/show the ChatGPT character window to match the shared "hide both" flag.
// Moves it far off-screen (via Accessibility) and remembers where it was, so it
// restores to the exact same spot. Only acts on transitions → cheap per frame.
- (void)syncCharacterHidden:(BOOL)wantHidden {
    if (wantHidden == self.charHidden) {
        return;  // steady state — no Accessibility calls
    }
    AXUIElementRef w = [self copyCodexPetAXWindow];
    if (!w) {
        return;  // character app not found yet (e.g. ChatGPT closed) — retry next frame
    }
    if (wantHidden) {
        self.charSavedPos = [self positionForAXWindow:w];
        [self setAXWindow:w position:CGPointMake(-12000.0, -12000.0)];
        self.charHidden = YES;
    } else {
        [self setAXWindow:w position:self.charSavedPos];
        self.charHidden = NO;
    }
    CFRelease(w);
}

// One-time safety: if a previous run was killed while the character was hidden,
// it could be stranded off-screen. On launch, if we're NOT meant to be hidden
// and the character is far off-screen, bring it back to its reported bounds.
- (void)healStuckCharacter {
    if (petsWantHidden()) {
        return;
    }
    AXUIElementRef w = [self copyCodexPetAXWindow];
    if (!w) {
        return;
    }
    CGPoint p = [self positionForAXWindow:w];
    if (p.x < -1000.0 || p.y < -1000.0) {
        NSDictionary *root = ReadJSONFile([CodexHome() stringByAppendingPathComponent:@".codex-global-state.json"]);
        NSDictionary *nested = [root[@"electron-persisted-atom-state"] isKindOfClass:[NSDictionary class]] ? root[@"electron-persisted-atom-state"] : nil;
        NSDictionary *sr = (nested[@"electron-avatar-overlay-bounds"] ? nested : root);
        NSDictionary *b = [sr[@"electron-avatar-overlay-bounds"] isKindOfClass:[NSDictionary class]] ? sr[@"electron-avatar-overlay-bounds"] : nil;
        NSNumber *bx = NumberValue(b[@"x"]), *by = NumberValue(b[@"y"]);
        CGPoint safe = (bx && by) ? CGPointMake(bx.doubleValue, by.doubleValue) : CGPointMake(1200.0, 200.0);
        [self setAXWindow:w position:safe];
    }
    CFRelease(w);
}

- (void)installNativeDragFollowMonitors {
    if (self.helperOwnsRick) {
        return;
    }
    __weak RingApp *weakSelf = self;
    self.nativeMouseDownMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf beginNativeDragFollowIfNeeded];
        });
    }];
    self.nativeMouseDraggedMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDragged handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf updateNativeDragFollow];
        });
    }];
    self.nativeMouseUpMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp handler:^(NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf endNativeDragFollow];
        });
    }];
}

- (void)beginNativeDragFollowIfNeeded {
    if (self.helperOwnsRick || !self.visible || NSIsEmptyRect(self.currentPetFrame)) {
        return;
    }
    NSPoint mouse = [NSEvent mouseLocation];
    NSRect hitRect = NSInsetRect(self.currentPetFrame, -36.0, -36.0);
    if (!NSPointInRect(mouse, hitRect)) {
        return;
    }
    self.nativeDragFollowActive = YES;
    self.nativeDragStartMouse = mouse;
    self.nativeDragStartCenterTopLeft = self.currentVisualCenterTopLeft;
    self.nativeDragCenterTopLeft = self.currentVisualCenterTopLeft;
}

- (void)updateNativeDragFollow {
    if (!self.nativeDragFollowActive || self.helperOwnsRick) {
        return;
    }
    NSPoint mouse = [NSEvent mouseLocation];
    CGFloat dx = mouse.x - self.nativeDragStartMouse.x;
    CGFloat dy = mouse.y - self.nativeDragStartMouse.y;
    self.nativeDragCenterTopLeft = CGPointMake(self.nativeDragStartCenterTopLeft.x + dx,
                                               self.nativeDragStartCenterTopLeft.y - dy);
    [self updatePetFrame];
}

- (void)endNativeDragFollow {
    if (!self.nativeDragFollowActive) {
        return;
    }
    self.nativeDragFollowActive = NO;
    [self updatePetFrame];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updatePetFrame];
    });
}

- (void)ringViewMouseDown:(NSEvent *)event {
    if (!self.helperOwnsRick) {
        return;
    }
    self.petDragActive = YES;
    self.manualPositionActive = YES;
    self.petDragStartMouse = [NSEvent mouseLocation];
    self.petDragStartCenterTopLeft = self.currentVisualCenterTopLeft;
}

- (void)ringViewMouseDragged:(NSEvent *)event {
    if (!self.helperOwnsRick || !self.petDragActive) {
        return;
    }
    NSPoint mouse = [NSEvent mouseLocation];
    CGFloat dx = mouse.x - self.petDragStartMouse.x;
    CGFloat dy = mouse.y - self.petDragStartMouse.y;
    self.manualCenterTopLeft = CGPointMake(self.petDragStartCenterTopLeft.x + dx,
                                           self.petDragStartCenterTopLeft.y - dy);
    [self updatePetFrame];
}

- (void)ringViewMouseUp:(NSEvent *)event {
    if (!self.helperOwnsRick) {
        return;
    }
    self.petDragActive = NO;
    NSDictionary *payload = @{
        @"centerX": @(self.manualCenterTopLeft.x),
        @"centerY": @(self.manualCenterTopLeft.y)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:RickPositionPath() atomically:YES];
}

- (void)run {
    [self installNativeDragFollowMonitors];
    // Menu-bar icon removed — both pets are now controlled from the single
    // Clawd menu-bar item + the ⌥⌘P hotkey (see .desktop-pets-hidden flag).
    // [self installMenu];
    [self healStuckCharacter];   // safety: rescue a character stranded off-screen by a prior kill
    [self refreshUsage];
    [self updatePetFrame];

    self.petTimer = [NSTimer scheduledTimerWithTimeInterval:PetPollInterval target:self selector:@selector(updatePetFrame) userInfo:nil repeats:YES];
    self.usageTimer = [NSTimer scheduledTimerWithTimeInterval:UsagePollInterval target:self selector:@selector(refreshUsage) userInfo:nil repeats:YES];
    self.animationTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 24.0 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

- (void)installMenu {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    self.statusItem.button.title = @"R";
    self.statusItem.button.toolTip = @"Codex Pet Limit Rings";

    NSMenu *menu = [NSMenu new];
    self.summaryItem = [[NSMenuItem alloc] initWithTitle:@"Waiting for usage" action:nil keyEquivalent:@""];
    self.summaryItem.enabled = NO;
    [menu addItem:self.summaryItem];
    [menu addItem:[NSMenuItem separatorItem]];

    self.showItem = [[NSMenuItem alloc] initWithTitle:@"Show Rings" action:@selector(toggleVisible:) keyEquivalent:@""];
    self.showItem.target = self;
    [menu addItem:self.showItem];

    NSMenuItem *refresh = [[NSMenuItem alloc] initWithTitle:@"Refresh Now" action:@selector(refreshUsage) keyEquivalent:@""];
    refresh.target = self;
    [menu addItem:refresh];

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@""];
    quit.target = NSApp;
    [menu addItem:quit];

    self.statusItem.menu = menu;
    [self updateMenu];
}

- (void)tick {
    self.ringView.phase += 0.03;

    // Advance spritesheet animation at ~8fps (every 3 ticks of the 24fps timer)
    self.ssTickCount++;
    if (self.ssTickCount >= 3) {
        self.ssTickCount = 0;
        NSInteger frameCount = FrameCountForRow(self.ssCurrentRow);
        self.ssCurrentFrame = (self.ssCurrentFrame + 1) % frameCount;
        self.ringView.ssFrame = self.ssCurrentFrame;
    }

    self.ringView.needsDisplay = YES;
}

- (void)updateSpritesheetRowForState:(UsageState *)state {
    if (!state) { return; }
    double remaining = fmax(0, fmin(100, state.shortRemaining));
    NSString *stateName = PortalAssetStateName(remaining);
    NSInteger newRow = RowForStateName(stateName);
    if (newRow != self.ssCurrentRow) {
        self.ssCurrentRow  = newRow;
        self.ssCurrentFrame = 0;  // restart animation from frame 0 on state change
        self.ssTickCount   = 0;
        self.ringView.ssRow   = newRow;
        self.ringView.ssFrame = 0;
    }
}

- (void)refreshUsage {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        UsageState *fresh = ReadUsage();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!fresh) {
                return;
            }
            self.state = fresh;
            self.ringView.state = fresh;
            [self updateSpritesheetRowForState:fresh];
            [self updateMenu];
        });
    });
}

- (void)updateMenu {
    self.summaryItem.title = [NSString stringWithFormat:@"5h %.0f%% resets %@ | Week %.0f%% resets %@ (%@)",
                              self.state.shortRemaining,
                              FormatResetDuration(self.state.shortResetAfterSeconds),
                              self.state.weeklyRemaining,
                              FormatResetDuration(self.state.weeklyResetAfterSeconds),
                              self.state.source ?: @"unknown"];
    self.showItem.state = self.visible ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleVisible:(id)sender {
    self.visible = !self.visible;
    [[NSUserDefaults standardUserDefaults] setBool:self.visible forKey:RingsVisibleKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self updateMenu];
    [self updatePetFrame];
}

- (CGRect)readPetFrameTopLeft {
    NSDictionary *root = ReadJSONFile([CodexHome() stringByAppendingPathComponent:@".codex-global-state.json"]);
    NSDictionary *nested = [root[@"electron-persisted-atom-state"] isKindOfClass:[NSDictionary class]]
        ? root[@"electron-persisted-atom-state"]
        : nil;
    NSDictionary *stateRoot = DictionaryValue(nested[@"electron-avatar-overlay-bounds"])
        ? nested
        : root;
    NSDictionary *storedBounds = ResolvedStoredAvatarBounds(stateRoot);
    NSNumber *storedBoundsWidth = NumberValue(storedBounds[@"width"]);
    NSNumber *storedBoundsHeight = NumberValue(storedBounds[@"height"]);

    LiveCodexAvatarWindow liveWindow = LiveCodexAvatarWindowInfo(CGSizeMake(storedBoundsWidth ? storedBoundsWidth.doubleValue : 0.0,
                                                                            storedBoundsHeight ? storedBoundsHeight.doubleValue : 0.0));
    if (CGRectIsNull(liveWindow.bounds)) {
        liveWindow = LiveCodexAvatarWindowInfo(CGSizeMake(CodexAvatarWindowDefaultWidth,
                                                          CodexAvatarWindowDefaultHeight));
    }

    NSDictionary *bounds = storedBounds;
    NSDictionary *mascot = DictionaryValue(bounds[@"mascot"]);
    NSDictionary *anchor = DictionaryValue(bounds[@"anchor"]);
    id openValue = stateRoot[@"electron-avatar-overlay-open"];
    if ([openValue isKindOfClass:[NSNumber class]] && ![openValue boolValue]) {
        return CGRectNull;
    }

    NSNumber *anchorX = NumberValue(anchor[@"x"]);
    NSNumber *anchorY = NumberValue(anchor[@"y"]);
    NSNumber *anchorWidth = NumberValue(anchor[@"width"]);
    NSNumber *anchorHeight = NumberValue(anchor[@"height"]);
    if (anchorX && anchorY && anchorWidth && anchorHeight &&
        anchorWidth.doubleValue > 0 && anchorHeight.doubleValue > 0) {
        // Codex persists the pet's absolute avatar anchor separately from the
        // outer Electron window. Prefer it because the Window Server rect can
        // include transparent chrome and drift from the actual animated sprite.
        return CGRectMake(anchorX.doubleValue, anchorY.doubleValue,
                          anchorWidth.doubleValue, anchorHeight.doubleValue);
    }

    NSNumber *boundsX = NumberValue(bounds[@"x"]);
    NSNumber *boundsY = NumberValue(bounds[@"y"]);
    NSNumber *left = NumberValue(mascot[@"left"]);
    NSNumber *top = NumberValue(mascot[@"top"]);
    NSNumber *width = NumberValue(mascot[@"width"]);
    NSNumber *height = NumberValue(mascot[@"height"]);

    if (!CGRectIsNull(liveWindow.bounds)) {
        if (IsChatGPTAvatarWindowBounds(liveWindow.bounds)) {
            // Current ChatGPT persists its live horizontal mascot anchor in
            // bounds.x even when it omits mascot/anchor objects. Native
            // composition keeps the visible sprite on a stable vertical row.
            return ChatGPTMascotFrameForLiveBounds(liveWindow.bounds, boundsX);
        }
        if (!left || !top || !width || !height) {
            return DefaultMascotFrameForLiveBounds(liveWindow.bounds);
        }
        CGFloat liveLeft = left ? left.doubleValue : CodexMascotDefaultLeft;
        CGFloat liveTop = top ? top.doubleValue : CodexMascotDefaultTop;
        CGFloat liveWidth = width && width.doubleValue > 0 ? width.doubleValue : CodexMascotDefaultWidth;
        CGFloat liveHeight = height && height.doubleValue > 0 ? height.doubleValue : CodexMascotDefaultHeight;
        return CGRectMake(CGRectGetMinX(liveWindow.bounds) + liveLeft,
                          CGRectGetMinY(liveWindow.bounds) + liveTop,
                          liveWidth,
                          liveHeight);
    }

    if (!CGRectIsNull(liveWindow.bounds) && boundsX && boundsY &&
        anchorX && anchorY && anchorWidth && anchorHeight &&
        anchorWidth.doubleValue > 0 && anchorHeight.doubleValue > 0) {
        return CGRectMake(anchorX.doubleValue + CGRectGetMinX(liveWindow.bounds) - boundsX.doubleValue,
                          anchorY.doubleValue + CGRectGetMinY(liveWindow.bounds) - boundsY.doubleValue,
                          anchorWidth.doubleValue,
                          anchorHeight.doubleValue);
    }

    if (boundsX && boundsY && left && top && width && height &&
        width.doubleValue > 0 && height.doubleValue > 0) {
        return CGRectMake(boundsX.doubleValue + left.doubleValue,
                          boundsY.doubleValue + top.doubleValue,
                          width.doubleValue,
                          height.doubleValue);
    }

    return CGRectNull;
}

- (void)postMouseEvent:(CGEventType)type atTopLeftPoint:(CGPoint)point {
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, point, kCGMouseButtonLeft);
    if (!event) {
        return;
    }
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
    usleep(35000);
}

- (void)repairOversizedPetIfNeeded:(CGRect)pet now:(NSTimeInterval)now {
    if (pet.size.width <= OversizedPetRepairThreshold) {
        return;
    }
    if (now - self.lastResizeRepairAt < 1.0) {
        return;
    }
    if (([NSEvent pressedMouseButtons] & 1) != 0) {
        return;
    }

    self.lastResizeRepairAt = now;
    CGFloat delta = pet.size.width - NormalPetWidth;
    CGPoint start = CGPointMake(CGRectGetMaxX(pet) - 8.0, CGRectGetMaxY(pet) - 8.0);
    CGPoint end = CGPointMake(start.x - delta, start.y);
    [self postMouseEvent:kCGEventLeftMouseDown atTopLeftPoint:start];
    [self postMouseEvent:kCGEventLeftMouseDragged atTopLeftPoint:end];
    [self postMouseEvent:kCGEventLeftMouseUp atTopLeftPoint:end];
}

- (NSScreen *)screenForTopLeftRect:(CGRect)rect {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) {
        return nil;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    for (NSScreen *screen in screens) {
        if (CGRectContainsPoint([self topLeftFrameForScreen:screen], center)) {
            return screen;
        }
    }
    return screens.firstObject;
}

- (CGRect)topLeftFrameForScreen:(NSScreen *)screen {
    CGFloat primaryMaxY = NSScreen.screens.firstObject.frame.size.height;
    for (NSScreen *candidate in NSScreen.screens) {
        if (fabs(candidate.frame.origin.x) < 0.5 && fabs(candidate.frame.origin.y) < 0.5) {
            primaryMaxY = CGRectGetMaxY(candidate.frame);
            break;
        }
    }
    return CGRectMake(screen.frame.origin.x,
                      primaryMaxY - CGRectGetMaxY(screen.frame),
                      screen.frame.size.width,
                      screen.frame.size.height);
}

- (CGPoint)appKitOriginFromTopLeft:(CGPoint)topLeft size:(CGSize)size {
    CGRect rect = CGRectMake(topLeft.x, topLeft.y, size.width, size.height);
    NSScreen *screen = [self screenForTopLeftRect:rect];
    if (!screen) {
        return CGPointMake(topLeft.x, fmax(0, size.height - topLeft.y));
    }
    CGRect topLeftFrame = [self topLeftFrameForScreen:screen];
    CGFloat localX = topLeft.x - topLeftFrame.origin.x;
    CGFloat localY = topLeft.y - topLeftFrame.origin.y;
    return CGPointMake(screen.frame.origin.x + localX, CGRectGetMaxY(screen.frame) - localY - size.height);
}

- (void)updatePetFrame {
    // Shared hide flag (flipped by the Clawd pet's menu / ⌥⌘P hotkey) — hides
    // BOTH pets together: our ring AND the ChatGPT character window.
    BOOL wantHidden = petsWantHidden();
    [self syncCharacterHidden:wantHidden];
    if (wantHidden) {
        self.currentPetFrame = NSZeroRect;
        [self.panel orderOut:nil];
        return;
    }
    CGRect pet = [self readPetFrameTopLeft];
    if (!self.visible) {
        self.currentPetFrame = NSZeroRect;
        [self.panel orderOut:nil];
        return;
    }

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL synthesizedPetFrame = NO;
    if (CGRectIsNull(pet)) {
        if (self.helperOwnsRick && self.manualPositionActive) {
            pet = CGRectMake(self.manualCenterTopLeft.x - FallbackPetWidth / 2.0,
                             self.manualCenterTopLeft.y - FallbackPetHeight / 2.0,
                             FallbackPetWidth,
                             FallbackPetHeight);
            synthesizedPetFrame = YES;
        } else if (AvatarOverlayIsOpen() && !CGRectIsNull(self.lastPetTopLeftFrame) &&
                   now - self.lastPetSeenAt <= LastPetFrameGraceInterval) {
            // Codex rewrites avatar state non-atomically during layout/display
            // transitions. Keep the last proven frame briefly so the portal
            // does not blink out while the replacement geometry is incomplete.
            pet = self.lastPetTopLeftFrame;
            synthesizedPetFrame = YES;
        } else {
            self.currentPetFrame = NSZeroRect;
            [self.panel orderOut:nil];
            return;
        }
    } else {
        self.lastPetTopLeftFrame = pet;
        self.lastPetSeenAt = now;
    }

    if (!synthesizedPetFrame && !self.nativeDragFollowActive) {
        [self repairOversizedPetIfNeeded:pet now:now];
    }

    CGFloat padding = 62.0;
    CGFloat size = fmax(pet.size.width, pet.size.height) + padding * 2.0;
    // Extra vertical space above the portal for the weekly $ cost pill.
    CGFloat extraTop = size * 0.130;
    // Live alignment nudge (see RickAlignOffset). dy>0 shifts the whole overlay
    // DOWN in screen coords so the portal re-centers on where Rick actually
    // renders when Codex reports the mascot rect too high.
    CGFloat alignDX = 0.0, alignDY = 0.0;
    RickAlignOffset(&alignDX, &alignDY);
    CGPoint visualCenter = CGPointMake(CGRectGetMidX(pet), CGRectGetMidY(pet));
    if (self.helperOwnsRick && self.manualPositionActive) {
        visualCenter = self.manualCenterTopLeft;
    } else if (self.nativeDragFollowActive) {
        visualCenter = self.nativeDragCenterTopLeft;
    }
    self.currentVisualCenterTopLeft = visualCenter;
    CGPoint topLeft = CGPointMake(visualCenter.x - size / 2.0 + alignDX, visualCenter.y - size / 2.0 + alignDY);
    CGPoint origin = [self appKitOriginFromTopLeft:topLeft size:CGSizeMake(size, size)];
    CGPoint petOrigin = [self appKitOriginFromTopLeft:pet.origin size:pet.size];
    self.currentPetFrame = NSMakeRect(petOrigin.x, petOrigin.y, pet.size.width, pet.size.height);
    self.panel.level = CGWindowLevelForKey(kCGFloatingWindowLevelKey) + 1;
    // Window is taller than wide — bottom square holds the portal/pet, top strip holds $.
    [self.panel setFrame:CGRectMake(origin.x, origin.y, size, size + extraTop) display:YES];
    [self.panel orderFrontRegardless];
}

@end

static BOOL RenderPreview(NSString *path, CGFloat size) {
    RingView *view = [[RingView alloc] initWithFrame:NSMakeRect(0, 0, size, size)];
    UsageState *state = [UsageState new];
    NSString *previewShort = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_PREVIEW_5H"];
    NSString *previewWeekly = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_PREVIEW_WEEKLY"];
    NSString *previewShortReset = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_PREVIEW_5H_RESET"];
    NSString *previewWeeklyReset = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_PREVIEW_WEEKLY_RESET"];
    state.shortRemaining = previewShort.length > 0 ? previewShort.doubleValue : 72;
    state.weeklyRemaining = previewWeekly.length > 0 ? previewWeekly.doubleValue : 88;
    state.shortResetAfterSeconds = previewShortReset.length > 0 ? previewShortReset.doubleValue : 6700;
    state.weeklyResetAfterSeconds = previewWeeklyReset.length > 0 ? previewWeeklyReset.doubleValue : 575547;
    state.source = @"preview";
    state.planType = @"preview";
    view.state = state;
    NSString *previewPhase = [[[NSProcessInfo processInfo] environment] objectForKey:@"CODEX_PET_PREVIEW_PHASE"];
    view.phase = previewPhase.length > 0 ? previewPhase.doubleValue : 0.0;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                    pixelsWide:(NSInteger)size
                                                                    pixelsHigh:(NSInteger)size
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSCalibratedRGBColorSpace
                                                                  bitmapFormat:NSBitmapFormatAlphaFirst
                                                                   bytesPerRow:0
                                                                  bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
    [view displayRectIgnoringOpacity:view.bounds inContext:[NSGraphicsContext currentContext]];
    [NSGraphicsContext restoreGraphicsState];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    return [png writeToFile:path atomically:YES];
}

static void PrintAlignmentDebug(void) {
    NSString *path = [CodexHome() stringByAppendingPathComponent:@".codex-global-state.json"];
    NSDictionary *root = ReadJSONFile(path);
    NSDictionary *nested = [root[@"electron-persisted-atom-state"] isKindOfClass:[NSDictionary class]]
        ? root[@"electron-persisted-atom-state"]
        : nil;
    NSDictionary *stateRoot = DictionaryValue(nested[@"electron-avatar-overlay-bounds"])
        ? nested
        : root;
    NSDictionary *bounds = ResolvedStoredAvatarBounds(stateRoot);
    NSDictionary *mascot = DictionaryValue(bounds[@"mascot"]);
    NSString *placement = [bounds[@"placement"] isKindOfClass:[NSString class]]
        ? bounds[@"placement"]
        : @"";
    NSNumber *top = NumberValue(mascot[@"top"]);
    NSNumber *storedBoundsWidth = NumberValue(bounds[@"width"]);
    NSNumber *storedBoundsHeight = NumberValue(bounds[@"height"]);
    LiveCodexAvatarWindow liveWindow = LiveCodexAvatarWindowInfo(CGSizeMake(storedBoundsWidth ? storedBoundsWidth.doubleValue : 0.0,
                                                                            storedBoundsHeight ? storedBoundsHeight.doubleValue : 0.0));
    if (CGRectIsNull(liveWindow.bounds)) {
        liveWindow = LiveCodexAvatarWindowInfo(CGSizeMake(CodexAvatarWindowDefaultWidth,
                                                          CodexAvatarWindowDefaultHeight));
    }
    printf("codex_home=%s\n", CodexHome().UTF8String);
    printf("state_path=%s\n", path.UTF8String);
    printf("has_root=%d has_nested=%d has_bounds=%d has_mascot=%d placement=%s mascot_top=%.1f dy=%.1f\n",
           root ? 1 : 0,
           nested ? 1 : 0,
           bounds ? 1 : 0,
           mascot ? 1 : 0,
           placement.UTF8String,
           top ? top.doubleValue : -1.0,
           RickAutoAlignDY());
    printf("live_window_null=%d x=%.1f y=%.1f w=%.1f h=%.1f expected_w=%.1f expected_h=%.1f\n",
           CGRectIsNull(liveWindow.bounds) ? 1 : 0,
           CGRectIsNull(liveWindow.bounds) ? -1.0 : CGRectGetMinX(liveWindow.bounds),
           CGRectIsNull(liveWindow.bounds) ? -1.0 : CGRectGetMinY(liveWindow.bounds),
           CGRectIsNull(liveWindow.bounds) ? -1.0 : CGRectGetWidth(liveWindow.bounds),
           CGRectIsNull(liveWindow.bounds) ? -1.0 : CGRectGetHeight(liveWindow.bounds),
           storedBoundsWidth ? storedBoundsWidth.doubleValue : -1.0,
           storedBoundsHeight ? storedBoundsHeight.doubleValue : -1.0);
}

static int RunUsageParserSelfTest(void) {
    NSDictionary *legacy = @{
        @"rate_limit": @{
            @"primary_window": @{
                @"used_percent": @37,
                @"limit_window_seconds": @18000,
                @"reset_after_seconds": @900
            },
            @"secondary_window": @{
                @"used_percent": @42,
                @"limit_window_seconds": @604800,
                @"reset_after_seconds": @345600
            }
        }
    };
    UsageState *legacyState = SafeUsageFromWindows(legacy, YES);
    BOOL legacyPass = legacyState &&
        fabs(legacyState.shortRemaining - 63.0) < 0.01 &&
        fabs(legacyState.weeklyRemaining - 58.0) < 0.01 &&
        fabs(legacyState.shortResetAfterSeconds - 900.0) < 0.01 &&
        fabs(legacyState.weeklyResetAfterSeconds - 345600.0) < 0.01;

    NSDictionary *weeklyOnly = @{
        @"rate_limit": @{
            @"primary_window": @{
                @"used_percent": @16,
                @"limit_window_seconds": @604800,
                @"reset_after_seconds": @432000
            }
        }
    };
    UsageState *weeklyOnlyState = SafeUsageFromWindows(weeklyOnly, YES);
    BOOL weeklyOnlyPass = weeklyOnlyState &&
        fabs(weeklyOnlyState.shortRemaining - 100.0) < 0.01 &&
        fabs(weeklyOnlyState.weeklyRemaining - 84.0) < 0.01 &&
        fabs(weeklyOnlyState.shortResetAfterSeconds - 18000.0) < 0.01 &&
        fabs(weeklyOnlyState.weeklyResetAfterSeconds - 432000.0) < 0.01;

    NSDictionary *sessionWeeklyOnly = @{
        @"rate_limits": @{
            @"primary": @{
                @"used_percent": @25,
                @"window_minutes": @10080,
                @"reset_after_seconds": @259200
            }
        }
    };
    UsageState *sessionState = SafeUsageFromWindows(sessionWeeklyOnly, NO);
    BOOL sessionPass = sessionState &&
        fabs(sessionState.shortRemaining - 100.0) < 0.01 &&
        fabs(sessionState.weeklyRemaining - 75.0) < 0.01;

    NSDictionary *shortOnly = @{
        @"rate_limit": @{
            @"primary_window": @{
                @"used_percent": @40,
                @"limit_window_seconds": @18000,
                @"reset_after_seconds": @600
            }
        }
    };
    BOOL rejectsMissingWeekly = SafeUsageFromWindows(shortOnly, YES) == nil;

    if (!legacyPass || !weeklyOnlyPass || !sessionPass || !rejectsMissingWeekly) {
        fprintf(stderr,
                "USAGE PARSER SELF-TEST FAIL legacy=%d weekly_only=%d session=%d missing_weekly=%d\n",
                legacyPass,
                weeklyOnlyPass,
                sessionPass,
                rejectsMissingWeekly);
        return 1;
    }
    printf("USAGE PARSER SELF-TEST PASS\n");
    return 0;
}

static int RunAlignmentContractSelfTest(void) {
    NSDictionary *legacyState = @{
        @"electron-avatar-overlay-bounds": @{
            @"x": @100,
            @"y": @200,
            @"anchor": @{@"x": @348, @"y": @298, @"width": @80, @"height": @87},
            @"placement": @"bottom-end"
        }
    };
    NSDictionary *legacyBounds = ResolvedStoredAvatarBounds(legacyState);
    BOOL legacyPass = [NumberValue(DictionaryValue(legacyBounds[@"anchor"])[@"x"]) doubleValue] == 348.0;

    CGRect modernWindow = CGRectMake(1369.0, 228.0, 408.0, 400.0);
    CGRect modernMascot = ChatGPTMascotFrameForLiveBounds(modernWindow, @1525.0);
    CGRect movedModernWindow = CGRectMake(1404.0, 305.0, 408.0, 400.0);
    CGRect movedModernMascot = ChatGPTMascotFrameForLiveBounds(movedModernWindow, @1648.0);
    BOOL modernProfilePass = IsChatGPTAvatarWindowBounds(modernWindow) &&
        fabs(CGRectGetMidX(modernMascot) - 1582.0) < 0.01 &&
        fabs(CGRectGetMidY(modernMascot) - 289.0) < 0.01 &&
        fabs(CGRectGetMidX(movedModernMascot) - 1705.0) < 0.01 &&
        fabs(CGRectGetMidY(movedModernMascot) - 366.0) < 0.01 &&
        fabs(CGRectGetWidth(modernMascot) - 80.0) < 0.01 &&
        fabs(CGRectGetHeight(modernMascot) - 87.0) < 0.01;

    NSDictionary *resolutionState = @{
        @"electron-avatar-overlay-bounds": @{
            @"x": @1647,
            @"y": @231,
            @"displayBounds": @{@"width": @1512, @"height": @982},
            @"byResolution": @{
                @"1512x982": @{
                    @"x": @1153,
                    @"y": @97,
                    @"anchor": @{@"x": @1401, @"y": @322, @"width": @80, @"height": @87},
                    @"placement": @"top-end"
                }
            }
        }
    };
    NSDictionary *resolutionBounds = ResolvedStoredAvatarBounds(resolutionState);
    BOOL resolutionPass = [NumberValue(DictionaryValue(resolutionBounds[@"anchor"])[@"x"]) doubleValue] == 1401.0;

    NSDictionary *incompleteState = @{
        @"electron-avatar-overlay-bounds": @{
            @"x": @1647,
            @"y": @231,
            @"displayBounds": @{@"width": @1800, @"height": @1169},
            @"byResolution": @{
                @"1800x1169": @{@"x": @1647, @"y": @231, @"placement": @"bottom-end"}
            }
        }
    };
    NSDictionary *incompleteBounds = ResolvedStoredAvatarBounds(incompleteState);
    BOOL incompletePass = [NumberValue(incompleteBounds[@"x"]) doubleValue] == 1647.0 &&
        !StoredBoundsHasAvatarGeometry(incompleteBounds);

    BOOL ownerPass = IsCodexAvatarOwner(@"Codex") &&
        IsCodexAvatarOwner(@"ChatGPT") &&
        !IsCodexAvatarOwner(@"Codex Pet Limit Rings");

    if (!legacyPass || !resolutionPass || !incompletePass || !ownerPass || !modernProfilePass) {
        fprintf(stderr,
                "ALIGNMENT CONTRACT SELF-TEST FAIL legacy=%d resolution=%d incomplete=%d owner=%d modern=%d\n",
                legacyPass,
                resolutionPass,
                incompletePass,
                ownerPass,
                modernProfilePass);
        return 1;
    }
    printf("ALIGNMENT CONTRACT SELF-TEST PASS\n");
    return 0;
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
        if ([args containsObject:@"--self-test-align"]) {
            return RunAlignmentContractSelfTest();
        }
        if ([args containsObject:@"--self-test-usage"]) {
            return RunUsageParserSelfTest();
        }
        if ([args containsObject:@"--print-align"]) {
            PrintAlignmentDebug();
            return 0;
        }
        if ([args containsObject:@"--print-usage"]) {
            UsageState *state = ReadUsage() ?: EmptyUsageState();
            printf("source=%s 5h_remaining=%.0f 5h_reset=%s weekly_remaining=%.0f weekly_reset=%s plan=%s\n",
                   state.source.UTF8String,
                   state.shortRemaining,
                   FormatResetDuration(state.shortResetAfterSeconds).UTF8String,
                   state.weeklyRemaining,
                   FormatResetDuration(state.weeklyResetAfterSeconds).UTF8String,
                   state.planType.UTF8String);
            return 0;
        }
        NSUInteger previewIndex = [args indexOfObject:@"--preview"];
        if (previewIndex != NSNotFound && previewIndex + 1 < args.count) {
            CGFloat size = 226;
            NSUInteger sizeIndex = [args indexOfObject:@"--size"];
            if (sizeIndex != NSNotFound && sizeIndex + 1 < args.count) {
                size = args[sizeIndex + 1].doubleValue;
            }
            return RenderPreview(args[previewIndex + 1], size) ? 0 : 1;
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        RingApp *rings = [RingApp new];
        [rings run];
        [app run];
    }
    return 0;
}
