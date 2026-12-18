// SPDX-License-Identifier: GPL-2.0-only
// Only reorder windows belonging to the active workspace; never send an activation.
extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *);
static BOOL hasModalChild(AXUIElementRef window) {
    if (!window) return YES;
    NSString *role = attr(window, kAXRoleAttribute);
    NSString *subrole = attr(window, kAXSubroleAttribute);
    if (![role isEqual:@"AXWindow"] || ![subrole isEqual:@"AXStandardWindow"] ||
        [attr(window, kAXModalAttribute) boolValue]) return YES;
    for (id child in attr(window, kAXChildrenAttribute)) {
        if ([attr((__bridge AXUIElementRef)child, kAXRoleAttribute) isEqual:@"AXSheet"]) return YES;
    }
    return NO;
}
#include <stdatomic.h>
static atomic_ulong orderGeneration;
static void raiseWithoutFocus(NSString *request, unsigned long ticket) {
    if (!AXIsProcessTrusted())
        return;
    NSArray *groups = [request componentsSeparatedByString:@":"];
    if (groups.count != 4)
        return;
    NSSet *owners = [NSSet setWithArray:[groups[3] componentsSeparatedByString:@","]];
    NSSet *tiles = [NSSet setWithArray:[groups[1] componentsSeparatedByString:@","]];
    NSMutableDictionary *floats = [NSMutableDictionary dictionary];
    for (NSString *pair in [groups[2] componentsSeparatedByString:@","]) {
        NSArray *parts = [pair componentsSeparatedByString:@"="];
        if (parts.count == 2) floats[parts[0]] = parts[1];
    }
    NSArray *list =
        CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    BOOL seen = NO;
    NSMutableArray *behind = [NSMutableArray array];
    for (NSDictionary *w in list) {
        if ([w[@"kCGWindowLayer"] intValue] != 0)
            continue;
        NSString *num = [w[@"kCGWindowNumber"] stringValue];
        if ([tiles containsObject:num])
            seen = YES;
        if (seen && [floats[num] intValue] == [w[@"kCGWindowOwnerPID"] intValue] && floats[num])
            [behind addObject:w];
    }
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!behind.count || !front) return;
    AXUIElementRef owner = AXUIElementCreateApplication(front.processIdentifier);
    AXUIElementSetMessagingTimeout(owner, .08);
    id focused = attr(owner, kAXFocusedWindowAttribute);
    CFRelease(owner);
    CGWindowID active = 0;
    if (!focused || [attr((__bridge AXUIElementRef)focused, kAXModalAttribute) boolValue] ||
        _AXUIElementGetWindow((__bridge AXUIElementRef)focused, &active) != kAXErrorSuccess ||
        ![owners containsObject:@(active).stringValue]) return;
    for (id child in attr((__bridge AXUIElementRef)focused, kAXChildrenAttribute))
        if ([attr((__bridge AXUIElementRef)child, kAXRoleAttribute) isEqual:@"AXSheet"]) return;
    for (NSDictionary *entry in behind.reverseObjectEnumerator) {
        pid_t pid = [entry[@"kCGWindowOwnerPID"] intValue];
        if (ticket != atomic_load(&orderGeneration) ||
            NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != front.processIdentifier)
            continue;
        AXUIElementRef app = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(app, .1);
        NSArray *wins = attr(app, kAXWindowsAttribute);
        CFRelease(app);
        for (id obj in wins) {
            CGWindowID wid = 0;
            AXUIElementRef el = (__bridge AXUIElementRef)obj;
            if (_AXUIElementGetWindow(el, &wid) != kAXErrorSuccess ||
                wid != [entry[@"kCGWindowNumber"] unsignedIntValue])
                continue;
            AXUIElementSetMessagingTimeout(el, .1);
            if (!hasModalChild(el) && ticket == atomic_load(&orderGeneration) &&
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == front.processIdentifier &&
                !NSEvent.pressedMouseButtons) {
                AXError result = AXUIElementPerformAction(el, kAXRaiseAction);
                if (result != kAXErrorSuccess) NSLog(@"HyprV raise %u: %d", wid, result);
            }
            break;
        }
    }
}
static void refreshFloatingOrder(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:@"HyprVRefreshOrder" object:nil];
}
// Re-read the actual order on the worker. A submitted WindowServer transaction
// can succeed without changing the relative order of another process's windows.
void HyprVVerifyOrder(const char *request) {
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_queue_create("app.hyprv.verify-order", DISPATCH_QUEUE_SERIAL);
    unsigned long ticket = atomic_fetch_add(&orderGeneration, 1) + 1;
    if (!request) return;
    NSString *key = @(request);
    // Swift owns the bounded retries. Discard superseded work even if an AX read stalled.
    dispatch_async(queue, ^{ @autoreleasepool {
        if (ticket == atomic_load(&orderGeneration)) raiseWithoutFocus(key, ticket);
    } });
}
