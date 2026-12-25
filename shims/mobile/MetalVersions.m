// iOS 16 compiles Metal Shading Language up to 3.0. A shader built for a newer OS fails that check inside the
// driver, whose error path for it then copies a block with a garbage capture and crashes the app at random.
// Answer such pipeline requests with the usual compile error before the driver sees them.
//
// encore-patch converts the .metallib files of an app. A game engine keeps its shaders in archives of its own and hands them over
// in memory (Unreal Engine: Tesla), so those are converted here, by the same code, and get checksums that fit.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#import <objc/message.h>
#import <objc/runtime.h>

static BOOL encore_newer_shader(id function) {
    SEL selector = sel_registerName("functionData");
    if (!function || ![function respondsToSelector:selector]) return NO;
    // Metal's own validator reads the language version from these two fields.
    const uint8_t *data = ((const uint8_t *(*)(id, SEL))objc_msgSend)(function, selector);
    if (!data) return NO;
    uint16_t major = 0, minor = 0;
    memcpy(&major, data + 0x2c, 2);
    memcpy(&minor, data + 0x2e, 2);
    return major > 3 || (major == 3 && minor > 0);
}

// `source` is a function or a pipeline descriptor.
static NSError *encore_shader_error(id source) {
    static const char *const stages[] = {"vertexFunction", "fragmentFunction", "computeFunction",
                                         "objectFunction", "meshFunction"};
    id bad = [source conformsToProtocol:@protocol(MTLFunction)] && encore_newer_shader(source) ? source : nil;
    for (unsigned i = 0; !bad && i < sizeof stages / sizeof *stages; i++) {
        SEL selector = sel_registerName(stages[i]);
        if (![source respondsToSelector:selector]) continue;
        id function = ((id (*)(id, SEL))objc_msgSend)(source, selector);
        if (encore_newer_shader(function)) bad = function;
    }
    if (!bad) return nil;
    NSString *message = [NSString stringWithFormat:@"Function %@ needs a newer Metal language version than this OS has",
                         [(id<MTLFunction>)bad name]];
    return [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorCompileFailure
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static void encore_later(void (^block)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), block);
}

// RetargetMetallib.cpp: a new block of memory, or NULL when there is nothing to convert.
extern void *encore_retarget_shaders(const void *data, size_t size, size_t *length, int *converted, int *failed);

// Diagnostic: with /private/var/tmp/encore-log-metal present, what came in is written to /private/var/tmp/encore-metal.txt.
static void encore_shader_log(size_t size, int converted, int failed) {
    if (access("/private/var/tmp/encore-log-metal", F_OK)) return;
    FILE *f = fopen("/private/var/tmp/encore-metal.txt", "a");
    if (!f) return;
    fprintf(f, "%d library of %zu bytes: %d changed, %d left\n", getpid(), size, converted, failed);
    fclose(f);
}

static dispatch_data_t encore_older_library(dispatch_data_t data) {
    if (!data) return nil;
    const void *bytes = NULL;
    size_t size = 0, length = 0;
    int converted = 0, failed = 0;
    __attribute__((objc_precise_lifetime)) dispatch_data_t whole = dispatch_data_create_map(data, &bytes, &size);
    void *changed = whole && bytes ? encore_retarget_shaders(bytes, size, &length, &converted, &failed) : NULL;
    encore_shader_log(size, converted, failed);
    return changed ? dispatch_data_create(changed, length, NULL, DISPATCH_DATA_DESTRUCTOR_FREE) : nil;
}

static void encore_guard_libraries(Class device) {
    SEL selector = sel_registerName("newLibraryWithData:error:");
    Method method = class_getInstanceMethod(device, selector);
    if (!method) return;
    IMP original = method_getImplementation(method);
    class_replaceMethod(device, selector, imp_implementationWithBlock(^void *(id self, dispatch_data_t data, NSError *__autoreleasing *error) {
        dispatch_data_t older = encore_older_library(data);
        return ((void *(*)(id, SEL, id, NSError *__autoreleasing *))original)(self, selector, older ?: data, error);
    }), method_getTypeEncoding(method));
}

static void encore_guard_device(Class device) {
    encore_guard_libraries(device);
    // The "new..." forms return a +1 object; passing the pointer through as void * keeps that ownership.
    // name, shape: 0 (source, error*), 1 (source, options, reflection*, error*),
    // 2 (source, handler), 3 (source, options, handler with reflection)
    static const struct { const char *name; int shape; } methods[] = {
        {"newRenderPipelineStateWithDescriptor:error:", 0},
        {"newRenderPipelineStateWithDescriptor:options:reflection:error:", 1},
        {"newRenderPipelineStateWithDescriptor:completionHandler:", 2},
        {"newRenderPipelineStateWithDescriptor:options:completionHandler:", 3},
        {"newComputePipelineStateWithFunction:error:", 0},
        {"newComputePipelineStateWithFunction:options:reflection:error:", 1},
        {"newComputePipelineStateWithFunction:completionHandler:", 2},
        {"newComputePipelineStateWithFunction:options:completionHandler:", 3},
        {"newComputePipelineStateWithDescriptor:options:reflection:error:", 1},
        {"newComputePipelineStateWithDescriptor:options:completionHandler:", 3},
    };
    for (unsigned i = 0; i < sizeof methods / sizeof *methods; i++) {
        SEL selector = sel_registerName(methods[i].name);
        Method method = class_getInstanceMethod(device, selector);
        if (!method) continue;
        IMP original = method_getImplementation(method), guarded = NULL;
        switch (methods[i].shape) {
        case 0:
            guarded = imp_implementationWithBlock(^void *(id self, id source, NSError *__autoreleasing *error) {
                NSError *failure = encore_shader_error(source);
                if (failure) { if (error) *error = failure; return NULL; }
                return ((void *(*)(id, SEL, id, NSError *__autoreleasing *))original)(self, selector, source, error);
            });
            break;
        case 1:
            guarded = imp_implementationWithBlock(^void *(id self, id source, NSUInteger options, void *reflection, NSError *__autoreleasing *error) {
                NSError *failure = encore_shader_error(source);
                if (failure) { if (error) *error = failure; return NULL; }
                return ((void *(*)(id, SEL, id, NSUInteger, void *, NSError *__autoreleasing *))original)(self, selector, source, options, reflection, error);
            });
            break;
        case 2:
            guarded = imp_implementationWithBlock(^(id self, id source, void (^handler)(id, NSError *)) {
                NSError *failure = encore_shader_error(source);
                if (failure) { encore_later(^{ handler(nil, failure); }); return; }
                ((void (*)(id, SEL, id, id))original)(self, selector, source, handler);
            });
            break;
        default:
            guarded = imp_implementationWithBlock(^(id self, id source, NSUInteger options, void (^handler)(id, id, NSError *)) {
                NSError *failure = encore_shader_error(source);
                if (failure) { encore_later(^{ handler(nil, nil, failure); }); return; }
                ((void (*)(id, SEL, id, NSUInteger, id))original)(self, selector, source, options, handler);
            });
            break;
        }
        class_replaceMethod(device, selector, guarded, method_getTypeEncoding(method));
    }
}

// Metal gets the GPU driver's device class from its bundle with -[NSBundle classNamed:] when the first device is
// created; that class is where pipelines are made. (Image-load callbacks run before the classes are usable.)
__attribute__((constructor)) static void encore_guard_shader_versions(void) {
    SEL selector = @selector(classNamed:);
    Method method = class_getInstanceMethod([NSBundle class], selector);
    Class (*original)(id, SEL, NSString *) = (Class (*)(id, SEL, NSString *))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^Class(id self, NSString *name) {
        Class result = original(self, selector, name);
        static _Atomic int done;
        if (result && !done && class_getInstanceMethod(result, sel_registerName("newRenderPipelineStateWithDescriptor:error:"))
            && !atomic_exchange(&done, 1))
            encore_guard_device(result);
        return result;
    }));
}
