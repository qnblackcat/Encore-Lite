// Missing C/Objective-C data constants read as zero.
//
// A rewritten app weak-links every import iOS 16 lacks. For functions that is
// the best available outcome (the call only crashes if made), but for data
// constants such as UIAccessibilityTraitToggleButton or a notification name,
// the app crashes as soon as it *reads* the value through the NULL address.
// Newer-iOS constants are overwhelmingly integers, strings and keys for
// features that don't exist here, so zero (0, nil) is the natural value.
//
// For each image that loads EncoreApps16, the original GOT entries are decoded
// from the file on disk (dyld has overwritten the chains in memory). A weak
// import that is still NULL, is not a Swift or Objective-C class symbol, and is
// not called through a __stubs entry is pointed at a zero-filled block.
//
// What the system library (libSystem) lacks are functions, and code asks for them by comparing with NULL. Those stay NULL.
#include "CompatLibrary.h"
#include "ChainedImports.h"
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void *encorePlaceholderClass(const char *className);
static const uint64_t kZeroData[512] __attribute__((aligned(16)));


// Constants that are NSString * by Apple's naming conventions (keys, notification and attribute names,
// URL strings, error domains). Reading nil there is not "no value": apps put the constant into array
// and dictionary literals, which throw on nil. Such a constant reads as a string holding its own name.
static bool looksLikeStringConstant(const char *name) {
    static const char *const suffixes[] = {"URLString", "Key", "Notification", "Name", "Attribute", "Domain",
                                           "Identifier", "Keys"};
    static const char *const prefixes[] = {"_UIAccessibilityPriority", "_UIAccessibilitySpeechAttribute"};
    size_t n = strlen(name);
    for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
        if (!strncmp(name, prefixes[i], strlen(prefixes[i]))) return true;
    for (size_t i = 0; i < sizeof suffixes / sizeof *suffixes; i++) {
        size_t m = strlen(suffixes[i]);
        if (n > m + 1 && !strcmp(name + n - m, suffixes[i])) return true;
    }
    return false;
}

typedef struct {
    const struct section_64 *got, *stubs, *classrefs;
    const struct segment_command_64 *linkedit;
    const struct linkedit_data_command *fixups;
    unsigned systemOrdinal;
    bool usesCompat;
} ImageInfo;

static void scanCommands(const struct mach_header_64 *mh, ImageInfo *info) {
    unsigned ordinal = 0;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)lc;
            if (!strcmp(seg->segname, SEG_LINKEDIT)) info->linkedit = seg;
            const struct section_64 *sect = (const void *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++) {
                if (!strcmp(sect[s].sectname, "__got")) info->got = &sect[s];
                else if (!strcmp(sect[s].sectname, "__stubs")) info->stubs = &sect[s];
                else if (!strncmp(sect[s].sectname, "__objc_classrefs", 16)) info->classrefs = &sect[s];
            }
        } else if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) {
            info->fixups = (const void *)lc;
        } else if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB ||
                   lc->cmd == LC_LOAD_UPWARD_DYLIB || lc->cmd == LC_LAZY_LOAD_DYLIB) {
            const struct dylib_command *dl = (const void *)lc;
            const char *name = (const char *)lc + dl->dylib.name.offset;
            ordinal++;
            if (!strcmp(name, "/usr/lib/libSystem.B.dylib")) info->systemOrdinal = ordinal;
            if ((lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB) && encoreIsCompatLibrary(name)) info->usesCompat = true;
        }
    }
}

// GOT slot (unslid vmaddr) an `adrp x16; ldr x16, [x16, #off]; br x16` stub loads.
static uint64_t stubSlot(uint64_t stubAddr, const uint32_t *code) {
    uint32_t adrp = code[0], ldr = code[1];
    if ((adrp & 0x9f00001f) != 0x90000010 || (ldr & 0xffc003ff) != 0xf9400210) return 0;
    int64_t imm = ((int64_t)((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3)) << 12;
    if (imm & (1LL << 32)) imm -= 1LL << 33;
    return ((stubAddr & ~0xfffULL) + imm) + ((ldr >> 10) & 0xfff) * 8;
}

static void zeroMissingData(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const void *)header;
    ImageInfo info = {0};
    scanCommands(mh, &info);
    if (info.usesCompat) encorePrepareImage(header, slide);
    if (!info.usesCompat || !info.got || !info.linkedit || !info.fixups) return;

    const char *base = (const char *)(info.linkedit->vmaddr + slide - info.linkedit->fileoff);
    const struct dyld_chained_fixups_header *fh = (const void *)(base + info.fixups->dataoff);
    if (!chainedImportSize(fh)) return;
    const char *symbols = (const char *)fh + fh->symbols_offset;

    Dl_info dl;
    if (!dladdr(header, &dl) || !dl.dli_fname) return;
    uint64_t count = info.got->size / 8;
    uint64_t *original = calloc(count, 8);
    if (!original) return;
    int fd = open(dl.dli_fname, O_RDONLY);
    bool ok = fd >= 0 && pread(fd, original, count * 8, info.got->offset) == (ssize_t)(count * 8);
    if (fd >= 0) close(fd);
    if (!ok) { free(original); return; }

    bool *called = calloc(count, 1);
    if (called && info.stubs) {
        const uint32_t *code = (const uint32_t *)(info.stubs->addr + slide);
        for (uint64_t off = 0; off + 12 <= info.stubs->size; off += 12) {
            uint64_t slot = stubSlot(info.stubs->addr + off, code + off / 4);
            if (slot >= info.got->addr && slot < info.got->addr + info.got->size)
                called[(slot - info.got->addr) / 8] = true;
        }
    }

    uint64_t *got = (uint64_t *)(info.got->addr + slide);
    for (uint64_t i = 0; i < count; i++) {
        uint64_t raw = original[i];
        if (!(raw >> 63) || got[i] || (called && called[i])) continue;  // not a bind, resolved, or a function
        uint32_t ordinal = raw & 0xffffff;
        if (ordinal >= fh->imports_count) continue;
        ChainedImport imp = chainedImport(fh, ordinal);
        if (!imp.weak_import || (info.systemOrdinal && imp.lib_ordinal == info.systemOrdinal)) continue;
        const char *name = symbols + imp.name_offset;
        if (!strncmp(name, "_OBJC_CLASS_$_", 14)) {
            // The class reference itself: a placeholder class keeps `[X class]` and collections of
            // such classes valid, where nil would crash them.
            void *cls = encorePlaceholderClass(name + 14);
            if (cls) {
                vm_protect(mach_task_self(), (vm_address_t)&got[i], 8, false, VM_PROT_READ | VM_PROT_WRITE);
                got[i] = (uint64_t)(uintptr_t)cls;
            }
            continue;
        }
        if (!strncmp(name, "_$s", 3) || !strncmp(name, "_OBJC_", 6)) continue;
        vm_protect(mach_task_self(), (vm_address_t)&got[i], 8, false, VM_PROT_READ | VM_PROT_WRITE);
        uint64_t *cell = (uint64_t *)kZeroData;
        if (looksLikeStringConstant(name)) {
            uint64_t *own = calloc(1, 8);
            CFStringRef value = CFStringCreateWithCString(kCFAllocatorDefault, name + 1, kCFStringEncodingUTF8);
            if (own && value) { *own = (uint64_t)(uintptr_t)value; cell = own; }
        }
        got[i] = (uint64_t)(uintptr_t)cell;
    }
    free(called);
    free(original);

    // `[X class]` references live in __objc_classrefs, not the GOT.
    if (info.classrefs) {
        uint64_t n = info.classrefs->size / 8;
        uint64_t *raws = calloc(n, 8);
        int cfd = open(dl.dli_fname, O_RDONLY);
        bool cok = raws && cfd >= 0 && pread(cfd, raws, n * 8, info.classrefs->offset) == (ssize_t)(n * 8);
        if (cfd >= 0) close(cfd);
        uint64_t *refs = (uint64_t *)(info.classrefs->addr + slide);
        for (uint64_t i = 0; cok && i < n; i++) {
            if (!(raws[i] >> 63) || refs[i]) continue;
            uint32_t ordinal = raws[i] & 0xffffff;
            if (ordinal >= fh->imports_count) continue;
            ChainedImport imp = chainedImport(fh, ordinal);
            if (!imp.weak_import) continue;
            const char *name = symbols + imp.name_offset;
            if (strncmp(name, "_OBJC_CLASS_$_", 14)) continue;
            void *cls = encorePlaceholderClass(name + 14);
            if (!cls) continue;
            vm_protect(mach_task_self(), (vm_address_t)&refs[i], 8, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            refs[i] = (uint64_t)(uintptr_t)cls;
        }
        free(raws);
    }
}

__attribute__((constructor))
static void installMissingDataZeroing(void) {
    _dyld_register_func_for_add_image(zeroMissingData);
}
