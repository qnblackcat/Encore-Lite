// What an adapted app still needs on iOS 17, loaded and re-exported by the iOS 17 copy of EncoreApps16 (tweak/theos.py makes it).
// iOS 17 has most of what EncoreApps16 replaces, but these things came with iOS 18 or 17.4.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

// ------------------------------------------------------------------------------------- touches

// A UIKit view inside SwiftUI that declines a touch lets it through to what is behind it from iOS 18 on. Before, the
// PlatformViewHost, the view around it, takes the touch itself, and a SwiftUI button behind it never gets it.
// SwiftUI's gestures look for their target separately, and only ask whether the UIKit view is enabled. So such a view is
// disabled until the touch has been delivered.
static NSMutableArray<UIView *> *ignoring;

static void takeTouchesAgain(void) {
    NSArray<UIView *> *views = ignoring;
    ignoring = nil;
    for (UIView *view in views) view.userInteractionEnabled = YES;
}

static void ignoreThisTouch(UIView *view) {
    if (!view.userInteractionEnabled) return;
    if (!ignoring) {
        ignoring = [NSMutableArray new];
        dispatch_async(dispatch_get_main_queue(), ^{ takeTouchesAgain(); });
    }
    [ignoring addObject:view];
    view.userInteractionEnabled = NO;
}

static void letTouchesThrough(Class host) {
    static NSMutableSet *done;
    @synchronized(UIView.class) {
        if (!done) done = [NSMutableSet new];
        if ([done containsObject:host]) return;
        [done addObject:host];
        SEL hitTest = @selector(hitTest:withEvent:);
        UIView *(*original)(UIView *, SEL, CGPoint, UIEvent *) = (void *)class_getMethodImplementation(host, hitTest);
        IMP changed = imp_implementationWithBlock(^UIView *(UIView *view, CGPoint point, UIEvent *event) {
            takeTouchesAgain();
            UIView *hit = original(view, hitTest, point, event);
            if (hit != view) return hit;
            for (UIView *content in view.subviews)
                if (content.userInteractionEnabled && !content.hidden && content.alpha > 0.01 && CGRectContainsPoint(content.frame, point)) {
                    ignoreThisTouch(content);
                    ignoreThisTouch(view);
                    return nil;
                }
            return hit;
        });
        class_replaceMethod(host, hitTest, changed, method_getTypeEncoding(class_getInstanceMethod(UIView.class, hitTest)));
    }
}

static id (*viewInit)(id, SEL, CGRect);
static id initView(id self, SEL selector, CGRect frame) {
    static const char name[] = "_TtGC7SwiftUI16PlatformViewHost";
    if (!strncmp(object_getClassName(self), name, sizeof name - 1)) letTouchesThrough(object_getClass(self));
    return viewInit(self, selector, frame);
}

// EncoreApps16's highPriorityGesture, which gives a button the taps that a long press of higher priority keeps from it, is made of
// SwiftUI's own. Its reference to the type of that is set at launch (shims/mobile/SystemGesture.c), but iOS 17 does not let a page
// of __DATA_CONST be made writable there, and SwiftUI aborts over the type that comes out. So the page is replaced by a changed copy.
// theos.py finds the reference (GESTURE_SLOT) and what it holds until then (GESTURE_TYPE).
#define GESTURE "$s7SwiftUI4ViewPAAE19highPriorityGesture_9includingQrqd___AA0F4MaskVtAA0F0Rd__lFQOMQ"
static void leadGestureToSystem(void) {
    void *swiftUI = dlopen("/System/Library/Frameworks/SwiftUI.framework/SwiftUI", RTLD_LAZY);
    void *type = swiftUI ? dlsym(swiftUI, GESTURE) : NULL, *known = dlsym(RTLD_DEFAULT, "encorePlaceholderClass");
    Dl_info library;
    if (!type || !known || !dladdr(known, &library)) return;
    vm_address_t base = (vm_address_t)library.dli_fbase, slot = base + GESTURE_SLOT, page = slot & ~(vm_address_t)(vm_page_size - 1), copy = 0;
    if (*(vm_address_t *)slot != base + GESTURE_TYPE || vm_allocate(mach_task_self(), &copy, vm_page_size, VM_FLAGS_ANYWHERE)) return;
    memcpy((void *)copy, (void *)page, vm_page_size);
    *(void **)(copy + (slot - page)) = type;
    vm_prot_t now, most;
    if (!vm_protect(mach_task_self(), copy, vm_page_size, false, VM_PROT_READ))
        vm_remap(mach_task_self(), &page, vm_page_size, 0, VM_FLAGS_OVERWRITE, mach_task_self(), copy, false, &now, &most, VM_INHERIT_COPY);
    vm_deallocate(mach_task_self(), copy, vm_page_size);
}

// ------------------------------------------------------------------------------------- pictures

// iOS 17 drops the fraction of an image's scale when SwiftUI shows it, so a scale below 1 (a large photo made to look small)
// becomes 0 and aborts. Only CoreUI's copy of the image is told 1.
static CGFloat (*imageScale)(id, SEL);
static CGFloat wholeScale(id description, SEL selector) {
    CGFloat scale = imageScale(description, selector);
    return scale > 0 && scale < 1 ? 1 : scale;
}

// ------------------------------------------------------------------------------------- photo picker

// iOS 17's photo picker runs in a process of its own and takes no touch when too much of it is covered by the app. A low picker
// is easily covered by buttons the app draws over its lower edge, so there it ends above them. What is above a picker is what
// comes after it, or after a view around it, among the views of the app.
static void lowestCover(UIView *view, UIView *picker, CGFloat *top) {
    if (view.hidden || view.alpha < 0.01) return;
    for (UIView *child in view.subviews) lowestCover(child, picker, top);
    if (view.subviews.count || (!view.layer.contents && (!view.layer.backgroundColor || CGColorGetAlpha(view.layer.backgroundColor) < 0.02))) return;
    CGRect covered = CGRectIntersection([view convertRect:view.bounds toView:picker], picker.bounds);
    if (!CGRectIsEmpty(covered) && CGRectGetMinY(covered) > CGRectGetMidY(picker.bounds)) *top = MIN(*top, CGRectGetMinY(covered));
}

static void uncover(UIView *picker) {
    UIView *photos = picker.subviews.firstObject;
    if (!picker.window || !photos || !strstr(object_getClassName(photos), "SizeTracking")) return;
    CGFloat height = CGRectGetHeight(picker.bounds), top = height;
    for (UIView *view = picker; view.superview; view = view.superview) {
        NSArray<UIView *> *siblings = view.superview.subviews;
        for (NSUInteger i = [siblings indexOfObjectIdenticalTo:view] + 1; i < siblings.count; i++) lowestCover(siblings[i], picker, &top);
    }
    CGRect frame = picker.bounds;
    if (height - top > height * 0.15) frame.size.height = top - 8;
    if (!CGRectEqualToRect(photos.frame, frame)) photos.frame = frame;
}

static void (*pickerLaidOut)(id, SEL);
static void layOutPicker(UIViewController *self, SEL selector) {
    pickerLaidOut(self, selector);
    uncover(self.view);
    for (NSNumber *wait in @[@0.05, @0.5])          // the buttons may come later
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ uncover(self.view); });
}

// ------------------------------------------------------------------------------------- dismiss

// SwiftUI draws a view again when a value it reads from the environment is no longer the same. LiftUI, which comes along with
// AuthenticationServices and PassKit, makes DismissAction Equatable with an == that is always false. A view that
// hands its `dismiss` to the destination of a NavigationLink is then drawn again without end once that is opened, and the app
// hangs until the system ends it. AttributeGraph, which does the comparing, can be told to compare the fields of a type instead.
static void compareDismiss(void) {
    enum { kIndirect = 1 };         // of AGComparisonMode: the fields and what they point to, and no ==
    void (*override)(const void *, uint32_t) = dlsym(RTLD_DEFAULT, "AGOverrideComparisonForTypeDescriptor");
    const void *dismiss = dlsym(RTLD_DEFAULT, "$s7SwiftUI13DismissActionVMn");
    if (override && dismiss) override(dismiss, kIndirect);
}

// ------------------------------------------------------------------------------------- waiting on an address (iOS 17.4)

// <os/os_sync_wait_on_address.h> over the calls it is made of. Flags: 1 = shared between processes. A timeout is in units of
// `clock`, always mach_absolute_time (32).
extern int __ulock_wait2(uint32_t operation, void *address, uint64_t value, uint64_t nanoseconds, uint64_t value2);
extern int __ulock_wake(uint32_t operation, void *address, uint64_t value);
#include <mach/mach_time.h>
#define EXPORT __attribute__((visibility("default")))
enum { kCompare32 = 1, kCompare32Shared = 3, kCompare64 = 5, kCompare64Shared = 6, kWakeAll = 0x100 };

static int operationFor(size_t size, uint32_t flags) {
    if ((size != 4 && size != 8) || flags > 1) return 0;
    return size == 4 ? (flags ? kCompare32Shared : kCompare32) : (flags ? kCompare64Shared : kCompare64);
}
static int waitOn(void *address, uint64_t value, size_t size, uint32_t flags, uint64_t nanoseconds) {
    int operation = operationFor(size, flags);
    if (!operation || !address) { errno = EINVAL; return -1; }
    return __ulock_wait2((uint32_t)operation, address, value, nanoseconds, 0);
}
static int wake(void *address, size_t size, uint32_t flags, uint32_t more) {
    int operation = operationFor(size, flags);
    if (!operation || !address) { errno = EINVAL; return -1; }
    return __ulock_wake((uint32_t)operation | more, address, 0) < 0 ? -1 : 0;
}
static uint64_t nanoseconds(uint64_t ticks) {
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    return (uint64_t)((__uint128_t)ticks * base.numer / base.denom);
}

EXPORT int encoreWait(void *address, uint64_t value, size_t size, uint32_t flags) __asm__("_os_sync_wait_on_address");
int encoreWait(void *address, uint64_t value, size_t size, uint32_t flags) { return waitOn(address, value, size, flags, 0); }

EXPORT int encoreWaitTimeout(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t timeout)
    __asm__("_os_sync_wait_on_address_with_timeout");
int encoreWaitTimeout(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t timeout) {
    if (clock != 32 || !timeout) { errno = EINVAL; return -1; }
    uint64_t length = nanoseconds(timeout);
    return waitOn(address, value, size, flags, length ?: 1);          // 0 would be forever
}

EXPORT int encoreWaitDeadline(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t deadline)
    __asm__("_os_sync_wait_on_address_with_deadline");
int encoreWaitDeadline(void *address, uint64_t value, size_t size, uint32_t flags, uint32_t clock, uint64_t deadline) {
    if (clock != 32 || !deadline) { errno = EINVAL; return -1; }
    uint64_t now = mach_absolute_time();
    if (deadline <= now) { errno = ETIMEDOUT; return -1; }
    return waitOn(address, value, size, flags, nanoseconds(deadline - now) ?: 1);
}

EXPORT int encoreWakeAny(void *address, size_t size, uint32_t flags) __asm__("_os_sync_wake_by_address_any");
int encoreWakeAny(void *address, size_t size, uint32_t flags) { return wake(address, size, flags, 0); }

EXPORT int encoreWakeAll(void *address, size_t size, uint32_t flags) __asm__("_os_sync_wake_by_address_all");
int encoreWakeAll(void *address, size_t size, uint32_t flags) { return wake(address, size, flags, kWakeAll); }

// ------------------------------------------------------------------------------------- widgets

// Widgets made for a newer iOS mostly abort when they are started or first drawn, while Swift's runtime puts a witness table together,
// and leave a crash log each time. Those of the apps patched for iOS 17 end quietly instead, and show nothing.
static void endWidget(void) {
    NSDictionary *extension = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSExtension"];
    if (![extension isKindOfClass:NSDictionary.class]) return;
    if ([extension[@"NSExtensionPointIdentifier"] isEqual:@"com.apple.widgetkit-extension"]) _exit(0);
}

// ------------------------------------------------------------------------------------- start

__attribute__((constructor)) static void start(void) {
    if (@available(iOS 18, *)) return;
    endWidget();
    leadGestureToSystem();
    compareDismiss();
    Method method = class_getInstanceMethod(UIView.class, @selector(initWithFrame:));
    viewInit = (void *)method_setImplementation(method, (IMP)initView);

    method = class_getInstanceMethod(NSClassFromString(@"CUINamedImageDescription"), @selector(scale));
    if (method) imageScale = (void *)method_setImplementation(method, (IMP)wholeScale);

    Class picker = NSClassFromString(@"PHPickerViewController");
    method = class_getInstanceMethod(picker, @selector(viewDidLayoutSubviews));
    if (!method) return;                    // an app without PhotosUI
    pickerLaidOut = (void *)method_getImplementation(method);
    if (!class_addMethod(picker, @selector(viewDidLayoutSubviews), (IMP)layOutPicker, method_getTypeEncoding(method)))
        method_setImplementation(method, (IMP)layOutPicker);
}
