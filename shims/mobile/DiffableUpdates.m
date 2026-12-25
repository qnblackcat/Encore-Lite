// -[UICollectionView performBatchUpdates:completion:] on a list with a diffable data source.
//
// Apps call it without changing any items, to have a new layout animated (Muse, when its side menu opens). iOS 16.0 raises an exception
// for the call itself, and later versions only for the changes a data source of this kind has to make. It lets the data source's own
// updates pass, and marks them with _performDiffableUpdate:, which puts the mark back as it was. _isConnectedToDiffableDataSource reads
// the flag that UIKit's check reads. The class of the data source does not tell: Swift's is not a subclass of the Objective-C one
// (until 0.4.5 it was asked, so this did nothing for Grok and Muse).
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>

static void (*original)(UICollectionView *, SEL, void (^)(void), void (^)(BOOL));

static void performBatchUpdates(UICollectionView *self, SEL s, void (^updates)(void), void (^completion)(BOOL)) {
    static SEL marked, connected; static dispatch_once_t once;
    dispatch_once(&once, ^{ marked = sel_registerName("_performDiffableUpdate:"); connected = sel_registerName("_isConnectedToDiffableDataSource"); });
    if (![self respondsToSelector:marked] || ![self respondsToSelector:connected] || !((BOOL (*)(id, SEL))objc_msgSend)(self, connected)) {
        original(self, s, updates, completion);
        return;
    }
    ((void (*)(id, SEL, void (^)(void)))objc_msgSend)(self, marked, ^{ original(self, s, updates, completion); });
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("UICollectionView"), @selector(performBatchUpdates:completion:));
    if (m) original = (void *)method_setImplementation(m, (IMP)performBatchUpdates);
}
