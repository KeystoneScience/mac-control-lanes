#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <limits.h>
#import <math.h>
#import <poll.h>
#import <signal.h>
#import <stdint.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/time.h>
#import <sys/un.h>
#import <time.h>
#import <unistd.h>

typedef int32_t (*ResolvePSNFn)(pid_t, void *);
typedef int32_t (*ResolvePIDFn)(const void *, pid_t *);
typedef int32_t (*PostRecordFn)(const void *, const void *);
typedef void (*PostToPidFn)(pid_t, CGEventRef);
typedef void (*SetWindowLocFn)(CGEventRef, CGPoint);
typedef AXError (*AXUIElementGetWindowFn)(AXUIElementRef, CGWindowID *);

static ResolvePSNFn gResolvePSN = NULL;
static ResolvePIDFn gResolvePID = NULL;
static PostRecordFn gPostRecord = NULL;
static PostToPidFn gPostToPid = NULL;
static SetWindowLocFn gSetWindowLoc = NULL;
static AXUIElementGetWindowFn gAXGetWindow = NULL;
static BOOL gDryRun = NO;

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
            gAXGetWindow = (AXUIElementGetWindowFn)dlsym(app, "_AXUIElementGetWindow");
        }
        if (!gAXGetWindow) {
            gAXGetWindow = (AXUIElementGetWindowFn)dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
        }
    });
}

static void postEventToPid(CGEventRef ev, pid_t pid) {
    if (gDryRun) return;
    initSkyLight();
    if (gPostToPid) {
        gPostToPid(pid, ev);
    } else {
        CGEventPostToPid(pid, ev);
    }
}

static BOOL activateWindowTargetOnly(pid_t pid, CGWindowID windowID) {
    if (gDryRun) return NO;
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

static CGWindowID axElementWindowID(AXUIElementRef element) {
    initSkyLight();
    if (!gAXGetWindow || !element) return 0;
    CGWindowID wid = 0;
    if (gAXGetWindow(element, &wid) == kAXErrorSuccess && wid > 0) {
        return wid;
    }
    CFTypeRef winRef = NULL;
    if (AXUIElementCopyAttributeValue(element, kAXWindowAttribute, &winRef) == kAXErrorSuccess && winRef) {
        if (CFGetTypeID(winRef) == AXUIElementGetTypeID()) {
            wid = 0;
            if (gAXGetWindow((AXUIElementRef)winRef, &wid) == kAXErrorSuccess && wid > 0) {
                CFRelease(winRef);
                return wid;
            }
        }
        CFRelease(winRef);
    }
    return 0;
}

static BOOL isProcessAlive(pid_t pid) {
    return pid > 0 && (kill(pid, 0) == 0 || errno == EPERM);
}

static BOOL getProcessStartTime(pid_t pid, int64_t *outSec, int64_t *outUsec) {
    if (pid <= 0) return NO;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    struct kinfo_proc kp;
    memset(&kp, 0, sizeof(kp));
    size_t len = sizeof(kp);
    if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len == 0) {
        return NO;
    }
    if (kp.kp_proc.p_pid != pid) return NO;
    if (outSec) *outSec = (int64_t)kp.kp_proc.p_starttime.tv_sec;
    if (outUsec) *outUsec = (int64_t)kp.kp_proc.p_starttime.tv_usec;
    return YES;
}

static BOOL parseStrictInt(id val, BOOL *isUnsigned, int64_t *outSigned, uint64_t *outUnsigned) {
    if (![val isKindOfClass:[NSNumber class]]) return NO;
    if (CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID()) return NO;
    NSNumber *num = (NSNumber *)val;
    if (CFNumberIsFloatType((__bridge CFNumberRef)num)) return NO;
    const char *t = [num objCType];
    if (t && t[0] == 'Q') {
        if (isUnsigned) *isUnsigned = YES;
        if (outUnsigned) *outUnsigned = [num unsignedLongLongValue];
        return YES;
    }
    if (isUnsigned) *isUnsigned = NO;
    if (outSigned) *outSigned = [num longLongValue];
    return YES;
}

static BOOL parsePid(id val, pid_t *outPid) {
    BOOL isU = NO;
    int64_t s = 0;
    uint64_t u = 0;
    if (!parseStrictInt(val, &isU, &s, &u)) return NO;
    if (isU) {
        if (u < 1 || u > (uint64_t)INT32_MAX) return NO;
        *outPid = (pid_t)u;
        return YES;
    }
    if (s < 1 || s > (int64_t)INT32_MAX) return NO;
    *outPid = (pid_t)s;
    return YES;
}

static BOOL parseWindowID(id val, CGWindowID *outWid) {
    BOOL isU = NO;
    int64_t s = 0;
    uint64_t u = 0;
    if (!parseStrictInt(val, &isU, &s, &u)) return NO;
    if (isU) {
        if (u < 1 || u > (uint64_t)UINT32_MAX) return NO;
        *outWid = (CGWindowID)u;
        return YES;
    }
    if (s < 1 || s > (int64_t)UINT32_MAX) return NO;
    *outWid = (CGWindowID)s;
    return YES;
}

static BOOL parseFiniteDouble(id val, double *outVal) {
    if (![val isKindOfClass:[NSNumber class]]) return NO;
    if (CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID()) return NO;
    double d = [(NSNumber *)val doubleValue];
    if (!isfinite(d)) return NO;
    *outVal = d;
    return YES;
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
    if (!list) {
        return @{
            @"ok": @NO,
            @"error": @"window_unknown",
            @"pid": @(pid),
            @"reason": @"Unable to query window inventory for target process.",
        };
    }
    int layer0Count = 0;
    int eligibleCount = 0;
    for (NSDictionary *info in (__bridge NSArray *)list) {
        NSNumber *owner = info[(NSString *)kCGWindowOwnerPID];
        NSNumber *layer = info[(NSString *)kCGWindowLayer];
        NSDictionary *bdict = info[(NSString *)kCGWindowBounds];
        if (!owner || [owner intValue] != pid || !layer || [layer intValue] != 0 || !bdict) continue;
        CGRect b = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)bdict, &b)) continue;
        layer0Count += 1;
        NSNumber *on = info[(NSString *)kCGWindowIsOnscreen];
        if (b.size.width >= 50 && b.size.height >= 50 && on && [on boolValue] && intersectsAnyDisplay(b)) {
            eligibleCount += 1;
        }
    }
    CFRelease(list);
    if (eligibleCount == 0) {
        if (layer0Count > 0) {
            return @{
                @"ok": @NO,
                @"error": @"window_shelved",
                @"pid": @(pid),
                @"onScreen": @NO,
                @"stageManager": @(isStageManagerEnabled()),
                @"reason": @"All windows for target process are thumbnail-sized, off-stage, or shelved (Stage Manager, minimized, or on another Space); background input would be dropped.",
            };
        }
        if (!gDryRun) {
            return @{
                @"ok": @NO,
                @"error": @"window_not_found",
                @"pid": @(pid),
                @"onScreen": @NO,
                @"reason": @"Target process has no eligible on-stage window.",
            };
        }
    }
    return nil;
}

static NSDictionary *sessionState(void) {
    if (gDryRun && [NSProcessInfo.processInfo.environment[@"MCL_HELPER_TEST_FORCE_LOCKED"] isEqual:@"1"]) return @{@"sessionState": @"locked", @"sessionReason": @"macOS session is locked (forced test)"};
    if (gDryRun && [NSProcessInfo.processInfo.environment[@"MCL_HELPER_TEST_FORCE_SESSION_UNKNOWN"] isEqual:@"1"]) return @{@"sessionState": @"unknown", @"sessionReason": @"macOS session state unknown (forced test)"};
    if (gDryRun) return @{@"sessionState": @"active"};
    NSDictionary *dict = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (!dict) return @{@"sessionState": @"unknown", @"sessionReason": @"CGSessionCopyCurrentDictionary returned nil; refusing input outside verified GUI session"};
    NSNumber *locked = dict[@"CGSSessionScreenIsLocked"];
    if (locked && ![locked isKindOfClass:[NSNumber class]]) return @{@"sessionState": @"unknown", @"sessionReason": @"Invalid screen lock state"};
    if (locked.boolValue) return @{@"sessionState": @"locked", @"sessionReason": @"macOS screen is locked"};
    NSNumber *onConsole = dict[(NSString *)kCGSessionOnConsoleKey];
    if (![onConsole isKindOfClass:[NSNumber class]]) return @{@"sessionState": @"unknown", @"sessionReason": @"Invalid console session state"};
    if (!onConsole.boolValue) {
        return @{@"sessionState": @"locked", @"sessionReason": @"GUI session is not on active console"};
    }
    NSNumber *loginDone = dict[(NSString *)kCGSessionLoginDoneKey];
    if (![loginDone isKindOfClass:[NSNumber class]]) return @{@"sessionState": @"unknown", @"sessionReason": @"Invalid GUI session login state"};
    if (!loginDone.boolValue) return @{@"sessionState": @"locked", @"sessionReason": @"GUI session login not complete"};
    return @{@"sessionState": @"active"};
}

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

static NSDictionary *tryAXType(pid_t pid, AXUIElementRef focused, NSString *role, NSString *text, NSUInteger totalChars) {
    NSSet *textRoles = [NSSet setWithObjects:@"AXTextArea", @"AXTextField", @"AXComboBox", @"AXSearchField", @"AXWebArea", nil];
    NSSet *strictRoles = [NSSet setWithObjects:@"AXTextArea", @"AXTextField", @"AXComboBox", @"AXSearchField", nil];

    Boolean selSettable = false;
    if (AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute, &selSettable) == kAXErrorSuccess &&
        selSettable && [textRoles containsObject:role]) {
        AXError setErr = AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute, (__bridge CFStringRef)text);
        if (setErr == kAXErrorSuccess) {
            return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_selected_text"};
        }
        if (setErr == kAXErrorCannotComplete) {
            return @{@"ok": @NO, @"error": @"outcome_unknown", @"reason": @"AXSelectedText write timed out or could not complete"};
        }
    }

    Boolean valSettable = false;
    if ([strictRoles containsObject:role] &&
        AXUIElementIsAttributeSettable(focused, kAXValueAttribute, &valSettable) == kAXErrorSuccess &&
        valSettable) {
        CFTypeRef curRef = NULL;
        NSString *curStr = nil;
        if (AXUIElementCopyAttributeValue(focused, kAXValueAttribute, &curRef) == kAXErrorSuccess && curRef) {
            if (CFGetTypeID(curRef) == CFStringGetTypeID()) {
                curStr = [(__bridge NSString *)curRef copy];
            }
            CFRelease(curRef);
        }
        if (!curStr) return @{@"ok": @NO, @"error": @"ax_field_unverified"};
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
            (NSUInteger)selRange.location <= curStr.length && (NSUInteger)selRange.length <= curStr.length - (NSUInteger)selRange.location) {
            NSString *updated = [curStr stringByReplacingCharactersInRange:NSMakeRange((NSUInteger)selRange.location, (NSUInteger)selRange.length)
                                                                withString:text];
            AXError setErr = AXUIElementSetAttributeValue(focused, kAXValueAttribute, (__bridge CFStringRef)updated);
            if (setErr == kAXErrorSuccess) {
                CFRange newSel = CFRangeMake(selRange.location + (CFIndex)text.length, 0);
                AXValueRef axRange = AXValueCreate(kAXValueCFRangeType, &newSel);
                if (axRange) {
                    AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute, axRange);
                    CFRelease(axRange);
                }
                return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_value"};
            }
            if (setErr == kAXErrorCannotComplete) {
                return @{@"ok": @NO, @"error": @"outcome_unknown", @"reason": @"AXValue splice timed out or could not complete"};
            }
        } else if (curStr.length == 0) {
            AXError setErr = AXUIElementSetAttributeValue(focused, kAXValueAttribute, (__bridge CFStringRef)text);
            if (setErr == kAXErrorSuccess) {
                return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"ax_value"};
            }
            if (setErr == kAXErrorCannotComplete) {
                return @{@"ok": @NO, @"error": @"outcome_unknown", @"reason": @"AXValue write timed out or could not complete"};
            }
        }
    }
    return nil;
}

@interface LanesHelperEngine : NSObject
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *axEnabledPids;
@end

@implementation LanesHelperEngine
- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _axEnabledPids = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (NSDictionary *)enableAXForPid:(pid_t)pid {
    if (!gDryRun && !AXIsProcessTrusted()) {
        return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
    }
    int64_t startSec = 0, startUsec = 0;
    if (!isProcessAlive(pid) || !getProcessStartTime(pid, &startSec, &startUsec)) {
        [self.lock lock];
        [self.axEnabledPids removeObjectForKey:@(pid)];
        [self.lock unlock];
        return @{@"ok": @NO, @"error": @"process_not_running"};
    }
    if (gDryRun) {
        return @{
            @"ok": @YES,
            @"cached": @NO,
            @"dryRun": @YES,
            @"pid": @(pid),
            @"manual": @NO,
            @"enhanced": @NO,
            @"manualError": @(0),
            @"enhancedError": @(0),
        };
    }

    [self.lock lock];
    NSDictionary *cached = self.axEnabledPids[@(pid)];
    [self.lock unlock];
    if (cached &&
        [cached[@"startSec"] longLongValue] == startSec &&
        [cached[@"startUsec"] longLongValue] == startUsec) {
        return @{
            @"ok": @YES,
            @"cached": @YES,
            @"pid": @(pid),
            @"manual": cached[@"manual"] ?: @NO,
            @"enhanced": cached[@"enhanced"] ?: @NO,
        };
    }

    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.25f);
    AXError e1 = AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    AXError e2 = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    CFRelease(app);

    BOOL manualOk = (e1 == kAXErrorSuccess);
    BOOL enhancedOk = (e2 == kAXErrorSuccess);

    if (manualOk || enhancedOk) {
        [self.lock lock];
        self.axEnabledPids[@(pid)] = @{
            @"startSec": @(startSec),
            @"startUsec": @(startUsec),
            @"manual": @(manualOk),
            @"enhanced": @(enhancedOk),
        };
        if (self.axEnabledPids.count > 256) {
            NSMutableArray<NSNumber *> *stale = [NSMutableArray array];
            for (NSNumber *k in self.axEnabledPids) {
                NSDictionary *entry = self.axEnabledPids[k];
                int64_t curSec = 0, curUsec = 0;
                if (!getProcessStartTime((pid_t)[k intValue], &curSec, &curUsec) ||
                    [entry[@"startSec"] longLongValue] != curSec ||
                    [entry[@"startUsec"] longLongValue] != curUsec) {
                    [stale addObject:k];
                }
            }
            [self.axEnabledPids removeObjectsForKeys:stale];
        }
        [self.lock unlock];
        return @{
            @"ok": @YES,
            @"cached": @NO,
            @"pid": @(pid),
            @"manual": @(manualOk),
            @"enhanced": @(enhancedOk),
            @"manualError": @(e1),
            @"enhancedError": @(e2),
        };
    }

    [self.lock lock];
    [self.axEnabledPids removeObjectForKey:@(pid)];
    [self.lock unlock];
    return @{
        @"ok": @NO,
        @"error": @"ax_enable_failed",
        @"pid": @(pid),
        @"manual": @NO,
        @"enhanced": @NO,
        @"manualError": @(e1),
        @"enhancedError": @(e2),
    };
}

- (NSDictionary *)withVerifiedFocus:(pid_t)pid window:(CGWindowID)wid
                             action:(NSDictionary *(^)(AXUIElementRef, NSString *))action {
    if (!AXIsProcessTrusted()) return @{@"ok": @NO, @"error": @"ax_field_unverified"};
    [self enableAXForPid:pid];
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.25f);
    CFTypeRef focusedRef = NULL;
    AXError status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &focusedRef);
    CFRelease(app);
    if (status != kAXErrorSuccess || !focusedRef || CFGetTypeID(focusedRef) != AXUIElementGetTypeID()) {
        if (focusedRef) CFRelease(focusedRef);
        return @{@"ok": @NO, @"error": wid ? @"window_target_unverified" : @"ax_field_unverified"};
    }
    AXUIElementRef focused = (AXUIElementRef)focusedRef;
    AXUIElementSetMessagingTimeout(focused, 0.25f);
    if (wid) {
        CGWindowID actual = axElementWindowID(focused);
        if (actual != wid) {
            CFRelease(focusedRef);
            if (!actual) return @{@"ok": @NO, @"error": @"window_target_unverified"};
            return @{@"ok": @NO, @"error": @"wrong_window_focused", @"pid": @(pid),
                     @"windowId": @(wid), @"focusedWindowId": @(actual)};
        }
    }
    CFTypeRef roleRef = NULL, subroleRef = NULL;
    AXError roleStatus = AXUIElementCopyAttributeValue(focused, kAXRoleAttribute, &roleRef);
    AXError subroleStatus = AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute, &subroleRef);
    id role = CFBridgingRelease(roleRef), subrole = CFBridgingRelease(subroleRef);
    NSString *secureRole = (__bridge NSString *)kAXSecureTextFieldSubrole;
    BOOL subroleKnown = subroleStatus == kAXErrorAttributeUnsupported || subroleStatus == kAXErrorNoValue ||
        (subroleStatus == kAXErrorSuccess && [subrole isKindOfClass:NSString.class]);
    NSDictionary *result;
    if ([role isEqual:secureRole] || [subrole isEqual:secureRole]) {
        result = @{@"ok": @NO, @"error": @"secure_text_field"};
    } else if (roleStatus != kAXErrorSuccess || ![role isKindOfClass:NSString.class] || ![role length] || !subroleKnown) {
        result = @{@"ok": @NO, @"error": @"ax_field_unverified"};
    } else {
        result = action(focused, role);
    }
    CFRelease(focusedRef);
    return result;
}

- (NSDictionary *)handleRequest:(NSDictionary *)req {
    NSString *op = [req[@"op"] isKindOfClass:[NSString class]] ? req[@"op"] : nil;
    if (!op) return @{@"ok": @NO, @"error": @"missing op"};

    BOOL noActivate = NO;
    if ([@[@"click", @"type", @"key"] containsObject:op]) {
        NSDictionary *session = sessionState();
        NSString *state = session[@"sessionState"];
        if (![state isEqual:@"active"]) {
            return @{@"ok": @NO, @"error": [state isEqual:@"locked"] ? @"screen_locked" : @"session_state_unknown",
                     @"sessionState": state, @"reason": session[@"sessionReason"]};
        }
        id flag = req[@"noActivate"];
        if (flag && CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID()) {
            return @{@"ok": @NO, @"error": @"invalid_argument"};
        }
        noActivate = [flag boolValue];
    }
    pid_t pid = 0;
    if (([op isEqual:@"type"] || [op isEqual:@"key"]) && parsePid(req[@"pid"], &pid)) {
        pid_t before = gDryRun ? 0 : frontmostPid();
        NSMutableDictionary *result = [[self performRequest:req op:op noActivate:noActivate] mutableCopy];
        if (![result[@"ok"] boolValue] && ![result[@"error"] isEqual:@"outcome_unknown"]) return result;
        pid_t after = gDryRun ? 0 : frontmostPid();
        result[@"activated"] = after == pid && before != pid ? @YES : @NO;
        result[@"frontmostUnchanged"] = after == before ? @YES : @NO;
        return result;
    }
    return [self performRequest:req op:op noActivate:noActivate];
}

- (NSDictionary *)performRequest:(NSDictionary *)req op:(NSString *)op noActivate:(BOOL)noActivate {
    if ([op isEqualToString:@"status"]) {
        [self.lock lock];
        NSArray *cached = [[self.axEnabledPids allKeys] sortedArrayUsingSelector:@selector(compare:)];
        [self.lock unlock];
        NSMutableDictionary *result = [@{
            @"ok": @YES,
            @"supportsNoActivate": @YES,
            @"trusted": @(AXIsProcessTrusted() ? YES : NO),
            @"postEvent": @(CGPreflightPostEventAccess() ? YES : NO),
            @"pid": @(getpid()),
            @"cachedPids": cached,
        } mutableCopy];
        [result addEntriesFromDictionary:sessionState()];
        return result;
    }

    if ([op isEqualToString:@"enable-ax"]) {
        pid_t pid = 0;
        if (!parsePid(req[@"pid"], &pid)) {
            return @{@"ok": @NO, @"error": @"invalid_argument"};
        }
        return [self enableAXForPid:pid];
    }

    if ([op isEqualToString:@"click"]) {
        id rawPid = req[@"pid"];
        id rawWid = req[@"windowId"];
        id rawX = req[@"x"];
        id rawY = req[@"y"];
        if (!rawPid || !rawWid || !rawX || !rawY) {
            return @{@"ok": @NO, @"error": @"click requires pid, windowId, x, y"};
        }
        pid_t pid = 0;
        CGWindowID wid = 0;
        double x = 0.0, y = 0.0;
        if (!parsePid(rawPid, &pid) || !parseWindowID(rawWid, &wid) ||
            !parseFiniteDouble(rawX, &x) || !parseFiniteDouble(rawY, &y)) {
            return @{@"ok": @NO, @"error": @"invalid_argument"};
        }
        int count = 1;
        id rawCount = req[@"count"];
        if (rawCount && ![rawCount isKindOfClass:[NSNull class]]) {
            BOOL isU = NO; int64_t s = 0; uint64_t u = 0;
            if (!parseStrictInt(rawCount, &isU, &s, &u)) {
                return @{@"ok": @NO, @"error": @"invalid_argument"};
            }
            if (isU) {
                count = (u >= 3) ? 3 : ((u < 1) ? 1 : (int)u);
            } else {
                count = (s < 1) ? 1 : ((s > 3) ? 3 : (int)s);
            }
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
        if (!isProcessAlive(pid)) return @{@"ok": @NO, @"error": @"process_not_running"};
        NSDictionary *visErr = checkWindowVisibility(pid, wid);
        if (visErr) return visErr;
        CGRect bounds = CGRectZero;
        if (!getWindowInfo(pid, wid, &bounds, NULL)) return @{@"ok": @NO, @"error": @"window_not_found"};

        if (gDryRun) {
            return @{
                @"ok": @YES,
                @"dryRun": @YES,
                @"pid": @(pid),
                @"windowId": @(wid),
                @"activated": @NO,
                @"frontmostUnchanged": @YES,
                @"targetFocused": @NO,
                @"count": @(count),
            };
        }

        NSString *button = [req[@"button"] isKindOfClass:[NSString class]] ? [req[@"button"] lowercaseString] : @"left";
        CGEventType downType = kCGEventLeftMouseDown, upType = kCGEventLeftMouseUp;
        CGMouseButton cgBtn = kCGMouseButtonLeft;
        int64_t btnNum = 0;
        if ([button isEqualToString:@"right"]) {
            downType = kCGEventRightMouseDown; upType = kCGEventRightMouseUp; cgBtn = kCGMouseButtonRight; btnNum = 1;
        } else if ([button isEqualToString:@"middle"]) {
            downType = kCGEventOtherMouseDown; upType = kCGEventOtherMouseUp; cgBtn = kCGMouseButtonCenter; btnNum = 2;
        }

        pid_t beforeFront = frontmostPid();
        CGPoint pt = CGPointMake(x, y);
        CGPoint winPt = CGPointMake(pt.x - bounds.origin.x, pt.y - bounds.origin.y);
        BOOL targetFocused = !noActivate && activateWindowTargetOnly(pid, wid);
        if (!noActivate) usleep(12000);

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
        id rawPid = req[@"pid"];
        NSString *text = [req[@"text"] isKindOfClass:[NSString class]] ? req[@"text"] : nil;
        if (!rawPid || !text) {
            return @{@"ok": @NO, @"error": @"type requires pid and text"};
        }
        pid_t pid = 0;
        if (!parsePid(rawPid, &pid)) {
            return @{@"ok": @NO, @"error": @"invalid_argument"};
        }
        CGWindowID wid = 0;
        id rawWid = req[@"windowId"];
        if (rawWid && ![rawWid isKindOfClass:[NSNull class]]) {
            if (!parseWindowID(rawWid, &wid)) {
                return @{@"ok": @NO, @"error": @"invalid_argument"};
            }
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
        if (!isProcessAlive(pid)) return @{@"ok": @NO, @"error": @"process_not_running"};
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
        if (!gDryRun) {
            NSDictionary *result = [self withVerifiedFocus:pid window:wid action:^NSDictionary *(AXUIElementRef focused, NSString *role) {
                return [prefMethod isEqual:@"cgevent"] ? nil : tryAXType(pid, focused, role, text, totalChars);
            }];
            if (result) return result;
        }

        if (wid > 0 && !gDryRun && !noActivate) {
            if (!activateWindowTargetOnly(pid, wid)) {
                return @{@"ok": @NO, @"error": @"window_not_targeted", @"pid": @(pid), @"windowId": @(wid)};
            }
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
        if (gDryRun) {
            return @{@"ok": @YES, @"dryRun": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"cgevent_chunked"};
        }
        return @{@"ok": @YES, @"pid": @(pid), @"typed": @(totalChars), @"method": @"cgevent_chunked"};
    }

    if ([op isEqualToString:@"key"]) {
        id rawPid = req[@"pid"];
        NSString *chord = [req[@"chord"] isKindOfClass:[NSString class]] ? req[@"chord"] : nil;
        if (!rawPid || !chord.length) {
            return @{@"ok": @NO, @"error": @"key requires pid and chord"};
        }
        pid_t pid = 0;
        if (!parsePid(rawPid, &pid)) {
            return @{@"ok": @NO, @"error": @"invalid_argument"};
        }
        CGWindowID wid = 0;
        id rawWid = req[@"windowId"];
        if (rawWid && ![rawWid isKindOfClass:[NSNull class]]) {
            if (!parseWindowID(rawWid, &wid)) {
                return @{@"ok": @NO, @"error": @"invalid_argument"};
            }
        }
        if (!hasEventPermission()) {
            return @{@"ok": @NO, @"error": @"accessibility_not_granted"};
        }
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
        NSDictionary *visErr = checkWindowVisibility(pid, wid);
        if (visErr) return visErr;
        if (gDryRun) {
            return @{@"ok": @YES, @"dryRun": @YES, @"pid": @(pid), @"chord": chord};
        }
        if (noActivate) {
            NSDictionary *refusal = [self withVerifiedFocus:pid window:wid action:^NSDictionary *(AXUIElementRef __unused focused, NSString *__unused role) {
                return nil;
            }];
            if (refusal) return refusal;
        }
        if (wid > 0 && !noActivate) {
            if (!activateWindowTargetOnly(pid, wid)) {
                return @{@"ok": @NO, @"error": @"window_not_targeted", @"pid": @(pid), @"windowId": @(wid)};
            }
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

static void handleClientConnection(int cfd, LanesHelperEngine *engine, dispatch_queue_t engineQueue) {
    struct timeval timeout = { .tv_sec = 2, .tv_usec = 0 };
    if (setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) != 0 ||
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) != 0) return;

    @autoreleasepool {
        uint64_t deadlineNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + 2000000000ULL;
        NSMutableData *buf = [NSMutableData data];
        uint8_t chunk[4096];
        BOOL timedOut = NO;

        while (buf.length < 131072) {
            uint64_t nowNs = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            if (nowNs >= deadlineNs) {
                timedOut = YES;
                break;
            }
            uint64_t remMs = (deadlineNs - nowNs + 999999ULL) / 1000000ULL;
            if (remMs > 2000) remMs = 2000;
            struct pollfd pfd;
            pfd.fd = cfd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, (int)remMs);
            if (pr == 0) {
                timedOut = YES;
                break;
            }
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            ssize_t n = read(cfd, chunk, sizeof(chunk));
            if (n < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (n == 0) break;
            [buf appendBytes:chunk length:(NSUInteger)n];
            if (memchr(chunk, '\n', (size_t)n)) break;
        }

        if (timedOut || buf.length == 0) {
            return;
        }

        const uint8_t *nl = memchr(buf.bytes, '\n', buf.length);
        NSData *lineData = nl ? [buf subdataWithRange:NSMakeRange(0, (NSUInteger)(nl - (const uint8_t *)buf.bytes))] : buf;
        NSDictionary *req = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        __block NSDictionary *resp = nil;
        if ([req isKindOfClass:[NSDictionary class]]) {
            dispatch_sync(engineQueue, ^{
                resp = [engine handleRequest:req];
            });
        } else {
            resp = @{@"ok": @NO, @"error": @"invalid json"};
        }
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
}

int main(void) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyProhibited];

        NSDictionary *env = [[NSProcessInfo processInfo] environment];
        gDryRun = [env[@"MCL_HELPER_TEST_DRY_RUN"] isEqualToString:@"1"];
        if (![env[@"MCL_HELPER_NO_PROMPT"] isEqualToString:@"1"] && !gDryRun && !AXIsProcessTrusted()) {
            NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        }
        NSString *configDir = env[@"MCL_CONFIG_DIR"] ?: [NSHomeDirectory() stringByAppendingPathComponent:@".config/mac-control-lanes"];
        NSString *sockPath = env[@"MCL_HELPER_SOCKET"] ?: [configDir stringByAppendingPathComponent:@"helper.sock"];
        NSString *sockDir = [sockPath stringByDeletingLastPathComponent];

        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        const char *cpath = [sockPath fileSystemRepresentation];
        if (strlen(cpath) >= sizeof(addr.sun_path)) {
            fprintf(stderr, "LanesHelper socket path too long: %s\n", cpath);
            return 1;
        }
        strncpy(addr.sun_path, cpath, sizeof(addr.sun_path) - 1);

        // Create parent dir with mode 0700 ONLY if it doesn't exist; never chmod an existing parent.
        const char *cdir = [sockDir fileSystemRepresentation];
        struct stat dirSt;
        if (stat(cdir, &dirSt) != 0) {
            if (errno == ENOENT) {
                NSError *dirErr = nil;
                if (![[NSFileManager defaultManager] createDirectoryAtPath:sockDir
                                               withIntermediateDirectories:YES
                                                                attributes:@{NSFilePosixPermissions: @(0700)}
                                                                     error:&dirErr]) {
                    fprintf(stderr, "LanesHelper failed to create dir %s: %s\n",
                            cdir, [[dirErr localizedDescription] UTF8String]);
                    return 1;
                }
                chmod(cdir, 0700);
            } else {
                fprintf(stderr, "LanesHelper failed to stat dir %s: %s\n", cdir, strerror(errno));
                return 1;
            }
        } else if (!S_ISDIR(dirSt.st_mode)) {
            fprintf(stderr, "LanesHelper parent path is not a directory: %s\n", cdir);
            return 1;
        }

        // Inspect existing path at sockPath before unlinking.
        struct stat pathSt;
        if (lstat(cpath, &pathSt) == 0) {
            if (!S_ISSOCK(pathSt.st_mode)) {
                fprintf(stderr, "LanesHelper refusing to overwrite non-socket at %s\n", cpath);
                return 1;
            }
            int probeFD = socket(AF_UNIX, SOCK_STREAM, 0);
            if (probeFD < 0) {
                fprintf(stderr, "LanesHelper probe socket failed: %s\n", strerror(errno));
                return 1;
            }
            int connRes = connect(probeFD, (struct sockaddr *)&addr, sizeof(addr));
            int connErr = errno;
            close(probeFD);
            if (connRes == 0 || connErr == EAGAIN || connErr == EWOULDBLOCK || connErr == EINPROGRESS) {
                fprintf(stderr, "LanesHelper already running at %s\n", cpath);
                return 0;
            }
            if (connErr == ECONNREFUSED) {
                if (unlink(cpath) != 0 && errno != ENOENT) {
                    fprintf(stderr, "LanesHelper failed to unlink stale socket %s: %s\n", cpath, strerror(errno));
                    return 1;
                }
            } else {
                fprintf(stderr, "LanesHelper failed to probe socket %s: %s\n", cpath, strerror(connErr));
                return 1;
            }
        } else if (errno != ENOENT) {
            fprintf(stderr, "LanesHelper failed to lstat %s: %s\n", cpath, strerror(errno));
            return 1;
        }

        int listenFD = socket(AF_UNIX, SOCK_STREAM, 0);
        if (listenFD < 0) {
            fprintf(stderr, "LanesHelper socket() failed: %s\n", strerror(errno));
            return 1;
        }

        if (bind(listenFD, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            fprintf(stderr, "LanesHelper failed to bind %s: %s\n", cpath, strerror(errno));
            close(listenFD);
            return 1;
        }
        chmod(cpath, 0600);
        if (listen(listenFD, 16) != 0) {
            fprintf(stderr, "LanesHelper listen() failed: %s\n", strerror(errno));
            close(listenFD);
            return 1;
        }

        LanesHelperEngine *engine = [[LanesHelperEngine alloc] init];
        uid_t myUID = getuid();
        dispatch_queue_t acceptQ = dispatch_queue_create("com.mac-control-lanes.helper.accept", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_t ioQ = dispatch_queue_create("com.mac-control-lanes.helper.io", DISPATCH_QUEUE_CONCURRENT);
        dispatch_queue_t engineQ = dispatch_queue_create("com.mac-control-lanes.helper.engine", DISPATCH_QUEUE_SERIAL);
        dispatch_semaphore_t activeClients = dispatch_semaphore_create(32);

        dispatch_async(acceptQ, ^{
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
                dispatch_semaphore_wait(activeClients, DISPATCH_TIME_FOREVER);
                dispatch_async(ioQ, ^{
                    handleClientConnection(cfd, engine, engineQ);
                    close(cfd);
                    dispatch_semaphore_signal(activeClients);
                });
            }
        });

        [app run];
    }
    return 0;
}
