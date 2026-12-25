// The shared compatibility library a rewritten image links: EncoreApps16 (iOS 16 SwiftUI path) or
// EncoreModern16 (EncoreModern path, iOS 27 SwiftUI under /usr/lib/encore27). Load-time fixups in this
// library act only on images that link one of them.
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// By file name: it is in /usr/lib, or in the app (@loader_path/...) when the jailbreak is rootless.
static inline bool encoreIsCompatLibrary(const char *path) {
    const char *slash = strrchr(path, '/'), *name = slash ? slash + 1 : path;
    return !strcmp(name, "EncoreApps16.dylib") || !strcmp(name, "EncoreModern16.dylib");
}

// Whether an image inside an app's bundle is one of ours, put there by tweak/patcher: not the app's own code.
static inline bool encoreIsEmbedded(const char *path) {
    return strstr(path, "/Frameworks/encore-lite/") != NULL || strstr(path, "/Frameworks/e/") != NULL;
}

// EncoreModern: registers a relinked image's method-list selector slots (shims/modern/runtime/ModernImages.c).
// Callbacks that may realize an image's classes call it first; absent from the iOS 16 SwiftUI build.
struct mach_header;
extern void encoreRegisterSelectorSlots(const struct mach_header *mh, intptr_t slide) __attribute__((weak_import));
static inline void encorePrepareImage(const struct mach_header *mh, intptr_t slide) {
    if (encoreRegisterSelectorSlots) encoreRegisterSelectorSlots(mh, slide);
}
