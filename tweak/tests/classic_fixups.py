#!/usr/bin/env python3
"""Programs with LC_DYLD_INFO opcodes: is every pointer the same after `encore-patch chain`? Apple's dyld_info reads both.

  classic_fixups.py FILE_OR_FOLDER...
"""
import re
import struct
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'build/tweak/host/encore-patch'
INFO = (0x22, 0x80000022)


def commands(path):
    with open(path, 'rb') as f:
        head = f.read(32)
        if len(head) < 32 or head[:4] != b'\xcf\xfa\xed\xfe':
            return set()
        count, size = struct.unpack_from('<II', head, 16)
        data, at, found = f.read(size), 0, set()
    for _ in range(count):
        cmd, length = struct.unpack_from('<II', data, at)
        found.add(cmd)
        at += length
    return found


def lines(*command):
    r = subprocess.run(['xcrun', *map(str, command)], capture_output=True, text=True)
    return r.stdout.splitlines(), r.stderr.strip()


def fixups(path, classic):
    """{address: (kind, target)} and the exports."""
    table = {}
    listing, error = lines('dyld_info', '-fixups', path)
    for line in listing:
        m = re.match(r'\s*(\S+)\s+(\S+)\s+0x([0-9A-Fa-f]+)\s+(\S+)\s+(.*?)\s*$', line)
        if not m:
            continue
        address, kind, target = int(m[3], 16), m[4].replace('lazy-bind', 'bind'), m[5]       # iOS 16 binds them all at launch
        if target.startswith('<weak-def-coalesce>/'):
            kind, target = 'coalesce', target.split('/', 1)[1]
        # Of the classic format dyld_info lists the pointers to shared symbols a second time, with the name of another symbol.
        if address not in table or table[address][0] == 'rebase':
            table[address] = (kind, target)
    if classic:
        for line in lines('llvm-objdump', '--macho', '--weak-bind', path)[0]:
            m = re.match(r'(\S+)\s+(\S+)\s+0x([0-9A-Fa-f]+)\s+pointer\s+(-?\d+)\s+(\S+)$', line)
            if m:
                table[int(m[3], 16)] = ('coalesce', m[5] + (' + 0x%X' % int(m[4]) if int(m[4]) else ''))
    return table, lines('dyld_info', '-exports', path)[0][1:], error


def check(path):
    with tempfile.TemporaryDirectory(prefix='encore-classic') as d:
        new = Path(d) / path.name
        r = subprocess.run([TOOL, 'chain', path, new], capture_output=True, text=True)
        if r.returncode:
            return path, 0, [r.stderr.strip()]
        # The phone's ldid signs it afterwards and must not write over anything.
        r = subprocess.run(['ldid', '-S', new], capture_output=True, text=True)
        if r.returncode:
            return path, 0, ['ldid: ' + r.stderr.strip()[:200]]
        (a, exported, _), (b, exported_too, error) = fixups(path, True), fixups(new, False)
        bad = ['%#x: %s -> %s' % (k, a.get(k), b.get(k)) for k in sorted(a.keys() | b.keys()) if a.get(k) != b.get(k)]
        if exported != exported_too:
            bad.append('the exports differ')
        if error:
            bad.append(error[:200])
        if not a:
            bad.append('dyld_info shows no fixups')
        now = commands(new)
        if now & set(INFO) or 0x80000034 not in now:
            bad.append('the load commands are wrong')
        return path, len(a), bad


def main():
    files = []
    for name in sys.argv[1:]:
        p = Path(name)
        files += [f for f in ([p] if p.is_file() else sorted(p.rglob('*'))) if f.is_file() and not f.is_symlink() and commands(f) & set(INFO)]
    failed = total = 0
    with ThreadPoolExecutor(4) as pool:
        for path, count, bad in pool.map(check, files):
            total += count
            failed += bool(bad)
            if bad:
                print('%s: %d of %d pointers differ' % (path.name, len(bad), count))
                for line in bad[:4]:
                    print('   ', line[:300])
    print('%d programs, %d pointers, %d programs differ' % (len(files), total, failed))
    return 1 if failed or not files else 0


if __name__ == '__main__':
    sys.exit(main())
