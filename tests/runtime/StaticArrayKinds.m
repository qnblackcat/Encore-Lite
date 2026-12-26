// Which type shims/mobile/StaticArrays.c gives to the arrays a compiler laid out in a program, for both reference counts they come with.
// From 0.4.5 to 0.4.12 it knew only the first, and apps that handed such an array to Objective-C ended (Airbnb, Teams, Goodnotes).
// StaticArrays.swift hands such arrays to Foundation, on the phone.
#import <Foundation/Foundation.h>
#include "../../shims/mobile/StaticArrays.c"

static const void *meta[kKinds]; static int wrong;
static void check(const char *what, uint64_t refcount, const void *elements, uint64_t count, size_t bytes, ElementKind expected) {
    uint64_t *page; if (posix_memalign((void **)&page, 0x4000, 0x4000)) exit(1);
    memset(page, 0, 0x4000);
    page[0] = (uint64_t)(uintptr_t)encoreStaticArrayMeta; page[1] = refcount; page[2] = count; page[3] = count << 1;
    memcpy(page + 4, elements, bytes);
    page[4 + (bytes + 7) / 8] = (uint64_t)(uintptr_t)encoreStaticArrayMeta;        // the next one follows
    retypeSection(page, 0x4000 / 8, meta);
    const void *want = expected ? meta[expected] : encoreStaticArrayMeta;
    const BOOL right = page[0] == (uint64_t)(uintptr_t)want;
    if (!right) wrong++;
    printf("%s %#llx %s\n", right ? "ok   " : "WRONG", refcount >> 32, what);
}
int main(void) {
    meta[kString] = typedStorage(coreMetadata("$sSSN")); meta[kInt] = typedStorage(coreMetadata("$sSiN"));
    meta[kDouble] = typedStorage(coreMetadata("$sSdN")); meta[kFloat] = typedStorage(coreMetadata("$sSfN"));
    for (int i = kString; i < kKinds; i++) if (!meta[i]) return printf("no type for kind %d\n", i), 1;
    const uint64_t strings[] = {0x6e6f727468, 0xe500000000000000, 0x7765, 0xe200000000000000}, ints[] = {2, 3, 5, 7, 11};
    const double doubles[] = {0.5, 1.25, 3}; const float floats[] = {0.5f, 1.25f, 3, 0}, odd[] = {0.1f, 0.2f, 0.3f};
    for (uint64_t count = 0x80000004ffffffff;; count = 0xe0000004ffffffff) {
        check("String", count, strings, 2, sizeof strings, kString); check("Int", count, ints, 5, sizeof ints, kInt);
        check("Double", count, doubles, 3, sizeof doubles, kDouble); check("Float", count, floats, 4, sizeof floats, kFloat);
        check("Float, an odd number", count, odd, 3, sizeof odd, kFloat);
        if (count >> 32 == 0xe0000004) break;
    }
    check("something else's count", 0x0000000300000001, ints, 5, sizeof ints, kUnknown);
    printf(wrong ? "%d wrong\n" : "Static array types passed\n", wrong); return wrong != 0;
}
