// Chained fixups for a program that has the older lists of rebases and binds (LC_DYLD_INFO), which Xcode still makes on request.
//
// The rewriter changes the import table of chained fixups. The older form has none: a symbol's name and library are part of a list of
// instructions, once for every group of places. GitHub is built that way, so it was left as it is, and stopped at launch for TipKit.
//
// The same places get the same targets. Three things differ:
// - Functions are bound at launch, not at their first call. Imports of the pointers that only __stubs reads are apart from the others
//   of the same name, so that a missing function can get a stand-in where it is called and stay NULL where the app asks for it.
// - Of the weak binds, which let all images share one definition, a program keeps its own definitions: it comes first in the search.
//   What it imports stays bound to the library that is named for it.
// - The new tables take the place of the old lists in __LINKEDIT. In a small library they can be longer; then what follows moves down.
#include "rewrite.h"

#include <algorithm>
#include <cstring>
#include <stdexcept>
#include <tuple>

namespace {

enum : uint32_t {
    MAGIC = 0xFEEDFACF, EXECUTE = 2, LC_SEGMENT = 0x19, LC_INFO = 0x22, LC_INFO_ONLY = 0x80000022, LC_CHAINED = 0x80000034, LC_TRIE = 0x80000033,
    PAGE = 0x4000, POINTER_64_OFFSET = 6, SECTION_TYPE = 0xFF, NON_LAZY = 6, LAZY = 7, WRITABLE = 2,
};
constexpr int WEAK_LOOKUP = -3;
[[noreturn]] void fail(const std::string &why) { throw std::runtime_error(why); }

template <class T> T load(const Bytes &d, uint64_t at) {
    if (at > d.size() || d.size() - at < sizeof(T)) fail("truncated Mach-O");
    T v; memcpy(&v, d.data() + at, sizeof v); return v;
}
template <class T> void store(Bytes &d, uint64_t at, T v) {
    if (at > d.size() || d.size() - at < sizeof(T)) fail("truncated Mach-O");
    memcpy(d.data() + at, &v, sizeof v);
}
template <class T> void append(Bytes &d, T v) { d.resize(d.size() + sizeof v); memcpy(d.data() + d.size() - sizeof v, &v, sizeof v); }

struct Segment { uint64_t address, size, offset, fileSize; uint32_t protection; };

struct Reader {
    const Bytes &d; uint64_t at, end;
    Reader(const Bytes &data, uint32_t offset, uint32_t size) : d(data), at(offset), end((uint64_t)offset + size) { if (end > d.size()) fail("fixups outside the file"); }
    bool more() const { return at < end; }
    uint8_t byte() { if (at >= end) fail("truncated fixups"); return d[at++]; }
    uint64_t uleb() {
        uint64_t v = 0; int shift = 0; uint8_t b;
        do { b = byte(); if (shift < 64) v |= (uint64_t)(b & 0x7f) << shift; shift += 7; } while (b & 0x80);
        return v;
    }
    int64_t sleb() {
        int64_t v = 0; int shift = 0; uint8_t b;
        do { b = byte(); if (shift < 64) v |= (int64_t)((uint64_t)(b & 0x7f) << shift); shift += 7; } while (b & 0x80);
        if (shift < 64 && (b & 0x40)) v |= (int64_t)(~0ULL << shift);
        return v;
    }
    std::string text() { std::string s; while (uint8_t b = byte()) s += (char)b; return s; }
};

struct Bind { std::string name; int ordinal; bool weak, lazy; int64_t addend; };
struct Fixup { bool bind = false; Bind to; };
using Fixups = std::map<uint64_t, Fixup>;                    // by address

struct Places {                                              // where an instruction applies
    const std::vector<Segment> &segments; uint32_t segment = 0; uint64_t offset = 0;
    uint64_t address() const {
        if (segment >= segments.size()) fail("fixup outside the segments");
        const Segment &s = segments[segment];
        if (s.fileSize < 8 || offset > s.fileSize - 8 || offset & 3) fail("fixup at an unusual place");
        if (!(s.protection & WRITABLE)) fail("fixup in a segment that is not writable");
        return s.address + offset;
    }
};

void readRebases(Reader in, const std::vector<Segment> &segments, Fixups &out) {
    Places p{segments};
    auto mark = [&](uint64_t count, uint64_t skip) { while (count--) { out[p.address()]; p.offset += 8 + skip; } };
    while (in.more()) {
        const uint8_t b = in.byte(), value = b & 0x0f;
        switch (b & 0xf0) {
        case 0x00: return;
        case 0x10: if (value != 1) fail("unusual rebase"); break;
        case 0x20: p.segment = value; p.offset = in.uleb(); break;
        case 0x30: p.offset += in.uleb(); break;
        case 0x40: p.offset += value * 8u; break;
        case 0x50: mark(value, 0); break;
        case 0x60: mark(in.uleb(), 0); break;
        case 0x70: mark(1, in.uleb()); break;
        case 0x80: { uint64_t count = in.uleb(); mark(count, in.uleb()); break; }
        default: fail("unknown rebase");
        }
    }
}

enum Kind { Normal, Weak, Lazy };
void readBinds(Reader in, const std::vector<Segment> &segments, Kind kind, bool program, Fixups &out) {
    Places p{segments}; Bind bind{"", kind == Weak ? WEAK_LOOKUP : 0, false, kind == Lazy, 0};
    auto mark = [&](uint64_t skip) {
        const uint64_t address = p.address(); auto it = out.find(address);
        // One that is there already is a bind to a library, or this image's own definition.
        const bool keep = kind == Weak && it != out.end() && (it->second.bind || program);
        if (!keep) out[address] = {true, bind};
        p.offset += 8 + skip;
    };
    while (in.more()) {
        const uint8_t b = in.byte(), value = b & 0x0f;
        switch (b & 0xf0) {
        case 0x00: if (kind != Lazy) return; break;          // ends one entry of the lazy list, not the list
        case 0x10: bind.ordinal = value; break;
        case 0x20: bind.ordinal = (int)in.uleb(); break;
        case 0x30: bind.ordinal = value ? (int8_t)(0xf0 | value) : 0; break;
        case 0x40: bind.weak = value & 1; bind.name = in.text(); break;
        case 0x50: if (value != 1) fail("unusual bind"); break;
        case 0x60: bind.addend = in.sleb(); break;
        case 0x70: p.segment = value; p.offset = in.uleb(); break;
        case 0x80: p.offset += in.uleb(); break;
        case 0x90: mark(0); break;
        case 0xa0: mark(in.uleb()); break;
        case 0xb0: mark(value * 8u); break;
        case 0xc0: { uint64_t count = in.uleb(), skip = in.uleb(); while (count--) mark(skip); break; }
        default: fail("unknown bind");
        }
    }
}

// Makes room for `more` bytes at `at` in __LINKEDIT, the last segment.
void insertInLinkedit(Bytes &d, uint64_t at, uint32_t more) {
    uint64_t c = 32; bool grown = false;
    auto shift = [&](uint64_t field) { const uint32_t v = load<uint32_t>(d, field); if (v && v >= at) store<uint32_t>(d, field, v + more); };
    for (uint32_t i = 0, n = load<uint32_t>(d, 16); i < n; i++) {
        const uint32_t cmd = load<uint32_t>(d, c), size = load<uint32_t>(d, c + 4);
        switch (cmd) {
        case LC_SEGMENT: {
            const uint64_t offset = load<uint64_t>(d, c + 40), length = load<uint64_t>(d, c + 48);
            if (offset > at || offset + length < at) { if (offset > at && length) fail("a segment follows __LINKEDIT"); break; }
            if (strncmp((const char *)d.data() + c + 8, "__LINKEDIT", 16)) break;
            store<uint64_t>(d, c + 48, length + more);
            store<uint64_t>(d, c + 32, std::max(load<uint64_t>(d, c + 32), (length + more + PAGE - 1) / PAGE * PAGE));
            grown = true; break;
        }
        case 0x2: shift(c + 8); shift(c + 16); break;                                          // LC_SYMTAB
        case 0xB: for (int k = 0; k < 6; k++) shift(c + 32 + (uint64_t)k * 8); break;          // LC_DYSYMTAB
        case LC_INFO: case LC_INFO_ONLY: shift(c + 40); break;                                 // its exports; the lists are done with
        case 0x1D: case 0x1E: case 0x26: case 0x29: case 0x2B: case 0x2E: case LC_TRIE: shift(c + 8); break;
        }
        c += size;
    }
    if (!grown) fail("no room for chained fixups");
    d.insert(d.begin() + (ptrdiff_t)at, more, 0);
}

} // namespace

bool encore_has_classic_fixups(const Bytes &d) {
    if (!encore_is_macho(d)) return false;
    bool classic = false, chained = false; uint64_t at = 32;
    for (uint32_t i = 0, n = load<uint32_t>(d, 16); i < n; i++) {
        const uint32_t cmd = load<uint32_t>(d, at), size = load<uint32_t>(d, at + 4);
        if (size < 8) return false;
        classic |= cmd == LC_INFO || cmd == LC_INFO_ONLY; chained |= cmd == LC_CHAINED;
        at += size;
    }
    return classic && !chained;
}

void encore_classic_imports(const Bytes &d, const std::function<void(const std::string &, int, bool)> &body) {
    std::vector<Segment> segments; uint64_t info = 0, at = 32;
    for (uint32_t i = 0, n = load<uint32_t>(d, 16); i < n; i++) {
        const uint32_t cmd = load<uint32_t>(d, at), size = load<uint32_t>(d, at + 4);
        if (size < 8) fail("bad load command");
        if (cmd == LC_SEGMENT) segments.push_back({load<uint64_t>(d, at + 24), load<uint64_t>(d, at + 32), load<uint64_t>(d, at + 40), load<uint64_t>(d, at + 48), load<uint32_t>(d, at + 60)});
        if (cmd == LC_INFO || cmd == LC_INFO_ONLY) info = at;
        at += size;
    }
    if (!info) fail("no LC_DYLD_INFO");
    Fixups binds;
    for (int i : {1, 3}) readBinds(Reader(d, load<uint32_t>(d, info + 8 + (uint64_t)i * 8), load<uint32_t>(d, info + 12 + (uint64_t)i * 8)), segments, i == 3 ? Lazy : Normal, false, binds);
    std::set<std::tuple<std::string, int, bool>> seen;
    for (auto &[address, f] : binds) if (seen.emplace(f.to.name, f.to.ordinal, f.to.weak).second) body(f.to.name, f.to.ordinal, f.to.weak);
}

Bytes encore_chain_fixups(const Bytes &original, bool optionalCalls) {
    if (!encore_has_classic_fixups(original)) fail("no LC_DYLD_INFO");
    if (load<uint32_t>(original, 4) != 0x0100000C || (load<uint32_t>(original, 8) & 0xffffff) == 2) fail("not arm64");
    Bytes data = original;
    const uint32_t ncmds = load<uint32_t>(data, 16), sizeofcmds = load<uint32_t>(data, 20);
    const bool program = load<uint32_t>(data, 12) == EXECUTE;
    std::vector<Segment> segments; uint64_t info = 0, at = 32, base = ~0ULL; uint32_t libraries = 0;
    for (uint32_t i = 0; i < ncmds; i++) {
        const uint32_t cmd = load<uint32_t>(data, at), size = load<uint32_t>(data, at + 4);
        if (size < 8 || at + size > 32 + (uint64_t)sizeofcmds) fail("bad load command");
        if (cmd == LC_SEGMENT) {
            Segment s{load<uint64_t>(data, at + 24), load<uint64_t>(data, at + 32), load<uint64_t>(data, at + 40), load<uint64_t>(data, at + 48), load<uint32_t>(data, at + 60)};
            if (s.offset > data.size() || s.fileSize > data.size() - s.offset) fail("segment outside the file");
            if (s.fileSize && !s.offset) base = s.address;   // the one with the header
            segments.push_back(s);
            for (uint32_t k = 0, n = load<uint32_t>(data, at + 64); k < n; k++) {
                const uint64_t flags = at + 72 + (uint64_t)k * 80 + 64; const uint32_t f = load<uint32_t>(data, flags);
                if ((f & SECTION_TYPE) == LAZY) store<uint32_t>(data, flags, (f & ~SECTION_TYPE) | NON_LAZY);
            }
        }
        if (cmd == LC_INFO || cmd == LC_INFO_ONLY) { if (info || size != 48) fail("bad LC_DYLD_INFO"); info = at; }
        if (cmd == 0xC || cmd == 0x80000018 || cmd == 0x8000001F || cmd == 0x80000023 || cmd == 0x20) libraries++;
        at += size;
    }
    if (base == ~0ULL) fail("no segment with the header");

    uint32_t lists[5][2];                                    // rebase, bind, weak bind, lazy bind, exports: offset and size
    for (int i = 0; i < 5; i++) for (int k = 0; k < 2; k++) lists[i][k] = load<uint32_t>(original, info + 8 + (uint64_t)i * 8 + (uint64_t)k * 4);
    auto list = [&](int i) { return Reader(original, lists[i][0], lists[i][1]); };
    Fixups fixups;
    readRebases(list(0), segments, fixups);
    readBinds(list(1), segments, Normal, program, fixups);
    readBinds(list(3), segments, Lazy, program, fixups);
    readBinds(list(2), segments, Weak, program, fixups);
    if (optionalCalls) for (auto &[address, f] : fixups) if (f.bind && f.to.lazy) f.to.weak = true;
    if (fixups.empty()) fail("no fixups");

    // One import for each name, library and way of use. Few libraries: the compact form, which the compat library reads too.
    bool far = false;
    for (auto &[address, f] : fixups) if (f.bind) {
        if (f.to.ordinal < WEAK_LOOKUP || f.to.ordinal > (int)libraries) fail("bind to an unknown library");
        far |= f.to.addend < 0 || f.to.addend > 255;
        if (f.to.addend != (int32_t)f.to.addend) fail("unusual addend");
    }
    const uint32_t format = libraries > 230 ? 3 : far ? 2 : 1;       // the rewriter adds a few libraries, and 0xF1 up are special
    using Key = std::tuple<std::string, int, bool, bool, int64_t>;
    std::map<Key, uint32_t> imports; std::vector<Key> order;
    auto importOf = [&](const Bind &b) {
        Key key{b.name, b.ordinal, b.weak, b.lazy, format == 1 ? 0 : b.addend};
        auto [it, added] = imports.emplace(key, (uint32_t)order.size());
        if (added) order.push_back(key);
        return it->second;
    };

    // The chains, page by page, and where each begins.
    std::vector<std::vector<uint16_t>> starts(segments.size());
    for (size_t s = 0; s < segments.size(); s++) {
        const Segment &segment = segments[s];
        const auto first = fixups.lower_bound(segment.address), last = fixups.lower_bound(segment.address + segment.fileSize);
        if (first == last) continue;
        if ((segment.address - base) % PAGE || (segment.fileSize + PAGE - 1) / PAGE > 0xffff) fail("unusual segment");
        starts[s].assign((segment.fileSize + PAGE - 1) / PAGE, 0xffff);
        for (auto it = first; it != last; ++it) {
            const uint64_t offset = it->first - segment.address, page = offset / PAGE; auto after = std::next(it);
            if (starts[s][page] == 0xffff) starts[s][page] = (uint16_t)(offset % PAGE);
            uint64_t next = 0;
            if (after != last) {
                if (after->first - it->first < 8) fail("fixups overlap");
                if ((after->first - segment.address) / PAGE == page) next = (after->first - it->first) / 4;
            }
            uint64_t value;
            if (it->second.bind) {
                const uint32_t import = importOf(it->second.to);
                if (import > 0xffffff) fail("too many imports");
                value = 1ULL << 63 | (format == 1 ? (uint64_t)it->second.to.addend << 24 : 0) | import;
            } else {
                const uint64_t target = load<uint64_t>(original, segment.offset + offset), high = target >> 56, low = target & 0xffffffffffffffULL;
                if (low < base || low - base >= 1ULL << 36) fail("pointer outside the image");
                value = high << 36 | (low - base);
            }
            store<uint64_t>(data, segment.offset + offset, value | next << 51);
        }
    }

    Bytes table; auto align = [&](size_t to) { while (table.size() % to) table.push_back(0); };
    for (uint32_t zero = 0, i = 0; i < 7; i++) append(table, zero);  // the header, filled in below
    align(8);
    const uint32_t startsAt = (uint32_t)table.size();
    append(table, (uint32_t)segments.size());
    for (size_t s = 0; s < segments.size(); s++) append<uint32_t>(table, 0);
    for (size_t s = 0; s < segments.size(); s++) {
        if (starts[s].empty()) continue;
        align(8);
        store<uint32_t>(table, startsAt + 4 + s * 4, (uint32_t)table.size() - startsAt);
        append(table, (uint32_t)(22 + starts[s].size() * 2)); append<uint16_t>(table, PAGE); append<uint16_t>(table, POINTER_64_OFFSET);
        append<uint64_t>(table, segments[s].address - base); append<uint32_t>(table, 0); append(table, (uint16_t)starts[s].size());
        for (uint16_t start : starts[s]) append(table, start);
    }
    align(16);
    const uint32_t importsAt = (uint32_t)table.size(); Bytes names = {0};
    for (auto &[name, ordinal, weak, lazy, addend] : order) {        // each its own copy of the name: the rewriter changes some in place
        if (format != 3 && names.size() >= 1u << 23) fail("too many names");
        if (format == 3) { append(table, (uint64_t)(uint16_t)ordinal | (uint64_t)weak << 16 | (uint64_t)names.size() << 32); append(table, addend); }
        else { append(table, (uint32_t)(uint8_t)ordinal | (uint32_t)weak << 8 | (uint32_t)names.size() << 9); if (format == 2) append(table, (int32_t)addend); }
        names.insert(names.end(), name.begin(), name.end()); names.push_back(0);
    }
    const uint32_t namesAt = (uint32_t)table.size();
    table.insert(table.end(), names.begin(), names.end()); align(8);
    const uint32_t header[7] = {0, startsAt, importsAt, namesAt, (uint32_t)order.size(), format, 0};
    memcpy(table.data(), header, sizeof header);

    // The old lists follow one another, with a few bytes between them at most.
    std::vector<std::pair<uint64_t, uint64_t>> room;
    for (int i = 0; i < 4; i++) if (lists[i][1]) room.push_back({lists[i][0], (uint64_t)lists[i][0] + lists[i][1]});
    std::sort(room.begin(), room.end());
    std::pair<uint64_t, uint64_t> best{0, 0}, run{0, 0};
    for (auto &r : room) {
        if (run.second && r.first >= run.second && r.first - run.second < 16) run.second = r.second; else run = r;
        if (run.second - run.first > best.second - best.first) best = run;
    }
    const uint64_t to = (best.first + 7) & ~7ULL;
    for (auto &r : room) memset(data.data() + r.first, 0, r.second - r.first);
    if (to + table.size() > best.second) {
        const uint32_t more = (uint32_t)((to + table.size() - best.second + 15) & ~15ULL);
        if (lists[4][1] && lists[4][0] >= best.second) lists[4][0] += more;
        insertInLinkedit(data, best.second, more);
    }
    memcpy(data.data() + to, table.data(), table.size());

    // One command of 48 bytes becomes two of 16.
    const uint32_t commands[8] = {LC_CHAINED, 16, (uint32_t)to, (uint32_t)table.size(), LC_TRIE, 16, lists[4][0], lists[4][1]};
    const uint64_t end = 32 + (uint64_t)sizeofcmds, used = lists[4][1] ? 32 : 16;
    memcpy(data.data() + info, commands, used);
    memmove(data.data() + info + used, data.data() + info + 48, end - info - 48);
    memset(data.data() + end - (48 - used), 0, 48 - used);
    store<uint32_t>(data, 16, ncmds + (used == 32)); store<uint32_t>(data, 20, sizeofcmds - (uint32_t)(48 - used));
    return data;
}
