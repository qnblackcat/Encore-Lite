#!/usr/bin/env python3
"""Retarget a Metal library built for a newer OS (AIR 2.6-2.9, Metal Shading Language 3.1-4.1) so the iOS 16 compiler accepts it.

  retarget_metallib.py SRC [DST]        convert SRC (in place when DST is omitted)
  retarget_metallib.py --check SRC...   list the libraries / functions that would need conversion

iOS 16 compiles AIR 2.5 / MSL 3.0 only, and its compiler is built on an old LLVM: the rewritten bitcode must be readable by that
LLVM and must not use anything it lacks. A library is converted function by function; for every function this

  * sets the triple (air64-apple-ios16.7.0), the VERS tag, the library header version and a fresh UUID; relocates the absolute
    tail offsets (HDYN/RLST) and pads every function blob to 16 bytes, recomputing each HASH;
  * rewrites air.version / air.language_version to 2.5.0 / Metal 3.0.0 (iOS 16 checks them when it specializes function constants);
  * drops attributes the old reader does not know (noundef, nofree, nosync, mustprogress, willreturn, memory(...), string attrs) together
    with the attribute groups and references that this leaves empty (an empty group is an invalid record);
  * replaces the metadata-kind table by iOS 16's (its built-in kinds are fixed; a longer table is a "conflicting METADATA_KIND");
  * poison constants -> undef, `fneg x` -> `fsub -0.0, x`, fast-math flags dropped from PHIs (a PHI record must have 1+2k fields);
  * compile-time samplers `[2 x i64] [state, 0]` -> a single i64 `state | 1<<63`;
  * recomputes everything that depends on positions: module VST offset, function block offsets, the metadata index; renumbers the
    function values and function-local metadata when constants / metadata are added.

A function that uses something not handled is left exactly as it was (and listed), so the MetalVersions guard keeps refusing it.
Everything is pure Python (no LLVM needed); `--verify` additionally runs LLVM's verifier over the result when `opt` is found.
"""
import hashlib
import struct
import sys

# ======================================================================
# bitstream.py
# ======================================================================
# LLVM bitstream reader/writer that round-trips byte-exactly (no LLVM needed).
# 
# Tree model:
#   Block(id, abbrev_width, items)   items: Block | Define(ops) | Record(abbrev, code, ops, blob)
#   Record.abbrev == 3 means UNABBREV; otherwise the abbrev id used.
#   For abbreviated records, ops excludes the code (first abbrev field); array contents are flattened at the end.

class Abbrev:
    # ops: list of ('lit', v) | ('fixed', w) | ('vbr', w) | ('array',) | ('char6',) | ('blob',)
    def __init__(self, ops): self.ops = ops

class Define:
    def __init__(self, abbrev): self.abbrev = abbrev

class Record:
    def __init__(self, abbrev, code, ops, blob=None):
        self.abbrev, self.code, self.ops, self.blob = abbrev, code, list(ops), blob
    def __repr__(self): return f'R({self.abbrev},{self.code},{self.ops[:12]}{"..." if len(self.ops)>12 else ""}{" blob" if self.blob is not None else ""})'

class Block:
    def __init__(self, bid, width, items=None):
        self.id, self.width, self.items = bid, width, items if items is not None else []

CHAR6 = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._'

class Reader:
    def __init__(self, data):
        self.d = data; self.pos = 0  # bit position
    def read(self, n):
        if n == 0: return 0
        p = self.pos
        v = int.from_bytes(self.d[p >> 3:(p + n + 7) >> 3], 'little') >> (p & 7)
        self.pos += n
        return v & ((1 << n) - 1)
    def vbr(self, n):
        hi = 1 << (n - 1); mask = hi - 1
        v = 0; shift = 0
        while True:
            c = self.read(n)
            v |= (c & mask) << shift
            if not c & hi: return v
            shift += n - 1
    def align(self): self.pos = (self.pos + 31) & ~31

def read_abbrev(r):
    n = r.vbr(5); ops = []; i = 0
    while i < n:
        if r.read(1): ops.append(('lit', r.vbr(8)))
        else:
            e = r.read(3)
            if e == 1: ops.append(('fixed', r.vbr(5)))
            elif e == 2: ops.append(('vbr', r.vbr(5)))
            elif e == 3: ops.append(('array',))
            elif e == 4: ops.append(('char6',))
            elif e == 5: ops.append(('blob',))
            else: raise ValueError('bad abbrev enc %d' % e)
        i += 1
    return Abbrev(ops)

def read_scalar(r, op):
    k = op[0]
    if k == 'lit': return op[1]
    if k == 'fixed': return r.read(op[1])
    if k == 'vbr': return r.vbr(op[1]) if op[1] else 0
    if k == 'char6': return ord(CHAR6[r.read(6)])
    raise ValueError(k)

def read_block_body(r, blk, blockinfo):
    abbrevs = list(blockinfo.get(blk.id, []))
    cur_bid = None
    while True:
        a = r.read(blk.width)
        if a == 0:
            r.align(); return
        if a == 1:
            bid = r.vbr(8); w = r.vbr(4); r.align(); length = r.read(32)
            sub = Block(bid, w)
            end = r.pos + length * 32
            read_block_body(r, sub, blockinfo)
            assert r.pos == end, (r.pos, end)
            blk.items.append(sub)
        elif a == 2:
            ab = read_abbrev(r)
            blk.items.append(Define(ab))
            if blk.id == 0: blockinfo.setdefault(cur_bid, []).append(ab)
            else: abbrevs.append(ab)
        elif a == 3:
            code = r.vbr(6); n = r.vbr(6)
            ops = [r.vbr(6) for _ in range(n)]
            blk.items.append(Record(3, code, ops))
            if blk.id == 0 and code == 1: cur_bid = ops[0]
        else:
            ab = abbrevs[a - 4]
            vals = []; blob = None
            ops = ab.ops; i = 0
            while i < len(ops):
                op = ops[i]
                if op[0] == 'array':
                    n = r.vbr(6); el = ops[i + 1]
                    for _ in range(n): vals.append(read_scalar(r, el))
                    i += 2; continue
                if op[0] == 'blob':
                    n = r.vbr(6); r.align()
                    blob = r.d[r.pos >> 3:(r.pos >> 3) + n]; r.pos += n * 8; r.align()
                    i += 1; continue
                vals.append(read_scalar(r, op)); i += 1
            blk.items.append(Record(a, vals[0], vals[1:], blob))

def parse_bitcode(data):
    """data starts at 'BC' 0xC0DE. Returns (top_blocks, trailing_bytes)."""
    assert data[:4] == b'BC\xc0\xde'
    r = Reader(data); r.pos = 32
    top = []; blockinfo = {}
    total = len(data) * 8
    while r.pos + 32 <= total:
        a = r.read(2)
        if a != 1: break
        bid = r.vbr(8); w = r.vbr(4); r.align(); length = r.read(32)
        blk = Block(bid, w)
        end = r.pos + length * 32
        read_block_body(r, blk, blockinfo)
        assert r.pos == end
        top.append(blk)
    return top, data[r.pos >> 3:]

class Writer:
    def __init__(self): self.buf = bytearray(); self.cur = 0; self.nbits = 0
    @property
    def pos(self): return len(self.buf) * 8 + self.nbits
    def write(self, v, n):
        if n == 0: return
        assert 0 <= v < (1 << n), (v, n)
        self.cur |= v << self.nbits; self.nbits += n
        while self.nbits >= 8:
            self.buf.append(self.cur & 0xff); self.cur >>= 8; self.nbits -= 8
    def vbr(self, v, n):
        hi = 1 << (n - 1); mask = hi - 1
        while v >= hi:
            self.write((v & mask) | hi, n); v >>= n - 1
        self.write(v, n)
    def align(self):
        if self.nbits: self.write(0, 8 - self.nbits)
        while len(self.buf) % 4: self.buf.append(0)

def write_abbrev(w, ab):
    w.vbr(len(ab.ops) + sum(1 for o in ab.ops if o[0] in ('lit',) and False), 5)
    for op in ab.ops:
        if op[0] == 'lit': w.write(1, 1); w.vbr(op[1], 8)
        else:
            w.write(0, 1)
            e = {'fixed': 1, 'vbr': 2, 'array': 3, 'char6': 4, 'blob': 5}[op[0]]
            w.write(e, 3)
            if e in (1, 2): w.vbr(op[1], 5)

def write_scalar(w, op, v):
    k = op[0]
    if k == 'lit': assert v == op[1], (v, op); return
    if k == 'fixed': w.write(v, op[1])
    elif k == 'vbr':
        if op[1]: w.vbr(v, op[1])
        else: assert v == 0
    elif k == 'char6': w.write(CHAR6.index(chr(v)), 6)

def write_block(w, blk, outer_width, blockinfo, pos=None):
    if pos is not None: pos[id(blk)] = w.pos
    w.write(1, outer_width); w.vbr(blk.id, 8); w.vbr(blk.width, 4); w.align()
    lenpos = len(w.buf); w.write(0, 32)
    start = len(w.buf)
    abbrevs = list(blockinfo.get(blk.id, []))
    cur_bid = None
    for it in blk.items:
        if isinstance(it, Block):
            write_block(w, it, blk.width, blockinfo, pos)
        elif isinstance(it, Define):
            w.write(2, blk.width); write_abbrev(w, it.abbrev)
            if blk.id == 0: blockinfo.setdefault(cur_bid, []).append(it.abbrev)
            else: abbrevs.append(it.abbrev)
        else:
            if pos is not None: pos[id(it)] = w.pos
            if it.abbrev == 3:
                w.write(3, blk.width); w.vbr(it.code, 6); w.vbr(len(it.ops), 6)
                for o in it.ops: w.vbr(o, 6)
                if blk.id == 0 and it.code == 1: cur_bid = it.ops[0]
            else:
                w.write(it.abbrev, blk.width)
                ab = abbrevs[it.abbrev - 4]
                vals = [it.code] + it.ops
                vi = 0; ops = ab.ops; i = 0
                while i < len(ops):
                    op = ops[i]
                    if op[0] == 'array':
                        el = ops[i + 1]; rest = vals[vi:]
                        w.vbr(len(rest), 6)
                        for v in rest: write_scalar(w, el, v)
                        vi = len(vals); i += 2; continue
                    if op[0] == 'blob':
                        w.vbr(len(it.blob), 6); w.align()
                        w.buf.extend(it.blob); w.align(); i += 1; continue
                    write_scalar(w, op, vals[vi]); vi += 1; i += 1
    w.write(0, blk.width); w.align()
    nwords = (len(w.buf) - start) // 4
    w.buf[lenpos:lenpos + 4] = struct.pack('<I', nwords)

def write_bitcode(top, trailing=b'', pos=None):
    w = Writer(); w.buf.extend(b'BC\xc0\xde')
    blockinfo = {}
    for blk in top: write_block(w, blk, 2, blockinfo, pos)
    w.align()
    return bytes(w.buf) + trailing

# ---- wrapper ----
def unwrap(blob):
    """Returns (header_tail_fields, bitcode, trailing)."""
    magic, ver, off, size, cpu = struct.unpack_from('<IIIII', blob, 0)
    assert magic == 0x0B17C0DE
    return (ver, cpu), blob[off:off + size], blob[off + size:]

def wrap(bc, ver=0, cpu=0xffffffff, trailing=b''):
    return struct.pack('<IIIII', 0x0B17C0DE, ver, 20, len(bc), cpu) + bc + trailing


# ======================================================================
# airmod.py
# ======================================================================
# Helpers over the bitstream tree of one AIR module.

MODULE, PARAMATTR, PARAMATTR_GROUP, CONSTANTS, FUNCTION, METADATA, TYPE, STRTAB, METADATA_KIND = 8, 9, 10, 11, 12, 15, 17, 23, 22

def find(blk, bid):
    return [i for i in blk.items if isinstance(i, Block) and i.id == bid]

def module_block(top):
    return [b for b in top if b.id == MODULE][0]

def signed_vbr(v):
    return -(v >> 1) if v & 1 else v >> 1

def enc_signed(v):
    return (v << 1) if v >= 0 else ((-v) << 1) | 1

class Types:
    """Type table: list of (code, ops)."""
    def __init__(self, mod):
        self.types = []
        tb = find(mod, TYPE)[0]
        for it in tb.items:
            if isinstance(it, Record) and it.code != 1 and it.code != 19:   # NUMENTRY, STRUCT_NAME
                self.types.append((it.code, it.ops))
    def int_type(self, width):
        for i, (c, o) in enumerate(self.types):
            if c == 7 and o[0] == width: return i
        return None

def module_values(mod):
    """Return (n_globals, consts) where consts maps absolute value id -> (typeid, kind, value)."""
    n = 0
    for it in mod.items:
        if isinstance(it, Record) and it.code in (7, 8, 14, 9, 15):  # GLOBALVAR, FUNCTION, ALIAS, ALIAS_OLD, IFUNC
            n += 1
    consts = {}
    cb = find(mod, CONSTANTS)
    vid = n
    cur = None
    if cb:
        for it in cb[0].items:
            if isinstance(it, Record):
                if it.code == 1: cur = it.ops[0]; continue
                v = None
                if it.code == 2: v = ('null', 0)
                elif it.code == 4: v = ('int', signed_vbr(it.ops[0]))
                else: v = ('other', it.code)
                consts[vid] = (cur, v)
                vid += 1
    return n, consts, vid

# ---- metadata strings ----
def read_mdstrings(rec):
    count, offset = rec.ops
    blob = rec.blob
    r = Reader(blob[:offset]); lens = [r.vbr(6) for _ in range(count)]
    chars = blob[offset:]
    out = []; p = 0
    for l in lens: out.append(chars[p:p + l]); p += l
    assert p == len(chars), (p, len(chars))
    return out

def write_mdstrings(rec, strings):
    w = Writer()
    for s in strings: w.vbr(len(s), 6)
    w.align()
    lens = bytes(w.buf)
    rec.ops = [len(strings), len(lens)]
    rec.blob = lens + b''.join(strings)


# ======================================================================
# metallib.py
# ======================================================================
class Func:
    def __init__(self, tags, order, blob):
        self.tags, self.order, self.blob = tags, order, blob
    @property
    def name(self): return self.tags[b'NAME'].rstrip(b'\0').decode()

class MetalLib:
    pass

def read_metallib(path_or_bytes):
    d = open(path_or_bytes, 'rb').read() if isinstance(path_or_bytes, str) else path_or_bytes
    assert d[:4] == b'MTLB', d[:4]
    L = MetalLib()
    L.hdr = bytearray(d[:0x58])
    fo, fs = struct.unpack_from('<QQ', d, 0x18)
    po, ps = struct.unpack_from('<QQ', d, 0x28)
    qo, qs = struct.unpack_from('<QQ', d, 0x38)
    bo, bs = struct.unpack_from('<QQ', d, 0x48)
    L.pub = d[po:po + ps]; L.priv = d[qo:qo + qs]
    L.tail = d[bo + bs:]
    L.orig_tail_start = bo + bs
    # function list is contiguous with the header
    assert fo == 0x58
    L.gap_after_funclist = d[fo + 4 + fs:po]            # normally empty
    count = struct.unpack_from('<I', d, fo)[0]
    pos = fo + 4
    L.funcs = []
    for _ in range(count):
        esz = struct.unpack_from('<I', d, pos)[0]
        p = pos + 4; end = pos + esz
        tags = {}; order = []
        while p < end:
            tag = bytes(d[p:p + 4])
            if tag == b'ENDT': p += 4; break
            sz = struct.unpack_from('<H', d, p + 4)[0]
            tags[tag] = bytes(d[p + 6:p + 6 + sz]); order.append(tag); p += 6 + sz
        assert p == end, (p, end)
        off = struct.unpack_from('<QQQ', tags[b'OFFT'])[2]
        sz = struct.unpack_from('<Q', tags[b'MDSZ'])[0]
        L.funcs.append(Func(tags, order, bytes(d[bo + off:bo + off + sz])))
        pos = end
    assert pos == fo + 4 + fs, (pos, fo + 4 + fs)
    return L

def relocate_gap(gap, delta, uuid):
    """The tag list between the function list and the public metadata: HDYN and RLST hold absolute file offsets of the tail."""
    out = bytearray(gap); q = 0
    while q + 4 <= len(out):
        tag = bytes(out[q:q + 4])
        if tag == b'ENDT': break
        sz = struct.unpack_from('<H', out, q + 4)[0]
        if tag in (b'HDYN', b'RLST'):
            off = struct.unpack_from('<Q', out, q + 6)[0]
            struct.pack_into('<Q', out, q + 6, off + delta)
        elif tag == b'UUID' and uuid: out[q + 6:q + 6 + 16] = uuid
        q += 6 + sz
    return bytes(out)

def write_metallib(L):
    # bitcode section: functions in order
    bc = bytearray(); offs = []; seen = {}
    for f in L.funcs:
        if f.blob not in seen:
            seen[f.blob] = len(bc); bc += f.blob
        offs.append(seen[f.blob])
    fl = bytearray(struct.pack('<I', len(L.funcs)))
    for f, off in zip(L.funcs, offs):
        t = dict(f.tags)
        pub, priv, _ = struct.unpack_from('<QQQ', t[b'OFFT'])
        t[b'OFFT'] = struct.pack('<QQQ', pub, priv, off)
        t[b'MDSZ'] = struct.pack('<Q', len(f.blob))
        t[b'HASH'] = hashlib.sha256(f.blob).digest()
        e = bytearray()
        for k in f.order: e += k + struct.pack('<H', len(t[k])) + t[k]
        e += b'ENDT'
        fl += struct.pack('<I', len(e) + 4) + e
    h = bytearray(L.hdr)
    fo = 0x58
    po = fo + len(fl) + len(L.gap_after_funclist)
    qo = po + len(L.pub); bo = qo + len(L.priv)
    struct.pack_into('<QQ', h, 0x18, fo, len(fl) - 4)
    struct.pack_into('<QQ', h, 0x28, po, len(L.pub))
    struct.pack_into('<QQ', h, 0x38, qo, len(L.priv))
    struct.pack_into('<QQ', h, 0x48, bo, len(bc))
    gap = relocate_gap(L.gap_after_funclist, (bo + len(bc)) - L.orig_tail_start, hashlib.sha256(b''.join(f.tags[b'HASH'] for f in L.funcs)).digest()[:16] if getattr(L, 'new_uuid', False) else None)
    assert len(gap) == len(L.gap_after_funclist)
    out = bytes(h) + bytes(fl) + gap + L.pub + L.priv + bytes(bc) + L.tail
    struct.pack_into('<Q', (b := bytearray(out)), 0x10, len(out))
    return bytes(b)


# ======================================================================
# airfunc.py
# ======================================================================
# Decode LLVM function blocks into instructions with symbolic value references, and encode them back.
# 
# A reference points at an Inst, an Arg, a LocalConst or a module-level value (('m', id)), so instructions and
# constants can be inserted or removed and every relative operand is recomputed on encode.

MASK = 0xFFFFFFFF

class Unconvertible(Exception):
    pass

class Ref:
    """Operand that names a value. pair: a type id follows when the value is a forward reference."""
    __slots__ = ('target', 'pair', 'ftype', 'signed')
    def __init__(self, target, pair, ftype=None, signed=False):
        self.target, self.pair, self.ftype, self.signed = target, pair, ftype, signed

class AbsRef:
    """Operand holding an absolute value id (alloca size, switch case values)."""
    __slots__ = ('target',)
    def __init__(self, target): self.target = target

class Arg:
    def __init__(self, i, ty): self.i, self.ty = i, ty

class LConst:
    def __init__(self, ty, rec):
        self.ty, self.rec = ty, rec          # rec: Record (SETTYPE excluded)
        self.refs = None                     # AGGREGATE: targets; CE_CAST: (opcode, type, target)

class Inst:
    def __init__(self, code, items, abbrev=3, extra=None):
        self.code, self.items, self.abbrev = code, items, abbrev
        self.has_value = None      # decided during decode
        self.ty = None             # lazily inferred
        self.dbg = []              # records that must follow (none are tracked here)

VALUE_CODES = {2, 3, 6, 7, 8, 16, 19, 20, 26, 27, 28, 29, 41, 43, 46, 56, 58, 59, 38}
VOID_CODES = {1, 10, 11, 12, 15, 33, 35, 36, 44, 45}

class ModuleCtx:
    def __init__(self, mod, top=None):
        self.mod = mod
        self.lowered = set()     # value ids of intrinsics whose every call was lowered away
        self.names = {}          # module value id -> symbol name (needs the string table, i.e. `top`)
        if top is not None:
            st = [b for b in top if b.id == STRTAB]
            blob = next((r.blob for r in st[0].items if isinstance(r, Record) and r.blob is not None), b'') if st else b''
            vid = 0
            for r in mod.items:
                if isinstance(r, Record) and r.code in (7, 8, 14, 9, 15):
                    if r.code in (7, 8) and len(r.ops) > 1: self.names[vid] = bytes(blob[r.ops[0]:r.ops[0] + r.ops[1]]).decode('latin-1')
                    vid += 1
        tb = find(mod, TYPE)[0]
        self.types = [(r.code, r.ops) for r in tb.items if isinstance(r, Record) and r.code not in (1, 19)]
        self.nglobals, self.mconsts, self.nmod = module_values(mod)
        self.fn_types = []     # type id of each function with a body, in order
        for r in mod.items:
            if isinstance(r, Record) and r.code == 8 and r.ops[4] == 0: self.fn_types.append(r.ops[2])
        self.void = next((i for i, (c, o) in enumerate(self.types) if c == 2), None)
    def tcode(self, t): return self.types[t][0]
    def tops(self, t): return self.types[t][1]
    def mod_type(self, vid):
        """Type of a module-level constant (None for globals)."""
        e = self.mconsts.get(vid)
        return e[0] if e else None

class Function:
    pass

def _rel_to_abs(n, rel, signed):
    if signed:
        s = -(rel >> 1) if rel & 1 else rel >> 1
        return n - s
    return (n - rel) & MASK

def decode_function(ctx, fb, index):
    F = Function()
    F.ctx = ctx; F.block = fb
    fty = ctx.fn_types[index]
    ops = ctx.tops(fty)
    F.args = [Arg(i, t) for i, t in enumerate(ops[2:])]
    F.consts = []
    F.settype_abbrev = 4
    F.items = []          # sequence of ('rec', Record) for non-instruction records, ('sub', Block), ('inst', Inst)
    cb_pos = None
    # pass 1: local constants (needed to number values)
    for it in fb.items:
        if isinstance(it, Block) and it.id == CONSTANTS:
            cur = None
            for r in it.items:
                if isinstance(r, Record):
                    if r.code == 1: cur = r.ops[0]; F.settype_abbrev = r.abbrev
                    else: F.consts.append(LConst(cur, r))
    nmod = ctx.nmod
    def cref(abs_id):
        if abs_id < nmod: return ('m', abs_id)
        j = abs_id - nmod - len(F.args)
        if 0 <= j < len(F.consts): return F.consts[j]
        raise Unconvertible('constant refers to a non-constant value')
    for c in F.consts:
        if c.rec.code == 7: c.refs = [cref(a) for a in c.rec.ops]
        elif c.rec.code == 11: c.refs = (c.rec.ops[0], c.rec.ops[1], cref(c.rec.ops[2]))
        elif c.rec.code not in (2, 3, 4, 5, 6, 8, 9, 22, 26): c.refs = 'unsupported'
    nbase = nmod + len(F.args) + len(F.consts)
    insts = []
    n = nbase

    def key(abs_id):
        if abs_id < nmod: return ('m', abs_id)
        j = abs_id - nmod
        if j < len(F.args): return F.args[j]
        j -= len(F.args)
        if j < len(F.consts): return F.consts[j]
        j -= len(F.consts)
        if j < len(insts): return insts[j]
        return ('fwd', j)       # resolved after the pass: instruction not yet decoded

    fwd = []
    def mkref(abs_id, pair, ftype=None, signed=False):
        k = key(abs_id)
        r = Ref(k, pair, ftype, signed)
        if isinstance(k, tuple) and k[0] == 'fwd': fwd.append(r)
        return r

    for it in fb.items:
        if isinstance(it, Block):
            F.items.append(('consts' if it.id == CONSTANTS else 'sub', it)); continue
        if isinstance(it, Define): continue
        c = it.code
        o = it.ops
        pos = 0
        items = []
        def vt():
            nonlocal pos
            rel = o[pos]; pos += 1
            a = _rel_to_abs(n, rel, False)
            if a >= n:
                ty = o[pos]; pos += 1
                items.append(mkref(a, True, ty))
            else: items.append(mkref(a, True))
        def v(signed=False):
            nonlocal pos
            rel = o[pos]; pos += 1
            items.append(mkref(_rel_to_abs(n, rel, signed), False, None, signed))
        def rest():
            nonlocal pos
            items.extend(o[pos:]); pos = len(o)
        def one():
            nonlocal pos
            items.append(o[pos]); pos += 1
        has_value = c in VALUE_CODES
        if c == 1: rest()
        elif c == 2: vt(); v(); rest()
        elif c == 3: vt(); rest()
        elif c == 6: vt(); vt()
        elif c == 7: vt(); v(); vt()
        elif c == 8: vt(); v(); vt()
        elif c == 10:
            if o: vt()
        elif c == 11:
            if len(o) == 1: one()
            else: one(); one(); v()
        elif c == 12:
            one(); v(); one()
            while pos < len(o):
                items.append(AbsRef(key(o[pos]))); pos += 1
                one()
        elif c == 15: pass
        elif c == 16:
            one()
            for _ in range((len(o) - 1) // 2):
                v(True); one()
            rest()
        elif c == 19:
            one(); one(); items.append(AbsRef(key(o[pos]))); pos += 1; rest()
        elif c == 20: vt(); rest()
        elif c == 26: vt(); rest()
        elif c == 27: vt(); vt(); rest()
        elif c == 28: vt(); v(); rest()
        elif c == 29: vt(); v(); vt(); rest()
        elif c == 34:
            one()                      # paramattrs
            cc = o[pos]; one()
            if cc >> 17 & 1: one()     # fast-math flags
            if not (cc >> 15 & 1): raise Unconvertible('call without explicit type')
            fnty = o[pos]; one()
            vt()                       # callee
            ft = ctx.tops(fnty)
            for pty in ft[2:]:
                if ctx.tcode(pty) == 5: one()
                else: v()
            while pos < len(o): vt()
            ret = ft[1]
            has_value = ret != ctx.void
        elif c in (33, 35): rest()
        elif c == 36: rest()
        elif c == 41: vt(); rest()
        elif c == 43: one(); one()
        elif c == 44: vt(); vt(); rest()
        elif c == 45: vt(); vt(); rest()
        elif c == 56: vt(); rest()
        elif c == 58: vt()
        else:
            raise Unconvertible('function record code %d' % c)
        if c == 43:
            while pos < len(o): vt()
        if pos != len(o): raise Unconvertible('record code %d not fully decoded (%d of %d)' % (c, pos, len(o)))
        inst = Inst(c, items, it.abbrev)
        inst.has_value = has_value
        F.items.append(('inst', inst))
        if has_value:
            insts.append(inst); n += 1
    F.insts = insts
    for r in fwd:
        j = r.target[1]
        r.target = insts[j]
    return F

def abs_of(F, target, nmod, nargs, nconst, order):
    """Absolute value id of a target under the given numbering."""
    if isinstance(target, tuple): return target[1]
    if isinstance(target, Arg): return nmod + target.i
    if isinstance(target, LConst): return nmod + nargs + order['c'][id(target)]
    return nmod + nargs + nconst + order['i'][id(target)]

def encode_function(F, nmod_new=None):
    """Re-emit the function block items (records of F.items in order) with fresh relative ids.
    Returns list of items for the block: Records/Blocks as before; constants handled by caller via F.consts."""
    ctx = F.ctx
    nmod = ctx.nmod if nmod_new is None else nmod_new
    nargs = len(F.args)
    order = {'c': {id(c): j for j, c in enumerate(F.consts)}, 'i': {}}
    ninst = 0
    for kind, x in F.items:
        if kind == 'inst' and x.has_value:
            order['i'][id(x)] = ninst; ninst += 1
    nconst = len(F.consts)
    base = nmod + nargs + nconst
    out = []
    n = base
    def A(t): return abs_of(F, t, nmod, nargs, nconst, order)
    for kind, x in F.items:
        if kind == 'sub': out.append(x); continue
        if kind == 'consts': out.append(rebuild_consts(F, x, A, nmod != ctx.nmod)); continue
        ops = []
        for it in x.items:
            if isinstance(it, Ref):
                a = abs_of(F, it.target, nmod, nargs, nconst, order)
                if it.signed:
                    d = n - a
                    ops.append(((-d) << 1) | 1 if d < 0 else d << 1)
                else:
                    ops.append((n - a) & MASK)
                if it.pair and a >= n:
                    ty = it.ftype if it.ftype is not None else type_of(F, it.target)
                    ops.append(ty)
            elif isinstance(it, AbsRef):
                ops.append(abs_of(F, it.target, nmod, nargs, nconst, order))
            else: ops.append(it)
        out.append(Record(x.abbrev, x.code, ops))
        if x.has_value: n += 1
    return out

# ---- type inference ----
def type_of(F, target):
    ctx = F.ctx
    if isinstance(target, tuple):
        t = ctx.mod_type(target[1])
        if t is None: raise Unconvertible('type of module value %d' % target[1])
        return t
    if isinstance(target, Arg): return target.ty
    if isinstance(target, LConst): return target.ty
    inst = target
    if inst.ty is not None: return inst.ty
    c, it = inst.code, inst.items
    def ref_type(r):
        return r.ftype if r.ftype is not None else type_of(F, r.target)
    if c in (2, 56, 58, 29, 7, 27):
        t = ref_type(it[0])
    elif c == 3: t = it[1]
    elif c == 20: t = it[1]
    elif c == 16: t = it[0]
    elif c == 6:
        t = ctx.tops(ref_type(it[0]))[1]
    elif c == 26:
        t = ref_type(it[0])
        for idx in it[1:]:
            code, ops = ctx.types[t]
            if code in (18, 20): t = ops[1 + idx]
            elif code == 11: t = ops[1]
            else: raise Unconvertible('extractvalue type')
    elif c == 8:
        n = ctx.tops(ref_type(it[2]))[0]
        elt = ctx.tops(ref_type(it[0]))[1]
        t = next((i for i, (cd, o) in enumerate(ctx.types) if cd == 12 and o == [n, elt]), None)
        if t is None: raise Unconvertible('no vector type <%d x %d>' % (n, elt))
    elif c == 28:
        lt = ref_type(it[0])
        i1 = next(i for i, (cd, o) in enumerate(ctx.types) if cd == 7 and o == [1])
        if ctx.tcode(lt) == 12:
            t = next((i for i, (cd, o) in enumerate(ctx.types) if cd == 12 and o == [ctx.tops(lt)[0], i1]), None)
            if t is None: raise Unconvertible('no i1 vector type')
        else: t = i1
    elif c == 34:
        # call: [attrs, cc, (fmf), fnty, callee, args...]
        i = 2 + (1 if it[1] >> 17 & 1 else 0)
        t = ctx.tops(it[i])[1]
    else: raise Unconvertible('cannot infer type of record %d' % c)
    inst.ty = t
    return t


def rebuild_consts(F, blk, A, renumbered):
    """The function's CONSTANTS block rebuilt from F.consts, with constant operands renumbered."""
    items = [i for i in blk.items if isinstance(i, Define)]
    cur = None
    for c in F.consts:
        if c.ty != cur:
            items.append(Record(F.settype_abbrev, 1, [c.ty])); cur = c.ty
        rec = c.rec
        if c.refs == 'unsupported':
            if renumbered: raise Unconvertible('constant record %d cannot be renumbered' % rec.code)
        elif c.refs is not None:
            if rec.code == 7: ops = [A(t) for t in c.refs]
            else: ops = [c.refs[0], c.refs[1], A(c.refs[2])]
            rec = Record(rec.abbrev, rec.code, ops)
        items.append(rec)
    return Block(blk.id, blk.width, items)


# ======================================================================
# mdindex.py
# ======================================================================

def fix_md_index(top, mod, write_bitcode_fn):
    """Recompute METADATA_INDEX_OFFSET / METADATA_INDEX of the module-level metadata block. Returns True if changed."""
    md = find(mod, METADATA)[0]
    recs = [r for r in md.items if isinstance(r, Record)]
    offs = [r for r in recs if r.code == 38]
    idxs = [r for r in recs if r.code == 39]
    if not offs: return False
    assert len(offs) == 1 and len(idxs) == 1
    pos = {}
    write_bitcode_fn(top, pos)
    off_rec, idx_rec = offs[0], idxs[0]
    i0 = md.items.index(off_rec); i1 = md.items.index(idx_rec)
    nodes = [r for r in md.items[i0 + 1:i1] if isinstance(r, Record)]
    after_off = pos[id(nodes[0])]            # position right after the INDEX_OFFSET record
    deltas = []; prev = after_off
    for r in nodes:
        p = pos[id(r)]; deltas.append(p - prev); prev = p
    dist = pos[id(idx_rec)] - after_off
    new_off = [dist & 0xFFFFFFFF, dist >> 32]
    changed = (off_rec.ops != new_off) or (idx_rec.ops != deltas)
    off_rec.ops = new_off; idx_rec.ops = deltas
    return changed


# ======================================================================
# airpass.py
# ======================================================================
# Instruction-level passes over a module (built on airfunc).

FLOAT, DOUBLE, HALF, VECTOR = 3, 4, 10, 12
NEGZERO_BITS = {FLOAT: 0x80000000, DOUBLE: 0x8000000000000000, HALF: 0x8000}

def neg_zero(F, ty):
    """A function-local constant -0.0 of floating-point (or vector of fp) type ty."""
    for c in F.consts:
        if c.ty == ty and getattr(c, 'negzero', False): return c
    code, ops = F.ctx.types[ty]
    if code in NEGZERO_BITS:
        rec = Record(3, 6, [NEGZERO_BITS[code]])
    elif code == VECTOR and F.ctx.tcode(ops[1]) in NEGZERO_BITS:
        rec = Record(3, 22, [NEGZERO_BITS[F.ctx.tcode(ops[1])]] * ops[0])
    else:
        raise Unconvertible('fneg of type %s' % ((code, ops),))
    c = LConst(ty, rec); c.negzero = True
    F.consts.append(c)
    return c

def lower_unops(F):
    """fneg x -> fsub -0.0, x (the form the iOS 16 compiler writes for negation)."""
    n = 0
    for inst in F.insts:
        if inst.code != 56: continue
        x, opcode, flags = inst.items[0], inst.items[1], inst.items[2:]
        if opcode != 0: raise Unconvertible('unary opcode %d' % opcode)
        ty = x.ftype if x.ftype is not None else type_of(F, x.target)
        c = neg_zero(F, ty)
        inst.code = 2; inst.abbrev = 3
        inst.items = [Ref(c, True), Ref(x.target, False, None), 1] + flags
        inst.ty = ty
        n += 1
    return n

def strip_phi_flags(F):
    """Newer LLVM appends a fast-math-flags word to floating-point PHIs; the older reader requires 1 + 2k fields."""
    n = 0
    for inst in F.insts:
        if inst.code == 16 and len(inst.items) % 2 == 0:
            inst.items = inst.items[:-1]; n += 1
    return n

def int_const(F, ty, value):
    """A constant of integer type ty: an existing module / function-local one, else a new function-local one."""
    enc = enc_signed(value)
    for vid, (cty, (kind, val)) in F.ctx.mconsts.items():
        if cty == ty and ((kind == 'int' and val == value) or (kind == 'null' and value == 0)): return ('m', vid)
    for c in F.consts:
        if c.ty == ty and c.rec.code == 4 and c.rec.ops == [enc]: return c
    c = LConst(ty, Record(3, 4, [enc]))
    F.consts.append(c)
    return c

def lower_funnel_shifts(F):
    """llvm.fshl/fshr on a scalar integer -> shifts and an or (the iOS 16 backend does not know the intrinsics).
    fshl(a, b, s) = (a << t) | ((b >> 1) >> (W-1-t)), t = s & (W-1); fshr(a, b, s) = (b >> t) | ((a << 1) << (W-1-t))."""
    ctx = F.ctx
    n = 0
    items = []
    for kind, x in F.items:
        if kind == 'inst' and x.code == 34:
            idx = 2 + (1 if x.items[1] >> 17 & 1 else 0)          # items: attrs, cc, (fmf), fnty, callee, args...
            callee = x.items[idx + 1].target
            name = ctx.names.get(callee[1]) if isinstance(callee, tuple) else None
            if name and (name.startswith('llvm.fshl.') or name.startswith('llvm.fshr.')):
                ret = ctx.tops(x.items[idx])[1]
                if ctx.tcode(ret) != 7: raise Unconvertible('%s on a non-scalar type' % name)
                width = ctx.tops(ret)[0]
                a, b, s = [r.target for r in x.items[idx + 2:idx + 5]]
                def mk(op, lhs, rhs):
                    i = Inst(2, [Ref(lhs, True), Ref(rhs, False), op], 3)
                    i.has_value = True; i.ty = ret
                    items.append(('inst', i)); return i
                left = name.startswith('llvm.fshl.')
                t = mk(10, s, int_const(F, ret, width - 1))                       # t = s & (W-1)
                u = mk(1, int_const(F, ret, width - 1), t)                        # u = (W-1) - t
                if left:
                    hi = mk(7, a, t)                                              # a << t
                    half = mk(8, b, int_const(F, ret, 1))                         # b >> 1
                    lo = mk(8, half, u)                                           # (b >> 1) >> u
                else:
                    hi = mk(8, b, t)                                              # b >> t
                    half = mk(7, a, int_const(F, ret, 1))                         # a << 1
                    lo = mk(7, half, u)                                           # (a << 1) << u
                x.code = 2; x.abbrev = 3
                x.items = [Ref(hi, True), Ref(lo, False), 11]                     # or
                x.ty = ret
                ctx.lowered.add(callee[1])
                n += 1
        items.append((kind, x))
    if n:
        F.items = items
        F.insts = [x for k, x in F.items if k == 'inst' and x.has_value]
    return n


# ======================================================================
# retarget.py
# ======================================================================
OK_ENUM = {2, 4, 9, 11, 18, 20, 21, 22, 24, 34, 39, 43, 45, 48, 52, 53}
OK_INT = {1, 41}
OK_STR = {'correctly-rounded-divide-sqrt-fp-math', 'disable-tail-calls', 'invariance-late-contract', 'invariance-late-reassoc',
          'invariance-late-unsafe-fp-math', 'less-precise-fpmad', 'no-frame-pointer-elim', 'no-frame-pointer-elim-non-leaf',
          'no-infs-fp-math', 'no-jump-tables', 'no-nans-fp-math', 'no-signed-zeros-fp-math', 'no-trapping-math',
          'stack-protector-buffer-size', 'unsafe-fp-math', 'use-soft-float'}

def strip_attrs(mod):
    n = 0
    for g in find(mod, PARAMATTR_GROUP):
        for it in g.items:
            if not (isinstance(it, Record) and it.code == 3): continue
            head, ops = it.ops[:2], it.ops[2:]
            out = []; i = 0
            while i < len(ops):
                k = ops[i]
                if k == 0:
                    keep = ops[i + 1] in OK_ENUM; seg = ops[i:i + 2]; i += 2
                elif k == 1:
                    keep = ops[i + 1] in OK_INT; seg = ops[i:i + 3]; i += 3
                elif k in (3, 4):
                    j = i + 1
                    while ops[j] != 0: j += 1
                    key = bytes(ops[i + 1:j]).decode()
                    end = j + 1
                    if k == 4:
                        while ops[end] != 0: end += 1
                        end += 1
                    keep = key in OK_STR; seg = ops[i:end]; i = end
                elif k in (5, 6):       # with a type, which older compilers left out: it is what the pointer has
                    kind = ops[i + 1]; i += 3 if k == 6 else 2
                    if kind in (3, 29): keep = True; seg = [0, kind]        # byval (arrays of textures), sret
                    elif kind == 77: keep = False                           # elementtype
                    else: raise ValueError('attr %d with a type' % kind)
                else:
                    raise ValueError('attr kind %d' % k)
                if keep: out += seg
                else: n += 1
            it.ops = head + out
    # a group without attributes is an invalid record for the old reader: drop it and its references
    empty = set()
    for g in find(mod, PARAMATTR_GROUP):
        keep = []
        for it in g.items:
            if isinstance(it, Record) and it.code == 3 and len(it.ops) <= 2: empty.add(it.ops[0])
            else: keep.append(it)
        g.items = keep
    for b in find(mod, PARAMATTR):
        for it in b.items:
            if isinstance(it, Record) and it.code == 2: it.ops = [x for x in it.ops if x not in empty]
    return n

def poison_to_undef(mod):
    n = 0
    for cb in find(mod, CONSTANTS) + [c for f in find(mod, FUNCTION) for c in find(f, CONSTANTS)]:
        for it in cb.items:
            if isinstance(it, Record) and it.code == 26:
                it.code = 3; it.abbrev = 3 if it.abbrev != 3 and False else it.abbrev; n += 1
    return n

def set_triple(mod, triple):
    for it in mod.items:
        if isinstance(it, Record) and it.code == 2:
            it.ops = list(triple.encode())

KINDS16 = ['dbg', 'tbaa', 'prof', 'fpmath', 'range', 'tbaa.struct', 'invariant.load', 'alias.scope', 'noalias', 'nontemporal',
           'llvm.mem.parallel_loop_access', 'nonnull', 'dereferenceable', 'dereferenceable_or_null', 'make.implicit',
           'unpredictable', 'invariant.group', 'align', 'llvm.loop', 'type', 'section_prefix', 'absolute_symbol', 'associated',
           'callees', 'irr_loop', 'air.function_groups']
BUNDLES16 = ['deopt', 'funclet', 'gc-transition']

def fix_md_kinds(mod):
    """Make the metadata-kind table equal to iOS 16's (an older LLVM with fewer built-in kinds rejects any other order)."""
    kb = find(mod, METADATA_KIND)[0]
    cur = {r.ops[0]: bytes(r.ops[1:]).decode() for r in kb.items if isinstance(r, Record)}
    new_id = {n: i for i, n in enumerate(KINDS16)}
    remap = {k: new_id.get(n) for k, n in cur.items()}
    dropped = 0
    def fix_pairs(ops):
        nonlocal dropped
        out = []
        for i in range(0, len(ops), 2):
            nk = remap[ops[i]]
            if nk is None: dropped += 1; continue
            out += [nk, ops[i + 1]]
        return out
    for f in find(mod, FUNCTION):
        for a in find(f, 16):
            keep = []
            for r in a.items:
                if isinstance(r, Record):
                    if len(r.ops) % 2: r.ops = r.ops[:1] + fix_pairs(r.ops[1:])
                    else: r.ops = fix_pairs(r.ops)
                    if not r.ops or (len(r.ops) == 1): continue          # nothing left to attach
                keep.append(r)
            a.items = keep
    for md in find(mod, METADATA):
        for r in md.items:
            if isinstance(r, Record) and r.code == 36: r.ops = r.ops[:1] + fix_pairs(r.ops[1:])
    recs = [r for r in kb.items if isinstance(r, Record)]
    proto = recs[0]
    kb.items = [Record(proto.abbrev, 6, [i] + list(n.encode())) for i, n in enumerate(KINDS16)]
    for b in find(mod, 21):
        proto = [r for r in b.items if isinstance(r, Record)][0]
        b.items = [Record(proto.abbrev, 1, list(n.encode())) for n in BUNDLES16]
    return dropped

def strtab_names(top, mod, codes=(7, 8)):
    st = [b for b in top if b.id == STRTAB][0]
    blob = [r for r in st.items if isinstance(r, Record) and r.blob is not None][0].blob
    return {id(r): bytes(blob[r.ops[0]:r.ops[0] + r.ops[1]]).decode() for r in mod.items if isinstance(r, Record) and r.code in codes}

def convert_samplers(top, mod):
    """AIR 2.7+ stores a compile-time sampler as `[2 x i64] [state, 0]`; iOS 16 wants a single i64 with bit 63 set."""
    names = strtab_names(top, mod)
    gvs = [r for r in mod.items if isinstance(r, Record) and r.code == 7 and names[id(r)].startswith('__air_sampler_state')]
    if not gvs: return 0
    tb = find(mod, TYPE)[0]
    trecs = [r for r in tb.items if isinstance(r, Record) and r.code not in (1, 19)]
    arr_ids = {r.ops[2] for r in gvs}
    if len(arr_ids) != 1: raise Unconvertible('sampler globals of different types')
    arr = arr_ids.pop()
    t = trecs[arr]
    if t.code == 7 and t.ops == [64]: return 0                  # AIR 2.6 and older already use the single-i64 form
    if not (t.code == 11 and t.ops[0] == 2 and trecs[t.ops[1]].code == 7 and trecs[t.ops[1]].ops == [64]):
        raise Unconvertible('sampler global type %s' % ((t.code, t.ops),))
    # nothing else may use the array type
    for i, r in enumerate(trecs):
        if i == arr: continue
        if r.code == 8 and r.ops[0] == arr: continue                  # the pointer type to it
        if r.code in (11, 12) and r.ops[1] == arr: raise Unconvertible('array of sampler arrays')
        if r.code in (18, 20) and arr in r.ops[1:]: raise Unconvertible('struct holds sampler array')
        if r.code == 21 and arr in r.ops[1:]: raise Unconvertible('function uses sampler array')
    for g in mod.items:
        if isinstance(g, Record) and g.code == 7 and g.ops[2] == arr and g not in gvs: raise Unconvertible('non-sampler global')
    n_globals, _, _ = module_values(mod)
    cb = find(mod, CONSTANTS)[0]
    want = {r.ops[4] - 1: r for r in gvs}          # initid is value id + 1
    vid = n_globals; cur = None
    for it in cb.items:
        if not isinstance(it, Record): continue
        if it.code == 1: cur = it.ops[0]; continue
        if vid in want:
            if cur != arr or it.code != 22 or len(it.ops) != 2 or it.ops[1] != 0 or it.ops[0] >> 63:
                raise Unconvertible('sampler initializer %s' % ((cur, it.code, it.ops),))
            word = it.ops[0] | (1 << 63)
            signed = word - (1 << 64)
            it.code = 4; it.abbrev = 3; it.ops = [enc_signed(signed) if signed != -(1 << 63) else 1]
            del want[vid]
        vid += 1
    if want: raise Unconvertible('sampler initializer not found')
    t.code = 7; t.ops = [64]; t.abbrev = 3
    return len(gvs)

def set_air_versions(mod, ctx, version=(2, 5, 0), language=(3, 0, 0)):
    """Point air.version / air.language_version at the versions iOS 16 expects. Appends the i32 constants and the
    metadata VALUE nodes that are missing; returns the number of module-level constants added."""
    md = MD(mod)
    if 'air.version' not in md.named: return 0, 0, 0
    md_count_before = len(md.strs) + len(md.nodes)
    tb = find(mod, TYPE)[0]
    trecs = [r for r in tb.items if isinstance(r, Record) and r.code not in (1, 19)]
    i32 = next(i for i, r in enumerate(trecs) if r.code == 7 and r.ops == [32])
    cb = find(mod, CONSTANTS)[0]
    added = [0]
    cur_type = [None]
    for it in cb.items:
        if isinstance(it, Record) and it.code == 1: cur_type[0] = it.ops[0]
    def const_id(v):
        for vid, (ty, (kind, val)) in ctx.mconsts.items():
            if ty == i32 and ((kind == 'int' and val == v) or (kind == 'null' and v == 0)): return vid
        if cur_type[0] != i32:
            cb.items.append(Record(3, 1, [i32])); cur_type[0] = i32
        cb.items.append(Record(3, 4, [enc_signed(v)]))
        vid = ctx.nmod + added[0]; added[0] += 1
        ctx.mconsts[vid] = (i32, ('int', v))
        return vid
    next_id = [len(md.strs) + len(md.nodes)]
    insert_at = [None]
    for i, r in enumerate(md.block.items):
        if isinstance(r, Record) and r.code in (2, 3, 5): insert_at[0] = i + 1
    def value_md(v):
        vid = const_id(v)
        for mid, r in md.nodes.items():
            if r.code == 2 and r.ops == [i32, vid]: return mid
        rec = Record(3, 2, [i32, vid])
        md.block.items.insert(insert_at[0], rec); insert_at[0] += 1
        mid = next_id[0]; next_id[0] += 1
        md.nodes[mid] = rec
        return mid
    def retarget(name, values, skip):
        node = md.nodes[md.named[name][0]]
        ops = list(node.ops)
        for k, v in enumerate(values): ops[skip + k] = value_md(v) + 1
        node.ops = ops
    retarget('air.version', version, 0)
    if 'air.language_version' in md.named: retarget('air.language_version', language, 1)
    return added[0], next_id[0] - md_count_before, md_count_before

def shift_function_metadata(fb, first, k):
    """Function-local metadata ids continue after the module's: shift every id >= first by k."""
    for blk in fb.items:
        if not isinstance(blk, Block): continue
        if blk.id == METADATA:
            for r in blk.items:
                if isinstance(r, Record) and r.code in (3, 5):
                    r.ops = [o + k if o and o - 1 >= first else o for o in r.ops]
        elif blk.id == 16:
            for r in blk.items:
                if not isinstance(r, Record): continue
                head = r.ops[:1] if len(r.ops) % 2 else []
                pairs = r.ops[len(head):]
                for i in range(1, len(pairs), 2):
                    if pairs[i] >= first: pairs[i] += k
                r.ops = head + pairs

def rename_unused_declarations(top, mod, ctx):
    """An llvm.* intrinsic the old LLVM does not know must not stay declared: keep the record, change the name (same length)."""
    st = [b for b in top if b.id == STRTAB][0]
    rec = next(r for r in st.items if isinstance(r, Record) and r.blob is not None)
    blob = bytearray(rec.blob)
    vid = 0
    for r in mod.items:
        if isinstance(r, Record) and r.code in (7, 8, 14, 9, 15):
            if vid in ctx.lowered:
                o = r.ops[0]
                blob[o:o + 5] = b'encl.'          # 'llvm.' -> 'encl.' (not an intrinsic)
            vid += 1
    rec.blob = bytes(blob)

def rewrite_module(top, mod, passes, version_fix):
    """Decode every function body, edit the module (versions) and the bodies (passes), re-encode with the final numbering."""
    ctx = ModuleCtx(mod, top)
    funcs = [decode_function(ctx, fb, i) for i, fb in enumerate(find(mod, FUNCTION))]
    added, md_added, md_first = set_air_versions(mod, ctx) if version_fix else (0, 0, 0)
    total = 0
    for F in funcs:
        for p in passes: total += p(F)
    if ctx.lowered: rename_unused_declarations(top, mod, ctx)
    if total or added or md_added:
        for F, fb in zip(funcs, find(mod, FUNCTION)):
            fb.items = encode_function(F, ctx.nmod + added)
            if md_added: shift_function_metadata(fb, md_first, md_added)
    return total, added

class MD:
    """Module-level metadata index."""
    def __init__(self, mod):
        self.block = find(mod, METADATA)[0]
        self.strs_rec = [r for r in self.block.items if isinstance(r, Record) and r.code == 35][0]
        self.strs = read_mdstrings(self.strs_rec)
        self.nodes = {}     # id -> record
        mid = len(self.strs)
        self.named = {}
        pending_name = None
        for r in self.block.items:
            if not isinstance(r, Record): continue
            if r.code in (2, 3, 5): self.nodes[mid] = r; mid += 1
            elif r.code == 4: pending_name = bytes(r.ops).decode()
            elif r.code == 10: self.named[pending_name] = r.ops

    def rewrite_strings(self):
        write_mdstrings(self.strs_rec, self.strs)

def retarget_module(mod, opts, top=None):
    st = {}
    if opts.get('triple'): set_triple(mod, opts['triple'])
    if opts.get('attrs'): st['attrs'] = strip_attrs(mod)
    if opts.get('poison'): st['poison'] = poison_to_undef(mod)
    if opts.get('unops') or opts.get('versions'):
        passes = [lower_unops, strip_phi_flags, lower_funnel_shifts] if opts.get('unops') else []
        st['unops'], st['consts_added'] = rewrite_module(top, mod, passes, opts.get('versions'))
    if opts.get('samplers'): st['samplers'] = convert_samplers(top, mod)
    if opts.get('kinds'): st['kinds'] = fix_md_kinds(mod)
    md = MD(mod)
    if opts.get('ident'):
        for i, s in enumerate(md.strs):
            if s.startswith(b'Apple metal version'): md.strs[i] = opts['ident'].encode()
        md.rewrite_strings()
    return st


def fix_offsets(top, trailing):
    """Recompute MODULE_CODE_VSTOFFSET and the module VST's FNENTRY offsets (word positions of blocks)."""
    mod = module_block(top)
    vst = [b for b in mod.items if isinstance(b, Block) and b.id == 14]
    vstoff = [r for r in mod.items if isinstance(r, Record) and r.code == 13]
    fbs = [b for b in mod.items if isinstance(b, Block) and b.id == 12]
    if not vst or not vstoff:
        fix_md_index(top, mod, lambda t, p: write_bitcode(t, trailing, p))
        return write_bitcode(top, trailing)
    ents = [r for r in vst[0].items if isinstance(r, Record) and r.code == 3]
    assert len(ents) == len(fbs), (len(ents), len(fbs))
    for _ in range(4):
        mod_ = module_block(top)
        if fix_md_index(top, mod_, lambda t, p: write_bitcode(t, trailing, p)): pass
        pos = {}
        out = write_bitcode(top, trailing, pos)
        new = [pos[id(vst[0])] // 32] + [pos[id(b)] // 32 for b in fbs]
        assert pos[id(vst[0])] % 32 == 0 and all(pos[id(b)] % 32 == 0 for b in fbs)
        if [vstoff[0].ops[0]] + [e.ops[1] for e in ents] == new: return out
        vstoff[0].ops[0] = new[0]
        for e, v in zip(ents, new[1:]): e.ops[1] = v
    raise RuntimeError('offsets did not converge')

def convert_blob(blob, opts):
    (ver, cpu), bc, tr = unwrap(blob)
    top, t2 = parse_bitcode(bc)
    st = retarget_module(module_block(top), opts, top)
    out = wrap(fix_offsets(top, t2), ver, cpu, b'')
    return out + b'\0' * (-len(out) % 16), st


# ======================================================================
# driver
# ======================================================================
TARGET_AIR = (2, 5)
TARGET_LANG = (3, 0)
TARGET_TRIPLE = 'air64-apple-ios16.7.0'
DEFAULT_PASSES = dict(triple=TARGET_TRIPLE, attrs=True, poison=True, kinds=True, samplers=True, unops=True, versions=True)

def function_needs_conversion(func):
    air_major, air_minor, lang_major, lang_minor = struct.unpack('<HHHH', func.tags[b'VERS'])
    return (air_major, air_minor) > TARGET_AIR or (lang_major, lang_minor) > TARGET_LANG

def retarget_bytes(data, passes=DEFAULT_PASSES):
    """Convert one metallib. Returns (new bytes or None when nothing needed converting, report dict)."""
    if data[:4] != b'MTLB': return None, {'skipped': 'not a plain metallib'}
    L = read_metallib(data)
    report = {'converted': [], 'kept': [], 'failed': []}
    for f in L.funcs:
        if not function_needs_conversion(f):
            report['kept'].append(f.name); continue
        if b'realitykit' in f.blob:
            # Calls RealityKit shader API that iOS 16 lacks: it cannot compile, so leave it for MetalVersions to refuse.
            report['failed'].append((f.name, 'uses realitykit symbols iOS 16 does not have')); continue
        try:
            f.blob, _ = convert_blob(f.blob, passes)
        except (Unconvertible, ValueError, AssertionError, KeyError, IndexError, StopIteration) as e:
            report['failed'].append((f.name, '%s: %s' % (type(e).__name__, e))); continue
        f.tags[b'VERS'] = struct.pack('<HHHH', TARGET_AIR[0], TARGET_AIR[1], TARGET_LANG[0], TARGET_LANG[1])
        report['converted'].append(f.name)
    if not report['converted']: return None, report
    L.new_uuid = True
    major, minor = struct.unpack_from('<HH', L.hdr, 0x0c)
    struct.pack_into('<H', L.hdr, 8, 7)                  # AIR 2.5 library
    struct.pack_into('<HH', L.hdr, 0x0c, 16, 7)          # built for iOS 16.7
    return write_metallib(L), report

def verify(data):
    """LLVM's verifier over every function (needs `opt`; returns the list of invalid function names, or None when unavailable)."""
    import os, shutil, subprocess, tempfile
    opt = shutil.which('opt') or next((p for p in ('/opt/homebrew/opt/llvm/bin/opt', '/usr/local/opt/llvm/bin/opt') if os.path.exists(p)), None)
    if not opt: return None
    L = read_metallib(data); bad = []
    with tempfile.TemporaryDirectory() as d:
        for f in L.funcs:
            _, bc, _ = unwrap(f.blob)
            top, tr = parse_bitcode(bc)
            for it in module_block(top).items:
                if isinstance(it, Record) and it.code == 2: it.ops = list(b'x86_64-unknown-linux-gnu')   # LLVM does not know the air triples
            path = os.path.join(d, 'f.bc')
            open(path, 'wb').write(fix_offsets(top, tr))
            if subprocess.run([opt, '-passes=verify', '-disable-output', path], capture_output=True).returncode: bad.append(f.name)
    return bad

def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('paths', nargs='+', help='metallib files (converted in place unless -o is given)')
    ap.add_argument('-o', '--output', help='write the converted library here (one input only)')
    ap.add_argument('--check', action='store_true', help='only report what would be converted')
    ap.add_argument('--verify', action='store_true', help="run LLVM's verifier over the converted functions")
    a = ap.parse_args(argv)
    if a.output and len(a.paths) != 1: ap.error('-o takes exactly one input')
    rc = 0
    for src in a.paths:
        data = open(src, 'rb').read()
        out, rep = retarget_bytes(data)
        if 'skipped' in rep: print('%s: %s' % (src, rep['skipped'])); continue
        print('%s: %d %s, %d already compatible, %d not converted' % (src, len(rep['converted']), 'to convert' if a.check else 'converted', len(rep['kept']), len(rep['failed'])))
        for name, why in rep['failed']: print('  NOT CONVERTED %s: %s' % (name, why))
        if a.check or out is None: continue
        if a.verify:
            bad = verify(out)
            if bad is None: print("  (--verify: LLVM's opt not found)")
            elif bad: print('  LLVM verifier rejects: %s' % ', '.join(bad)); rc = 1
            else: print('  LLVM verifier: all functions valid')
        open(a.output or src, 'wb').write(out)
    return rc

if __name__ == '__main__':
    sys.exit(main())
