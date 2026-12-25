// Host unit tests for shims/mobile/LocalAuthPolicy.m.
#define ENCORE_LOCAL_AUTH_POLICY_NO_CONSTRUCTOR
#import "../../shims/mobile/LocalAuthPolicy.m"
#include <assert.h>
#include <stdio.h>

@interface MockLAContext : NSObject
@property (nonatomic) NSInteger canEvaluateCalls;
@property (nonatomic) NSInteger evaluateCalls;
@property (nonatomic) NSInteger lastPolicy;
@property (nonatomic) BOOL failBiometrics;
@property (nonatomic) BOOL nativeSupportsCompanionPolicies;
- (BOOL)canEvaluatePolicy:(NSInteger)policy error:(NSError *__autoreleasing *)error;
- (void)evaluatePolicy:(NSInteger)policy
       localizedReason:(NSString *)localizedReason
                 reply:(void (^)(BOOL success, NSError *error))reply;
@end

@implementation MockLAContext

- (BOOL)canEvaluatePolicy:(NSInteger)policy error:(NSError *__autoreleasing *)error {
    self.canEvaluateCalls++;
    self.lastPolicy = policy;
    if (policy == 1) {
        if (self.failBiometrics) {
            if (error) {
                *error = [NSError errorWithDomain:kEncoreLAErrorDomain code:-7 userInfo:nil];
            }
            return NO;
        }
        return YES;
    }
    if (policy == 2 || policy == 1004) {
        return YES;
    }
    if (self.nativeSupportsCompanionPolicies && (policy == 3 || policy == 4)) {
        return YES;
    }
    if (policy == 888) {
        [NSException raise:NSInvalidArgumentException format:@"Unrelated invalid argument"];
    }
    // Matches exact iOS 16 +[LAErrorHelper raiseExceptionOnError:] payload.
    [NSException raise:NSInvalidArgumentException
                format:@"Error Domain=com.apple.LocalAuthentication Code=-1001 \"Unknown policy: '%ld'\" UserInfo={NSDebugDescription=Unknown policy: '%ld', NSLocalizedDescription=Authentication failure.}",
                       (long)policy, (long)policy];
    return NO;
}

- (void)evaluatePolicy:(NSInteger)policy
       localizedReason:(NSString *)localizedReason
                 reply:(void (^)(BOOL success, NSError *error))reply {
    self.evaluateCalls++;
    self.lastPolicy = policy;
    if (policy == 1 || policy == 2 || policy == 1004 ||
        (self.nativeSupportsCompanionPolicies && (policy == 3 || policy == 4))) {
        if (!localizedReason.length) {
            // Matches exact iOS 16 empty localizedReason exception.
            [NSException raise:NSInvalidArgumentException format:@"Non-empty localizedReason must be provided."];
        }
        if (reply) reply(YES, nil);
        return;
    }
    [NSException raise:NSInvalidArgumentException
                format:@"Error Domain=com.apple.LocalAuthentication Code=-1001 \"Unknown policy: '%ld'\" UserInfo={NSDebugDescription=Unknown policy: '%ld', NSLocalizedDescription=Authentication failure.}",
                       (long)policy, (long)policy];
}

@end

static void testMachOImageDetection(void) {
    struct {
        struct mach_header_64 mh;
        struct dylib_command dl;
        char path[96];
    } img;
    memset(&img, 0, sizeof img);
    img.mh.magic = MH_MAGIC_64;
    img.mh.ncmds = 1;
    img.mh.sizeofcmds = sizeof(struct dylib_command) + sizeof(img.path);
    img.dl.cmd = LC_ID_DYLIB;
    img.dl.cmdsize = img.mh.sizeofcmds;
    img.dl.dylib.name.offset = sizeof(struct dylib_command);

    strlcpy(img.path, "/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication", sizeof img.path);
    assert(encoreIsLocalAuthImage((const struct mach_header *)&img.mh) == YES);

    strlcpy(img.path, "/System/Library/Frameworks/Foundation.framework/Foundation", sizeof img.path);
    assert(encoreIsLocalAuthImage((const struct mach_header *)&img.mh) == NO);

    // Non-NUL-terminated string inside cmdsize must be rejected safely.
    memset(img.path, 'A', sizeof img.path);
    assert(encoreIsLocalAuthImage((const struct mach_header *)&img.mh) == NO);

    assert(encoreIsLocalAuthImage(NULL) == NO);
}

int main(void) {
    @autoreleasepool {
        testMachOImageDetection();

        // Nil class and class without target methods must safely return NO.
        assert(encoreInstallLocalAuthPolicyGuardForClass(Nil) == NO);
        assert(encoreInstallLocalAuthPolicyGuardForClass([NSObject class]) == NO);
        assert(atomic_load(&gInstalled) == 0);

        // Install on MockLAContext and verify idempotency.
        assert(encoreInstallLocalAuthPolicyGuardForClass([MockLAContext class]) == YES);
        assert(encoreInstallLocalAuthPolicyGuardForClass([MockLAContext class]) == YES);

        MockLAContext *ctx = [[MockLAContext alloc] init];
        NSError *err = nil;

        // 1. Native iOS 16 policies (1 and 2) pass straight through.
        assert([ctx canEvaluatePolicy:1 error:&err] == YES);
        assert(err == nil);
        assert(ctx.canEvaluateCalls == 1 && ctx.lastPolicy == 1);
        assert([ctx canEvaluatePolicy:1 error:NULL] == YES);
        assert(ctx.canEvaluateCalls == 2);

        ctx.failBiometrics = YES;
        assert([ctx canEvaluatePolicy:1 error:&err] == NO);
        assert([err.domain isEqualToString:kEncoreLAErrorDomain] && err.code == -7);
        ctx.failBiometrics = NO;
        err = nil;

        assert([ctx canEvaluatePolicy:2 error:&err] == YES);
        assert(err == nil);
        assert([ctx canEvaluatePolicy:2 error:NULL] == YES);

        // 2. When host OS natively supports policies 3 and 4 (e.g. iOS 18+), guard MUST NOT short-circuit.
        ctx.nativeSupportsCompanionPolicies = YES;
        assert([ctx canEvaluatePolicy:3 error:&err] == YES && err == nil);
        assert([ctx canEvaluatePolicy:4 error:&err] == YES && err == nil);
        __block BOOL nativeCompanionEval = NO;
        [ctx evaluatePolicy:3 localizedReason:@"iOS 18 companion" reply:^(BOOL ok, NSError *e) {
            nativeCompanionEval = (ok && e == nil);
        }];
        assert(nativeCompanionEval == YES);
        nativeCompanionEval = NO;
        [ctx evaluatePolicy:4 localizedReason:@"iOS 18 biometrics or companion" reply:^(BOOL ok, NSError *e) {
            nativeCompanionEval = (ok && e == nil);
        }];
        assert(nativeCompanionEval == YES);
        ctx.nativeSupportsCompanionPolicies = NO;

        // 3. On iOS 16 where unknown policies (3, 4, 5, 999) throw Unknown policy NSInvalidArgumentException,
        //    original implementation is always invoked first and exception degrades cleanly to NO + LAErrorDomain.
        NSInteger unknownPolicies[] = {3, 4, 5, 999};
        for (size_t i = 0; i < sizeof unknownPolicies / sizeof *unknownPolicies; i++) {
            NSInteger p = unknownPolicies[i];
            NSInteger before = ctx.canEvaluateCalls;
            err = nil;
            assert([ctx canEvaluatePolicy:p error:&err] == NO);
            assert(ctx.canEvaluateCalls == before + 1 && ctx.lastPolicy == p);
            assert(err != nil);
            assert([err.domain isEqualToString:kEncoreLAErrorDomain]);
            assert(err.code == kEncoreLAErrorBiometryNotAvailable);

            assert([ctx canEvaluatePolicy:p error:NULL] == NO);
            assert(ctx.canEvaluateCalls == before + 2);
        }

        // 4. Private SPI policy (1004) passes through and succeeds.
        err = nil;
        assert([ctx canEvaluatePolicy:1004 error:&err] == YES);
        assert(err == nil);

        // 5. Unrelated NSInvalidArgumentException is NOT swallowed.
        BOOL caughtUnrelated = NO;
        @try {
            (void)[ctx canEvaluatePolicy:888 error:&err];
        } @catch (NSException *ex) {
            caughtUnrelated = [ex.name isEqualToString:NSInvalidArgumentException];
        }
        assert(caughtUnrelated == YES);

        // 6. evaluatePolicy:localizedReason:reply: native policies (1, 2) pass through.
        __block BOOL evalOk = NO;
        __block NSError *evalErr = nil;
        [ctx evaluatePolicy:1 localizedReason:@"Verify biometrics" reply:^(BOOL ok, NSError *e) {
            evalOk = ok;
            evalErr = e;
        }];
        assert(evalOk == YES && evalErr == nil);
        evalOk = NO;
        [ctx evaluatePolicy:2 localizedReason:@"Verify passcode" reply:^(BOOL ok, NSError *e) {
            evalOk = ok;
            evalErr = e;
        }];
        assert(evalOk == YES && evalErr == nil);

        // Empty localizedReason on native policy still throws natively (not swallowed).
        BOOL caughtEmptyReason = NO;
        @try {
            [ctx evaluatePolicy:1 localizedReason:@"" reply:nil];
        } @catch (NSException *ex) {
            caughtEmptyReason = [ex.name isEqualToString:NSInvalidArgumentException];
        }
        assert(caughtEmptyReason == YES);

        // 7. evaluatePolicy:localizedReason:reply: for unknown policies (3, 4, 5, 999) invokes original first,
        //    catches Unknown policy exception, and invokes reply(NO, err) async (and handles reply == nil).
        for (size_t i = 0; i < sizeof unknownPolicies / sizeof *unknownPolicies; i++) {
            NSInteger p = unknownPolicies[i];
            NSInteger before = ctx.evaluateCalls;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL gotOk = YES;
            __block NSError *gotErr = nil;
            [ctx evaluatePolicy:p localizedReason:@"Companion check" reply:^(BOOL ok, NSError *e) {
                gotOk = ok;
                gotErr = e;
                dispatch_semaphore_signal(sem);
            }];
            assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
            assert(ctx.evaluateCalls == before + 1 && ctx.lastPolicy == p);
            assert(gotOk == NO);
            assert(gotErr != nil && [gotErr.domain isEqualToString:kEncoreLAErrorDomain]);
            assert(gotErr.code == kEncoreLAErrorBiometryNotAvailable);

            // nil reply must not crash or throw.
            [ctx evaluatePolicy:p localizedReason:@"Companion check" reply:nil];
            assert(ctx.evaluateCalls == before + 2);
        }

        // 8. evaluatePolicy for private SPI policy (1004) passes through and preserves unrelated exceptions.
        evalOk = NO;
        [ctx evaluatePolicy:1004 localizedReason:@"SPI policy" reply:^(BOOL ok, NSError *e) {
            evalOk = ok;
            evalErr = e;
        }];
        assert(evalOk == YES && evalErr == nil);

        BOOL caughtSpiEmptyReason = NO;
        @try {
            [ctx evaluatePolicy:1004 localizedReason:@"" reply:nil];
        } @catch (NSException *ex) {
            caughtSpiEmptyReason = [ex.name isEqualToString:NSInvalidArgumentException];
        }
        assert(caughtSpiEmptyReason == YES);

        puts("PASS: all LocalAuthPolicy unit tests passed");
    }
    return 0;
}
