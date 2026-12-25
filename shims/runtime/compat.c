#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <pthread.h>
#include <objc/runtime.h>
#include <unistd.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <execinfo.h>
#include "../common/ElleKit.h"

// Some local baseline objects call these diagnostics. In regular builds
// they must never inspect arbitrary arguments, write to disk or redirect stderr.
void encore_dbg2(const char *tag, void *a, void *b) {}
uint64_t encore_stub_hit(uint32_t id) { return 0; }

void *g_encore_orig_bridge = 0;
extern void *encore_get_contig_metadata(void);
__attribute__((constructor))
static void encore_init_static_array_meta(void) {
    extern unsigned char encore_static_array_meta[512] __asm__("_$ss20__StaticArrayStorageCN");
    void *dst = (void *)encore_static_array_meta;
    void *src = encore_get_contig_metadata();
    if (dst && src) {
        memcpy(dst, src, 512);
    }
    void *fh = dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_LAZY);
    void *orig = fh ? dlsym(fh, "$sSa10FoundationE19_bridgeToObjectiveCSo7NSArrayCyF") : 0;
    if (!orig) orig = dlsym(RTLD_DEFAULT, "$sSa10FoundationE19_bridgeToObjectiveCSo7NSArrayCyF");
    g_encore_orig_bridge = orig;
}

typedef struct encore_qent { void *q; void *w; struct encore_qent *next; } encore_qent;
static pthread_mutex_t g_qmu = PTHREAD_MUTEX_INITIALIZER;
static encore_qent *g_qhead = 0;
void *encore_queue_put_if_absent(void *q, void *w) {
    pthread_mutex_lock(&g_qmu);
    for (encore_qent *e = g_qhead; e; e = e->next) {
        if (e->q == q) { void *old = e->w; pthread_mutex_unlock(&g_qmu); return old; }
    }
    encore_qent *e = (encore_qent *)malloc(sizeof(encore_qent));
    e->q = q; e->w = w; e->next = g_qhead; g_qhead = e;
    pthread_mutex_unlock(&g_qmu);
    return w;
}

// Resolve the original runtime entry point in libswiftCore itself: this
// library also defines some of these names to wrap them for rewritten apps.
static void *old_sym(const char *name) {
    static void *core;
    if (!core) core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
    void *fn = core ? dlsym(core, name) : NULL;
    return fn ? fn : dlsym(RTLD_DEFAULT, name);
}

// ---------------------------------------------------------------------------
// Swift 6 compilers reference Objective-C protocols in mangled names with
// symbolic-reference kind 0x0c. iOS 16's demangler only knows kinds 0x01-0x0b
// and returns NULL for the whole type, so `any SomeObjCProtocol` (and every
// type containing it) fails to resolve. Rewrite such references to a kind 0x01
// reference to a synthetic `__C` protocol descriptor (enc_protocol_descriptor).
//
// iOS 16 only accepts 4-byte relative symbolic references, so a translated
// copy must stay within +/-2 GB of everything it references: copies are
// allocated from arenas mapped next to the original name. Each translation is
// cached for the life of the process (the names are static image data), so a
// nested lookup on the same thread never invalidates an outer one.

#include <mach/mach.h>
#include <mach-o/loader.h>
#include <os/log.h>
#include <unistd.h>
#include <sys/mman.h>

#define ENC_REL_LIMIT ((intptr_t)0x7f000000)

typedef struct enc_arena { char *base, *next, *end; struct enc_arena *link; } enc_arena;
typedef struct enc_entry { const char *key; size_t len; const char *value; size_t vlen; struct enc_entry *link; } enc_entry;
static pthread_mutex_t g_mangle_mu = PTHREAD_MUTEX_INITIALIZER;
static enc_arena *g_arenas;
static enc_entry *g_mangle_table[1024];

static int enc_in_range(const void *a, const void *b) {
    intptr_t d = (intptr_t)a - (intptr_t)b;
    return d > -ENC_REL_LIMIT && d < ENC_REL_LIMIT;
}

// An unused hole between two segments of the image containing `near`, big enough for `size` bytes and clear of
// earlier arenas. A relinked framework keeps the shared cache's segment spacing: it reserves over 1 GB of which
// these holes are never used, and the loaded frameworks together can leave no other address in range free.
static char *enc_image_hole(const void *near, size_t size) {
    Dl_info di;
    if (!dladdr(near, &di) || !di.dli_fbase) return NULL;
    const struct mach_header_64 *mh = di.dli_fbase;
    // A shared-cache image's segment gaps hold other images, never free memory.
    if (mh->magic != MH_MAGIC_64 || (mh->flags & MH_DYLIB_IN_CACHE)) return NULL;
    uintptr_t start[32], end[32], text = 0;
    unsigned n = 0;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        const struct segment_command_64 *seg = (const void *)lc;
        if (lc->cmd != LC_SEGMENT_64 || !seg->vmsize || n == 32) continue;
        if (!strcmp(seg->segname, SEG_TEXT)) text = seg->vmaddr;
        start[n] = seg->vmaddr; end[n] = seg->vmaddr + seg->vmsize; n++;
    }
    uintptr_t slide = (uintptr_t)mh - text, page = (uintptr_t)getpagesize();
    for (unsigned i = 0; i < n; i++) {
        uintptr_t hole = ((end[i] + slide + page - 1) & ~(page - 1)) + page, limit = UINTPTR_MAX;
        for (unsigned j = 0; j < n; j++)
            if (start[j] >= end[i] && start[j] + slide < limit) limit = (start[j] + slide) & ~(page - 1);
        if (limit == UINTPTR_MAX) continue;            // past the last segment: not this image's memory
        for (enc_arena *a = g_arenas; a; a = a->link)
            if ((uintptr_t)a->base < limit && (uintptr_t)a->end > hole) hole = (uintptr_t)a->end;
        if (hole + size + page > limit || !enc_in_range((void *)hole, near) || !enc_in_range((void *)(hole + size), near))
            continue;
        // MAP_FIXED replaces whatever is there: only take memory that is still dyld's empty reservation.
        vm_address_t at = hole;
        vm_size_t length = 0;
        natural_t depth = 1024;
        struct vm_region_submap_info_64 info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (vm_region_recurse_64(mach_task_self(), &at, &length, &depth, (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS
            || at > hole || at + length < hole + size || info.share_mode != SM_EMPTY || info.user_tag)
            continue;
        void *m = mmap((void *)hole, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
        if (m != MAP_FAILED) return m;
    }
    return NULL;
}

// Memory for `size` bytes within relative range of `near`. Caller holds the lock.
static char *enc_alloc_near(const void *near, size_t size) {
    for (enc_arena *a = g_arenas; a; a = a->link)
        if (enc_in_range(a->base, near) && enc_in_range(a->end, near) && (size_t)(a->end - a->next) >= size) {
            char *p = a->next; a->next += (size + 7) & ~(size_t)7; return p;
        }
    size_t arena = size > 0x40000 ? (size + 0x3fff) & ~(size_t)0x3fff : 0x40000;
    static const intptr_t steps[] = {0x10000000, -0x10000000, 0x30000000, -0x30000000, 0x50000000, -0x50000000};
    for (unsigned k = 0; k < sizeof steps / sizeof *steps; k++) {
        uintptr_t hint = ((uintptr_t)near + steps[k]) & ~(uintptr_t)0x3fff;
        char *m = mmap((void *)hint, arena, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (m == MAP_FAILED) continue;
        if (!enc_in_range(m, near) || !enc_in_range(m + arena, near)) { munmap(m, arena); continue; }
        enc_arena *a = malloc(sizeof *a);
        if (!a) { munmap(m, arena); return NULL; }
        a->base = m; a->next = m; a->end = m + arena; a->link = g_arenas; g_arenas = a;
        a->next += (size + 7) & ~(size_t)7;
        return m;
    }
    // Names in an app's own binary have no hole to use. This library loads right after the app, so its
    // zero-filled reserve (no memory until written) is normally in range.
    static char reserve[1 << 20] __attribute__((aligned(16384)));
    static int reserve_used;
    char *m = NULL;
    if (!reserve_used && size <= sizeof reserve && enc_in_range(reserve, near) && enc_in_range(reserve + sizeof reserve, near)) {
        reserve_used = 1;
        m = reserve;
        arena = sizeof reserve;
    }
    if (!m) m = enc_image_hole(near, arena);
    enc_arena *a = m ? malloc(sizeof *a) : NULL;
    if (a) {
        a->base = m; a->next = m + ((size + 7) & ~(size_t)7); a->end = m + arena; a->link = g_arenas; g_arenas = a;
        return m;
    }
    os_log_error(OS_LOG_DEFAULT, "encore: no memory in reach of %p", near);
    return NULL;
}

// Objective-C runtime name of the protocol behind a 0x0c reference at `ref`
// (the 4 operand bytes): rel32 -> rel32 -> __objc_protorefs slot -> protocol_t.
static const char *enc_objc_protocol_name(const char *ref) {
    int32_t off = 0, off2 = 0;
    memcpy(&off, ref, 4);
    const char *loc = ref + off;
    memcpy(&off2, loc, 4);
    void *const *slot = (void *const *)(loc + off2);
    const void *proto = *slot;
    // protocol_t->mangledName (e.g. _TtP6Module5Proto_), which objc_getProtocol()
    // accepts; protocol_getName() would return the demangled Module.Proto.
    const char *n = proto ? ((const char *const *)proto)[1] : NULL;
    return n && n[0] ? n : NULL;
}

// Walk symbolic references (0x01-0x17: 4 bytes, 0x18-0x1f: 8 bytes).
static int enc_has_objc_protocol_ref(const char *name, size_t len) {
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)name[i];
        if (c >= 0x01 && c <= 0x17) { if (c == 0x0c) return 1; i += 5; }
        else if (c >= 0x18 && c <= 0x1f) i += 9;
        else i++;
    }
    return 0;
}

// A missing type (weak NULL slot behind an indirect 0x02 reference) used as a
// generic argument or tuple element can be replaced in place by `()`. As the
// head of a bound generic (followed by `y`) it cannot.
static int enc_ref_is_missing(const char *name, size_t i, size_t len) {
    if (name[i] != 0x02 || i + 5 > len) return 0;
    int32_t off; memcpy(&off, name + i + 1, 4);
    const void *const *slot = (const void *const *)(name + i + 1 + off);
    return *slot == NULL;
}

// A fake Swift context descriptor for the Objective-C protocol `name`: protocol `name` in module `__C`, which
// iOS 16's runtime resolves with objc_getProtocol(). Referencing it with symbolic kind 0x01 keeps the
// demangler's substitution numbering identical to the original 0x0c reference (one entry). Cached per name.
typedef struct enc_protocol { const char *name; const void *descriptor; struct enc_protocol *link; } enc_protocol;
static enc_protocol *g_protocols;
static const void *enc_protocol_descriptor(const char *name, const void *near) {
    for (enc_protocol *p = g_protocols; p; p = p->link)
        if (p->name == name && enc_in_range(p->descriptor, near)) return p->descriptor;
    size_t len = strlen(name);
    // module: flags, parent, name  |  protocol: flags, parent, name, nReqSig, nReqs, assocNames  |  strings
    int32_t *m = (int32_t *)enc_alloc_near(near, 9 * 4 + 4 + len + 1);
    if (!m) return NULL;
    int32_t *d = m + 3;
    char *strings = (char *)(m + 9);
    memcpy(strings, "__C", 4);
    memcpy(strings + 4, name, len + 1);
    m[0] = 0x40;                                        // unique module descriptor
    m[1] = 0;
    m[2] = (int32_t)(strings - (char *)&m[2]);
    d[0] = 0x43;                                        // unique protocol descriptor
    d[1] = (int32_t)((char *)m - (char *)&d[1]);
    d[2] = (int32_t)(strings + 4 - (char *)&d[2]);
    d[3] = d[4] = d[5] = 0;
    enc_protocol *p = malloc(sizeof *p);
    if (p) { p->name = name; p->descriptor = d; p->link = g_protocols; g_protocols = p; }
    return d;
}

static const char *enc_translate_locked(const char *name, size_t len, size_t *out_len) {
    // Pass 1: output size. Missing types shrink to "yt"; every other reference keeps its length.
    size_t need = 0;
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)name[i];
        if (enc_ref_is_missing(name, i, len)) {
            if (i + 5 < len && name[i + 5] == 'y') return NULL;
            need += 2; i += 5;
        } else if (c >= 0x01 && c <= 0x17) { need += 5; i += 5; }
        else if (c >= 0x18 && c <= 0x1f) return NULL;  // not produced for iOS 16 targets
        else { need++; i++; }
    }
    char *out = enc_alloc_near(name, need + 1);
    if (!out) return NULL;
    // Pass 2: write, re-basing relative references to their new position.
    size_t o = 0;
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)name[i];
        if (enc_ref_is_missing(name, i, len)) {
            out[o++] = 'y'; out[o++] = 't'; i += 5;
        } else if (c >= 0x01 && c <= 0x17) {
            const char *target;
            if (c == 0x0c) {                            // Swift 6 Objective-C protocol reference
                const char *protocol = enc_objc_protocol_name(name + i + 1);
                target = protocol ? enc_protocol_descriptor(protocol, name) : NULL;
                if (!target) return NULL;
                c = 0x01;
            } else {
                int32_t off; memcpy(&off, name + i + 1, 4);
                target = name + i + 1 + off;
            }
            intptr_t nd = target - (out + o + 1);
            if (nd <= -ENC_REL_LIMIT || nd >= ENC_REL_LIMIT) return NULL;
            int32_t noff = (int32_t)nd;
            out[o] = (char)c; memcpy(out + o + 1, &noff, 4);
            o += 5; i += 5;
        } else {
            out[o++] = name[i++];
        }
    }
    out[o] = 0;
    *out_len = o;
    return out;
}

// An indirect symbolic reference (0x02) to a type that does not exist on this
// iOS version is a weak-linked NULL slot. Newer runtimes report the type as
// missing; iOS 16's dereferences the NULL and crashes. Check first.
static int enc_has_missing_type_ref(const char *name, size_t len) {
    for (size_t i = 0; i + 5 <= len;) {
        unsigned char c = (unsigned char)name[i];
        if (c >= 0x01 && c <= 0x17) {
            if (c == 0x02) {
                int32_t off; memcpy(&off, name + i + 1, 4);
                const void *const *slot = (const void *const *)(name + i + 1 + off);
                if (!*slot) return 1;
            }
            i += 5;
        } else if (c >= 0x18 && c <= 0x1f) i += 9;
        else i++;
    }
    return 0;
}

// With /private/var/tmp/encore-missing-types present, record each distinct mangled
// name that contained a missing type, with the image and offset of the GOT slot that
// was NULL. Matching the offset against `dyld_info -fixups` names the missing symbol.
static void enc_note_missing_type(const char *name, size_t len) {
    static int enabled = -1;
    static const char *seen[64];
    static int nseen;
    if (enabled < 0) enabled = access("/private/var/tmp/encore-missing-types", F_OK) == 0;
    if (!enabled) return;
    for (int k = 0; k < nseen; k++) if (seen[k] == name) return;
    if (nseen >= 64) return;
    seen[nseen++] = name;
    for (size_t i = 0; i + 5 <= len;) {
        unsigned char c = (unsigned char)name[i];
        if (c >= 0x01 && c <= 0x17) {
            if (c == 0x02) {
                int32_t off; memcpy(&off, name + i + 1, 4);
                const void *const *slot = (const void *const *)(name + i + 1 + off);
                if (!*slot) {
                    Dl_info di;
                    if (dladdr(slot, &di) && di.dli_fname) {
                        int fd = open("/private/var/tmp/encore-missing-types.txt", O_WRONLY | O_CREAT | O_APPEND, 0644);
                        if (fd >= 0) {
                            const char *base = strrchr(di.dli_fname, '/');
                            dprintf(fd, "[%d] %s+0x%lx\n", getpid(), base ? base + 1 : di.dli_fname,
                                    (unsigned long)((const char *)slot - (const char *)di.dli_fbase));
                            close(fd);
                        }
                    }
                }
            }
            i += 5;
        } else if (c >= 0x18 && c <= 0x1f) i += 9; else i++;
    }
}

static const char *encore_translate_mangled(const char *name, size_t len, size_t *out_len) {
    *out_len = len;
    if (!name || !len) return name;
    // A type that does not exist on this iOS version resolves to () where it is
    // a generic argument or tuple element, and the whole name becomes () where
    // it is the generic type itself. Newer runtimes report such names as
    // missing; iOS 16 dereferences the NULL reference and crashes. A stored
    // property of that type then takes no space, and the code that would use it
    // only runs where the type exists.
    int missing = enc_has_missing_type_ref(name, len);
    if (missing) enc_note_missing_type(name, len);
    if (!missing && !enc_has_objc_protocol_ref(name, len)) return name;
    size_t h = (((uintptr_t)name >> 3) ^ len) % (sizeof g_mangle_table / sizeof *g_mangle_table);
    pthread_mutex_lock(&g_mangle_mu);
    for (enc_entry *e = g_mangle_table[h]; e; e = e->link)
        if (e->key == name && e->len == len) {
            const char *v = e->value; *out_len = e->vlen;
            pthread_mutex_unlock(&g_mangle_mu);
            return v;
        }
    size_t vlen = len;
    const char *v = enc_translate_locked(name, len, &vlen);
    enc_entry *e = malloc(sizeof *e);
    if (e) {
        e->key = name; e->len = len;
        e->value = v ? v : (missing ? "yt" : name); e->vlen = v ? vlen : (missing ? 2 : len);
        e->link = g_mangle_table[h]; g_mangle_table[h] = e;
    }
    pthread_mutex_unlock(&g_mangle_mu);
    if (!v) { if (missing) { *out_len = 2; return "yt"; } return name; }
    *out_len = vlen;
    return v;
}

// Failed-lookup trace (launchd: `launchctl setenv ENCORE_TRACE_LOOKUP 1`): re-run the lookup with
// swift_conformsToProtocol hooked and log each (type, protocol) conformance that does not exist.
struct enc_type_name { const char *data; uintptr_t length; };
static struct enc_type_name (*enc_get_type_name)(const void *, int);
static const void *(*enc_orig_conforms)(const void *, const void *);
static __thread int enc_tracing;
static int enc_trace_all;   // ENCORE_TRACE_CONFORMS: every failed conformance check of the launch
static int enc_conform_calls, enc_generic_calls;
static const void *enc_traced_conforms(const void *type, const void *protocol) {
    const void *witness = enc_orig_conforms(type, protocol);
    if (enc_tracing) enc_conform_calls++;
    if ((enc_tracing || enc_trace_all) && !witness && type && protocol) {
        const char *name = (const char *)protocol + 8 + *(const int32_t *)((const char *)protocol + 8);
        struct enc_type_name t = enc_get_type_name ? enc_get_type_name(type, 1) : (struct enc_type_name){"?", 1};
        // The protocol's module: follow parent context references to the module descriptor (kind 0).
        const char *context = (const char *)protocol, *module = "?";
        for (int depth = 0; depth < 8; depth++) {
            int32_t parent = *(const int32_t *)(context + 4);
            if (!parent) break;
            const char *next = context + 4 + (parent & ~1);
            context = (parent & 1) ? *(const char *const *)next : next;
            if (!context) break;
            if ((*(const uint32_t *)context & 0x1f) == 0) {
                module = context + 8 + *(const int32_t *)(context + 8);
                break;
            }
        }
        if (!enc_trace_all || !strncmp(module, "SwiftUI", 7)) {
            Dl_info ti = {0}, pi = {0};
            dladdr(type, &ti);
            dladdr(protocol, &pi);
            os_log_error(OS_LOG_DEFAULT, "encore: no conformance of %{public}.*s to %{public}s.%{public}s type=%p %{public}s protocol=%p %{public}s",
                         (int)t.length, t.data, module, name, type, ti.dli_fname ? ti.dli_fname : "?", protocol,
                         pi.dli_fname ? pi.dli_fname : "?");
            // A protocol from the system SwiftUI (not the ported one) means an iOS 16 binary is involved.
            if (pi.dli_fname && strstr(pi.dli_fname, "/System/Library/Frameworks/SwiftUI.framework")) {
                void *frames[96];
                int n = backtrace(frames, 96);
                for (int i = 1; i < n; i++) {
                    Dl_info fi = {0};
                    dladdr(frames[i], &fi);
                    const char *image = fi.dli_fname ? strrchr(fi.dli_fname, '/') : NULL;
                    if (image && !strcmp(image + 1, "libswiftCore.dylib")) continue;   // demangler recursion
                    os_log_error(OS_LOG_DEFAULT, "encore:   frame %d %{public}s+0x%lx %{public}s", i, image ? image + 1 : "?",
                                 (unsigned long)((char *)frames[i] - (char *)fi.dli_fbase), fi.dli_sname ? fi.dli_sname : "");
                }
            }
        }
    }
    return witness;
}

struct enc_response { const void *value; size_t state; };
static struct enc_response (*enc_orig_generic)(size_t, const void *const *, const void *);
static struct enc_response enc_traced_generic(size_t request, const void *const *args, const void *descriptor) {
    struct enc_response r = enc_orig_generic(request, args, descriptor);
    if (enc_tracing) enc_generic_calls++;
    if (enc_trace_all && descriptor) {
        Dl_info di = {0};
        if (dladdr(descriptor, &di) && di.dli_fname && strstr(di.dli_fname, "/System/Library/") && strstr(di.dli_fname, "SwiftUI")) {
            const char *name = (const char *)descriptor + 8 + *(const int32_t *)((const char *)descriptor + 8);
            os_log_error(OS_LOG_DEFAULT, "encore: system generic %{public}s from %{public}s", name, strrchr(di.dli_fname, '/') + 1);
        }
    }
    if (enc_tracing && descriptor) {
        const char *name = (const char *)descriptor + 8 + *(const int32_t *)((const char *)descriptor + 8);
        struct enc_type_name t = r.value && enc_get_type_name ? enc_get_type_name(r.value, 0) : (struct enc_type_name){"?", 1};
        os_log_error(OS_LOG_DEFAULT, "encore: generic %{public}s -> %{public}.*s state=%zu", name, (int)t.length, t.data,
                     r.state);
    }
    return r;
}

static void *enc_follow_branch(void *target) {
    if (target && (*(const uint32_t *)target & 0xfc000000) == 0x14000000) {
        int64_t imm = *(const uint32_t *)target & 0x03ffffff;
        if (imm & 0x02000000) imm -= 0x04000000;
        target = (char *)target + imm * 4;
    }
    return target;
}

static void enc_install_trace_hooks(void);

__attribute__((constructor))
static void enc_trace_conformances(void) {
    if (!getenv("ENCORE_TRACE_CONFORMS")) return;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && (strstr(n, "SwiftUI") || strstr(n, "SafariServices") || strstr(n, "EncoreModern") || strstr(n, "libswiftCore")))
            os_log_error(OS_LOG_DEFAULT, "encore: image %u/%u %{public}s", i, _dyld_image_count(), n);
    }
    enc_trace_all = 1;
    enc_install_trace_hooks();
}

static void enc_install_trace_hooks(void) {
    static int hooked;
    if (!hooked) {
        hooked = 1;
        EncoreHookFunction hook = encoreHookFunction();
        void *target = enc_follow_branch(old_sym("swift_conformsToProtocol"));
        enc_get_type_name = (struct enc_type_name (*)(const void *, int))old_sym("swift_getTypeName");
        if (hook && target) hook(target, (void *)enc_traced_conforms, (void **)&enc_orig_conforms);
        void *generic = enc_follow_branch(old_sym("swift_getGenericMetadata"));
        if (hook && generic) hook(generic, (void *)enc_traced_generic, (void **)&enc_orig_generic);
    }
}

static void enc_trace_lookup(const void *(*retry)(void *), void *context) {
    static int enabled = -1;
    if (enabled < 0) enabled = getenv("ENCORE_TRACE_LOOKUP") != NULL;
    if (!enabled) return;
    enc_install_trace_hooks();
    enc_tracing = 1;
    // Sanity check that the hooks fire at all: a lookup that must instantiate generic metadata.
    static const void *(*plain)(const char *, size_t, const void *, const void *const *);
    if (!plain) plain = (const void *(*)(const char *, size_t, const void *, const void *const *))old_sym("swift_getTypeByMangledNameInContext");
    const void *probe = plain ? plain("SaySaySaySiGGG", 14, NULL, NULL) : NULL;
    os_log_error(OS_LOG_DEFAULT, "encore: probe=%p generic=%d", probe, enc_generic_calls);
    retry(context);
    enc_tracing = 0;
    os_log_error(OS_LOG_DEFAULT, "encore: lookup trace done (hook=%d conforms=%d generic=%d)",
                 enc_orig_conforms != NULL, enc_conform_calls, enc_generic_calls);
}

// Log (to syslog, visible from a sandboxed app with idevicesyslog) every name the C entry points fail to
// resolve: these become NULL metadata and crash the app far from the cause. `image+offset` identifies the name.
static void enc_note_failed_name(const char *name, size_t len, int translated) {
    static int budget = 40;
    if (budget <= 0) return;
    budget--;
    Dl_info di; const char *image = "?"; unsigned long offset = 0;
    if (dladdr(name, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/'); image = b ? b + 1 : di.dli_fname;
        offset = (unsigned long)(name - (const char *)di.dli_fbase);
    }
    char text[160]; size_t n = 0;
    for (size_t i = 0; i < len && n + 4 < sizeof text; i++) {
        unsigned char c = (unsigned char)name[i];
        if (c >= 0x20 && c < 0x7f) text[n++] = (char)c;
        else { n += (size_t)snprintf(text + n, sizeof text - n, "\\%02x", c); if (c >= 1 && c <= 0x17) i += 4; }
    }
    text[n] = 0;
    os_log_error(OS_LOG_DEFAULT, "encore: type name failed%{public}s %{public}s+0x%lx len=%zu %{public}s",
                 translated ? " (translated)" : "", image,
                 offset, len, text);
}

// Hook libswiftCore's swift_getTypeByMangledName when ElleKit is available.
// Every mangled-name lookup funnels through it: the C entry points, key
// paths, associated type witnesses and reflection. Without ElleKit, apps
// still reach the wrappers below through their rewritten imports.
//
// C++ signature: (MetadataRequest, StringRef, generic argument vector, two
// std::function substitution callbacks by address) returning
// TypeLookupErrorOr<TypeInfo>, which is 32 bytes and therefore returned through
// x8, exactly like this C struct.
typedef struct { uintptr_t word[4]; } enc_type_lookup;
typedef enc_type_lookup (*enc_fn_type_by_name)(size_t, const char *, size_t, const void *const *, const void *, const void *);
static enc_fn_type_by_name g_enc_orig_type_by_name;

// Names iOS 16 cannot decode (parameter packs and newer operators) are resolved
// by scripts/modern/swiftrt/proto/lookup.cpp, which replaces this weak default
// in builds that include it.
__attribute__((weak, visibility("hidden")))
int encore_resolve_type_name(size_t request, const char *name, size_t len, const void *const *args,
                             const void *substitution, int system_failed, enc_type_lookup *result) {
    return 0;
}

static enc_type_lookup enc_hook_type_by_name(size_t request, const char *name, size_t len, const void *const *args,
                                             const void *substitution, const void *witnesses) {
    size_t tlen = len;
    const char *tname = encore_translate_mangled(name, len, &tlen);
    enc_type_lookup result;
    if (encore_resolve_type_name(request, tname, tlen, args, substitution, 0, &result)) return result;
    enc_type_lookup system = g_enc_orig_type_by_name(request, tname, tlen, args, substitution, witnesses);
    // word[3] is the tag: 1 is a TypeLookupError.
    if ((system.word[3] & 0xff) == 1 && encore_resolve_type_name(request, tname, tlen, args, substitution, 1, &result)) return result;
    return system;
}

// The demangler hands a synthetic protocol descriptor (see enc_protocol_descriptor) to the existential type
// constructor as a Swift protocol, which would give the value a witness table slot the compiler did not. Swap
// it for the Objective-C protocol (ProtocolDescriptorRef with the low tag bit), which has none.
static const void *(*enc_orig_existential)(size_t, const void *, size_t, const uintptr_t *);
static const void *enc_existential(size_t constraint, const void *superclass, size_t count, const uintptr_t *protocols) {
    uintptr_t copy[count > 1000 ? 1 : count + 1];
    if (count <= 1000) {
        int changed = 0;
        for (size_t i = 0; i < count; i++) {
            copy[i] = protocols[i];
            if (copy[i] & 1) continue;
            pthread_mutex_lock(&g_mangle_mu);
            const char *name = NULL;
            for (enc_protocol *p = g_protocols; p; p = p->link)
                if ((uintptr_t)p->descriptor == copy[i]) { name = p->name; break; }
            pthread_mutex_unlock(&g_mangle_mu);
            void *protocol = name ? (void *)objc_getProtocol(name) : NULL;
            if (protocol) { copy[i] = (uintptr_t)protocol | 1; changed = 1; }
        }
        if (changed) protocols = copy;
    }
    return enc_orig_existential(constraint, superclass, count, protocols);
}

// Apps built with -disable-reflection-names have field records without a name. iOS 16's reflection hands that on as a
// null pointer, and _forEachField (ObservableObject.objectWillChange, for one) unwraps it. Swift 6 treats it as "".
static const void *(*enc_orig_child_metadata)(const void *, intptr_t, const char **);
static const void *enc_child_metadata(const void *type, intptr_t index, const char **field) {   // field->name is first
    const void *result = enc_orig_child_metadata(type, index, field);
    if (field && !*field) *field = "";
    return result;
}

__attribute__((constructor))
static void encore_hook_mangled_names(void) {
    EncoreHookFunction hook = encoreHookFunction();
    void *target = old_sym("swift_getTypeByMangledName");
    if (hook && target) hook(target, (void *)enc_hook_type_by_name, (void **)&g_enc_orig_type_by_name);
    void *child = enc_follow_branch(old_sym("swift_reflectionMirror_recursiveChildMetadata"));
    if (hook && child) hook(child, (void *)enc_child_metadata, (void **)&enc_orig_child_metadata);
    void *existential = old_sym("swift_getExistentialTypeMetadata");
    // A single-branch entry is too short to patch; follow it.
    if (existential && (*(const uint32_t *)existential & 0xfc000000) == 0x14000000) {
        int64_t imm = *(const uint32_t *)existential & 0x03ffffff;
        if (imm & 0x02000000) imm -= 0x04000000;
        existential = (char *)existential + imm * 4;
    }
    if (hook && existential) hook(existential, (void *)enc_existential, (void **)&enc_orig_existential);
}


typedef const void *(*fn_tbm)(const char *, size_t, const void *, const void *const *);
struct enc_retry { fn_tbm fn; const char *name; size_t len; const void *ctx; const void *const *args; };
static const void *enc_retry_lookup(void *context) {
    struct enc_retry *r = context;
    return r->fn(r->name, r->len, r->ctx, r->args);
}
const void *swift_getTypeByMangledNameInContext2(const char *name, size_t len, const void *ctx, const void *const *args) {
    static fn_tbm fn; if (!fn) fn = (fn_tbm)old_sym("swift_getTypeByMangledNameInContext");
    size_t tlen = len;
    const char *tname = encore_translate_mangled(name, len, &tlen);
    const void *result = fn ? fn(tname, tlen, ctx, args) : NULL;
    if (!result) {
        enc_note_failed_name(name, len, tname != name);
        struct enc_retry r = {fn, tname, tlen, ctx, args};
        if (fn) enc_trace_lookup(enc_retry_lookup, &r);
    }
    return result;
}
typedef const void *(*fn_state)(size_t, const char *, size_t, const void *, const void *const *);
const void *swift_getTypeByMangledNameInContextInMetadataState2(size_t st, const char *name, size_t len, const void *ctx, const void *const *args) {
    static fn_state fn; if (!fn) fn = (fn_state)old_sym("swift_getTypeByMangledNameInContextInMetadataState");
    size_t tlen = len;
    const char *tname = encore_translate_mangled(name, len, &tlen);
    const void *result = fn ? fn(st, tname, tlen, ctx, args) : NULL;
    if (!result) enc_note_failed_name(name, len, tname != name);
    return result;
}
// Swift 6 also emits 0x0c references in names passed to the original entry
// points; rewritten apps reach these through shims/mobile/forced.txt.
const void *swift_getTypeByMangledNameInContext(const char *name, size_t len, const void *ctx, const void *const *args) {
    static fn_tbm fn; if (!fn) fn = (fn_tbm)old_sym("swift_getTypeByMangledNameInContext");
    size_t tlen = len;
    const char *tname = encore_translate_mangled(name, len, &tlen);
    const void *result = fn ? fn(tname, tlen, ctx, args) : NULL;
    if (!result) {
        enc_note_failed_name(name, len, tname != name);
        struct enc_retry r = {fn, tname, tlen, ctx, args};
        if (fn) enc_trace_lookup(enc_retry_lookup, &r);
    }
    return result;
}
const void *swift_getTypeByMangledNameInContextInMetadataState(size_t st, const char *name, size_t len, const void *ctx, const void *const *args) {
    static fn_state fn; if (!fn) fn = (fn_state)old_sym("swift_getTypeByMangledNameInContextInMetadataState");
    size_t tlen = len;
    const char *tname = encore_translate_mangled(name, len, &tlen);
    const void *result = fn ? fn(st, tname, tlen, ctx, args) : NULL;
    if (!result) enc_note_failed_name(name, len, tname != name);
    return result;
}
typedef struct { const void *Value; size_t State; } MetadataResponse;
typedef MetadataResponse (*fn_otm)(size_t, const void *const *, const void *, unsigned);
// A NULL opaque-type descriptor is a weak import of an `some View`-style return
// type from a newer SDK (for example SwiftUI keyframes). iOS 16's runtime
// dereferences it. Resolve the missing underlying type to () and the missing
// conformance to NULL, like other missing types.
extern const char encore_empty_tuple_fullmetadata __asm__("_$sytN");
// What a descriptor iOS 16 misreads says (lookup.cpp): a type, or a witness table, which the name's accessor returns the same way.
__attribute__((weak, visibility("hidden"))) const char *encore_opaque_argument(const void *desc, unsigned idx, size_t *length) { return NULL; }
static const void *enc_opaque_argument(const void *const *args, const void *desc, unsigned idx) {
    size_t length = 0;
    const char *name = encore_opaque_argument(desc, idx, &length);
    return name ? swift_getTypeByMangledNameInContext(name, length, desc, args) : NULL;
}
MetadataResponse swift_getOpaqueTypeMetadata2(size_t req, const void *const *args, const void *desc, unsigned idx) {
    static fn_otm fn; if (!fn) fn = (fn_otm)old_sym("swift_getOpaqueTypeMetadata");
    MetadataResponse r = { NULL, 0 };
    if (!desc) {
        r.Value = &encore_empty_tuple_fullmetadata + sizeof(void *); return r;
    }
    if (fn && !(r.Value = enc_opaque_argument(args, desc, idx))) r = fn(req, args, desc, idx);
    return r;
}

typedef const void *(*fn_otc)(const void *const *, const void *, unsigned);
const void *swift_getOpaqueTypeConformance2(const void *const *args, const void *desc, unsigned idx) {
    static fn_otc fn; if (!fn) fn = (fn_otc)old_sym("swift_getOpaqueTypeConformance");
    const void *own = desc ? enc_opaque_argument(args, desc, idx) : NULL;
    return own ? own : fn && desc ? fn(args, desc, idx) : NULL;
}
typedef const void *(*fn_ctp)(const void *, const void *);
const void *swift_conformsToProtocol2(const void *type, const void *protocol) {
    static fn_ctp fn; if (!fn) fn = (fn_ctp)old_sym("swift_conformsToProtocol");
    return fn ? fn(type, protocol) : NULL;
}

typedef const void *(*fn_fm0)(size_t, const void *const *, const uint32_t *, const void *);
typedef const void *(*fn_fmD)(size_t, size_t, const void *const *, const uint32_t *, const void *);
typedef const void *(*fn_fmG)(size_t, size_t, const void *const *, const uint32_t *, const void *, const void *);
const void *swift_getExtendedFunctionTypeMetadata(size_t flags, size_t diffKind, const void *const *params, const uint32_t *paramFlags, const void *result, const void *globalActor, uint32_t extFlags, const void *thrownError) {
    if (globalActor) {
        static fn_fmG f; if (!f) f = (fn_fmG)old_sym("swift_getFunctionTypeMetadataGlobalActor");
        if (f) return f(flags, diffKind, params, paramFlags, result, globalActor);
    }
    if (diffKind) {
        static fn_fmD f; if (!f) f = (fn_fmD)old_sym("swift_getFunctionTypeMetadataDifferentiable");
        if (f) return f(flags, diffKind, params, paramFlags, result);
    }
    static fn_fm0 f; if (!f) f = (fn_fm0)old_sym("swift_getFunctionTypeMetadata");
    return f ? f(flags, params, paramFlags, result) : NULL;
}
void swift_willThrowTypedImpl(void) {}

// Swift Observation stores a borrowed pointer for the duration of a single
// tracking scope. Nested scopes save and restore this thread-local value.
#ifdef ENCORE_MODERN
// The ported SwiftUI reads and writes Swift's reserved slot for this (tls_key::observation_transaction, 106)
// inline, so a thread local of our own left it never learning what a view had read, and no @Observable change
// redrew anything. iOS 16's libswiftCore does not use the slot.
static inline void **tracking_slot(void) {
    uintptr_t base;
    __asm__("mrs %0, TPIDRRO_EL0" : "=r"(base));
    return (void **)(base & ~(uintptr_t)7) + 106;
}
void *_swift_observation_tls_get(void) { return *tracking_slot(); }
void _swift_observation_tls_set(void *value) { *tracking_slot() = value; }
#else
static _Thread_local void *tracking_context;
void *_swift_observation_tls_get(void) { return tracking_context; }
void _swift_observation_tls_set(void *value) { tracking_context = value; }
#endif
