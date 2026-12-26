// The macOS half of Tessera. It holds no policy: it turns system callbacks into queued events,
// and reads or writes what the Blood side asks for. mac.blood declares every function here.
//
// Everything runs on the main thread, except that tess_apply writes each app's windows on its
// own worker, and tess_read_later reads in the background.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <sys/event.h>

// Long-stable private call that yabai, AeroSpace and Rectangle also use: the window's CGWindowID.
extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *id);
extern char **environ;

typedef struct { double x, y, w, h; } Box;
typedef struct { uint32_t kind, id; int32_t pid; uint32_t spare; Box box; } Event;
typedef struct { uint32_t id; int32_t pid; uint32_t does, ok; Box box; } Op;
typedef struct { uint32_t id; int32_t pid; int32_t layer; uint32_t spare; double alpha; Box box; } Listed;
typedef struct { Box usable, full; uint64_t builtin; } Display;
typedef struct { double x, y; uint64_t buttons; } Pointer;

enum { APP_OPENED = 1, APP_GONE, APP_HIDDEN, APP_SHOWN, APP_ACTIVE, SCREENS, WIN_NEW, WIN_FOCUS, WIN_GONE,
       WIN_MIN, WIN_UNMIN, WIN_MOVED, WIN_SIZED, KEY, TIMER, READABLE, FILE_CHANGED, MENU, POINTER, QUIT, FRAME };
enum { SIZE_FIRST = 1, POSITION = 2, SIZE = 4, READ_BEFORE = 8, READ_AFTER = 16, FOCUS = 32, FRONT = 64 };

static const float kTimeout = 0.25;  // so that a hung app can't stall the window manager

static Event *queue; static size_t qhead, qlen, qcap;
static BOOL sleeping;
static NSMutableDictionary<NSNumber *, id> *apps, *observers, *windows;  // pid or id -> AX object
static NSMutableArray *tokens, *files;
static NSMutableDictionary<NSNumber *, id> *readers;
static NSMutableSet<NSNumber *> *paused;  // descriptors whose reader is waiting for tess_rewatch_fd
static NSMutableArray<NSValue *> *hotkeys;
static NSStatusItem *status;
static id pointerMonitor;

static NSString *str(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static size_t put(NSString *s, uint8_t *out, size_t cap) {
    NSData *d = [s ?: @"" dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    size_t n = d.length;
    if (n > cap) {  // cut between characters
        const uint8_t *b = d.bytes;
        n = cap;
        while (n > 0 && (b[n] & 0xC0) == 0x80) n--;
    }
    memcpy(out, d.bytes, n);
    return n;
}

static double primaryHeight(void) { return NSScreen.screens.firstObject.frame.size.height; }

// Events

static void push(Event e) {
    // Only the latest pointer position matters.
    if (e.kind == POINTER && qlen > 0 && queue[(qhead + qlen - 1) % qcap].kind == POINTER) {
        queue[(qhead + qlen - 1) % qcap] = e;
        return;
    }
    if (qlen == qcap) {
        size_t cap = qcap ? qcap * 2 : 64;
        Event *q = malloc(cap * sizeof(Event));
        for (size_t i = 0; i < qlen; i++) q[i] = queue[(qhead + i) % qcap];
        free(queue);
        queue = q; qhead = 0; qcap = cap;
    }
    queue[(qhead + qlen++) % qcap] = e;
    if (sleeping) {  // nextEventMatchingMask only returns for an NSEvent
        sleeping = NO;
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                           timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
    }
}

/// Takes the next event. With `wait` it sleeps until there is one; without, it returns 0 once
/// everything that is pending has been taken.
int32_t tess_next(Event *out, int32_t wait) {
    for (;;) {
        if (qlen > 0) {
            *out = queue[qhead];
            qhead = (qhead + 1) % qcap; qlen--;
            return 1;
        }
        @autoreleasepool {
            sleeping = wait != 0;
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:wait ? NSDate.distantFuture : NSDate.distantPast
                                               inMode:NSDefaultRunLoopMode dequeue:YES];
            sleeping = NO;
            if (e) [NSApp sendEvent:e];
            else if (!wait && qlen == 0) return 0;
        }
    }
}

static OSStatus onHotKey(EventHandlerCallRef next, EventRef event, void *ctx) {
    EventHotKeyID hk;
    OSStatus err = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hk, NULL, &hk);
    if (err == noErr) push((Event){ .kind = KEY, .id = hk.id });
    return err;
}

/// Sets up the app without managing anything yet.
void tess_start(void) {
    if (apps) return;
    apps = [NSMutableDictionary new]; observers = [NSMutableDictionary new]; windows = [NSMutableDictionary new];
    tokens = [NSMutableArray new]; files = [NSMutableArray new]; readers = [NSMutableDictionary new]; hotkeys = [NSMutableArray new]; paused = [NSMutableSet new];
    signal(SIGPIPE, SIG_IGN);
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallEventHandler(GetApplicationEventTarget(), onHotKey, 1, &spec, NULL, NULL);
    for (NSNumber *sig in @[@SIGINT, @SIGTERM, @SIGHUP]) {
        signal(sig.intValue, SIG_IGN);
        dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig.unsignedLongValue, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(s, ^{ push((Event){ .kind = QUIT }); });
        dispatch_resume(s);
        [tokens addObject:s];
    }
}

/// Starts reporting apps that launch, quit, hide and come forward, and display changes.
void tess_watch_apps(void) {
    NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
    NSDictionary *kinds = @{ NSWorkspaceDidLaunchApplicationNotification: @(APP_OPENED), NSWorkspaceDidTerminateApplicationNotification: @(APP_GONE),
        NSWorkspaceDidHideApplicationNotification: @(APP_HIDDEN), NSWorkspaceDidUnhideApplicationNotification: @(APP_SHOWN),
        NSWorkspaceDidActivateApplicationNotification: @(APP_ACTIVE) };
    for (NSNotificationName name in kinds) {
        uint32_t kind = [kinds[name] unsignedIntValue];
        [tokens addObject:[nc addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
            NSRunningApplication *a = n.userInfo[NSWorkspaceApplicationKey];
            if (a) push((Event){ .kind = kind, .pid = a.processIdentifier });
        }]];
    }
    [tokens addObject:[NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:nil
        usingBlock:^(NSNotification *n) { push((Event){ .kind = SCREENS }); }]];
}

void tess_timer(uint32_t ms, uint32_t token) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ push((Event){ .kind = TIMER, .id = token }); });
}

/// Sends READABLE each time `fd` has data, until tess_unwatch_fd. The source pauses after each
/// event, so a slow reader gets one event, not a flood; tess_rewatch_fd resumes it.
void tess_watch_fd(int32_t fd) {
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, dispatch_get_main_queue());
    __weak dispatch_source_t weak = s;
    dispatch_source_set_event_handler(s, ^{
        dispatch_source_t me = weak;
        if (me) { dispatch_suspend(me); [paused addObject:@(fd)]; }
        push((Event){ .kind = READABLE, .id = (uint32_t)fd });
    });
    readers[@(fd)] = s;
    dispatch_resume(s);
}
static void unpause(int32_t fd) {  // resuming a source that isn't paused is a crash
    if (![paused containsObject:@(fd)]) return;
    [paused removeObject:@(fd)];
    dispatch_resume(readers[@(fd)]);
}
void tess_rewatch_fd(int32_t fd) { unpause(fd); }

/// Stops watching and closes the descriptor, once the source has let go of it.
void tess_close_fd(int32_t fd) {
    dispatch_source_t s = readers[@(fd)];
    if (!s) { close(fd); return; }
    dispatch_source_set_cancel_handler(s, ^{ close(fd); });
    dispatch_source_cancel(s);
    unpause(fd);
    [readers removeObjectForKey:@(fd)];
}

void tess_unwatch_files(void) {
    for (dispatch_source_t s in files) dispatch_source_cancel(s);
    [files removeAllObjects];
}

void tess_watch_file(const uint8_t *path, size_t n) {
    int fd = open(str(path, n).fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) return;
    dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_EXTEND, dispatch_get_main_queue());
    dispatch_source_set_event_handler(s, ^{ push((Event){ .kind = FILE_CHANGED }); });
    dispatch_source_set_cancel_handler(s, ^{ close(fd); });
    dispatch_resume(s);
    [files addObject:s];
}

void tess_watch_pointer(int32_t on) {
    if (on && !pointerMonitor) {
        pointerMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved handler:^(NSEvent *e) { push((Event){ .kind = POINTER }); }];
    } else if (!on && pointerMonitor) {
        [NSEvent removeMonitor:pointerMonitor];
        pointerMonitor = nil;
    }
}

// Accessibility

int32_t tess_trusted(int32_t prompt) {
    NSDictionary *o = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @(prompt != 0) };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)o);
}

static id copyAttr(AXUIElementRef e, CFStringRef attr) {
    CFTypeRef v = NULL;
    if (!e || AXUIElementCopyAttributeValue(e, attr, &v) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(v);
}
static BOOL flag(AXUIElementRef e, CFStringRef attr) {
    id v = copyAttr(e, attr);
    return [v isKindOfClass:NSNumber.class] && [v boolValue];
}
static NSString *text(AXUIElementRef e, CFStringRef attr) {
    id v = copyAttr(e, attr);
    return [v isKindOfClass:NSString.class] ? v : @"";
}
static BOOL readBox(AXUIElementRef e, Box *b) {
    id p = copyAttr(e, kAXPositionAttribute), s = copyAttr(e, kAXSizeAttribute);
    CGPoint at; CGSize size;
    if (!p || !s || !AXValueGetValue((__bridge AXValueRef)p, kAXValueCGPointType, &at)
        || !AXValueGetValue((__bridge AXValueRef)s, kAXValueCGSizeType, &size)) return NO;
    *b = (Box){ at.x, at.y, size.width, size.height };
    return YES;
}
static void writePosition(AXUIElementRef e, Box b) {
    CGPoint p = { b.x, b.y };
    AXValueRef v = AXValueCreate(kAXValueCGPointType, &p);
    AXUIElementSetAttributeValue(e, kAXPositionAttribute, v);
    CFRelease(v);
}
static void writeSize(AXUIElementRef e, Box b) {
    CGSize s = { b.w, b.h };
    AXValueRef v = AXValueCreate(kAXValueCGSizeType, &s);
    AXUIElementSetAttributeValue(e, kAXSizeAttribute, v);
    CFRelease(v);
}
static AXUIElementRef windowOf(uint32_t wid) { return (__bridge AXUIElementRef)windows[@(wid)]; }
static AXUIElementRef appOf(int32_t pid) { return (__bridge AXUIElementRef)apps[@(pid)]; }

/// The window's id, remembering its element. 0 if it has none.
static uint32_t learn(AXUIElementRef e) {
    CGWindowID wid = 0;
    if (!e || _AXUIElementGetWindow(e, &wid) != kAXErrorSuccess || wid == 0) return 0;
    if (!windows[@(wid)]) windows[@(wid)] = (__bridge id)e;
    return wid;
}

// An observer's context is a tagged number, not a pointer, so a late callback can't touch
// freed memory.
static const uintptr_t kWindowTag = (uintptr_t)1 << 40;

static void onAX(AXObserverRef o, AXUIElementRef e, CFStringRef name, void *ctx) {
    uintptr_t v = (uintptr_t)ctx;
    NSString *n = (__bridge NSString *)name;
    if (v & kWindowTag) {
        uint32_t wid = (uint32_t)(v & ~kWindowTag), kind = 0;
        if ([n isEqual:(id)kAXWindowMovedNotification]) kind = WIN_MOVED;
        else if ([n isEqual:(id)kAXWindowResizedNotification]) kind = WIN_SIZED;
        else if ([n isEqual:(id)kAXUIElementDestroyedNotification]) kind = WIN_GONE;
        else if ([n isEqual:(id)kAXWindowMiniaturizedNotification]) kind = WIN_MIN;
        else if ([n isEqual:(id)kAXWindowDeminiaturizedNotification]) kind = WIN_UNMIN;
        if (kind) push((Event){ .kind = kind, .id = wid });
        return;
    }
    uint32_t wid = learn(e);
    if (wid) push((Event){ .kind = [n isEqual:(id)kAXWindowCreatedNotification] ? WIN_NEW : WIN_FOCUS, .id = wid, .pid = (int32_t)v });
}

size_t tess_apps(int32_t *out, size_t cap) {
    size_t n = 0;
    for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications) if (n < cap) out[n++] = a.processIdentifier;
    return n;
}

/// 0 observing now, 1 the app isn't ready for Accessibility yet, 2 not an app to manage.
int32_t tess_observe(int32_t pid) {
    NSRunningApplication *a = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!a || a.terminated || pid == getpid() || a.activationPolicy != NSApplicationActivationPolicyRegular || apps[@(pid)]) return 2;
    AXObserverRef o = NULL;
    if (AXObserverCreate(pid, onAX, &o) != kAXErrorSuccess) return 2;
    AXUIElementRef e = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(e, kTimeout);
    AXError err = AXObserverAddNotification(o, e, kAXWindowCreatedNotification, (void *)(uintptr_t)pid);
    BOOL ok = err == kAXErrorSuccess || err == kAXErrorNotificationAlreadyRegistered;
    if (ok) {
        AXObserverAddNotification(o, e, kAXFocusedWindowChangedNotification, (void *)(uintptr_t)pid);
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), kCFRunLoopCommonModes);
        apps[@(pid)] = (__bridge id)e;
        observers[@(pid)] = (__bridge id)o;
    }
    CFRelease(e); CFRelease(o);
    return ok ? 0 : 1;
}

void tess_forget_app(int32_t pid) {
    AXObserverRef o = (__bridge AXObserverRef)observers[@(pid)];
    if (o) CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), kCFRunLoopCommonModes);
    [observers removeObjectForKey:@(pid)];
    [apps removeObjectForKey:@(pid)];
}

size_t tess_app_text(int32_t pid, int32_t bundle, uint8_t *out, size_t cap) {
    NSRunningApplication *a = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return put(bundle ? a.bundleIdentifier : a.localizedName, out, cap);
}

int32_t tess_frontmost(void) { return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier; }

size_t tess_windows_of(int32_t pid, uint32_t *out, size_t cap) {
    NSArray *all = copyAttr(appOf(pid), kAXWindowsAttribute);
    size_t n = 0;
    if ([all isKindOfClass:NSArray.class]) for (id e in all) {
        uint32_t wid = learn((__bridge AXUIElementRef)e);
        if (wid && n < cap) out[n++] = wid;
    }
    return n;
}

uint32_t tess_focused_window(int32_t pid) {
    id e = copyAttr(appOf(pid), kAXFocusedWindowAttribute);
    return learn((__bridge AXUIElementRef)e);
}

/// which: 0 title, 1 role, 2 subrole.
size_t tess_window_text(uint32_t wid, int32_t which, uint8_t *out, size_t cap) {
    CFStringRef attr = which == 0 ? kAXTitleAttribute : which == 1 ? kAXRoleAttribute : kAXSubroleAttribute;
    return put(text(windowOf(wid), attr), out, cap);
}

/// 1 full screen, 2 minimized, 4 can be resized.
uint32_t tess_window_flags(uint32_t wid) {
    AXUIElementRef e = windowOf(wid);
    if (!e) return 0;
    Boolean can = false;
    AXUIElementIsAttributeSettable(e, kAXSizeAttribute, &can);
    return (flag(e, CFSTR("AXFullScreen")) ? 1 : 0) | (flag(e, kAXMinimizedAttribute) ? 2 : 0) | (can ? 4 : 0);
}

int32_t tess_frame(uint32_t wid, Box *out) { return readBox(windowOf(wid), out); }

void tess_watch_window(uint32_t wid, int32_t pid) {
    AXObserverRef o = (__bridge AXObserverRef)observers[@(pid)];
    AXUIElementRef e = windowOf(wid);
    if (!o || !e) return;
    CFStringRef names[] = { kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                            kAXWindowMovedNotification, kAXWindowResizedNotification };
    for (int i = 0; i < 5; i++) AXObserverAddNotification(o, e, names[i], (void *)((uintptr_t)wid | kWindowTag));
}

void tess_forget_window(uint32_t wid) { [windows removeObjectForKey:@(wid)]; }
void tess_raise(uint32_t wid) { AXUIElementRef e = windowOf(wid); if (e) AXUIElementPerformAction(e, kAXRaiseAction); }
void tess_close_window(uint32_t wid) {
    id knob = copyAttr(windowOf(wid), kAXCloseButtonAttribute);
    if (knob) AXUIElementPerformAction((__bridge AXUIElementRef)knob, kAXPressAction);
}

static void runOp(Op *op, AXUIElementRef app, AXUIElementRef e) {
    if (!e) return;
    uint32_t d = op->does;
    Box to = op->box;
    if (d & READ_BEFORE) op->ok = readBox(e, &op->box);
    if (d & SIZE_FIRST) writeSize(e, to);
    if (d & POSITION) writePosition(e, to);
    if (d & SIZE) writeSize(e, to);
    if (d & READ_AFTER) op->ok = readBox(e, &op->box);
    if (d & FOCUS) {
        AXUIElementSetAttributeValue(e, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(e, kAXRaiseAction);
        if (d & FRONT) AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
    }
}

/// Runs the operations. Each app's come together in `ops`, and each app gets its own worker:
/// a write waits for the app, so a slow app must not hold up the others.
void tess_apply(Op *ops, size_t n) {
    if (n == 0) return;
    // The tables are not safe to read from workers, so look everything up first.
    AXUIElementRef *els = calloc(n, sizeof *els), *as = calloc(n, sizeof *as);
    size_t *starts = calloc(n + 1, sizeof *starts), groups = 0;
    for (size_t i = 0; i < n; i++) {
        els[i] = windowOf(ops[i].id);
        if (i == 0 || ops[i].pid != ops[i - 1].pid) { as[groups] = appOf(ops[i].pid); starts[groups++] = i; }
    }
    starts[groups] = n;
    dispatch_apply(groups, DISPATCH_APPLY_AUTO, ^(size_t g) {
        @autoreleasepool {
            // Chromium and anything VoiceOver touched animate each frame change while this is
            // on, so turn it off around our writes, then restore it.
            CFStringRef enhanced = CFSTR("AXEnhancedUserInterface");
            BOOL was = as[g] && flag(as[g], enhanced);
            if (was) AXUIElementSetAttributeValue(as[g], enhanced, kCFBooleanFalse);
            for (size_t i = starts[g]; i < starts[g + 1]; i++) runOp(&ops[i], as[g], els[i]);
            if (was) AXUIElementSetAttributeValue(as[g], enhanced, kCFBooleanTrue);
        }
    });
    free(els); free(as); free(starts);
}

/// Reads frames off the main thread, and sends a FRAME event for each.
void tess_read_later(const uint32_t *ids, size_t n) {
    NSMutableDictionary *batch = [NSMutableDictionary new];
    for (size_t i = 0; i < n; i++) if (windows[@(ids[i])]) batch[@(ids[i])] = windows[@(ids[i])];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSNumber *key in batch) {
            Event e = { .kind = FRAME, .id = key.unsignedIntValue };
            if (readBox((__bridge AXUIElementRef)batch[key], &e.box)) dispatch_async(dispatch_get_main_queue(), ^{ push(e); });
        }
    });
}

// Screen and pointer

static Box flipped(NSRect r, double h) { return (Box){ r.origin.x, h - NSMaxY(r), r.size.width, r.size.height }; }

size_t tess_displays(Display *out, size_t cap) {
    double h = primaryHeight();
    size_t n = 0;
    for (NSScreen *s in NSScreen.screens) if (n < cap) {
        CGDirectDisplayID did = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        out[n++] = (Display){ flipped(s.visibleFrame, h), flipped(s.frame, h), CGDisplayIsBuiltin(did) != 0 };
    }
    return n;
}

void tess_pointer(Pointer *out) {
    NSPoint p = NSEvent.mouseLocation;
    *out = (Pointer){ p.x, primaryHeight() - p.y, NSEvent.pressedMouseButtons };
}

void tess_warp(double x, double y) {
    CGPoint p = { x, y };
    CGWarpMouseCursorPosition(p);
    // A warp sends no event, so hover states and tooltips would stay up. Say the pointer moved.
    CGEventRef e = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, p, kCGMouseButtonLeft);
    if (e) { CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
}

/// The windows on screen, front to back.
size_t tess_on_screen(Listed *out, size_t cap) {
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    size_t n = 0;
    for (NSDictionary *w in all) {
        CGRect r;
        if (n == cap || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
        NSNumber *alpha = w[(id)kCGWindowAlpha];
        out[n++] = (Listed){ .id = [w[(id)kCGWindowNumber] unsignedIntValue], .pid = [w[(id)kCGWindowOwnerPID] intValue],
            .layer = [w[(id)kCGWindowLayer] intValue], .alpha = alpha ? alpha.doubleValue : 1,
            .box = { r.origin.x, r.origin.y, r.size.width, r.size.height } };
    }
    return n;
}

// Keys

int32_t tess_hotkey(uint32_t code, uint32_t mods, uint32_t key) {
    EventHotKeyRef ref = NULL;
    if (RegisterEventHotKey(code, mods, (EventHotKeyID){ 'TSSR', key }, GetApplicationEventTarget(), 0, &ref) != noErr || !ref) return 0;
    [hotkeys addObject:[NSValue valueWithPointer:ref]];
    return 1;
}
void tess_clear_hotkeys(void) {
    for (NSValue *v in hotkeys) UnregisterEventHotKey(v.pointerValue);
    [hotkeys removeAllObjects];
}

// Borders: click-through windows of our own whose only content is a layer border.

static NSMutableDictionary<NSNumber *, NSWindow *> *borders;

void tess_border(uint32_t wid, const Box *r, double width, double radius, uint32_t rgba) {
    if (!borders) borders = [NSMutableDictionary new];
    NSWindow *w = borders[@(wid)];
    if (!w) {
        w = [[NSWindow alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:YES];
        w.opaque = NO; w.backgroundColor = NSColor.clearColor; w.hasShadow = NO; w.ignoresMouseEvents = YES;
        w.releasedWhenClosed = NO; w.animationBehavior = NSWindowAnimationBehaviorNone; w.level = NSNormalWindowLevel;
        w.collectionBehavior = NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenNone;
        NSView *v = [NSView new];
        v.wantsLayer = YES;
        w.contentView = v;
        borders[@(wid)] = w;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CALayer *l = w.contentView.layer;
    CGColorRef c = CGColorCreateSRGB((rgba >> 24) / 255.0, (rgba >> 16 & 255) / 255.0, (rgba >> 8 & 255) / 255.0, (rgba & 255) / 255.0);
    l.borderColor = c;
    CGColorRelease(c);
    l.borderWidth = width;
    l.cornerRadius = radius;
    [w setFrame:NSMakeRect(r->x, primaryHeight() - r->y - r->h, r->w, r->h) display:NO];
    [CATransaction commit];
}
void tess_border_above(uint32_t wid) { [borders[@(wid)] orderWindow:NSWindowAbove relativeTo:wid]; }
void tess_border_hide(uint32_t wid) { [borders[@(wid)] orderOut:nil]; }
void tess_border_drop(uint32_t wid) { [borders[@(wid)] orderOut:nil]; [borders removeObjectForKey:@(wid)]; }

// Menu bar

@interface TessPicker : NSObject
@property int32_t choice;
@end
@implementation TessPicker
- (void)clicked:(id)sender { push((Event){ .kind = MENU }); }
- (void)picked:(NSMenuItem *)item { self.choice = (int32_t)item.tag; }
@end
static TessPicker *chooser;

/// Shows the menu bar item. Each line of `lines` is a kind, then text: `2` the current
/// workspace, `1` visible on another screen, `0` hidden, `!` a warning sign, `=` plain text.
void tess_status(const uint8_t *lines, size_t n, const uint8_t *tip, size_t m) {
    if (!status) {
        chooser = [TessPicker new];
        status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        status.button.target = chooser;
        status.button.action = @selector(clicked:);
        [status.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown];
        status.button.cell.wraps = NO; status.button.cell.lineBreakMode = NSLineBreakByClipping; status.button.cell.usesSingleLineMode = YES;
    }
    double size = [NSFont systemFontSizeForControlSize:NSControlSizeSmall] + 1;
    NSFont *normal = [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightRegular], *bold = [NSFont monospacedDigitSystemFontOfSize:size weight:NSFontWeightHeavy];
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    for (NSString *line in [str(lines, n) componentsSeparatedByString:@"\n"]) {
        if (line.length == 0) continue;
        unichar kind = [line characterAtIndex:0];
        NSMutableDictionary *a = [@{ NSFontAttributeName: kind == '2' ? bold : normal } mutableCopy];
        if (kind == '2') a[NSUnderlineStyleAttributeName] = @(NSUnderlineStyleThick);
        if (kind == '1') a[NSForegroundColorAttributeName] = NSColor.labelColor;
        if (kind == '0') a[NSForegroundColorAttributeName] = NSColor.secondaryLabelColor;
        if (kind == '!') a[NSForegroundColorAttributeName] = NSColor.systemYellowColor;
        if (out.length) [out appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:@{ NSFontAttributeName: normal }]];
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:[line substringFromIndex:1] attributes:a]];
    }
    status.button.attributedTitle = out;
    status.button.toolTip = str(tip, m);
}

void tess_hide_status(void) {
    if (status) [NSStatusBar.systemStatusBar removeStatusItem:status];
    status = nil;
}

/// Shows a menu under the menu bar item and waits for a choice: the line's number, or -1.
/// Each line is a kind (`-` separator, `x` disabled, `*` ticked, ` ` plain), a one-character
/// shortcut or a space, then the title.
int32_t tess_menu(const uint8_t *lines, size_t n) {
    if (!status) return -1;
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    int32_t i = 0;
    for (NSString *line in [str(lines, n) componentsSeparatedByString:@"\n"]) {
        int32_t at = i++;
        if (line.length < 2) continue;
        unichar kind = [line characterAtIndex:0];
        if (kind == '-') { [menu addItem:NSMenuItem.separatorItem]; continue; }
        NSString *key = [line substringWithRange:NSMakeRange(1, 1)];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:[line substringFromIndex:2] action:@selector(picked:) keyEquivalent:[key isEqual:@" "] ? @"" : key];
        item.target = chooser; item.tag = at; item.enabled = kind != 'x';
        item.state = kind == '*' ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    chooser.choice = -1;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, status.button.bounds.size.height + 4) inView:status.button];
    return chooser.choice;
}

// The rest of the system

int32_t tess_bundle_running(const uint8_t *id, size_t n) { return [NSRunningApplication runningApplicationsWithBundleIdentifier:str(id, n)].count > 0; }

/// Is another process with exactly this name running?
int32_t tess_process_running(const uint8_t *name, size_t n) {
    NSString *want = str(name, n);
    int cap = proc_listallpids(NULL, 0) + 64;
    pid_t *pids = calloc(cap, sizeof *pids);
    int count = proc_listallpids(pids, cap * (int)sizeof *pids), found = 0;
    for (int i = 0; i < count && !found; i++) {
        char buf[256];
        if (pids[i] != getpid() && proc_name(pids[i], buf, sizeof buf) > 0) found = strcmp(buf, want.UTF8String) == 0;
    }
    free(pids);
    return found;
}

/// Runs a program detached, with no input or output. `args` are separated by NUL bytes.
int32_t tess_spawn(const uint8_t *args, size_t n) {
    NSArray<NSString *> *parts = [str(args, n) componentsSeparatedByString:@"\0"];
    char **argv = calloc(parts.count + 1, sizeof *argv);
    for (NSUInteger i = 0; i < parts.count; i++) argv[i] = strdup(parts[i].UTF8String);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    // The child must not inherit the signals we ignore, nor our sockets.
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t all; sigfillset(&all);
    posix_spawnattr_setsigdefault(&attr, &all);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = 0;
    int err = posix_spawn(&pid, argv[0], &fa, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    for (NSUInteger i = 0; i < parts.count; i++) free(argv[i]);
    free(argv);
    if (err == 0) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ int st; while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {} });
    return err;
}

/// The folder this program is in, and the user's private temporary folder.
size_t tess_folder(int32_t temporary, uint8_t *out, size_t cap) {
    char buf[PATH_MAX];
    if (temporary) return confstr(_CS_DARWIN_USER_TEMP_DIR, buf, sizeof buf) > 0 ? put(@(buf), out, cap) : put(@"/tmp/", out, cap);
    uint32_t n = sizeof buf;
    if (_NSGetExecutablePath(buf, &n) != 0) return 0;
    char real[PATH_MAX];
    return put([@(realpath(buf, real) ? real : buf) stringByDeletingLastPathComponent], out, cap);
}

int32_t tess_ppid(void) { return getppid(); }
int32_t tess_pid(void) { return getpid(); }

/// Sends everything or gives up after 2 seconds, so that a stuck client can't hold us up.
int32_t tess_send(int32_t fd, const uint8_t *p, size_t n) {
    int one = 1;
    struct timeval tv = { 2, 0 };
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    while (n > 0) {
        ssize_t k = send(fd, p, n, 0);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return 0;
        p += k; n -= (size_t)k;
    }
    return 1;
}
