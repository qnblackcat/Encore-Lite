#!/usr/bin/env python3
"""Compare the native Mach-O rewriter with scripts/rewrite_app.py on real apps, byte for byte, before signing.

  parity_macho.py [--work FOLDER] [bundle id ...]     default: the apps that stay on iOS 16's SwiftUI

Both get the same findings (missing.json, overlay.json and unavailable.json of the app's last rewrite).
"""
import argparse
import json
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import macho  # noqa: E402
import rewrite_app as ra  # noqa: E402

TOOL = ROOT / 'build/tweak/host/encore-patch'
DATA = ROOT / 'build/tweak/data'
COMPAT_LIB = ROOT / 'build/mobile/EncoreApps16.dylib'
COMPAT = '/usr/lib/EncoreApps16.dylib'
APPS = ['com.buffer.buffer', 'com.openai.chat', 'com.anthropic.claude', 'com.getdropbox.Dropbox', 'com.duolingo.DuolingoMobile',
        'com.google.gemini', 'com.facebook.hatch', 'com.ubercab.UberClient', 'com.linkedin.LinkedIn', 'co.anysphere.sand',
        'com.todoist.ios', 'com.google.ios.youtube']


def findings(work):
    """The app's saved findings, for both tools."""
    load = lambda n: json.loads((work / n).read_text())
    missing, overlay, unavailable = load('missing.json'), load('overlay.json'), load('unavailable.json')
    lines = ['unresolved\t%s\t%s\n' % (leaf, n) for leaf, names in missing.items() for n in names]
    lines += ['overlay\t%s\t%s\n' % (leaf, n) for leaf, names in overlay.items() for n in names]
    lines += ['unavailable\t%s\t\n' % leaf for leaf in unavailable]
    return missing, overlay, unavailable, ''.join(lines)


def reference(app, missing, overlay, unavailable, out, native):
    """What rewrite_app.py's main() does up to signing. Returns {relative path: reason} of images it leaves alone.

    Only the native tool converts the older LC_DYLD_INFO format (classic_fixups.py tests that): the ones it did are converted by it
    here too."""
    missing = {k: set(v) for k, v in missing.items()}
    overlay = {k: set(v) for k, v in overlay.items()}
    for tbd in sorted(Path(ra.IOS16_TBDS).iterdir()):
        if tbd.name.startswith('libswift') and tbd.name.endswith('.dylib.tbd'):
            leaf = tbd.name[len('libswift'):-len('.dylib.tbd')]
            extra = ra.ios16_exports('/usr/lib/swift/libswift%s.dylib' % leaf) - \
                ra.ios16_exports('/System/Library/Frameworks/%s.framework/%s' % (leaf, leaf))
            if extra:
                overlay.setdefault(leaf, set()).update(extra)
    catalog, exports = ra.load_catalog(ROOT / 'build/sdk/SDK16.tsv'), ra.load_exports(COMPAT_LIB)
    forced = ra.load_set(ROOT / 'shims/mobile/forced.txt')
    libraries = ra.reexported_libraries(COMPAT_LIB)
    reexported = set().union(*(ra.ios16_exports(p) for p in libraries))
    overlays = {leaf for leaf in map(ra.overlay_leaf_for_library, libraries) if leaf}
    widgets, skipped = ra.widget_extensions(app), {}
    for src in ra.macho_files(app):
        rel = str(Path(src).relative_to(app))
        dst = out / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        try:
            ra.rewrite_macho(src, dst, catalog, missing, exports, forced, COMPAT, [], False, overlay, overlays, reexported,
                             frozenset(unavailable), {}, False, widget=any(rel.startswith(w + '/') for w in widgets))
        except ValueError as e:
            skipped[rel] = str(e)
            if 'LC_DYLD_CHAINED_FIXUPS' in str(e) and (native / rel).is_file():
                converted = dst.with_name(dst.name + '.chained')
                subprocess.run([TOOL, 'chain', src, converted], check=True)
                ra.rewrite_macho(converted, dst, catalog, missing, exports, forced, COMPAT, [], False, overlay, overlays, reexported,
                                 frozenset(unavailable), {}, False, widget=any(rel.startswith(w + '/') for w in widgets))
                converted.unlink()
                del skipped[rel]
    return skipped


def compare(args):
    bundle, root = args
    work = Path(root) / bundle
    app = next((work / 'decrypted/Payload').glob('*.app'))
    missing, overlay, unavailable, tsv = findings(work)
    with tempfile.TemporaryDirectory(prefix='encore-parity') as d:
        d = Path(d)
        (d / 'findings.tsv').write_text(tsv)
        r = subprocess.run([TOOL, 'rewrite', app, d / 'native', DATA, COMPAT_LIB, '--tbds', ra.IOS16_TBDS, '--findings', d / 'findings.tsv'],
                           capture_output=True, text=True)
        if r.returncode:
            return bundle, 0, 0, ['native tool failed: ' + r.stderr[-300:]]
        skipped = reference(app, missing, overlay, unavailable, d / 'python', d / 'native')
        bad, same = [], 0
        native = {str(p.relative_to(d / 'native')) for p in (d / 'native').rglob('*') if p.is_file() and p.suffix != '.metallib'}
        python = {str(p.relative_to(d / 'python')) for p in (d / 'python').rglob('*') if p.is_file()}
        for rel in sorted(native ^ python):
            bad.append('%s: only %s rewrote it (%s)' % (rel, 'native' if rel in native else 'python', skipped.get(rel, '')))
        for rel in sorted(native & python):
            a, b = (d / 'native' / rel).read_bytes(), (d / 'python' / rel).read_bytes()
            if a == b:
                same += 1
                continue
            at = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
            note = ''
            try:
                x, y = macho.parse_imports(a), macho.parse_imports(b)
                diff = [(m['name'], m['leaf'], m['weak'], n['leaf'], n['weak']) for m, n in zip(x['entries'], y['entries'])
                        if (m['name'], m['libpath'], m['weak']) != (n['name'], n['libpath'], n['weak'])]
                note = '%d imports differ, e.g. (name, native, weak, python, weak) %s; libraries %s' % (
                    len(diff), diff[:3], 'same' if x['ord_libs'] == y['ord_libs'] else 'differ')
            except Exception as e:
                note = str(e)
            bad.append('%s: first difference at %#x; %s' % (rel, at, note))
    return bundle, same, len(skipped), bad


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--work', default=str(ROOT / 'local/rewrite'))
    ap.add_argument('apps', nargs='*')
    a = ap.parse_args()
    total = failed = 0
    with ProcessPoolExecutor(2) as pool:         # each app needs up to 400 MB of disk
        for bundle, same, skipped, bad in pool.map(compare, [(b, a.work) for b in a.apps or APPS]):
            print('%-32s %3d identical, %d left alone by both, %d different' % (bundle, same, skipped, len(bad)), flush=True)
            for line in bad[:6]:
                print('    ' + line[:600])
            total += same
            failed += len(bad)
    print('%d binaries identical, %d different' % (total, failed))
    return 1 if failed or not total else 0


if __name__ == '__main__':
    sys.exit(main())
