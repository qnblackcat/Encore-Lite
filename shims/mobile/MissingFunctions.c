// Calls to functions that iOS 16 lacks return zero instead of crashing.
//
// A rewritten app weak-links every function import iOS 16 does not provide, so
// the slot stays NULL and the first call jumps to address 0. Newer-iOS entry points
// are overwhelmingly small conveniences (feedback, availability queries, accessors,
// builders for features that do not exist here), and returning zero/nil is the
// least harmful answer.
//
// Which slots are safe to fill is decided at rewrite time (scripts/rewrite_app.py):
// a weak import that is only ever *called* through a `__stubs` entry, and whose slot
// no other code loads (an `if (&function)` existence check would), is bound to this
// library's ordinal while staying weak. This library exports no such name, so dyld
// leaves the slot NULL, and here the slots bound to our own ordinal and still NULL
// get a stand-in. Existence-checked functions keep their original provider and stay NULL.
//
// Each filled slot gets its own 8-byte thunk, so a call can be attributed. With
// /private/var/tmp/encore-log-missing present, the first call of each function is
// appended to /private/var/tmp/encore-missing-calls.txt as "<pid> <image> <symbol>".
#include "CompatLibrary.h"
#include "ChainedImports.h"
#include "SectionABI.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { kThunkCount = 4096 };

extern const char encoreMissingThunks[] __asm__("_encoreMissingThunks");

static const char *gNames[kThunkCount];
static const char *gImages[kThunkCount];
extern const char encoreEmptyTupleMetadata[] __asm__("_$sytN");
static uint8_t gSeen[kThunkCount];
static unsigned gUsed;

// Returns the value for x0. A type's metadata accessor (`..Ma`) answers with the empty
// tuple's metadata, so code that builds on the missing type sees a zero-size, complete type.
uintptr_t encoreMissingCalled(unsigned index) {
    static int logging = -1;
    if (index >= kThunkCount) return 0;
    const char *name = gNames[index];
    size_t n = strlen(name);
    uintptr_t result = (n > 2 && !strncmp(name, "_$s", 3) && !strcmp(name + n - 2, "Ma"))
        ? (uintptr_t)(encoreEmptyTupleMetadata + sizeof(void *)) : 0;
    if (gSeen[index]) return result;
    gSeen[index] = 1;
    if (logging < 0) logging = access("/private/var/tmp/encore-log-missing", F_OK) == 0;
    if (!logging) return result;
    int fd = open("/private/var/tmp/encore-missing-calls.txt", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return result;
    dprintf(fd, "%d %s %s\n", getpid(), gImages[index], gNames[index]);
    close(fd);
    return result;
}

typedef struct {
    const struct section_64 *got, *stubs;
    const struct segment_command_64 *linkedit;
    const struct linkedit_data_command *fixups;
    unsigned compatOrdinal;
} ImageInfo;

static void scanCommands(const struct mach_header_64 *mh, ImageInfo *info) {
    unsigned ordinal = 0;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)lc;
            if (!strcmp(seg->segname, SEG_LINKEDIT)) info->linkedit = seg;
            const struct section_64 *sect = (const void *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++)
                if (!strcmp(sect[s].sectname, "__got")) info->got = &sect[s];
                else if (!strcmp(sect[s].sectname, "__stubs")) info->stubs = &sect[s];
        } else if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) {
            info->fixups = (const void *)lc;
        } else if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB ||
                   lc->cmd == LC_LOAD_UPWARD_DYLIB || lc->cmd == LC_LAZY_LOAD_DYLIB) {
            ordinal++;
            const struct dylib_command *dl = (const void *)lc;
            if (encoreIsCompatLibrary((const char *)lc + dl->dylib.name.offset)) info->compatOrdinal = ordinal;
        }
    }
}

// Mirrors scripts/rewrite_app.py (plain_function_name, STAND_IN_MODULES): an app rewritten by
// an earlier version may carry bindings that no longer qualify.
static bool eligible(const char *name, bool relinked) {
    size_t n = strlen(name);
    if (relinked && strncmp(name, "_$s", 3)) return strncmp(name, "_OBJC_", 6) != 0;   // C functions
    if (strncmp(name, "_$s", 3)) return false;
    if (strstr(name, "YaF") || strstr(name, "YaK") || strstr(name, "YaA")) return false;
    static const char *const nonFunction[] = {"Mn", "Mp", "Mc", "MV", "VN", "ON", "CN", "WP", "Wl", "Tl", "Tq",
                                              "Tn", "QOMQ", "Mo", "MF", "Ml", "TL", "Tb", "Tu", "vM", "vr"};
    for (size_t i = 0; i < sizeof nonFunction / sizeof *nonFunction; i++) {
        size_t m = strlen(nonFunction[i]);
        if (n >= m && !strcmp(name + n - m, nonFunction[i])) return false;
    }
    static const char *const modules[] = {"SwiftUI", "SwiftUICore", "UIKit", "Foundation", "CoreGraphics", "Combine",
                                          "Swift", "Observation", "StoreKit"};
    const char *p = name + 3;
    if (relinked) return true;                  // Apple frameworks relinked from iOS 27 (EncoreModern)
    if (*p == 's' || *p == 'S') return true;  // standard library
    char *end;
    unsigned long length = strtoul(p, &end, 10);
    if (end == p) return false;
    for (size_t i = 0; i < sizeof modules / sizeof *modules; i++)
        if (strlen(modules[i]) == length && !strncmp(end, modules[i], length)) return true;
    return false;
}

// GOT slot (unslid vmaddr) an `adrp x16; ldr x16, [x16, #off]; br x16` stub loads.
static uint64_t stubSlot(uint64_t stubAddr, const uint32_t *code) {
    uint32_t adrp = code[0], ldr = code[1];
    if ((adrp & 0x9f00001f) != 0x90000010 || (ldr & 0xffc003ff) != 0xf9400210) return 0;
    int64_t imm = ((int64_t)((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3)) << 12;
    if (imm & (1LL << 32)) imm -= 1LL << 33;
    return ((stubAddr & ~0xfffULL) + imm) + ((ldr >> 10) & 0xfff) * 8;
}

static void fillMissingFunctions(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const void *)header;
    ImageInfo info = {0};
    scanCommands(mh, &info);
    if (!info.compatOrdinal || !info.got || !info.linkedit || !info.fixups) return;

    const char *base = (const char *)(info.linkedit->vmaddr + slide - info.linkedit->fileoff);
    const struct dyld_chained_fixups_header *fh = (const void *)(base + info.fixups->dataoff);
    if (!chainedImportSize(fh)) return;
    const char *symbols = (const char *)fh + fh->symbols_offset;

    // Diagnostic: with /private/var/tmp/encore-log-missing-all present, every weak function
    // import that is called through a stub and still NULL gets a thunk (so the first call of
    // each is logged), whatever its module. Only for finding which function an app needs.
    static int all = -1;
    if (all < 0) all = access("/private/var/tmp/encore-log-missing-all", F_OK) == 0;

    // Cheap first pass: does any weak import point at this library at all?
    bool any = all;
    for (uint32_t i = 0; i < fh->imports_count && !any; i++) {
        ChainedImport imp = chainedImport(fh, i);
        any = imp.weak_import && imp.lib_ordinal == info.compatOrdinal;
    }
    if (!any) return;

    Dl_info dl;
    if (!dladdr(header, &dl) || !dl.dli_fname) return;
    unsigned long selfixSize = 0;
    bool relinked = getsectiondata(mh, "__DATA_DIRTY", "__encore_selfix", &selfixSize) != NULL;
    uint64_t count = info.got->size / 8;
    uint64_t *original = calloc(count, 8);
    if (!original) return;
    int fd = open(dl.dli_fname, O_RDONLY);
    bool ok = fd >= 0 && pread(fd, original, count * 8, info.got->offset) == (ssize_t)(count * 8);
    if (fd >= 0) close(fd);
    if (ok) {
        const char *image = strrchr(dl.dli_fname, '/');
        image = image ? image + 1 : dl.dli_fname;
        uint64_t *got = (uint64_t *)(info.got->addr + slide);
        bool *called = all && info.stubs ? calloc(count, 1) : NULL;
        if (called) {
            const uint32_t *code = (const uint32_t *)(info.stubs->addr + slide);
            for (uint64_t off = 0; off + 12 <= info.stubs->size; off += 12) {
                uint64_t slot = stubSlot(info.stubs->addr + off, code + off / 4);
                if (slot >= info.got->addr && slot < info.got->addr + info.got->size)
                    called[(slot - info.got->addr) / 8] = true;
            }
        }
        for (uint64_t i = 0; i < count; i++) {
            uint64_t raw = original[i];
            if (!(raw >> 63) || got[i]) continue;
            uint32_t ordinal = raw & 0xffffff;
            if (ordinal >= fh->imports_count) continue;
            ChainedImport imp = chainedImport(fh, ordinal);
            if (gUsed >= kThunkCount || !imp.weak_import) continue;
#ifndef ENCORE_MODERN
            // WeakAvailability supplies this initializer and its matching
            // metadata together. A generic thunk would hide the missing slot.
            if (!strcmp(symbols + imp.name_offset, LEGACY_SECTION SECTION_CREATE)) continue;
#endif
            bool diag = called && called[i] && strncmp(symbols + imp.name_offset, "_OBJC_", 6);
            if (!diag && (imp.lib_ordinal != info.compatOrdinal || !eligible(symbols + imp.name_offset, relinked))) continue;
            if (diag && strlen(symbols + imp.name_offset) > 3 && !strncmp(symbols + imp.name_offset, "_$s", 3)) {
                const char *n = symbols + imp.name_offset; size_t l = strlen(n);
                const char *t = n + l - 2;
                if (!strcmp(t, "Mn") || !strcmp(t, "Tu")) continue;
            }
            gNames[gUsed] = symbols + imp.name_offset;
            gImages[gUsed] = image;
            vm_protect(mach_task_self(), (vm_address_t)&got[i], 8, false, VM_PROT_READ | VM_PROT_WRITE);
            got[i] = (uint64_t)(uintptr_t)(encoreMissingThunks + 8 * gUsed);
            gUsed++;
        }
        free(called);
    }
    free(original);
}

__attribute__((constructor))
static void installMissingFunctions(void) {
    _dyld_register_func_for_add_image(fillMissingFunctions);
}

// Swift 6 coroutine accessors (`_read`/`_modify` in the yield-once-2 convention) allocate their
// frame through this runtime function. iOS 16's runtime has no such entry point. The frame is freed
// with the ordinary heap deallocator, so plain malloc is a faithful implementation.
__attribute__((visibility("default")))
void *swift_coroFrameAlloc(size_t size, uint32_t allocatorId) {
    (void)allocatorId;
    return malloc(size ? size : 1);
}
