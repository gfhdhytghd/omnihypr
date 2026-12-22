// SPDX-License-Identifier: GPL-2.0-only
#import "HyprVInput.h"
static HyprVDrag dragHandler;
static HyprVBringPanel bringPanel;
void HyprVSetPanelHandler(HyprVBringPanel handler) { bringPanel = handler; }
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <dlfcn.h>
#import <math.h>
#include <stdatomic.h>

static NSString *dir;
static NSString *path(NSString *file) { return [dir stringByAppendingPathComponent:file]; }
static void run(NSString *exe, NSArray *args) {
    NSTask *t = [NSTask new];
    t.launchPath = exe;
    t.arguments = args;
    t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    t.standardError = t.standardOutput;
    NSError *err = nil;
    if (![t launchAndReturnError:&err])
        NSLog(@"%@", err);
}
static void command(NSArray *args) {
    run([NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@"omniwmctl"],
        [@[ @"command" ] arrayByAddingObjectsFromArray:args]);
}
static NSRunningApplication *panel(NSString *key) {
    NSString *pidFile = [key stringByAppendingString:@".pid"];
    if ([key isEqual:@"hub"] && [NSFileManager.defaultManager fileExistsAtPath:path(@"hub-window.pid")])
        pidFile = @"hub-window.pid";
    int pid = [[NSString stringWithContentsOfFile:path(pidFile)
                                         encoding:NSUTF8StringEncoding
                                            error:nil] intValue];
    if (pid < 2)
        return nil;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = @{
        @"hub" : @"org.mozilla.firefox",
        @"term" : @"net.kovidgoyal.kitty",
        @"calendar" : @"com.apple.iCal"
    }[key];
    return [app.bundleIdentifier isEqual:bid] ? app : nil;
}
static id attr(AXUIElementRef obj, CFStringRef key) {
    CFTypeRef val = NULL;
    if (obj)
        AXUIElementCopyAttributeValue(obj, key, &val);
    return CFBridgingRelease(val);
}
static id win(NSRunningApplication *app) {
    if (!app)
        return nil;
    AXUIElementRef a = AXUIElementCreateApplication(app.processIdentifier);
    id w = attr(a, kAXFocusedWindowAttribute) ?: [attr(a, kAXWindowsAttribute) firstObject];
    CFRelease(a);
    return w;
}
static void frame(id w, CGPoint pt, CGSize sz) {
    if (!w)
        return;
    AXUIElementRef el = (__bridge AXUIElementRef)w;
    AXValueRef p = AXValueCreate(kAXValueCGPointType, &pt), s = AXValueCreate(kAXValueCGSizeType, &sz);
    AXUIElementSetAttributeValue(el, kAXSizeAttribute, s);
    AXUIElementSetAttributeValue(el, kAXPositionAttribute, p);
    CFRelease(s);
    CFRelease(p);
}
static void later(double t, dispatch_block_t b) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)), dispatch_get_main_queue(),
                   b);
}
static void place(NSString *key, int tries) {
    // The workspace knows its real usable area. Only Luau places these panels.
    if (![key isEqual:@"term"]) return;
    NSRunningApplication *app = panel(key);
    id w = AXIsProcessTrusted() ? win(app) : nil;
    if (!AXIsProcessTrusted())
        return;
    if (!w) {
        if (tries > 0)
            later(.25, ^{
              place(key, tries - 1);
            });
        return;
    }
    if ([[attr((__bridge AXUIElementRef)w, kAXModalAttribute) description] boolValue] ||
        ![attr((__bridge AXUIElementRef)w, kAXSubroleAttribute) isEqual:@"AXStandardWindow"]) return;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens)
        if (NSPointInRect(NSEvent.mouseLocation, s.frame))
            screen = s;
    NSRect r = screen.frame;
    CGFloat width = MIN(NSWidth(r) - 20, 1080);
    CGFloat height = MIN(NSHeight(r) - 72, 225);
    CGPoint pt = CGPointMake(NSMidX(r) - width / 2,
                             NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(r) + 60);
    frame(w, pt, CGSizeMake(width, height));
}
static BOOL hasRealWindow(pid_t pid) {
    NSArray *all = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
    if (!all.count)
        return YES;
    for (NSDictionary *w in all) {
        if ([w[@"kCGWindowOwnerPID"] intValue] != pid || [w[@"kCGWindowLayer"] intValue] != 0)
            continue;
        NSDictionary *r = w[@"kCGWindowBounds"];
        if ([r[@"Height"] doubleValue] > 100 && [r[@"Width"] doubleValue] > 180)
            return YES;
    }
    return NO;
}
static NSMutableSet *starting;
static void toggle(NSString *key) {
    NSRunningApplication *app = panel(key);
    if ([key isEqual:@"calendar"])
        app = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.iCal"].firstObject;
    // Assign before unhide/activation so focus cannot navigate to the old workspace.
    BOOL brought = app && bringPanel && bringPanel(app.processIdentifier);
    if (brought) {
        if (app.hidden) [app unhide];
        [app activateWithOptions:0];
        later(.22, ^{ place(key, 5); });
        return;
    }
    if ([key isEqual:@"calendar"]) {
        if (app && !app.hidden && hasRealWindow(app.processIdentifier)) {
            [app hide];
        } else {
            run(path(@"panel"), @[key, @"show"]);
        }
        return;
    }
    if ([starting containsObject:key])
        return;
    if (app && [key isEqual:@"hub"] && !hasRealWindow(app.processIdentifier)) {
        // A closed last Firefox window leaves an empty app on macOS.
        [starting addObject:key];
        later(.45, ^{
          if (!app.terminated && !hasRealWindow(app.processIdentifier))
              [app terminate];
          later(1.4, ^{
            [starting removeObject:key];
            if (app.terminated)
                toggle(key);
          });
        });
        return;
    }
    if (app) {
        if (!app.hidden) {
            [app hide];
            return;
        }
        [app unhide];
        [app activateWithOptions:0];
        later(.22, ^{
          place(key, 5);
        });
        return;
    }
    [starting addObject:key];
    run(path(@"panel"), @[ key ]);
    later(.6, ^{
      place(key, 45);
    });
    later(2.7, ^{
      place(key, 5);
    });
    later(2.8, ^{
      [starting removeObject:key];
    });
}
#import "Reorder.h"
static void action(NSString *key) {

    if ([key isEqual:@"position"]) {
        for (NSString *k in @[ @"hub", @"term", @"calendar" ])
            if (panel(k))
                place(k, 0);
        return;
    }
    if ([@[ @"hub", @"term", @"calendar" ] containsObject:key])
        toggle(key);
    else if ([key isEqual:@"overview"]) {
        if (dragHandler) dragHandler(0, 10, 0, 0, false);
        run(@"/usr/bin/open", @[ @"/System/Applications/Mission Control.app" ]);
    }
    else if ([key isEqual:@"battery"]) {
        run(path(@"mode"), @[ @"battery" ]);
    } else if ([key isEqual:@"access"])
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)
                                          @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES});
}
typedef struct {
    float x, y;
} Vec;
typedef struct {
    int frame;
    double time;
    int id, state, a, b;
    Vec pos, velocity;
    float size;
    int c;
    float angle, major, minor;
    Vec mm, vmm;
    int d[2];
    float density;
} Touch;
static inline BOOL hyprVLeftOptionOnly(CGEventFlags flags) {
    return (flags & kCGEventFlagMaskAlternate) != 0 &&
           (flags & NX_DEVICELALTKEYMASK) != 0 &&
           (flags & NX_DEVICERALTKEYMASK) == 0;
}
static _Atomic bool hyprVSuppressScrollUntilLift;
static _Atomic bool hyprVSuppressScrollMomentum;
static void swipe(int n, float dx, float dy, BOOL opt) {
    BOOL vert = fabs(dy) > fabs(dx);
    [[NSString stringWithFormat:@"%d %@ %@", n, vert ? @"vertical" : @"horizontal",
                                opt ? @"option" : @"plain"] writeToFile:path(@"last-gesture")
                                                             atomically:YES
                                                               encoding:NSUTF8StringEncoding
                                                                  error:nil];
    if (n == 3 && !opt)
        action(vert ? @"term" : @"hub");
    else if (n == 3 && vert)
        action(@"calendar");

    else if (n == 4 && opt && vert)
        action(@"overview");
    else if (n == 4 && opt)
        command(@[ @"toggle-column-tabbed" ]);
}
static int fingers(void *dev, Touch *t, int n, double time, int f) {
    static int count;
    static double began, blocked;
    static float x, y;
    static BOOL fired, opt, moving;
    static float lastX, lastY;
    if (n >= 3) {
        atomic_store_explicit(&hyprVSuppressScrollUntilLift, true, memory_order_relaxed);
        atomic_store_explicit(&hyprVSuppressScrollMomentum, true, memory_order_relaxed);
    } else if (n == 0) {
        atomic_store_explicit(&hyprVSuppressScrollUntilLift, false, memory_order_relaxed);
    }
    if (moving && n != 3) {
        moving = NO;
        BOOL cancelled = n > 3;
        dispatch_async(dispatch_get_main_queue(), ^{
            dragHandler(0, cancelled ? 9 : 8, 0, 0, false);
        });
    }
    if (n < 3) {
        count = 0;
        return 0;
    }
    if (count == 4 && n == 3)
        return 0;
    if (n > 4)
        return 0;
    float a = 0, b = 0;
    for (int i = 0; i < n; i++) {
        a += t[i].pos.x / n;
        b += t[i].pos.y / n;
    }
    if (count != n) {
        count = n;
        x = a;
        y = b;
        began = time;
        fired = NO;
        opt = hyprVLeftOptionOnly(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState));
        return 0;
    }
    if (n == 3 && opt && !fired && time - began > .04 &&
        fabs(a - x) > .035 && fabs(a - x) > fabs(b - y)) {
        moving = fired = YES;
        lastX = a - x;
        lastY = b - y;
        dispatch_async(dispatch_get_main_queue(), ^{ dragHandler(0, 6, 0, 0, false); });
    }
    if (moving) {
        float dx = a - x, dy = b - y;
        if (fabs(dx - lastX) > .15 || fabs(dy - lastY) > .15) return 0;
        lastX = dx;
        lastY = dy;
        dispatch_async(dispatch_get_main_queue(), ^{ dragHandler(0, 7, dx, dy, false); });
        return 0;
    }
    if (!fired && time > blocked && time - began > .04 && time - began < 1.2 &&
        MAX(fabs(a - x), fabs(b - y)) > .085) {
        fired = YES;
        blocked = time + .42;
        float dx = a - x, dy = b - y;
        BOOL modifier = opt;
        dispatch_async(dispatch_get_main_queue(), ^{
          swipe(n, dx, dy, modifier);
        });
    }
    return 0;
}
static int listenTouches(void) {
    void *lib =
        dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY);
    if (!lib)
        return 0;
    CFArrayRef (*list)(void) = dlsym(lib, "MTDeviceCreateList");
    void (*reg)(void *, void *) = dlsym(lib, "MTRegisterContactFrameCallback");
    void (*start)(void *, int) = dlsym(lib, "MTDeviceStart");
    if (!list || !reg || !start)
        return 0;
    static CFArrayRef devices;
    devices = list();
    if (!devices)
        return 0;
    for (id d in (__bridge NSArray *)devices) {
        reg((__bridge void *)d, fingers);
        start((__bridge void *)d, 0);
    }
    return (int)CFArrayGetCount(devices);
}
#import "Edge.h"
#import "Extras.h"

void HyprVStart(HyprVDrag handler) {
    if (dragHandler || !handler)
        return;
    dir = [NSHomeDirectory() stringByAppendingPathComponent:@".config/hyprv"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path(@"integrated")])
        return;
    if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"app.hyprv.input"].count)
        return;
    dragHandler = handler;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { refreshFloatingOrder(); }];
    starting = [NSMutableSet set];
    int n = listenTouches();
    [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
                                           handler:^(NSEvent *e) {
                                             checkEdges(e);
                                           }];
    [NSDistributedNotificationCenter.defaultCenter
        addObserverForName:@"app.hyprv.action"
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
                  if ([@[ @"hub", @"term", @"calendar", @"overview", @"battery" ] containsObject:note.object])
                      action(note.object);
                }];
    void (^refresh)(NSTimer *) = ^(NSTimer *timer) {
      enableMouse();
      if (tap || timer == nil) {
          NSString *status = [NSString stringWithFormat:@"trackpads=%d accessibility=%d mouse=%d", n,
                                                        AXIsProcessTrusted(), tap != NULL];
          [status writeToFile:path(@"integrated-status")
                   atomically:YES
                     encoding:NSUTF8StringEncoding
                        error:nil];
          [timer invalidate];
      }
    };
    refresh(nil);
    if (!tap)
        [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:refresh];
}

bool HyprVEnabled(void) { return dragHandler != NULL; }
