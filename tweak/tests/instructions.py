#!/usr/bin/env python3
"""Fail if a binary for the phone uses instructions an A9 (ARMv8.0, the oldest chip with iOS 16) does not have.

  instructions.py <binary>...        default: everything tweak/build.py packs that is built here
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NEWER = re.compile(r'\t(?:'
                   r'(?:cas|swp|ldadd|ldclr|ldeor|ldset|ldsmax|ldsmin|ldumax|ldumin|stadd|stclr|steor|stset|stsmax|stsmin|stumax|stumin)(?:p|a|l|al|b|h|ab|ah|lb|lh|alb|alh|pa|pl|pal)*'
                   r'|sqrdmlah|sqrdmlsh|ldapr[bh]?|ldapur\w*|stlur\w*|fjcvtzs|udot|sdot|usdot|fcmla|fcadd|fmlal2?|fmlsl2?|bfdot|bfmmla|smmla|ummla'
                   r'|sha512\w*|eor3|rax1|xar|bcax|sm[34]\w*|retaa|retab|braaz?|brabz?|blraaz?|blrabz?|ldra[ab]|cfinv|rmif|setf8|setf16'
                   r')\t')
HALF = re.compile(r'\t(?!fcvt\w*\t|ldr|str|ldp|stp|mov|umov|ins|dup)f\w+\t[^\n]*(?:\bh\d+|\.[48]h)')      # FP16 arithmetic


def check(path):
    text = subprocess.run(['xcrun', 'llvm-objdump', '-d', '--no-show-raw-insn', '--arch-name=arm64', str(path)], capture_output=True, text=True, errors='replace').stdout
    found, function = {}, '?'
    for line in text.splitlines():
        if line.endswith('>:'):
            function = line.split('<', 1)[1][:-2]
        elif NEWER.search(line) or HALF.search(line):
            found.setdefault(function, line.split('\t', 1)[1].replace('\t', ' '))
    return found, text.count('\n')


def shipped():
    build = ROOT / 'build'
    return [build / p for p in ('mobile/EncoreApps16.dylib', 'observation/libswiftObservation.dylib', 'synchronization/libswiftSynchronization.dylib',
                                'swift-darwin/libswift_errno.dylib', 'swift-darwin/libswift_stdio.dylib', 'swift-signal/libswift_signal.dylib',
                                'image-playground/ImagePlayground', 'contacts/ContactProvider', 'decrypt/ipadecrypt-helper-arm64',
                                'widget-memory/encore-widget-memory', 'uikit/EncoreUIKit16.dylib')] + sorted((build / 'tweak/device').glob('**/*'))


bad = 0
for path in [Path(p) for p in sys.argv[1:]] or [p for p in shipped() if p.is_file()]:
    found, lines = check(path)
    print('%-32s %7d lines, %d functions with newer instructions' % (path.name, lines, len(found)))
    for name, line in list(found.items())[:6]:
        print('     %s: %s' % (name[:110], line))
    bad += len(found)
sys.exit(1 if bad else 0)
