// Give compiler-emitted static arrays a real element type.
//
// Swift 6 emits array literals of constants (["a", "b"], [1, 2, 3]) as
// statically initialized objects whose class is the non-generic
// __StaticArrayStorage. iOS 16 has no such class, so EncoreApps16 exports a
// stand-in that is a copy of _ContiguousArrayStorage<AnyObject>. Ordinary array
// operations are generic over Element and never look at the object's class, but
// bridging to NSArray (JSON, UserDefaults, notifications, ...) asks the storage
// object itself to bridge its elements, and a storage of AnyObject reads 16-byte
// Strings or 8-byte numbers as object pointers.
//
// At image load, find each static array object in a rewritten image, infer its
// element type from its contents (String, Int, Double or Float; anything else is
// left alone) and point its class at the matching _ContiguousArrayStorage<Element>.
#include "CompatLibrary.h"
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

typedef struct { const void *value; size_t state; } MetadataResponse;

extern const char encoreStaticArrayMeta[] __asm__("_$ss20__StaticArrayStorageCN");

enum { kHeaderWords = 4 };
// The refcount is written into the object, or, in an app that also runs on older systems, bound to __swiftImmortalRefCount, which
// the compatibility library defines with two more bits set (scripts/build_missing.py).
static bool isImmortal(uint64_t refcount) { return refcount >> 32 == 0xe0000004 || refcount >> 32 == 0x80000004; }

static const void *typedStorage(const void *elementMetadata) {
    static MetadataResponse (*getGeneric)(size_t, const void *const *, const void *);
    static const void *descriptor;
    if (!getGeneric) {
        void *core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
        if (!core) return NULL;
        getGeneric = (MetadataResponse (*)(size_t, const void *const *, const void *))dlsym(core, "swift_getGenericMetadata");
        descriptor = dlsym(core, "$ss23_ContiguousArrayStorageCMn");
    }
    if (!getGeneric || !descriptor || !elementMetadata) return NULL;
    const void *args[1] = {elementMetadata};
    return getGeneric(0, args, descriptor).value;
}

static const void *coreMetadata(const char *symbol) {
    void *core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
    return core ? dlsym(core, symbol) : NULL;
}

// Swift String literal bits: immortal large (top nibble 8) or small (top nibble 0xE).
static bool looksLikeString(const uint64_t *e) {
    uint64_t countAndFlags = e[0], object = e[1];
    unsigned discriminator = (unsigned)(object >> 60);
    if (discriminator == 0x8) {
        uint64_t pointer = object & 0x0fffffffffffffffULL;
        uint64_t count = countAndFlags & 0x0000ffffffffffffULL;
        return pointer > 0x100000000ULL && (countAndFlags >> 60) >= 0x8 && count > 0 && count < (1u << 24);
    }
    return discriminator == 0xE;
}

typedef enum { kUnknown, kString, kInt, kDouble, kFloat, kKinds } ElementKind;

static bool isStringArray(const uint64_t *elements, uint64_t count) {
    for (uint64_t i = 0; i < count; i++)
        if (!looksLikeString(elements + 2 * i)) return false;
    return true;
}

static ElementKind numericKind(const uint64_t *elements, uint64_t count) {
    bool anyNonzero = false, allDouble = true, allSmallInt = true;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t v = elements[i];
        if (!v) continue;
        anyNonzero = true;
        unsigned exponent = (unsigned)((v >> 52) & 0x7ff);
        if (exponent < 0x3b0 || exponent > 0x440) allDouble = false;
        int64_t signedValue = (int64_t)v;
        if (signedValue > (1LL << 47) || signedValue < -(1LL << 47)) allSmallInt = false;
    }
    if (anyNonzero && allDouble) return kDouble;
    if (allSmallInt) return kInt;
    return kUnknown;
}

// Elements of 4 bytes, for arrays numericKind does not know. All are plausible Floats, the padding is zero, and a pointer follows (the
// next static object): the elements of an array of points or other structures would go on there.
static bool isFloatArray(const uint64_t *elements, uint64_t count, uint64_t wordsLeft) {
    const uint64_t words = (count + 1) / 2;
    if (words >= wordsLeft) return false;
    const uint32_t *values = (const uint32_t *)elements;
    bool anyNonzero = false;
    for (uint64_t i = 0; i < count; i++) {
        if (!values[i]) continue;
        unsigned exponent = (values[i] >> 23) & 0xff;
        if (exponent < 0x60 || exponent > 0x98) return false;
        anyNonzero = true;
    }
    if (!anyNonzero || ((count & 1) && values[count])) return false;
    return elements[words] >= 0x100000000ULL && elements[words] < (1ULL << 40);
}

static void makeWritable(void *address) {
    vm_address_t page = (vm_address_t)address & ~(vm_address_t)0x3fff;
    vm_protect(mach_task_self(), page, 0x4000, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
}

static void retypeSection(uint64_t *words, size_t nwords, const void *meta[kKinds]) {
    for (size_t i = 0; i + kHeaderWords <= nwords; i++) {
        if (words[i] != (uint64_t)(uintptr_t)encoreStaticArrayMeta) continue;
        uint64_t refcount = words[i + 1], count = words[i + 2], capacity = words[i + 3] >> 1;
        if (!isImmortal(refcount) || count == 0 || count > capacity || capacity > (1u << 24)) continue;
        const uint64_t *elements = words + i + kHeaderWords;
        ElementKind kind = kUnknown;
        if (i + kHeaderWords + count * 2 <= nwords && isStringArray(elements, count)) kind = kString;
        else if (i + kHeaderWords + count <= nwords) kind = numericKind(elements, count);
        if (kind == kUnknown && isFloatArray(elements, count, nwords - i - kHeaderWords)) kind = kFloat;
        if (kind == kUnknown || !meta[kind]) continue;
        makeWritable(&words[i]);
        words[i] = (uint64_t)(uintptr_t)meta[kind];
    }
}

static void retypeStaticArrays(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const void *)header;
    bool usesCompat = false;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB) {
            const struct dylib_command *dl = (const void *)lc;
            if (encoreIsCompatLibrary((const char *)lc + dl->dylib.name.offset)) usesCompat = true;
        }
    }
    if (!usesCompat) return;

    const void *meta[kKinds] = {0};
    meta[kString] = typedStorage(coreMetadata("$sSSN"));
    meta[kInt] = typedStorage(coreMetadata("$sSiN"));
    meta[kDouble] = typedStorage(coreMetadata("$sSdN"));
    meta[kFloat] = typedStorage(coreMetadata("$sSfN"));

    lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *seg = (const void *)lc;
        if (strncmp(seg->segname, "__DATA", 6)) continue;
        const struct section_64 *sect = (const void *)(seg + 1);
        for (uint32_t s = 0; s < seg->nsects; s++) {
            uint32_t type = sect[s].flags & SECTION_TYPE;
            if (type == S_ZEROFILL || type == S_GB_ZEROFILL || type == S_THREAD_LOCAL_ZEROFILL) continue;
            if (!strcmp(sect[s].sectname, "__got") || !strncmp(sect[s].sectname, "__objc", 6) ||
                !strcmp(sect[s].sectname, "__auth_got") || !strcmp(sect[s].sectname, "__la_symbol_ptr")) continue;
            uint64_t *words = (uint64_t *)(sect[s].addr + slide);
            size_t nwords = sect[s].size / 8;
            retypeSection(words, nwords, meta);
        }
    }
}

__attribute__((constructor))
static void installStaticArrayRetyping(void) {
    _dyld_register_func_for_add_image(retypeStaticArrays);
}
