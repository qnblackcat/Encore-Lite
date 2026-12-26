// A weak reference to an object that is being deallocated.
//
// The Objective-C runtime ends the process when one is made. iOS 16's UITextView still sends notifications about its content while it goes
// away, and an app that answers them with a closure capturing the view weakly then stopped (LINUX DO, issue 41). Swift's own objects give nil in
// that case, and so does this for the others. Nothing else about weak references changes.
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdbool.h>
#include <stdint.h>

typedef void *(*WeakFunction)(void *reference, void *object);

static WeakFunction system_(const char *name) {
    void *core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
    return (WeakFunction)dlsym(core ? core : RTLD_NEXT, name);
}
// NSObject's and Swift's root classes both answer; the runtime asks the same thing before it gives up.
static void *alive(void *object) {
    if ((intptr_t)object <= 0) return object;           // nil, or a tagged pointer
    static SEL allows; if (!allows) allows = sel_registerName("allowsWeakReference");
    return ((bool (*)(void *, SEL))objc_msgSend)(object, allows) ? object : 0;
}

void *swift_unknownObjectWeakInit(void *reference, void *object) {
    static WeakFunction original; if (!original) original = system_("swift_unknownObjectWeakInit");
    return original(reference, alive(object));
}
void *swift_unknownObjectWeakAssign(void *reference, void *object) {
    static WeakFunction original; if (!original) original = system_("swift_unknownObjectWeakAssign");
    return original(reference, alive(object));
}
