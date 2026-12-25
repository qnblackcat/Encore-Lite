// Touches in SwiftUI that iOS 16 gives to the wrong view.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <stdlib.h>
#include <string.h>
#include <unordered_map>

// Of all that lies at a touched point, iOS 16's SwiftUI picks what has the highest priority: 16 for something with a gesture
// and for an embedded UIKit view, 1 for a drawing. A content shape around a button answers 1 for all it holds, so the button
// loses to a button or a UIKit view below it. It now answers 16 where a gesture inside it takes the touch.
struct Contains { uint64_t mask; double priority; };
extern "C" {
Contains extraCallContains(void *points, uint64_t key, void *responder, void *function);
void extraRootContains();
void extraShapeContains();
}
__asm__(R"(.text
.p2align 2
.private_extern _extraCallContains
.globl _extraCallContains
_extraCallContains:
    stp x20, x30, [sp, #-32]!
    str x29, [sp, #16]
    add x29, sp, #16
    mov x20, x2
    blr x3
    fmov x1, d0
    ldr x29, [sp, #16]
    ldp x20, x30, [sp], #32
    ret
.private_extern _extraRootContains
.globl _extraRootContains
_extraRootContains:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, x20
    bl _extraRoot
    fmov d0, x1
    ldp x29, x30, [sp], #16
    ret
.private_extern _extraShapeContains
.globl _extraShapeContains
_extraShapeContains:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, x20
    bl _extraShape
    fmov d0, x1
    ldp x29, x30, [sp], #16
    ret
)");
static const int containsSlot = 21; // containsGlobalPoints in the vtable of SwiftUI's ViewResponder
struct Responder { bool gesture; void *contains; ptrdiff_t child, children; };
static void *rootContains;
static const Responder &responderClass(void *responder) {
    static auto &known = *new std::unordered_map<void *, Responder>;
    Class c = object_getClass((__bridge id)responder);
    void **metadata = (void **)(__bridge void *)c;
    auto found = known.find(metadata);
    if (found != known.end()) return found->second;
    const char *name = class_getName(c);
    Ivar child = class_getInstanceVariable(c, "_child"), children = class_getInstanceVariable(c, "_children");
    Responder r = {strstr(name, "SwiftUI16GestureResponder") != nullptr, metadata[containsSlot], child ? ivar_getOffset(child) : 0, children ? ivar_getOffset(children) : 0};
    // Made at run time, as it is generic, so it can be written to.
    if (!strncmp(name, "_TtGC7SwiftUI", 13) && strstr(name, "14ShapeResponder")) metadata[containsSlot] = (void *)extraShapeContains;
    return known[metadata] = r;
}
template <class F> static void eachChild(void *responder, F f) {
    const Responder r = responderClass(responder);
    if (r.child) if (void *child = *(void **)((char *)responder + r.child)) f(child);
    if (!r.children) return;
    char *array = (char *)(*(uint64_t *)((char *)responder + r.children) & 0x7ffffffff8);
    if (array) for (uint64_t i = 0, n = *(uint64_t *)(array + 16); i < n; i++) f(((void **)(array + 32))[i]);
}
static void meetClasses(void *responder) { eachChild(responder, [](void *child) { meetClasses(child); }); }
static bool gestureAt(void *points, uint64_t key, void *responder) {
    const Responder r = responderClass(responder);
    if (!extraCallContains(points, key, responder, r.contains).mask) return false;
    if (r.gesture) return true;
    bool found = false;
    eachChild(responder, [&](void *child) { found = found || gestureAt(points, key, child); });
    return found;
}
extern "C" __attribute__((used, visibility("hidden"))) Contains extraRoot(void *points, uint64_t key, void *responder) {
    meetClasses(responder);
    return extraCallContains(points, key, responder, rootContains);
}
extern "C" __attribute__((used, visibility("hidden"))) Contains extraShape(void *points, uint64_t key, void *responder) {
    Contains c = extraCallContains(points, key, responder, responderClass(responder).contains);
    if (c.mask && c.priority < 16) eachChild(responder, [&](void *child) { if (c.priority < 16 && gestureAt(points, key, child)) c.priority = 16; });
    return c;
}
static bool endsWith(const char *s, const char *end) { size_t a = strlen(s), b = strlen(end); return a >= b && !strcmp(s + a - b, end); }
__attribute__((constructor)) static void keepButtonsOnTop() {
    const char *image = class_getImageName(NSClassFromString(@"SwiftUI.UIKitGestureRecognizer"));
    if (!image) return;
    unsigned count = 0;
    const char **names = objc_copyClassNamesForImage(image, &count);
    void **root = nullptr;
    for (unsigned i = 0; i < count; i++)
        if (endsWith(names[i], "23HitTestBindingResponder")) root = (void **)(__bridge void *)objc_getClass(names[i]);
    free(names);
    if (!root) return;
    // Is the slot what it was in iOS 16.3? There its function starts by taking the address of the children, at 0x30.
    const uint32_t *code = (const uint32_t *)((uint64_t)root[containsSlot] & 0x7fffffffff);
    Dl_info where;
    if (!dladdr(code, &where) || strcmp(where.dli_fname, image)) return;
    bool same = false;
    for (int i = 0; i < 16; i++) same |= code[i] == 0x9100c296;
    if (!same) return;
    void **slot = root + containsSlot;
    vm_address_t page = (vm_address_t)slot & ~(vm_page_size - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY)) return;
    rootContains = *slot;
    *slot = (void *)extraRootContains;
}

// iOS 16's SwiftUI: a hosting view inside another one is not always told that a view above it moved, say with the keyboard.
// It is drawn in its new place, but what is in it is still touched where it was. So it is told before a touch looks for its view.
@interface UIView (Encore16)
- (void)_geometryChanged:(void *)change forAncestor:(UIView *)ancestor;
@end
static UIView *(*windowHit)(id, SEL, CGPoint, UIEvent *);
static void tellMoved(UIView *view, bool nested) {
    if (view.hidden) return;
    bool hosting = strstr(object_getClassName(view), "_UIHostingView") != nullptr;
    if (hosting && nested) {
        [view _geometryChanged:nullptr forAncestor:nil];
        [view layoutIfNeeded];
    }
    for (UIView *child in view.subviews) tellMoved(child, nested || hosting);
}
static UIView *extraWindowHit(UIWindow *window, SEL selector, CGPoint point, UIEvent *event) {
    static const char key = 0;
    NSNumber *last = objc_getAssociatedObject(window, &key);
    if (event && (!last || last.doubleValue != event.timestamp)) { // UIKit asks each window more than once for one touch
        objc_setAssociatedObject(window, &key, @(event.timestamp), OBJC_ASSOCIATION_RETAIN);
        tellMoved(window, false);
    }
    return windowHit(window, selector, point, event);
}
__attribute__((constructor)) static void keepTouchesInPlace() {
    Method hit = class_getInstanceMethod(UIWindow.class, @selector(hitTest:withEvent:));
    if (![UIView instancesRespondToSelector:@selector(_geometryChanged:forAncestor:)]) return;
    windowHit = (decltype(windowHit))method_getImplementation(hit);
    if (!class_addMethod(UIWindow.class, @selector(hitTest:withEvent:), (IMP)extraWindowHit, method_getTypeEncoding(hit))) method_setImplementation(hit, (IMP)extraWindowHit);
}
