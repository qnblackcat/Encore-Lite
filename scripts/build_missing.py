#!/usr/bin/env python3
"""Compile shims/missing: the functions apps call without checking that iOS 16 lacks (scripts/crash_risk.py).

compile_objects(work, modern) returns the objects for EncoreApps16, or for EncoreModern16 (modern=True), which
takes only what is not written against iOS 16's SwiftUI. build_local_compat.py and build_modern_compat.py link them.
"""
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from apple_platform import target_platform

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'shims/missing'
# Conformances iOS 16's own types gained later: the stand-in in borrowed/Borrowed.swift that has one, the protocol, and how Apple
# mangles the type and the conformance.
BORROWED = [
    ('EncoreUUID', 'Comparable', '10Foundation4UUIDV', 'SLAA'),
    ('EncoreAnimation', 'Hashable', '7SwiftUI9AnimationV', 'SHAA'),
    ('EncoreKeyEquivalent', 'Equatable', '7SwiftUI13KeyEquivalentV', 'SQAA'),
    ('EncoreKeyEquivalent', 'Hashable', '7SwiftUI13KeyEquivalentV', 'SHAA'),
    ('EncoreKeyboardMode', 'Equatable', '7SwiftUI27ScrollDismissesKeyboardModeV', 'SQAA'),
    ('EncoreKeyboardMode', 'Hashable', '7SwiftUI27ScrollDismissesKeyboardModeV', 'SHAA'),
    ('EncoreButtonShape', 'Shape', '7SwiftUI17ButtonBorderShapeV', 'AA0E0AA'),
    ('EncoreButtonShape', 'Animatable', '7SwiftUI17ButtonBorderShapeV', 'AA10AnimatableAA'),
    ('EncoreButtonShape', 'View', '7SwiftUI17ButtonBorderShapeV', 'AA4ViewAA'),
    ('EncoreButtonShape', 'InsettableShape', '7SwiftUI17ButtonBorderShapeV', 'AA010InsettableE0AA'),
    ('EncoreRenderer', 'Observable', '7SwiftUI13ImageRendererCyx', 'G11Observation10ObservableAA'),
    ('EncoreCalendarIdentifier', 'CustomDebugStringConvertible', '10Foundation8CalendarV10IdentifierO', 's28CustomDebugStringConvertibleAA'),
    ('EncoreCollation', 'CustomDebugStringConvertible', '10Foundation6LocaleV9CollationV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreCurrency', 'CustomDebugStringConvertible', '10Foundation6LocaleV8CurrencyV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreLanguage', 'CustomDebugStringConvertible', '10Foundation6LocaleV12LanguageCodeV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreMeasurement', 'CustomDebugStringConvertible', '10Foundation6LocaleV17MeasurementSystemV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreNumbering', 'CustomDebugStringConvertible', '10Foundation6LocaleV15NumberingSystemV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreRegion', 'CustomDebugStringConvertible', '10Foundation6LocaleV6RegionV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreScript', 'CustomDebugStringConvertible', '10Foundation6LocaleV6ScriptV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreSubdivision', 'CustomDebugStringConvertible', '10Foundation6LocaleV11SubdivisionV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreVariant', 'CustomDebugStringConvertible', '10Foundation6LocaleV7VariantV', 's28CustomDebugStringConvertibleAA'),
    ('EncoreUnitCurve', 'Hashable', '7SwiftUI9UnitCurveV', 'SHAA'),
    ('EncoreBound', 'Identifiable', '7SwiftUI8BindableVyx', 'Gs12IdentifiableAAsAERzl'),
    ('EncoreStringIndex', 'CustomDebugStringConvertible', 'SS5IndexV', 's28CustomDebugStringConvertibles'),
]


def compile_objects(work, modern=False):
    work = Path(work) / 'missing'
    work.mkdir(exist_ok=True)
    sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()
    ios = sdk + '/System/iOSSupport'
    swift = ['xcrun', 'swiftc', '-sdk', sdk, '-O', '-whole-module-optimization', '-enable-library-evolution',
             '-parse-as-library', '-target-cpu', 'apple-a9', '-Xfrontend', '-disable-autolink-framework', '-Xfrontend', 'ActivityKit']
    cat = ['-target', 'arm64-apple-ios16.0-macabi', '-F', ios + '/System/Library/Frameworks', '-I', ios + '/usr/include',
           '-Xfrontend', '-disable-autolink-framework', '-Xfrontend', 'AppKit']
    desk = ['-target', 'arm64-apple-macosx13.0']
    clang = ['xcrun', 'clang', '-isysroot', sdk, '-mcpu=apple-a9', '-O2', '-Wno-deprecated-declarations',
             '-Wno-unguarded-availability-new', '-Wno-nullability-completeness']
    ccat = clang + ['-target', 'arm64-apple-ios16.0-macabi', '-iframework', ios + '/System/Library/Frameworks']
    cdesk = clang + ['-target', 'arm64-apple-macosx14.0']
    objects, pending = [], []
    compilers = ThreadPoolExecutor(5)

    def run(args):
        subprocess.run([str(a) for a in args], cwd=work, check=True)

    def compiled(args, name, catalyst):
        """Compile in the background; settle() waits for these objects."""
        def job():
            run(args)
            if catalyst:
                target_platform(work / name)
        objects.append(work / name)
        pending.append(compilers.submit(job))

    def settle():
        while pending:
            pending.pop().result()

    def done(name, catalyst):
        path = work / name
        if catalyst:
            target_platform(path)
        objects.append(path)

    def c(source, flags=ccat, catalyst=True, arc=False, name=None):
        name = name or Path(source).stem + '.o'
        extra = ['-fobjc-arc', '-fblocks'] if arc or str(source).endswith('.m') else []
        compiled(flags + extra + ['-c', SRC / source, '-o', name], name, catalyst)

    def sw(module, sources, name, abi=None, flags=cat, extra=()):
        compiled(swift + flags + list(extra) + ['-I', work, '-module-name', module]
                 + (['-Xfrontend', '-module-abi-name', '-Xfrontend', abi] if abi else [])
                 + ['-emit-object', *[SRC / s for s in sources], '-o', name], name, flags is cat)

    def module(name, source, abi, flags=cat, header=None):
        run(swift + flags + ['-module-name', name, '-Xfrontend', '-module-abi-name', '-Xfrontend', abi]
            + (['-import-objc-header', str(SRC / header)] if header else [])
            + ['-emit-module', '-emit-module-path', name + '.swiftmodule', str(source)])

    def borrow(source, name):
        """Conformances written for a stand-in, given to the type it stands for: see BORROWED."""
        def job():
            run(swift + cat + noauto + checks_off + ['-module-name', 'EncoreBorrowed', '-emit-assembly', SRC / source, '-o', name + '.s'])
            text, pointers = (work / (name + '.s')).read_text(), {}
            labels = re.findall(r'^(_\$s\w+Mc):$', text, re.M)
            demangled = subprocess.run(['xcrun', 'swift-demangle'], input='\n'.join(labels), capture_output=True, text=True, check=True).stdout
            records = {}
            for label, line in zip(labels, demangled.splitlines()):
                found = re.match(r'protocol conformance descriptor for (?:<\w+ .*?> )?EncoreBorrowed\.(\w+)(?:<\w+>)? : \w+\.(\w+) in ', line)
                if found:
                    records[found.groups()] = label
            for stand_in, protocol, kind, conforms in BORROWED:
                ours, real = records[stand_in, protocol], '_$s' + kind + conforms + 'Mc'
                pointer = pointers.setdefault('_$s' + re.sub(r'([CV])yx$', r'\1', kind) + 'Mn', 'l_borrowed_%d' % len(pointers))
                before, record = text.split('\n%s:\n' % ours)
                protocol_line, type_line, table, flags, rest = record.split('\n', 4)
                assert 'Mn-' in type_line and flags.startswith('\t.long\t'), (type_line, flags)
                # The type is now named through a pointer to a descriptor in another library, which is kind 1 of a reference.
                flags = '\t.long\t%d' % (int(flags.split()[1]) & ~0x38 | 1 << 3)
                text = '\n'.join((before, ours + ':', protocol_line, '\t.long\t%s-%s-4' % (pointer, ours), table, flags, rest))
                text = re.sub(re.escape(ours) + r'(?![\w$])', lambda _: real, text)
            text += '\n\t.section\t__DATA,__const\n\t.p2align\t3\n' + ''.join('%s:\n\t.quad\t%s\n' % (l, k) for k, l in pointers.items())
            (work / (name + '.s')).write_text(text)
            run(['clang', '-target', 'arm64-apple-ios16.0-macabi', '-c', name + '.s', '-o', name + '.o'])
            target_platform(work / (name + '.o'))
        objects.append(work / (name + '.o'))
        pending.append(compilers.submit(job))

    noauto = ['-Xfrontend', '-disable-autolink-frameworks']
    checks_off = ['-Xfrontend', '-disable-availability-checking']

    # ---- runtime ------------------------------------------------------------------------------------------------
    for source, mod, abi in (('CodableInt128', 'EncoreCodable128', 'Swift'), ('ExecutorDefaults', 'EncoreExecutors', 'Swift'),
                             ('StdlibInternals', 'EncoreStdlibInternals', None), ('CurrencyNotation', 'EncoreCurrency', None)):
        sw(mod, ['runtime/%s.swift' % source], source + '.o', abi, extra=noauto + checks_off)
    sw('EncoreVDSP', ['runtime/VDSPStatistics.swift'], 'VDSPStatistics.o', extra=checks_off)
    sw('EncoreTaskExecutors', ['runtime/TaskExecutors.swift'], 'TaskExecutors.o', 'Swift', desk,
       extra=checks_off + ['-Xfrontend', '-enable-builtin-module', '-suppress-warnings'])
    # The protocol under the name it has in Apple's _Concurrency module.
    ours, apple = '_$ss12TaskExecutorP', '_$sSch'
    names = {ours[:-1] + 'Mp': apple + 'Mp', ours + 'ScFTb': apple + 'ScFTb', ours + 'sE09asUnownedaB0s0daB0VyF': apple + 'sE21asUnownedTaskExecutors0bcD0VyF',
             ours + '09asUnownedaB0s0daB0VyFTq': apple + '21asUnownedTaskExecutors0bcD0VyFTq',
             **{ours + '7enqueueyy%sFTq' % job: apple + '7enqueueyy%sFTq' % named for job, named in (
                 ('ScJ', 'ScJ'), ('s3JobVn', 's3JobVn'), ('s0B3JobVn', 's11ExecutorJobVn'))}}
    if not modern:
        settle()
        listing = ''.join('%s %s\n' % pair for pair in names.items())
        (work / 'task-executor-aliases').write_text(listing)
        run(['ld', '-r', '-arch', 'arm64', '-alias_list', 'task-executor-aliases', 'TaskExecutors.o', '-o', 'TaskExecutorsNamed.o'])
        objects[objects.index(work / 'TaskExecutors.o')] = work / 'TaskExecutorsNamed.o'
    sw('EncoreMainActorStart', ['runtime/StartOnMainActor.swift'], 'StartOnMainActorEntry.o',
       extra=noauto + checks_off + ['-Xfrontend', '-enable-builtin-module'])
    for source in ('Descriptors.s', 'ExecutorWitness.c', 'DeinitOnExecutor.c', 'StartOnMainActor.c', 'SymbolTransitions.m'):
        c('runtime/' + source, cdesk, False)
    run(swift + cat + noauto + checks_off + ['-module-name', 'CoreGraphics', '-Xfrontend', '-import-underlying-module',
                                             '-emit-object', SRC / 'runtime/CGSizeHashable.swift', '-o', 'CGSize.all.o'])
    target_platform(work / 'CGSize.all.o')
    run(['ld', '-r', '-arch', 'arm64', *(a for t in ('6CGSize', '7CGPoint', '6CGRect', '8CGVector') if t == '6CGSize' or not modern
                                         for a in ('-exported_symbol', '_$sSo%sVSH12CoreGraphicsMc' % t)), 'CGSize.all.o', '-o', 'CGSize.o'])
    objects.append(work / 'CGSize.o')
    if not modern:      # the newer stack already carries these from its own runtime objects
        c('runtime/PreviewLayout.c', cdesk, False)
        proto = ROOT / 'scripts/modern/swiftrt/proto'
        rt = ROOT / 'build/modern/swiftrt/swift-6.4.2'
        cxx = ['clang++', '-std=c++17', '-O2', '-fno-exceptions', '-fno-rtti', '-target', 'arm64-apple-macosx14.0',
               '-mcpu=apple-a9', '-isysroot', sdk, '-I', proto / 'gen', '-I', rt / 'include', '-I', rt / 'stdlib/public/SwiftShims',
               '-I', rt / 'stdlib/public/runtime', '-I', rt / 'stdlib/include', '-DSWIFT_RUNTIME_STDLIB_INTERNAL',
               '-DSWIFT_TARGET_LIBRARY_NAME=swiftRuntimeCore', '-D__SWIFT_CURRENT_DYLIB=swiftCore', '-DNDEBUG',
               '-fvisibility=hidden', '-ffile-prefix-map=%s/=' % ROOT, '-c']     # the demangler's messages name its files
        # The type-name decoder of EncoreModern16 (see build_proto.py), behind frameworks/AppIntentsLookup.c here.
        private = ['-DSWIFT_INLINE_NAMESPACE=__encore', '-fvisibility-inlines-hidden',
                   '-Dencore_resolve_type_name=encore_decode_type_name']
        if os.environ.get('ENCORE_CHECK_CONFORMANCES'):     # a test build, linked with something that writes differences down
            private.append('-DENCORE_CHECK_CONFORMANCES')
        support, demangling = rt / 'stdlib/public/LLVMSupport', rt / 'lib/Demangling'
        decoder = [proto / 'lookup.cpp', proto / 'conformances.cpp', support / 'SmallVector.cpp', support / 'ErrorHandling.cpp',
                   *(demangling / (n + '.cpp') for n in ('Demangler', 'ManglingUtils', 'Punycode', 'Remangler', 'OldRemangler',
                                                         'NodeDumper', 'NodePrinter', 'DemanglingErrorHandling', 'CrashReporter'))]
        parts = ['lookup_%s.part' % source.stem for source in decoder]
        with ThreadPoolExecutor(4) as pool:
            jobs = [pool.submit(run, [*cxx, SRC / 'runtime/VariadicGenerics.cpp', '-o', 'VariadicGenerics.o']),
                    pool.submit(run, [*cxx, SRC / 'runtime/ClassNames.cpp', '-o', 'ClassNames.o']),
                    *(pool.submit(run, [*cxx, *private, source, '-o', part]) for source, part in zip(decoder, parts))]
            for job in jobs:
                job.result()
        run(['ld', '-r', '-arch', 'arm64', '-exported_symbol', '_encore_decode_type_name', '-exported_symbol', '_encore_opaque_argument',
             *parts, '-o', 'TypeNameDecoder.o'])
        objects += [work / 'VariadicGenerics.o', work / 'ClassNames.o', work / 'TypeNameDecoder.o']
        # RangeSet (iOS 18): Apple's sources with build_proto.py's one patch, as EncoreModern16 has them.
        for name in ('RangeSet', 'RangeSetRanges', 'DiscontiguousSlice'):
            text = (rt / 'stdlib/public/core' / (name + '.swift')).read_text()
            (work / (name + '.swift')).write_text(text.replace('subranges.ranges.enumerated().reversed()',
                                                               'Array(subranges.ranges.enumerated()).reversed()'))
        run(['xcrun', 'swiftc', '-target', 'arm64-apple-macosx27.0', '-target-cpu', 'apple-a9', '-sdk', sdk, '-parse-as-library',
             '-module-name', 'EncoreRangeSet', '-module-abi-name', 'Swift', '-O', '-wmo', '-enable-library-evolution',
             '-enable-builtin-module', '-suppress-warnings',
             *(f for v in ('6.0', '6.1', '6.2', '6.3', '6.4') for f in ('-Xfrontend', '-define-availability', '-Xfrontend',
                                                                        'SwiftStdlib %s:macOS 13.0, iOS 16.0' % v)),
             '-emit-object', proto / 'StdlibInternals.swift', 'RangeSet.swift', 'RangeSetRanges.swift',
             'DiscontiguousSlice.swift', SRC / 'runtime/RangeSetOperations.swift', '-o', 'RangeSet.o'])
        objects.append(work / 'RangeSet.o')

    # ---- UIKit and friends --------------------------------------------------------------------------------------
    for source in ('Constants', 'Traits', 'UIKitClasses', 'AVClasses', 'ServiceClasses'):
        c('uikit/%s.m' % source)
    c('uikit/Aliases.s', clang + desk, False, name='uikit-aliases.o')
    module('EncoreTraitStub', SRC / 'uikit/stub/TraitStub.swift', 'UIKit', desk, 'uikit/UIKitSeam.h')
    run(swift + desk + ['-I', work, '-module-name', 'UIKitSeam', '-Xfrontend', '-module-abi-name', '-Xfrontend', 'UIKit',
                        '-import-objc-header', SRC / 'uikit/UIKitSeam.h', '-emit-object', SRC / 'uikit/UIKitSwift.swift', '-o', 'UIKitSwift.o'])
    done('UIKitSwift.o', False)
    sw('EncoreUIKitOverlay', ['uikit/UIKitOverlay.swift'], 'UIKitOverlay.o')
    if not modern:
        sw('EncoreUIKitMore', ['uikit/%s.swift' % n for n in ('EmptyStates', 'ImageEffects', 'UIKitMore')], 'uikit-more.o', 'UIKit',
           extra=checks_off + ['-Xfrontend', '-disable-autolink-framework', '-Xfrontend', 'AppKit'])
        c('uikit/EmptyStates.m')
    sw('EncoreStoreKitAdditions', ['uikit/StoreKitAdditions.swift'], 'StoreKitAdditions.o')
    sw('AccessibilityNotificationSeam', ['uikit/AccessibilityNotifications.swift'], 'AccessibilityNotifications.o', 'Accessibility', desk)
    sw('AccessibilityAttributeSeam', ['uikit/AccessibilityAttributes.swift'], 'AccessibilityAttributes.o', 'Accessibility', desk)
    module('NetworkStub', ROOT / 'shims/modern/stubs/Network/Stub.swift', 'Network')
    sw('NetworkSeam', ['uikit/NetworkPathSequence.swift'], 'NetworkPathSequence.o', 'Network')
    for source, mod, abi in (('PassKit', 'PassKitSeam', 'PassKit'), ('Photos', 'PhotosSeam', 'Photos')):
        sw(mod, ['uikit/%sAdditions.swift' % source], source + 'Additions.o', abi, desk,
           ('-import-objc-header', str(SRC / ('uikit/%sSeam.h' % source))))

    # ---- SwiftUI ------------------------------------------------------------------------------------------------
    if modern:          # only what is written against the ported SwiftUI
        for source, mod, abi in (('StoreKitActions', 'EncoreStoreKitPorted', '_StoreKit_SwiftUI'),
                                 ('ContactAccess', 'EncoreContactsPorted', 'ContactsUI'),
                                 ('TranslationTask', 'EncoreTranslationPorted', '_Translation_SwiftUI')):
            sw(mod, ['swiftui/ported/%s.swift' % source], source + '.o', abi)
    else:
        # The generated names of an app's pictures: a type whose name the SDK keeps to itself.
        module('DeveloperToolsSupport', ROOT / 'shims/resources/dts.swift', 'DeveloperToolsSupport')
        sw('EncoreSwiftUIMissing', ['swiftui/%s.swift' % n for n in ('Keyframes', 'Animators', 'Scrolling', 'Shaders', 'ShaderEffects', 'Styles',
                                    'TextLayout', 'Modifiers', 'SymbolEffects', 'Tabs', 'CustomAnimations', 'SmallTypes', 'Unavailable', 'Mesh', 'Rest', 'Conformances', 'Paths', 'SmallValues', 'Transactions', 'TimeText', 'MoreValues', 'MoreAPI', 'Later', 'AnimatorModifiers',
                                    'GestureRepresentable')], 'swiftui.o', 'SwiftUI')
        sw('EncoreIntentControls', ['swiftui/IntentControls.swift'], 'intent-controls.o', '_AppIntents_SwiftUI')
        sw('EncoreWidgetKitMissing', ['swiftui/Controls.swift'], 'widgetkit.o', 'WidgetKit')
        sw('EncoreMapKitMissing', ['swiftui/MapKitContent.swift'], 'mapkit.o', '_MapKit_SwiftUI', extra=checks_off)
        overlay_off = ['-Xfrontend', '-disable-cross-import-overlays']
        sw('EncoreStoreUI', ['swiftui/StoreKitSubscriptions.swift', *('storeui/%s.swift' % n for n in ('Tasks', 'Products', 'Subscriptions', 'StoreContent'))],
           'storekit.o', '_StoreKit_SwiftUI', extra=checks_off + overlay_off)
        for name, abi in (('Dispatch', 'Dispatch'), ('CoreML', 'CoreML'), ('VisionKit', 'VisionKit'), ('CoreTransferable', 'CoreTransferable'), ('Codable', 'Swift'),
                          ('WebKitProxies', 'WebKit'), ('Accessibility', 'Accessibility'), ('PassKitLater', 'PassKit'), ('ToolPicker', 'PencilKit'),
                          ('FileTypes', 'UniformTypeIdentifiers'), ('ShazamKit', 'ShazamKit'), ('Contacts', 'Contacts'), ('HealthAccess', 'HealthKitUI')):
            sw('Encore' + name, ['small/%s.swift' % name], 'small-%s.o' % name, abi, extra=checks_off + noauto + overlay_off)
        sw('EncoreDirections', ['small/Directions.swift'], 'small-Directions.o', 'SwiftUI', desk)
        c('small/ToolPicker.m')
        for name, abi in (('ContactAccess', 'ContactsUI'), ('TranslationTask', '_Translation_SwiftUI')):
            sw('Encore' + name, ['swiftui/ported/%s.swift' % name], 'small-%s.o' % name, abi, extra=checks_off + noauto + overlay_off)
        sw('EncorePasskeys', ['frameworks/Passkeys.swift'], 'Passkeys.o', 'AuthenticationServices', extra=checks_off + noauto + overlay_off)
        sw('EncoreProxies', ['frameworks/Proxies.swift'], 'Proxies.o', 'Network', extra=checks_off + noauto)
        c('frameworks/Smaller.c', cdesk, False)
        c('frameworks/CxxExceptions.c', cdesk, False)
        c('runtime/SmallEntries.s', clang + desk, False)
        c('runtime/TaskEntries.c', cdesk, False)
        sw('EncoreAsyncNext', ['runtime/AsyncNext.swift'], 'AsyncNext.o', None, desk, extra=checks_off)
        sw('EncoreConcurrencyMore', ['runtime/ConcurrencyMore.swift'], 'ConcurrencyMore.o', 'Swift', desk,
           extra=checks_off + ['-Xfrontend', '-enable-builtin-module'])
        def numbers():
            sources = [SRC / 'runtime/Int128' / n for n in ('Int128.swift', 'UInt128.swift', 'Support.swift')]
            define = [a for v in ('6.0', '6.2', '6.4') for a in ('-Xfrontend', '-define-availability', '-Xfrontend', 'SwiftStdlib %s:macOS 13.0' % v)]
            run(['-Onone' if a == '-O' else a for a in swift] + desk + define + checks_off + ['-suppress-warnings', '-enable-builtin-module', '-module-name', 'EncoreInt128',
                '-Xfrontend', '-module-abi-name', '-Xfrontend', 'Swift', '-emit-object', *sources, '-o', 'Int128.o'])
        objects.append(work / 'Int128.o')
        pending.append(compilers.submit(numbers))
        sw('EncoreStoreKitMore', ['storeui/StoreKitMore.swift'], 'storekit-more.o', 'StoreKit', extra=checks_off + overlay_off)
        c('swiftui/Symbols.s', clang + desk, False, name='swiftui-symbols.o')
        c('swiftui/Styles.s', clang + desk, False, name='swiftui-styles.o')
        c('swiftui/WitnessTables.c')
        c('swiftui/Popover.c')
        c('swiftui/Popover.s', clang + desk, False, name='popover-types.o')
        sw('Symbols', ['frameworks/Symbols.swift'], 'Symbols.o', extra=noauto)
        c('swiftui/UIKitGaps.m')
        (work / 'swiftui-aliases.s').write_text(''.join(
            '.globl %s\n.set %s, %s\n' % (t, t, s) for t, s in
            (line.split() for line in (SRC / 'swiftui/aliases.txt').read_text().splitlines() if line.strip())))
        run(clang + desk + ['-c', 'swiftui-aliases.s', '-o', 'swiftui-aliases.o'])
        objects.append(work / 'swiftui-aliases.o')

    if not modern:
        borrow('borrowed/Borrowed.swift', 'Borrowed')

    # ---- iOS 16.1 to 16.4, for phones on an earlier one -----------------------------------------------------------
    if not modern:
        c('../older16/RetainRelease.s', clang + desk, False)
        c('../older16/Immortal.c', cdesk, False)
        (work / 'immortal.s').write_text('.globl __swiftImmortalRefCount\n.set __swiftImmortalRefCount, 0xe0000004ffffffff\n')
        run(clang + desk + ['-c', 'immortal.s', '-o', 'immortal-count.o'])
        objects.append(work / 'immortal-count.o')
        for source, abi in (('WebSignIn', '_AuthenticationServices_SwiftUI'), ('Purchases', 'StoreKit'), ('Foreground', 'AppIntents')):
            sw('Encore' + source, ['../older16/%s.swift' % source], 'older-%s.o' % source, abi)
        # Modules written like the system's own, whose SDK versions are closed to Catalyst or already have what is added here.
        older = ROOT / 'shims/older16'
        for name, source, abi in (('EncoreActivityStub', 'ActivityKit', 'ActivityKit'), ('EncoreWidgetStub', 'WidgetKit', 'WidgetKit')):
            run(swift + cat + checks_off + ['-I', work, '-module-name', name, '-Xfrontend', '-module-abi-name', '-Xfrontend', abi,
                                            '-emit-module', '-emit-module-path', name + '.swiftmodule', older / 'stub' / (source + '.swift')])
        for source, abi in (('Activities', 'ActivityKit'), ('DynamicIsland', 'WidgetKit'), ('LimitedAvailability', 'SwiftUI'), ('Smaller', None)):
            sw('Encore' + source, ['../older16/%s.swift' % source], 'older-%s.o' % source, abi, extra=checks_off + noauto)
        c('../older16/Later.c', cdesk, False)
        c('../older16/MusicError.s', clang + desk, False)

    # ---- iOS 17 to 18.4: single functions, also part of the package's EncoreGaps (tweak/helpers) -------------------
    if not modern:
        sw('EncoreNewer', ['../newer/Functions.swift'], 'newer.o', extra=checks_off + noauto)
        sw('EncoreSyncEngine', ['../newer/SyncEngine.swift'], 'SyncEngine.o', 'CloudKit', extra=checks_off + noauto)
        (work / 'lapack.s').write_text(''.join('.globl "%s"\n"%s" = "%s"\n' % (new, new, old) for new, old in newer_lapack(sdk)))
        run(clang + desk + ['-c', 'lapack.s', '-o', 'lapack.o'])
        objects.append(work / 'lapack.o')
        compiled(['clang++', '-std=c++17', '-isysroot', sdk, '-target', 'arm64-apple-macosx14.0', '-mcpu=apple-a9', '-O2', '-D_LIBCPP_DISABLE_AVAILABILITY',
                  '-c', ROOT / 'shims/newer/MemoryResource.cpp', '-o', 'memory-resource.o'], 'memory-resource.o', False)

    # ---- other frameworks ---------------------------------------------------------------------------------------
    sw('EncoreVisionSeam', ['frameworks/Vision.swift'], 'Vision.o', 'Vision',
       extra=('-import-objc-header', str(SRC / 'frameworks/VisionBridge.h')))
    sw('EncoreHPKE', ['frameworks/HPKE.swift'], 'HPKE.o', 'CryptoKit')
    sw('EncoreTranslationSeam', ['frameworks/Translation.swift'], 'Translation.o', 'Translation')
    sw('EncoreRoomPlanSeam', ['frameworks/RoomPlan.swift'], 'RoomPlan.o', 'RoomPlan', extra=noauto)
    sw('EncoreAuthSeam', ['frameworks/AuthenticationServices.swift'], 'AuthenticationServices.o', 'AuthenticationServices',
       extra=('-import-objc-header', str(SRC / 'frameworks/AuthenticationServices.h')))
    if not modern:
        for source, abi, flags in (('Charts', 'Charts', cat), ('ChartsScroll', 'Charts', cat), ('ChartsPlots', 'Charts', cat), ('AppShortcuts', 'AppIntents', cat),
                                   ('CameraCapture', '_AVKit_SwiftUI', cat), ('ExportStates', 'AVFoundation', cat),
                                   ('PhotosPicker', 'PhotosUI', cat), ('FoundationText', 'Foundation', desk), ('FoundationMore', 'Foundation', desk), ('Recurrence', 'Foundation', desk)):
            sw('Encore' + source, ['frameworks/%s.swift' % source], source + '.o', abi, flags, extra=checks_off + noauto)
        sw('EncorePhotosPickerStyle', ['frameworks/PhotosPickerStyle.swift'], 'PhotosPickerStyle.o', '_PhotosUI_SwiftUI',
           extra=(*checks_off, *noauto, '-import-objc-header', str(SRC / 'frameworks/PhotosPicker.h')))
        sw('EncorePhotosPickerSelection', ['frameworks/PhotosPickerSelection.swift'], 'PhotosPickerSelection.o', extra=(*checks_off, *noauto))
        c('frameworks/PhotosPickerCases.s')
    sw('EncoreAppIntentsAdditions', ['frameworks/AppIntents.swift'], 'AppIntents.o', 'AppIntents')
    for source in ('VisionBridge.m', 'RoomPlanView.c', 'AuthenticationServicesCompat.m'):
        c('frameworks/' + source, arc=True)
    c('frameworks/RoomPlan.s', name='RoomPlanAliases.o')
    c('frameworks/AppIntentsResolvers.s')
    if not modern:      # EncoreModern16 links the fuller type-name lookup (swiftrt/proto/lookup.cpp)
        c('frameworks/AppIntentsLookup.c')
        for framework in ('MapKit', '_MapKit_SwiftUI', 'Charts', 'AuthenticationServices', 'Accelerate', '_PhotosUI_SwiftUI', 'HealthKit', 'libswiftCoreML.dylib'):
            stub = work / (framework + '.tbd')
            text = (ROOT / 'build/sdk131/ios16_tbds' / (framework + '.tbd')).read_text()
            if not text.startswith('---'):      # an overlay: only a list of names
                text = ("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-ios ]\ninstall-name: '/usr/lib/swift/%s'\n"
                        "exports:\n  - targets: [ arm64-ios ]\n    symbols: [ %s ]\n...\n" % (
                            framework, ', '.join("'%s'" % n for n in text.split() if n.startswith('_$s'))))
            stub.write_text(text.replace('arm64-ios', 'arm64-macos'))
            objects.append(stub)
        # On iOS these live in UIFoundation; the Mac SDK the link runs against would bind them to AppKit.
        tbd = work / 'EncoreUIFoundation.tbd'
        tbd.write_text("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\n"
                       "install-name: '/System/Library/PrivateFrameworks/UIFoundation.framework/UIFoundation'\n"
                       "exports:\n  - targets: [ arm64-macos ]\n    objc-classes: [ UIFont, UIFontDescriptor ]\n"
                       "    symbols: [ %s ]\n...\n" % ', '.join('_UIFont' + n for n in (
                           'WeightBlack', 'WeightBold', 'WeightHeavy', 'WeightLight', 'WeightMedium', 'WeightRegular', 'WeightSemibold', 'WeightThin', 'WeightUltraLight')))
        objects.append(tbd)
    settle()
    compilers.shutdown()
    return objects


def newer_lapack(sdk):
    """Accelerate's BLAS and LAPACK have a second set of names since iOS 16.4, with $NEWLAPACK at the end: (new name, iOS 16's name).

    Same arguments, but the old functions called the Fortran way return a double where the new ones return a float: those are left out."""
    folder = Path(str(sdk)) / 'System/Library/Frameworks/Accelerate.framework/Versions/A/Frameworks/vecLib.framework/Versions/A'
    names = {n for tbd in folder.glob('*.tbd') for n in re.findall(r"(_\w+)\$NEWLAPACK(?![\w$])", tbd.read_text())}
    headers = ''.join((folder / 'Headers' / h).read_text() for h in ('lapack.h', 'blas_new.h'))
    floats = {'_' + n for n in re.findall(r'^float\s+(\w+)_\(', headers, re.MULTILINE)}
    old = set(re.findall(r'[A-Za-z0-9_$.]+', (ROOT / 'build/sdk131/ios16_tbds/Accelerate.tbd').read_text()))
    if len(names) < 1000 or len(floats) < 50:
        raise ValueError('Accelerate has changed: %d names, %d of them return a float' % (len(names), len(floats)))
    return [(n + '$NEWLAPACK', n if n.startswith('_cblas_') else n + '_') for n in sorted(names - floats)
            if (n if n.startswith('_cblas_') else n + '_') in old]


OWN_MODULES = re.compile(r'\b(EncoreViews|EncoreCoord|EncoreIntents|EncoreTransitions|EncoreUnitCurve)\b')


def meaning(text):
    """A symbol's demangled text without what tells our declaration from Apple's: the extension it is in, or our module."""
    return OWN_MODULES.sub('SwiftUI', re.sub(r'\(extension in \w+\):', '', text))


def name_the_rest(objects, work):
    """Objects giving Apple's names (missing/wanted.txt) to what the objects define under another spelling: a member declared
    in an extension here is mangled differently from Apple's, declared in the type. Matched by meaning. Protocol witness tables
    that apps name directly are resilient on our side, so the compiler emits none: WitnessTables.c fills them in at load."""
    wanted = set((SRC / 'wanted.txt').read_text().split())
    if os.environ.get('ENCORE_WANTED'):         # more names to look for while working on the library
        wanted |= set(Path(os.environ['ENCORE_WANTED']).read_text().split())
    have = set().union(*(defined(o) for o in objects if str(o).endswith('.o')))
    todo = sorted(wanted - have)
    names = [n for n in have if n.startswith('_$s')]
    text = subprocess.run(['xcrun', 'swift-demangle'], input='\n'.join(names + todo) + '\n', capture_output=True, text=True,
                          check=True).stdout.splitlines()
    ours = {}
    for name, demangled in zip(names, text):
        ours.setdefault(meaning(demangled), []).append(name)
    # Apps name the table of a type that conforms to a protocol of its own framework. Here the two are in different modules when
    # the protocol is one that iOS 16 has, and then the compiler makes no table to name.
    for name, demangled in zip(names, text):
        if name.endswith('Mc') and re.match(r'protocol conformance descriptor for (?:\w+::)?(\w+)\.[\w.]+ : \1\.\w+ in \1$', OWN_MODULES.sub('SwiftUI', demangled)):
            if name[:-2] + 'WP' not in have and name[:-2] + 'WP' not in wanted:
                todo.append(name[:-2] + 'WP')
                text.append('')
    lines, tables, left = [], [], []
    for name, demangled in zip(todo, text[len(names):]):
        found = [n for n in ours.get(meaning(demangled), []) if not re.search(r'(Tf\d|Tm|TA|WO[a-z])', n)]
        if len(found) == 1:
            lines.append('.globl %s\n.set %s, %s\n' % (name, name, found[0]))
            have.add(name)
        elif not name.endswith('WP'):
            left.append(name)
    for name in todo:
        if name.endswith('WP') and name[:-2] + 'Mc' in have:
            tables.append(name)
        elif name.endswith('WP'):
            left.append(name)
    (Path(work) / 'names.s').write_text(''.join(lines))
    (Path(work) / 'tables.c').write_text(
        '#define ENCORE_TABLES(X) %s\n#include "%s"\n' % (' '.join('X(t%d, "%s", "%s")' % (i, n, n[:-2] + 'Mc') for i, n in enumerate(tables)),
                                                         SRC / 'swiftui/WitnessTableList.c'))
    for source, result in (('names.s', 'names.o'), ('tables.c', 'tables.o')):
        subprocess.run(['clang', '-target', 'arm64-apple-macosx14.0', '-O2', '-c', source, '-o', result], cwd=work, check=True)
    (Path(work).parent / 'not-provided.txt').write_text('\n'.join(left) + '\n')
    print('  %d names and %d witness tables added; %d wanted names not provided' % (len(lines), len(tables), len(left)))
    return [Path(work) / 'names.o', Path(work) / 'tables.o']


def defined(obj):
    """Strong exported definitions: weak ones (specialised metadata and the like) coalesce by themselves, and hidden
    ones must stay as they are, since another object of the same group may call them."""
    out = subprocess.run(['nm', '-gUm', str(obj)], capture_output=True, text=True).stdout.splitlines()
    # "(indirect) external NAME (for TARGET)" is an alias
    return {line.split()[2] if '(indirect)' in line else line.split()[-1] for line in out
            if ' external ' in line and ' weak ' not in line and 'private external' not in line}


def hide(objects, names, work):
    """The objects with every symbol in `names` made local."""
    result = []
    for number, obj in enumerate(map(Path, objects)):
        found = defined(obj) & names if obj.suffix == '.o' else set()
        pairs = re.findall(r'\(indirect\) external (\S+) \(for (\S+)\)', subprocess.run(
            ['nm', '-m', str(obj)], capture_output=True, text=True).stdout) if obj.suffix == '.o' else []
        if any(alias in names for alias, _ in pairs):       # a list of aliases: write it again without those
            listing = Path(work) / ('aliases-%d.s' % number)
            listing.write_text(''.join('.globl %s\n.set %s, %s\n' % (a, a, t) for a, t in pairs if a not in names))
            obj = listing.with_suffix('.o')
            subprocess.run(['clang', '-target', 'arm64-apple-macosx13.0', '-c', str(listing), '-o', str(obj)], check=True)
            print('  %d older aliases dropped' % sum(a in names for a, _ in pairs))
        elif found:
            listing = Path(work) / ('hide-%d' % number)
            listing.write_text('\n'.join(sorted(found)) + '\n')
            hidden = listing.with_suffix('.o')
            subprocess.run(['ld', '-r', '-arch', 'arm64', '-unexported_symbols_list', str(listing), str(obj), '-o', str(hidden)], check=True)
            print('  %s: %d older symbols hidden' % (obj, len(found)))
            obj = hidden
        result.append(obj)
    return result


def without_duplicates(objects, taken, work):
    """The objects with every symbol in `taken` (or defined by an earlier one) made local, so both link."""
    taken, result = set(taken), []
    for obj in objects:
        if obj.suffix != '.o':
            result.append(obj)
            continue
        names = defined(obj)
        duplicate = names & taken
        if duplicate:
            listing = Path(work) / (obj.stem + '.hide')
            listing.write_text('\n'.join(sorted(duplicate)) + '\n')
            hidden = Path(work) / (obj.stem + '.unique.o')
            subprocess.run(['ld', '-r', '-arch', 'arm64', '-unexported_symbols_list', str(listing), str(obj), '-o', str(hidden)],
                           check=True)
            print('  %s: %d symbols already provided' % (obj.name, len(duplicate)))
            # Half of one type and half of another under the same name is worse than either.
            types = sorted(n for n in duplicate if re.search(r'^_\$s.*(Ma|Mn)$', n))
            if types:
                raise ValueError('%s defines types that something else defines too: %s' % (obj.name, types))
            obj = hidden
        taken |= names
        result.append(obj)
    return result
