#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <signal.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <unistd.h>

typedef int32_t (*ResolvePSNFn)(pid_t, void *);
typedef int32_t (*ResolvePIDFn)(const void *, pid_t *);
typedef int32_t (*PostRecordFn)(const void *, const void *);
typedef void (*PostToPidFn)(pid_t, CGEventRef);
typedef void (*SetWindowLocFn)(CGEventRef, CGPoint);

static ResolvePSNFn gResolvePSN = NULL;
static ResolvePIDFn gResolvePID = NULL;
static PostRecordFn gPostRecord = NULL;
static PostToPidFn gPostToPid = NULL;
static SetWindowLocFn gSetWindowLoc = NULL;

static void initSkyLight(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        void *app = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY);
        if (sky) {
            gPostToPid = (PostToPidFn)dlsym(sky, "SLEventPostToPid");
            gPostRecord = (PostRecordFn)dlsym(sky, "SLPSPostEventRecordTo");
            gSetWindowLoc = (SetWindowLocFn)dlsym(sky, "SLEventSetWindowLocation");
            if (!gSetWindowLoc) gSetWindowLoc = (SetWindowLocFn)dlsym(sky, "CGEventSetWindowLocation");
        }
        if (app) {
            gResolvePSN = (ResolvePSNFn)dlsym(app, "GetProcessForPID");
            gResolvePID = (ResolvePIDFn)dlsym(app, "GetProcessPID");
        }
    });
}

static void postEventToPid(CGEventRef ev, pid_t pid) {
    initSkyLight();
    if (gPostToPid) {
        gPostToPid(pid, ev);
    } else {
        CGEventPostToPid(pid, ev);
    }
}

static BOOL activateWindowTargetOnly(pid_t pid, CGWindowID windowID) {
    initSkyLight();
    if (!gResolvePSN || !gResolvePID || !gPostRecord) return NO;
    uint32_t psn[2] = {0, 0};
    pid_t revPid = 0;
    if (gResolvePSN(pid, psn) != 0) return NO;
    if (gResolvePID(psn, &revPid) != 0 || revPid != pid) return NO;

    uint8_t record[0xF8];
    memset(record, 0, sizeof(record));
    record[0x04] = 0xF8;
    record[0x08] = 0x0D;
    record[0x8A] = 0x01;
    for (int i = 0; i < 4; i++) {
        record[0x3C + i] = (uint8_t)((windowID >> (i * 8)) & 0xFF);
    }
    return gPostRecord(psn, record) == 0;
}

static BOOL isProcessAlive(pid_t pid) {
    return pid > 0 && (kill(pid, 0) == 0 || errno == EPERM);
}

static pid_t frontmostPid(void) {
    NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
    return app ? app.processIdentifier : 0;
}

static BOOL isStageManagerEnabled(void) {
    CFPropertyListRef val = CFPreferencesCopyAppValue(CFSTR("GloballyEnabled"), CFSTR("com.apple.WindowManager"));
    if (!val) return NO;
    BOOL enabled = NO;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        enabled = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
    } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        int n = 0;
        CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n);
        enabled = (n != 0);
    }
    CFRelease(val);
    return enabled;
}

static BOOL intersectsAnyDisplay(CGRect rect) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess || count == 0) {
        return YES;
    }
    for (uint32_t i = 0; i < count; i++) {
        if (CGRectIntersectsRect(CGDisplayBounds(displays[i]), rect)) {
            return YES;
        }
    }
    return NO;
}

static BOOL getWindowInfo(pid_t pid, CGWindowID windowID, CGRect *outBounds, BOOL *outOnScreen) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, windowID);
    if (!list) return NO;
    BOOL found = NO;
    if (CFArrayGetCount(list) > 0) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, 0);
        NSNumber *owner = info[(NSString *)kCGWindowOwnerPID];
        NSDictionary *bdict = info[(NSString *)kCGWindowBounds];
        if (owner && [owner intValue] == pid && bdict) {
            found = CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, outBounds);
            if (outOnScreen) {
                NSNumber *on = info[(NSString *)kCGWindowIsOnscreen];
                *outOnScreen = (on && [on boolValue]) ? YES : NO;
            }
        }
    }
    CFRelease(list);
    return found;
}

static NSDictionary *checkWindowVisibility(pid_t pid, CGWindowID windowID) {
    if (windowID > 0) {
        CGRect bounds = CGRectZero;
        BOOL onScreen = NO;
        if (!getWindowInfo(pid, windowID, &bounds, &onScreen)) {
            return @{@"ok": @NO, @"error": @"window_not_found"};
        }
        BOOL onDisplay = intersectsAnyDisplay(bounds);
        if (bounds.size.width < 50 || bounds.size.height < 50 || !onScreen || !onDisplay) {
            return @{
                @"ok": @NO,
                @"error": @"window_shelved",
                @"pid": @(pid),
                @"windowId": @(windowID),
                @"onScreen": @(onScreen),
                @"stageManager": @(isStageManagerEnabled()),
                @"bounds": @{
                    @"x": @(bounds.origin.x),
                    @"y": @(bounds.origin.y),
                    @"width": @(bounds.size.width),
                    @"height": @(bounds.size.height),
                },
                @"reason": @"Target window is off-stage or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
            };
        }
        return nil;
    }

    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return nil;
    int normalCount = 0;
    int onScreenCount = 0;
    for (NSDictionary *info in (__bridge NSArray *)list) {
        NSNumber *owner = info[(NSString *)kCGWindowOwnerPID];
        NSNumber *layer = info[(NSString *)kCGWindowLayer];
        NSDictionary *bdict = info[(NSString *)kCGWindowBounds];
        if (!owner || [owner intValue] != pid || !layer || [layer intValue] != 0 || !bdict) continue;
        CGRect b = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &b)) continue;
        if (b.size.width < 50 || b.size.height < 50) continue;
        normalCount += 1;
        NSNumber *on = info[(NSString *)kCGWindowIsOnscreen];
        if (on && [on boolValue] && intersectsAnyDisplay(b)) {
            onScreenCount += 1;
        }
    }
    CFRelease(list);
    if (normalCount > 0 && onScreenCount == 0) {
        return @{
            @"ok": @NO,
            @"error": @"window_shelved",
            @"pid": @(pid),
            @"onScreen": @NO,
            @"stageManager": @(isStageManagerEnabled()),
            @"reason": @"All windows for target process are off-stage or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
        };
    }
    return nil;
}

static BOOL gDryRun = NO;

static BOOL hasEventPermission(void) {
    return gDryRun || AXIsProcessTrusted() || CGPreflightPostEventAccess();
}

static void postKeyStroke(pid_t pid, CGKeyCode code, CGEventFlags flags, useconds_t delayUs) {
    if (gDryRun) return;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, code, true);
    if (down) {
        CGEventSetFlags(down, flags);
        postEventToPid(down, pid);
        CFRelease(down);
    }
    if (delayUs > 0) usleep(delayUs);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, code, false);
    if (up) {
        CGEventSetFlags(up, flags);
        postEventToPid(up, pid);
        CFRelease(up);
    }
}

static void postUnicodeChunk(pid_t pid, const UniChar *units, NSUInteger count) {
    if (count == 0 || gDryRun) return;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, 0, true);
    if (down) {
        CGEventKeyboardSetUnicodeString(down, count, units);
        postEventToPid(down, pid);
        CFRelease(down);
    }
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, 0, false);
    if (up) {
        CGEventKeyboardSetUnicodeString(up, count, units);
        postEventToPid(up, pid);
        CFRelease(up);
    }
}

static NSDictionary<NSString *, NSNumber *> *keyCodeMap(void) {
    static NSDictionary<NSString *, NSNumber *> *map = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"a": @(kVK_ANSI_A), @"b": @(kVK_ANSI_B), @"c": @(kVK_ANSI_C), @"d": @(kVK_ANSI_D),
            @"e": @(kVK_ANSI_E), @"f": @(kVK_ANSI_F), @"g": @(kVK_ANSI_G), @"h": @(kVK_ANSI_H),
            @"i": @(kVK_ANSI_I), @"j": @(kVK_ANSI_J), @"k": @(kVK_ANSI_K), @"l": @(kVK_ANSI_L),
            @"m": @(kVK_ANSI_M), @"n": @(kVK_ANSI_N), @"o": @(kVK_ANSI_O), @"p": @(kVK_ANSI_P),
            @"q": @(kVK_ANSI_Q), @"r": @(kVK_ANSI_R), @"s": @(kVK_ANSI_S), @"t": @(kVK_ANSI_T),
            @"u": @(kVK_ANSI_U), @"v": @(kVK_ANSI_V), @"w": @(kVK_ANSI_W), @"x": @(kVK_ANSI_X),
            @"y": @(kVK_ANSI_Y), @"z": @(kVK_ANSI_Z),
            @"0": @(kVK_ANSI_0), @"1": @(kVK_ANSI_1), @"2": @(kVK_ANSI_2), @"3": @(kVK_ANSI_3),
            @"4": @(kVK_ANSI_4), @"5": @(kVK_ANSI_5), @"6": @(kVK_ANSI_6), @"7": @(kVK_ANSI_7),
            @"8": @(kVK_ANSI_8), @"9": @(kVK_ANSI_9),
            @"return": @(kVK_Return), @"enter": @(kVK_Return),
            @"tab": @(kVK_Tab), @"space": @(kVK_Space),
            @"delete": @(kVK_Delete), @"backspace": @(kVK_Delete),
            @"forwarddelete": @(kVK_ForwardDelete),
            @"escape": @(kVK_Escape), @"esc": @(kVK_Escape),
            @"left": @(kVK_LeftArrow), @"right": @(kVK_RightArrow),
            @"up": @(kVK_UpArrow), @"down": @(kVK_DownArrow),
            @"home": @(kVK_Home), @"end": @(kVK_End),
            @"pageup": @(kVK_PageUp), @"pagedown": @(kVK_PageDown),
        };
    });
    return map;
}

@interface LanesHelperEngine : NSObject
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *axEnabledPids;
@end

@implementation LanesHelperEngine
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _axEnabledPids = [[NSMutableSet alloc] init];
    }
    return self;
}

- (NSDictionary *)handleRequest:(NSDictionary *)req {
    NSString *op = [req[@"op"] isKindOfClass:[NSString class]] ? req[@"op"] : nil;
    if (!op) return @{@"ok": @NO, @"error": @"missing op"};

    if ([op isEqualToString:@"status"]) {
        [self.lock lock];
        NSArray *cached = [[self.axEnabledPids allObjects] sortedArrayUsingSelector:@selector(compare:)];
        [self.lock unlock];
        return @{
            @"ok": @YES,
            @"trusted": @(AXIsProcessTrusted() ? YES : NO),
            @"postEvent": @(CGPreflightPostEventAccess() ? YES : NO),
            @"pid": @(getpid()),
            @"cachedPids": cached,
        };
    }

    if ([op isEqualToString:@"enable-ax"]) {
        NSNumber *pidNum = req[@"pid"];
        if (![pidNum isKindOfClass:[NSNumber class]] || [pidNum intValue] <= 0) {
            return @{@"ok": @NO, @"error": @"invalid pid"};
        }
        pid_t pid = (pid_t)[pidNum intValue];
        if (!AXIsProcessTrusted()) return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        if (!isProcessAlive(pid)) {
            [self.lock lock];
            [self.axEnabledPids removeObject:@(pid)];
            [self.lock unlock];
            return @{@"ok": @NO, @"error": @"process_not_running"};
        }
        [self.lock lock];
        BOOL already = [self.axEnabledPids containsObject:@(pid)];
        [self.lock unlock];
        if (already) return @{@"ok": @YES, @"cached": @YES, @"pid": @(pid)};

        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(app, 0.25f);
        AXError e1 = AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
        AXError e2 = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        CFRelease(app);

        [self.lock lock];
        [self.axEnabledPids addObject:@(pid)];
        [self.lock unlock];
        return @{
            @"ok": @YES,
            @"cached": @NO,
            @"pid": @(pid),
            @"manualError": @(e1),
            @"enhancedError": @(e2),
        };
    }

    if ([op isEqualToString:@"click"]) {
        NSNumber *pidNum = req[@"pid"];
        NSNumber *widNum = req[@"windowId"];
        NSNumber *xNum = req[@"x"];
        NSNumber *yNum = req[@"y"];
        if (![pidNum isKindOfClass:[NSNumber class]] || ![widNum isKindOfClass:[NSNumber class]] ||
            ![xNum isKindOfClass:[NSNumber class]] || ![yNum isKindOfClass:[NSNumber class]]) {
            return @{@"ok": @NO, @"error": @"click requires pid, windowId, x, y"};
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
        pid_t pid = (pid_t)[pidNum intValue];
        CGWindowID wid = (CGWindowID)[widNum unsignedIntValue];
        if (!isProcessAlive(pid)) return @{@"ok": @NO, @"error": @"process_not_running"};
        NSDictionary *visErr = checkWindowVisibility(pid, wid);
        if (visErr) return visErr;
        CGRect bounds = CGRectZero;
        if (!getWindowInfo(pid, wid, &bounds, NULL)) return @{@"ok": @NO, @"error": @"window_not_found"};

        NSString *button = [req[@"button"] isKindOfClass:[NSString class]] ? [req[@"button"] lowercaseString] : @"left";
        int count = [req[@"count"] isKindOfClass:[NSNumber class]] ? [req[@"count"] intValue] : 1;
        if (count < 1) count = 1;
        if (count > 3) count = 3;

        CGEventType downType = kCGEventLeftMouseDown, upType = kCGEventLeftMouseUp;
        CGMouseButton cgBtn = kCGMouseButtonLeft;
        int64_t btnNum = 0;
        if ([button isEqualToString:@"right"]) {
            downType = kCGEventRightMouseDown; upType = kCGEventRightMouseUp; cgBtn = kCGMouseButtonRight; btnNum = 1;
        } else if ([button isEqualToString:@"middle"]) {
            downType = kCGEventOtherMouseDown; upType = kCGEventOtherMouseUp; cgBtn = kCGMouseButtonCenter; btnNum = 2;
        }

        pid_t beforeFront = frontmostPid();
        CGPoint pt = CGPointMake([xNum doubleValue], [yNum doubleValue]);
        CGPoint winPt = CGPointMake(pt.x - bounds.origin.x, pt.y - bounds.origin.y);
        BOOL targetFocused = activateWindowTargetOnly(pid, wid);
        usleep(12000);

        void (^stampAndPost)(CGEventType, int64_t) = ^(CGEventType type, int64_t clickState) {
            CGEventRef ev = CGEventCreateMouseEvent(NULL, type, pt, cgBtn);
            if (!ev) return;
            CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, btnNum);
            CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clickState);
            CGEventSetIntegerValueField(ev, (CGEventField)91, (int64_t)wid);
            initSkyLight();
            if (gSetWindowLoc) gSetWindowLoc(ev, winPt);
            postEventToPid(ev, pid);
            CFRelease(ev);
        };

        stampAndPost(kCGEventMouseMoved, 0);
        usleep(10000);
        for (int i = 1; i <= count; i++) {
            stampAndPost(downType, i);
            usleep(12000);
            stampAndPost(upType, i);
            if (i < count) usleep(25000);
        }
        pid_t afterFront = frontmostPid();
        BOOL activated = (afterFront == pid && beforeFront != pid);
        BOOL frontmostUnchanged = (afterFront == beforeFront);
        return @{
            @"ok": @YES,
            @"pid": @(pid),
            @"windowId": @(wid),
            @"activated": @(activated),
            @"frontmostUnchanged": @(frontmostUnchanged),
            @"targetFocused": @(targetFocused),
            @"count": @(count),
        };
    }

    if ([op isEqualToString:@"type"]) {
        NSNumber *pidNum = req[@"pid"];
        NSString *text = [req[@"text"] isKindOfClass:[NSString class]] ? req[@"text"] : nil;
        if (![pidNum isKindOfClass:[NSNumber class]] || !text) {
            return @{@"ok": @NO, @"error": @"type requires pid and text"};
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
        pid_t pid = (pid_t)[pidNum intValue];
        if (!isProcessAlive(pid)) return @{@"ok": @NO, @"error": @"process_not_running"};
        NSNumber *widNum = req[@"windowId"];
        CGWindowID wid = ([widNum isKindOfClass:[NSNumber class]] && [widNum unsignedIntValue] > 0)
            ? (CGWindowID)[widNum unsignedIntValue]
            : 0;
        NSDictionary *visErr = checkWindowVisibility(pid, wid);
        if (visErr) return visErr;

        NSUInteger len = [text length];
        NSUInteger totalChars = 0;
        for (NSUInteger i = 0; i < len; ) {
            NSRange r = [text rangeOfComposedCharacterSequenceAtIndex:i];
            totalChars += 1;
            i += r.length;
        }

        NSString *prefMethod = [req[@"method"] isKindOfClass:[NSString class]] ? [req[@"method"] lowercaseString] : nil;
        if (![prefMethod isEqualToString:@"cgevent"] && AXIsProcessTrusted()) {
            [self handleRequest:@{@"op": @"enable-ax", @"pid": @(pid)}];
            AXUIElementRef app = AXUIElementCreateApplication(pid);
            AXUIElementSetMessagingTimeout(app, 0.25f);
            CFTypeRef focusedRef = NULL;
            if (AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &focusedRef) == kAXErrorSuccess &&
                focusedRef && CFGetTypeID(focusedRef) == AXUIElementGetTypeID()) {
                AXUIElementRef focused = (AXUIElementRef)focusedRef;
                AXUIElementSetMessagingTimeout(focused, 0.25f);

                CFTypeRef roleRef = NULL;
                NSString *role = @"";
                if (AXUIElementCopyAttributeValue(focused, kAXRoleAttribute, &roleRef) == kAXErrorSuccess && roleRef) {
                    if (CFGetTypeID(roleRef) == CFStringGetTypeID()) {
                        role = (__bridge NSString *)roleRef;
                    }
                    CFRelease(roleRef);
                }
                NSSet *textRoles = [NSSet setWithObjects:@"AXTextArea", @"AXTextField", @"AXComboBox", @"AXSearchField", @"AXWebArea", nil];
                NSSet *strictRoles = [NSSet setWithObjects:@"AXTextArea", @"AXTextField", @"AXComboBox", @"AXSearchField", nil];

                Boolean selSettable = false;
                if (AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute, &selSettable) == kAXErrorSuccess &&
                    selSettable && (role.length == 0 || [textRoles containsObject:role])) {
                    if (AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute, (__bridge CFStringRef)text) == kAXErrorSuccess) {
                        CFRelease(focusedRef);
                        CFRelease(app);
                        return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_selected_text"};
                    }
                }

                Boolean valSettable = false;
                if ([strictRoles containsObject:role] &&
                    AXUIElementIsAttributeSettable(focused, kAXValueAttribute, &valSettable) == kAXErrorSuccess &&
                    valSettable) {
                    CFTypeRef curRef = NULL;
                    NSString *curStr = @"";
                    if (AXUIElementCopyAttributeValue(focused, kAXValueAttribute, &curRef) == kAXErrorSuccess && curRef) {
                        if (CFGetTypeID(curRef) == CFStringGetTypeID()) {
                            curStr = [(__bridge NSString *)curRef copy];
                        }
                        CFRelease(curRef);
                    }
                    CFTypeRef rangeRef = NULL;
                    CFRange selRange = CFRangeMake(0, 0);
                    BOOL hasRange = NO;
                    if (AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute, &rangeRef) == kAXErrorSuccess && rangeRef) {
                        if (CFGetTypeID(rangeRef) == AXValueGetTypeID() &&
                            AXValueGetType((AXValueRef)rangeRef) == kAXValueCFRangeType &&
                            AXValueGetValue((AXValueRef)rangeRef, kAXValueCFRangeType, &selRange)) {
                            hasRange = YES;
                        }
                        CFRelease(rangeRef);
                    }
                    if (hasRange && selRange.location >= 0 && selRange.length >= 0 &&
                        (NSUInteger)(selRange.location + selRange.length) <= curStr.length) {
                        NSString *updated = [curStr stringByReplacingCharactersInRange:NSMakeRange((NSUInteger)selRange.location, (NSUInteger)selRange.length)
                                                                            withString:text];
                        if (AXUIElementSetAttributeValue(focused, kAXValueAttribute, (__bridge CFStringRef)updated) == kAXErrorSuccess) {
                            CFRange newSel = CFRangeMake(selRange.location + (CFIndex)text.length, 0);
                            AXValueRef axRange = AXValueCreate(kAXValueCFRangeType, &newSel);
                            if (axRange) {
                                AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute, axRange);
                                CFRelease(axRange);
                            }
                            CFRelease(focusedRef);
                            CFRelease(app);
                            return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_value"};
                        }
                    } else if (curStr.length == 0) {
                        if (AXUIElementSetAttributeValue(focused, kAXValueAttribute, (__bridge CFStringRef)text) == kAXErrorSuccess) {
                            CFRelease(focusedRef);
                            CFRelease(app);
                            return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_value"};
                        }
                    }
                }
                CFRelease(focusedRef);
            } else if (focusedRef) {
                CFRelease(focusedRef);
            }
            CFRelease(app);
        }

        if (wid > 0) {
            activateWindowTargetOnly(pid, wid);
            usleep(10000);
        }

        // Chunk into <= 20 UTF-16 code units per CGEvent with zero per-character delay.
        UniChar chunk[20];
        NSUInteger chunkLen = 0;
        for (NSUInteger i = 0; i < len; ) {
            NSRange r = [text rangeOfComposedCharacterSequenceAtIndex:i];
            NSString *sub = [text substringWithRange:r];
            if ([sub isEqualToString:@"\n"] || [sub isEqualToString:@"\r"]) {
                if (chunkLen > 0) { postUnicodeChunk(pid, chunk, chunkLen); chunkLen = 0; }
                postKeyStroke(pid, kVK_Return, 0, 0);
            } else if ([sub isEqualToString:@"\t"]) {
                if (chunkLen > 0) { postUnicodeChunk(pid, chunk, chunkLen); chunkLen = 0; }
                postKeyStroke(pid, kVK_Tab, 0, 0);
            } else {
                NSUInteger ulen = [sub length];
                if (chunkLen > 0 && chunkLen + ulen > 20) {
                    postUnicodeChunk(pid, chunk, chunkLen);
                    chunkLen = 0;
                }
                if (ulen <= 20) {
                    [sub getCharacters:(chunk + chunkLen) range:NSMakeRange(0, ulen)];
                    chunkLen += ulen;
                    if (chunkLen == 20) {
                        postUnicodeChunk(pid, chunk, chunkLen);
                        chunkLen = 0;
                    }
                } else {
                    UniChar *big = (UniChar *)malloc(ulen * sizeof(UniChar));
                    [sub getCharacters:big range:NSMakeRange(0, ulen)];
                    NSUInteger idx = 0;
                    while (idx < ulen) {
                        NSUInteger take = (ulen - idx > 20) ? 20 : (ulen - idx);
                        if (take > 1 && big[idx + take - 1] >= 0xD800 && big[idx + take - 1] <= 0xDBFF) {
                            take -= 1;
                        }
                        postUnicodeChunk(pid, big + idx, take);
                        idx += take;
                    }
                    free(big);
                }
            }
            i += r.length;
        }
        if (chunkLen > 0) {
            postUnicodeChunk(pid, chunk, chunkLen);
        }
        return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"cgevent_chunked"};
    }

    if ([op isEqualToString:@"key"]) {
        NSNumber *pidNum = req[@"pid"];
        NSString *chord = [req[@"chord"] isKindOfClass:[NSString class]] ? req[@"chord"] : nil;
        if (![pidNum isKindOfClass:[NSNumber class]] || !chord.length) {
            return @{@"ok": @NO, @"error": @"key requires pid and chord"};
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
        pid_t pid = (pid_t)[pidNum intValue];
        if (!isProcessAlive(pid)) return @{@"ok": @NO, @"error": @"process_not_running"};
        NSArray<NSString *> *rawParts = [chord componentsSeparatedByString:@"+"];
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *p in rawParts) {
            NSString *t = [[p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
            if (t.length) [parts addObject:t];
        }
        if (!parts.count) return @{@"ok": @NO, @"error": @"empty chord"};
        NSNumber *keyNum = keyCodeMap()[parts.lastObject];
        if (!keyNum) return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"unknown key chord: %@", chord]};

        CGEventFlags flags = 0;
        NSMutableArray<NSNumber *> *modCodes = [NSMutableArray array];
        NSMutableArray<NSNumber *> *modFlags = [NSMutableArray array];
        for (NSUInteger i = 0; i + 1 < parts.count; i++) {
            NSString *m = parts[i];
            if ([m isEqualToString:@"cmd"] || [m isEqualToString:@"command"] || [m isEqualToString:@"meta"] || [m isEqualToString:@"super"]) {
                flags |= kCGEventFlagMaskCommand;
                [modCodes addObject:@(kVK_Command)]; [modFlags addObject:@(kCGEventFlagMaskCommand)];
            } else if ([m isEqualToString:@"shift"]) {
                flags |= kCGEventFlagMaskShift;
                [modCodes addObject:@(kVK_Shift)]; [modFlags addObject:@(kCGEventFlagMaskShift)];
            } else if ([m isEqualToString:@"alt"] || [m isEqualToString:@"opt"] || [m isEqualToString:@"option"]) {
                flags |= kCGEventFlagMaskAlternate;
                [modCodes addObject:@(kVK_Option)]; [modFlags addObject:@(kCGEventFlagMaskAlternate)];
            } else if ([m isEqualToString:@"ctrl"] || [m isEqualToString:@"control"]) {
                flags |= kCGEventFlagMaskControl;
                [modCodes addObject:@(kVK_Control)]; [modFlags addObject:@(kCGEventFlagMaskControl)];
            } else {
                return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"unknown modifier: %@", m]};
            }
        }
        NSNumber *widNum = req[@"windowId"];
        CGWindowID wid = ([widNum isKindOfClass:[NSNumber class]] && [widNum unsignedIntValue] > 0)
            ? (CGWindowID)[widNum unsignedIntValue]
            : 0;
        NSDictionary *visErr = checkWindowVisibility(pid, wid);
        if (visErr) return visErr;
        if (wid > 0) {
            activateWindowTargetOnly(pid, wid);
            usleep(12000);
        }
        CGEventFlags active = 0;
        for (NSUInteger i = 0; i < modCodes.count; i++) {
            active |= (CGEventFlags)[modFlags[i] unsignedLongLongValue];
            CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)[modCodes[i] unsignedShortValue], true);
            if (ev) { CGEventSetFlags(ev, active); postEventToPid(ev, pid); CFRelease(ev); }
        }
        postKeyStroke(pid, (CGKeyCode)[keyNum unsignedShortValue], flags, 2000);
        for (NSInteger i = (NSInteger)modCodes.count - 1; i >= 0; i--) {
            active &= ~(CGEventFlags)[modFlags[i] unsignedLongLongValue];
            CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)[modCodes[i] unsignedShortValue], false);
            if (ev) { CGEventSetFlags(ev, active); postEventToPid(ev, pid); CFRelease(ev); }
        }
        return @{@"ok": @YES, @"pid": @(pid), @"chord": chord};
    }

    return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"unknown op: %@", op]};
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyProhibited];

        NSDictionary *env = [[NSProcessInfo processInfo] environment];
        gDryRun = [env[@"MCL_HELPER_TEST_DRY_RUN"] isEqualToString:@"1"];
        if (![env[@"MCL_HELPER_NO_PROMPT"] isEqualToString:@"1"] && !AXIsProcessTrusted()) {
            NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        }
        NSString *configDir = env[@"MCL_CONFIG_DIR"] ?: [NSHomeDirectory() stringByAppendingPathComponent:@".config/mac-control-lanes"];
        NSString *sockPath = env[@"MCL_HELPER_SOCKET"] ?: [configDir stringByAppendingPathComponent:@"helper.sock"];
        NSString *sockDir = [sockPath stringByDeletingLastPathComponent];

        [[NSFileManager defaultManager] createDirectoryAtPath:sockDir
                                  withIntermediateDirectories:YES
                                                   attributes:@{NSFilePosixPermissions: @(0700)}
                                                        error:nil];
        chmod([sockDir fileSystemRepresentation], 0700);
        unlink([sockPath fileSystemRepresentation]);

        int listenFD = socket(AF_UNIX, SOCK_STREAM, 0);
        if (listenFD < 0) return 1;

        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        const char *cpath = [sockPath fileSystemRepresentation];
        if (strlen(cpath) >= sizeof(addr.sun_path)) { close(listenFD); return 1; }
        strncpy(addr.sun_path, cpath, sizeof(addr.sun_path) - 1);

        if (bind(listenFD, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(listenFD); return 1; }
        chmod(cpath, 0600);
        if (listen(listenFD, 16) != 0) { close(listenFD); return 1; }

        LanesHelperEngine *engine = [[LanesHelperEngine alloc] init];
        uid_t myUID = getuid();
        dispatch_queue_t q = dispatch_queue_create("com.mac-control-lanes.helper.socket", DISPATCH_QUEUE_SERIAL);
        dispatch_async(q, ^{
            while (1) {
                int cfd = accept(listenFD, NULL, NULL);
                if (cfd < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                uid_t puid = 0; gid_t pgid = 0;
                if (getpeereid(cfd, &puid, &pgid) != 0 || puid != myUID) {
                    close(cfd);
                    continue;
                }
                @autoreleasepool {
                    NSMutableData *buf = [NSMutableData data];
                    uint8_t chunk[4096];
                    while (buf.length < 131072) {
                        ssize_t n = read(cfd, chunk, sizeof(chunk));
                        if (n <= 0) break;
                        [buf appendBytes:chunk length:(NSUInteger)n];
                        if (memchr(chunk, '\n', (size_t)n)) break;
                    }
                    NSDictionary *req = [NSJSONSerialization JSONObjectWithData:buf options:0 error:nil];
                    NSDictionary *resp = [req isKindOfClass:[NSDictionary class]]
                        ? [engine handleRequest:req]
                        : @{@"ok": @NO, @"error": @"invalid json"};
                    NSData *out = [NSJSONSerialization dataWithJSONObject:resp options:0 error:nil];
                    if (out) {
                        NSMutableData *line = [out mutableCopy];
                        [line appendBytes:"\n" length:1];
                        const uint8_t *p = line.bytes;
                        NSUInteger left = line.length;
                        while (left > 0) {
                            ssize_t w = write(cfd, p, left);
                            if (w <= 0) break;
                            p += w; left -= (NSUInteger)w;
                        }
                    }
                }
                close(cfd);
            }
        });

        [app run];
    }
    return 0;
}
