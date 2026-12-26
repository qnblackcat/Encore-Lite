// ElleKit's function hook, from wherever the jailbreak keeps it: /usr/lib when rootful, below /var/jb when rootless, below a folder
// with a random name on RootHide. The patcher notes that folder next to the library in the app.
#pragma once
#include <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef void (*EncoreHookFunction)(void *target, void *replacement, void **original);

static inline void *encoreOpenHookLibrary(const char *root) {
    static const char *const names[] = {"libellekit.dylib", "libsubstrate.dylib"};      // the second: what other hook libraries answer to
    char path[1200];
    for (size_t i = 0; i < 2; i++) {
        snprintf(path, sizeof path, "%s/usr/lib/%s", root, names[i]);
        void *kit = dlopen(path, RTLD_LAZY);
        if (kit && dlsym(kit, "MSHookFunction")) return kit;
    }
    return NULL;
}

// On RootHide with iOS 16.3 the name led to data (issue 37). Calling that ends the app; without hooks most of it works.
static inline int encoreIsCode(const void *address) {
    vm_address_t at = (vm_address_t)address; vm_size_t size = 0; natural_t depth = 64;
    vm_region_submap_info_data_64_t info; mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (vm_region_recurse_64(mach_task_self(), &at, &size, &depth, (vm_region_recurse_info_t)&info, &count)) return 1;     // not known
    return at <= (vm_address_t)address && (info.protection & VM_PROT_EXECUTE) != 0;
}

static inline EncoreHookFunction encoreHookFunction(void) {
    static EncoreHookFunction found;
    if (found) return found;
    // encore-patch only looks up names in these libraries. A jailbreak may not let it change system code, and ElleKit then crashed (issue 26).
    if (!strcmp(getprogname(), "encore-patch")) return NULL;
    if (!access("/private/var/tmp/encore-no-hooks", F_OK)) return NULL;     // diagnostic: as in an app without tweak injection
    void *kit = encoreOpenHookLibrary("");
    if (!kit) kit = encoreOpenHookLibrary("/var/jb");
    Dl_info own;
    if (!kit && dladdr((const void *)encoreHookFunction, &own) && own.dli_fname) {
        char note[1200], root[1024];
        const char *slash = strrchr(own.dli_fname, '/');
        snprintf(note, sizeof note, "%.*s/jailbreak-root", slash ? (int)(slash - own.dli_fname) : 0, own.dli_fname);
        int file = open(note, O_RDONLY | O_CLOEXEC);
        ssize_t length = file < 0 ? 0 : read(file, root, sizeof root - 1);
        if (file >= 0) close(file);
        if (length > 0) {
            root[length] = 0;
            kit = encoreOpenHookLibrary(root);
        }
    }
    // Loaded already, whatever its name is.
    void *function = kit ? dlsym(kit, "MSHookFunction") : dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (function && encoreIsCode(function)) found = (EncoreHookFunction)function;
    return found;
}
