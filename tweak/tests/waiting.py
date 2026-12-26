#!/usr/bin/env python3
"""Check which apps EncoreLaunch holds back (tweak/launch/Waiting.h), with made-up apps on the Mac."""
import plistlib
import struct
import subprocess
import tempfile
from pathlib import Path

LAUNCH = Path(__file__).resolve().parents[1] / 'launch'
MAIN = '''#import "Waiting.h"
int main(int c, char **v) { @autoreleasepool { for (int i = 3; i < c; i++) puts(encoreWaits(@(v[i]), @(v[1]), @(v[2])) ? "1" : encoreFailure(@(v[i]), @(v[1])).length ? "2" : "0"); } }'''


def program(cryptid, magic=0xFEEDFACF, size=24, built=99):
    commands = struct.pack('<6I', 0x32, 24, 2, built << 16, 0, 0) + struct.pack('<6I', 0x2c, size, 0x4000, 0x4000, cryptid, 0)
    return struct.pack('<8I', magic, 0x100000C, 0, 2, 2, len(commands), 0, 0) + commands


with tempfile.TemporaryDirectory() as folder:
    work = Path(folder).resolve()
    (work / 'main.m').write_text(MAIN)
    subprocess.run(['clang', '-fobjc-arc', '-Wall', '-Werror', '-fsanitize=address,undefined', '-framework', 'Foundation', '-I', LAUNCH,
                    work / 'main.m', '-o', work / 'waits'], check=True)
    root = work / 'containers/Bundle/Application'

    def app(name, minimum='18.0', code=program(1), identifier='com.example.app', **info):
        path = root / name / 'App.app'
        path.mkdir(parents=True)
        (path / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': 'App', 'CFBundleIdentifier': identifier, 'MinimumOSVersion': minimum, **info}))
        if code is not None:
            (path / 'App').write_bytes(code)
        return path

    cases = {
        'encrypted, needs 18': (app('a'), 1), 'encrypted, needs 17': (app('b', '17.0'), 1),
        'thinned for 18, runs here': (app('t', code=program(1, built=10)), 0),
        'patched': (app('c', code=program(0)), 0), 'supports 16': (app('d', '16.4'), 0), 'needs 26': (app('e', '26.0'), 0),
        'from Apple': (app('f', identifier='com.apple.x'), 0), 'given up': (app('g'), 0), 'failed': (app('r'), 2), 'failed, patched since': (app('s', code=program(0)), 0),
        'no program': (app('h', code=None), 0), 'cut off': (app('i', code=program(1)[:40]), 0), 'not a program': (app('j', code=b'x' * 99), 0),
        'decrypted': (app('n', code=program(0), identifier='marked'), 1), 'decrypted, for 14': (app('o', '14.0', program(0), 'marked'), 1),
        'being replaced': (app('q', code=program(0), identifier='replaced'), 0), 'marked, but encrypted and for 14': (app('p', '14.0', program(1), 'marked'), 0),
        'bad command': (app('k', code=program(1, size=4000)), 0), 'odd version': (app('l', minimum=18), 0), 'missing': (root / 'm/App.app', 0),
    }
    state, marks = work / 'state.plist', work / 'marks'
    marks.mkdir()
    (marks / 'marked').touch()
    (marks / 'replaced').write_text(str(root / 'q/App.app'))
    state.write_bytes(plistlib.dumps({'left': [str(root / n / 'App.app') for n in 'grs'] + [5], 'failed': {str(root / 'r/App.app'): 'why', str(root / 's/App.app'): 'why'}}))

    def answers(state):
        return subprocess.run([work / 'waits', state, marks, *(p for p, _ in cases.values())], capture_output=True, text=True, check=True).stdout.split()

    bad = [n for (n, (_, want)), got in zip(cases.items(), answers(state), strict=True) if int(got) != want]
    (work / 'bad.plist').write_text('x')
    for name in ('none.plist', 'bad.plist'):        # without a list nobody is held back
        bad += [name] if '1' in answers(work / name) else []
    print('%d cases, wrong: %s' % (len(cases) + 2, bad or 'none'))
    raise SystemExit(bool(bad))
