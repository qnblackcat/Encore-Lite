// Register a placeholder for each Objective-C class a rewritten app imports
// but this iOS version does not have (e.g. HKStateOfMind on iOS 16).
//
// Swift resolves `[HKStateOfMind]` and similar mangled type names by looking
// the class up by name. A missing class yields NULL metadata, and the runtime
// then crashes instantiating `Array<NULL>` before any app code can check
// availability. A named NSObject subclass gives the type a valid identity.
// The app's direct class references were bound by dyld before this runs, so
// they stay nil and messaging the class still does nothing, as before.
//
// Only images that load EncoreApps16 (rewritten apps) are scanned, and only
// names with no existing class are registered.
#import <Foundation/Foundation.h>
#include "CompatLibrary.h"
#include "ChainedImports.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <string.h>

static const char kClassPrefix[] = "_OBJC_CLASS_$_";

// Messages a placeholder does not implement answer zero/nil, the way messaging the nil class
// did before placeholders were bound to the app's own class references.
static uintptr_t encoreZeroReply(id self, SEL _cmd) { return 0; }

@interface EncorePlaceholderRoot : NSObject
@end
@implementation EncorePlaceholderRoot
+ (BOOL)resolveClassMethod:(SEL)sel {
    class_addMethod(object_getClass(self), sel, (IMP)encoreZeroReply, "Q@:");
    return YES;
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    class_addMethod(self, sel, (IMP)encoreZeroReply, "Q@:");
    return YES;
}
@end

// The placeholder for a class this iOS lacks (created if the scan below has not reached it yet).
__attribute__((visibility("default"))) Class encorePlaceholderClass(const char *className) {
    Class existing = objc_lookUpClass(className);
    if (existing) return existing;
    Class placeholder = objc_allocateClassPair([EncorePlaceholderRoot class], className, 0);
    if (placeholder) objc_registerClassPair(placeholder);
    return placeholder ?: objc_lookUpClass(className);
}

static void registerPlaceholders(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const void *)header;
    const struct load_command *lc = (const void *)(mh + 1);
    const struct segment_command_64 *linkedit = NULL;
    const struct linkedit_data_command *fixups = NULL;
    BOOL usesCompat = NO;
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)lc;
            if (!strcmp(seg->segname, SEG_LINKEDIT)) linkedit = seg;
        } else if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) {
            fixups = (const void *)lc;
        } else if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB) {
            const struct dylib_command *dl = (const void *)lc;
            if (encoreIsCompatLibrary((const char *)lc + dl->dylib.name.offset)) usesCompat = YES;
        }
    }
    if (!usesCompat || !linkedit || !fixups) return;
    encorePrepareImage(header, slide);

    const char *base = (const char *)(linkedit->vmaddr + slide - linkedit->fileoff);
    const struct dyld_chained_fixups_header *fh = (const void *)(base + fixups->dataoff);
    const char *symbols = (const char *)fh + fh->symbols_offset;
    if (!chainedImportSize(fh)) return;
    size_t prefix = sizeof kClassPrefix - 1;
    for (uint32_t i = 0; i < fh->imports_count; i++) {
        const char *name = symbols + chainedImport(fh, i).name_offset;
        if (strncmp(name, kClassPrefix, prefix)) continue;
        const char *className = name + prefix;
        // A class some loaded image exports is not missing. dlsym sees images of the current load batch that
        // libobjc has not mapped yet (objc_lookUpClass would not, and would register a duplicate placeholder),
        // and it does not realize classes before the images' load-time fixups have run.
        if (dlsym(RTLD_DEFAULT, name + 1)) continue;
        if (objc_lookUpClass(className)) continue;
        encorePlaceholderClass(className);
    }
}

__attribute__((constructor))
static void installMissingClassPlaceholders(void) {
    _dyld_register_func_for_add_image(registerPlaceholders);
}
