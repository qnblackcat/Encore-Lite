#!/usr/bin/env python3
"""Check that updating the package brings patched apps up to date: patching with an older package and then rewriting with this one
gives every import the same provider as patching the App Store's files with this one.

  update.py --old PACKAGE.deb [--work FOLDER] [--embed] [bundle id ...]

--embed does it the way of rootless jailbreaks, where the libraries are inside the app.
"""
import argparse
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import parity_macho as pm  # noqa: E402
from parity_macho import DATA, COMPAT_LIB, TOOL, macho, ra  # noqa: E402


def bindings(path):
    """{name: install names of its providers}, or None when the image has no chained fixups."""
    try:
        entries = macho.parse_imports(Path(path).read_bytes())['entries']
    except ValueError:
        return None
    out = {}
    for e in entries:
        out.setdefault(e['name'], set()).add(e['libpath'] or '')
    return out


def as_good(name, fresh, updated):
    """The update may know better than a fresh patch: some apps name the wrong library for a weak import. A framework and its Swift
    overlay count as one, because the stub files do not say which of the two has a name when a Mac runs this."""
    leaf = lambda paths: {macho.lib_leaf(p).removeprefix('libswift') for p in paths}
    provides = lambda p: name in ra.ios16_exports(p) or p == pm.COMPAT and any(name in ra.ios16_exports(r) for r in ra.reexported_libraries(COMPAT_LIB))
    return leaf(fresh) == leaf(updated) or all(map(provides, updated))


def check(args):
    bundle, work, old, embed = args
    app = next((Path(work) / bundle / 'decrypted/Payload').glob('*.app'))
    tsv = pm.findings(Path(work) / bundle)[3]
    with tempfile.TemporaryDirectory(prefix='encore-update') as d:
        d = Path(d)
        (d / 'findings.tsv').write_text(tsv)
        new = {'lib': COMPAT_LIB, 'data': DATA}
        was = {'lib': old / 'usr/lib/EncoreApps16.dylib', 'data': old / 'usr/share/encore-lite'}
        libraries = d / 'libraries'
        libraries.mkdir()
        moved = 'usr/lib/encore-lite/*', 'System/Library/Frameworks/*/*'     # since 0.3.2, and before
        for p in [*old.glob('usr/lib/swift/*.dylib'), *(p for m in moved for p in old.glob(m)), COMPAT_LIB]:
            if p.is_file():
                (libraries / p.name).write_bytes(p.read_bytes())

        def rewrite(source, to, by, *more):
            r = subprocess.run([TOOL, 'rewrite', source, to, by['data'], by['lib'], '--tbds', ra.IOS16_TBDS, '--findings', d / 'findings.tsv',
                                *(['--embed', libraries] if embed else []), *more], capture_output=True, text=True)
            if r.returncode:
                raise RuntimeError(bundle + ': ' + r.stderr[-300:])
            return [line.strip()[:120] for line in r.stdout.splitlines() if 'Frameworks/encore-lite/' in line]
        subprocess.run(['cp', '-cR', app, d / 'patched.app'], check=True)
        rewrite(app, d / 'first', was)
        merge(d / 'first', d / 'patched.app')
        ours = rewrite(d / 'patched.app', d / 'second', new, '--again', 'yes')
        merge(d / 'second', d / 'patched.app')
        rewrite(app, d / 'fresh', new)
        files, names, wrong = 0, 0, ['took a library of ours for one of the app: ' + line for line in ours]
        for f in sorted((d / 'fresh').rglob('*')):
            if not f.is_file() or f.suffix == '.metallib' or 'encore-lite' in f.parts:
                continue
            rel = f.relative_to(d / 'fresh')
            a, b = bindings(f), bindings(d / 'patched.app' / rel)
            if a is None or b is None:
                if (a is None) != (b is None):
                    wrong.append('%s: only one can be read' % rel)
                continue
            files, names = files + 1, names + len(a)
            wrong += ['%s: only one imports %s' % (rel, n) for n in sorted(a.keys() ^ b.keys())]
            wrong += ['%s: %s from %s instead of %s' % (rel, n, ', '.join(b[n]), ', '.join(a[n]))
                      for n in sorted(a.keys() & b.keys()) if not as_good(n, a[n], b[n])]
        return bundle, files, names, wrong


def merge(source, target):
    for f in source.rglob('*'):
        if f.is_file():
            to = target / f.relative_to(source)
            to.parent.mkdir(parents=True, exist_ok=True)
            f.replace(to)


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument('--old', type=Path, required=True)
    a.add_argument('--work', type=Path, default=pm.ROOT / 'local/rewrite')
    a.add_argument('--embed', action='store_true')
    a.add_argument('apps', nargs='*')
    a = a.parse_args()
    with tempfile.TemporaryDirectory(prefix='encore-old') as d:
        subprocess.run(['/bin/bash', '-c', 'ar -p "$1" "$(ar -t "$1" | grep ^data)" | tar -xf - -C "$2"', '-', str(a.old), d], check=True)
        jobs = [(b, a.work, Path(d), a.embed) for b in a.apps or pm.APPS if (a.work / b).is_dir()]
        bad = 0
        with ProcessPoolExecutor(4) as pool:
            for bundle, files, names, wrong in pool.map(check, jobs):
                print('%-34s %3d files %6d imports %d different' % (bundle, files, names, len(wrong)), flush=True)
                for w in wrong[:6]:
                    print('   ', w[:200])
                bad += bool(wrong)
    sys.exit(bool(bad))


if __name__ == '__main__':
    main()
