// Drive only the normal Afterglow process started by profile_window.py.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <libproc.h>
#include <unistd.h>

static id attribute(id element, CFStringRef key) {
    CFTypeRef result = NULL;
    if (!element || AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, key, &result) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(result);
}

static NSArray *children(id element) { return attribute(element, kAXChildrenAttribute) ?: @[]; }

static id named(NSArray *items, NSString *name) {
    for (id item in items) if ([attribute(item, kAXTitleAttribute) isEqual:name]) return item;
    return nil;
}

static id button(id node, NSString *name, NSUInteger depth) {
    if (depth > 24) return nil;
    if ([attribute(node, kAXRoleAttribute) isEqual:(__bridge NSString *)kAXButtonRole] &&
        [attribute(node, kAXDescriptionAttribute) isEqual:name]) return node;
    for (id next in children(node)) {
        id found = button(next, name, depth + 1);
        if (found) return found;
    }
    return nil;
}

static CGRect frame(id element) {
    CGPoint point; CGSize size;
    id pos = attribute(element, kAXPositionAttribute);
    id dims = attribute(element, kAXSizeAttribute);
    if (!pos || !dims || !AXValueGetValue((__bridge AXValueRef)pos, kAXValueCGPointType, &point) ||
        !AXValueGetValue((__bridge AXValueRef)dims, kAXValueCGSizeType, &size)) return CGRectZero;
    return (CGRect){point, size};
}

static NSArray *onscreen(void) {
    return CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
        kCGWindowListExcludeDesktopElements, kCGNullWindowID));
}

static NSDictionary *windowInfo(pid_t pid) {
    for (NSDictionary *win in onscreen()) {
        if ([win[(id)kCGWindowOwnerPID] intValue] == pid && [win[(id)kCGWindowLayer] intValue] == 0 &&
            [win[(id)kCGWindowName] isEqual:@"Afterglow"]) return win;
    }
    return nil;
}

static bool ownsPoint(pid_t pid, CGWindowID expected, CGPoint p) {
    if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) return false;
    for (NSDictionary *win in onscreen()) {
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)win[(id)kCGWindowBounds], &bounds)) continue;
        if ([win[(id)kCGWindowAlpha] doubleValue] > 0 && CGRectContainsPoint(bounds, p))
            return [win[(id)kCGWindowNumber] unsignedIntValue] == expected && [win[(id)kCGWindowOwnerPID] intValue] == pid;
    }
    return false;
}

static CGPoint pointer(void) {
    CGEventRef event = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(event);
    CFRelease(event);
    return p;
}

static void wheel(pid_t pid, CGWindowID window, CGPoint point, int pixels) {
    CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 1, (int32_t)-pixels);
    CGEventSetLocation(e, point);
    CGEventSetIntegerValueField(e, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis1, -pixels);
    CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointer, window);
    CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window);
    CGEventSetIntegerValueField(e, kCGEventTargetUnixProcessID, pid);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static int scroll(pid_t pid, CGWindowID window, CGPoint p) {
    if (!CGPreflightPostEventAccess() || !ownsPoint(pid, window, p)) return 5;
    CGPoint original = pointer();
    CGWarpMouseCursorPosition(p);
    usleep(55000);
    int status = 0;
    for (int i = 0; i < 73; i++) {
        if (!CGPointEqualToPoint(pointer(), p) || !ownsPoint(pid, window, p)) { status = 5; break; }
        int delta = i < 45 ? 55 : i == 72 ? 1000000 : (i - 45) % 9 < 5 ? 38000 : -27000;
        wheel(pid, window, p, delta);
        usleep(45000);
    }
    if (CGPointEqualToPoint(pointer(), p)) CGWarpMouseCursorPosition(original);
    return status;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 4) return 2;
        pid_t pid = atoi(argv[1]);
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (pid < 1 || proc_pidpath(pid, path, sizeof(path)) <= 0 || strcmp(path, argv[2])) return 2;
        if (!AXIsProcessTrusted()) { fprintf(stderr, "macOS Accessibility access is required for the native driver\n"); return 3; }
        id app = CFBridgingRelease(AXUIElementCreateApplication(pid));
        AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app, 1.0);
        NSString *action = @(argv[3]);
        if ([action isEqual:@"menu"] || [action isEqual:@"has"]) {
            if (argc != 5) return 2;
            id top = named(children(attribute(app, kAXMenuBarAttribute)), @"Playback");
            for (id submenu in children(top)) {
                id item = named(children(submenu), @(argv[4]));
                if (!item || ![attribute(item, kAXEnabledAttribute) boolValue]) continue;
                if ([action isEqual:@"has"]) return 0;
                return AXUIElementPerformAction((__bridge AXUIElementRef)item, kAXPressAction) == kAXErrorSuccess ? 0 : 5;
            }
            return 4;
        }
        id win = named(attribute(app, kAXWindowsAttribute), @"Afterglow");
        if (!win) return 4;
        if ([action isEqual:@"close"]) {
            id close = attribute(win, kAXCloseButtonAttribute);
            return close && AXUIElementPerformAction((__bridge AXUIElementRef)close, kAXPressAction) == kAXErrorSuccess ? 0 : 5;
        }
        NSDictionary *info = windowInfo(pid);
        if (!info) return 4;
        CGWindowID wid = [info[(id)kCGWindowNumber] unsignedIntValue];
        if (argc != 5) return 2;
        id row = button(win, @(argv[4]), 0);
        CGRect bounds = frame(row);
        if (CGRectIsEmpty(bounds)) return 4;
        CGPoint point = CGPointMake(round(CGRectGetMidX(bounds)), round(CGRectGetMidY(bounds)));
        if (!ownsPoint(pid, wid, point)) return 4;
        if ([action isEqual:@"visible"]) { printf("%u\n", wid); return 0; }
        if ([action isEqual:@"scroll"]) return scroll(pid, wid, point);
        return 2;
    }
}
