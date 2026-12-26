#!/usr/bin/env python3
"""Build the Sileo packages from the compatibility components in build/ and the sources in this folder.

  build.py [--host]      --host: only the Mac build of encore-patch, for tweak/tests

Output: build/tweak/dev.px86.encore-lite_<version>_<architecture>.deb. The architecture says what kind of jailbreak a package is
for, not which chip: iphoneos-arm is rootful, iphoneos-arm64 rootless and iphoneos-arm64e RootHide. No Apple files go in;
components() lists everything.
"""
import hashlib
import io
import lzma
import plistlib
import shutil
import subprocess
import sys
import tarfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
OUT = ROOT / 'build/tweak'
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'scripts/modern/relink27'))
import build_ios16_tbds  # noqa: E402
import dsc  # noqa: E402
import rewrite_app  # noqa: E402
from apple_platform import target_platform  # noqa: E402

PATCHER = [HERE / 'patcher' / n for n in ('metallib.cpp', 'fixups.cpp', 'rewrite.cpp', 'exports.cpp', 'main.mm')]
FLAGS = ['-O2', '-Wall', '-Werror', '-Wno-missing-field-initializers', '-framework', 'Foundation']
SUPPORT = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip() + '/System/iOSSupport/'
UIKIT = ('-iframework', SUPPORT + 'System/Library/Frameworks', '-isystem', SUPPORT + 'usr/include', '-framework', 'UIKit')
TIME = 1797984000      # fixed, so the same inputs give the same package
# architecture -> its number in patcher/main.mm, where its files are, whether the libraries are copied into the apps, and how its launchd
# jobs name one of iOS's own files (RootHide's tools take every path inside the jailbreak's folder).
JAILBREAKS = {'iphoneos-arm': (0, '', False, ''), 'iphoneos-arm64': (1, '/var/jb', True, ''), 'iphoneos-arm64e': (2, '', True, '/rootfs')}
COMPAT = '/usr/lib/EncoreApps16.dylib'
DATA = 'usr/share/encore-lite/'
TWEAKS = 'Library/MobileSubstrate/DynamicLibraries/'


def run(*args):
    subprocess.run([str(a) for a in args], check=True)


def device(sources, name, *flags, entitlements=None, architectures=('arm64',)):
    """Compile for the phone with the Mac SDK's Catalyst side, then mark the result as iOS 16.

    A program for apps is arm64 on every chip, as the apps are. What goes into iOS's own programs has to be arm64e too, which they are
    from the A12 on."""
    out = OUT / 'device' / name
    out.parent.mkdir(parents=True, exist_ok=True)
    sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()
    parts = []
    for architecture in architectures:
        part = out.with_name(out.name + '.' + architecture)
        run('clang++' if any(str(s).endswith(('.cpp', '.mm')) for s in sources) else 'clang', '-target', architecture + '-apple-ios16.0-macabi',
            '-isysroot', sdk, '-mcpu=' + {'arm64': 'apple-a9', 'arm64e': 'apple-a12'}[architecture], '-fobjc-arc', *sources, *FLAGS, *flags, '-o', part)
        target_platform(part, device=True)
        run('strip', '-x', part)
        parts.append(part)
    run('lipo', '-create', *parts, '-output', out) if len(parts) > 1 else shutil.copy(parts[0], out)
    for part in parts:
        part.unlink()
    run('ldid', '-S%s' % (entitlements or ''), out)
    return out


def own_versions():
    """Names EncoreApps16 implements itself although an iOS 16 library has them, as 'library<TAB>name' lines.

    The phone reads exports from its real libraries, where rewrite_app.py goes by stubs that lack these. All of an app's
    binaries have to agree: with PHPickerFilter from the overlay in one and from EncoreApps16 in another, they are two types.
    """
    cache = dsc.Cache(str(build_ios16_tbds.CACHE))
    own = rewrite_app.load_exports(ROOT / 'build/mobile/EncoreApps16.dylib')
    lines = []
    for path in sorted(cache.by_path):
        stub = rewrite_app.ios16_exports(path) if build_ios16_tbds.wanted(path) else None
        if stub:
            lines += ['%s\t%s\n' % (path, name) for name in sorted((own - stub) & build_ios16_tbds.exports(cache, path))]
    return ''.join(lines).encode()


def data_files():
    """The rewriter's lists: names newer SDKs have and iOS 16 lacks, by library, and names with special handling."""
    data = OUT / 'data'
    data.mkdir(parents=True, exist_ok=True)
    (data / 'catalog.tsv').write_bytes((ROOT / 'build/sdk/SDK16.tsv').read_bytes() + own_versions())
    (data / 'forced.txt').write_bytes((ROOT / 'shims/mobile/forced.txt').read_bytes())
    split = ('shims/swift-darwin/errno.txt', 'shims/swift-darwin/stdio.txt', 'shims/swift-signal/reexports.txt')
    (data / 'split-overlays.txt').write_bytes(b''.join((ROOT / p).read_bytes() for p in split))
    return data


def side_by_side(library):
    """A copy that finds EncoreApps16 in its own folder, for the libraries that are copied into apps (rootless)."""
    out = OUT / 'device/embedded' / library.name
    out.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy(library, out)
    if COMPAT in subprocess.check_output(['otool', '-L', library], text=True):
        run('install_name_tool', '-change', COMPAT, '@loader_path/EncoreApps16.dylib', out)
        run('codesign', '-f', '-s', '-', out)
    return out


def job(label, program, **more):
    return plistlib.dumps(dict(Label=label, ProgramArguments=program, RunAtLoad=True, UserName='root', **more))


def components(jailbreak, patcher, installer, launch, store, cellular, data):
    """Every file of the package: path below the jailbreak's root -> (contents, mode)."""
    _number, root, embeds, system = jailbreak
    build = ROOT / 'build'
    libraries = {
        'usr/lib/EncoreApps16.dylib': build / 'mobile/EncoreApps16.dylib',
        'usr/lib/swift/libswiftObservation.dylib': build / 'observation/libswiftObservation.dylib',
        'usr/lib/swift/libswiftSynchronization.dylib': build / 'synchronization/libswiftSynchronization.dylib',
        'usr/lib/swift/libswift_errno.dylib': build / 'swift-darwin/libswift_errno.dylib',
        'usr/lib/swift/libswift_stdio.dylib': build / 'swift-darwin/libswift_stdio.dylib',
        'usr/lib/swift/libswift_signal.dylib': build / 'swift-signal/libswift_signal.dylib',
        'System/Library/Frameworks/ImagePlayground.framework/ImagePlayground': build / 'image-playground/ImagePlayground',
        'System/Library/Frameworks/ContactProvider.framework/ContactProvider': build / 'contacts/ContactProvider',
    }
    beside = 'usr/lib/'             # the folder of EncoreApps16
    if not embeds:                  # /System is read-only on some rootful jailbreaks (relocatedPaths in main.mm)
        libraries = {('usr/lib/encore-lite/' + p.name if name.startswith('System/') else name): p for name, p in libraries.items()}
    if embeds:                      # encore-patch copies them from one folder into the apps (kProvided in main.mm)
        beside = 'usr/lib/encore-lite/'
        libraries = {beside + p.name: side_by_side(p) for p in libraries.values()}
    binaries = {
        **libraries,
        'usr/bin/encore-patch': patcher,
        'usr/libexec/encore-lite/decrypt': build / 'decrypt/ipadecrypt-helper-arm64',
        'usr/libexec/encore-lite/widget-memory': build / 'widget-memory/encore-widget-memory',
        TWEAKS + 'EncoreUIKit16.dylib': build / 'uikit/EncoreUIKit16.dylib',
        TWEAKS + 'EncoreInstaller.dylib': installer,
        TWEAKS + 'EncoreLaunch.dylib': launch,
        TWEAKS + 'EncoreStore.dylib': store,
        TWEAKS + 'EncoreCellular.dylib': cellular,
    }
    texts = {
        TWEAKS + 'EncoreUIKit16.plist': ROOT / 'shims/uikit/EncoreUIKit16.plist',
        TWEAKS + 'EncoreInstaller.plist': HERE / 'installer/EncoreInstaller.plist',
        TWEAKS + 'EncoreLaunch.plist': HERE / 'launch/EncoreLaunch.plist',
        TWEAKS + 'EncoreStore.plist': HERE / 'store/EncoreStore.plist',
        TWEAKS + 'EncoreCellular.plist': HERE / 'cellular/EncoreCellular.plist',
        'usr/share/doc/encore-lite/LICENSE': ROOT / 'LICENSE',
        'usr/share/doc/encore-lite/THIRD_PARTY_NOTICES.md': ROOT / 'THIRD_PARTY_NOTICES.md',
        'usr/share/doc/encore-lite/ipadecrypt-LICENSE': ROOT / 'third_party/ipadecrypt-helper/LICENSE',
        **{'usr/share/doc/encore-lite/' + p.name: p for p in sorted((ROOT / 'docs/licenses').iterdir())},
        **{DATA + p.name: p for p in sorted(data.iterdir())},
    }
    files = {k: (v.read_bytes(), 0o755) for k, v in binaries.items()}
    files.update({k: (v.read_bytes(), 0o644) for k, v in texts.items()})
    # Apps that see the phone as it is (shims/mobile/JailbreakHiding.m).
    for name in (ROOT / 'shims/modern/show-jailbreak.txt').read_text().split():
        files[beside + 'encore27/show-jailbreak/' + name] = (b'', 0o644)
    # The Encore Lite control app on the Home Screen. One arm64 app on every chip; apps live under the jailbreak root's /Applications.
    appdir = ROOT / 'build/app/EncoreLite.app'
    for p in sorted(appdir.rglob('*')):
        if p.is_file() and not p.name.startswith('._'):
            files['Applications/EncoreLite.app/' + str(p.relative_to(appdir))] = (p.read_bytes(), 0o755 if p.name == 'EncoreLite' else 0o644)
    jobs = 'Library/LaunchDaemons/%s.plist'
    files[jobs % 'dev.encore.widget-memory'] = (job('dev.encore.widget-memory', [root + '/usr/libexec/encore-lite/widget-memory'], KeepAlive=True), 0o644)
    files[jobs % 'dev.encore.patch'] = (job(
        'dev.encore.patch', [root + '/usr/bin/encore-patch', 'auto'], WatchPaths=[system + '/var/containers/Bundle/Application', system + '/private/var/tmp/encore-choices'], StartInterval=1800,
        ProcessType='Interactive', EnablePressuredExit=False, StandardOutPath=root + '/var/log/encore-patch.log',
        StandardErrorPath=root + '/var/log/encore-patch.log',
        EnvironmentVariables={'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}), 0o644)
    return files


def archive(files):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode='w', format=tarfile.GNU_FORMAT) as tar:
        def add(name, data=None, mode=0o755):
            entry = tarfile.TarInfo('./' + name if name else './')
            entry.mtime, entry.uname, entry.gname, entry.mode = TIME, 'root', 'wheel', mode
            entry.type = tarfile.DIRTYPE if data is None else tarfile.REGTYPE
            entry.size = len(data or b'')
            tar.addfile(entry, io.BytesIO(data) if data is not None else None)
        for folder in sorted({'/'.join(n.split('/')[:i]) for n in files for i in range(n.count('/') + 1)}):
            add(folder)
        for name, (data, mode) in sorted(files.items()):
            add(name, data, mode)
    return lzma.compress(raw.getvalue(), preset=9)


def package(architecture, files):
    root = JAILBREAKS[architecture][1]
    fill = lambda name: (HERE / 'package' / name).read_text().replace('@ARCHITECTURE@', architecture).replace('@ROOT@', root).replace(
        '@STATE@', '/var/root/Library/encore-lite' if architecture == 'iphoneos-arm64' else '/var/lib/encore-lite')     # kState in main.mm
    files = {root.lstrip('/') + '/' * bool(root) + name: file for name, file in files.items()}
    for name, (data, _mode) in files.items():
        assert not name.startswith('System/'), 'read-only on some phones: ' + name
        assert b'/Users/' not in data, 'local path in ' + name
    control = fill('control')
    size = sum(len(d) for d, _ in files.values()) // 1024
    meta = {'control': ((control.rstrip('\n') + '\nInstalled-Size: %d\n' % size).encode(), 0o644),
            'md5sums': (''.join('%s  %s\n' % (hashlib.md5(d).hexdigest(), n) for n, (d, _) in sorted(files.items())).encode(), 0o644)}
    for script in ('preinst', 'postinst', 'prerm', 'postrm'):
        meta[script] = (fill(script).encode(), 0o755)
    fields = dict(line.split(': ', 1) for line in control.splitlines() if ': ' in line and line[0] != ' ')
    out = OUT / ('%s_%s_%s.deb' % (fields['Package'], fields['Version'], fields['Architecture']))
    deb = b'!<arch>\n'
    for name, data in (('debian-binary', b'2.0\n'), ('control.tar.xz', archive(meta)), ('data.tar.xz', archive(files))):
        deb += ('%-16s%-12d%-6d%-6d%-8s%-10d`\n' % (name, TIME, 0, 0, '100644', len(data))).encode() + data + b'\n' * (len(data) % 2)
    out.write_bytes(deb)
    return out


def main():
    if sys.argv[1:] not in ([], ['--host']):        # a build replaces the packages of the version in package/control
        sys.exit('usage: build.py [--host]')
    (OUT / 'host').mkdir(parents=True, exist_ok=True)
    data = data_files()
    if '--host' in sys.argv:
        run('clang++', '-std=c++17', '-fobjc-arc', *PATCHER, *FLAGS, '-o', OUT / 'host/encore-patch')
        return
    run('bash', str(ROOT / 'scripts/build_decrypt_helper.sh'))      # always: 0.4.0 and 0.4.1 had one whose source was never committed
    run('bash', str(HERE / 'app' / 'build_app.sh'))     # the Home Screen control app (one arm64 bundle for every package)
    with ThreadPoolExecutor() as pool:
        host = pool.submit(run, 'clang++', '-std=c++17', '-fobjc-arc', *PATCHER, *FLAGS, '-o', OUT / 'host/encore-patch')
        built = {}
        for architecture, (number, root, _embeds, _system) in JAILBREAKS.items():
            built[architecture] = (
                pool.submit(device, PATCHER, architecture + '/encore-patch', '-std=c++17', '-DENCORE_JAILBREAK=%d' % number,
                            entitlements=HERE / 'patcher/entitlements.plist'),
                *(pool.submit(device, [HERE / folder / (name + '.m')], '%s/%s.dylib' % (architecture, name), '-dynamiclib', '-install_name',
                              '%s/%s%s.dylib' % (root, TWEAKS, name), *more, architectures=('arm64', 'arm64e'))
                  for folder, name, more in (('installer', 'EncoreInstaller', ()), ('launch', 'EncoreLaunch', ()), ('cellular', 'EncoreCellular', ()), ('store', 'EncoreStore', (*UIKIT, '-framework', 'QuartzCore')))))
        host.result()
        for architecture, (patcher, installer, launch, cellular, store) in built.items():
            files = components(JAILBREAKS[architecture], patcher.result(), installer.result(), launch.result(), store.result(), cellular.result(), data)
            out = package(architecture, files)
            print('%s: %d files, %.1f MB' % (out, len(files), out.stat().st_size / 1e6))


if __name__ == '__main__':
    main()
