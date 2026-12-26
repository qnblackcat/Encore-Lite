// EncoreCellular: keep the phone's signal when an app for iOS 17 or 18 goes online.
//
// Such an app can have extensions of kinds that iOS 16 does not know (ChatGPT's for FinanceKit, Muse's contact provider). EncoreInstaller lets it
// be installed all the same, and iOS then keeps a record of the extension whose kind has no name. On iOS 16.0 to 16.3 CommCenter goes through
// the extensions of an app that uses the network, measures that name, and ends. It runs the modem, so the signal went with it each time (issue 43).
// Loaded into CommCenter only, where such extensions are left out of the list. Found and first fixed by qnblackcat.
#import <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>

static id get(id object, SEL s) { return [object respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(object, s) : nil; }

static BOOL named(id extension) {
    NSString *name = get(get(extension, sel_registerName("extensionPointRecord")), @selector(name));
    return [name isKindOfClass:NSString.class] && name.length;
}

__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 16) return;
        SEL s = sel_registerName("applicationExtensionRecords");
        Method method = class_getInstanceMethod(objc_getClass("LSApplicationRecord"), s);
        if (!method) { os_log(OS_LOG_DEFAULT, "EncoreCellular: nothing to do here"); return; }
        __block IMP old = NULL;
        old = method_setImplementation(method, imp_implementationWithBlock(^id(id self) {
            id all = ((id (*)(id, SEL))old)(self, s);
            // A set on iOS 16. Whatever else it may be goes through as it is.
            if ([all isKindOfClass:NSSet.class]) return [all objectsPassingTest:^BOOL(id extension, BOOL *stop) { return named(extension); }];
            if ([all isKindOfClass:NSArray.class])
                return [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id extension, NSDictionary *bindings) { return named(extension); }]];
            return all;
        }));
        os_log(OS_LOG_DEFAULT, "EncoreCellular: loaded");
    }
}
