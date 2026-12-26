#!/usr/bin/env python3
"""Compare settings sections with SwiftUI and exercise the mobile registrar on a Mac."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VIEWS = ROOT / 'shims/subviews'
SECTIONS = ROOT / 'tests/mobile/SettingsSections.swift'


def main():
    with tempfile.TemporaryDirectory() as tmp:
        def check(name, version, *sources):
            binary = Path(tmp) / name
            flags = [] if name == 'NativeSections' else ['-D', 'ENCORE_MOBILE']
            subprocess.run(['xcrun', 'swiftc', '-parse-as-library',
                            '-target', f'arm64-apple-macosx{version}.0', '-module-name', name,
                            *flags, *sources, '-o', binary], check=True)
            subprocess.run([binary], check=True)

        check('NativeSections', 15, SECTIONS)
        check('EncoreViews', 13, VIEWS / 'SubviewCollections.swift', VIEWS / 'Section.swift',
              VIEWS / 'Sections.swift', SECTIONS)
        check('SettingsObservation', 13, *sorted((ROOT / 'shims/observation').glob('*.swift')),
              ROOT / 'tests/observation/SettingsRefresh.swift')


if __name__ == '__main__':
    main()
