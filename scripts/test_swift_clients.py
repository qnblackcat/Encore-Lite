#!/usr/bin/env python3
"""Run typed Swift SDK clients on iOS 16 using an explicit test-only link."""
import argparse
from hashlib import sha256
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile

from apple_platform import target_platform
from build_sdk_catalog import collect
from client_linkage import client_linkage
from macho import parse_imports, set_import_ordinal

ROOT = Path(__file__).resolve().parents[1]
LIB = 'EncoreApps16.dylib'
STORAGE = '_$ss20__StaticArrayStorageCN'
BRIDGE = '_$sSa10FoundationE19_bridgeToObjectiveCSo7NSArrayCyF'
CLIENTS = {'control-widget': 'widgets/ControlWidget.swift',
           'weak-proxy': 'mobile/ProxyConfiguration.swift',
           'proxy-values': 'mobile/ProxyConfiguration.swift',
           'hosting-layout': 'mobile/HostingLayout.m',
           'update-link': 'mobile/UpdateLink.m', 'arrays': 'runtime/StaticArrays.swift', 'split-arrays': 'runtime/StaticArrays.swift', 'intents': 'intents/Client.swift',
           'controls': 'widgets/Controls.swift', 'weak-controls': 'widgets/Controls.swift',
           'finance': 'finance/Availability.swift', 'dependency': 'intents/Dependency.swift',
           'intent-widget': 'widgets/IntentConfiguration.swift',
           'weak-configuration': 'widgets/WeakConfiguration.c',
           'lazy-lifetime': 'mobile/LazyLifetime.swift',
           'anchors': 'mobile/ScrollAnchors.swift',
           'observed': 'mobile/ObservedUpdates.swift',
           'visibility': 'mobile/ScrollVisibility.swift',
           'scroll': 'mobile/ScrollUpdates.swift', 'animation': 'mobile/AnimationCompletion.swift', 'scene': 'mobile/SceneChanges.swift', 'traits': 'mobile/TraitChanges.swift',
           'older-section': 'mobile/OlderSection.swift',
           'section': 'mobile/ExpandedSection.swift', 'encore-section': 'mobile/ExpandedSection.swift',
           'async-errors': 'mobile/AsyncErrors.swift', 'sort-paths': 'mobile/SortPaths.swift',
           'url-parts': 'mobile/URLParts.swift', 'system-url-parts': 'mobile/URLParts.swift',
           'plots': 'mobile/Plots.swift', 'sync-engine': 'mobile/SyncEngine.swift', 'shortcuts': 'intents/Shortcuts.swift'}


def lines(*cmd):
    return set(sp.check_output(cmd, text=True).splitlines())


def build(work, name, sdk, symbols, link):
    obj, tbd, binary = [work / (name + ext) for ext in ('.o', '.tbd', '')]
    cc = ['swiftc', '-sdk', sdk, '-target', 'arm64-apple-ios18.0-macabi', '-target-cpu', 'apple-a11',
          '-no-stdlib-rpath']
    if name == 'older-section':
        cc[cc.index('arm64-apple-ios18.0-macabi')] = 'arm64-apple-ios16.3-macabi'
    if name in ('control-widget', 'hosting-layout', 'update-link', 'controls', 'weak-controls', 'intent-widget', 'lazy-lifetime', 'anchors', 'observed', 'visibility', 'scroll', 'animation', 'scene', 'traits', 'section',
                'encore-section', 'older-section', 'weak-configuration', 'plots'):
        support = sdk / 'System/iOSSupport'
        cc += ['-F', support / 'System/Library/Frameworks', '-I', support / 'usr/include']
    if name == 'weak-configuration':
        sp.run(['clang', '-target', 'arm64-apple-ios18.0-macabi', '-O2', '-c',
                ROOT / 'tests' / CLIENTS[name], '-o', obj], check=True)
        tbd.write_text('--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n'
                       f"install-name: '{link}'\nexports:\n  - targets: [ arm64-maccatalyst ]\n"
                       "    symbols: [ _encore_symbol ]\n...\n")
        sp.run([*cc, obj, '-Xlinker', '-needed_library', '-Xlinker', tbd,
                '-Xlinker', '-weak_framework', '-Xlinker', 'WidgetKit',
                '-Xlinker', '-weak_framework', '-Xlinker', 'SwiftUI',
                '-Xlinker', '-no_data_const', '-o', binary], check=True)
        target_platform(binary, device=True, preserve_minimum=True)
        sp.run(['codesign', '-fs', '-', binary], check=True)
        sp.run(['codesign', '--verify', '--strict', binary], check=True)
        linkage = client_linkage(binary)
        weak = [e for e in linkage['entries'] if e['weak'] and e['leaf'] == 'WidgetKit']
        controls = [e for e in linkage['entries'] if e['weak'] and e['leaf'] == 'SwiftUI']
        if len(weak) != 5 or len(controls) != 2 or link not in linkage['ord_libs']:
            raise ValueError('Expected five weak WidgetKit and two weak SwiftUI references with Encore loaded')
        return binary
    if name == 'finance':
        # The Catalyst SDK doesn't ship the iOS FinanceKit Swift module.
        # Keep the client and the resilient implementation separate.
        sp.run([*cc, '-emit-module', '-enable-library-evolution', '-module-name', 'FinanceKit',
                ROOT / 'shims/finance/FinanceStore.swift', '-emit-module-path', work / 'FinanceKit.swiftmodule'],
               check=True)
        cc += ['-I', work]
    if name == 'weak-controls':
        cc += ['-D', 'WEAK_CONTROLS']
    if name == 'system-url-parts':
        cc += ['-D', 'SYSTEM_PARTS']
    if name in ('update-link', 'hosting-layout'):
        sp.run(['clang', '-target', 'arm64-apple-ios18.0-macabi', '-isysroot', sdk,
                '-F', support / 'System/Library/Frameworks', '-I', support / 'usr/include',
                '-Wno-unguarded-availability-new', '-Wno-availability', '-fobjc-arc', '-fblocks', '-O2', '-c', ROOT / 'tests' / CLIENTS[name], '-o', obj], check=True)
    else:
        sp.run([*cc, '-O', '-whole-module-optimization', '-parse-as-library', '-Xfrontend',
                '-disable-concrete-type-metadata-mangled-name-accessors', '-emit-object',
                ROOT / 'tests' / CLIENTS[name], '-o', obj], check=True)
    imports = lines('nm', '-ju', obj)
    selected = symbols & imports
    if name in ('proxy-values', 'weak-proxy'):
        proxy = {s for s in imports if s.startswith('_$s7Network18ProxyConfigurationV')}
        if not proxy <= selected or not all(any(s.endswith(end) for s in proxy)
                                            for end in ('Ma', 'tcfC', 'Sbvg', 'Sbvs')):
            raise ValueError(f'Unexpected proxy value bindings: {proxy}, missing {proxy - selected}')
        if name == 'weak-proxy':
            selected -= proxy
            cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'Network', '-Xlinker', '-no_data_const']
    if name in ('hosting-layout', 'observed'):
        if '_encoreTrackHostingLayout' not in imports:
            raise ValueError('Expected hosting layout registration')
        selected.add('_encoreTrackHostingLayout')
    if name == 'update-link':
        selected = {'_OBJC_CLASS_$_UIUpdateLink', '_OBJC_CLASS_$_UIUpdateActionPhase'}
        if not selected <= imports:
            raise ValueError('Missing UIUpdateLink references')
    if name == 'plots':
        # Whatever of Charts iOS 16 does not have.
        own = set(lines('nm', '-gjU', ROOT / 'build/mobile' / LIB))
        system = set(re.findall(r'[\w$]+', (args.sdk / 'Charts.tbd').read_text()))
        selected |= {s for s in imports if '6Charts' in s and s in own and s not in system}
        if not any('8LinePlotV' in s for s in selected) or not any('8AreaPlotV' in s for s in selected):
            raise ValueError('Expected both plots')
        cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'Charts']
    if name == 'sync-engine':
        own = set(lines('nm', '-gjU', ROOT / 'build/mobile' / LIB))
        engine = {s for s in imports if '12CKSyncEngineC' in s or '20CKSyncEngineDelegate' in s}
        if len(engine) < 40 or not engine <= own:
            raise ValueError(f'{len(engine)} names of the sync engine, not in the library: {engine - own}')
        selected |= engine
    if name == 'url-parts':
        # iOS 16 has these; forced.txt gives apps ours. The other client asks the system the same (iOS 16.7, or it ends).
        selected |= imports & set((ROOT / 'shims/mobile/forced.txt').read_text().split())
        if len([s for s in selected if '10Foundation3URLV' in s and '14percentEncoded' in s]) != 6:
            raise ValueError('Expected the six parts of a URL')
    if name == 'finance':
        prefix = '_$s10FinanceKit0A5StoreC'
        selected = {prefix + s for s in ('Ma', '8DataTypeOMa', '8DataTypeO09financialD0yA2EmFWC',
                                         '15isDataAvailableySbAC0E4TypeOFZ')}
        if not selected <= imports:
            raise ValueError(f'Missing FinanceKit SDK bindings: {selected - imports}')
    if STORAGE in selected and BRIDGE in imports:
        selected.add(BRIDGE)
    if name in ('arrays', 'split-arrays') and not {STORAGE, BRIDGE} <= selected:
        raise ValueError('Compiler did not generate both static array storage and a Foundation bridge')
    if name in ('controls', 'weak-controls'):
        prefix = '_$s9WidgetKit13ControlCenterC'
        expected = {prefix + s for s in ('Ma', '6sharedACvgZ', '14reloadControls6ofKindySS_tFTj',
                                         '17reloadAllControlsyyFTj',
                                         '15currentControlsSayAA0C4InfoVGyYaKFTjTu')} | {'_$s9WidgetKit11ControlInfoV4kindSSvg'}
        if not expected <= selected:
            raise ValueError(f'Missing ControlCenter SDK bindings: {expected - selected}')
    if name == 'lazy-lifetime':
        if not any('9LazyStateV12wrappedValue' in s for s in selected):
            raise ValueError('Expected LazyState SDK references')
    if name == 'anchors':
        if len([s for s in selected if '19defaultScrollAnchor' in s]) != 4:
            raise ValueError('Expected both defaultScrollAnchor methods and their opaque descriptors')
    if name == 'async-errors':
        for part in ('Scs8IteratorV4next9isolation', 'Scg8IteratorV4next9isolation'):
            if not any(part in s for s in selected):
                raise ValueError('Expected the client to call ' + part)
    if name in ('observed', 'lazy-lifetime'):
        observation = {s for s in imports if s.startswith('_$s11Observation')}
        if not observation or not any('0A9RegistrarV6access' in s for s in observation):
            raise ValueError('Expected ObservationRegistrar client references')
        selected.update(observation)
    if name == 'visibility':
        if len([s for s in selected if '24onScrollVisibilityChange' in s]) != 2:
            raise ValueError('Expected visibility method and opaque result descriptor')
    if name == 'scene':
        changes = {s for s in selected if s.startswith('_$s7SwiftUI5ScenePAAE8onChange') and s.endswith('lF')}
        if len(changes) != 2 or not {s + 'QOMQ' for s in changes} <= selected:
            raise ValueError(f'Expected both Scene.onChange overloads, found {changes}')
    if name == 'traits':
        if not any('23registerForTraitChanges' in s for s in selected) or not any(
                '25unregisterForTraitChanges' in s for s in selected):
            raise ValueError('Missing registration or cancellation method')
    if name == 'control-widget':
        required = {'_$s7SwiftUI13ControlWidgetMp', '_$s7SwiftUI21_ControlWidgetAdaptorVMa',
                    '_$s7SwiftUI21_ControlWidgetAdaptorVyACyxGxcfC',
                    '_$s7SwiftUI17EnvironmentValuesV9WidgetKitE05ShowsE13BackgroundKeyVAA0cI0ADMc',
                    '_$s7SwiftUI17EnvironmentValuesV9WidgetKitE05ShowsE13BackgroundKeyVMa'}
        if not required <= selected:
            raise ValueError(f'Missing ControlWidget references: {required - selected}')
        cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'SwiftUI']
    if name == 'intent-widget':
        # The iOS 16 SDK has no _AppIntents_SwiftUI framework declaration.
        button = '_$s7SwiftUI6ButtonV012_AppIntents_aB0E6intent5labelACyxGqd___xyXEtc0dE00D6IntentRd__lufC'
        if button in imports:
            selected.add(button)
        expected = {button,
                    '_$s9WidgetKit22AppIntentConfigurationVMa',
                    '_$s9WidgetKit22AppIntentConfigurationVyxq_G7SwiftUI0aE0AAMc',
                    '_$s9WidgetKit25AppIntentTimelineProviderMp',
                    '_$ss5NeverO10AppIntents12IntentResultACMc'}
        if not expected <= selected:
            raise ValueError(f'Missing widget ABI references: {expected - selected}')
        cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'AppIntents']
    if name == 'dependency':
        if len([s for s in selected if '25IntentParameterDependencyC' in s]) < 3:
            raise ValueError('Missing dependency type, initializer or getter')
        # The modern compiler also emits unused optional AppIntent protocol requirements.
        cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'AppIntents']
    if name == 'intents':
        for api in ['availableContentTypes', 'allowOpenInPlace', 'supportedContentTypes', 'synonyms']:
            if not any(api in s for s in selected):
                raise ValueError('Missing SDK binding for ' + api)
    if name == 'split-arrays':
        selected.remove(BRIDGE)
        cc += ['-Xlinker', '-no_data_const']
    if name == 'older-section':
        # Section itself stays SwiftUI's; only the version query is ours.
        selected = {s for s in imports if '_stdlib_is' in s and 'VariantVersion' in s or 'isVariantOSVersion' in s}
        if not selected or not any('7SectionV6create10isExpanded' in s for s in imports):
            raise ValueError('Expected a version check and the newer initializer')
        cc += ['-Xlinker', '-no_data_const']
    if name in ('section', 'encore-section'):
        # Use the existing variant-version adapter for Catalyst's SDK
        # check, and exercise the native weak SwiftUI references separately.
        selected = {'_$ss33_stdlib_isVariantOSVersionAtLeastyBi1_Bw_BwBwtF'}
        section = {s for s in imports if s.startswith('_$s7SwiftUI7SectionV')}
        for part in ('V6create10isExpanded', 'VMa', 'GAA4View'):
            if not any(part in s for s in section):
                raise ValueError('Missing Section SDK reference for ' + part)
        cc += ['-Xlinker', '-weak_framework', '-Xlinker', 'SwiftUI', '-Xlinker', '-no_data_const']
        if name == 'encore-section':
            # Only the newer initializer names Encore. Metadata and View
            # conformance still name SwiftUI and must use the same layout.
            initializer = {s for s in section if 'V6create10isExpanded' in s}
    exports = {'_encore_symbol'} if name == 'weak-controls' else selected
    tbd.write_text("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-maccatalyst ]\n"
                   f"install-name: '{link}'\nexports:\n  - targets: [ arm64-maccatalyst ]\n"
                   "    symbols: [ " + ',\n               '.join(sorted(exports)) + " ]\n...\n")
    if name == 'weak-controls':
        # Keep the dependency on Encore explicit but bind the SDK symbols
        # weakly to WidgetKit itself, precisely as an older client would.
        guard = work / 'guard.o'
        sp.run(['clang', '-target', 'arm64-apple-ios18.0-macabi', '-O2', '-c',
                ROOT / 'tests/widgets/CheckWeak.c', '-o', guard], check=True)
        sp.run([*cc, obj, guard, '-Xlinker', '-needed_library', '-Xlinker', tbd,
                '-Xlinker', '-weak_framework', '-Xlinker', 'WidgetKit',
                '-Xlinker', '-no_data_const', '-o', binary], check=True)
    else:
        frameworks = ['-framework', 'UIKit', '-framework', 'Foundation', '-framework', 'QuartzCore'] if name in ('update-link', 'hosting-layout') else []
        sp.run([*cc, obj, tbd, *frameworks, '-o', binary], check=True)
    if name == 'encore-section':
        # Keep the fixture's required Encore dependency. -weak_library
        # would make the whole dependency optional, unlike these clients.
        data = bytearray(binary.read_bytes())
        linkage = parse_imports(data)
        ordinal = linkage['ord_libs'].index(link) + 1
        for entry in linkage['entries']:
            if entry['name'] in initializer:
                set_import_ordinal(data, entry, ordinal)
        binary.write_bytes(data)
    target_platform(binary, device=True, preserve_minimum=True)
    sp.run(['codesign', '-fs', '-', binary], check=True)
    sp.run(['codesign', '--verify', '--strict', binary], check=True)
    imports = client_linkage(binary)
    if name == 'weak-proxy':
        weak = {e['name'] for e in imports['entries'] if e['leaf'] == 'Network' and e['weak']}
        if not proxy <= weak:
            raise ValueError(f'Missing weak proxy imports: {proxy - weak}')
    if name in ('section', 'encore-section'):
        weak = {e['name'] for e in imports['entries'] if e['leaf'] == 'SwiftUI' and e['weak']}
        if name == 'encore-section':
            if initializer != {e['name'] for e in imports['entries'] if e['libpath'] == link and e['weak']}:
                raise ValueError('Expected a weak Section initializer from Encore')
            section -= initializer
        if not section <= weak:
            raise ValueError(f'Expected weak SwiftUI Section bindings for {section - weak}')
    if name == 'split-arrays' and not any(e['name'] == BRIDGE and e['leaf'] == 'Foundation'
                                          and not e['weak'] for e in imports['entries']):
        raise ValueError('Expected the system converter and a newer client storage ABI')
    if name == 'weak-controls':
        if link not in imports['ord_libs']:
            raise ValueError('Missing explicit compatibility dependency')
        bound = {e['name'] for e in imports['entries'] if e['leaf'] == 'WidgetKit' and e['weak']}
    else:
        bound = {e['name'] for e in imports['entries'] if e['libpath'] == link and not e['weak']}
    if bound != selected:
        raise ValueError(f'Client did not bind these required imports as expected: {bound ^ selected}')
    print(name, len(bound), 'weak SDK references' if name == 'weak-controls' else 'shared definitions bound', flush=True)
    return binary


def run(helper, shared, clients, installed):
    dep = f"echo '{sha256(shared.read_bytes()).hexdigest()}  /usr/lib/{LIB}' | sha256sum -c - >&2;" if installed else ''
    dest = sp.check_output([helper, f'set -e; {dep} mktemp -d /usr/local/bin/encore-typed.XXXXXXXX'], text=True).strip()
    if not re.fullmatch('/usr/local/bin/encore-typed[.][A-Za-z0-9]{8}', dest):
        raise ValueError('Invalid device path')
    def remote(cmd, data=None):
        sp.run([helper, f"set -eu; cd '{dest}'; " + cmd], input=data, check=True)
    files = {p.name: p for p in clients}
    if not installed and shared is not None:
        files[LIB] = shared
    try:
        for name, path in files.items():
            remote(f"cat > {name}; echo '{sha256(path.read_bytes()).hexdigest()}  {name}' | sha256sum -c -; chmod 755 {name}", path.read_bytes())
        for client in clients:
            remote(f'./{client.name}')
    finally:
        remote('rm -f ' + ' '.join(files) + f"; rmdir '{dest}'")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--phone', type=Path)
    parser.add_argument('--library', type=Path, default=ROOT / 'build/mobile' / LIB)
    parser.add_argument('--sdk', type=Path, default=os.getenv('ENCORE_IOS16_TBDS', '/private/tmp/ios16_tbds'))
    parser.add_argument('--client', choices=CLIENTS, action='append')
    parser.add_argument('--installed', action='store_true')
    args = parser.parse_args()
    sdk = Path(sp.check_output(['xcrun', '--show-sdk-path'], text=True).strip())
    symbols = {sym for _, sym in collect(sdk, args.sdk, args.library)}
    link = ('/usr/lib/' if args.installed else '@loader_path/') + LIB
    with tempfile.TemporaryDirectory() as temp:
        clients = [build(Path(temp), name, sdk, symbols, link) for name in (args.client or CLIENTS)]
        if args.phone:
            run(args.phone, args.library, clients, args.installed)
