#!/usr/bin/env python3
"""Rewrite an app bundle so imports missing on iOS 16 resolve through a compat dylib.

usage: rewrite_app.py APP.app OUT_DIR [--compat INSTALL_PATH] [--compat-lib PATH]
                      [--catalog TSV] [--missing JSON] [--forced TXT]
                      [--extra-dylib PATH] [--report JSON] [--allow-encrypted]

For every thin arm64 Mach-O with chained fixups inside the bundle (the app
executable, frameworks, dylibs, extensions):
  * clears SG_READ_ONLY on __DATA_CONST, so the runtime can patch it;
  * appends LC_LOAD_DYLIB for the compat dylib (last ordinal);
  * redirects imports absent on iOS 16 and exported by the compat library to
    the compat ordinal (provider-exact catalog plus unmapped framework names);
  * weak-links missing imports that the compat library does not export so dyld
    binds NULL instead of aborting launch before app code can run;
  * makes protocol requirement descriptors (Tq/Tl/Tn) that have no real
    implementation weak;
  * ad-hoc signs each rewritten file with the original entitlements plus the
    compat entitlement set.

The output is a full copy of the bundle under OUT_DIR, with rewritten files.
Encrypted (FairPlay, cryptid=1) binaries are rejected unless --allow-encrypted
is passed: decryption must happen on the device first so FairPlay is not left
with an invalidated signature.
Nothing in this script names a specific app.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import macho  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOCAL = os.path.join(ROOT, 'local')

# Frameworks that are absent from the iOS 16 shared cache and are supplied by
# the compat library / device shim. Every unresolved import from these leaves
# is considered missing on iOS 16.
UNMAPPED_LIBS = {'libswiftObservation', 'MarketplaceKit', 'Symbols',
                 'libswiftSynchronization', 'libswift_errno', 'libswift_stdio',
                 'libswift_signal'}

# Symbols the split Darwin overlay libraries (libswift_errno/_stdio/_signal, installed on
# the phone by shims/swift-darwin and shims/swift-signal) re-export from iOS 16's
# libswiftDarwin. An import of one of these resolves against its own library; it must not
# be demoted to a weak "missing" import.
SWIFTUI = '/System/Library/Frameworks/SwiftUI.framework/SwiftUI'

def _split_overlay_symbols():
    names = set()
    for rel in ('shims/swift-darwin/errno.txt', 'shims/swift-darwin/stdio.txt', 'shims/swift-signal/reexports.txt'):
        path = os.path.join(ROOT, rel)
        if os.path.isfile(path):
            names.update(line.split()[0] for line in open(path) if line.strip())
    return names


SPLIT_OVERLAY_SYMBOLS = _split_overlay_symbols()

SG_READ_ONLY = 0x10
WEAK_DESCRIPTOR_SUFFIXES = ('Tq', 'Tl', 'Tn')


IOS16_TBDS = os.environ.get('ENCORE_IOS16_TBDS', str(Path(__file__).resolve().parent.parent / 'build/sdk131/ios16_tbds'))
_tbd_cache = {}


def ios16_cache_images():
    """Install names of every framework in the iOS 16 shared cache (empty if unknown).

    Written next to the .tbd files from the cache's image table:
    strings dyld_shared_cache_arm64 | grep -E '^/System/Library/(Private)?Frameworks/'
    """
    if not hasattr(ios16_cache_images, 'cached'):
        path = os.path.join(IOS16_TBDS, '_cache_images.txt')
        ios16_cache_images.cached = (frozenset(open(path).read().split())
                                     if os.path.isfile(path) else frozenset())
    return ios16_cache_images.cached


PORTED_PREFIX = '/usr/lib/encore27/'
MODERN_MANIFEST = os.path.join(ROOT, 'build', 'modern', 'manifest.json')


def ported_exports(library_path):
    """Exports of a library ported to PORTED_PREFIX (build_modern.py's manifest). SwiftUI re-exports
    SwiftUICore. Never answered from the iOS 16 stubs: those list the system framework of the same name."""
    with open(MODERN_MANIFEST) as f:
        manifest = json.load(f)['exports']
    symbols = set(manifest.get(library_path, ()))
    if library_path.endswith('/SwiftUI'):
        symbols |= set(manifest.get(PORTED_PREFIX + 'SwiftUICore.framework/SwiftUICore', ()))
    return symbols


def absent_framework(path):
    """A public framework iOS 16 does not ship. A private one may share its name (FinanceKit), and an earlier experiment may
    have put a file there on the phone: neither counts."""
    images = ios16_cache_images()
    return bool(images) and path.startswith('/System/Library/Frameworks/') and path not in images


def ios16_exports(library_path):
    """Symbols a load of this install path provides on the phone: iOS 16's exports (including re-exports),
    or the ported library's."""
    if library_path.startswith(PORTED_PREFIX) and library_path not in _tbd_cache:
        _tbd_cache[library_path] = ported_exports(library_path)
    if library_path not in _tbd_cache:
        tbd = os.path.join(IOS16_TBDS, os.path.basename(library_path) + '.tbd')
        symbols = set()
        if os.path.isfile(tbd) and not absent_framework(library_path):
            with open(tbd) as f:
                symbols = set(re.findall(r"[A-Za-z0-9_$.]+", f.read()))
        _tbd_cache[library_path] = symbols
    return _tbd_cache[library_path]


_overlay_index = None


def ios16_overlay_provider(name):
    """The iOS 16 Swift overlay (/usr/lib/swift/libswiftX.dylib) exporting a Swift symbol, if any.

    Newer OS releases moved overlay code into the frameworks themselves (iOS 27 UIKitCore exports
    $s5UIKit...), so a binary built or relinked against them imports names from a library that, on
    iOS 16, still keeps them in the overlay."""
    global _overlay_index
    if _overlay_index is None:
        _overlay_index = {}
        if os.path.isdir(IOS16_TBDS):
            for tbd in sorted(os.listdir(IOS16_TBDS)):
                if tbd.startswith('libswift') and tbd.endswith('.dylib.tbd'):
                    path = '/usr/lib/swift/' + tbd[:-len('.tbd')]
                    for sym in ios16_exports(path):
                        if sym.startswith('_$s'):
                            _overlay_index.setdefault(sym, path)
    return _overlay_index.get(name) if name.startswith('_$s') else None


def ios16_provider_ordinal(name, ord_libs, skip_path):
    """1-based ordinal of a linked library that exports name on iOS 16."""
    for i, path in enumerate(ord_libs, 1):
        if path != skip_path and name in ios16_exports(path):
            return i
    return None


def load_set(path):
    if not path or not os.path.exists(path):
        return set()
    with open(path) as f:
        return {line.strip() for line in f if line.strip()}


def load_missing(path):
    if not path or not os.path.exists(path):
        return {}
    with open(path) as f:
        return {lib: set(syms) for lib, syms in json.load(f).items()}


def load_catalog(path):
    """Return {(library_leaf, symbol)} from build_sdk_catalog.py's TSV."""
    catalog = set()
    if not path or not os.path.exists(path):
        return catalog
    with open(path) as f:
        for line in f:
            line = line.rstrip('\n')
            if not line:
                continue
            provider, symbol = line.split('\t', 1)
            catalog.add((macho.lib_leaf(provider), symbol))
    return catalog


def load_exports(compat_lib, extra_export_list=None):
    """Symbols actually exported by the compat dylib (and optional extras)."""
    if compat_lib:
        out = subprocess.check_output(['nm', '-gjU', compat_lib], text=True)
        exports = set(out.splitlines())
    else:
        exports = set()
    if extra_export_list:
        exports |= load_set(extra_export_list)
    return exports


def reexported_libraries(path):
    """Return paths of LC_REEXPORT_DYLIB load commands in a Mach-O."""
    data = open(path, 'rb').read()
    ncmds, = struct.unpack_from('<I', data, 16)
    cur = 32
    result = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, cur)
        if cmd == macho.LC_REEXPORT_DYLIB and cmdsize >= 24:
            off, = struct.unpack_from('<I', data, cur + 8)
            end = data.index(b'\0', cur + off)
            result.append(data[cur + off:end].decode())
        cur += cmdsize
    return result


def overlay_leaf_for_library(path):
    """'/usr/lib/swift/libswiftNetwork.dylib' -> 'Network'."""
    base = os.path.basename(path)
    if base.startswith('libswift') and base.endswith('.dylib'):
        return base[len('libswift'):-len('.dylib')]
    return None


def load_overlay_symbols(path):
    """Load {provider_leaf: set(symbols)} that exist in iOS 16 Swift overlays."""
    if not path or not os.path.exists(path):
        return {}
    with open(path) as f:
        return {lib: set(syms) for lib, syms in json.load(f).items()}


def segment_layout(data, ncmds, off):
    """Return (data_const_offsets, first_data_offset, cryptid_offset) layout."""
    data_const = []
    min_data = None
    cryptid_off = None
    cur = off
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, cur)
        if cmd == macho.LC_SEGMENT_64:
            segname = data[cur + 8:cur + 24].split(b'\0')[0].decode('latin1')
            fileoff, = struct.unpack_from('<Q', data, cur + 40)
            flags, = struct.unpack_from('<I', data, cur + 68)
            if segname == '__DATA_CONST' and flags & SG_READ_ONLY:
                data_const.append(cur + 68)
            if fileoff and (min_data is None or fileoff < min_data):
                min_data = fileoff
            nsects, = struct.unpack_from('<I', data, cur + 64)
            for i in range(nsects):
                sec_off, = struct.unpack_from('<I', data, cur + 72 + i * 80 + 48)
                if sec_off and (min_data is None or sec_off < min_data):
                    min_data = sec_off
        elif cmd in (0x21, 0x2C):  # LC_ENCRYPTION_INFO / LC_ENCRYPTION_INFO_64
            cryptid_off = cur + 16
        cur += cmdsize
    return data_const, min_data, cryptid_off


# Names that are not plain C-convention functions: descriptors, metadata, witness
# tables, async functions and coroutine accessors. A zero-returning stand-in is only
# valid for ordinary functions.
_DATA_SUFFIXES = ('Mn', 'Mp', 'Mc', 'MV', 'VN', 'ON', 'CN', 'WP', 'Wl', 'Tl', 'Tq', 'Tn',
                  'QOMQ', 'Mo', 'MF', 'Ml', 'TL', 'Tb', 'Tu', 'vM', 'vr')
# 'Ma' (a type's metadata accessor) is a function; its stand-in returns the empty tuple's metadata.


def plain_function_name(name):
    if name.startswith('_OBJC_'):
        return False
    if name.startswith('_$s'):
        if any(tag in name for tag in ('YaF', 'YaK', 'YaA')):
            return False
        if name.endswith(_DATA_SUFFIXES):
            return False
    return True


# Stand-ins are only offered for the always-present core frameworks, where a missing
# function is a gap in an API apps use unconditionally. Feature frameworks (GroupActivities,
# WidgetKit, AppIntents, ...) are guarded by the app at the feature level, often by testing
# a different symbol than the one it calls, so answering their calls would defeat the guard.
STAND_IN_MODULES = {'SwiftUI', 'SwiftUICore', 'UIKit', 'Foundation', 'CoreGraphics', 'Combine',
                    'Swift', 'Observation', 'StoreKit'}


def mangled_module(name):
    m = re.match(r'_\$s(\d+)', name)
    if m:
        start = m.end()
        return name[start:start + int(m.group(1))]
    if name.startswith('_$ss') or name.startswith('_$sS'):
        return 'Swift'
    return None


def stub_only_import_ordinals(data):
    """Import ordinals whose GOT slot is only ever called through a __stubs entry.

    Such an import can be answered by a zero-returning stand-in without breaking an
    `if (&function)` existence check, because no code outside the stubs loads its slot.
    Returns a set of chained-fixup import ordinals (empty if the layout is unusual).
    """
    import numpy as np
    ncmds, = struct.unpack_from('<I', data, 16)
    off = 32
    got = lazy = stubs = text = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            nsects, = struct.unpack_from('<I', data, off + 64)
            for i in range(nsects):
                so = off + 72 + i * 80
                sectname = data[so:so + 16].rstrip(b'\0').decode()
                segname = data[so + 16:so + 32].rstrip(b'\0').decode()
                addr, size, offset = struct.unpack_from('<QQI', data, so + 32)
                if sectname == '__got':
                    got = (addr, size, offset)
                elif sectname == '__la_symbol_ptr':     # where older linkers put the pointers of functions
                    lazy = (addr, size, offset)
                elif sectname == '__stubs':
                    stubs = (addr, size, offset)
                elif sectname == '__text' and segname == '__TEXT':
                    text = (addr, size, offset)
        off += cmdsize
    if not (got and stubs and text):
        return set(), set()
    tables = sorted(t for t in (got, lazy) if t)            # as one with a gap
    got_addr = tables[0][0]
    slots = (tables[-1][0] + tables[-1][1] - got_addr) // 8
    raw = np.zeros(slots, dtype='<u8')
    for addr, size, offset in tables:
        raw[(addr - got_addr) // 8:][:size // 8] = np.frombuffer(data, dtype='<u8', count=size // 8, offset=offset)

    def slot_of(adrp, ldr, pc):
        imm = (((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3)).astype(np.int64) << 12
        imm = np.where(imm & (1 << 32), imm - (1 << 33), imm)
        return ((pc & ~np.int64(0xfff)) + imm) + (((ldr >> 10) & 0xfff).astype(np.int64) * 8)

    # Stubs: adrp x16, page; ldr x16, [x16, #off]; br x16
    nstubs = stubs[1] // 12
    sw = np.frombuffer(data, dtype='<u4', count=nstubs * 3, offset=stubs[2]).reshape(-1, 3)
    ok = ((sw[:, 0] & 0x9f00001f) == 0x90000010) & ((sw[:, 1] & 0xffc003ff) == 0xf9400210)
    pcs = stubs[0] + np.arange(nstubs, dtype=np.int64) * 12
    called = set(((slot_of(sw[ok, 0], sw[ok, 1], pcs[ok]) - got_addr) // 8).tolist())

    # Every other load of a GOT slot: `adrp xN, page` followed, within the next few
    # instructions, by `ldr xM, [xN, #off]` (the compiler often shares one adrp between
    # several loads). Over-approximating here is safe: it only keeps more imports NULL.
    words = np.frombuffer(data, dtype='<u4', count=text[1] // 4, offset=text[2])
    adrp_at = np.nonzero((words[:-8] & 0x9f000000) == 0x90000000)[0]
    adrp_words = words[adrp_at]
    direct = set()
    for k in range(1, 9):
        nxt = words[adrp_at + k]
        hit = ((nxt & 0xffc00000) == 0xf9400000) & (((nxt >> 5) & 31) == (adrp_words & 31))
        if not hit.any():
            continue
        pcs2 = text[0] + adrp_at[hit].astype(np.int64) * 4
        found = (slot_of(adrp_words[hit], nxt[hit], pcs2) - got_addr) // 8
        direct.update(found[(found >= 0) & (found < slots)].tolist())

    # (stub-only imports, imports used at all). A metadata accessor is routinely passed around as a
    # function pointer (a direct load), which is still a use, not an existence test.
    only, used = set(), set()
    for slot in called | direct:
        if 0 <= slot < slots and (int(raw[slot]) >> 63):
            ordinal = int(raw[slot]) & 0xffffff
            used.add(ordinal)
            if slot in called and slot not in direct:
                only.add(ordinal)
    return only, used


# Initializers the compat library wraps: the widget configurations (shims/mobile/WidgetMargins.swift) and symbols.
RENAMED_IMPORTS = {
    '_$s9WidgetKit19StaticConfigurationV4kind8provider7contentACyxGSS_qd__x5EntryQyd__ctcAA16TimelineProviderRd__lufC':
        '_$encoreStaticConfiguration',
    '_$s9WidgetKit19IntentConfigurationV4kind6intent8provider7contentACyxq_GSS_xmqd__q_5EntryQyd__ctc0C0Qyd__RszAA0C16TimelineProviderRd__lufC':
        '_$encoreIntentConfiguration',
    # iOS 16's SwiftUI rejects a symbol name it does not list before looking it up (shims/mobile/SymbolImages.swift).
    '_$s7SwiftUI5ImageV10systemNameACSS_tcfC': '_$encoreImageSystemName',
    '_$s7SwiftUI5ImageV10systemName13variableValueACSS_SdSgtcfC': '_$encoreImageSystemVariable',
    # iOS 16's ends the app for a range that is the string's first "\n" (shims/mobile/AttributedSubstring.swift).
    '_$s10Foundation19AttributedSubstringV13setAttributesyyAA18AttributeContainerVF':
        '_$encoreSetAttributes',
    # `#available` up to the app's minimum; only EncoreModern16 has it (shims/modern/runtime/Availability.c).
    '__availability_version_check': '_encore_availability_check',
}
# swift-perception as a framework: it has to choose Observation like the app, which was built for iOS 17 without asking.
PERCEPTION = {'Perception', 'PerceptionCore'}


def contains_perception(data):
    """Whether swift-perception is linked into this program. A renamed copy of it (PSPDFKit) asks consistently and is left alone."""
    return b'\0_PerceptionRegistrar\0' in data and b'\0PerceptionCore\0' in data


def rewrite_macho(src, dst, catalog, missing, exports, forced, compat_path,
                  extra_dylibs=(), allow_encrypted=False,
                  overlay_symbols=None, reexport_overlays=(), reexported=frozenset(),
                  unavailable_libs=frozenset(), dylib_map=None, stand_in_any=False, widget=False):
    """Write the rewritten Mach-O to dst. Returns a per-file report dict.

    catalog is a set of (library_leaf, symbol) entries absent on iOS 16 and
    implemented by the compat library. missing is the legacy per-library map
    of absent symbols. exports is the set of symbols actually exported by the
    compat dylib; imports we cannot supply are weak-linked rather than pointed
    at a nonexistent export.
    overlay_symbols maps provider leaf -> symbols that exist only in that
    provider's iOS 16 Swift overlay (e.g. libswiftNetwork.dylib); those imports
    are redirected to the compat dylib when it re-exports the overlay, or to
    the overlay library loaded explicitly otherwise.
    extra_dylibs are loaded (LC_LOAD_DYLIB) after the compat dylib. They add no
    import redirects; they only run their constructors and interposers."""
    overlay_symbols = overlay_symbols or {}
    reexport_overlays = set(reexport_overlays)
    original = bytes(open(src, 'rb').read())
    source = original
    if dylib_map:
        # EncoreModern: frameworks ported from iOS 27 load from their own paths.
        remapped = bytearray(original)
        for old, new in dylib_map.items():
            macho.set_dylib_path(remapped, old, new)
        original = bytes(remapped)
    try:
        info = macho.parse_imports(original)  # parse before any mutation
    except ValueError as e:
        # Binaries that bind with LC_DYLD_INFO opcodes (e.g. Lottie) have no chained imports to redirect,
        # but their libraries still have to be the ported ones: a path edit covers every binding format.
        if not dylib_map or 'LC_DYLD_CHAINED_FIXUPS' not in str(e) or original == source:
            raise
        with open(dst, 'wb') as fh:
            fh.write(original)
        return {'file': os.path.relpath(src), 'remapped_only': True}
    ord_libs = info['ord_libs']
    info['entries'] += macho.parse_reexports(original)

    data = bytearray(original)
    ncmds, sizeofcmds = struct.unpack_from('<II', data, 16)
    data_const_flags, min_data, cryptid_off = segment_layout(data, ncmds, 32)
    if cryptid_off is not None:
        cryptid, = struct.unpack_from('<I', data, cryptid_off)
        if cryptid and not allow_encrypted:
            raise ValueError('encrypted Mach-O (cryptid=1); decrypt on device first '
                             'or pass --allow-encrypted')

    # Diagnostic dylibs (/usr/lib/encore-*) injected by earlier runs stay in the
    # load list of an already-rewritten binary. Unless requested again, demote
    # them to weak so the files can be deleted without breaking launch. Their
    # ordinals stay valid.
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == macho.LC_LOAD_DYLIB:
            name_off, = struct.unpack_from('<I', data, off + 8)
            end = data.index(b'\0', off + name_off)
            path = data[off + name_off:end].decode('utf-8', 'replace')
            if path.startswith('/usr/lib/encore-') and path not in extra_dylibs:
                struct.pack_into('<I', data, off, macho.LC_LOAD_WEAK_DYLIB)
        off += cmdsize

    # A system library that iOS 16 does not ship at all (for example TipKit) would
    # abort dyld at launch. Load it weakly: its imports are already weak-linked
    # or redirected, and the app resolves them to NULL or to the compat library.
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd == macho.LC_LOAD_DYLIB:
            name_off, = struct.unpack_from('<I', data, off + 8)
            end = data.index(b'\0', off + name_off)
            path = data[off + name_off:end].decode('utf-8', 'replace')
            if path.startswith(('/System/Library/', '/usr/lib/swift/')) and (
                    absent_framework(path) or macho.lib_leaf(path) in unavailable_libs):
                struct.pack_into('<I', data, off, macho.LC_LOAD_WEAK_DYLIB)
        off += cmdsize

    cleared = 0
    for flags_off in data_const_flags:
        flags, = struct.unpack_from('<I', data, flags_off)
        struct.pack_into('<I', data, flags_off, flags & ~SG_READ_ONLY)
        cleared += 1

    # Determine overlay libraries needed directly because the compat library
    # does not re-export them.
    direct_overlays = set()
    for ent in info['entries']:
        if ent['weak'] or ent['libord'] < 1 or ent['libord'] > len(ord_libs):
            continue
        leaf, name = ent['leaf'], ent['name']
        if name in forced and name in exports:
            continue
        in_overlay = leaf in overlay_symbols and name in overlay_symbols[leaf]
        lib_path = ord_libs[ent['libord'] - 1]
        # The text-based stubs of the iOS 16 libraries are the ground truth for what exists, so a
        # re-run does not depend on a probe of an app that an earlier run already rewrote.
        absent_in_tbd = (lib_path.startswith(('/System/', '/usr/lib/'))
                         and bool(ios16_exports(lib_path)) and name not in ios16_exports(lib_path)
                         and name not in SPLIT_OVERLAY_SYMBOLS)
        missing_here = ((leaf, name) in catalog or leaf in UNMAPPED_LIBS or
                        (leaf in missing and name in missing[leaf]) or in_overlay or absent_in_tbd
                        or absent_framework(lib_path))
        if not missing_here or name in exports or not in_overlay:
            continue
        if leaf not in reexport_overlays:
            direct_overlays.add(leaf)

    # Symbols absent from their iOS 16 library that an iOS 16 Swift overlay exports (moved overlay code).
    def moved_provider(ent):
        path = ord_libs[ent['libord'] - 1]
        name = ent['name']
        if path == compat_path or not path.startswith(('/System/', '/usr/lib/')) or name in exports:
            return None
        # Absent from its library: by the export list, or, without one (os.framework), by the phone probe.
        listed = ios16_exports(path)
        if (name in listed) if listed else (name not in missing.get(macho.lib_leaf(path), ())):
            return None
        # iOS 18 split SwiftUI in two. Xcode links the half through the whole, other tools name it directly.
        if macho.lib_leaf(path) == 'SwiftUICore' and name in ios16_exports(SWIFTUI):
            return SWIFTUI
        return ios16_overlay_provider(name)

    needs_swiftui = False
    for ent in info['entries']:
        if ent['libord'] < 1 or ent['libord'] > len(ord_libs):
            continue
        prov = moved_provider(ent)
        if prov == SWIFTUI:
            needs_swiftui = True
        elif prov and overlay_leaf_for_library(prov) not in reexport_overlays:
            direct_overlays.add(overlay_leaf_for_library(prov))

    desired_libs = [compat_path]
    desired_libs += [f'/usr/lib/swift/libswift{leaf}.dylib' for leaf in sorted(direct_overlays)]
    desired_libs += [SWIFTUI] if needs_swiftui else []
    desired_libs += list(extra_dylibs)
    ord_by_path = {}
    for i, path in enumerate(ord_libs, 1):
        ord_by_path.setdefault(path, i)
    added_paths = []
    for path in desired_libs:
        if path in ord_by_path:
            continue
        ord_by_path[path] = len(ord_libs) + len(added_paths) + 1
        added_paths.append(path)
    compat_ord = ord_by_path[compat_path]
    if compat_ord > 65535:
        raise ValueError('dylib ordinal overflow: %d' % compat_ord)

    lc_block = b''
    for path in added_paths:
        path_bytes = path.encode() + b'\0'
        cmdsize = (24 + len(path_bytes) + 7) & ~7
        lc = struct.pack('<IIIIII', macho.LC_LOAD_DYLIB, cmdsize, 24, 0, 0, 0) + path_bytes
        lc_block += lc + b'\0' * (cmdsize - len(lc))
    if lc_block:
        hdr_end = 32 + sizeofcmds
        if min_data is not None and hdr_end + len(lc_block) > min_data:
            raise ValueError('no header slack for LC_LOAD_DYLIB: need %d have %d'
                             % (len(lc_block), min_data - hdr_end))
        data[hdr_end:hdr_end + len(lc_block)] = lc_block
        struct.pack_into('<II', data, 16, ncmds + len(added_paths),
                         sizeofcmds + len(lc_block))

    own_name, off = None, 32                                 # this library's own name
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from('<II', original, off)
        if cmd == 0xD:
            start = off + struct.unpack_from('<I', original, off + 8)[0]
            own_name = macho.lib_leaf(original[start:original.index(b'\0', start)].decode('utf-8', 'replace'))
        off += cmdsize
    # Imports the compat library wraps under a shorter name of its own: rename in place, then bind it there.
    for ent in info['entries']:
        replacement = RENAMED_IMPORTS.get(ent['name']) if ent['fmt'] != 4 else None
        # On iOS 16's SwiftUI only widget extensions are told their minimum is available: an app there would reach
        # newer SwiftUI that does not exist, while a widget's fallback loses the margins and background iOS 17 gave it.
        if ent['name'] == '__availability_version_check' and compat_path.endswith('/EncoreApps16.dylib') and not widget:
            replacement = '_encore_observation_check' if own_name in PERCEPTION else \
                '_encore_perception_check' if contains_perception(original) else None
        if replacement and replacement in exports:
            start = ent['name_offset']
            data[start:start + len(ent['name'])] = replacement.encode().ljust(len(ent['name']), b'\0')
            ent['name'] = replacement
            forced = forced | {replacement}

    hits = collections.Counter()
    weak_missing = collections.Counter()
    weak_desc = []
    rehomed = []
    # Base names of async function pointers (...Tu). A missing one, left NULL, crashes the
    # caller before any feature guard, so both the pointer and the function it names are
    # pointed at a generic nil-returning stub (shims/mobile/AsyncIteratorThunk.s).
    tu_bases = {e['name'][:-2] for e in info['entries'] if e['name'].endswith('Tu')}
    for ent in info['entries']:
        if ent['libord'] < 1 or ent['libord'] > len(ord_libs):
            continue
        if (ent['leaf'] in ('libswift_errno', 'libswift_stdio', 'libswift_signal')
                and ent['name'] in SPLIT_OVERLAY_SYMBOLS):
            if ent['weak']:
                macho.set_import_strong(data, ent)   # undo a demotion by an earlier run
            continue
        if ent['weak']:
            # A weak system import that iOS 16 lacks but the compat library now
            # implements (e.g. weak-linked by an earlier rewrite, or weak in
            # the original app). Point it at the compat library and keep it
            # weak, so an older compat library still binds NULL.
            path = ord_libs[ent['libord'] - 1]
            if (path != compat_path and path.startswith(('/System/', '/usr/lib/'))
                    and ent['name'] in exports and ent['name'] not in ios16_exports(path)):
                macho.set_import_ordinal(data, ent, compat_ord)
                hits[ent['leaf'] + '-weak'] += 1
            else:
                prov = moved_provider(ent)
                if prov:
                    leaf_p = prov != SWIFTUI and overlay_leaf_for_library(prov)
                    macho.set_import_ordinal(data, ent, compat_ord if leaf_p in reexport_overlays else ord_by_path[prov])
                    hits[ent['leaf'] + '-moved'] += 1
            continue
        leaf, name = ent['leaf'], ent['name']
        if (ord_libs[ent['libord'] - 1] == compat_path and name not in exports
                and name not in reexported):
            # Already rewritten against an older compat library that exported
            # this symbol. Bind it back to the real iOS 16 provider, or make it
            # weak, so re-running the rewriter upgrades an installed app.
            provider = ios16_provider_ordinal(name, ord_libs, compat_path)
            if provider is not None:
                macho.set_import_ordinal(data, ent, provider)
            else:
                macho.set_import_weak(data, ent)
            rehomed.append(name)
            continue
        if name in forced and name in exports:
            macho.set_import_ordinal(data, ent, compat_ord)
            hits[leaf + '-forced'] += 1
            continue
        in_overlay = leaf in overlay_symbols and name in overlay_symbols[leaf]
        lib_path = ord_libs[ent['libord'] - 1]
        # The text-based stubs of the iOS 16 libraries are the ground truth for what exists, so a
        # re-run does not depend on a probe of an app that an earlier run already rewrote.
        absent_in_tbd = (lib_path.startswith(('/System/', '/usr/lib/'))
                         and bool(ios16_exports(lib_path)) and name not in ios16_exports(lib_path)
                         and name not in SPLIT_OVERLAY_SYMBOLS)
        missing_here = ((leaf, name) in catalog or leaf in UNMAPPED_LIBS or
                        (leaf in missing and name in missing[leaf]) or in_overlay or absent_in_tbd
                        or absent_framework(lib_path))
        if not missing_here:
            continue
        target_ord = None
        if name in exports:
            target_ord = compat_ord
            hits[leaf] += 1
        elif in_overlay:
            if leaf in reexport_overlays:
                target_ord = compat_ord
                hits[leaf + '-reexport'] += 1
            else:
                target_ord = ord_by_path[f'/usr/lib/swift/libswift{leaf}.dylib']
                hits[leaf + '-overlay'] += 1
        else:
            prov = moved_provider(ent)
            if prov:
                leaf_p = prov != SWIFTUI and overlay_leaf_for_library(prov)
                target_ord = compat_ord if leaf_p in reexport_overlays else ord_by_path[prov]
                hits[leaf + '-moved'] += 1
        if target_ord is not None:
            macho.set_import_ordinal(data, ent, target_ord)
        elif ent['fmt'] == 4:
            pass                                             # nobody has it: its name cannot be changed here
        elif name.endswith('Tu') and '_encore_async_fp_stub' in exports and len(name) >= len('_encore_async_fp_stub'):
            # Async function pointer iOS 16 lacks: NULL would crash the caller (it reads the
            # pointer's context size at offset 4 and branches to it). Point it at the stub.
            data[ent['name_offset']:ent['name_offset'] + len(name)] = b'_encore_async_fp_stub'.ljust(len(name), b'\0')
            ent['name'] = '_encore_async_fp_stub'
            macho.set_import_ordinal(data, ent, compat_ord)
            hits['async-fp-stub'] += 1
        elif name in tu_bases and '_encore_async_stub' in exports and len(name) >= len('_encore_async_stub'):
            # The async function a stubbed pointer names (or is tail-called directly): same stub.
            data[ent['name_offset']:ent['name_offset'] + len(name)] = b'_encore_async_stub'.ljust(len(name), b'\0')
            ent['name'] = '_encore_async_stub'
            macho.set_import_ordinal(data, ent, compat_ord)
            hits['async-fn-stub'] += 1
        elif name.endswith(WEAK_DESCRIPTOR_SUFFIXES):
            # Requirement descriptor with no real implementation: bind to NULL.
            macho.set_import_weak(data, ent)
            weak_desc.append(name)
        else:
            # No implementation available: weak-link instead of pointing at a
            # nonexistent export in the compat dylib, which would abort dyld.
            macho.set_import_weak(data, ent)
            weak_missing[leaf] += 1

    # Weak function imports that iOS 16 lacks and that are only ever called (never
    # tested for existence) are bound to the compat library, which does not export
    # them: dyld leaves them NULL, and MissingFunctions.c recognizes the compat
    # ordinal and installs a zero-returning stand-in.
    stand_in = 0
    try:
        now = macho.parse_imports(bytes(data))
        # Undo stand-in bindings made by an earlier run: a weak import bound to the compat
        # library that it does not export goes back to the library its name belongs to
        # (module name == library leaf). The selection below re-applies the valid ones.
        by_leaf = {}
        for i, lib in enumerate(now['ord_libs'], 1):
            by_leaf.setdefault(macho.lib_leaf(lib), i)
        for ent in now['entries']:
            n = ent['name']
            if (ent['weak'] and ent['libord'] == compat_ord and n not in exports and n not in reexported
                    and n.startswith('_$s')):
                module = mangled_module(n)
                ordinal = by_leaf.get(module) or by_leaf.get('libswift' + (module or ''))
                if ordinal and ordinal != compat_ord:
                    macho.set_import_ordinal(data, ent, ordinal)
        now = macho.parse_imports(bytes(data))
        candidates = []
        for ent in now['entries']:
            if (not ent['weak'] or ent['libord'] == compat_ord or ent['libord'] < 1
                    or ent['libord'] > len(now['ord_libs'])):
                continue
            path = now['ord_libs'][ent['libord'] - 1]
            name = ent['name']
            # Absent on iOS 16: by the library's export list, or, for a library without one, by the
            # on-device symbol probe.
            absent = (name not in ios16_exports(path) if ios16_exports(path)
                      else name in missing.get(macho.lib_leaf(path), ()))
            if (path.startswith(('/System/', '/usr/lib/')) and name not in exports and name not in reexported
                    and absent and plain_function_name(name)
                    and (stand_in_any or mangled_module(name) in STAND_IN_MODULES)):
                candidates.append((len(candidates), ent))
        if candidates:
            only, used = stub_only_import_ordinals(bytes(data))
            by_off = {e['entry_off']: i for i, e in enumerate(now['entries'])}
            for _, ent in candidates:
                ordinal = by_off[ent['entry_off']]
                # Swift code never tests an import for existence (availability goes through the runtime's
                # version checks), so a direct load of a Swift function's slot is a call or a function
                # pointer being passed on, and the stand-in answers both. C functions keep the stricter test.
                if ordinal in only or (ent['name'].startswith('_$s') and ordinal in used):
                    macho.set_import_ordinal(data, ent, compat_ord)
                    stand_in += 1
        for off in unneeded_loads(data):
            struct.pack_into('<I', data, off, macho.LC_LOAD_WEAK_DYLIB)
    except Exception as e:  # leave the imports as they were
        print('stand-in analysis skipped: %s' % e, file=sys.stderr)

    with open(dst, 'wb') as f:
        f.write(data)
    return dict(ord_libs_before=len(ord_libs), new_ord=compat_ord,
                added_dylib=bool(lc_block), added_paths=added_paths,
                cleared_data_const=cleared,
                redirected=sum(hits.values()), by_lib=dict(hits),
                weak_missing=sum(weak_missing.values()),
                weak_by_lib=dict(weak_missing), weak_desc=len(weak_desc),
                rehomed=rehomed, stand_in=stand_in)


def unneeded_loads(data):
    """Load commands of Swift libraries iOS 16 lacks, from which nothing has to be there. A system library that is only linked
    stops dyld as surely as a missing symbol, and leaves no symbol to find it by (Teams)."""
    needed = {e['libord'] for e in macho.parse_imports(bytes(data))['entries'] if not e['weak']}
    images, found, ordinal, off = ios16_cache_images(), [], 0, 32
    for _ in range(struct.unpack_from('<I', data, 16)[0]):
        cmd, cmdsize = struct.unpack_from('<II', data, off)
        if cmd in macho.DYLIB_CMDS:
            ordinal += 1
            name_off, = struct.unpack_from('<I', data, off + 8)
            path = data[off + name_off:data.index(b'\0', off + name_off)].decode('utf-8', 'replace')
            if (cmd == macho.LC_LOAD_DYLIB and ordinal not in needed and path.startswith('/usr/lib/swift/')
                    and not ios16_exports(path) and images and path not in images):
                found.append(off)
        off += cmdsize
    return found


def sign(path, entitlements, signer='codesign'):
    with tempfile.NamedTemporaryFile(suffix='.plist', delete=False) as f:
        plistlib.dump(entitlements, f)
        ent_path = f.name
    try:
        if signer == 'ldid':
            r = subprocess.run(['ldid', '-S' + ent_path, '-Cadhoc', path],
                               capture_output=True, text=True)
        else:
            r = subprocess.run(['codesign', '-f', '-s', '-', '--entitlements', ent_path, path],
                               capture_output=True, text=True)
    finally:
        os.unlink(ent_path)
    return r.returncode, (r.stderr or '').strip()[:200]


def bundle_executable(bundle, rel_root=''):
    """Return the relative path of a bundle's main Mach-O, or None."""
    info_path = os.path.join(bundle, 'Info.plist')
    try:
        with open(info_path, 'rb') as f:
            info = plistlib.load(f)
        name = info.get('CFBundleExecutable')
    except Exception:
        name = None
    if name:
        candidate = os.path.join(bundle, name)
        if os.path.isfile(candidate):
            return os.path.relpath(candidate, rel_root)
    return None


def retarget_metallibs(dest):
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), 'modern'))
    import retarget_metallib
    for library in sorted(Path(dest).rglob('*.metallib')):
        if library.is_symlink() or not library.is_file():
            continue
        data, report = retarget_metallib.retarget_bytes(library.read_bytes())
        if data is None:
            continue
        library.write_bytes(data)
        print('%-60s %d shaders retargeted%s' % (os.path.relpath(library, dest)[-60:], len(report['converted']),
              ', %d left' % len(report['failed']) if report['failed'] else ''))


def resign_bundles(dest, entitlements_by_rel, results):
    """Refresh nested _CodeSignature/CodeResources and sign the outer bundle.

    Existing App Store CodeResources files seal the original binaries and
    become stale when a binary is rewritten. Sign nested frameworks/appexes
    bottom-up, then the app bundle itself, so codesign --verify --strict passes.
    """
    bundle_dirs = []
    for dp, dns, _fns in os.walk(dest):
        for dn in list(dns):
            if dn.endswith(('.framework', '.appex', '.xpc', '.app')):
                bundle_dirs.append(os.path.join(dp, dn))
    bundle_dirs = sorted(set(bundle_dirs), key=lambda p: p.count(os.sep), reverse=True)
    if dest.endswith('.app'):
        bundle_dirs.append(dest)
    errors = []
    signed = 0
    for bundle in bundle_dirs:
        exe = bundle_executable(bundle, dest)
        if not exe:
            continue
        ents = entitlements_by_rel.get(exe, {})
        with tempfile.NamedTemporaryFile(suffix='.plist', delete=False) as f:
            plistlib.dump(ents, f)
            ent_path = f.name
        try:
            r = subprocess.run(['codesign', '-f', '-s', '-', '--entitlements', ent_path, bundle],
                               capture_output=True, text=True)
        finally:
            os.unlink(ent_path)
        if r.returncode != 0:
            errors.append((os.path.relpath(bundle, dest), (r.stderr or '').strip()[:200]))
        else:
            signed += 1
    # Also verify the signed bundle tree when possible.
    verify = subprocess.run(['codesign', '--verify', '--strict', '--deep', dest],
                            capture_output=True, text=True)
    return dict(bundles_signed=signed, bundle_errors=errors,
                verify_rc=verify.returncode,
                verify_err=(verify.stderr or '').strip()[:400])


def widget_extensions(app):
    """Bundle directories (relative to app) of WidgetKit extensions, including app itself if it is one."""
    found = []
    for dp, _dns, fns in os.walk(app):
        if not dp.endswith('.appex') or 'Info.plist' not in fns:
            continue
        with open(os.path.join(dp, 'Info.plist'), 'rb') as fh:
            info = plistlib.load(fh)
        if info.get('NSExtension', {}).get('NSExtensionPointIdentifier') == 'com.apple.widgetkit-extension':
            found.append(os.path.relpath(dp, app))
    return found


def linked_libraries(path):
    """Install names a thin Mach-O loads, whatever its fixup format (empty if unreadable)."""
    try:
        with open(path, 'rb') as fh:
            data = fh.read()
        ncmds, = struct.unpack_from('<I', data, 16)
        cur, found = 32, []
        for _ in range(ncmds):
            cmd, size = struct.unpack_from('<II', data, cur)
            if cmd in (macho.LC_LOAD_DYLIB, 0x80000018, 0x8000001f, 0x80000023, 0x20):
                name, = struct.unpack_from('<I', data, cur + 8)
                found.append(data[cur + name:cur + size].split(b'\0')[0].decode())
            cur += size
        return found
    except (OSError, struct.error):
        return []


def embedded_closure(app, binary):
    """Binaries under app/Frameworks reached from binary through @rpath, as paths relative to Frameworks."""
    found, todo = [], [binary]
    while todo:
        for lib in linked_libraries(todo.pop()):
            rel = lib[len('@rpath/'):] if lib.startswith('@rpath/') else None
            path = os.path.join(app, 'Frameworks', rel) if rel else None
            if path and '.framework/' in rel and os.path.isfile(path) and rel not in found:
                found.append(rel)
                todo.append(path)
    return found


def bound_to_modern(binary, compat_path):
    """Whether a rewritten binary loads the ported family (directly or through the modern compat library)."""
    return any(lib == compat_path or lib.startswith('/usr/lib/encore27/') for lib in linked_libraries(binary))


def macho_files(root):
    for dp, _dns, fns in os.walk(root):
        for fn in fns:
            p = os.path.join(dp, fn)
            if os.path.islink(p):
                continue
            if macho.is_thin_arm64_macho(p):
                yield p


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('app')
    ap.add_argument('out')
    ap.add_argument('--missing', default=os.path.join(LOCAL, 'missing_strong_tbd.json'))
    ap.add_argument('--unavailable', default=None,
                    help='JSON list of system library leaves that iOS 16 does not ship')
    ap.add_argument('--overlay', default=None,
                    help='JSON mapping provider leaf -> symbols present in its iOS 16 Swift overlay')
    ap.add_argument('--catalog', default=os.path.join(ROOT, 'build', 'sdk', 'SDK16.tsv'),
                    help='provider-exact backport catalog generated by build_sdk_catalog.py')
    ap.add_argument('--forced', default=None,
                    help='optional symbol list whose exported entries are always redirected')
    # Required: the compat dylib is rebuilt often; a silent default picks a stale one.
    ap.add_argument('--compat', required=True,
                    help='install path of the compat dylib, e.g. /usr/lib/EncoreApps16.dylib')
    ap.add_argument('--compat-lib', default=os.path.join(ROOT, 'build', 'mobile', 'EncoreApps16.dylib'),
                    help='local compat dylib whose exports determine redirects')
    ap.add_argument('--implemented', default=None,
                    help='optional extra export list trusted in addition to the compat dylib exports')
    ap.add_argument('--executable-dylib', action='append', default=[],
                    help='also LC_LOAD_DYLIB this path from every executable, extensions included. Direct '
                         'dependencies load before any transitive ones, which fixes their load order')
    ap.add_argument('--extra-dylib', action='append', default=[],
                    help='extra dylib to load (repeatable)')
    ap.add_argument('--allow-encrypted', action='store_true',
                    help='rewrite encrypted binaries without decrypting first')
    ap.add_argument('--signer', choices=('codesign', 'ldid'), default='codesign')
    ap.add_argument('--no-sign', action='store_true')
    ap.add_argument('--report')
    ap.add_argument('--stand-in-any', action='store_true',
                    help='zero stand-ins for every call-only missing function (relinked Apple frameworks)')
    ap.add_argument('--map-dylib', action='append', default=[],
                    help='OLD=NEW: load a dependency from another path (EncoreModern ported frameworks)')
    args = ap.parse_args()
    dylib_map = dict(m.split('=', 1) for m in args.map_dylib)

    app = os.path.abspath(args.app)
    if not os.path.isdir(app):
        sys.exit('not a bundle directory: ' + app)
    if not os.path.isfile(args.compat_lib):
        sys.exit('missing compat library for exports: ' + args.compat_lib)
    catalog = load_catalog(args.catalog)
    missing = load_missing(args.missing)
    overlay_symbols = load_overlay_symbols(args.overlay)
    # The probe only sees what an already-rewritten app still imports, so also derive each
    # Swift overlay's symbols from the iOS 16 stubs: libswiftX.dylib minus the X framework.
    for tbd in sorted(os.listdir(IOS16_TBDS)) if os.path.isdir(IOS16_TBDS) else []:
        if tbd.startswith('libswift') and tbd.endswith('.dylib.tbd'):
            leaf = tbd[len('libswift'):-len('.dylib.tbd')]
            overlay = ios16_exports('/usr/lib/swift/libswift%s.dylib' % leaf)
            framework = ios16_exports('/System/Library/Frameworks/%s.framework/%s' % (leaf, leaf))
            extra = overlay - framework
            if extra:
                overlay_symbols.setdefault(leaf, set()).update(extra)
    unavailable_libs = frozenset(json.load(open(args.unavailable))) if args.unavailable else frozenset()
    exports = load_exports(args.compat_lib, args.implemented)
    forced = load_set(args.forced)
    # Names the compat library provides through LC_REEXPORT_DYLIB (iOS 16
    # Swift overlays); `nm` lists only its own exports.
    reexported = set()
    for path in reexported_libraries(args.compat_lib):
        reexported |= ios16_exports(path)
    reexport_overlays = {leaf for leaf in
                         (overlay_leaf_for_library(p) for p in reexported_libraries(args.compat_lib))
                         if leaf}

    dest = os.path.join(os.path.abspath(args.out), os.path.basename(app))
    if os.path.exists(dest):
        shutil.rmtree(dest)
    shutil.copytree(app, dest, symlinks=True)

    # WidgetKit is not ported: it drives a widget with iOS 16's SwiftUI, so an extension bound to the ported one
    # aborts resolving its WidgetBundle. In a modern rewrite those extensions take the iOS 16 compat path instead.
    widgets = widget_extensions(app) if any(k.endswith('/SwiftUI') for k in dylib_map) else []
    if widgets:
        widget_lib = os.path.join(ROOT, 'build', 'mobile', 'EncoreApps16.dylib')
        widget_exports = load_exports(widget_lib)
        widget_reexported = set()
        for path in reexported_libraries(widget_lib):
            widget_reexported |= ios16_exports(path)
        widget_overlays = {leaf for leaf in
                           (overlay_leaf_for_library(p) for p in reexported_libraries(widget_lib)) if leaf}
        widget_catalog = load_catalog(os.path.join(ROOT, 'build', 'sdk', 'SDK16.tsv'))
        widget_forced = load_set(os.path.join(ROOT, 'shims', 'mobile', 'forced.txt'))

    results = []
    entitlements_by_rel = {}
    for src in macho_files(app):
        rel = os.path.relpath(src, app)
        dst = os.path.join(dest, rel)
        try:
            # Root-level Mach-O = the main executable; extra dylibs go only there.
            extra = list(args.extra_dylib) if '/' not in rel else []
            with open(src, 'rb') as fh:
                if struct.unpack_from('<I', fh.read(16), 12)[0] == 2:   # MH_EXECUTE
                    extra += args.executable_dylib
            ents = macho.read_entitlements(src)
            entitlements_by_rel[rel] = ents
            if any(rel.startswith(w + os.sep) or w == '.' for w in widgets):
                rep = rewrite_macho(src, dst, widget_catalog, missing, widget_exports, widget_forced,
                                    '/usr/lib/EncoreApps16.dylib', [], args.allow_encrypted,
                                    overlay_symbols, widget_overlays, widget_reexported, unavailable_libs,
                                    {}, False, widget=True)
            else:
                rep = rewrite_macho(src, dst, catalog, missing, exports, forced,
                                    args.compat, extra, args.allow_encrypted,
                                    overlay_symbols, reexport_overlays, reexported, unavailable_libs,
                                    dylib_map, args.stand_in_any,
                                    widget=any(rel.startswith(w + os.sep) or w == '.' for w in widget_extensions(app)))
            if not args.no_sign:
                rc, err = sign(dst, ents, args.signer)
                rep.update(codesign=rc, codesign_err=err)
        except ValueError as e:
            # Not a chained-fixup binary, or no room to add the load command.
            rep = {'file': rel, 'skipped': str(e)}
        results.append(rep)
        status = rep.get('skipped') or ('sign rc=%s' % rep.get('codesign', 0))
        print('%-60s redirected=%-5s weak=%-4s weak_desc=%-4s %s'
              % (rel[:60], rep.get('redirected', '-'), rep.get('weak_missing', '-'),
                 rep.get('weak_desc', '-'), status))

    # A widget on the iOS 16 path cannot take views from an app framework bound to the ported family. Give it
    # iOS 16 copies of those frameworks: its search path lists its own Frameworks folder first.
    for widget in widgets:
        if widget == '.':
            continue
        with open(os.path.join(app, widget, 'Info.plist'), 'rb') as fh:
            executable = plistlib.load(fh).get('CFBundleExecutable')
        for rel in embedded_closure(app, os.path.join(app, widget, executable)):
            framework = rel.split('.framework/')[0] + '.framework'
            copy = os.path.join(dest, widget, 'Frameworks', framework)
            if os.path.exists(os.path.join(app, widget, 'Frameworks', framework)) or \
                    not bound_to_modern(os.path.join(dest, 'Frameworks', rel), args.compat):
                continue
            shutil.copytree(os.path.join(app, 'Frameworks', framework), copy, symlinks=True)
            src, dst = os.path.join(app, 'Frameworks', rel), os.path.join(dest, widget, 'Frameworks', rel)
            ents = macho.read_entitlements(src)
            entitlements_by_rel[os.path.relpath(dst, dest)] = ents
            try:
                rep = rewrite_macho(src, dst, widget_catalog, missing, widget_exports, widget_forced,
                                    '/usr/lib/EncoreApps16.dylib', [], args.allow_encrypted,
                                    overlay_symbols, widget_overlays, widget_reexported, unavailable_libs,
                                    {}, False, widget=True)
            except ValueError as e:
                # No chained fixups to redirect: the original already links iOS 16's SwiftUI, so copy it as it is.
                shutil.copy2(src, dst)
                rep = {'file': os.path.relpath(dst, dest), 'kept': str(e)}
            if not args.no_sign:
                rc, err = sign(dst, ents, args.signer)
                rep.update(codesign=rc, codesign_err=err)
            results.append(rep)
            print('%-60s iOS 16 copy for the widget' % os.path.relpath(dst, dest)[-60:])

    # iOS 16 compiles Metal Shading Language up to 3.0: rewrite newer shader libraries so it accepts them. Done before
    # the bundles are sealed. A function the converter cannot handle stays as it was (shims/mobile/MetalVersions.m).
    retarget_metallibs(dest)

    bundle_report = None
    if not args.no_sign and args.signer == 'codesign':
        bundle_report = resign_bundles(dest, entitlements_by_rel, results)
        if bundle_report['bundle_errors'] or bundle_report['verify_rc'] != 0:
            print('bundle signing problems:', bundle_report)
        else:
            print('bundle signature valid (%d bundles signed)'
                  % bundle_report['bundles_signed'])

    if args.report:
        report = {'files': results, 'bundles': bundle_report}
        with open(args.report, 'w') as f:
            json.dump(report, f, indent=1)
    failed = [r for r in results if r.get('codesign', 0) not in (0, None)]
    if bundle_report and (bundle_report['bundle_errors'] or bundle_report['verify_rc'] != 0):
        failed.append({'bundle': bundle_report})
    print('rewritten to %s: %d files, %d sign failures'
          % (dest, len(results) - sum(1 for r in results if 'skipped' in r), len(failed)))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
