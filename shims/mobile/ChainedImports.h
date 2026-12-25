// One entry of a program's import table, whichever of its three formats the linker chose. The ordinary one has 23 bits for the
// place of a name; a program with more than 8 MB of names (Glovo), or with addends, gets one of the other two.
#pragma once
#include <mach-o/fixup-chains.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    unsigned lib_ordinal;       // 0 for the program itself and the special places to look
    bool weak_import;
    uint32_t name_offset;
    uint64_t addend;
} ChainedImport;

// The size of an entry, or 0 for a format that is not known.
static inline size_t chainedImportSize(const struct dyld_chained_fixups_header *h) {
    switch (h->imports_format) {
        case DYLD_CHAINED_IMPORT: return sizeof(struct dyld_chained_import);
        case DYLD_CHAINED_IMPORT_ADDEND: return sizeof(struct dyld_chained_import_addend);
        case DYLD_CHAINED_IMPORT_ADDEND64: return sizeof(struct dyld_chained_import_addend64);
    }
    return 0;
}

static inline ChainedImport chainedImport(const struct dyld_chained_fixups_header *h, uint32_t index) {
    const char *table = (const char *)h + h->imports_offset;
    if (h->imports_format == DYLD_CHAINED_IMPORT_ADDEND64) {
        struct dyld_chained_import_addend64 e = ((const struct dyld_chained_import_addend64 *)table)[index];
        return (ChainedImport){e.lib_ordinal > 0xfff0 ? 0 : e.lib_ordinal, e.weak_import, e.name_offset, e.addend};
    }
    if (h->imports_format == DYLD_CHAINED_IMPORT_ADDEND) {
        struct dyld_chained_import_addend e = ((const struct dyld_chained_import_addend *)table)[index];
        return (ChainedImport){e.lib_ordinal > 0xf0 ? 0 : e.lib_ordinal, e.weak_import, e.name_offset, (uint64_t)(int64_t)e.addend};
    }
    struct dyld_chained_import e = ((const struct dyld_chained_import *)table)[index];
    return (ChainedImport){e.lib_ordinal > 0xf0 ? 0 : e.lib_ordinal, e.weak_import, e.name_offset, 0};
}
