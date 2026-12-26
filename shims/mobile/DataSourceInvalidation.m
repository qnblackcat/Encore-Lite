// A collection view gets its first data source while its layout is asked to start over.
//
// -[UICollectionView setDataSource:] has the layout invalidate itself at once. A layout of the app's own can ask for the data source there, and
// an app that makes that one the first time it is asked for makes another, which is set and has the layout ask again, until the stack is
// used up (ChatGPT 1.2026.342, in the logs of issue 56). A view that had no data source and is in no window has nothing laid out yet, so
// that can wait until the data source is there. Only for layouts that have their own answer to invalidateLayoutWithContext:.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <string.h>

static void (*originalSet)(UICollectionView *, SEL, id);
static void (*originalInvalidate)(UICollectionView *, SEL);
static SEL invalidate;
static __unsafe_unretained UICollectionView *starting;          // main thread only
static BOOL waited;

static BOOL layoutIsTheApps(UICollectionView *view) {
    UICollectionViewLayout *layout = view.collectionViewLayout;
    if (!layout) return NO;
    // The class whose method would run: one of UIKit's, or the app's.
    static SEL s; if (!s) s = @selector(invalidateLayoutWithContext:);
    Method method = class_getInstanceMethod(object_getClass(layout), s);
    for (Class c = object_getClass(layout); c; c = class_getSuperclass(c)) {
        if (class_getInstanceMethod(class_getSuperclass(c), s) == method) continue;         // inherited
        const char *image = class_getImageName(c);
        return image && strncmp(image, "/System/", 8) && strncmp(image, "/usr/lib/", 9);
    }
    return NO;
}

static void invalidateForReload(UICollectionView *self, SEL s) {
    if (pthread_main_np() && self == starting) { waited = YES; return; }
    originalInvalidate(self, s);
}
static void setDataSource(UICollectionView *self, SEL s, id source) {
    if (!pthread_main_np() || !source || starting || self.dataSource || self.window || !layoutIsTheApps(self)) { originalSet(self, s, source); return; }
    starting = self; waited = NO;
    @try { originalSet(self, s, source); } @finally { starting = nil; }
    if (!waited) return;
    __weak UICollectionView *view = self;
    dispatch_async(dispatch_get_main_queue(), ^{ UICollectionView *still = view; if (still.dataSource) originalInvalidate(still, invalidate); });
}

__attribute__((constructor)) static void install(void) {
    Class view = objc_getClass("UICollectionView"); invalidate = sel_registerName("_invalidateLayoutForReload");
    Method set = class_getInstanceMethod(view, @selector(setDataSource:)), reload = class_getInstanceMethod(view, invalidate);
    if (!set || !reload) return;
    originalInvalidate = (void *)method_setImplementation(reload, (IMP)invalidateForReload);
    originalSet = (void *)method_setImplementation(set, (IMP)setDataSource);
}
