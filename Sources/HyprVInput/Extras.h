// SPDX-License-Identifier: GPL-2.0-only
#import <stdatomic.h>
static CFMachPortRef tap;
static id managedDragElement;
void HyprVSetDragElement(void *element) { managedDragElement = (__bridge id)element; }
// A slow AX client must not accumulate a FIFO of stale pointer coordinates.
static CGRect resizedBounds(CGPoint origin, CGSize size, CGPoint start, CGPoint point) {
    BOOL left = start.x < origin.x + size.width / 2;
    BOOL top = start.y < origin.y + size.height / 2;
    CGFloat width = MAX(MIN(180, size.width), size.width + (left ? start.x - point.x : point.x - start.x));
    CGFloat height = MAX(MIN(100, size.height), size.height + (top ? start.y - point.y : point.y - start.y));
    return CGRectMake(origin.x + (left ? size.width - width : 0),
                      origin.y + (top ? size.height - height : 0), width, height);
}
static void writeLatestFrame(id window, BOOL resize, CGPoint position, CGSize size,
                             BOOL left, BOOL top, BOOL end) {
    static dispatch_queue_t queue;
    static atomic_ulong sequence;
    if (!queue)
        queue = dispatch_queue_create("app.hyprv.floating-drag", DISPATCH_QUEUE_SERIAL);
    unsigned long ticket = atomic_fetch_add(&sequence, 1) + 1;
    dispatch_async(queue, ^{
      if (ticket != atomic_load(&sequence))
          return;
      AXValueRef value =
          resize ? AXValueCreate(kAXValueCGSizeType, &size) : AXValueCreate(kAXValueCGPointType, &position);
      if (!value)
          return;
      AXUIElementSetAttributeValue((__bridge AXUIElementRef)window,
                                   resize ? kAXSizeAttribute : kAXPositionAttribute, value);
      CFRelease(value);
      if (resize && (left || top)) {
          CGPoint adjusted = position;
          if (end) {
              id result = attr((__bridge AXUIElementRef)window, kAXSizeAttribute);
              CGSize actual;
              if (result && AXValueGetValue((__bridge AXValueRef)result, kAXValueCGSizeType, &actual)) {
                  if (left) adjusted.x += size.width - actual.width;
                  if (top) adjusted.y += size.height - actual.height;
              }
          }
          AXValueRef pos = AXValueCreate(kAXValueCGPointType, &adjusted);
          if (pos) {
              AXUIElementSetAttributeValue((__bridge AXUIElementRef)window, kAXPositionAttribute, pos);
              CFRelease(pos);
          }
      }
    });
}
void HyprVSlideFloat(void *element, double x, double y) {
    writeLatestFrame((__bridge id)element, NO, CGPointMake(x, y), CGSizeZero, NO, NO, NO);
}
static BOOL handleWorkspaceWheel(CGEventRef event, double now) {
    static double last;
    int64_t continuous = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous);
    int64_t scrollPhase = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
    int64_t momentumPhase = CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase);
    // Trackpad scroll events never trigger workspace wheel shortcuts. Suppress
    // them (and their lift/momentum tails) whenever a 3+ finger gesture owns
    // the touch sequence so apps underneath do not scroll during swipes.
    if (continuous || scrollPhase || momentumPhase) {
        if (atomic_load_explicit(&hyprVSuppressScrollUntilLift, memory_order_relaxed)) {
            atomic_store_explicit(&hyprVSuppressScrollMomentum, true, memory_order_relaxed);
            return YES;
        }
        if (atomic_load_explicit(&hyprVSuppressScrollMomentum, memory_order_relaxed)) {
            if (momentumPhase != 0)
                return YES;
            if (scrollPhase == kCGScrollPhaseEnded || scrollPhase == kCGScrollPhaseCancelled ||
                scrollPhase == kCGScrollPhaseChanged)
                return YES;
            atomic_store_explicit(&hyprVSuppressScrollMomentum, false, memory_order_relaxed);
            return NO;
        }
        return NO;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    if (!hyprVLeftOptionOnly(flags) ||
        (flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl)))
        return NO;
    int dy = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1);
    if (!dy)
        return NO;
    if (now - last > .25) {
        last = now;
        BOOL shift = flags & kCGEventFlagMaskShift;
        dispatch_async(dispatch_get_main_queue(), ^{
          command(shift ? @[ @"move-to-workspace", dy > 0 ? @"down" : @"up" ]
                        : @[ @"switch-workspace", dy > 0 ? @"prev" : @"next" ]);
        });
    }
    return YES;
}
static CGEventRef mouse(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *data) {
    static CGWindowID target;
    static id w;
    static CGPoint origin, start;
    static CGSize size;
    static BOOL resize, tiled;
    static BOOL tracking, pendingAxis;
    static double lastDraw;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (tiled && tracking)
            dragHandler(target, 4, 0, 0, resize);
        tracking = tiled = NO;
        w = nil;
        CGEventTapEnable(tap, true);
        return event;
    }
    if (type == kCGEventScrollWheel)
        return handleWorkspaceWheel(event, NSProcessInfo.processInfo.systemUptime) ? NULL : event;
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp)
        dispatch_async(dispatch_get_main_queue(), ^{ refreshFloatingOrder(); });
    CGEventFlags flags = CGEventGetFlags(event);
    BOOL opt = hyprVLeftOptionOnly(flags), shift = flags & kCGEventFlagMaskShift;
    CGPoint p = CGEventGetLocation(event);
    if (type == kCGEventLeftMouseDown && opt &&
        !(flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl))) {
        lastDraw = 0;
        start = p;
        resize = shift;
        tracking = pendingAxis = NO;
        tiled = NO;
        w = nil;
        target = (CGWindowID)CGEventGetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent);
        if (!target)
            target = (CGWindowID)CGEventGetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer);
        managedDragElement = nil;
        int mode = target ? dragHandler(target, 0, p.x, p.y, resize) : -1;
        if (mode == 2) {
            tracking = tiled = pendingAxis = YES;
            return NULL;
        }
        if (mode != 1) {
            w = managedDragElement;
            managedDragElement = nil;
            if (!w) {
                AXUIElementRef system = AXUIElementCreateSystemWide(), hit = NULL;
                AXUIElementSetMessagingTimeout(system, .04);
                AXUIElementCopyElementAtPosition(system, p.x, p.y, &hit);
                CFRelease(system);
                if (!hit)
                    return event;
                w = attr(hit, kAXWindowAttribute);
                if (!w && [attr(hit, kAXRoleAttribute) isEqual:@"AXWindow"])
                    w = (__bridge id)hit;
                CFRelease(hit);
            }
            if (!w)
                return event;
            AXUIElementRef el = (__bridge AXUIElementRef)w;
            AXUIElementSetMessagingTimeout(el, .04);
            if (_AXUIElementGetWindow(el, &target) != kAXErrorSuccess || !target) {
                w = nil;
                return event;
            }
            if (mode != 0) mode = dragHandler(target, 0, p.x, p.y, resize);
            managedDragElement = nil;
            if (mode == 2) {
                w = nil;
                tracking = tiled = pendingAxis = YES;
                return NULL;
            }
            if (mode < 0) {
                w = nil;
                return event;
            }
            if (mode == 0) {
                id pos = attr(el, kAXPositionAttribute);
                id dimensions = resize ? attr(el, kAXSizeAttribute) : nil;
                BOOL ok = pos && AXValueGetValue((__bridge AXValueRef)pos, kAXValueCGPointType, &origin) &&
                    (!resize || (dimensions && AXValueGetValue((__bridge AXValueRef)dimensions, kAXValueCGSizeType, &size)));
                if (!ok) {
                    w = nil;
                    return event;
                }
            }
        }
        tiled = mode == 1;
        tracking = YES;
        if (tiled && dragHandler(target, 1, p.x, p.y, resize) < 0) {
            tracking = NO;
            w = nil;
            return event;
        }
        return NULL;
    }
    if (tracking && (type == kCGEventLeftMouseDragged || type == kCGEventLeftMouseUp)) {
        BOOL end = type == kCGEventLeftMouseUp;
        if (pendingAxis) {
            CGFloat dx = fabs(p.x - start.x), dy = fabs(p.y - start.y);
            if (MAX(dx, dy) < 4 || (MAX(dx, dy) < 12 && MAX(dx, dy) < 1.5 * MIN(dx, dy))) {
                if (end) tracking = tiled = pendingAxis = NO;
                return NULL;
            }
            pendingAxis = NO;
            if (dragHandler(target, dy > dx * 1.3 ? 5 : 1, start.x, start.y, false) < 0) {
                tracking = tiled = NO;
                return NULL;
            }
        }
        if (tiled) {
            // Bound expensive stack layout solves to display cadence. Always flush mouse-up.
            double now = NSProcessInfo.processInfo.systemUptime;
            if (!end && now - lastDraw < .0075) return NULL;
            lastDraw = now;
            dragHandler(target, end ? 3 : 2, p.x, p.y, resize);
        } else {
            CGFloat dx = p.x - start.x, dy = p.y - start.y;
            if (resize) {
                CGRect rect = resizedBounds(origin, size, start, p);
                writeLatestFrame(w, YES, rect.origin, rect.size,
                                 start.x < origin.x + size.width / 2, start.y < origin.y + size.height / 2, end);
            } else {
                writeLatestFrame(w, NO, CGPointMake(origin.x + dx, origin.y + dy), CGSizeZero, NO, NO, end);
            }
        }
        if (end) {
            tracking = NO;
            w = nil;
        }
        return NULL;
    }
    return event;
}
static void enableMouse(void) {
    if (tap || !AXIsProcessTrusted())
        return;
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                           CGEventMaskBit(kCGEventScrollWheel) | CGEventMaskBit(kCGEventLeftMouseDown) |
                               CGEventMaskBit(kCGEventLeftMouseDragged) | CGEventMaskBit(kCGEventLeftMouseUp),
                           mouse, NULL);
    if (tap) {
        CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        CFRelease(source);
    }
}
