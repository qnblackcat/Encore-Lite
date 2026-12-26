// Older Encore clients may still name an OS framework as the provider
// of unavailable SDK functions. Supply missing weak references and keep
// the Swift array ABI pair together in clients explicitly linked to Encore.
// Only ordinary writable client data is eligible, never code or system images.
#include "CompatLibrary.h"
#include <fcntl.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/loader.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../common/ApplicationPath.h"
#include "ChainedImports.h"
#include "SectionABI.h"

#define CONTROL "_$s9WidgetKit13ControlCenterC"
#define CONTROL_API(X) \
    X(controlMetadata, "Ma") \
    X(sharedControlCenter, "6sharedACvgZ") \
    X(reloadControls, "14reloadControls6ofKindySS_tFTj") \
    X(reloadAllControls, "17reloadAllControlsyyFTj")
#define DECLARE(fn, suffix) extern void fn(void) __asm__(CONTROL suffix);
CONTROL_API(DECLARE)
#undef DECLARE

static uintptr_t controlAPI(const char *name) {
#define MATCH(fn, suffix) if (!strcmp(name, CONTROL suffix)) return (uintptr_t)&fn;
    CONTROL_API(MATCH)
#undef MATCH
    return 0;
}

// Some SDK clients link the modifier but weakly reference its opaque
// result through WidgetKit. Swift needs both to construct the widget body.
#define CONFIG "_$s7SwiftUI19WidgetConfigurationP0C3KitE"
#define WIDGET_MODIFIER(id, suffix) \
    extern void id(void) __asm__(CONFIG suffix); \
    extern const char id##Result __asm__(CONFIG suffix "QOMQ"); \
    if (!strcmp(name, CONFIG suffix)) return (uintptr_t)&id; \
    if (!strcmp(name, CONFIG suffix "QOMQ")) return (uintptr_t)&id##Result;

static uintptr_t configurationAPI(const char *name) {
#ifdef ENCORE_WIDGET_BINDINGS
#define WIDGET_BINDING(id, symbol) \
    extern const char id __asm__(symbol); \
    if (!strcmp(name, symbol)) return (uintptr_t)&id;
#include "WidgetBindings.inc"
#undef WIDGET_BINDING
#endif
    WIDGET_MODIFIER(margins, "23_contentMarginsDisabledQryF")
    WIDGET_MODIFIER(removable, "29_containerBackgroundRemovableyQrSbF")
    return 0;
}
#undef WIDGET_MODIFIER
#undef CONFIG

#ifndef ENCORE_MODERN
static uintptr_t proxyValueAPI(const char *name) {
#define PROXY_REF(id, suffix) \
    extern const char id __asm__("_$s7Network18ProxyConfigurationV" suffix); \
    if (!strcmp(name, "_$s7Network18ProxyConfigurationV" suffix)) return (uintptr_t)&id;
    PROXY_REF(proxyMetadata, "Ma")
    PROXY_REF(proxyDescriptor, "Mn")
    PROXY_REF(proxyAllowFailover, "13allowFailoverSbvg")
    PROXY_REF(proxySetFailover, "13allowFailoverSbvs")
    PROXY_REF(proxyHTTP, "16httpCONNECTProxy10tlsOptionsAcA10NWEndpointO_AA13NWProtocolTLSC0G0CSgtcfC")
#undef PROXY_REF
    return 0;
}
#endif

#define MARKETPLACE_SCHEME "_$s14MarketplaceKit0aB9URISchemeSSvg"
extern void marketplaceScheme(void) __asm__(MARKETPLACE_SCHEME);

#define FINANCE "_$s10FinanceKit0A5StoreC"
extern void financeType(void) __asm__(FINANCE "8DataTypeOMa");
extern const int financialData __asm__(FINANCE "8DataTypeO09financialD0yA2EmFWC");
extern void isDataAvailable(void) __asm__(FINANCE "15isDataAvailableySbAC0E4TypeOFZ");

static uintptr_t financeAPI(const char *name) {
    if (!strcmp(name, FINANCE "8DataTypeOMa")) return (uintptr_t)&financeType;
    if (!strcmp(name, FINANCE "8DataTypeO09financialD0yA2EmFWC")) return (uintptr_t)&financialData;
    if (!strcmp(name, FINANCE "15isDataAvailableySbAC0E4TypeOFZ")) return (uintptr_t)&isDataAvailable;
    return 0;
}

#define DEPENDENCY "_$s10AppIntents25IntentParameterDependencyC"
#define DEP_INIT "yACyxGs7KeyPathCyxqd_0_GcAA01_C5ValueRd__s8SendableRd__AA0cD0Cyqd__GRbd_0_r0_lufC"
#define DEP_VALUE "12wrappedValueAA0C10ProjectionCyxGSgvg"
extern const char dependencyDescriptor __asm__(DEPENDENCY "Mn");
extern void dependencyMetadata(void) __asm__(DEPENDENCY "Ma");
extern void dependencyInit(void) __asm__(DEPENDENCY DEP_INIT);
extern void dependencyValue(void) __asm__(DEPENDENCY DEP_VALUE);

static uintptr_t intentAPI(const char *name) {
    if (!strcmp(name, DEPENDENCY "Mn")) return (uintptr_t)&dependencyDescriptor;
    if (!strcmp(name, DEPENDENCY "Ma")) return (uintptr_t)&dependencyMetadata;
    if (!strcmp(name, DEPENDENCY DEP_INIT)) return (uintptr_t)&dependencyInit;
    if (!strcmp(name, DEPENDENCY DEP_VALUE)) return (uintptr_t)&dependencyValue;
    return 0;
}

// Swift 5.8's deferred NSArray cannot infer the element type from an
// untyped static buffer. The matching converter materializes those buffers
// using Element.self, and forwards ordinary arrays to Foundation unchanged.
#define ARRAY_BRIDGE "_$sSa10FoundationE19_bridgeToObjectiveCSo7NSArrayCyF"
extern void arrayConverter(void) __asm__(ARRAY_BRIDGE);
extern void *g_encore_orig_bridge;

extern void observeView(void) __asm__("_$sSo6UIViewC5UIKitE23registerForTraitChanges_7handlerSo25UITraitChangeRegistration_pSayAC0H10Definition_pXpG_yx_So0H10CollectionCtctSo0H11EnvironmentRzlF");
extern void stopView(void) __asm__("_$sSo6UIViewC5UIKitE25unregisterForTraitChangesyySo25UITraitChangeRegistration_pF");
extern void observeController(void) __asm__("_$sSo16UIViewControllerC5UIKitE23registerForTraitChanges_7handlerSo25UITraitChangeRegistration_pSayAC0I10Definition_pXpG_yx_So0I10CollectionCtctSo0I11EnvironmentRzlF");
extern void stopController(void) __asm__("_$sSo16UIViewControllerC5UIKitE25unregisterForTraitChangesyySo25UITraitChangeRegistration_pF");

static uintptr_t traitAPI(const char *name) {
    if (!strcmp(name, "_$sSo6UIViewC5UIKitE23registerForTraitChanges_7handlerSo25UITraitChangeRegistration_pSayAC0H10Definition_pXpG_yx_So0H10CollectionCtctSo0H11EnvironmentRzlF")) return (uintptr_t)&observeView;
    if (!strcmp(name, "_$sSo6UIViewC5UIKitE25unregisterForTraitChangesyySo25UITraitChangeRegistration_pF")) return (uintptr_t)&stopView;
    if (!strcmp(name, "_$sSo16UIViewControllerC5UIKitE23registerForTraitChanges_7handlerSo25UITraitChangeRegistration_pSayAC0I10Definition_pXpG_yx_So0I10CollectionCtctSo0I11EnvironmentRzlF")) return (uintptr_t)&observeController;
    if (!strcmp(name, "_$sSo16UIViewControllerC5UIKitE25unregisterForTraitChangesyySo25UITraitChangeRegistration_pF")) return (uintptr_t)&stopController;
    return 0;
}

#define ISOLATION "_$ss11GlobalActorPsE14assertIsolated_4file4lineySSyXK_s12StaticStringVSutFZ"
extern void actorAssertion(void) __asm__(ISOLATION);

typedef struct {
    const struct linkedit_data_command *fixups;
    const struct segment_command_64 *link;
    const struct section_64 *got, *lazy, *constants;    // lazy: a second table, for functions, of older linkers
    unsigned widgetKit, intentUI, marketplaceKit, financeKit, intents, foundation, encore, uiKit, concurrency, swiftUI, network, swiftNetwork;
    unsigned gotSegment;
    uint32_t minimum;           // the iOS the program was built for, as 0xMMMMmmpp
} Layout;

static uintptr_t widgetReference(const Layout *layout, unsigned provider, const char *name) {
    if (!provider) return 0;
    if (provider == layout->widgetKit) return configurationAPI(name);
    if (provider == layout->intentUI && strstr(name, "_AppIntents_aB0E"))
        return configurationAPI(name);
    if (provider == layout->swiftUI &&
        (strstr(name, "ControlWidget") || strstr(name, "19containerBackground3for") ||
         !strcmp(name, "_$s7SwiftUI28ContainerBackgroundPlacementVMa")))
        return configurationAPI(name);
    if (provider == layout->intents &&
        (!strcmp(name, "_$ss5NeverO10AppIntents12IntentResultACMc") ||
         !strncmp(name, "_$s10AppIntents25WidgetConfigurationIntentPAAE7perform",
                  sizeof("_$s10AppIntents25WidgetConfigurationIntentPAAE7perform") - 1)))
        return configurationAPI(name);
    return 0;
}

static bool matches(const struct dylib_command *lib, const char *name) {
    size_t off = lib->dylib.name.offset;
    size_t len = strlen(name) + 1;
    return off >= sizeof(*lib) && off <= lib->cmdsize && len <= lib->cmdsize - off
        && !memcmp((const char *)lib + off, name, len);
}

static bool layout(const struct mach_header_64 *mh, Layout *out) {
    unsigned ordinal = 0, segment = 0;
    const uint8_t *p = (const uint8_t *)(mh + 1), *end = p + mh->sizeofcmds;
    for (unsigned i = 0; i < mh->ncmds; ++i) {
        const struct load_command *lc = (const void *)p;
        if ((size_t)(end - p) < sizeof(*lc) || lc->cmdsize < sizeof(*lc) || lc->cmdsize > end - p) return false;
        if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB ||
            lc->cmd == LC_REEXPORT_DYLIB || lc->cmd == LC_LOAD_UPWARD_DYLIB || lc->cmd == LC_LAZY_LOAD_DYLIB) {
            if (lc->cmdsize < sizeof(struct dylib_command)) return false;
            const struct dylib_command *lib = (const void *)p;
            ++ordinal;
            if (lc->cmd == LC_LOAD_DYLIB && encoreIsCompatLibrary((const char *)lib + lib->dylib.name.offset)) out->encore = ordinal;
            if (matches(lib, "/System/Library/Frameworks/WidgetKit.framework/WidgetKit"))
                out->widgetKit = ordinal;
            if (matches(lib, "/System/Library/Frameworks/_AppIntents_SwiftUI.framework/_AppIntents_SwiftUI"))
                out->intentUI = ordinal;
            if (matches(lib, "/System/Library/Frameworks/MarketplaceKit.framework/MarketplaceKit"))
                out->marketplaceKit = ordinal;
            if (matches(lib, "/System/Library/Frameworks/FinanceKit.framework/FinanceKit"))
                out->financeKit = ordinal;
            if (matches(lib, "/System/Library/Frameworks/AppIntents.framework/AppIntents"))
                out->intents = ordinal;
            if (matches(lib, "/System/Library/Frameworks/Foundation.framework/Foundation"))
                out->foundation = ordinal;
            if (matches(lib, "/System/Library/Frameworks/UIKit.framework/UIKit"))
                out->uiKit = ordinal;
            if (matches(lib, "/System/Library/Frameworks/Network.framework/Network"))
                out->network = ordinal;
            if (matches(lib, "/usr/lib/swift/libswiftNetwork.dylib"))
                out->swiftNetwork = ordinal;
            if (matches(lib, "/System/Library/Frameworks/SwiftUI.framework/SwiftUI"))
                out->swiftUI = ordinal;
            if (matches(lib, "/usr/lib/swift/libswift_Concurrency.dylib"))
                out->concurrency = ordinal;
        } else if (lc->cmd == LC_BUILD_VERSION && lc->cmdsize >= sizeof(struct build_version_command)) {
            out->minimum = ((const struct build_version_command *)p)->minos;
        } else if (lc->cmd == LC_DYLD_CHAINED_FIXUPS && lc->cmdsize >= sizeof(*out->fixups)) {
            out->fixups = (const void *)p;
        } else if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *s = (const void *)p;
            if (lc->cmdsize < sizeof(*s) || s->nsects > (lc->cmdsize - sizeof(*s))/sizeof(struct section_64))
                return false;
            if (!strncmp(s->segname, "__LINKEDIT", 16)) out->link = s;
            if ((!strncmp(s->segname, "__DATA_CONST", 16) || !strncmp(s->segname, "__DATA", 16))
                && !(s->flags & SG_READ_ONLY) && s->initprot == (VM_PROT_READ | VM_PROT_WRITE)) {
                const struct section_64 *sec = (const void *)(s + 1);
                const struct section_64 *records = NULL;
                for (unsigned n = 0; n < s->nsects; ++n, ++sec) {
                    bool constants = !strncmp(sec->sectname, "__const", 16);
                    const bool lazy = !strncmp(sec->sectname, "__la_symbol_ptr", 16) && (sec->flags & SECTION_TYPE) == S_LAZY_SYMBOL_POINTERS;
                    if (!constants && !lazy && (strncmp(sec->sectname, "__got", 16) ||
                        (sec->flags & SECTION_TYPE) != S_NON_LAZY_SYMBOL_POINTERS)) continue;
                    if (sec->addr < s->vmaddr || sec->size > s->filesize || sec->size > s->vmsize ||
                        sec->addr - s->vmaddr > s->filesize - sec->size ||
                        sec->addr - s->vmaddr > s->vmsize - sec->size ||
                        sec->offset < s->fileoff || sec->offset - s->fileoff != sec->addr - s->vmaddr) return false;
                    if (constants || lazy) {
                        if (lazy) out->lazy = sec;
                        else records = sec;
                        continue;
                    }
                    out->got = sec;
                    out->gotSegment = segment;
                }
                // The chain for this segment describes only its own records.
                if (out->got && out->gotSegment == segment) out->constants = records;
            }
            ++segment;
        }
        p += lc->cmdsize;
    }
    return out->encore && out->link && out->got && out->fixups;
}

static bool writable(uintptr_t ptr, size_t bytes) {
    // A range can lie in several regions of memory, for example when something else changed the protection of a part.
    const uintptr_t end = ptr + bytes;
    while (ptr < end) {
        vm_address_t base = ptr;
        vm_size_t length = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t result = vm_region_64(mach_task_self(), &base, &length, VM_REGION_BASIC_INFO_64,
                                            (vm_region_info_t)&info, &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        if (result != KERN_SUCCESS || info.protection != (VM_PROT_READ | VM_PROT_WRITE) || base > ptr || !length) return false;
        ptr = base + length;
    }
    return true;
}

// Static trait tables and Swift protocol conformances can have direct
// bindings outside __got. Only visit binds in writable constant records.
static const uint64_t toggleTrait = 0x0020000000000000ULL;

static void supplyConstants(int fd, const struct mach_header_64 *mh, intptr_t slide,
                             const struct section_64 *section,
                             const struct dyld_chained_starts_in_segment *seg,
                             size_t available, const uintptr_t *values, const uintptr_t *replaced, uint32_t count) {
    if (!section || !section->size || section->size > 32*1024*1024 ||
        seg->size > available || seg->size < offsetof(struct dyld_chained_starts_in_segment, page_start)
            + seg->page_count * sizeof(uint16_t) ||
        (seg->page_size != 4096 && seg->page_size != 16384)) return;
    uintptr_t start = section->addr + slide;
    if (start > UINTPTR_MAX - section->size) return;
    uintptr_t base = (uintptr_t)mh + seg->segment_offset;
    if (start < base || start - base > section->offset) return;
    off_t file = section->offset - (start - base);
    uint8_t page[16384];
    for (uint32_t i = 0; i < seg->page_count; ++i) {
        size_t pos = seg->page_start[i];
        uintptr_t offset = (uintptr_t)i * seg->page_size;
        uintptr_t addr = base + offset;
        if (pos >= seg->page_size || addr >= start + section->size || addr + seg->page_size <= start) continue;
        // One section can span multiple VM regions. Check the intersection
        // with each chain page independently, without changing protections.
        uintptr_t first = addr > start ? addr : start;
        uintptr_t last = addr + seg->page_size;
        if (last > start + section->size) last = start + section->size;
        if (last <= first || !writable(first, last - first)) continue;
        ssize_t bytes = pread(fd, page, seg->page_size, file + offset);
        if (bytes <= 0) continue;
        while (pos + 8 <= (size_t)bytes) {
            struct dyld_chained_ptr_64_bind ref;
            memcpy(&ref, page + pos, sizeof(ref));
            uintptr_t slot = addr + pos;
            if (ref.bind && !ref.addend && !ref.reserved && ref.ordinal < count && values[ref.ordinal] &&
                !(slot & 7) && slot >= start && slot + 8 <= start + section->size) {
                uintptr_t old = replaced ? replaced[ref.ordinal] : 0;       // 0: only an empty slot is filled
                __atomic_compare_exchange_n((uintptr_t *)slot, &old, values[ref.ordinal],
                                            false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
            }
            if (!ref.next) break;
            pos += 4 * ref.next;
        }
    }
}

static void supplyAvailability(const struct mach_header_64 *mh, const char *path, intptr_t slide, bool extension) {
    Layout l = {};
    if (!layout(mh, &l) || (extension && !l.widgetKit)) return;
    size_t length = l.fixups->datasize;
    if (l.fixups->dataoff < l.link->fileoff || length < sizeof(struct dyld_chained_fixups_header)
        || length > l.link->filesize || l.fixups->dataoff - l.link->fileoff > l.link->filesize - length) return;
    const uint8_t *data = (const uint8_t *)(l.link->vmaddr + slide)
                         + (l.fixups->dataoff - l.link->fileoff);
    const struct dyld_chained_fixups_header *h = (const void *)data;
    if (h->fixups_version || h->symbols_format || !chainedImportSize(h) ||
        h->starts_offset > length - 4 || h->imports_offset >= length || h->symbols_offset >= length ||
        h->imports_count > (length - h->imports_offset) / chainedImportSize(h)) return;
    const struct dyld_chained_starts_in_image *starts = (const void *)(data + h->starts_offset);
    size_t remaining = length - h->starts_offset;
    if (l.gotSegment >= starts->seg_count || starts->seg_count > (remaining - 4) / 4) return;
    unsigned off = starts->seg_info_offset[l.gotSegment];
    if (!off || remaining < sizeof(struct dyld_chained_starts_in_segment) ||
        off > remaining - sizeof(struct dyld_chained_starts_in_segment)) return;
    const struct dyld_chained_starts_in_segment *seg = (const void *)((const uint8_t *)starts + off);
    // The two 64-bit formats differ in rebase targets only. All entries
    // consumed here are binds with the same ordinal, addend and stride.
    if (seg->pointer_format != DYLD_CHAINED_PTR_64_OFFSET &&
        seg->pointer_format != DYLD_CHAINED_PTR_64) return;
    size_t bytes = l.got->size;
    uintptr_t *slots = (uintptr_t *)(l.got->addr + slide);
    if (!bytes || bytes % 8 || ((uintptr_t)slots & 7) || bytes > 1024*1024 ||
        !writable((uintptr_t)slots, bytes)) return;
    // The original ordinals are gone from the live table. Read just this
    // client's load commands and pointer table, never executable pages.
    size_t header = sizeof(*mh) + mh->sizeofcmds;
    if (header > 1024*1024) return;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return;
    struct dyld_chained_ptr_64_bind *refs = malloc(header > bytes ? header : bytes);
    bool valid = refs && pread(fd, refs, header, 0) == (ssize_t)header && !memcmp(refs, mh, header) &&
        pread(fd, refs, bytes, l.got->offset) == (ssize_t)bytes;
    if (valid) {
        const char *names = (const char *)data + h->symbols_offset;
        size_t nbytes = length - h->symbols_offset;
        bool ownsStorage = false;
        // Code built for iOS 17 or later has the four fields of its Section compiled in, whether or not it names the expansion initializer.
        // Code built for an earlier iOS asks for the version itself and has the three fields of iOS 16 here (Instagram).
        const bool usesExpansion = !extension && l.minimum >= 0x110000;
        // Literal array metadata lives in __const, outside the GOT. A
        // strong two-level reference to this exact provider is sufficient.
        uintptr_t *values = NULL;
        for (size_t j = 0; j < h->imports_count; ++j) {
            ChainedImport entry = chainedImport(h, j);
            if (entry.name_offset >= nbytes || entry.addend) continue;
            if (entry.weak_import && l.constants) {
                const char *name = names + entry.name_offset;
                if (!memchr(name, 0, nbytes - entry.name_offset)) continue;
                uintptr_t api = 0;
                if (extension) api = widgetReference(&l, entry.lib_ordinal, name);
                if (!extension && l.uiKit && entry.lib_ordinal == l.uiKit &&
                    !strcmp(name, "_UIAccessibilityTraitToggleButton")) api = (uintptr_t)&toggleTrait;
                if (api) {
                    if (!values) values = calloc(h->imports_count, sizeof(*values));
                    if (values) values[j] = api;
                }
            }
            if (extension) continue;
            if (entry.lib_ordinal != l.encore || entry.weak_import) continue;
            const char storage[] = "_$ss20__StaticArrayStorageCN";
            if (sizeof(storage) <= nbytes - entry.name_offset &&
                !memcmp(names + entry.name_offset, storage, sizeof(storage))) {
                ownsStorage = true;
            }
        }
        if (values) {
            supplyConstants(fd, mh, slide, l.constants, seg, remaining - off, values, NULL, h->imports_count);
            free(values);
        }
        // Claude refers to types through a table of its own in __const. It has to name the same Section as the GOT, or
        // the size the compiler expects does not match and the app stops.
        if (usesExpansion && l.constants && l.swiftUI) {
            uintptr_t *newer = calloc(h->imports_count, sizeof(*newer)), *older = calloc(h->imports_count, sizeof(*older));
            bool any = false;
            for (size_t j = 0; newer && older && j < h->imports_count; ++j) {
                ChainedImport entry = chainedImport(h, j);
                if (entry.lib_ordinal != l.swiftUI || entry.name_offset >= nbytes || entry.addend) continue;
                const char *name = names + entry.name_offset;
                if (!memchr(name, 0, nbytes - entry.name_offset) || !(older[j] = legacySection(name))) continue;
                newer[j] = expandedSection(name, older[j]);
                any = true;
            }
            if (any) supplyConstants(fd, mh, slide, l.constants, seg, remaining - off, newer, older, h->imports_count);
            free(newer);
            free(older);
        }
        uintptr_t *bridge = NULL;
        for (size_t n = bytes / 8, i = 0, second = 0; ; ++i) {
            if (i == n) {
                if (second++ || !l.lazy) break;
                bytes = l.lazy->size;
                slots = (uintptr_t *)(l.lazy->addr + slide);
                void *more = realloc(refs, bytes ? bytes : 1);
                if (!more) break;
                refs = more;
                if (!bytes || bytes % 8 || ((uintptr_t)slots & 7) || bytes > 1024*1024 || !writable((uintptr_t)slots, bytes) ||
                    pread(fd, refs, bytes, l.lazy->offset) != (ssize_t)bytes) break;
                n = bytes / 8;
                i = 0;
            }
            if (!refs[i].bind || refs[i].addend || refs[i].reserved ||
                refs[i].ordinal >= h->imports_count) continue;
            ChainedImport ref = chainedImport(h, refs[i].ordinal);
            if (!ref.lib_ordinal || ref.addend || ref.name_offset >= nbytes) continue;
            const char *name = names + ref.name_offset;
            if (!memchr(name, 0, nbytes - ref.name_offset)) continue;
            if (extension) {
                if (ref.weak_import && !slots[i]) {
                    uintptr_t api = widgetReference(&l, ref.lib_ordinal, name), empty = 0;
                    if (api) __atomic_compare_exchange_n(slots + i, &empty, api, false,
                                                         __ATOMIC_RELEASE, __ATOMIC_RELAXED);
                }
                continue;
            }
            if (usesExpansion && (ref.lib_ordinal == l.swiftUI ||
                (ref.lib_ordinal == l.encore && ((ref.weak_import && !strcmp(name, LEGACY_SECTION SECTION_CREATE)) ||
                                                 !strcmp(name, LEGACY_SECTION SECTION_EXPANDED))))) {
                uintptr_t old = slots[i];
                uintptr_t section = expandedSection(name, old);
                if (section) __atomic_compare_exchange_n(slots + i, &old, section, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
                continue;
            }
            if (!ref.weak_import) {
                if (ref.lib_ordinal == l.foundation && !strcmp(name, ARRAY_BRIDGE)) bridge = slots + i;
                continue;
            }
            if (slots[i]) continue;
            uintptr_t api = 0, empty = 0;
#ifndef ENCORE_MODERN
            if (ref.lib_ordinal == l.network || ref.lib_ordinal == l.swiftNetwork || ref.lib_ordinal == l.encore) api = proxyValueAPI(name);
#endif
            if (ref.lib_ordinal == l.widgetKit) api = controlAPI(name);
            if (ref.lib_ordinal == l.marketplaceKit && !strcmp(name, MARKETPLACE_SCHEME))
                api = (uintptr_t)&marketplaceScheme;
            if (ref.lib_ordinal == l.financeKit) api = financeAPI(name);
            if (ref.lib_ordinal == l.intents) api = intentAPI(name);
            if (ref.lib_ordinal == l.uiKit) api = traitAPI(name);
            if (ref.lib_ordinal == l.concurrency && !strcmp(name, ISOLATION)) api = (uintptr_t)&actorAssertion;
            if (api) __atomic_compare_exchange_n(slots + i, &empty, api, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
        }
        if (ownsStorage && bridge && g_encore_orig_bridge) {
            uintptr_t original = (uintptr_t)g_encore_orig_bridge;
            __atomic_compare_exchange_n(bridge, &original, (uintptr_t)&arrayConverter, false,
                                        __ATOMIC_RELEASE, __ATOMIC_RELAXED);
        }
    }
    close(fd);
    free(refs);
}

__attribute__((constructor))
static void initAvailability(void) {
    uint32_t count = _dyld_image_count(), executable = 0;
    for (; executable < count; ++executable) {
        const struct mach_header *mh = _dyld_get_image_header(executable);
        if (mh && mh->filetype == MH_EXECUTE) break;
    }
    if (executable == count) return;
    const char *main = _dyld_get_image_name(executable);
    if (!main) return;
    // The test runner places its signed Swift client in a private temp directory.
    const char fixture[] = "/usr/local/bin/encore-typed.";
    bool test = !strncmp(main, fixture, sizeof(fixture)-1);
    bool extension = encore_bundle_executable(main, true) ||
        (test && !strcmp(strrchr(main, '/'), "/weak-configuration"));
    if (!test && !extension && !encore_application_path(main)) return;
    const char *prefix = !strncmp(main, "/private/var/", 13) ? main + 8 : main;
    size_t folder = strrchr(prefix, '/') - prefix + 1;
    for (uint32_t i = 0; i < count; ++i) {
        const struct mach_header_64 *mh = (const void *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64 || (mh->flags & MH_DYLIB_IN_CACHE)
            || (mh->filetype != MH_EXECUTE && mh->filetype != MH_DYLIB)) continue;
        const char *path = _dyld_get_image_name(i);
        if (!path || encoreIsEmbedded(path)) continue;
        const char *check = !strncmp(path, "/private/var/", 13) ? path + 8 : path;
        if (i != executable) {
            if (test || mh->filetype != MH_DYLIB) continue;
            if (extension) {
                if (!encore_extension_framework(main, path)) continue;
            } else if (strncmp(check, prefix, folder) || strncmp(check + folder, "Frameworks/", 11)) {
                continue;
            }
        }
        supplyAvailability(mh, path, _dyld_get_image_vmaddr_slide(i), extension);
    }
}
