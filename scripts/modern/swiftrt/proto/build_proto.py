#!/usr/bin/env python3
"""Build the prototype back-deployment dylib for arm64-apple-ios16.0.

  build/modern/swiftrt/proto/libEncoreSwiftRT.dylib

Stages (see docs/modern/swift-runtime.md):
  B  Swift sources compiled with -module-abi-name Swift  (RangeSet, DiscontiguousSlice, InlineArray decl, ...)
  B  swift-6.4.2 BytecodeLayouts.cpp compiled unmodified (swift_cvw_*)
  C  hand-written C (runtime.c) and force-load markers
The exported-symbol list is exactly the missing-symbol set (collect_missing.py) intersected with what was built,
so nothing else leaks out of the dylib.  Host toolchain only (macOS SDK + target patching, as build_mobile.py).
"""
import json, os, subprocess, sys, shutil
from pathlib import Path
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'scripts'))
from apple_platform import target_platform  # noqa: E402

BUILD = ROOT / 'build/modern/swiftrt'
SRC = BUILD / 'swift-6.4.2'
OUT = BUILD / 'proto'
OUT.mkdir(parents=True, exist_ok=True)
CORE = SRC / 'stdlib/public/core'

# Symbols imported by the relinked iOS 27 images (found with scripts/modern/compat_gaps.py) that are not in
# missing.json (which only covers SwiftUI/SwiftUICore/AttributeGraph and the rewritten apps).
EXTRA_EXPORTS = {
    '__swift_class_isSubclass',
    '__swift_instantiateCheckedGenericMetadata',
    # SwiftData and ReflectionInternal use these Swift layout witnesses.
    '_swift_cvw_initWithTake',
    '_swift_cvw_enumFn_getEnumTag',
    '_swift_cvw_multiPayloadEnumGeneric_getEnumTag',
    '_swift_cvw_multiPayloadEnumGeneric_destructiveInjectEnumTag',
    '_swift_cvw_initStructMetadataWithLayoutString',
    '_swift_cvw_initEnumMetadataMultiPayloadWithLayoutString',
    '_swift_task_deinitOnExecutor',
    # Swift 6.2 stdlib members on types owned by iOS 16's libswiftCore (UTF8SpanStdlib.swift)
    '_$sSS7copyingSSs8UTF8SpanV_tcfC',
    '_$sSS9_validate_2asSSSgSRy8CodeUnitQzG_xmts16_UnicodeEncodingRzlFZ',
    '_$ss7UnicodeO20_CharacterRecognizerV2eeoiySbAD_ADtFZ',
    # OutputSpan: declaration only (descriptor + metadata accessor)
    '_$ss10OutputSpanVMa',
    '_$ss10OutputSpanVMn',
    # packs.cpp: variadic generics on the iOS 16 runtime
    '_swift_allocateMetadataPack',
    '_swift_allocateWitnessTablePack',
    '_swift_cvw_allocateGenericValueMetadataWithLayoutString',
}

# Public surface of the UTF8Span port (UTF8SpanDecl.swift + Apple's iterators): every `Swift.UTF8Span...` symbol the
# object defines except the stored-property accessors and the internal flag constants.
UTF8SPAN_INTERNAL = ('18_unsafeBaseAddress', '14_countAndFlags', '9_asciiBit', '7_nfcBit', '10_countMask', '10_flagsMask')

def is_utf8span_public(sym):
    return sym.startswith('_$ss8UTF8SpanV') and not any(x in sym for x in UTF8SPAN_INTERNAL)

def run(*a, **k):
    print('+', ' '.join(map(str, a))[:200], flush=True)
    return subprocess.run([str(x) for x in a], check=True, **k)

def build():
    if not CORE.exists():
        run('bash', HERE.parent / 'fetch_sources.sh')
    sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()
    # Apple's sources, with the one local patch that keeps the dylib's imports inside iOS 16's libswiftCore:
    # `enumerated().reversed()` needs EnumeratedSequence: BidirectionalCollection (Swift 6.2, not on iOS 16).
    patched = OUT / 'src'
    patched.mkdir(exist_ok=True)
    swift_files = []
    for name in ('RangeSet.swift', 'RangeSetRanges.swift', 'DiscontiguousSlice.swift'):
        text = (CORE / name).read_text()
        text = text.replace('subranges.ranges.enumerated().reversed()', 'Array(subranges.ranges.enumerated()).reversed()')
        (patched / name).write_text(text)
        swift_files.append(patched / name)
    # UTF8Span iterators and scalar/character helpers: Apple's files, unmodified. The rest of UTF8Span
    # (UTF8SpanDecl.swift, UTF8SpanHelpers.swift, UTF8SpanStdlib.swift) is local, see the headers of those files.
    for name in ('UTF8SpanIterators.swift', 'UTF8SpanFundamentals.swift'):
        swift_files.append(CORE / name)
    swift_files += sorted(HERE.glob('*.swift'))
    swift_o = OUT / 'swift.o'
    avail = []
    for v in ('6.0', '6.1', '6.2', '6.3', '6.4'):
        avail += ['-Xfrontend', '-define-availability', '-Xfrontend', f'SwiftStdlib {v}:macOS 13.0, iOS 16.0']
    run('xcrun', 'swiftc', '-target', 'arm64-apple-macosx27.0', '-target-cpu', 'apple-a11', '-sdk', sdk,
        '-parse-as-library', '-module-name', 'EncoreSwiftRT', '-module-abi-name', 'Swift',
        '-O', '-wmo', '-enable-library-evolution', '-enable-builtin-module', '-no-stdlib-rpath',
        '-enable-experimental-feature', 'AddressableTypes', '-enable-experimental-feature', 'LifetimeDependence',
        *avail,
        '-emit-object', *swift_files, '-o', swift_o)

    # Apple's Observation module (Observations, ObservationTracking.changed, ...) compiled as itself.
    obs_src = sorted((SRC / 'stdlib/public/Observation/Sources/Observation').glob('*.swift'))
    obs_o, tls_o = OUT / 'observation.o', OUT / 'observation_tls.o'
    # Deployment target 13.0 (iOS 16 equivalent) so that @backDeployed SDK functions are emitted inline instead of
    # imported; availability diagnostics for 6.x API are disabled because Apple's sources use SwiftStdlib macros.
    run('xcrun', 'swiftc', '-target', 'arm64-apple-macosx13.0', '-target-cpu', 'apple-a11', '-sdk', sdk,
        '-Xfrontend', '-disable-availability-checking',
        '-parse-as-library', '-module-name', 'Observation', '-O', '-wmo', '-enable-library-evolution',
        '-emit-object', *obs_src, '-o', obs_o)
    run('clang', '-target', 'arm64-apple-macosx14.0', '-mcpu=apple-a11', '-O2', '-isysroot', sdk, '-c',
        HERE / 'observation_tls.c', '-o', tls_o)

    c_o = OUT / 'runtime.o'
    run('clang', '-target', 'arm64-apple-macosx14.0', '-mcpu=apple-a11', '-O2', '-isysroot', sdk, '-c',
        HERE / 'runtime.c', '-o', c_o)

    # The 6.4.2 headers declare swift_retain/swift_release preserve_most. iOS 16's libswiftCore implements them with the
    # standard convention, so callers built that way keep live values in clobbered registers (swift_cvw_destroy
    # lost its field offset after any release that did work).
    config = SRC / 'include/swift/Runtime/Config.h'
    text = config.read_text()
    upstream = '#define SWIFT_REFCOUNT_CC SWIFT_CC_PreserveMost\n#define SWIFT_REFCOUNT_CC_PRESERVEMOST 1\n'
    if upstream in text:
        config.write_text(text.replace(upstream, '#define SWIFT_REFCOUNT_CC\n'))
    elif '#define SWIFT_REFCOUNT_CC SWIFT_CC_PreserveMost' in text:
        raise SystemExit('unexpected Config.h: cannot select the standard refcount convention')
    inc = ['-I', HERE / 'gen', '-I', SRC / 'include', '-I', SRC / 'stdlib/public/SwiftShims',
           '-I', SRC / 'stdlib/public/runtime', '-I', SRC / 'stdlib/include']
    defs = ['-DSWIFT_RUNTIME_STDLIB_INTERNAL', '-DSWIFT_TARGET_LIBRARY_NAME=swiftRuntimeCore',
            '-D__SWIFT_CURRENT_DYLIB=swiftCore']
    cxx = ['clang++', '-std=c++17', '-O2', '-fno-exceptions', '-fno-rtti', '-target', 'arm64-apple-macosx14.0',
           '-mcpu=apple-a11', '-isysroot', sdk, *inc, *defs, '-fvisibility=hidden', '-c']
    bl_o, cvw_o, packs_o = OUT / 'bytecode_layouts.o', OUT / 'cvw.o', OUT / 'packs.o'
    run(*cxx, SRC / 'stdlib/public/runtime/BytecodeLayouts.cpp', '-o', bl_o)
    run(*cxx, '-DNDEBUG', HERE / 'cvw.cpp', '-o', cvw_o)
    run(*cxx, '-DNDEBUG', HERE / 'packs.cpp', '-o', packs_o)

    reflection_o = OUT / 'reflection.o'
    run(*cxx, '-DNDEBUG', HERE / 'reflection.cpp', '-o', reflection_o)

    # lookup.cpp: type names iOS 16 cannot decode, with a private copy of the 6.4.2 demangler in its own inline
    # namespace. `ld -r` leaves encore_resolve_type_name and encore_opaque_argument as the only global symbols.
    demangling = SRC / 'lib/Demangling'
    support = SRC / 'stdlib/public/LLVMSupport'
    headers = ['include/swift/AST/LayoutConstraintKind.h', 'include/swift/AST/RequirementKind.h']   # TypeDecoder.h
    if not demangling.exists() or not support.exists() or not all((SRC / h).exists() for h in headers):
        run('git', '-C', SRC, 'sparse-checkout', 'add', '/lib/Demangling/', '/stdlib/public/LLVMSupport/',
            *['/' + h for h in headers])
    private = ['-DSWIFT_INLINE_NAMESPACE=__encore', '-DNDEBUG', '-fvisibility-inlines-hidden']
    parts = []
    for source in [HERE / 'lookup.cpp', HERE / 'conformances.cpp', support / 'SmallVector.cpp', support / 'ErrorHandling.cpp'] + [demangling / (n + '.cpp') for n in (
            'Demangler', 'ManglingUtils', 'Punycode', 'Remangler', 'OldRemangler', 'NodeDumper', 'NodePrinter',
            'DemanglingErrorHandling', 'CrashReporter')]:
        obj = OUT / ('lookup_' + source.stem + '.part')
        run(*cxx, *private, source, '-o', obj)
        parts.append(obj)
    lookup_o = OUT / 'lookup.o'
    run('ld', '-r', '-arch', 'arm64', '-exported_symbol', '_encore_resolve_type_name', '-exported_symbol', '_encore_opaque_argument', *parts, '-o', lookup_o)

    miss = json.load(open(BUILD / 'missing.json'))
    wanted = {s for lib in miss.values() for s in lib['missing']} | EXTRA_EXPORTS
    markers = sorted(s for s in wanted if s.startswith('__swift_FORCE_LOAD_'))
    asm = OUT / 'markers.s'
    asm.write_text('.data\n.p2align 3\n' + ''.join(f'.globl {m}\n{m}:\n    .quad 0\n' for m in markers))
    mk_o = OUT / 'markers.o'
    run('clang', '-target', 'arm64-apple-macosx14.0', '-c', asm, '-o', mk_o)

    objs = [swift_o, obs_o, tls_o, c_o, bl_o, cvw_o, packs_o, reflection_o, lookup_o, mk_o]
    have = set()
    for o in objs:
        have |= set(subprocess.check_output(['nm', '-gjU', o], text=True).split())
    exports = sorted((wanted & have) | {h for h in have if is_utf8span_public(h)})
    # Everything else the objects export (helpers such as Collection._partitioningIndex, BytecodeLayouts internals) must
    # be hidden when the objects are folded into EncoreApps16.dylib: -Wl,-unexported_symbols_list,private-symbols.txt
    (OUT / 'private-symbols.txt').write_text('\n'.join(sorted(have - set(exports))) + '\n')
    (OUT / 'exported-symbols.txt').write_text('\n'.join(exports) + '\n')
    dylib = OUT / 'libEncoreSwiftRT.dylib'
    run('clang', '-target', 'arm64-apple-macosx14.0', '-isysroot', sdk, '-dynamiclib',
        '-install_name', '/usr/lib/EncoreSwiftRT.dylib', '-Wl,-not_for_dyld_shared_cache',
        '-Wl,-exported_symbols_list,' + str(OUT / 'exported-symbols.txt'), '-Wl,-dead_strip',
        '-Wl,-undefined,dynamic_lookup', *objs,
        '-L', sdk / 'usr/lib/swift' if False else sdk + '/usr/lib/swift', '-lswiftCore', '-lswift_Concurrency',
        '-lc++', '-o', dylib)
    target_platform(dylib, device=True)
    run('codesign', '-f', '-s', '-', dylib)
    return dylib, wanted

if __name__ == '__main__':
    d, wanted = build()
    print('built', d)
