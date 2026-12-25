// EncoreInstaller: let iOS 16 and 17 download and install apps that require iOS 17 or 18.
//
// Loaded into installd and its helpers, where the installer compares an app's minimum version with the system's, and
// into appstored, where the App Store tells Apple which version to send. Apps from Apple are left alone. Also loaded into
// the App Store itself, whose pages compare an app's minimum version with the system's.
// Create /private/var/tmp/encore-installer.off to get the system's own behaviour back.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <unistd.h>

// The newest version whose apps iOS 16 and 17 can decrypt: apps that require iOS 26 come only with newer FairPlay data.
static NSString *const kVersion = @"18.7", *const kBuild = @"22H20";

static BOOL enabled(void) { return access("/private/var/tmp/encore-installer.off", F_OK) != 0; }

// Apps from decrypt.day (tweak/store) are installed with the version spoof off.
static BOOL installs(void) { return enabled() || access("/private/var/tmp/encore-decryptday.on", F_OK) == 0; }

static IMP hook(Class cls, const char *name, id block) {
    Method m = cls ? class_getInstanceMethod(cls, sel_registerName(name)) : NULL;
    return m ? method_setImplementation(m, imp_implementationWithBlock(block)) : NULL;
}

// ------------------------------------------------------------------------------------------------- installing

static BOOL thirdParty(id bundle) {
    SEL s = @selector(identifier);
    NSString *identifier = [bundle respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(bundle, s) : nil;
    return [identifier isKindOfClass:NSString.class] && identifier.length && ![identifier hasPrefix:@"com.apple."];
}

// The installer also compares with 2.9.9 to recognize old Apple Watch layouts. That answer has to stay as it is.
static BOOL watchLayoutTest(id version) { return [[version description] isEqual:@"2.9.9"]; }

static BOOL allow(BOOL answer, id bundle, id version, NSError *__autoreleasing *error) {
    if (answer || watchLayoutTest(version) || !installs() || !thirdParty(bundle)) return answer;
    if (error) *error = nil;
    return YES;
}

static void hookInstaller(void) {
    dlopen("/System/Library/PrivateFrameworks/InstalledContentLibrary.framework/InstalledContentLibrary", RTLD_LAZY);
    Class bundle = objc_getClass("MIBundle");
    typedef NSError *__autoreleasing *Error;
    {
        SEL s = sel_registerName("isApplicableToOSVersion:error:");
        __block IMP old = NULL;
        old = hook(bundle, sel_getName(s), ^BOOL(id self, id os, Error error) {
            return allow(((BOOL (*)(id, SEL, id, Error))old)(self, s, os, error), self, os, error);
        });
    }
    {
        SEL s = sel_registerName("isMinimumOSVersion:applicableToOSVersion:error:");
        __block IMP old = NULL;
        old = hook(bundle, sel_getName(s), ^BOOL(id self, id minimum, id os, Error error) {
            return allow(((BOOL (*)(id, SEL, id, id, Error))old)(self, s, minimum, os, error), self, os, error);
        });
    }
    {
        SEL s = sel_registerName("_isMinimumOSVersion:applicableToOSVersion:requiredOS:error:");
        __block IMP old = NULL;
        old = hook(bundle, sel_getName(s), ^BOOL(id self, id minimum, id os, unsigned long long required, Error error) {
            return allow(((BOOL (*)(id, SEL, id, id, unsigned long long, Error))old)(self, s, minimum, os, required, error), self, os, error);
        });
    }
    {   // Extension points that iOS 16 does not know.
        SEL s = sel_registerName("validateBundleMetadataWithError:");
        __block IMP old = NULL;
        old = hook(objc_getClass("MIExtensionKitBundle"), sel_getName(s), ^BOOL(id self, Error error) {
            return allow(((BOOL (*)(id, SEL, Error))old)(self, s, error), self, nil, error);
        });
    }
}

// ----------------------------------------------------------------------------------------------- downloading

// The request that asks for an app names the system version in its body.
static NSURLRequest *withNewerVersion(NSURLRequest *request) {
    NSString *url = request.URL.absoluteString;
    if (!enabled() || ![url containsString:@"buyProduct"] || ![url containsString:@"buy.itunes.apple.com"] || !request.HTTPBody) return request;
    NSPropertyListFormat format = NSPropertyListXMLFormat_v1_0;
    NSMutableDictionary *body = [NSPropertyListSerialization propertyListWithData:request.HTTPBody options:NSPropertyListMutableContainers format:&format error:nil];
    if (![body isKindOfClass:NSDictionary.class]) return request;
    BOOL changed = NO;
    for (NSString *key in @[@"osVersion", @"mtOsVersion"]) if (body[key]) { body[key] = kVersion; changed = YES; }
    for (NSString *key in @[@"osBuildNumber", @"mtOsBuildNumber"]) if (body[key]) { body[key] = kBuild; changed = YES; }
    NSData *data = changed ? [NSPropertyListSerialization dataWithPropertyList:body format:format options:0 error:nil] : nil;
    if (!data) return request;
    NSMutableURLRequest *copy = [request mutableCopy];
    copy.HTTPBody = data;
    [copy setValue:[NSString stringWithFormat:@"%lu", (unsigned long)data.length] forHTTPHeaderField:@"Content-Length"];
    return copy;
}

// Looking for updates names the system version only in the User-Agent, which may also come from the App Store with the request.
// After appstoretroller (github.com/verygenericname/appstoretroller).
static void hookUserAgent(void) {
    SEL s = @selector(setValue:forHTTPHeaderField:);
    __block IMP old = NULL;
    old = hook(NSMutableURLRequest.class, sel_getName(s), ^(id self, NSString *value, NSString *field) {
        if (value && [field isKindOfClass:NSString.class] && [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame && enabled()) {
            for (NSArray *pair in @[@[@"\\biOS/[0-9.]+", [@"iOS/" stringByAppendingString:kVersion]], @[@"\\bbuild/[0-9A-Za-z]+", [@"build/" stringByAppendingString:kBuild]]])
                value = [value stringByReplacingOccurrencesOfString:pair[0] withString:pair[1] options:NSRegularExpressionSearch range:NSMakeRange(0, value.length)];
        }
        ((void (*)(id, SEL, id, id))old)(self, s, value, field);
    });
}

static void hookStore(void) {
    hookUserAgent();
    dlopen("/System/Library/PrivateFrameworks/AppleMediaServices.framework/AppleMediaServices", RTLD_LAZY);
    Class device = object_getClass(objc_getClass("AMSDevice")), session = objc_getClass("AMSURLSession");
    for (NSArray *pair in @[@[@"productVersion", kVersion], @[@"buildVersion", kBuild]]) {
        SEL s = NSSelectorFromString(pair[0]); NSString *newer = pair[1];
        __block IMP old = NULL;
        old = hook(device, sel_getName(s), ^id(id self) { return enabled() ? newer : ((id (*)(id, SEL))old)(self, s); });
    }
    {
        SEL s = sel_registerName("dataTaskWithRequest:completionHandler:");
        __block IMP old = NULL;
        old = hook(session, sel_getName(s), ^id(id self, NSURLRequest *request, id handler) {
            return ((id (*)(id, SEL, id, id))old)(self, s, withNewerVersion(request), handler);
        });
    }
    {
        SEL s = sel_registerName("dataTaskWithRequest:");
        __block IMP old = NULL;
        old = hook(session, sel_getName(s), ^id(id self, NSURLRequest *request) {
            return ((id (*)(id, SEL, id))old)(self, s, withNewerVersion(request));
        });
    }
}

// ------------------------------------------------------------------------------------------------- store pages

static NSInteger number(id value) {     // a JSValue
    SEL s = sel_registerName("toInt32");
    if ([value respondsToSelector:s]) return ((int32_t (*)(id, SEL))objc_msgSend)(value, s);
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : NSIntegerMax;
}

// The scripts behind the store's pages ask the host whether the system is new enough for an app. They put a banner on its page,
// or leave it out of lists. Only they get the newer answer: the App Store's own code goes on seeing the real version.
// TODO: test whether this is needed at all. The banner alone does not disable the button, and appstoretroller does without it.
// Leave out the call to hookPages(), then see if an app that requires iOS 18 still offers its update and downloads it.
static void hookPages(void) {
    dlopen("/System/Library/PrivateFrameworks/JetEngine.framework/JetEngine", RTLD_LAZY);
    NSArray<NSString *> *newest = [kVersion componentsSeparatedByString:@"."];
    const NSInteger newestMajor = newest[0].integerValue, newestMinor = newest[1].integerValue;
    SEL s = sel_registerName("isOSAtLeast:::");
    __block IMP old = NULL;
    old = hook(objc_getClass("JetEngine.JSHostObject"), sel_getName(s), ^BOOL(id self, id major, id minor, id patch) {
        if (((BOOL (*)(id, SEL, id, id, id))old)(self, s, major, minor, patch)) return YES;
        const NSInteger wanted = number(major);
        return enabled() && (wanted < newestMajor || (wanted == newestMajor && number(minor) <= newestMinor));
    });
}

__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        const NSInteger version = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
        if (version != 16 && version != 17) return;
        if (!strcmp(getprogname(), "AppStore")) hookPages();
        else hookInstaller();
        if (!strcmp(getprogname(), "appstored")) hookStore();
        os_log(OS_LOG_DEFAULT, "EncoreInstaller: loaded in %{public}s", getprogname());
    }
}
