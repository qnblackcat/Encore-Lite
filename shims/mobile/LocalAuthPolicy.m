// Newer iOS releases add LAPolicy enum values (such as iOS 18's companion policies 3 and 4)
// that older LocalAuthentication.framework builds do not recognize. On iOS 16, passing an
// unknown policy raises an uncaught NSInvalidArgumentException
// ("Error Domain=com.apple.LocalAuthentication Code=-1001 \"Unknown policy: '...'\"") via
// +[LAErrorHelper raiseExceptionOnError:] instead of returning NO with an NSError, aborting
// Swift callers.
//
// Rather than hardcoding policy numbers, always invoke the system implementation first inside
// @try/@catch and degrade only when LocalAuthentication actually raises an unknown-policy
// NSInvalidArgumentException. Any policy supported by the host OS (including native iOS 16
// policies 1/2, private SPI policies, and iOS 18+ policies on newer OSes) passes through
// untouched, while any future unknown LAPolicy degrades safely without raising.
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>

static NSString *const kEncoreLAErrorDomain = @"com.apple.LocalAuthentication";
static const NSInteger kEncoreLAErrorBiometryNotAvailable = -6;

typedef BOOL (*EncoreCanEvaluateIMP)(id, SEL, NSInteger, NSError *__autoreleasing *);
typedef void (^EncoreEvaluateReply)(BOOL success, NSError *error);
typedef void (*EncoreEvaluateIMP)(id, SEL, NSInteger, NSString *, EncoreEvaluateReply);

static _Atomic int gInstalled = 0;
static _Atomic(EncoreCanEvaluateIMP) gOriginalCanEvaluate = NULL;
static _Atomic(EncoreEvaluateIMP) gOriginalEvaluate = NULL;

static NSError *encoreLAPolicyUnavailableError(NSInteger policy) {
    NSString *description = [NSString stringWithFormat:
        @"Authentication policy %ld is not available on this OS version.", (long)policy];
    return [NSError errorWithDomain:kEncoreLAErrorDomain
                               code:kEncoreLAErrorBiometryNotAvailable
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static BOOL encoreIsUnknownPolicyException(NSException *exception) {
    if (!exception) return NO;
    if (![exception.name isEqualToString:NSInvalidArgumentException]) return NO;
    NSString *reason = exception.reason;
    if (!reason) return NO;
    if ([reason rangeOfString:@"Unknown policy"].location != NSNotFound) return YES;
    return [reason rangeOfString:kEncoreLAErrorDomain].location != NSNotFound &&
           [reason rangeOfString:@"Code=-1001"].location != NSNotFound;
}

static void encoreReplyPolicyUnavailable(EncoreEvaluateReply reply, NSInteger policy) {
    if (!reply) return;
    NSError *error = encoreLAPolicyUnavailableError(policy);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        reply(NO, error);
    });
}

static BOOL encoreCanEvaluatePolicy(id self, SEL _cmd, NSInteger policy, NSError *__autoreleasing *error) {
    EncoreCanEvaluateIMP orig = atomic_load_explicit(&gOriginalCanEvaluate, memory_order_acquire);
    if (!orig) {
        if (error) *error = encoreLAPolicyUnavailableError(policy);
        return NO;
    }
    @try {
        return orig(self, _cmd, policy, error);
    } @catch (NSException *exception) {
        if (!encoreIsUnknownPolicyException(exception)) @throw;
        if (error) *error = encoreLAPolicyUnavailableError(policy);
        return NO;
    }
}

static void encoreEvaluatePolicy(id self, SEL _cmd, NSInteger policy,
                                 NSString *localizedReason, EncoreEvaluateReply reply) {
    EncoreEvaluateIMP orig = atomic_load_explicit(&gOriginalEvaluate, memory_order_acquire);
    if (!orig) {
        encoreReplyPolicyUnavailable(reply, policy);
        return;
    }
    @try {
        orig(self, _cmd, policy, localizedReason, reply);
    } @catch (NSException *exception) {
        if (!encoreIsUnknownPolicyException(exception)) @throw;
        encoreReplyPolicyUnavailable(reply, policy);
    }
}

static BOOL encoreInstallLocalAuthPolicyGuardForClass(Class cls) {
    if (!cls) return NO;
    SEL canSel = sel_registerName("canEvaluatePolicy:error:");
    SEL evalSel = sel_registerName("evaluatePolicy:localizedReason:reply:");
    Method canMethod = class_getInstanceMethod(cls, canSel);
    Method evalMethod = class_getInstanceMethod(cls, evalSel);
    if (!canMethod && !evalMethod) return NO;

    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&gInstalled, &expected, 1,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return YES;
    }

    if (canMethod) {
        IMP origCan = method_getImplementation(canMethod);
        if (origCan && origCan != (IMP)encoreCanEvaluatePolicy) {
            atomic_store_explicit(&gOriginalCanEvaluate, (EncoreCanEvaluateIMP)origCan, memory_order_release);
            method_setImplementation(canMethod, (IMP)encoreCanEvaluatePolicy);
        }
    }
    if (evalMethod) {
        IMP origEval = method_getImplementation(evalMethod);
        if (origEval && origEval != (IMP)encoreEvaluatePolicy) {
            atomic_store_explicit(&gOriginalEvaluate, (EncoreEvaluateIMP)origEval, memory_order_release);
            method_setImplementation(evalMethod, (IMP)encoreEvaluatePolicy);
        }
    }
    return YES;
}

static BOOL encoreIsLocalAuthImage(const struct mach_header *header) {
    if (!header || header->magic != MH_MAGIC_64) return NO;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
    const uint8_t *cursor = (const uint8_t *)(mh + 1);
    const uint8_t *end = cursor + mh->sizeofcmds;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (cursor + sizeof(struct load_command) > end) return NO;
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmdsize < sizeof(struct load_command) || cursor + lc->cmdsize > end) return NO;
        if (lc->cmd == LC_ID_DYLIB && lc->cmdsize >= sizeof(struct dylib_command)) {
            const struct dylib_command *dl = (const struct dylib_command *)lc;
            uint32_t nameOff = dl->dylib.name.offset;
            if (nameOff < lc->cmdsize) {
                const char *name = (const char *)lc + nameOff;
                size_t maxLen = lc->cmdsize - nameOff;
                if (memchr(name, '\0', maxLen) != NULL &&
                    strstr(name, "/LocalAuthentication.framework/") != NULL) {
                    return YES;
                }
            }
            return NO;
        }
        cursor += lc->cmdsize;
    }
    return NO;
}

#ifndef ENCORE_LOCAL_AUTH_POLICY_NO_CONSTRUCTOR
static void onImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (atomic_load_explicit(&gInstalled, memory_order_acquire)) return;
    if (!encoreIsLocalAuthImage(header)) return;
    if (encoreInstallLocalAuthPolicyGuardForClass(objc_lookUpClass("LAContext"))) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        encoreInstallLocalAuthPolicyGuardForClass(objc_lookUpClass("LAContext"));
    });
}

__attribute__((constructor))
static void installLocalAuthPolicyGuard(void) {
    if (encoreInstallLocalAuthPolicyGuardForClass(objc_lookUpClass("LAContext"))) return;
    _dyld_register_func_for_add_image(onImageAdded);
    dispatch_async(dispatch_get_main_queue(), ^{
        encoreInstallLocalAuthPolicyGuardForClass(objc_lookUpClass("LAContext"));
    });
}
#endif
