#!/usr/bin/env python3
"""Fills layout/ for the Theos build: everything of the package that is not compiled by the Makefile, which runs this first.

  theos.py <roothide|rootless>

The compatibility libraries cannot be built from this repository alone, so they are the ones of the author's 0.4.6 package, unpacked
at PACKAGE. For iOS 16 Encore16.dylib is added (ios16/). For iOS 17 there is a second set of them, made here: usr/lib/encore-lite/ios17.
"""
import hashlib
import plistlib
import shutil
import struct
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
PACKAGE = Path('/Volumes/Data_Macintosh/iOS-developer/encore-lite/0.4.6/root')
LAYOUT = ROOT / 'layout'
TWEAKS = 'Library/MobileSubstrate/DynamicLibraries/'
LC_REEXPORT_DYLIB = 0x8000001f
APPS16 = 'c312b62461fdd509ee6e95e82b345681689a2cb81253f21bf5928922fe4b464a'          # EncoreApps16.dylib of 0.4.6
# Its initializers that must not run on iOS 17:
SKIPPED = (
    '__ZN12_GLOBAL__N_126installGenericMetadataHookEv',     # parameter packs: iOS 17's Swift has them, and laid out its own way
    '__ZN12_GLOBAL__N_122installConformanceHookEv',         # the same for conformances of packs
    '__ZL25encore_index_conformancesv',                     # only serves the one before
    '__ZN12_GLOBAL__N_17installEv',                         # names for classes that iOS 16's Swift cannot name
    'DiffableUpdates:_install',                             # iOS 17 allows batch updates next to a diffable data source
    'EmptyStates:_install',                                 # UIContentUnavailableConfiguration is iOS 17's own
    'RenderingAttributes:_install',                         # on iOS 17 TextRedraw.m of Encore17.dylib does this
    '_EncoreInstallSymbolTransforms',                       # iOS 17 places custom symbols right by itself
)
# What it gets wrong and Encore16.dylib and Encore17.dylib have right (Iterators.swift), each with its async function pointer:
PASSED_ON = ('_$sScs8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF', '_$sScg8IteratorV4next9isolationxSgScA_pSgYi_tYaq_YKF')
# popoverTip(any Tip?, ...) of iOS 18, with arrowEdge an Edge or an Edge?: what EncoreApps16 has and what ios17/Tips.swift does instead.
# Each is a function and the descriptor of its opaque result type.
TIPS = [('_$s7SwiftUI4ViewP6TipKitE07popoverD0_9arrowEdge6actionQrAD0D0_pSg_AA0H0%syAD4TipsO6ActionVctF%s' % (edge, end),
         '_$s7SwiftUI4ViewP8Encore17E16encorePopoverTip_9arrowEdge6actionQr0G3Kit0G0_pSg_AA0I0%syAH4TipsO6ActionVctF%s' % (edge, end))
        for edge in ('O', 'OSg') for end in ('', 'QOMQ')]


def fail(message):
    sys.exit('theos.py: ' + message)


def run(*args):
    done = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if done.returncode:
        fail('%s failed\n%s' % (args[0], done.stderr))
    return done.stdout


def commands(d):
    at = 32
    for _ in range(struct.unpack_from('<I', d, 16)[0]):
        command, size = struct.unpack_from('<II', d, at)
        yield command, size, at
        at += size


def sections(d):
    for command, _, at in commands(d):
        if command == 0x19:
            for s in range(at + 72, at + 72 + 80 * struct.unpack_from('<I', d, at + 64)[0], 80):
                yield d[s:s + 16].rstrip(b'\0').decode(), *struct.unpack_from('<QQI', d, s + 32)     # name, address, size, offset


def add_load(d, name, command):
    raw = name.encode() + b'\0'
    size, used = (24 + len(raw) + 7) & ~7, struct.unpack_from('<I', d, 20)[0]
    end = 32 + used
    if end + size > min(offset for _, _, length, offset in sections(d) if offset and length) or any(d[end:end + size]):
        fail('no room for a load command')
    d[end:end + size] = (struct.pack('<IIIIII', command, size, 24, 2, 0, 0) + raw).ljust(size, b'\0')
    struct.pack_into('<II', d, 16, struct.unpack_from('<I', d, 16)[0] + 1, used + size)


def uleb(d, at):
    value = shift = 0
    while True:
        value |= (d[at] & 0x7f) << shift
        shift, at = shift + 7, at + 1
        if not d[at - 1] & 0x80:
            return value, at


def pass_on(d, name, library):
    """Make the export `name` one that dyld looks up in the library of that number, under the same name."""
    root = next(struct.unpack_from('<I', d, at + 40)[0] for command, _, at in commands(d) if command & 0x7fffffff == 0x22)
    node, rest = root, name.encode()
    while rest:
        size, at = uleb(d, node)
        at += size
        for _ in range(d[at]):
            end = d.index(0, at + 1)
            edge = bytes(d[at + 1:end])
            child, after = uleb(d, end + 1)
            if rest.startswith(edge):
                node, rest = root + child, rest[len(edge):]
                break
            at = after - 1
        else:
            fail('%s is not exported' % name)
    size, at = uleb(d, node)
    if size < 3 or d[at] or library > 127:                  # flags 0, then the address
        fail('the export %s is not as expected' % name)
    d[at:at + size] = bytes((8, library, 0)).ljust(size, b'\0')              # EXPORT_SYMBOL_FLAGS_REEXPORT


def pass_on_iterators(d):
    library = sum(command & 0x7fffffff in (0xc, 0x18, 0x1f, 0x20, 0x23) for command, _, _ in commands(d))     # the last one
    for name in PASSED_ON:
        pass_on(d, name, library)
        pass_on(d, name + 'Tu', library)


def skip(d, address, names):
    """Initializers are a list of addresses. Those to skip get that of a function that only returns."""
    text = next(s for s in sections(d) if s[0] == '__text')
    returns = address['_nothing']
    if d[returns - text[1] + text[3]:][:4] != bytes.fromhex('c0035fd6'):
        fail('_nothing is not as expected')
    _, _, size, start = next(s for s in sections(d) if s[0] == '__init_offsets')
    initializers = list(struct.unpack_from('<%dI' % (size // 4), d, start))
    for name in names:
        initializers[initializers.index(address[name])] = returns
    struct.pack_into('<%dI' % len(initializers), d, start, *initializers)


def long_compositions(d, address):
    """enc_existential() of shims/runtime/compat.c takes Objective-C protocols for what they are only in types of up to 16 protocols.
    Strava has one of 37, which then gets room for more witness tables than its code left. Let it be up to 1000, as in the source."""
    text = next(s for s in sections(d) if s[0] == '__text')
    start = address['_enc_existential'] - text[1] + text[3]
    for at, old, count in ((0x30, 0xf1004508, 1001),            # subs x8, x8, #17 (then b.lo)
                           (0x9c, 0xf1004108, 1000)):           # subs x8, x8, #16 (then b.hi)
        if struct.unpack_from('<I', d, start + at)[0] != old:
            fail('enc_existential is not as expected')
        struct.pack_into('<I', d, start + at, 0xf1000108 | count << 10)


def for_ios16(path):
    """What places custom symbols is Encore16.dylib's, which knows the SFSymbols tweak (shims/mobile/SymbolTransforms.m)."""
    if hashlib.sha256(path.read_bytes()).hexdigest() != APPS16:
        fail('%s is not that of version 0.4.6' % path.name)
    d = bytearray(path.read_bytes())
    address = {line.split()[-1]: int(line[:16], 16) for line in run('nm', path).splitlines() if line[0] != ' '}
    skip(d, address, ['_EncoreInstallSymbolTransforms'])
    long_compositions(d, address)
    add_load(d, '@loader_path/Encore16.dylib', LC_REEXPORT_DYLIB)
    pass_on_iterators(d)
    path.write_bytes(d)
    run('ldid', '-S', '-Cadhoc', path)


def for_ios17(path):
    """Change EncoreApps16.dylib so that it leaves alone what iOS 17 can do itself."""
    if hashlib.sha256(path.read_bytes()).hexdigest() != APPS16:
        fail('%s is not that of version 0.4.6' % path.name)
    d = bytearray(path.read_bytes())
    symbols = [(int(line[:16], 16), line.split()[-1]) for line in run('nm', path).splitlines() if line[0] != ' ']
    address = {}
    for value, name in symbols:
        address.setdefault(name, value)
    # Several initializers are called _install. The files are told apart by the functions beside them.
    ordered = sorted(symbols)
    for file, names in (('EmptyStates', ('_install', '_update', '_nothing')), ('DiffableUpdates', ('_install', '_performBatchUpdates')),
                        ('RenderingAttributes', ('_install', '_add', '_removeOne'))):
        found = [ordered[i][0] for i in range(len(ordered)) if tuple(name for _, name in ordered[i:i + len(names)]) == names]
        if len(found) != 1:
            fail('_install of %s is not as expected' % file)
        address[file + ':_install'] = found[0]
    text = next(s for s in sections(d) if s[0] == '__text')
    offset = lambda value: value - text[1] + text[3]
    skip(d, address, SKIPPED)
    long_compositions(d, address)
    # Type names: ask iOS first, as its Swift knows packs. enc_hook_type_by_name() asks encore_resolve_type_name() before and after
    # it does; the first call becomes `mov w0, #0` (not resolved).
    hook, resolve = address['_enc_hook_type_by_name'], address['_encore_resolve_type_name']
    calls = [at for at in range(hook, hook + 0x120, 4)
             if struct.unpack_from('<I', d, offset(at))[0] == 0x94000000 | (resolve - at) // 4 & 0x3ffffff]
    if len(calls) != 2 or d[offset(calls[0]) - 8:offset(calls[0]) - 4] != struct.pack('<I', 0x52800005):       # mov w5, #0
        fail('enc_hook_type_by_name is not as expected')
    struct.pack_into('<I', d, offset(calls[0]), 0x52800000)
    # Shaders: encore_shader_error() refuses those of a Metal language after 3.0, the newest of iOS 16. iOS 17 has 3.1, and its Core
    # Image makes all kernels in that: refused, every picture it renders is black. Let 3.1 through, in both places it compares.
    shader = offset(address['_encore_shader_error'])
    for at, old, new in ((0x15c, 0x7a400b24, 0x7a410b24),       # ccmp w25, #0, #4, eq   -> ccmp w25, #1, #4, eq
                         (0x160, 0x54fffea0, 0x54fffea9),       # b.eq (allowed)         -> b.ls
                         (0x264, 0x72003edf, 0x710006df),       # tst w22, #0xffff       -> cmp w22, #1
                         (0x268, 0x7a431aa0, 0x7a438aa0)):      # ccmp w21, #3, #0, ne   -> ccmp w21, #3, #0, hi
        if struct.unpack_from('<I', d, shader + at)[0] != old:
            fail('encore_shader_error is not as expected')
        struct.pack_into('<I', d, shader + at, new)
    # Shaders in memory: 0.4.6 rewrites those after Metal 3.0 as 3.0 (newLibraryWithData: in shims/mobile/MetalVersions.m), which
    # would rewrite the 3.1 that iOS 17 runs as it is. The call of the converter becomes `mov x0, #0` (nothing to change).
    block, convert = address['___encore_guard_libraries_block_invoke'], address['_encore_retarget_shaders']
    calls = [at for at in range(block, block + 0x100, 4)
             if struct.unpack_from('<I', d, offset(at))[0] == 0x94000000 | (convert - at) // 4 & 0x3ffffff]
    if len(calls) != 1:
        fail('newLibraryWithData is not as expected')
    struct.pack_into('<I', d, offset(calls[0]), 0xd2800000)
    # Encore17.m changes a pointer in __got that leads to a stand-in: a rebase, the target in the low 36 bits.
    stand_in = address['_$s7ENCOREU4ViewPAAE19highPriorityGesture_9includingQrqd___AA0F4MaskVtAA0F0Rd__lFQOMQ']
    _, got, size, start = next(s for s in sections(d) if s[0] == '__got')
    slots = [got + 8 * i for i, raw in enumerate(struct.unpack_from('<%dQ' % (size // 8), d, start))
             if not raw >> 63 and raw & 0xfffffffff == stand_in]
    if len(slots) != 1:
        fail('the type of highPriorityGesture is not as expected')
    add_load(d, '@loader_path/Encore17.dylib', LC_REEXPORT_DYLIB)
    pass_on_iterators(d)
    path.write_bytes(d)
    run('ldid', '-S', '-Cadhoc', path)
    return '-DGESTURE_SLOT=%#x' % slots[0], '-DGESTURE_TYPE=%#x' % stand_in


def companion(out, objc, swift, modules, *options, link=()):
    """Compile a library that EncoreApps16.dylib re-exports: Objective-C and Swift files, and Swift files that are a module each."""
    compiled = [out.with_name(file.stem + '.o') for file in objc]
    for file, to in zip(objc, compiled):
        run('xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios16.0', '-c', '-O2', '-Wall', '-Werror', '-fobjc-arc',
            *(['-std=c++17'] if file.suffix == '.mm' else []), *options, file, '-o', to)
    for file in modules:
        compiled.append(out.with_name(file.stem + '.o'))
        run('xcrun', '--sdk', 'iphoneos', 'swiftc', '-target', 'arm64-apple-ios16.0', '-emit-object', '-O', '-parse-as-library',
            '-enable-library-evolution', '-runtime-compatibility-version', 'none', '-module-name', file.stem, file, '-o', compiled[-1])
    run('xcrun', '--sdk', 'iphoneos', 'swiftc', '-target', 'arm64-apple-ios16.0', '-emit-library', '-O', '-parse-as-library', '-module-name',
        out.stem, '-runtime-compatibility-version', 'none', *swift, *compiled, '-lc++', '-framework', 'Foundation',
        '-framework', 'CoreFoundation', '-framework', 'UIKit', '-framework', 'CoreGraphics', '-Xlinker', '-install_name', '-Xlinker',
        '@loader_path/' + out.name, *(a for option in link for a in ('-Xlinker', option)), '-o', out)
    for file in compiled:
        file.unlink()
    run('strip', '-x', out)
    run('ldid', '-S', '-Cadhoc', out)


def libraries():
    folder = LAYOUT / 'usr/lib/encore-lite'
    shutil.copytree(PACKAGE / 'usr/lib/encore-lite', folder)
    shutil.copytree(PACKAGE / 'usr/lib/encore-lite', folder / 'ios17')
    for_ios16(folder / 'EncoreApps16.dylib')
    places = for_ios17(folder / 'ios17/EncoreApps16.dylib')
    source = HERE / 'ios16'
    companion(folder / 'Encore16.dylib', [source / 'Touches.mm', source / 'Pictures.mm', HERE / 'CodePages.m',
                                           ROOT / 'shims/mobile/SymbolTransforms.m'],
              [HERE / 'Iterators.swift', HERE / 'TabChoice.swift', source / 'Replacements.swift'],
              [HERE / 'LockedCameraCapture.swift', source / 'DockKit.swift', source / 'WorkoutKit.swift'])
    # Under a name starting with _$E the patcher prefers a function to the one EncoreApps16 has.
    preferred = {'_$E' + name[3:]: own for name, own in TIPS}
    encore17 = folder / 'ios17/Encore17.dylib'
    companion(encore17, [HERE / 'ios17/Encore17.m', HERE / 'CodePages.m', HERE / 'TextRedraw.m'],
              [HERE / 'Iterators.swift', HERE / 'TabChoice.swift', HERE / 'ios17/Storefront.swift', HERE / 'ios17/Tips.swift'],
              [HERE / 'LockedCameraCapture.swift'], *places, link=[a for name, own in preferred.items() for a in ('-alias', own, name)])
    exported = {line.split()[-1] for line in run('nm', '-gU', encore17).splitlines()}
    imported = run('nm', '-u', encore17)
    if not exported >= preferred.keys() or 'popoverD0_9arrowEdge6actionQrqd___' not in imported:
        fail('popoverTip of ios17/Tips.swift is not as expected')


def jobs(root, system, state):
    """As in build.py. encore-patch also starts when the control app asks for something (tweak/app)."""
    def job(label, program, **more):
        path = LAYOUT / ('Library/LaunchDaemons/%s.plist' % label)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps(dict(Label=label, ProgramArguments=program, RunAtLoad=True, UserName='root', **more)))
    job('dev.encore.widget-memory', [root + '/usr/libexec/encore-lite/widget-memory'], KeepAlive=True)
    job('dev.encore.patch', [root + '/usr/bin/encore-patch', 'auto'], WatchPaths=[system + '/var/containers/Bundle/Application', system + '/private/var/tmp/encore-choices'],
        StartInterval=1800, ProcessType='Interactive', EnablePressuredExit=False, StandardOutPath=root + '/var/log/encore-patch.log',
        StandardErrorPath=root + '/var/log/encore-patch.log', EnvironmentVariables={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'})


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ('roothide', 'rootless'):
        fail('for roothide or rootless')
    root, system, state = ('', '/rootfs', '/var/lib/encore-lite') if sys.argv[1] == 'roothide' else ('/var/jb', '', '/var/root/Library/encore-lite')
    if not PACKAGE.exists():
        fail('not found: %s' % PACKAGE)
    shutil.rmtree(LAYOUT, ignore_errors=True)
    LAYOUT.mkdir()
    libraries()
    for name in ('usr/share/encore-lite', 'usr/share/doc/encore-lite'):
        shutil.copytree(PACKAGE / name, LAYOUT / name)
    for name in ('usr/libexec/encore-lite/widget-memory', TWEAKS + 'EncoreUIKit16.dylib', TWEAKS + 'EncoreUIKit16.plist'):
        (LAYOUT / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(PACKAGE / name, LAYOUT / name)
    jobs(root, system, state)
    (LAYOUT / 'DEBIAN').mkdir()
    for name in ('preinst', 'postinst', 'prerm', 'postrm'):
        script = LAYOUT / 'DEBIAN' / name
        script.write_text((HERE / 'package' / name).read_text().replace('@ROOT@', root).replace('@STATE@', state))
        script.chmod(0o755)


if __name__ == '__main__':
    main()
