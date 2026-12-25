// Point an app binary's missing imports at the compatibility library.
//
// C++ port of rewrite_macho() in scripts/rewrite_app.py for apps that stay on iOS 16's SwiftUI. The two must give the same
// bytes for the same findings (tweak/tests/parity_macho.py); the reasons behind each rule are documented there and in
// docs/REWRITE-IOS16.md.
#include "rewrite.h"

#include <algorithm>
#include <cstring>
#include <functional>
#include <stdexcept>

namespace {

enum : uint32_t {
    MAGIC = 0xFEEDFACF, MH_EXECUTE = 2, LC_SEGMENT = 0x19, LC_DYLIB = 0xC, LC_WEAK = 0x80000018, LC_REEXPORT = 0x8000001F, LC_UPWARD = 0x80000023,
    LC_LAZY = 0x20, LC_ID = 0xD, LC_RPATH = 0x8000001C, LC_CHAINED = 0x80000034, LC_SYMBOLS = 0x2, READ_ONLY = 0x10,
};
[[noreturn]] void fail(const std::string &why) { throw std::runtime_error(why); }

template <class T> T load(const Bytes &d, uint64_t at) {
    if (at > d.size() || d.size() - at < sizeof(T)) fail("truncated Mach-O");
    T v; memcpy(&v, d.data() + at, sizeof v); return v;
}
template <class T> void store(Bytes &d, uint64_t at, T v) {
    if (at > d.size() || d.size() - at < sizeof(T)) fail("truncated Mach-O");
    memcpy(d.data() + at, &v, sizeof v);
}
std::string cstring(const Bytes &d, uint64_t at) {
    if (at >= d.size()) fail("name outside the file");
    const void *end = memchr(d.data() + at, 0, d.size() - at);
    if (!end) fail("unterminated name");
    return std::string((const char *)d.data() + at, (const char *)end);
}
bool starts(const std::string &s, const char *p) { return s.compare(0, strlen(p), p) == 0; }
bool ends(const std::string &s, const std::string &p) { return s.size() >= p.size() && !s.compare(s.size() - p.size(), p.size(), p); }
bool isSystem(const std::string &p) { return starts(p, "/System/") || starts(p, "/usr/lib/"); }
bool isLoad(uint32_t c) { return c == LC_DYLIB || c == LC_WEAK || c == LC_REEXPORT || c == LC_UPWARD || c == LC_LAZY; }

void eachCommand(const Bytes &d, const std::function<void(uint32_t cmd, uint32_t size, uint64_t at)> &body) {
    uint32_t n = load<uint32_t>(d, 16); uint64_t at = 32;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t cmd = load<uint32_t>(d, at), size = load<uint32_t>(d, at + 4);
        if (size < 8) fail("bad load command");
        body(cmd, size, at); at += size;
    }
}

const std::string kSwiftUI = "/System/Library/Frameworks/SwiftUI.framework/SwiftUI";

std::string overlayLeaf(const std::string &path) {           // /usr/lib/swift/libswiftNetwork.dylib -> Network
    std::string base = path.substr(path.rfind('/') + 1);
    return starts(base, "libswift") && ends(base, ".dylib") ? base.substr(8, base.size() - 14) : "";
}

void setOrdinal(Bytes &d, const Import &e, uint32_t ordinal) {
    if (e.format == 3) store<uint64_t>(d, e.entryOffset, (load<uint64_t>(d, e.entryOffset) & ~0xFFFFULL) | (ordinal & 0xFFFF));
    else store<uint32_t>(d, e.entryOffset, (load<uint32_t>(d, e.entryOffset) & ~0xFFu) | (ordinal & 0xFF));
}
void setWeak(Bytes &d, const Import &e, bool weak) {
    if (e.format == 3) { uint64_t v = load<uint64_t>(d, e.entryOffset); store<uint64_t>(d, e.entryOffset, weak ? v | 1 << 16 : v & ~(1ULL << 16)); }
    else { uint32_t v = load<uint32_t>(d, e.entryOffset); store<uint32_t>(d, e.entryOffset, weak ? v | 1 << 8 : v & ~(1u << 8)); }
}

// Frameworks absent from iOS 16 whose every import is therefore missing.
const std::set<std::string> kUnmapped = {"libswiftObservation", "MarketplaceKit", "Symbols", "libswiftSynchronization",
                                         "libswift_errno", "libswift_stdio", "libswift_signal"};
const std::set<std::string> kSplitOverlays = {"libswift_errno", "libswift_stdio", "libswift_signal"};
// The only modules whose missing functions get a zero-returning stand-in: apps guard the others at the feature level.
const std::set<std::string> kStandInModules = {"SwiftUI", "SwiftUICore", "UIKit", "Foundation", "CoreGraphics", "Combine",
                                               "Swift", "Observation", "StoreKit"};
// Initializers the compat library wraps under a shorter name of its own.
const std::map<std::string, std::string> kRenamed = {
    {"_$s9WidgetKit19StaticConfigurationV4kind8provider7contentACyxGSS_qd__x5EntryQyd__ctcAA16TimelineProviderRd__lufC", "_$encoreStaticConfiguration"},
    {"_$s9WidgetKit19IntentConfigurationV4kind6intent8provider7contentACyxq_GSS_xmqd__q_5EntryQyd__ctc0C0Qyd__RszAA0C16TimelineProviderRd__lufC", "_$encoreIntentConfiguration"},
    {"_$s7SwiftUI5ImageV10systemNameACSS_tcfC", "_$encoreImageSystemName"},
    {"_$s7SwiftUI5ImageV10systemName13variableValueACSS_SdSgtcfC", "_$encoreImageSystemVariable"},
    {"__availability_version_check", "_encore_availability_check"},
    {"_swift_initClassMetadata2", "_encore_initPackClass"},            // encore-ipa: in extra/runtime
    {"_swift_allocateGenericClassMetadata", "_encore_allocatePackClass"},
    {"_swift_allocateGenericValueMetadata", "_encore_allocatePackValue"},
    {"_vm_remap", "_encremap"},                                         // CodePages.m
};

// Of these, what newer systems need too: names of symbols that only later ones have, types with parameter packs, and code mapped twice.
const std::set<std::string> kRenamedAlways = {
    "_$s7SwiftUI5ImageV10systemNameACSS_tcfC", "_$s7SwiftUI5ImageV10systemName13variableValueACSS_SdSgtcfC",
    "_swift_initClassMetadata2", "_swift_allocateGenericClassMetadata", "_swift_allocateGenericValueMetadata",
    "_vm_remap",
};

// iOS 17 and later: the type is the system's, but not this newer member of it. The compat library's version of the member leaves the
// result unset, which only its own empty type allows, so an older member with the same signature stands in. Each name fits in the
// other's place.
const std::map<std::string, std::string> kOlder = {
    {"_$s7Symbols19ReplaceSymbolEffectV6downUpACvgZ", "_$s7Symbols19ReplaceSymbolEffectVACycfC"},
    {"_$s7Symbols19ReplaceSymbolEffectV4upUpACvgZ", "_$s7Symbols19ReplaceSymbolEffectVACycfC"},
    {"_$s7Symbols19ReplaceSymbolEffectV5offUpACvgZ", "_$s7Symbols19ReplaceSymbolEffectVACycfC"},
    // The magic replacement becomes the plain one it falls back to: type, conformance and maker together.
    {"_$s7Symbols19ReplaceSymbolEffectV5magic8fallbackAC05MagicB0VAC_tF", "_$s7Symbols19ReplaceSymbolEffectV7byLayerACvg"},
    {"_$s7Symbols19ReplaceSymbolEffectV05MagicB0VMa", "_$s7Symbols19ReplaceSymbolEffectVMa"},
    {"_$s7Symbols19ReplaceSymbolEffectV05MagicB0VMn", "_$s7Symbols19ReplaceSymbolEffectVMn"},
    {"_$s7Symbols19ReplaceSymbolEffectV05MagicB0VAA0cD0AAMc", "_$s7Symbols19ReplaceSymbolEffectVAA0cD0AAMc"},
    {"_$s7SwiftUI31ViewAlignedScrollTargetBehaviorV05LimitG0V11alwaysByOneAEvgZ", "_$s7SwiftUI31ViewAlignedScrollTargetBehaviorV05LimitG0V6alwaysAEvgZ"},
};

// swift-perception as a framework: it has to choose Observation like the app, which was built for iOS 17 without asking.
const std::set<std::string> kPerception = {"Perception", "PerceptionCore"};
bool containsPerception(const Bytes &d) {                    // swift-perception linked into this program
    return memmem(d.data(), d.size(), "\0_PerceptionRegistrar", 22) && memmem(d.data(), d.size(), "\0PerceptionCore", 16);
}

bool plainFunction(const std::string &name) {
    if (starts(name, "_OBJC_")) return false;
    if (starts(name, "_$s")) {
        for (const char *async : {"YaF", "YaK", "YaA"}) if (name.find(async) != std::string::npos) return false;
        for (const char *data : {"Mn", "Mp", "Mc", "MV", "VN", "ON", "CN", "WP", "Wl", "Tl", "Tq", "Tn", "QOMQ", "Mo", "MF", "Ml", "TL", "Tb", "Tu", "vM", "vr"})
            if (ends(name, data)) return false;
    }
    return true;
}

std::string mangledModule(const std::string &name) {
    if (!starts(name, "_$s")) return "";
    size_t i = 3; uint64_t n = 0;
    while (i < name.size() && isdigit((unsigned char)name[i])) { n = std::min<uint64_t>(n * 10 + (uint64_t)(name[i] - '0'), 1 << 20); i++; }
    if (i > 3) return name.substr(i, n);
    return name.size() > 3 && (name[3] == 's' || name[3] == 'S') ? "Swift" : "";
}

// Import ordinals only ever called through a stub, and those used at all (scripts/rewrite_app.py explains the scan).
// `lazy`: those of a program that chained.cpp converted, whose stubs have pointers of their own.
void stubUse(const Bytes &d, std::set<uint32_t> &only, std::set<uint32_t> &used, std::set<uint32_t> &lazy) {
    struct Section { uint64_t addr = 0, size = 0; uint32_t offset = 0; bool found = false; } got, stubs, text, own;
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (cmd != LC_SEGMENT) return;
        for (uint32_t i = 0, n = load<uint32_t>(d, at + 64); i < n; i++) {
            uint64_t s = at + 72 + (uint64_t)i * 80; char sect[17] = {}, seg[17] = {};
            load<uint8_t>(d, s + 79);
            memcpy(sect, d.data() + s, 16); memcpy(seg, d.data() + s + 16, 16);
            Section found{load<uint64_t>(d, s + 32), load<uint64_t>(d, s + 40), load<uint32_t>(d, s + 48), true};
            if (!strcmp(sect, "__got")) got = found;
            else if (!strcmp(sect, "__stubs")) stubs = found;
            else if (!strcmp(sect, "__la_symbol_ptr")) own = found;
            else if (!strcmp(sect, "__text") && !strcmp(seg, "__TEXT")) text = found;
        }
    });
    for (uint64_t i = 0; own.found && i < own.size / 8; i++) {
        const uint64_t raw = load<uint64_t>(d, own.offset + i * 8);
        if (raw >> 63) lazy.insert(raw & 0xffffff);
    }
    if (!got.found || !stubs.found || !text.found) return;
    const int64_t slots = (int64_t)(got.size / 8);
    auto inside = [&](uint64_t offset, uint64_t size) { if (offset > d.size() || size > d.size() - offset) fail("section outside the file"); };
    inside(got.offset, (uint64_t)slots * 8); inside(stubs.offset, stubs.size / 12 * 12); inside(text.offset, text.size / 4 * 4);
    auto word = [&](uint64_t offset) { uint32_t v; memcpy(&v, d.data() + offset, 4); return v; };
    auto slotOf = [&](uint32_t adrp, uint32_t ldr, int64_t pc) {
        int64_t imm = (int64_t)(((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3)) << 12;
        if (imm & (1LL << 32)) imm -= 1LL << 33;
        int64_t byte = (pc & ~0xfffLL) + imm + (int64_t)((ldr >> 10) & 0xfff) * 8 - (int64_t)got.addr;
        return byte >= 0 ? byte / 8 : -((-byte + 7) / 8);
    };
    std::set<int64_t> called, direct;
    for (uint64_t i = 0; i < stubs.size / 12; i++) {         // adrp x16, page; ldr x16, [x16, #off]; br x16
        uint32_t a = word(stubs.offset + i * 12), l = word(stubs.offset + i * 12 + 4);
        if ((a & 0x9f00001f) == 0x90000010 && (l & 0xffc003ff) == 0xf9400210) called.insert(slotOf(a, l, (int64_t)(stubs.addr + i * 12)));
    }
    const uint64_t words = text.size / 4;
    for (uint64_t i = 0; i + 8 < words; i++) {
        uint32_t a = word(text.offset + i * 4);
        if ((a & 0x9f000000) != 0x90000000) continue;
        for (uint64_t k = 1; k < 9; k++) {
            uint32_t n = word(text.offset + (i + k) * 4);
            if ((n & 0xffc00000) != 0xf9400000 || ((n >> 5) & 31) != (a & 31)) continue;
            int64_t slot = slotOf(a, n, (int64_t)(text.addr + i * 4));
            if (slot >= 0 && slot < slots) direct.insert(slot);
        }
    }
    auto note = [&](int64_t slot, bool isCalled) {
        if (slot < 0 || slot >= slots) return;
        uint64_t raw = load<uint64_t>(d, got.offset + (uint64_t)slot * 8);
        if (!(raw >> 63)) return;
        uint32_t ordinal = raw & 0xffffff;
        used.insert(ordinal);
        if (isCalled && !direct.count(slot)) only.insert(ordinal);
    };
    for (int64_t s : called) note(s, true);
    for (int64_t s : direct) note(s, false);
}

} // namespace

std::string encore_library_leaf(const std::string &path) {
    std::string b = path.substr(path.rfind('/') + 1);
    if (ends(b, ".dylib")) { b.resize(b.size() - 6); b = b.substr(0, b.find('.')); }
    return b;
}

bool encore_is_macho(const Bytes &d) { return d.size() >= 32 && load<uint32_t>(d, 0) == MAGIC; }

bool encore_is_executable(const Bytes &d) { return encore_is_macho(d) && load<uint32_t>(d, 12) == MH_EXECUTE; }

bool encore_has_rpath(const Bytes &d, const std::string &rpath) {
    if (!encore_is_macho(d)) return false;
    bool found = false;
    eachCommand(d, [&](uint32_t cmd, uint32_t size, uint64_t at) {
        if (cmd != LC_RPATH) return;
        uint32_t off = load<uint32_t>(d, at + 8);
        if (off >= 12 && off < size && cstring(d, at + off) == rpath) found = true;
    });
    return found;
}

uint64_t encore_header_size(const Bytes &d, const std::map<std::string, std::string> &paths) {
    uint64_t size = 32ULL + load<uint32_t>(d, 20);
    eachCommand(d, [&](uint32_t cmd, uint32_t old, uint64_t at) {
        if (!isLoad(cmd)) return;
        const uint32_t name = load<uint32_t>(d, at + 8);
        if (name < 24 || name >= old) return;
        auto it = paths.find(cstring(d, at + name));
        if (it != paths.end()) size += ((name + it->second.size() + 1 + 7) & ~7ULL) - old;
    });
    return size;
}

uint64_t encore_header_room(const Bytes &d) {
    uint64_t first = d.size();
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (cmd != LC_SEGMENT) return;
        auto note = [&](uint64_t offset) { if (offset) first = std::min(first, offset); };
        note(load<uint64_t>(d, at + 40));
        for (uint32_t i = 0, n = load<uint32_t>(d, at + 64); i < n; i++) note(load<uint32_t>(d, at + 72 + (uint64_t)i * 80 + 48));
    });
    return first;
}

bool encore_is_encrypted(const Bytes &d) {
    bool yes = false;
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) { if (cmd == 0x21 || cmd == 0x2C) yes = load<uint32_t>(d, at + 16) != 0; });
    return yes;
}

ImportTable encore_parse_imports(const Bytes &d) {
    if (load<uint32_t>(d, 0) != MAGIC) fail("not a thin arm64 Mach-O");
    ImportTable t; uint64_t fixups = 0;
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (isLoad(cmd)) t.libraries.push_back(cstring(d, at + load<uint32_t>(d, at + 8)));
        else if (cmd == LC_CHAINED) fixups = load<uint32_t>(d, at + 8);
    });
    if (!fixups && encore_has_classic_fixups(d)) {
        encore_classic_imports(d, [&](const std::string &name, int ordinal, bool weak) {
            Import e{name, "", 0, 0, (uint32_t)ordinal, 0, weak};
            if (ordinal >= 1 && (size_t)ordinal <= t.libraries.size()) e.library = t.libraries[(size_t)ordinal - 1];
            t.entries.push_back(std::move(e));
        });
        return t;
    }
    if (!fixups) fail("no LC_DYLD_CHAINED_FIXUPS");
    uint64_t imports = fixups + load<uint32_t>(d, fixups + 8), symbols = fixups + load<uint32_t>(d, fixups + 12);
    uint32_t count = load<uint32_t>(d, fixups + 16), format = load<uint32_t>(d, fixups + 20);
    if (format < 1 || format > 3) fail("unknown import format");
    t.entries.reserve(count);
    for (uint32_t i = 0; i < count; i++) {
        Import e; e.format = (int)format; uint64_t name;
        if (format == 3) {
            e.entryOffset = imports + (uint64_t)i * 16;
            uint64_t v = load<uint64_t>(d, e.entryOffset);
            e.ordinal = v & 0xFFFF; e.weak = v >> 16 & 1; name = v >> 32;
        } else {
            e.entryOffset = imports + (uint64_t)i * (format == 2 ? 8 : 4);
            uint32_t v = load<uint32_t>(d, e.entryOffset);
            e.ordinal = v & 0xFF; e.weak = v >> 8 & 1; name = v >> 9;
        }
        e.nameOffset = symbols + name; e.name = cstring(d, e.nameOffset);
        if (e.ordinal >= 1 && e.ordinal <= t.libraries.size()) e.library = t.libraries[e.ordinal - 1];
        t.entries.push_back(std::move(e));
    }
    return t;
}

void encore_read_library(const Bytes &d, std::unordered_set<std::string> &exports, std::vector<std::string> &reexports) {
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (cmd == LC_REEXPORT) reexports.push_back(cstring(d, at + load<uint32_t>(d, at + 8)));
        if (cmd != LC_SYMBOLS) return;
        uint64_t table = load<uint32_t>(d, at + 8), strings = load<uint32_t>(d, at + 16);
        for (uint32_t i = 0, n = load<uint32_t>(d, at + 12); i < n; i++) {
            uint64_t s = table + (uint64_t)i * 16; uint8_t type = load<uint8_t>(d, s + 4);
            // External, defined, and neither a debugging entry nor private.
            if ((type & 0xe0) || (type & 0x10) || !(type & 1) || !(type & 0x0e)) continue;
            exports.insert(cstring(d, strings + load<uint32_t>(d, s)));
        }
    });
}

bool encore_system_is_newer(ExportSource &exports) {
    const std::string first = "/usr/lib/swift/libswiftObservation.dylib";          // new in iOS 17
    return exports.ships(first) && exports.listed(first);
}

void encore_read_requirements(const Bytes &d, std::map<std::string, std::vector<std::string>> &owners) {
    struct Segment { uint64_t address, size, offset; };
    std::vector<Segment> segments; std::map<uint64_t, std::vector<std::string>> protocols; std::vector<std::pair<uint64_t, std::string>> requirements;
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (cmd == LC_SEGMENT) segments.push_back({load<uint64_t>(d, at + 24), load<uint64_t>(d, at + 48), load<uint64_t>(d, at + 40)});
        if (cmd != LC_SYMBOLS) return;
        uint64_t table = load<uint32_t>(d, at + 8), strings = load<uint32_t>(d, at + 16);
        for (uint32_t i = 0, n = load<uint32_t>(d, at + 12); i < n; i++) {
            uint64_t s = table + (uint64_t)i * 16; uint8_t type = load<uint8_t>(d, s + 4);
            if ((type & 0xe0) || (type & 0x0e) != 0x0e) continue;                   // defined in a section
            std::string name = cstring(d, strings + load<uint32_t>(d, s)); uint64_t address = load<uint64_t>(d, s + 8);
            if (!starts(name, "_$s")) continue;
            if (ends(name, "Mp")) protocols[address].push_back(name);
            else for (const char *kind : {"Tq", "Tl", "Tn", "Tb"}) if (ends(name, kind)) requirements.push_back({address, name});
        }
    });
    for (auto &[address, name] : requirements) {
        auto it = protocols.upper_bound(address);
        if (it == protocols.begin()) continue;
        --it;
        for (auto &s : segments) {
            if (it->first < s.address || it->first - s.address >= s.size) continue;
            // Header, then the requirements of its signature (12 bytes each), then its own (8 bytes each).
            const uint64_t at = it->first - s.address + s.offset;
            const uint64_t first = it->first + 24 + (uint64_t)load<uint32_t>(d, at + 12) * 12;
            if (address >= first && address < first + (uint64_t)load<uint32_t>(d, at + 16) * 8) owners[name] = it->second;
        }
    }
}

Bytes encore_rewrite_macho(Bytes original, const RewriteSettings &S, const Findings &found, ExportSource &sys, bool widget,
                           RewriteReport &report) {
    if (encore_is_encrypted(original)) { encore_parse_imports(original); fail("still encrypted"); }
    if (encore_has_classic_fixups(original)) fail("an older format, and nothing is missing");     // main.mm converts those that lack something
    ImportTable info = encore_parse_imports(original);
    const std::vector<std::string> libs = info.libraries;
    Bytes data = std::move(original);
    const uint32_t ncmds = load<uint32_t>(data, 16), sizeofcmds = load<uint32_t>(data, 20);

    auto inExports = [&](const std::string &n) { return S.compatExports.count(n) != 0; };
    auto known = [](const std::map<std::string, std::unordered_set<std::string>> &m, const std::string &leaf, const std::string &n) {
        auto it = m.find(leaf); return it != m.end() && it->second.count(n);
    };
    auto reexported = [&](const std::string &n) {
        for (auto &p : S.reexportedLibraries) if (sys.has(p, n)) return true;
        return false;
    };
    std::set<std::string> reexportOverlays;
    for (auto &p : S.reexportedLibraries) { std::string leaf = overlayLeaf(p); if (!leaf.empty()) reexportOverlays.insert(leaf); }

    const bool newer = encore_system_is_newer(sys);
    // On iOS 17 and later: the system has the symbol where the app looks for it.
    auto native = [&](const std::string &path, const std::string &n) { return newer && isSystem(path) && sys.listed(path) && sys.has(path, n); };
    // A requirement of a protocol that is the system's, but lacks this requirement. Swift skips a NULL descriptor and stops the app
    // for one that lies in another protocol, like the compat library's.
    auto foreignRequirement = [&](const std::string &path, const std::string &n) {
        if (!newer) return false;
        auto it = S.requirementOwners.find(n);
        if (it == S.requirementOwners.end()) return false;
        for (auto &protocol : it->second) if (native(path, protocol)) return true;
        return false;
    };

    auto absentFramework = [&](const std::string &path) { return starts(path, "/System/Library/Frameworks/") && !sys.ships(path); };

    uint64_t firstData = 0;
    eachCommand(data, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (cmd == LC_SEGMENT) {
            char name[17] = {}; memcpy(name, data.data() + at + 8, 16);
            uint32_t flags = load<uint32_t>(data, at + 68);
            if (!strcmp(name, "__DATA_CONST") && flags & READ_ONLY) store<uint32_t>(data, at + 68, flags & ~READ_ONLY);
            auto note = [&](uint64_t offset) { if (offset && (!firstData || offset < firstData)) firstData = offset; };
            note(load<uint64_t>(data, at + 40));
            for (uint32_t i = 0, n = load<uint32_t>(data, at + 64); i < n; i++) note(load<uint32_t>(data, at + 72 + (uint64_t)i * 80 + 48));
        } else if (cmd == LC_DYLIB) {
            std::string path = cstring(data, at + load<uint32_t>(data, at + 8));
            bool weak = starts(path, "/usr/lib/encore-");
            // A system library iOS 16 does not ship would stop dyld; its imports are redirected or weak below.
            if (starts(path, "/System/Library/") || starts(path, "/usr/lib/swift/"))
                weak |= absentFramework(path) || found.unavailable.count(encore_library_leaf(path));
            if (weak) store<uint32_t>(data, at, LC_WEAK);
        }
    });

    auto linked = [&](const Import &e) { return e.ordinal >= 1 && e.ordinal <= libs.size(); };
    auto inOverlay = [&](const std::string &leaf, const std::string &n) {
        if (known(found.overlay, leaf, n)) return true;
        return sys.has("/usr/lib/swift/libswift" + leaf + ".dylib", n) &&
               !sys.has("/System/Library/Frameworks/" + leaf + ".framework/" + leaf, n);
    };
    auto missingHere = [&](const Import &e, const std::string &leaf, bool overlay) {
        const std::string &path = e.library, &n = e.name;
        if (native(path, n)) return false;
        if (overlay || absentFramework(path) || kUnmapped.count(leaf) || known(found.missing, leaf, n) || S.catalog.count(leaf + "\t" + n)) return true;
        return (starts(path, "/System/Library/") || starts(path, "/usr/lib/swift/")) && sys.listed(path) && !sys.has(path, n) &&
               !S.splitOverlaySymbols.count(n);
    };
    // A symbol its iOS 16 library lacks but a Swift overlay exports: newer systems moved overlay code into frameworks.
    auto movedProvider = [&](const Import &e) -> std::string {
        const std::string &path = e.library, &n = e.name;
        if (path == S.compatPath || !isSystem(path) || (inExports(n) && !newer)) return "";
        if (sys.listed(path) ? sys.has(path, n) : !known(found.missing, encore_library_leaf(path), n)) return "";
        // iOS 18 split SwiftUI in two. Xcode links the half through the whole, other tools name it directly.
        if (encore_library_leaf(path) == "SwiftUICore" && sys.has(kSwiftUI, n)) return kSwiftUI;
        if (starts(n, "_$s")) for (auto &o : sys.overlays()) if (sys.has(o, n)) return o;
        return "";
    };
    // Most SwiftUI members on the forced list replace ones that iOS 16 has but does wrong, and later systems have them right. Not
    // so highPriorityGesture, right from iOS 18 on (Claude's "+" gets no tap on 17 either), and Tab, which iOS 17 has unfinished:
    // all of that type has to be the compat library's.
    std::unordered_set<std::string> forced = S.forced, released;
    if (newer) for (auto &n : S.forced)
        if (starts(n, "_$s7SwiftUI") && !starts(n, "_$s7SwiftUI3TabV") && !starts(n, "_$s7SwiftUI4ViewPAAE19highPriorityGesture_9including")
            && sys.has(kSwiftUI, n)) { released.insert(n); forced.erase(n); }
    // Foundation's URL ends the app for a part a URL does not have on iOS 16 only.
    if (newer) for (auto &n : S.forced) if (starts(n, "_$s10Foundation3URLV")) forced.erase(n);
    // iOS 17.0 to 17.3 have a FinanceKit without DataType.financialData. The compat library's value for it means orders there, and
    // the answer is yes; ChatGPT then calls authorizationStatus(), which is missing. The question has to go where the value comes from.
    const std::string kFinance = "/System/Library/Frameworks/FinanceKit.framework/FinanceKit", kFinanceStore = "_$s10FinanceKit0A5StoreC";
    std::unordered_set<std::string> finance;
    if (newer && !sys.has(kFinance, kFinanceStore + "8DataTypeO09financialD0yA2EmFWC"))
        finance = {kFinanceStore + "8DataTypeOMa", kFinanceStore + "15isDataAvailableySbAC0E4TypeOFZ"};
    // libc++ passes on more of libc++abi in iOS 18 than before (Meta AI's __cxa_increment_exception_refcount): straight from there.
    const std::string kCxx = "/usr/lib/libc++.1.dylib", kCxxAbi = "/usr/lib/libc++abi.dylib";
    auto fromCxxAbi = [&](const Import &e) {
        return newer && e.library == kCxx && sys.listed(kCxx) && !sys.has(kCxx, e.name) && !inExports(e.name) && sys.has(kCxxAbi, e.name);
    };
    // Patched by an older version, whose library had what this one leaves to iOS 16: the library that has it.
    auto returnedTo = [&](const Import &e) -> std::string {
        const std::string &n = e.name;
        if (e.library == S.compatPath && released.count(n)) return kSwiftUI;
        if (e.library != S.compatPath || inExports(n) || reexported(n)) return "";
        for (auto &l : libs) if (l != S.compatPath && sys.has(l, n)) return l;
        for (auto &o : found.overlay) if (o.second.count(n)) return "/usr/lib/swift/libswift" + o.first + ".dylib";
        if (starts(n, "_$s")) for (auto &o : sys.overlays()) if (sys.has(o, n)) return o;
        return "";
    };
    bool needsSwiftUI = false, needsCxxAbi = false;

    std::set<std::string> directOverlays;
    for (auto &e : info.entries) {
        if (!linked(e)) continue;
        if (fromCxxAbi(e)) needsCxxAbi = true;
        if (!e.weak && !(forced.count(e.name) && inExports(e.name))) {
            std::string leaf = encore_library_leaf(e.library);
            if (inOverlay(leaf, e.name) && !inExports(e.name) && !reexportOverlays.count(leaf)) directOverlays.insert(leaf);
        }
        std::string moved = movedProvider(e);
        if (moved.empty() && !overlayLeaf(returnedTo(e)).empty()) moved = returnedTo(e);
        if (moved == kSwiftUI) needsSwiftUI = true;
        else if (!moved.empty() && (newer || !reexportOverlays.count(overlayLeaf(moved)))) directOverlays.insert(overlayLeaf(moved));
    }

    std::vector<std::string> wanted = {S.compatPath}, added;
    for (auto &leaf : directOverlays) wanted.push_back("/usr/lib/swift/libswift" + leaf + ".dylib");
    if (needsSwiftUI) wanted.push_back(kSwiftUI);
    if (needsCxxAbi) wanted.push_back(kCxxAbi);
    std::map<std::string, uint32_t> ordinalOf;
    for (size_t i = 0; i < libs.size(); i++) ordinalOf.emplace(libs[i], (uint32_t)i + 1);
    for (auto &path : wanted) if (ordinalOf.emplace(path, (uint32_t)(libs.size() + added.size() + 1)).second) added.push_back(path);
    const uint32_t compat = ordinalOf[S.compatPath];
    if (compat > 65535) fail("too many libraries");

    Bytes block;
    for (auto &path : added) {
        uint32_t size = (uint32_t)((24 + path.size() + 1 + 7) & ~7ULL); size_t at = block.size();
        block.resize(at + size);
        store<uint32_t>(block, at, LC_DYLIB); store<uint32_t>(block, at + 4, size); store<uint32_t>(block, at + 8, 24);
        memcpy(block.data() + at + 24, path.data(), path.size());
    }
    if (!block.empty()) {
        uint64_t end = 32 + (uint64_t)sizeofcmds;
        if ((firstData && end + block.size() > firstData) || end + block.size() > data.size()) fail("no header room for LC_LOAD_DYLIB");
        memcpy(data.data() + end, block.data(), block.size());
        store<uint32_t>(data, 16, ncmds + (uint32_t)added.size()); store<uint32_t>(data, 20, sizeofcmds + (uint32_t)block.size());
        report.addedLibrary = true;
    }

    std::string own;                                         // this library's own name
    eachCommand(data, [&](uint32_t cmd, uint32_t, uint64_t at) { if (cmd == LC_ID) own = encore_library_leaf(cstring(data, at + load<uint32_t>(data, at + 8))); });
    // encore-ipa: apps lay a Section out themselves, with the field that it has from iOS 17 on, before iOS 26. Encore's own has
    // the field; Encore swaps it in at launch, but not in every app.
    const std::string section = "_$s7SwiftUI7SectionV";
    auto newerSection = [&](const std::string &name) { return "_$s7EncoreX7SectionV" + name.substr(section.size()); };
    bool swapsSection = false;
    for (auto &e : info.entries) if (starts(e.name, "_$s7SwiftUI7SectionV6create10isExpanded")) swapsSection = true;
    for (auto &e : info.entries) if (starts(e.name, section.c_str()) && !inExports(newerSection(e.name))) swapsSection = false;
    if (newer && swapsSection) {                             // all of it or nothing: they are two types
        bool complete = true;
        for (auto &e : info.entries) if (starts(e.name, section.c_str()) && !native(e.library, e.name)) complete = false;
        if (complete) swapsSection = false;
    }

    for (auto &e : info.entries) {
        if (newer && linked(e) && !native(e.library, e.name)) {
            auto older = kOlder.find(e.name);
            if (older != kOlder.end() && native(e.library, older->second) && older->second.size() <= e.name.size()) {
                memset(data.data() + e.nameOffset, 0, e.name.size());
                memcpy(data.data() + e.nameOffset, older->second.data(), older->second.size());
                e.name = older->second;
                continue;
            }
        }
        auto it = kRenamed.find(e.name);
        // encore-ipa: EncoreExtra's replacement for something EncoreApps16 has too.
        std::string preferred = starts(e.name, "_$s") ? "_$E" + e.name.substr(3) : "";
        if (swapsSection && starts(e.name, section.c_str())) preferred = newerSection(e.name);
        if (!preferred.empty() && !inExports(preferred)) preferred.clear();
        if (it == kRenamed.end() && preferred.empty()) continue;
        std::string replacement = preferred.empty() ? it->second : preferred;
        // The system's own does, except where the replacement adds something to it on every iOS.
        if (native(e.library, e.name) && !(swapsSection && starts(e.name, section.c_str())) && !(preferred.empty() && kRenamedAlways.count(e.name))) continue;
        // An app on iOS 16's SwiftUI told that its minimum is available would reach newer SwiftUI that is not there.
        if (e.name == "__availability_version_check" && !widget) {
            if (kPerception.count(own)) replacement = "_encore_observation_check";
            else if (containsPerception(data)) replacement = "_encore_perception_check";
            else continue;
        }
        if (!inExports(replacement)) continue;
        memset(data.data() + e.nameOffset, 0, e.name.size());
        memcpy(data.data() + e.nameOffset, replacement.data(), replacement.size());
        e.name = replacement; forced.insert(e.name);
    }

    // Base names of async function pointers (...Tu). A missing one left NULL crashes the caller
    // before any feature guard, so both it and the function it names go to a generic nil stub.
    std::set<std::string> tuBases;
    for (auto &e : info.entries) if (ends(e.name, "Tu")) tuBases.insert(e.name.substr(0, e.name.size() - 2));

    auto overlayOrdinal = [&](const std::string &path) {
        // Through the compat library its own copy would be found first.
        if (newer) { auto it = ordinalOf.find(path); if (it != ordinalOf.end()) return it->second; }
        return reexportOverlays.count(overlayLeaf(path)) ? compat : ordinalOf.at(path);
    };
    for (auto &e : info.entries) {
        if (!linked(e)) continue;
        const std::string leaf = encore_library_leaf(e.library); const std::string &n = e.name;
        if (kSplitOverlays.count(leaf) && S.splitOverlaySymbols.count(n)) { if (e.weak) setWeak(data, e, false); continue; }
        if (std::string back = returnedTo(e); !back.empty()) { setOrdinal(data, e, overlayLeaf(back).empty() ? ordinalOf.at(back) : overlayOrdinal(back)); continue; }
        if (fromCxxAbi(e)) { setOrdinal(data, e, ordinalOf.at(kCxxAbi)); report.redirected++; continue; }
        if (e.library == kFinance && finance.count(n) && inExports(n)) { setOrdinal(data, e, compat); report.redirected++; continue; }
        if (e.weak) {
            if (foreignRequirement(e.library, n)) continue;
            if (newer) {
                std::string moved = movedProvider(e);
                if (!moved.empty()) { setOrdinal(data, e, overlayOrdinal(moved)); report.redirected++; continue; }
            }
            if (e.library != S.compatPath && isSystem(e.library) && inExports(n) && !sys.has(e.library, n)) { setOrdinal(data, e, compat); report.redirected++; }
            else { std::string moved = movedProvider(e); if (!moved.empty()) { setOrdinal(data, e, overlayOrdinal(moved)); report.redirected++; } }
            continue;
        }
        if (e.library == S.compatPath && !inExports(n) && !reexported(n)) {     // from an older compat library
            setWeak(data, e, true);
            continue;
        }
        if (forced.count(n) && inExports(n)) { setOrdinal(data, e, compat); report.redirected++; continue; }
        bool overlay = inOverlay(leaf, n);
        if (!missingHere(e, leaf, overlay)) continue;
        if (foreignRequirement(e.library, n)) { setWeak(data, e, true); report.weakened++; continue; }
        if (newer) {
            std::string moved = movedProvider(e);
            if (!moved.empty()) { setOrdinal(data, e, overlayOrdinal(moved)); report.redirected++; continue; }
        }
        if (inExports(n)) { setOrdinal(data, e, compat); report.redirected++; continue; }
        if (overlay) { setOrdinal(data, e, overlayOrdinal("/usr/lib/swift/libswift" + leaf + ".dylib")); report.redirected++; continue; }
        std::string moved = movedProvider(e);
        if (!moved.empty()) { setOrdinal(data, e, overlayOrdinal(moved)); report.redirected++; continue; }
        // Async function pointer / its async function, missing on this iOS: NULL is fatal (the caller reads the
        // pointer's context size at offset 4 and tail-calls it), so point them at a generic nil-returning stub.
        if (ends(n, "Tu") && inExports("_encore_async_fp_stub") && n.size() >= 21) {
            const std::string rep = "_encore_async_fp_stub";
            memset(data.data() + e.nameOffset, 0, e.name.size());
            memcpy(data.data() + e.nameOffset, rep.data(), rep.size());
            e.name = rep; setOrdinal(data, e, compat); report.redirected++; continue;
        }
        if (tuBases.count(n) && inExports("_encore_async_stub") && n.size() >= 18) {
            const std::string rep = "_encore_async_stub";
            memset(data.data() + e.nameOffset, 0, e.name.size());
            memcpy(data.data() + e.nameOffset, rep.data(), rep.size());
            e.name = rep; setOrdinal(data, e, compat); report.redirected++; continue;
        }
        setWeak(data, e, true); report.weakened++;           // nothing provides it: NULL instead of stopping dyld
    }

    // Missing functions that are only called get a zero-returning stand-in: bound to the compat library, which does not
    // export them, they stay NULL and shims/mobile/MissingFunctions.c fills the slot.
    try {
        ImportTable now = encore_parse_imports(data);
        std::map<std::string, uint32_t> byLeaf;
        for (size_t i = 0; i < now.libraries.size(); i++) byLeaf.emplace(encore_library_leaf(now.libraries[i]), (uint32_t)i + 1);
        for (auto &e : now.entries) {                        // undo an earlier run's
            if (!e.weak || e.ordinal != compat || !starts(e.name, "_$s") || inExports(e.name) || reexported(e.name)) continue;
            std::string module = mangledModule(e.name);
            auto it = module.empty() ? byLeaf.end() : byLeaf.find(module);
            if (it == byLeaf.end()) it = byLeaf.find("libswift" + module);
            if (it != byLeaf.end() && it->second != compat) setOrdinal(data, e, it->second);
        }
        now = encore_parse_imports(data);
        std::vector<uint32_t> candidates;
        for (uint32_t i = 0; i < now.entries.size(); i++) {
            auto &e = now.entries[i];
            if (!e.weak || e.ordinal == compat || e.ordinal < 1 || e.ordinal > now.libraries.size() || !isSystem(e.library)) continue;
            if (!plainFunction(e.name) || !kStandInModules.count(mangledModule(e.name)) || inExports(e.name)) continue;
            bool absent = sys.listed(e.library) ? !sys.has(e.library, e.name) : known(found.missing, encore_library_leaf(e.library), e.name);
            if (absent && !reexported(e.name)) candidates.push_back(i);
        }
        if (!candidates.empty()) {
            std::set<uint32_t> only, used, lazy;
            stubUse(data, only, used, lazy);
            for (uint32_t i : candidates) if (lazy.count(i)) {
                // MissingFunctions.c looks in __got only. These are bound to a stand-in of ours (CodePages.m) instead.
                Import &e = now.entries[i]; const std::string rep = ends(e.name, "Ma") && starts(e.name, "_$s") ? "_encNoType" : "_encNothing";
                if (!inExports(rep) || e.name.size() < rep.size()) continue;
                memset(data.data() + e.nameOffset, 0, e.name.size());
                memcpy(data.data() + e.nameOffset, rep.data(), rep.size());
                setOrdinal(data, e, compat); report.standIns++;
            } else if (only.count(i) || (starts(now.entries[i].name, "_$s") && used.count(i))) {
                setOrdinal(data, now.entries[i], compat); report.standIns++;
            }
        }
    } catch (const std::runtime_error &) {}                  // leave those imports as they are
    return data;
}

Bytes encore_move_libraries(Bytes original, const std::map<std::string, std::string> &paths, std::set<std::string> &moved) {
    if (load<uint32_t>(original, 0) != MAGIC) fail("not a thin arm64 Mach-O");
    const uint64_t oldEnd = 32 + (uint64_t)load<uint32_t>(original, 20);
    uint64_t firstData = original.size();
    Bytes commands; std::set<std::string> found;
    eachCommand(original, [&](uint32_t cmd, uint32_t size, uint64_t at) {
        if (at + size > oldEnd || oldEnd > original.size()) fail("bad load command");
        const size_t to = commands.size();
        if (cmd == LC_SEGMENT) {
            auto note = [&](uint64_t offset) { if (offset) firstData = std::min(firstData, offset); };
            note(load<uint64_t>(original, at + 40));
            for (uint32_t i = 0, n = load<uint32_t>(original, at + 64); i < n; i++) note(load<uint32_t>(original, at + 72 + (uint64_t)i * 80 + 48));
        }
        if (isLoad(cmd)) {
            const uint32_t name = load<uint32_t>(original, at + 8);     // what is before the name is kept: newer linkers have flags there
            if (name < 24 || name >= size) fail("bad load command");
            auto it = paths.find(cstring(original, at + name));
            if (it != paths.end()) {
                const uint32_t grown = (uint32_t)((name + it->second.size() + 1 + 7) & ~7ULL);
                commands.resize(to + grown);
                memcpy(commands.data() + to, original.data() + at, name);
                store<uint32_t>(commands, to + 4, grown);
                memcpy(commands.data() + to + name, it->second.data(), it->second.size());
                found.insert(it->first);
                return;
            }
        }
        commands.insert(commands.end(), original.begin() + (ptrdiff_t)at, original.begin() + (ptrdiff_t)(at + size));
    });
    if (found.empty()) return original;
    if (32 + commands.size() > firstData) fail("no header room for the libraries' new paths");
    Bytes data = std::move(original);
    memset(data.data() + 32, 0, std::max<uint64_t>(oldEnd - 32, commands.size()));
    memcpy(data.data() + 32, commands.data(), commands.size());
    store<uint32_t>(data, 20, (uint32_t)commands.size());
    moved.insert(found.begin(), found.end());
    return data;
}

// ActivityKit became a public framework in iOS 16.1. Before that the same library is there as a private one, and apps name a path
// that does not exist: every call to it went to address 0 (Muse, Grok).
std::string encore_present_path(const std::string &path, ExportSource &sys) {
    static const std::map<std::string, std::string> earlier = {
        {"/System/Library/Frameworks/ActivityKit.framework/ActivityKit", "/System/Library/PrivateFrameworks/ActivityKit.framework/ActivityKit"},
    };
    auto it = earlier.find(path);
    return it != earlier.end() && !sys.ships(path) && sys.ships(it->second) ? it->second : path;
}

Bytes encore_present_libraries(Bytes original, ExportSource &sys, bool &changed) {
    std::map<std::string, std::string> paths; std::set<std::string> moved;
    eachCommand(original, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (!isLoad(cmd)) return;
        std::string path = cstring(original, at + load<uint32_t>(original, at + 8)), present = encore_present_path(path, sys);
        if (present != path) paths[path] = present;
    });
    changed = !paths.empty();
    return changed ? encore_move_libraries(std::move(original), paths, moved) : original;
}

bool encore_requires(const Bytes &d, const std::map<std::string, std::string> &paths) {
    bool yes = false;
    eachCommand(d, [&](uint32_t cmd, uint32_t, uint64_t at) {
        if (isLoad(cmd) && cmd != LC_WEAK && cmd != LC_LAZY) yes |= paths.count(cstring(d, at + load<uint32_t>(d, at + 8))) != 0;
    });
    return yes;
}

bool encore_needs_rewrite(const Bytes &original, const RewriteSettings &S, const Findings &found, ExportSource &sys) {
    ImportTable info;
    try { info = encore_parse_imports(original); } catch (const std::runtime_error &) { return false; }
    auto known = [](const std::map<std::string, std::unordered_set<std::string>> &m, const std::string &leaf, const std::string &n) {
        auto it = m.find(leaf); return it != m.end() && it->second.count(n) != 0;
    };
    const bool newer = encore_system_is_newer(sys);
    for (auto &e : info.entries) {
        if (e.weak || e.ordinal < 1 || e.ordinal > info.libraries.size() || !isSystem(e.library)) continue;
        const std::string leaf = encore_library_leaf(e.library), &n = e.name;
        if (newer && sys.listed(e.library) && sys.has(e.library, n)) continue;
        if (S.splitOverlaySymbols.count(n) || n == "__objc_empty_vtable") continue;      // dyld lets that old name be missing
        // A strong system import absent on iOS 16 (or named by the probe/catalog) aborts dyld unless rewritten.
        if (known(found.missing, leaf, n) || S.catalog.count(leaf + "\t" + n) ||
            (sys.listed(e.library) && !sys.has(e.library, n)))
            return true;
    }
    return false;
}
