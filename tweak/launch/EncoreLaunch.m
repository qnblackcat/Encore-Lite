// EncoreLaunch: say that an app is still being adapted, or could not be, instead of letting it crash without a word.
//
// Loaded into SpringBoard. An app that needs iOS 17 or 18 stops at launch until encore-patch has replaced its program, and opening it
// meanwhile disturbs the decryption, which launches it too. The decryption's own launches are suspended ones and pass.
#import "Waiting.h"
#import "../Localization.h"
#include <dlfcn.h>
#include <errno.h>
#include <notify.h>
#include <signal.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>

static id get(id object, const char *name) {
    SEL s = sel_registerName(name);
    return [object respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(object, s) : nil;
}

// Only when the method has the arguments it has on iOS 16.7: another version may differ.
static IMP hook(const char *cls, const char *name, const char *types, id block) {
    Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(name));
    char plain[64] = {0}; size_t n = 0;                     // the encoding without the offsets
    for (const char *t = m ? method_getTypeEncoding(m) : ""; *t && n < sizeof plain - 1; t++) if (*t < '0' || *t > '9') plain[n++] = *t;
    if (strcmp(plain, types)) { os_log_error(OS_LOG_DEFAULT, "EncoreLaunch: no %{public}s %{public}s (%{public}s)", cls, name, plain); return NULL; }
    return method_setImplementation(m, imp_implementationWithBlock(block));
}

// The alert goes through the system's notification service, which SpringBoard itself answers: never wait for it on the main thread.
static void explain(NSString *header, NSString *message, NSString *app) {
    static dispatch_queue_t queue; static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("dev.encore.launch", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(queue, ^{
        static CFTypeRef shown; static dispatch_source_t timer;
        CFTypeRef (*create)(CFAllocatorRef, CFTimeInterval, CFOptionFlags, SInt32 *, CFDictionaryRef) = dlsym(RTLD_DEFAULT, "CFUserNotificationCreate");
        SInt32 (*cancel)(CFTypeRef) = dlsym(RTLD_DEFAULT, "CFUserNotificationCancel");
        if (!create || !cancel) return;
        void (^dismiss)(void) = ^{
            if (timer) { dispatch_source_cancel(timer); timer = nil; }
            if (shown) { cancel(shown); CFRelease(shown); shown = NULL; }
        };
        dismiss();                          // tapped again: one alert, not a pile
        NSDictionary *alert = @{
            @"AlertHeader": header,
            @"AlertMessage": message,
            @"DefaultButtonTitle": ELText(@"OK", @"好"),
        };
        SInt32 error = 0;
        shown = create(NULL, 0, 0, &error, (__bridge CFDictionaryRef)alert);
        if (error) os_log_error(OS_LOG_DEFAULT, "EncoreLaunch: no alert (%d)", (int)error);
        if (!shown || !app) return;
        // It would stay until someone taps OK: take it away when the app is ready.
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 4);
        dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { if (!encoreWaits(app, ENCORE_LAUNCH_STATE, ENCORE_LAUNCH_MARKS)) dismiss(); } });
        dispatch_resume(timer);
    });
}

static BOOL held(id application) {
    NSURL *url = get(application, "bundleURL");
    if (![url isKindOfClass:NSURL.class]) return NO;
    const BOOL waits = encoreWaits(url.path, ENCORE_LAUNCH_STATE, ENCORE_LAUNCH_MARKS);
    NSString *failure = waits ? nil : encoreFailure(url.path, ENCORE_LAUNCH_STATE);
    if (!waits && !failure) return NO;
    NSString *name = get(application, "displayName");
    if (![name isKindOfClass:NSString.class] || !name.length) name = url.lastPathComponent.stringByDeletingPathExtension;
    if (waits) explain([NSString stringWithFormat:ELText(@"“%@” Is Not Ready Yet", @"“%@”尚未准备就绪"), name],
                       ELText(@"Encore Lite is still adapting it for iOS 16. This usually takes about a minute. Try again shortly.",
                              @"Encore Lite 正在为此 App 适配 iOS 16。通常需要约一分钟，请稍后再试。"), url.path);
    // It opens all the same, and most likely closes at once: say why.
    else explain([NSString stringWithFormat:ELText(@"“%@” Could Not Be Adapted", @"“%@”适配失败"), name],
                 [NSString stringWithFormat:ELText(@"It will probably close right away. Keep the phone unlocked: Encore Lite tries again within half an hour. "
                                                   "If this stays, use Export Logs in the Encore Lite app.\n\n%@",
                                                   @"此 App 可能会立即闪退。请保持设备解锁，Encore Lite 会在半小时内重试。若问题仍然存在，请在 Encore Lite 的“故障排查”中选择“导出日志”。\n\n%@"), ELReason(failure)], nil);
    return waits;
}

extern int proc_pidpath(int pid, void *buffer, uint32_t size);

// An adapted app that found no hook library, because tweak injection is off for it (shims/mobile/HookNotice.c). Some work all the same:
// speak up only if it is gone within seconds.
static void watchWithoutHooks(int pid, int looks) {
    static NSString *path;
    if (looks == 40) {
        char buffer[4096] = {0};
        path = pid > 1 && proc_pidpath(pid, buffer, sizeof buffer) > 0 ? @(buffer) : nil;
        if (![path containsString:@"/containers/Bundle/Application/"]) return;
    }
    if (kill(pid, 0) && errno == ESRCH) {
        NSString *app = path.stringByDeletingLastPathComponent;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Info.plist"]];
        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
        if (![name isKindOfClass:NSString.class] || !name.length) name = app.lastPathComponent.stringByDeletingPathExtension;
        explain([NSString stringWithFormat:ELText(@"“%@” Needs Tweak Injection", @"“%@”需要开启插件注入"), name],
                ELText(@"Encore Lite has to repair parts of iOS 16 while this app runs, and tweak injection is turned off for it. "
                        "Turn it on for this app in your jailbreak’s settings (on RootHide: the app list), then open it again.",
                       @"Encore Lite 需要在此 App 运行时修复 iOS 16 的兼容性问题。请在越狱工具的设置中为此 App 开启插件注入，然后重新打开 App。使用 RootHide 时，请在 App 列表中开启。"), nil);
    } else if (looks > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{ watchWithoutHooks(pid, looks - 1); });
}

__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 16) return;
        static int notices;
        notify_register_dispatch("dev.px86.encore-lite.no-hooks", &notices, dispatch_get_main_queue(), ^(int token) {
            uint64_t pid = 0;
            if (!notify_get_state(token, &pid) && pid && pid < INT_MAX) @autoreleasepool { watchWithoutHooks((int)pid, 40); }
        });
        {   // Icons: the home screen, the dock, the App Library.
            const char *name = "activateApplication:fromIcon:location:activationSettings:actions:"; SEL s = sel_registerName(name);
            __block IMP old = NULL;
            old = hook("SBUIController", name, "v@:@@@@@", ^(id self, id application, id icon, id location, id settings, id actions) {
                if (!held(application)) ((void (*)(id, SEL, id, id, id, id, id))old)(self, s, application, icon, location, settings, actions);
            });
        }
        {   // Everything that asks SpringBoard: the App Store's Open button, Spotlight, links.
            NSString *const __unsafe_unretained *key = (NSString *const __unsafe_unretained *)dlsym(RTLD_DEFAULT, "FBSOpenApplicationOptionKeyActivateSuspended");
            NSString *suspendedKey = key ? *key : nil;
            if (!suspendedKey) return;          // the decryption's launches could not be told apart
            const char *name = "systemService:handleOpenApplicationRequest:withCompletion:"; SEL s = sel_registerName(name);
            __block IMP old = NULL;
            old = hook("SBMainWorkspace", name, "v@:@@@?", ^(id self, id service, id request, void (^completion)(NSError *)) {
                NSDictionary *options = get(get(request, "options"), "dictionary");
                id suspended = [options isKindOfClass:NSDictionary.class] ? options[suspendedKey] : nil;
                if (![suspended respondsToSelector:@selector(boolValue)] || ![suspended boolValue]) {
                    id controller = get(objc_getClass("SBApplicationController"), "sharedInstanceIfExists"), identifier = get(request, "bundleIdentifier");
                    SEL find = sel_registerName("applicationWithBundleIdentifier:");
                    id application = identifier && [controller respondsToSelector:find] ? ((id (*)(id, SEL, id))objc_msgSend)(controller, find, identifier) : nil;
                    if (application && held(application)) { if (completion) completion(nil); return; }
                }
                ((void (*)(id, SEL, id, id, id))old)(self, s, service, request, completion);
            });
        }
        os_log(OS_LOG_DEFAULT, "EncoreLaunch: loaded");
    }
}
