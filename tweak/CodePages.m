// In Encore16.dylib and Encore17.dylib. The patcher binds an app's vm_remap() to this (kRenamed in patcher/rewrite.cpp; the name
// has to fit in place of the old one).
//
// libffi makes functions at run time by mapping a page of its own code a second time. In an app signed on the phone iOS gives that
// second mapping without the right to run (iOS 17 even says that it has it), and the app stops when it calls such a function:
// Gmail did when mail came in. A copy of the page may run, as the jailbreak allows changed code.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <string.h>

static BOOL runs(vm_address_t address) {
    vm_size_t size = 0;
    natural_t depth = 0;
    struct vm_region_submap_info_64 info;
    for (;;) {
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        vm_address_t start = address;
        if (vm_region_recurse_64(mach_task_self(), &start, &size, &depth, (vm_region_recurse_info_t)&info, &count) || start > address) return NO;
        if (!info.is_submap) return (info.protection & VM_PROT_EXECUTE) != 0;
        depth++;
    }
}

__attribute__((visibility("default")))
kern_return_t encremap(vm_map_t to, vm_address_t *address, vm_size_t size, vm_address_t mask, int flags, vm_map_t from, vm_address_t source,
                       boolean_t copy, vm_prot_t *now, vm_prot_t *most, vm_inherit_t inheritance) {
    kern_return_t result = vm_remap(to, address, size, mask, flags, from, source, copy, now, most, inheritance);
    if (result || !size || to != mach_task_self() || from != to || !runs(source) || runs(*address)) return result;
    vm_address_t page = trunc_page(*address), code = trunc_page(source);
    size = round_page(source + size) - code;
    if ((result = vm_allocate(to, &page, size, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE))) return result;
    memcpy((void *)page, (const void *)code, size);
    if ((result = vm_protect(to, page, size, false, VM_PROT_READ | VM_PROT_EXECUTE))) {
        vm_deallocate(to, page, size);
        return result;
    }
    sys_icache_invalidate((void *)page, size);
    *now = *most = VM_PROT_READ | VM_PROT_EXECUTE;
    return KERN_SUCCESS;
}

// Stand-ins for functions that this iOS lacks, in a program that chained.cpp converted. MissingFunctions.c does the same for the others:
// a type's metadata accessor answers with the empty tuple, a complete type of no size, and the rest with zero.
typedef struct { const void *value; uintptr_t state; } Answer;
__attribute__((visibility("default"))) Answer encNothing(void) { return (Answer){0}; }
__attribute__((visibility("default"))) Answer encNoType(void) {
    static const char *metadata;
    if (!metadata) metadata = dlsym(RTLD_DEFAULT, "$sytN");
    return (Answer){metadata ? metadata + sizeof(void *) : NULL, 0};
}
