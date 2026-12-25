// SwiftUI.Section gained an optional expansion binding in iOS 17.
// Its metadata, constructors and View witness must agree on the layout.
// Only a client of the newer expansion initializer needs this family.
#pragma once
#include <stdint.h>
#include <string.h>
#define SECTION_CREATE "6create10isExpanded7content6header6footerACyxq_q0_GAA7BindingVySbGSg_q_xq0_tFZ"
#define SECTION_HEADER "A2A4ViewRzAaDR_AA05EmptyD0VRs0_rlE6header7contentACyxq_AFGx_q_yXEtcfC"
#define SECTION_HEADER_FOOTER "A2A4ViewRzAaDR_AaDR0_rlE6header6footer7contentACyxq_q0_Gx_q0_q_yXEtcfC"
#define SECTION_FOOTER "A2A9EmptyViewVRszAA0E0R_AaFR0_rlE6footer7contentACyAEq_q0_Gq0__q_yXEtcfC"
#define SECTION_CONTENT "A2A9EmptyViewVRszAA0E0R_AERs0_rlE7contentACyAEq_AEGq_yXE_tcfC"
#define SECTION_KEY "A2A4TextVRszAA4ViewR_AA05EmptyE0VRs0_rlE_7contentACyAEq_AHGAA18LocalizedStringKeyV_q_yXEtcfC"
#define SECTION_TITLE "A2A4TextVRszAA4ViewR_AA05EmptyE0VRs0_rlE_7contentACyAEq_AHGqd___q_yXEtcSyRd__lufC"
#define SECTION_EXPANDED "A2A4ViewRzAaDR_AA05EmptyD0VRs0_rlE10isExpanded7content6headerACyxq_AFGAA7BindingVySbG_q_yXExyXEtcfC"
#define SECTION_VIEW "yxq_q0_GAA4ViewA2aERzAaER_AaER0_rlMc"
#define LEGACY_SECTION "_$s7SwiftUI7SectionV"
#define EXPANDED_SECTION "_$s7EncoreX7SectionV"
#ifndef ENCORE_MODERN
#define DECLARE_SECTION(key, suffix) \
    extern const char legacy##key __asm__(LEGACY_SECTION suffix); \
    extern const char expanded##key __asm__(EXPANDED_SECTION suffix);
DECLARE_SECTION(SectionType, "Ma")
DECLARE_SECTION(SectionName, "Mn")
DECLARE_SECTION(SectionView, SECTION_VIEW)
DECLARE_SECTION(SectionHeader, SECTION_HEADER)
DECLARE_SECTION(SectionHeaderFooter, SECTION_HEADER_FOOTER)
DECLARE_SECTION(SectionFooter, SECTION_FOOTER)
DECLARE_SECTION(SectionContent, SECTION_CONTENT)
DECLARE_SECTION(SectionKey, SECTION_KEY)
DECLARE_SECTION(SectionTitle, SECTION_TITLE)
extern const char expandedSectionBinding __asm__(EXPANDED_SECTION SECTION_EXPANDED);
#undef DECLARE_SECTION
extern const char expandedSectionCreate __asm__(EXPANDED_SECTION SECTION_CREATE);
#endif

#ifdef ENCORE_MODERN
// Apps on iOS 27 SwiftUI (EncoreModern) get the real Section; nothing to swap.
static uintptr_t expandedSection(const char *name, uintptr_t old) { (void)name; (void)old; return 0; }
static uintptr_t legacySection(const char *name) { (void)name; return 0; }
#else
static uintptr_t expandedSection(const char *name, uintptr_t old) {
    if (!old && !strcmp(name, LEGACY_SECTION SECTION_CREATE)) return (uintptr_t)&expandedSectionCreate;
    // iOS 16 has no such initializer: this library has one for each of the two layouts.
    if (!strcmp(name, LEGACY_SECTION SECTION_EXPANDED)) return (uintptr_t)&expandedSectionBinding;
#define SECTION_MATCH(key, suffix) \
    if (old == (uintptr_t)&legacy##key && !strcmp(name, LEGACY_SECTION suffix)) return (uintptr_t)&expanded##key;
    SECTION_MATCH(SectionType, "Ma")
    SECTION_MATCH(SectionName, "Mn")
    SECTION_MATCH(SectionView, SECTION_VIEW)
    SECTION_MATCH(SectionHeader, SECTION_HEADER)
    SECTION_MATCH(SectionHeaderFooter, SECTION_HEADER_FOOTER)
    SECTION_MATCH(SectionFooter, SECTION_FOOTER)
    SECTION_MATCH(SectionContent, SECTION_CONTENT)
    SECTION_MATCH(SectionKey, SECTION_KEY)
    SECTION_MATCH(SectionTitle, SECTION_TITLE)
#undef SECTION_MATCH
    return 0;
}
// What SwiftUI provides for one of those names.
__attribute__((unused)) static uintptr_t legacySection(const char *name) {
#define SECTION_MATCH(key, suffix) if (!strcmp(name, LEGACY_SECTION suffix)) return (uintptr_t)&legacy##key;
    SECTION_MATCH(SectionType, "Ma")
    SECTION_MATCH(SectionName, "Mn")
    SECTION_MATCH(SectionView, SECTION_VIEW)
    SECTION_MATCH(SectionHeader, SECTION_HEADER)
    SECTION_MATCH(SectionHeaderFooter, SECTION_HEADER_FOOTER)
    SECTION_MATCH(SectionFooter, SECTION_FOOTER)
    SECTION_MATCH(SectionContent, SECTION_CONTENT)
    SECTION_MATCH(SectionKey, SECTION_KEY)
    SECTION_MATCH(SectionTitle, SECTION_TITLE)
#undef SECTION_MATCH
    return 0;
}
#endif
