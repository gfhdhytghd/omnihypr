# SPDX-License-Identifier: GPL-2.0-only
"""Replay contacts through the integrated classifier without sending desktop actions."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / "Sources/HyprVInput/HyprV.m").read_text()
end = source.index("static int listenTouches(")
classifier = source[source.rindex("typedef struct {", 0, source.index("} Vec;")):end]
harness = r"""
#import <Cocoa/Cocoa.h>
#include <assert.h>
#include <stdatomic.h>
static CGEventFlags optionFlags;
static int actions, begins, commits, cancels;
static double dx, dy;
static NSString *last, *direction;
static void action(NSString *name) { actions++; last = name; }
static void command(NSArray *args) { action(args.firstObject); direction=args.lastObject; }
static int dragHandler(uint32_t w, int phase, double x, double y, bool resize) {
    if (phase == 6) begins++;
    if (phase == 7) { dx=x; dy=y; }
    if (phase == 8) commits++;
    if (phase == 9) cancels++;
    return 0;
}
#define CGEventSourceFlagsState(source) optionFlags
#define dispatch_async(queue, block) (block)()
"""
# Suppress gesture logging as well as real shortcuts.
classifier = classifier[:classifier.index("[[NSString stringWithFormat:")] + classifier[classifier.index("if (n == 3 && !opt)"):]
extras = (Path(__file__).resolve().parents[1] / "Sources/HyprVInput/Extras.h").read_text()
resize = extras[extras.index("static CGRect resizedBounds"):extras.index("static void writeLatestFrame")]
wheel = extras[extras.index("static BOOL handleWorkspaceWheel"):extras.index("static CGEventRef mouse(")]
cases = r"""
static double clockTime;
static BOOL scroll(CGEventFlags flags, int delta, BOOL precise, int phase, int momentum) {
    CGEventRef event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, delta);
    CGEventSetFlags(event, flags);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, precise);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phase);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventMomentumPhase, momentum);
    BOOL consumed = handleWorkspaceWheel(event, clockTime);
    CFRelease(event);
    return consumed;
}
static void sendContacts(int n, float x, float y) {
    Touch t[4] = {0};
    for(int i=0;i<n;i++) t[i].pos=(Vec){.5+x,.5+y};
    clockTime+=.06;
    fingers(NULL,t,n,clockTime,0);
}
static void startWithFlags(int n, CGEventFlags flags) {
    sendContacts(0,0,0);
    actions=begins=commits=cancels=0;
    optionFlags=flags; last=nil; clockTime+=2;
    sendContacts(n,0,0);
}
static void start(int n, BOOL alt) {
    startWithFlags(n, alt ? (kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK) : 0);
}
int main(void) { @autoreleasepool {
    CGEventFlags alt = kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK;
    CGEventFlags rightAlt = kCGEventFlagMaskAlternate | NX_DEVICERALTKEYMASK;
    for(int s=-1;s<=1;s+=2) {
        for (int shift=0;shift<=1;shift++) {
            CGEventFlags mods = alt | (shift ? kCGEventFlagMaskShift : 0);
            CGEventFlags rightMods = rightAlt | (shift ? kCGEventFlagMaskShift : 0);
            start(2,YES);
            assert(!scroll(mods,s,YES,kCGScrollPhaseBegan,0));
            assert(!scroll(mods,s,YES,0,0));
            sendContacts(3,0,0);
            sendContacts(3,.07*s,0);
            assert(scroll(mods,s,NO,kCGScrollPhaseChanged,0));
            sendContacts(3,.01*s,.11*s);
            sendContacts(2,0,0);
            assert(scroll(mods,s,YES,kCGScrollPhaseEnded,0));
            sendContacts(0,0,0);
            clockTime+=.4;
            assert(scroll(mods,s,NO,0,kCGMomentumScrollPhaseBegin));
            assert(!scroll(0,s,YES,kCGScrollPhaseBegan,0));
            assert(!scroll(0,s,YES,kCGScrollPhaseChanged,0));
            assert(begins==1 && commits==1 && !cancels && !actions);
            assert(!scroll(0,s,NO,0,0));
            assert(!scroll(rightMods,s,NO,0,0));
            assert(!scroll(alt|rightAlt,s,NO,0,0));
            assert(!scroll(mods|kCGEventFlagMaskControl,s,NO,0,0));
            assert(!scroll(mods|kCGEventFlagMaskCommand,s,NO,0,0));
            assert(!scroll(mods,0,NO,0,0));
            assert(scroll(mods,s,NO,0,0));
            assert(actions==1 && [last isEqual:(shift ? @"move-to-workspace" : @"switch-workspace")]);
            assert([direction isEqual:(shift ? (s>0 ? @"down" : @"up") : (s>0 ? @"prev" : @"next"))]);
            clockTime+=.1;
            assert(scroll(mods,s,NO,0,0) && actions==1);
        }
        start(3,NO);
        assert(scroll(0,s,YES,kCGScrollPhaseChanged,0));
        sendContacts(3,.11*s,0); sendContacts(3,.2*s,0);
        assert(actions==1 && [last isEqual:@"hub"]);
        sendContacts(2,0,0);
        assert(scroll(0,s,YES,kCGScrollPhaseChanged,0));
        sendContacts(0,0,0);
        assert(scroll(0,s,YES,0,kCGMomentumScrollPhaseContinue));
        assert(!scroll(0,s,YES,kCGScrollPhaseBegan,0));
        start(3,NO); sendContacts(3,0,.11*s);
        assert(actions==1 && [last isEqual:@"term"]);
        start(3,YES); sendContacts(3,0,.11*s);
        assert(actions==1 && [last isEqual:@"calendar"]);
        startWithFlags(3,rightAlt); sendContacts(3,0,.11*s);
        assert(actions==1 && [last isEqual:@"term"]);
        start(4,YES); sendContacts(4,0,.11*s);
        assert(actions==1 && [last isEqual:@"overview"]);
        startWithFlags(4,rightAlt); sendContacts(4,0,.11*s);
        assert(!actions && !begins);
        start(4,NO); sendContacts(4,.11*s,0); sendContacts(3,.2*s,0);
        assert(!actions && !begins);
        start(4,NO); sendContacts(4,0,.12*s);
        assert(!actions && !begins);
        start(3,YES); sendContacts(3,.07*s,0); sendContacts(3,.01*s,.11*s);
        sendContacts(0,0,0);
        assert(begins==1 && commits==1 && !cancels && !actions);
        assert(fabs(dx-.01*s)<.001 && fabs(dy-.11*s)<.001);
        start(3,YES); sendContacts(3,.07*s,0); sendContacts(4,.07*s,0);
        sendContacts(0,0,0);
        assert(begins==1 && !commits && cancels==1 && !actions);
    }
    for (int left=0;left<=1;left++) for (int top=0;top<=1;top++) {
        CGPoint origin=CGPointMake(100,200);
        CGSize size=CGSizeMake(800,600);
        CGPoint start=CGPointMake(left?120:880,top?220:780);
        CGRect result=resizedBounds(origin,size,start,CGPointMake(start.x+35,start.y-20));
        assert(CGRectGetWidth(result)==(left?765:835));
        assert(CGRectGetHeight(result)==(top?620:580));
        assert((left?CGRectGetMaxX(result):CGRectGetMinX(result))==(left?900:100));
        assert((top?CGRectGetMaxY(result):CGRectGetMinY(result))==(top?800:200));
        assert(CGRectEqualToRect(resizedBounds(origin,size,start,start),CGRectMake(100,200,800,600)));
    }
    puts("PASS: Option move with scroll and momentum, discrete wheel commands and throttle");
    puts("PASS: four resize corners, fixed opposite edge and zero displacement");
    puts("PASS: panel routing, native overview, four-finger pass-through, net travel, cancellation");
} }
"""
with tempfile.TemporaryDirectory() as directory:
    binary = Path(directory) / "check"
    subprocess.run(
        ["clang", "-x", "objective-c", "-fobjc-arc", "-framework", "Cocoa", "-", "-o", binary],
        input=harness + classifier + resize + wheel + cases, text=True, check=True,
    )
    subprocess.run([binary], check=True)
