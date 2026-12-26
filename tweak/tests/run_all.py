#!/usr/bin/env python3
"""Every test that runs on a Mac, several at a time: the whole suite before a release.

  run_all.py --old PACKAGE [--jobs N]     PACKAGE: the .deb (iphoneos-arm) of the version users update from
"""
import argparse
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from parity_macho import APPS  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--old', required=True)
    ap.add_argument('--jobs', type=int, default=4)      # at a time: each app needs several hundred MB of disk
    args = ap.parse_args()
    old = str(Path(args.old).resolve())
    each = [('parity', ['parity_macho.py']), ('relocate', ['relocate.py']), ('embed', ['embed_macho.py']),
            ('update', ['update.py', '--old', old]), ('update-embed', ['update.py', '--old', old, '--embed'])]
    jobs = [('localization', ['localization.py']), ('waiting', ['waiting.py']), ('instructions', ['instructions.py']), ('metallib', ['parity_metallib.py'])]
    jobs += [('classic ' + app, ['classic_fixups.py', str(HERE.parents[1] / 'local/rewrite' / app / 'decrypted')])
             for app in ('com.airbnb.app', 'com.ubercab.UberClient', 'com.duolingo.DuolingoMobile', 'com.getdropbox.Dropbox')]
    jobs += [('%s %s' % (name, app), [*command, app]) for app in APPS for name, command in each]

    def run(job):
        name, command = job
        began = time.time()
        p = subprocess.run([sys.executable, HERE / command[0], *command[1:]], capture_output=True, text=True, cwd=HERE.parents[1])
        said = (p.stdout.strip().split('\n') or [''])[-1][:120] if not p.returncode else (p.stdout + p.stderr)[-400:]
        print('rc=%d %s %ds %s' % (p.returncode, name, time.time() - began, said), flush=True)
        return p.returncode

    with ThreadPoolExecutor(args.jobs) as pool:
        results = list(pool.map(run, jobs))
    print('DONE failures: %d of %d' % (sum(map(bool, results)), len(results)))
    return 1 if any(results) else 0


if __name__ == '__main__':
    sys.exit(main())
