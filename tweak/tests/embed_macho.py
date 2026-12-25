#!/usr/bin/env python3
"""Check the rootless form of rewritten apps: the package's libraries are inside the app, and every binary finds them.

  embed_macho.py [--work FOLDER] [bundle id ...]

Rewrites each app twice with the Mac build of encore-patch, for a rootful jailbreak (which parity_macho.py compares with
rewrite_app.py) and with --embed. The two may differ only in the paths of the libraries that moved: same imports, same
ordinals, same bytes after the load commands. Needs the package built (tweak/build.py).
"""
import argparse
import os
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tweak/tests'))
from parity_macho import APPS, COMPAT_LIB, DATA, TOOL, findings  # noqa: E402
import rewrite_app as ra  # noqa: E402

LIBRARIES = ROOT / 'build/tweak/device/embedded'
FOLDER = 'Frameworks/encore-lite'
PROVIDED = {'EncoreApps16.dylib': '/usr/lib/EncoreApps16.dylib',
            **{n: '/usr/lib/swift/' + n for n in ('libswiftObservation.dylib', 'libswiftSynchronization.dylib', 'libswift_errno.dylib',
                                                  'libswift_stdio.dylib', 'libswift_signal.dylib')},
            **{n: '/System/Library/Frameworks/%s.framework/%s' % (n, n) for n in ('ImagePlayground', 'ContactProvider')}}
LOADS = (0xC, 0x80000018, 0x8000001F, 0x80000023, 0x20)


def commands(data):
    """(load commands as (command, bytes before a library's path, path) or raw bytes, end of the commands, first file content)."""
    count, size = struct.unpack_from('<II', data, 16)
    out, at, first = [], 32, len(data)
    for _ in range(count):
        cmd, length = struct.unpack_from('<II', data, at)
        raw = data[at:at + length]
        if cmd in LOADS:
            name = struct.unpack_from('<I', raw, 8)[0]
            out.append((cmd, raw[8:name], raw[name:].split(b'\0')[0].decode()))
        else:
            out.append(raw)
        if cmd == 0x19:
            for i in range(struct.unpack_from('<I', raw, 64)[0]):
                offset = struct.unpack_from('<I', raw, 72 + i * 80 + 48)[0]
                first = min(first, offset or first)
        at += length
    assert at == 32 + size, 'load commands do not add up'
    return out, at, first


def compare(rel, plain, moved, folder):
    a, _, first = commands(plain)
    b, end, _ = commands(moved)
    if end > first or plain[first:] != moved[first:] or len(a) != len(b) or any(moved[end:first]):
        return 'more than the load commands changed'
    for x, y in zip(a, b):
        if x == y and (isinstance(x, bytes) or x[2] not in PROVIDED.values()):
            continue
        if isinstance(x, bytes) or isinstance(y, bytes) or x[:2] != y[:2] or not y[2].startswith(('@loader_path/', '@rpath/e/')):
            return 'unexpected load command %s -> %s' % (x[:3], y[:3])
        if y[2].startswith('@rpath/e/'):
            target = os.path.join('Frameworks/e', y[2].removeprefix('@rpath/e/'))
        else:
            target = os.path.normpath(os.path.join(os.path.dirname(rel), y[2].removeprefix('@loader_path/')))
        if os.path.dirname(target) not in (FOLDER, 'Frameworks/e') or PROVIDED.get(os.path.basename(target)) != x[2] or not (folder / target).is_file():
            return '%s now loads %s, which is not there' % (x[2], target)
    return None


def check(args):
    bundle, root = args
    work = Path(root) / bundle
    app = next((work / 'decrypted/Payload').glob('*.app'))
    with tempfile.TemporaryDirectory(prefix='encore-embed') as d:
        d = Path(d)
        (d / 'f.tsv').write_text(findings(work)[3])
        for out, more in (('plain', []), ('moved', ['--embed', LIBRARIES])):
            r = subprocess.run([TOOL, 'rewrite', app, d / out, DATA, COMPAT_LIB, '--tbds', ra.IOS16_TBDS, '--findings', d / 'f.tsv', *more],
                               capture_output=True, text=True)
            if r.returncode:
                return bundle, 0, [], ['%s failed: %s' % (out, r.stderr[-300:])]
        files = lambda n: {str(p.relative_to(d / n)) for p in (d / n).rglob('*') if p.is_file()}
        plain, moved, bad, same = files('plain'), files('moved'), [], 0
        embedded = sorted(os.path.basename(p) for p in moved if p.startswith(FOLDER + '/'))
        ours = {p for p in moved if p.startswith(FOLDER + '/')}
        bad += ['%s: only in the rootful result' % p for p in sorted(plain - moved)]
        for rel in sorted(moved - ours):
            source = d / 'plain' / rel if rel in plain else app / rel
            x, y = source.read_bytes(), (d / 'moved' / rel).read_bytes()
            why = compare(rel, x, y, d / 'moved') if x[:4] == b'\xcf\xfa\xed\xfe' else None if x == y else 'content differs'
            bad += ['%s: %s' % (rel, why)] if why else []
            same += not why
        if 'EncoreApps16.dylib' not in embedded:
            bad.append('EncoreApps16 is not in the app')
        # What was not rewritten must not ask for a library that a rootless system cannot have.
        for path in ra.macho_files(app):
            rel = str(Path(path).relative_to(app))
            if rel not in moved:
                left = {c[2] for c in commands(Path(path).read_bytes())[0] if not isinstance(c, bytes) and c[0] != 0x80000018}
                bad += ['%s: left alone, but loads %s' % (rel, sorted(left & set(PROVIDED.values())))] if left & set(PROVIDED.values()) else []
    return bundle, same, embedded, bad


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--work', default=str(ROOT / 'local/rewrite'))
    ap.add_argument('apps', nargs='*')
    a = ap.parse_args()
    for lib in LIBRARIES.iterdir():
        system = [c[2] for c in commands(lib.read_bytes())[0] if not isinstance(c, bytes) and c[2] in PROVIDED.values()]
        if system:
            raise SystemExit('%s loads %s from the system' % (lib.name, system))
    failed = total = 0
    with ProcessPoolExecutor(2) as pool:         # each app needs up to 400 MB of disk
        for bundle, same, embedded, bad in pool.map(check, [(b, a.work) for b in a.apps or APPS]):
            print('%-32s %3d as expected, %d wrong; carries %s' % (bundle, same, len(bad), ', '.join(embedded)), flush=True)
            for line in bad[:6]:
                print('    ' + line[:500])
            total, failed = total + same, failed + len(bad)
    print('%d files as expected, %d wrong' % (total, failed))
    return 1 if failed or not total else 0


if __name__ == '__main__':
    sys.exit(main())
