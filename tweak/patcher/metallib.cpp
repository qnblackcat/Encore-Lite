// Retarget a Metal library built for a newer OS (AIR 2.6-2.9) so iOS 16's compiler accepts it.
//
// C++ port of scripts/modern/retarget_metallib.py, which documents what is changed and why. The two must give the same
// bytes (tweak/tests/parity_metallib.py); quirks of the Python version are kept on purpose where they affect output.
// Anything a function's bitcode does that is not handled throws, and that function is left as it was.
#include "metallib.h"

#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <array>
#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <unordered_map>

namespace {

using u8 = uint8_t;
using u16 = uint16_t;
using u32 = uint32_t;
using u64 = uint64_t;
using i64 = int64_t;
using Bytes = std::vector<u8>;
using Ops = std::vector<u64>;

struct Unconvertible : std::runtime_error { using std::runtime_error::runtime_error; };
[[noreturn]] void fail(const std::string &why) { throw Unconvertible(why); }
void check(bool ok, const char *why) { if (!ok) fail(why); }

template <class T> T load(const Bytes &d, size_t at) {
    if (at + sizeof(T) > d.size()) fail("truncated data");
    T v; memcpy(&v, d.data() + at, sizeof v); return v;
}
template <class T> void store(Bytes &d, size_t at, T v) {
    if (at + sizeof(T) > d.size()) fail("truncated data");
    memcpy(d.data() + at, &v, sizeof v);
}
Bytes slice(const Bytes &d, size_t from, size_t to) {
    from = std::min(from, d.size()); to = std::min(std::max(to, from), d.size());
    return Bytes(d.begin() + from, d.begin() + to);
}
void append(Bytes &d, const Bytes &s) { d.insert(d.end(), s.begin(), s.end()); }
std::array<u8, 32> sha256(const Bytes &d) {
    std::array<u8, 32> h; CC_SHA256(d.data(), (CC_LONG)d.size(), h.data()); return h;
}

// ------------------------------------------------------------------------------------------------ bitstream

enum Enc { Lit, Fixed, Vbr, Array, Char6, Blob };
struct AbbrevOp { Enc enc; u64 value; };
using Abbrev = std::vector<AbbrevOp>;

enum Kind { BlockItem, DefineItem, RecordItem };
struct Item {
    Kind kind;
    // Block
    u64 id = 0, width = 0;
    std::vector<Item *> items;
    // Define
    Abbrev define;
    // Record
    u64 abbrev = 3, code = 0;
    Ops ops;
    Bytes blob;
    bool hasBlob = false;
    bool isRecord() const { return kind == RecordItem; }
    bool isBlock() const { return kind == BlockItem; }
};

struct Arena {
    std::vector<std::unique_ptr<Item>> all;
    Item *make(Kind k) { all.emplace_back(new Item{k}); return all.back().get(); }
    Item *record(u64 abbrev, u64 code, Ops ops) {
        Item *r = make(RecordItem); r->abbrev = abbrev; r->code = code; r->ops = std::move(ops); return r;
    }
    Item *block(u64 id, u64 width) { Item *b = make(BlockItem); b->id = id; b->width = width; return b; }
};

const char kChar6[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._";
using BlockInfo = std::map<i64, std::vector<Abbrev>>;

struct Reader {
    const u8 *d; size_t size; u64 pos = 0;
    explicit Reader(const Bytes &b) : d(b.data()), size(b.size()) {}
    u64 read(u64 n) {
        if (!n) return 0;
        check(n <= 64, "field too wide");
        unsigned __int128 v = 0; size_t first = pos >> 3, last = (pos + n + 7) >> 3;
        for (size_t i = first; i < last && i < size; i++) v |= (unsigned __int128)d[i] << (8 * (i - first));
        v >>= pos & 7; pos += n;
        return n == 64 ? (u64)v : (u64)v & ((1ULL << n) - 1);
    }
    u64 vbr(u64 n) {
        check(n >= 2, "bad vbr width");
        u64 hi = 1ULL << (n - 1), v = 0; unsigned shift = 0;
        for (;;) {
            check(pos <= size * 8 + 64, "ran off the end");
            u64 c = read(n);
            if (shift < 64) v |= (c & (hi - 1)) << shift;
            if (!(c & hi)) return v;
            shift += (unsigned)n - 1;
        }
    }
    void align() { pos = (pos + 31) & ~31ULL; }
};

Abbrev readAbbrev(Reader &r) {
    Abbrev ops;
    for (u64 i = 0, n = r.vbr(5); i < n; i++) {
        if (r.read(1)) { ops.push_back({Lit, r.vbr(8)}); continue; }
        switch (r.read(3)) {
        case 1: ops.push_back({Fixed, r.vbr(5)}); break;
        case 2: ops.push_back({Vbr, r.vbr(5)}); break;
        case 3: ops.push_back({Array, 0}); break;
        case 4: ops.push_back({Char6, 0}); break;
        case 5: ops.push_back({Blob, 0}); break;
        default: fail("bad abbreviation encoding");
        }
    }
    return ops;
}

u64 readScalar(Reader &r, const AbbrevOp &op) {
    switch (op.enc) {
    case Lit: return op.value;
    case Fixed: return r.read(op.value);
    case Vbr: return op.value ? r.vbr(op.value) : 0;
    case Char6: return (u8)kChar6[r.read(6)];
    default: fail("bad scalar");
    }
}

void readBlock(Reader &r, Item *blk, BlockInfo &info, Arena &arena, int depth = 0) {
    check(depth < 64, "nested too deep");
    std::vector<Abbrev> abbrevs = info[(i64)blk->id];
    i64 current = -1;
    for (;;) {
        check(r.pos <= r.size * 8, "ran off the end");
        u64 a = r.read(blk->width);
        if (a == 0) { r.align(); return; }
        if (a == 1) {
            u64 id = r.vbr(8), w = r.vbr(4); r.align(); u64 length = r.read(32);
            Item *sub = arena.block(id, w);
            u64 end = r.pos + length * 32;
            readBlock(r, sub, info, arena, depth + 1);
            check(r.pos == end, "block length");
            blk->items.push_back(sub);
        } else if (a == 2) {
            Item *d = arena.make(DefineItem); d->define = readAbbrev(r);
            blk->items.push_back(d);
            if (blk->id == 0) info[current].push_back(d->define);
            else abbrevs.push_back(d->define);
        } else if (a == 3) {
            u64 code = r.vbr(6), n = r.vbr(6);
            check(n <= r.size * 8, "record length");
            Ops ops(n);
            for (u64 &o : ops) o = r.vbr(6);
            if (blk->id == 0 && code == 1) current = (i64)ops.at(0);
            blk->items.push_back(arena.record(3, code, std::move(ops)));
        } else {
            const Abbrev ab = abbrevs.at(a - 4);
            Ops vals; Bytes blob; bool hasBlob = false;
            for (size_t i = 0; i < ab.size();) {
                if (ab[i].enc == Array) {
                    u64 n = r.vbr(6); const AbbrevOp el = ab.at(i + 1);
                    check(n <= r.size * 8, "array length");
                    for (u64 k = 0; k < n; k++) vals.push_back(readScalar(r, el));
                    i += 2;
                } else if (ab[i].enc == Blob) {
                    u64 n = r.vbr(6); r.align();
                    check(n <= r.size, "blob length");
                    blob.assign(r.d + std::min<u64>(r.pos >> 3, r.size), r.d + std::min<u64>((r.pos >> 3) + n, r.size));
                    hasBlob = true; r.pos += n * 8; r.align(); i++;
                } else vals.push_back(readScalar(r, ab[i++]));
            }
            Item *rec = arena.record(a, vals.at(0), Ops(vals.begin() + 1, vals.end()));
            rec->blob = std::move(blob); rec->hasBlob = hasBlob;
            blk->items.push_back(rec);
        }
    }
}

struct Module { std::vector<Item *> top; Bytes trailing; };

Module parseBitcode(const Bytes &data, Arena &arena) {
    check(data.size() >= 4 && !memcmp(data.data(), "BC\xc0\xde", 4), "not bitcode");
    Reader r(data); r.pos = 32;
    Module m; BlockInfo info;
    while (r.pos + 32 <= data.size() * 8) {
        if (r.read(2) != 1) break;
        u64 id = r.vbr(8), w = r.vbr(4); r.align(); u64 length = r.read(32);
        Item *blk = arena.block(id, w);
        u64 end = r.pos + length * 32;
        readBlock(r, blk, info, arena);
        check(r.pos == end, "block length");
        m.top.push_back(blk);
    }
    m.trailing = slice(data, r.pos >> 3, data.size());
    return m;
}

struct Writer {
    Bytes buf; unsigned __int128 cur = 0; unsigned nbits = 0;
    u64 pos() const { return buf.size() * 8 + nbits; }
    void write(u64 v, u64 n) {
        if (!n) return;
        check(n >= 64 || v < (1ULL << n), "value does not fit");
        cur |= (unsigned __int128)v << nbits; nbits += (unsigned)n;
        while (nbits >= 8) { buf.push_back((u8)cur); cur >>= 8; nbits -= 8; }
    }
    void vbr(u64 v, u64 n) {
        u64 hi = 1ULL << (n - 1);
        while (v >= hi) { write((v & (hi - 1)) | hi, n); v >>= n - 1; }
        write(v, n);
    }
    void align() {
        if (nbits) write(0, 8 - nbits);
        while (buf.size() % 4) buf.push_back(0);
    }
};

void writeAbbrev(Writer &w, const Abbrev &ab) {
    w.vbr(ab.size(), 5);
    for (const AbbrevOp &op : ab) {
        if (op.enc == Lit) { w.write(1, 1); w.vbr(op.value, 8); continue; }
        w.write(0, 1); w.write((u64)op.enc, 3);        // Fixed 1, Vbr 2, Array 3, Char6 4, Blob 5
        if (op.enc == Fixed || op.enc == Vbr) w.vbr(op.value, 5);
    }
}

void writeScalar(Writer &w, const AbbrevOp &op, u64 v) {
    switch (op.enc) {
    case Lit: check(v == op.value, "literal changed"); break;
    case Fixed: w.write(v, op.value); break;
    case Vbr: if (op.value) w.vbr(v, op.value); else check(v == 0, "value in an empty field"); break;
    case Char6: {
        const char *p = v && v < 128 ? strchr(kChar6, (int)v) : nullptr;
        check(p != nullptr, "not a char6"); w.write((u64)(p - kChar6), 6); break;
    }
    default: fail("bad scalar");
    }
}

using Positions = std::unordered_map<const Item *, u64>;

void writeBlock(Writer &w, const Item *blk, u64 outer, BlockInfo &info, Positions *pos) {
    if (pos) (*pos)[blk] = w.pos();
    w.write(1, outer); w.vbr(blk->id, 8); w.vbr(blk->width, 4); w.align();
    size_t lengthAt = w.buf.size(); w.write(0, 32);
    size_t start = w.buf.size();
    std::vector<Abbrev> abbrevs = info[(i64)blk->id];
    i64 current = -1;
    for (const Item *it : blk->items) {
        if (it->isBlock()) writeBlock(w, it, blk->width, info, pos);
        else if (it->kind == DefineItem) {
            w.write(2, blk->width); writeAbbrev(w, it->define);
            if (blk->id == 0) info[current].push_back(it->define);
            else abbrevs.push_back(it->define);
        } else {
            if (pos) (*pos)[it] = w.pos();
            if (it->abbrev == 3) {
                w.write(3, blk->width); w.vbr(it->code, 6); w.vbr(it->ops.size(), 6);
                for (u64 o : it->ops) w.vbr(o, 6);
                if (blk->id == 0 && it->code == 1) current = (i64)it->ops.at(0);
            } else {
                w.write(it->abbrev, blk->width);
                const Abbrev &ab = abbrevs.at(it->abbrev - 4);
                size_t vi = 0, count = it->ops.size() + 1;
                auto val = [&](size_t i) { return i ? it->ops.at(i - 1) : it->code; };
                for (size_t i = 0; i < ab.size();) {
                    if (ab[i].enc == Array) {
                        const AbbrevOp &el = ab.at(i + 1);
                        w.vbr(vi < count ? count - vi : 0, 6);
                        for (; vi < count; vi++) writeScalar(w, el, val(vi));
                        i += 2;
                    } else if (ab[i].enc == Blob) {
                        check(it->hasBlob, "blob missing");
                        w.vbr(it->blob.size(), 6); w.align();
                        append(w.buf, it->blob); w.align(); i++;
                    } else { writeScalar(w, ab[i], val(vi)); vi++; i++; }
                }
            }
        }
    }
    w.write(0, blk->width); w.align();
    store<u32>(w.buf, lengthAt, (u32)((w.buf.size() - start) / 4));
}

Bytes writeBitcode(const Module &m, Positions *pos = nullptr) {
    Writer w; w.buf = {'B', 'C', 0xc0, 0xde};
    BlockInfo info;
    for (const Item *blk : m.top) writeBlock(w, blk, 2, info, pos);
    w.align();
    append(w.buf, m.trailing);
    return w.buf;
}

// ---------------------------------------------------------------------------------------------- module helpers

enum : u64 { MODULE = 8, PARAMATTR = 9, PARAMATTR_GROUP = 10, CONSTANTS = 11, FUNCTION = 12, METADATA = 15, ATTACHMENT = 16,
             TYPE = 17, BUNDLES = 21, METADATA_KIND = 22, STRTAB = 23 };

std::vector<Item *> find(const Item *blk, u64 id) {
    std::vector<Item *> out;
    for (Item *i : blk->items) if (i->isBlock() && i->id == id) out.push_back(i);
    return out;
}
Item *first(const std::vector<Item *> &v) { return v.at(0); }
Item *moduleBlock(const Module &m) {
    for (Item *b : m.top) if (b->id == MODULE) return b;
    fail("no module block");
}
i64 decodeSigned(u64 v) { return v & 1 ? -(i64)(v >> 1) : (i64)(v >> 1); }
u64 encodeSigned(i64 v) { return v >= 0 ? (u64)v << 1 : ((u64)(-v) << 1) | 1; }
bool isGlobalValue(const Item *r) {       // GLOBALVAR, FUNCTION, ALIAS, ALIAS_OLD, IFUNC
    return r->isRecord() && (r->code == 7 || r->code == 8 || r->code == 14 || r->code == 9 || r->code == 15);
}
std::string text(const Ops &ops, size_t from = 0) {
    std::string s; for (size_t i = from; i < ops.size(); i++) { check(ops[i] < 256, "not a byte"); s.push_back((char)ops[i]); } return s;
}
Ops bytesOf(const std::string &s) { Ops o; for (char c : s) o.push_back((u8)c); return o; }
std::vector<Item *> typeRecords(const Item *mod) {
    std::vector<Item *> out;
    for (Item *r : first(find(mod, TYPE))->items) if (r->isRecord() && r->code != 1 && r->code != 19) out.push_back(r);
    return out;
}

enum ConstKind { Null, Int, Other };
struct ModuleConst { i64 type; ConstKind kind; i64 value; };
struct ModuleValues { i64 globals = 0, next = 0; std::map<i64, ModuleConst> consts; };

ModuleValues moduleValues(const Item *mod) {
    ModuleValues v;
    for (const Item *it : mod->items) if (isGlobalValue(it)) v.globals++;
    v.next = v.globals;
    auto cb = find(mod, CONSTANTS);
    if (cb.empty()) return v;
    i64 cur = -1;
    for (const Item *it : cb[0]->items) {
        if (!it->isRecord()) continue;
        if (it->code == 1) { cur = (i64)it->ops.at(0); continue; }
        ModuleConst c{cur, Other, (i64)it->code};
        if (it->code == 2) c = {cur, Null, 0};
        else if (it->code == 4) c = {cur, Int, decodeSigned(it->ops.at(0))};
        v.consts[v.next++] = c;
    }
    return v;
}

struct TypeDef { u64 code; Ops ops; };

struct Context {
    const Item *mod;
    std::set<i64> lowered;                  // intrinsics whose every call was lowered away
    std::map<i64, std::string> names;
    std::vector<TypeDef> types;
    ModuleValues values;
    std::vector<i64> functionTypes;
    i64 voidType = -1;

    Context(const Item *m, const std::vector<Item *> &top) : mod(m) {
        const Bytes *blob = nullptr;
        for (Item *b : top) if (b->id == STRTAB) {
            for (Item *r : b->items) if (r->isRecord() && r->hasBlob) { blob = &r->blob; break; }
            break;
        }
        i64 id = 0;
        for (const Item *r : mod->items) if (isGlobalValue(r)) {
            if ((r->code == 7 || r->code == 8) && r->ops.size() > 1) {
                Bytes s = blob ? slice(*blob, r->ops[0], r->ops[0] + r->ops[1]) : Bytes();
                names[id] = std::string(s.begin(), s.end());
            }
            id++;
        }
        for (Item *r : typeRecords(mod)) types.push_back({r->code, r->ops});
        values = moduleValues(mod);
        for (const Item *r : mod->items) if (r->isRecord() && r->code == 8 && r->ops.at(4) == 0) functionTypes.push_back((i64)r->ops.at(2));
        for (size_t i = 0; i < types.size(); i++) if (types[i].code == 2) { voidType = (i64)i; break; }
    }
    u64 code(i64 t) const { return types.at((size_t)t).code; }
    const Ops &ops(i64 t) const { return types.at((size_t)t).ops; }
    i64 findType(u64 code, const Ops &want) const {
        for (size_t i = 0; i < types.size(); i++) if (types[i].code == code && types[i].ops == want) return (i64)i;
        return -1;
    }
};

// ------------------------------------------------------------------------------------------- function bodies

struct Inst; struct LocalConst;
struct Target {
    enum { ModuleValue, Forward, Argument, Constant, Instruction } kind = ModuleValue;
    i64 id = 0;                 // ModuleValue, Forward, Argument
    LocalConst *constant = nullptr;
    Inst *inst = nullptr;
    static Target module(i64 id) { Target t; t.id = id; return t; }
    static Target of(LocalConst *c) { Target t; t.kind = Constant; t.constant = c; return t; }
    static Target of(Inst *i) { Target t; t.kind = Instruction; t.inst = i; return t; }
};
struct Operand {
    enum { Raw, Ref, Abs } kind = Raw;
    u64 raw = 0;
    Target target;
    bool pair = false, isSigned = false;    // pair: a type id follows when the value is a forward reference
    i64 forwardType = -1;
    static Operand number(u64 v) { Operand o; o.raw = v; return o; }
    static Operand ref(Target t, bool pair) { Operand o; o.kind = Ref; o.target = t; o.pair = pair; return o; }
};
struct Inst { u64 code; std::vector<Operand> items; u64 abbrev; bool hasValue = false; i64 type = -1; };
struct LocalConst {
    i64 type; Item *rec;
    enum { None, Aggregate, Cast, Unsupported } refs = None;
    std::vector<Target> targets;
    u64 castOp = 0, castType = 0;
    bool negativeZero = false;
};
struct Function {
    Context &ctx; Arena &arena; Item *block;
    std::vector<i64> args;                  // types
    std::vector<std::unique_ptr<LocalConst>> consts;
    std::vector<std::unique_ptr<Inst>> storage;
    struct Entry { enum { Consts, Sub, Instruction } kind; Item *item; Inst *inst; };
    std::vector<Entry> items;
    std::vector<Inst *> insts;              // those with a value
    u64 setTypeAbbrev = 4;
    Function(Context &c, Arena &a, Item *b) : ctx(c), arena(a), block(b) {}
    LocalConst *addConst(i64 type, Item *rec) { consts.emplace_back(new LocalConst{type, rec}); return consts.back().get(); }
    Inst *addInst(u64 code, std::vector<Operand> ops, u64 abbrev) {
        storage.emplace_back(new Inst{code, std::move(ops), abbrev}); return storage.back().get();
    }
};

bool producesValue(u64 c) {
    static const std::set<u64> codes = {2, 3, 6, 7, 8, 16, 19, 20, 26, 27, 28, 29, 41, 43, 46, 56, 58, 59, 38};
    return codes.count(c) != 0;
}

std::unique_ptr<Function> decodeFunction(Context &ctx, Arena &arena, Item *fb, size_t index) {
    auto holder = std::make_unique<Function>(ctx, arena, fb);
    Function &F = *holder;
    const Ops &signature = ctx.ops(ctx.functionTypes.at(index));
    for (size_t i = 2; i < signature.size(); i++) F.args.push_back((i64)signature[i]);
    for (Item *it : fb->items) if (it->isBlock() && it->id == CONSTANTS) {
        i64 cur = -1;
        for (Item *r : it->items) if (r->isRecord()) {
            if (r->code == 1) { cur = (i64)r->ops.at(0); F.setTypeAbbrev = r->abbrev; }
            else F.addConst(cur, r);
        }
    }
    const i64 nmod = ctx.values.next, nargs = (i64)F.args.size(), nconst = (i64)F.consts.size();
    auto constantRef = [&](u64 id) {
        if ((i64)id < nmod) return Target::module((i64)id);
        i64 j = (i64)id - nmod - nargs;
        if (j >= 0 && j < nconst) return Target::of(F.consts[(size_t)j].get());
        fail("constant refers to a non-constant value");
    };
    for (auto &c : F.consts) {
        static const std::set<u64> plain = {2, 3, 4, 5, 6, 8, 9, 22, 26};
        if (c->rec->code == 7) { c->refs = LocalConst::Aggregate; for (u64 a : c->rec->ops) c->targets.push_back(constantRef(a)); }
        else if (c->rec->code == 11) {
            c->refs = LocalConst::Cast; c->castOp = c->rec->ops.at(0); c->castType = c->rec->ops.at(1);
            c->targets.push_back(constantRef(c->rec->ops.at(2)));
        } else if (!plain.count(c->rec->code)) c->refs = LocalConst::Unsupported;
    }
    i64 n = nmod + nargs + nconst;
    auto key = [&](i64 id) {
        if (id < nmod) return Target::module(id);
        i64 j = id - nmod;
        Target t;
        if (j < nargs) { t.kind = Target::Argument; t.id = j; return t; }
        j -= nargs;
        if (j < nconst) return Target::of(F.consts[(size_t)j].get());
        j -= nconst;
        if (j < (i64)F.insts.size()) return Target::of(F.insts[(size_t)j]);
        t.kind = Target::Forward; t.id = j; return t;
    };

    for (Item *it : fb->items) {
        if (it->isBlock()) {
            F.items.push_back({it->id == CONSTANTS ? Function::Entry::Consts : Function::Entry::Sub, it, nullptr});
            continue;
        }
        if (it->kind == DefineItem) continue;
        const u64 c = it->code; const Ops &o = it->ops;
        size_t pos = 0;
        std::vector<Operand> items;
        auto vt = [&] {
            u64 rel = o.at(pos++);
            i64 a = (i64)((u64)(n - (i64)rel) & 0xffffffffULL);
            Operand r = Operand::ref(key(a), true);
            if (a >= n) r.forwardType = (i64)o.at(pos++);
            items.push_back(r);
        };
        auto v = [&](bool isSigned = false) {
            u64 rel = o.at(pos++);
            i64 a = isSigned ? n - decodeSigned(rel) : (i64)((u64)(n - (i64)rel) & 0xffffffffULL);
            Operand r = Operand::ref(key(a), false); r.isSigned = isSigned;
            items.push_back(r);
        };
        auto one = [&] { items.push_back(Operand::number(o.at(pos++))); };
        auto rest = [&] { while (pos < o.size()) one(); };
        auto absolute = [&] { Operand r; r.kind = Operand::Abs; r.target = key((i64)o.at(pos++)); items.push_back(r); };
        bool hasValue = producesValue(c);
        switch (c) {
        case 1: case 33: case 35: case 36: rest(); break;
        case 2: vt(); v(); rest(); break;
        case 3: case 20: case 26: case 41: case 56: vt(); rest(); break;
        case 6: vt(); vt(); break;
        case 7: case 8: vt(); v(); vt(); break;
        case 10: if (!o.empty()) vt(); break;
        case 11: if (o.size() == 1) one(); else { one(); one(); v(); } break;
        case 12:
            one(); v(); one();
            while (pos < o.size()) { absolute(); one(); }
            break;
        case 15: break;
        case 16:
            one();
            for (size_t k = 0, pairs = (o.size() - 1) / 2; k < pairs; k++) { v(true); one(); }
            rest(); break;
        case 19: one(); one(); absolute(); rest(); break;
        case 27: case 44: case 45: vt(); vt(); rest(); break;
        case 28: vt(); v(); rest(); break;
        case 29: vt(); v(); vt(); rest(); break;
        case 34: {
            one();                                      // attributes
            u64 cc = o.at(pos); one();
            if (cc >> 17 & 1) one();                    // fast-math flags
            if (!(cc >> 15 & 1)) fail("call without explicit type");
            i64 type = (i64)o.at(pos); one();
            vt();                                       // callee
            const Ops &ft = ctx.ops(type);
            for (size_t k = 2; k < ft.size(); k++) { if (ctx.code((i64)ft[k]) == 5) one(); else v(); }
            while (pos < o.size()) vt();
            hasValue = (i64)ft.at(1) != ctx.voidType;
            break;
        }
        case 43: one(); one(); while (pos < o.size()) vt(); break;
        case 58: vt(); break;
        default: fail("function record code " + std::to_string(c));
        }
        if (pos != o.size()) fail("record not fully decoded");
        Inst *inst = F.addInst(c, std::move(items), it->abbrev);
        inst->hasValue = hasValue;
        F.items.push_back({Function::Entry::Instruction, nullptr, inst});
        if (hasValue) { F.insts.push_back(inst); n++; }
    }
    // Forward references, now that every instruction is known. Absolute operands keep theirs, as the Python version does.
    for (auto &inst : F.storage) for (Operand &o : inst->items)
        if (o.kind == Operand::Ref && o.target.kind == Target::Forward) o.target = Target::of(F.insts.at((size_t)o.target.id));
    return holder;
}

i64 typeOf(Function &F, const Target &target);
i64 typeOf(Function &F, const Operand &r) { return r.forwardType >= 0 ? r.forwardType : typeOf(F, r.target); }

i64 typeOf(Function &F, const Target &target) {
    Context &ctx = F.ctx;
    switch (target.kind) {
    case Target::ModuleValue: case Target::Forward: {
        auto found = ctx.values.consts.find(target.id);
        if (found == ctx.values.consts.end() || found->second.type < 0) fail("type of a module value");
        return found->second.type;
    }
    case Target::Argument: return F.args.at((size_t)target.id);
    case Target::Constant: return target.constant->type;
    case Target::Instruction: break;
    }
    Inst *inst = target.inst;
    if (inst->type >= 0) return inst->type;
    const auto &it = inst->items; i64 t = -1;
    auto raw = [&](size_t i) { check(it.at(i).kind == Operand::Raw, "operand kind"); return (i64)it[i].raw; };
    switch (inst->code) {
    case 2: case 56: case 58: case 29: case 7: case 27: t = typeOf(F, it.at(0)); break;
    case 3: case 20: t = raw(1); break;
    case 16: t = raw(0); break;
    case 6: t = (i64)ctx.ops(typeOf(F, it.at(0))).at(1); break;
    case 26:
        t = typeOf(F, it.at(0));
        for (size_t i = 1; i < it.size(); i++) {
            u64 code = ctx.code(t);
            if (code == 18 || code == 20) t = (i64)ctx.ops(t).at(1 + (size_t)raw(i));
            else if (code == 11) t = (i64)ctx.ops(t).at(1);
            else fail("extractvalue type");
        }
        break;
    case 8: {
        u64 n = ctx.ops(typeOf(F, it.at(2))).at(0), elt = ctx.ops(typeOf(F, it.at(0))).at(1);
        t = ctx.findType(12, {n, elt});
        if (t < 0) fail("no such vector type");
        break;
    }
    case 28: {
        i64 lt = typeOf(F, it.at(0)), i1 = ctx.findType(7, {1});
        check(i1 >= 0, "no i1 type");
        t = ctx.code(lt) == 12 ? ctx.findType(12, {ctx.ops(lt).at(0), (u64)i1}) : i1;
        if (t < 0) fail("no i1 vector type");
        break;
    }
    case 34: t = (i64)ctx.ops(raw(2 + ((u64)raw(1) >> 17 & 1))).at(1); break;
    default: fail("cannot infer a type");
    }
    return inst->type = t;
}

std::vector<Item *> encodeFunction(Function &F, i64 nmod) {
    const i64 nargs = (i64)F.args.size(), nconst = (i64)F.consts.size();
    std::unordered_map<const LocalConst *, i64> constOrder; std::unordered_map<const Inst *, i64> instOrder;
    for (i64 j = 0; j < nconst; j++) constOrder[F.consts[(size_t)j].get()] = j;
    for (auto &e : F.items) if (e.kind == Function::Entry::Instruction && e.inst->hasValue) instOrder.emplace(e.inst, (i64)instOrder.size());
    auto absolute = [&](const Target &t) -> i64 {
        switch (t.kind) {
        case Target::ModuleValue: case Target::Forward: return t.id;
        case Target::Argument: return nmod + t.id;
        case Target::Constant: return nmod + nargs + constOrder.at(t.constant);
        case Target::Instruction: return nmod + nargs + nconst + instOrder.at(t.inst);
        }
        fail("bad target");
    };
    i64 n = nmod + nargs + nconst;
    std::vector<Item *> out;
    for (auto &e : F.items) {
        if (e.kind == Function::Entry::Sub) { out.push_back(e.item); continue; }
        if (e.kind == Function::Entry::Consts) {
            Item *blk = F.arena.block(e.item->id, e.item->width);
            for (Item *i : e.item->items) if (i->kind == DefineItem) blk->items.push_back(i);
            i64 cur = -1; bool any = false;
            for (auto &c : F.consts) {
                if (!any || c->type != cur) { blk->items.push_back(F.arena.record(F.setTypeAbbrev, 1, {(u64)c->type})); cur = c->type; any = true; }
                Item *rec = c->rec;
                if (c->refs == LocalConst::Unsupported) { if (nmod != F.ctx.values.next) fail("constant cannot be renumbered"); }
                else if (c->refs != LocalConst::None) {
                    Ops ops;
                    if (c->refs == LocalConst::Aggregate) for (auto &t : c->targets) ops.push_back((u64)absolute(t));
                    else ops = {c->castOp, c->castType, (u64)absolute(c->targets[0])};
                    rec = F.arena.record(rec->abbrev, rec->code, ops);
                }
                blk->items.push_back(rec);
            }
            out.push_back(blk);
            continue;
        }
        Ops ops;
        for (const Operand &it : e.inst->items) {
            if (it.kind == Operand::Raw) { ops.push_back(it.raw); continue; }
            i64 a = absolute(it.target);
            if (it.kind == Operand::Abs) { ops.push_back((u64)a); continue; }
            if (it.isSigned) { i64 d = n - a; ops.push_back(d < 0 ? ((u64)-d << 1) | 1 : (u64)d << 1); }
            else ops.push_back((u64)(n - a) & 0xffffffffULL);
            if (it.pair && a >= n) ops.push_back((u64)typeOf(F, it));
        }
        out.push_back(F.arena.record(e.inst->abbrev, e.inst->code, ops));
        if (e.inst->hasValue) n++;
    }
    return out;
}

// -------------------------------------------------------------------------------------------------- passes

LocalConst *negativeZero(Function &F, i64 type) {
    for (auto &c : F.consts) if (c->type == type && c->negativeZero) return c.get();
    auto bits = [](u64 code) -> u64 { return code == 3 ? 0x80000000ULL : code == 4 ? 0x8000000000000000ULL : code == 10 ? 0x8000ULL : 0; };
    u64 code = F.ctx.code(type); const Ops &ops = F.ctx.ops(type);
    Item *rec;
    if (bits(code)) rec = F.arena.record(3, 6, {bits(code)});
    else if (code == 12 && bits(F.ctx.code((i64)ops.at(1)))) rec = F.arena.record(3, 22, Ops(ops.at(0), bits(F.ctx.code((i64)ops[1]))));
    else fail("fneg of an unsupported type");
    LocalConst *c = F.addConst(type, rec); c->negativeZero = true;
    return c;
}

int lowerUnaryOps(Function &F) {                        // fneg x -> fsub -0.0, x
    int n = 0;
    for (Inst *inst : F.insts) {
        if (inst->code != 56) continue;
        Operand x = inst->items.at(0);
        if (inst->items.at(1).raw != 0) fail("unary opcode");
        std::vector<Operand> flags(inst->items.begin() + 2, inst->items.end());
        i64 type = typeOf(F, x);
        LocalConst *c = negativeZero(F, type);
        inst->code = 2; inst->abbrev = 3;
        inst->items = {Operand::ref(Target::of(c), true), Operand::ref(x.target, false), Operand::number(1)};
        inst->items.insert(inst->items.end(), flags.begin(), flags.end());
        inst->type = type; n++;
    }
    return n;
}

int stripPhiFlags(Function &F) {
    int n = 0;
    for (Inst *inst : F.insts) if (inst->code == 16 && inst->items.size() % 2 == 0) { inst->items.pop_back(); n++; }
    return n;
}

Target intConst(Function &F, i64 type, i64 value) {
    for (auto &[id, c] : F.ctx.values.consts)
        if (c.type == type && ((c.kind == Int && c.value == value) || (c.kind == Null && value == 0))) return Target::module(id);
    Ops enc = {encodeSigned(value)};
    for (auto &c : F.consts) if (c->type == type && c->rec->code == 4 && c->rec->ops == enc) return Target::of(c.get());
    return Target::of(F.addConst(type, F.arena.record(3, 4, enc)));
}

int lowerFunnelShifts(Function &F) {                    // llvm.fshl/fshr -> shifts and an or
    Context &ctx = F.ctx; int n = 0;
    std::vector<Function::Entry> items;
    for (auto &e : F.items) {
        if (e.kind == Function::Entry::Instruction && e.inst->code == 34) {
            Inst *x = e.inst;
            size_t idx = 2 + (x->items.at(1).raw >> 17 & 1);
            Target callee = x->items.at(idx + 1).target;
            auto found = callee.kind == Target::ModuleValue || callee.kind == Target::Forward ? ctx.names.find(callee.id) : ctx.names.end();
            std::string name = found == ctx.names.end() ? "" : found->second;
            bool left = name.rfind("llvm.fshl.", 0) == 0;
            if (left || name.rfind("llvm.fshr.", 0) == 0) {
                i64 ret = (i64)ctx.ops((i64)x->items.at(idx).raw).at(1);
                if (ctx.code(ret) != 7) fail("funnel shift on a non-scalar type");
                i64 width = (i64)ctx.ops(ret).at(0);
                Target a = x->items.at(idx + 2).target, b = x->items.at(idx + 3).target, s = x->items.at(idx + 4).target;
                auto make = [&](u64 op, Target l, Target r) {
                    Inst *i = F.addInst(2, {Operand::ref(l, true), Operand::ref(r, false), Operand::number(op)}, 3);
                    i->hasValue = true; i->type = ret;
                    items.push_back({Function::Entry::Instruction, nullptr, i});
                    return Target::of(i);
                };
                Target t = make(10, s, intConst(F, ret, width - 1));
                Target u = make(1, intConst(F, ret, width - 1), t);
                Target hi, lo;
                if (left) { hi = make(7, a, t); Target half = make(8, b, intConst(F, ret, 1)); lo = make(8, half, u); }
                else { hi = make(8, b, t); Target half = make(7, a, intConst(F, ret, 1)); lo = make(7, half, u); }
                x->code = 2; x->abbrev = 3; x->type = ret;
                x->items = {Operand::ref(hi, true), Operand::ref(lo, false), Operand::number(11)};
                ctx.lowered.insert(callee.id); n++;
            }
        }
        items.push_back(e);
    }
    if (n) {
        F.items = items; F.insts.clear();
        for (auto &e : F.items) if (e.kind == Function::Entry::Instruction && e.inst->hasValue) F.insts.push_back(e.inst);
    }
    return n;
}

void stripAttributes(Item *mod) {
    static const std::set<u64> okEnum = {2, 4, 9, 11, 18, 20, 21, 22, 24, 34, 39, 43, 45, 48, 52, 53}, okInt = {1, 41};
    static const std::set<std::string> okText = {
        "correctly-rounded-divide-sqrt-fp-math", "disable-tail-calls", "invariance-late-contract", "invariance-late-reassoc",
        "invariance-late-unsafe-fp-math", "less-precise-fpmad", "no-frame-pointer-elim", "no-frame-pointer-elim-non-leaf",
        "no-infs-fp-math", "no-jump-tables", "no-nans-fp-math", "no-signed-zeros-fp-math", "no-trapping-math",
        "stack-protector-buffer-size", "unsafe-fp-math", "use-soft-float"};
    std::set<u64> empty;
    for (Item *g : find(mod, PARAMATTR_GROUP)) {
        for (Item *it : g->items) {
            if (!it->isRecord() || it->code != 3) continue;
            const Ops all = it->ops;
            Ops out(all.begin(), all.begin() + std::min<size_t>(2, all.size()));
            for (size_t i = 2; i < all.size();) {
                size_t end; bool keep; u64 k = all[i];
                if (k == 0) { keep = okEnum.count(all.at(i + 1)); end = i + 2; }
                else if (k == 1) { keep = okInt.count(all.at(i + 1)); end = i + 3; }
                else if (k == 3 || k == 4) {
                    size_t j = i + 1;
                    while (all.at(j) != 0) j++;
                    keep = okText.count(text(Ops(all.begin() + i + 1, all.begin() + j)));
                    end = j + 1;
                    if (k == 4) { while (all.at(end) != 0) end++; end++; }
                } else if (k == 5 || k == 6) {          // an attribute with a type, which older compilers left out: it is what the pointer has
                    const u64 kind = all.at(i + 1); end = i + (k == 6 ? 3 : 2);
                    if (kind == 3 || kind == 29) { out.insert(out.end(), {0, kind}); keep = false; }       // byval (arrays of textures), sret
                    else if (kind == 77) keep = false;                                                   // elementtype
                    else fail("attribute with a type");
                } else fail("attribute kind");
                if (keep) out.insert(out.end(), all.begin() + i, all.begin() + std::min(end, all.size()));
                i = end;
            }
            it->ops = out;
        }
        std::vector<Item *> keep;
        for (Item *it : g->items) {
            if (it->isRecord() && it->code == 3 && it->ops.size() <= 2) empty.insert(it->ops.at(0));
            else keep.push_back(it);
        }
        g->items = keep;
    }
    for (Item *b : find(mod, PARAMATTR)) for (Item *it : b->items) if (it->isRecord() && it->code == 2) {
        Ops keep; for (u64 x : it->ops) if (!empty.count(x)) keep.push_back(x);
        it->ops = keep;
    }
}

void poisonToUndef(Item *mod) {
    auto blocks = find(mod, CONSTANTS);
    for (Item *f : find(mod, FUNCTION)) for (Item *c : find(f, CONSTANTS)) blocks.push_back(c);
    for (Item *cb : blocks) for (Item *it : cb->items) if (it->isRecord() && it->code == 26) it->code = 3;
}

const char *const kKinds16[] = {
    "dbg", "tbaa", "prof", "fpmath", "range", "tbaa.struct", "invariant.load", "alias.scope", "noalias", "nontemporal",
    "llvm.mem.parallel_loop_access", "nonnull", "dereferenceable", "dereferenceable_or_null", "make.implicit", "unpredictable",
    "invariant.group", "align", "llvm.loop", "type", "section_prefix", "absolute_symbol", "associated", "callees", "irr_loop",
    "air.function_groups"};
const char *const kBundles16[] = {"deopt", "funclet", "gc-transition"};

void fixMetadataKinds(Item *mod, Arena &arena) {
    Item *kb = first(find(mod, METADATA_KIND));
    std::map<u64, i64> remap;
    for (Item *r : kb->items) if (r->isRecord()) {
        std::string name = text(r->ops, 1); i64 id = -1;
        for (size_t i = 0; i < std::size(kKinds16); i++) if (name == kKinds16[i]) id = (i64)i;
        remap[r->ops.at(0)] = id;
    }
    auto fixPairs = [&](const Ops &ops, size_t from) {
        Ops out;
        for (size_t i = from; i < ops.size(); i += 2) {
            i64 kind = remap.at(ops[i]);
            if (kind < 0) continue;
            out.push_back((u64)kind); out.push_back(ops.at(i + 1));
        }
        return out;
    };
    for (Item *f : find(mod, FUNCTION)) for (Item *a : find(f, ATTACHMENT)) {
        std::vector<Item *> keep;
        for (Item *r : a->items) {
            if (r->isRecord()) {
                size_t head = r->ops.size() % 2;
                Ops out(r->ops.begin(), r->ops.begin() + head), pairs = fixPairs(r->ops, head);
                out.insert(out.end(), pairs.begin(), pairs.end());
                r->ops = out;
                if (r->ops.size() <= 1) continue;
            }
            keep.push_back(r);
        }
        a->items = keep;
    }
    for (Item *md : find(mod, METADATA)) for (Item *r : md->items) if (r->isRecord() && r->code == 36) {
        Ops out(r->ops.begin(), r->ops.begin() + std::min<size_t>(1, r->ops.size())), pairs = fixPairs(r->ops, 1);
        out.insert(out.end(), pairs.begin(), pairs.end());
        r->ops = out;
    }
    auto prototype = [](Item *b) { for (Item *r : b->items) if (r->isRecord()) return r->abbrev; fail("empty table"); };
    u64 abbrev = prototype(kb); kb->items.clear();
    for (size_t i = 0; i < std::size(kKinds16); i++) {
        Ops ops = {i}, name = bytesOf(kKinds16[i]); ops.insert(ops.end(), name.begin(), name.end());
        kb->items.push_back(arena.record(abbrev, 6, ops));
    }
    for (Item *b : find(mod, BUNDLES)) {
        u64 ab = prototype(b); b->items.clear();
        for (const char *n : kBundles16) b->items.push_back(arena.record(ab, 1, bytesOf(n)));
    }
}

void convertSamplers(const Module &m, Item *mod) {
    const Bytes *blob = nullptr; bool table = false;
    for (Item *b : m.top) if (b->id == STRTAB) { table = true; for (Item *r : b->items) if (r->isRecord() && r->hasBlob) { blob = &r->blob; break; } break; }
    check(table && blob, "no string table");
    std::vector<Item *> globals;
    for (Item *r : mod->items) if (r->isRecord() && (r->code == 7 || r->code == 8)) {
        Bytes s = slice(*blob, r->ops.at(0), r->ops.at(0) + r->ops.at(1));
        static const std::string prefix = "__air_sampler_state";
        if (r->code == 7 && s.size() >= prefix.size() && !memcmp(s.data(), prefix.data(), prefix.size())) globals.push_back(r);
    }
    if (globals.empty()) return;
    auto types = typeRecords(mod);
    u64 arr = globals[0]->ops.at(2);
    for (Item *r : globals) if (r->ops.at(2) != arr) fail("sampler globals of different types");
    Item *t = types.at(arr);
    if (t->code == 7 && t->ops == Ops{64}) return;      // already the single-i64 form
    if (!(t->code == 11 && t->ops.at(0) == 2 && types.at(t->ops.at(1))->code == 7 && types.at(t->ops.at(1))->ops == Ops{64})) fail("sampler global type");
    auto holds = [&](Item *r) { for (size_t i = 1; i < r->ops.size(); i++) if (r->ops[i] == arr) return true; return false; };
    for (size_t i = 0; i < types.size(); i++) {
        Item *r = types[i];
        if (i == arr || (r->code == 8 && r->ops.at(0) == arr)) continue;
        if ((r->code == 11 || r->code == 12) && r->ops.at(1) == arr) fail("array of sampler arrays");
        if ((r->code == 18 || r->code == 20 || r->code == 21) && holds(r)) fail("sampler array used by another type");
    }
    for (Item *g : mod->items)
        if (g->isRecord() && g->code == 7 && g->ops.at(2) == arr && std::find(globals.begin(), globals.end(), g) == globals.end()) fail("non-sampler global");
    std::set<i64> want;
    for (Item *r : globals) want.insert((i64)r->ops.at(4) - 1);
    i64 id = moduleValues(mod).globals, cur = -1;
    for (Item *it : first(find(mod, CONSTANTS))->items) {
        if (!it->isRecord()) continue;
        if (it->code == 1) { cur = (i64)it->ops.at(0); continue; }
        if (want.count(id)) {
            if (cur != (i64)arr || it->code != 22 || it->ops.size() != 2 || it->ops[1] != 0 || it->ops[0] >> 63) fail("sampler initializer");
            u64 word = it->ops[0] | (1ULL << 63);
            it->code = 4; it->abbrev = 3;
            it->ops = {word != (1ULL << 63) ? encodeSigned((i64)word) : 1};
            want.erase(id);
        }
        id++;
    }
    if (!want.empty()) fail("sampler initializer not found");
    t->code = 7; t->ops = {64}; t->abbrev = 3;
}

std::vector<Bytes> readMetadataStrings(const Item *rec) {
    u64 count = rec->ops.at(0), offset = rec->ops.at(1);
    check(rec->ops.size() == 2, "metadata strings");
    Bytes head = slice(rec->blob, 0, offset), chars = slice(rec->blob, offset, rec->blob.size());
    Reader r(head); std::vector<Bytes> out; size_t p = 0;
    for (u64 i = 0; i < count; i++) { u64 l = r.vbr(6); out.push_back(slice(chars, p, p + l)); p += l; }
    check(p == chars.size(), "metadata strings");
    return out;
}

struct ModuleMetadata {
    Item *block; std::vector<Bytes> strings;
    std::map<i64, Item *> nodes; std::map<std::string, Ops> named;
    explicit ModuleMetadata(Item *mod) {
        block = first(find(mod, METADATA));
        Item *strs = nullptr;
        for (Item *r : block->items) if (r->isRecord() && r->code == 35) { strs = r; break; }
        check(strs != nullptr, "no metadata strings");
        strings = readMetadataStrings(strs);
        i64 id = (i64)strings.size(); std::string pending;
        for (Item *r : block->items) {
            if (!r->isRecord()) continue;
            if (r->code == 2 || r->code == 3 || r->code == 5) nodes[id++] = r;
            else if (r->code == 4) pending = text(r->ops);
            else if (r->code == 10) named[pending] = r->ops;
        }
    }
    i64 count() const { return (i64)(strings.size() + nodes.size()); }
};

struct Added { i64 consts = 0, metadata = 0, metadataFirst = 0; };

Added setAirVersions(Item *mod, Context &ctx, Arena &arena) {
    ModuleMetadata md(mod);
    if (!md.named.count("air.version")) return {};
    const i64 before = md.count();
    auto types = typeRecords(mod); i64 i32 = -1;
    for (size_t i = 0; i < types.size(); i++) if (types[i]->code == 7 && types[i]->ops == Ops{32}) { i32 = (i64)i; break; }
    check(i32 >= 0, "no i32 type");
    Item *cb = first(find(mod, CONSTANTS));
    i64 added = 0, cur = -1, next = before; size_t insertAt = 0; bool haveInsert = false;
    for (Item *it : cb->items) if (it->isRecord() && it->code == 1) cur = (i64)it->ops.at(0);
    for (size_t i = 0; i < md.block->items.size(); i++) {
        Item *r = md.block->items[i];
        if (r->isRecord() && (r->code == 2 || r->code == 3 || r->code == 5)) { insertAt = i + 1; haveInsert = true; }
    }
    check(haveInsert, "no metadata nodes");
    auto constId = [&](i64 v) {
        for (auto &[id, c] : ctx.values.consts)
            if (c.type == i32 && ((c.kind == Int && c.value == v) || (c.kind == Null && v == 0))) return id;
        if (cur != i32) { cb->items.push_back(arena.record(3, 1, {(u64)i32})); cur = i32; }
        cb->items.push_back(arena.record(3, 4, {encodeSigned(v)}));
        i64 id = ctx.values.next + added++;
        ctx.values.consts[id] = {i32, Int, v};
        return id;
    };
    auto valueNode = [&](i64 v) {
        Ops want = {(u64)i32, (u64)constId(v)};
        for (auto &[id, r] : md.nodes) if (r->code == 2 && r->ops == want) return id;
        Item *rec = arena.record(3, 2, want);
        md.block->items.insert(md.block->items.begin() + (long)insertAt++, rec);
        md.nodes[next] = rec;
        return next++;
    };
    auto retarget = [&](const char *name, std::array<i64, 3> values, size_t skip) {
        Item *node = md.nodes.at((i64)md.named.at(name).at(0));
        Ops ops = node->ops;
        for (size_t k = 0; k < 3; k++) { u64 id = (u64)valueNode(values[k]) + 1; ops.at(skip + k) = id; }
        node->ops = ops;
    };
    retarget("air.version", {2, 5, 0}, 0);
    if (md.named.count("air.language_version")) retarget("air.language_version", {3, 0, 0}, 1);
    return {added, next - before, before};
}

void shiftFunctionMetadata(Item *fb, i64 firstId, i64 by) {
    for (Item *blk : fb->items) {
        if (!blk->isBlock()) continue;
        if (blk->id == METADATA) {
            for (Item *r : blk->items) if (r->isRecord() && (r->code == 3 || r->code == 5))
                for (u64 &o : r->ops) if (o && (i64)o - 1 >= firstId) o += (u64)by;
        } else if (blk->id == ATTACHMENT) {
            for (Item *r : blk->items) if (r->isRecord())
                for (size_t i = r->ops.size() % 2 + 1; i < r->ops.size(); i += 2) if ((i64)r->ops[i] >= firstId) r->ops[i] += (u64)by;
        }
    }
}

void rewriteModule(Module &m, Item *mod, Arena &arena) {
    Context ctx(mod, m.top);
    auto bodies = find(mod, FUNCTION);
    std::vector<std::unique_ptr<Function>> functions;
    for (size_t i = 0; i < bodies.size(); i++) functions.push_back(decodeFunction(ctx, arena, bodies[i], i));
    Added added = setAirVersions(mod, ctx, arena);
    int total = 0;
    for (auto &F : functions) total += lowerUnaryOps(*F) + stripPhiFlags(*F) + lowerFunnelShifts(*F);
    if (!ctx.lowered.empty()) {         // an intrinsic the old LLVM does not know must not stay declared under its name
        Item *rec = nullptr;
        for (Item *b : m.top) if (b->id == STRTAB) { for (Item *r : b->items) if (r->isRecord() && r->hasBlob) { rec = r; break; } break; }
        check(rec != nullptr, "no string table");
        i64 id = 0;
        for (Item *r : mod->items) if (isGlobalValue(r)) {
            if (ctx.lowered.count(id)) { size_t o = r->ops.at(0); check(o + 5 <= rec->blob.size(), "name"); memcpy(rec->blob.data() + o, "encl.", 5); }
            id++;
        }
    }
    if (total || added.consts || added.metadata) {
        for (size_t i = 0; i < bodies.size(); i++) {
            bodies[i]->items = encodeFunction(*functions[i], ctx.values.next + added.consts);
            if (added.metadata) shiftFunctionMetadata(bodies[i], added.metadataFirst, added.metadata);
        }
    }
}

// ------------------------------------------------------------------------------------------------ positions

void fixMetadataIndex(const Module &m, Item *mod) {
    Item *md = first(find(mod, METADATA)), *off = nullptr, *index = nullptr; size_t offAt = 0, indexAt = 0; int offs = 0, indexes = 0;
    for (size_t i = 0; i < md->items.size(); i++) {
        Item *r = md->items[i];
        if (!r->isRecord()) continue;
        if (r->code == 38) { if (!offs++) { off = r; offAt = i; } }
        if (r->code == 39) { if (!indexes++) { index = r; indexAt = i; } }
    }
    if (!offs) return;
    check(offs == 1 && indexes == 1, "metadata index");
    Positions pos; writeBitcode(m, &pos);
    std::vector<Item *> nodes;
    for (size_t i = offAt + 1; i < indexAt; i++) if (md->items[i]->isRecord()) nodes.push_back(md->items[i]);
    u64 start = pos.at(nodes.at(0)), previous = start; Ops deltas;
    for (Item *r : nodes) { u64 p = pos.at(r); deltas.push_back(p - previous); previous = p; }
    u64 distance = pos.at(index) - start;
    off->ops = {distance & 0xffffffffULL, distance >> 32};
    index->ops = deltas;
}

Bytes fixOffsets(Module &m) {
    Item *mod = moduleBlock(m), *vst = nullptr, *vstOffset = nullptr;
    for (Item *b : mod->items) {
        if (!vst && b->isBlock() && b->id == 14) vst = b;
        if (!vstOffset && b->isRecord() && b->code == 13) vstOffset = b;
    }
    auto bodies = find(mod, FUNCTION);
    if (!vst || !vstOffset) { fixMetadataIndex(m, mod); return writeBitcode(m); }
    std::vector<Item *> entries;
    for (Item *r : vst->items) if (r->isRecord() && r->code == 3) entries.push_back(r);
    check(entries.size() == bodies.size(), "function entries");
    for (int round = 0; round < 4; round++) {
        fixMetadataIndex(m, mod);
        Positions pos; Bytes out = writeBitcode(m, &pos);
        check(pos.at(vst) % 32 == 0, "alignment");
        bool same = vstOffset->ops.at(0) == pos.at(vst) / 32;
        for (size_t i = 0; i < bodies.size(); i++) { check(pos.at(bodies[i]) % 32 == 0, "alignment"); same &= entries[i]->ops.at(1) == pos.at(bodies[i]) / 32; }
        if (same) return out;
        vstOffset->ops[0] = pos.at(vst) / 32;
        for (size_t i = 0; i < bodies.size(); i++) entries[i]->ops[1] = pos.at(bodies[i]) / 32;
    }
    fail("offsets did not converge");
}

Bytes convertBlob(const Bytes &blob) {
    check(load<u32>(blob, 0) == 0x0B17C0DE, "no bitcode wrapper");
    u32 version = load<u32>(blob, 4), offset = load<u32>(blob, 8), size = load<u32>(blob, 12), cpu = load<u32>(blob, 16);
    Arena arena;
    Module m = parseBitcode(slice(blob, offset, (size_t)offset + size), arena);
    Item *mod = moduleBlock(m);
    for (Item *it : mod->items) if (it->isRecord() && it->code == 2) it->ops = bytesOf("air64-apple-ios16.7.0");
    stripAttributes(mod);
    poisonToUndef(mod);
    rewriteModule(m, mod, arena);
    convertSamplers(m, mod);
    fixMetadataKinds(mod, arena);
    ModuleMetadata valid(mod);
    Bytes bc = fixOffsets(m), out(20);
    store<u32>(out, 0, 0x0B17C0DE); store<u32>(out, 4, version); store<u32>(out, 8, 20);
    store<u32>(out, 12, (u32)bc.size()); store<u32>(out, 16, cpu);
    append(out, bc);
    while (out.size() % 16) out.push_back(0);
    return out;
}

// ------------------------------------------------------------------------------------------------- container

using Tag = std::array<char, 4>;
struct LibraryFunction { std::map<Tag, Bytes> tags; std::vector<Tag> order; Bytes blob; };
constexpr Tag tag(const char (&s)[5]) { return {s[0], s[1], s[2], s[3]}; }

struct Library {
    Bytes header, gap, pub, priv, tail; u64 tailStart = 0;
    std::vector<LibraryFunction> functions;
};

Library readLibrary(const Bytes &d) {
    Library L;
    check(d.size() >= 0x5c, "truncated library");
    L.header = slice(d, 0, 0x58);
    u64 fo = load<u64>(d, 0x18), fs = load<u64>(d, 0x20), po = load<u64>(d, 0x28), ps = load<u64>(d, 0x30);
    u64 qo = load<u64>(d, 0x38), qs = load<u64>(d, 0x40), bo = load<u64>(d, 0x48), bs = load<u64>(d, 0x50);
    for (u64 v : {fo, fs, po, ps, qo, qs, bo, bs}) check(v <= d.size(), "section outside the library");
    check(fo == 0x58, "function list");
    L.pub = slice(d, po, po + ps); L.priv = slice(d, qo, qo + qs); L.tail = slice(d, bo + bs, d.size());
    L.tailStart = bo + bs; L.gap = slice(d, fo + 4 + fs, po);
    u64 pos = fo + 4;
    for (u32 i = 0, count = load<u32>(d, fo); i < count; i++) {
        u64 end = pos + load<u32>(d, pos), p = pos + 4;
        LibraryFunction f;
        while (p < end) {
            check(p + 4 <= d.size(), "tag");
            Tag t; memcpy(t.data(), d.data() + p, 4);
            if (t == tag("ENDT")) { p += 4; break; }
            u16 size = load<uint16_t>(d, p + 4);
            f.tags[t] = slice(d, p + 6, p + 6 + size); f.order.push_back(t); p += 6 + size;
        }
        check(p == end, "function entry");
        u64 off = load<u64>(f.tags.at(tag("OFFT")), 16), size = load<u64>(f.tags.at(tag("MDSZ")), 0);
        f.blob = slice(d, bo + off, bo + off + size);
        L.functions.push_back(std::move(f)); pos = end;
    }
    check(pos == fo + 4 + fs, "function list");
    return L;
}

Bytes writeLibrary(const Library &L) {
    Bytes bc; std::vector<u64> offsets; std::map<Bytes, u64> seen;
    for (auto &f : L.functions) {
        auto [it, isNew] = seen.emplace(f.blob, bc.size());
        if (isNew) append(bc, f.blob);
        offsets.push_back(it->second);
    }
    Bytes list(4), hashes; store<u32>(list, 0, (u32)L.functions.size());
    for (size_t i = 0; i < L.functions.size(); i++) {
        auto &f = L.functions[i]; auto t = f.tags;
        append(hashes, f.tags.at(tag("HASH")));
        Bytes o(24); memcpy(o.data(), t.at(tag("OFFT")).data(), 16); store<u64>(o, 16, offsets[i]); t[tag("OFFT")] = o;
        Bytes s(8); store<u64>(s, 0, f.blob.size()); t[tag("MDSZ")] = s;
        auto h = sha256(f.blob); t[tag("HASH")] = Bytes(h.begin(), h.end());
        Bytes e;
        for (const Tag &k : f.order) {
            const Bytes &v = t.at(k); e.insert(e.end(), k.begin(), k.end());
            size_t at = e.size(); e.resize(at + 2); store<uint16_t>(e, at, (uint16_t)v.size()); append(e, v);
        }
        append(e, {'E', 'N', 'D', 'T'});
        size_t at = list.size(); list.resize(at + 4); store<u32>(list, at, (u32)e.size() + 4); append(list, e);
    }
    Bytes h = L.header;
    u64 fo = 0x58, po = fo + list.size() + L.gap.size(), qo = po + L.pub.size(), bo = qo + L.priv.size();
    store<u64>(h, 0x18, fo); store<u64>(h, 0x20, list.size() - 4);
    store<u64>(h, 0x28, po); store<u64>(h, 0x30, L.pub.size());
    store<u64>(h, 0x38, qo); store<u64>(h, 0x40, L.priv.size());
    store<u64>(h, 0x48, bo); store<u64>(h, 0x50, bc.size());
    Bytes gap = L.gap; auto uuid = sha256(hashes);      // HDYN and RLST hold absolute offsets of the tail
    for (size_t q = 0; q + 4 <= gap.size();) {
        Tag t; memcpy(t.data(), gap.data() + q, 4);
        if (t == tag("ENDT")) break;
        u16 size = load<uint16_t>(gap, q + 4);
        if (t == tag("HDYN") || t == tag("RLST")) store<u64>(gap, q + 6, load<u64>(gap, q + 6) + (bo + bc.size()) - L.tailStart);
        else if (t == tag("UUID")) { check(q + 22 <= gap.size(), "uuid"); memcpy(gap.data() + q + 6, uuid.data(), 16); }
        q += 6 + (size_t)size;
    }
    Bytes out = h;
    for (const Bytes *part : {(const Bytes *)&list, (const Bytes *)&gap, &L.pub, &L.priv, (const Bytes *)&bc, &L.tail}) append(out, *part);
    store<u64>(out, 0x10, out.size());
    return out;
}

} // namespace

MetallibResult encore_retarget_metallib(const std::vector<uint8_t> &data) {
    MetallibResult result;
    if (data.size() < 4 || memcmp(data.data(), "MTLB", 4)) return result;
    try {
        Library L = readLibrary(data);
        for (auto &f : L.functions) {
            const Bytes &v = f.tags.at(tag("VERS"));
            auto air = std::make_pair(load<uint16_t>(v, 0), load<uint16_t>(v, 2)), lang = std::make_pair(load<uint16_t>(v, 4), load<uint16_t>(v, 6));
            if (air <= std::make_pair<uint16_t, uint16_t>(2, 5) && lang <= std::make_pair<uint16_t, uint16_t>(3, 0)) continue;
            // RealityKit's shader API does not exist on iOS 16: shims/mobile/MetalVersions.m refuses those functions.
            if (memmem(f.blob.data(), f.blob.size(), "realitykit", 10)) { result.failed++; continue; }
            try { f.blob = convertBlob(f.blob); }
            catch (const std::exception &e) { result.failed++; result.reasons.push_back(e.what()); continue; }
            Bytes version(8); store<uint16_t>(version, 0, 2); store<uint16_t>(version, 2, 5); store<uint16_t>(version, 4, 3); store<uint16_t>(version, 6, 0);
            f.tags[tag("VERS")] = version;
            result.converted++;
        }
        if (!result.converted) return result;
        store<uint16_t>(L.header, 8, 7);                // an AIR 2.5 library
        store<uint16_t>(L.header, 0x0c, 16); store<uint16_t>(L.header, 0x0e, 7);
        result.data = writeLibrary(L);
    } catch (const std::exception &e) {
        result.data.clear(); result.converted = 0; result.reasons.push_back(e.what());
    }
    return result;
}
