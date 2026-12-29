#!/usr/bin/env python3
"""Check the vendored protocol sources locally, optionally against the peer checkout."""
import argparse
import difflib
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = 'Packages/SharedFiles.sha256'
# The model lifecycle and its fixtures belong exclusively to the phone.
PHONE_ONLY = {
    'Sources/WhisperLANCore/ModelCatalog.swift',
    'Sources/WhisperLANCore/ModelFiles.swift',
    'Sources/WhisperLANCore/ModelStartupPolicy.swift',
    'Tests/WhisperLANCoreTests/ModelDownloadTests.swift',
    'Tests/WhisperLANCoreTests/ModelStartupPolicyTests.swift',
    'Tests/WhisperLANCoreTests/ModelTests.swift',
}

def snapshot(root):
    files = []
    for package in ('WhisperLANCore', 'WhisperLANTransport'):
        folder = root / 'Packages' / package
        files.append(folder / 'Package.swift')
        if package == 'WhisperLANTransport':
            files.append(folder / 'Package.resolved')
        for group in ('Sources', 'Tests'):
            for f in (folder / group).rglob('*'):
                if not f.is_file() or f.name == '.DS_Store':
                    continue
                if package == 'WhisperLANCore' and f.relative_to(folder).as_posix() in PHONE_ONLY:
                    continue
                files.append(f)
    return ''.join(f'{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.relative_to(root).as_posix()}\n'
                   for f in sorted(files))

def compare(expected, actual, label):
    if expected != actual:
        raise SystemExit(''.join(difflib.unified_diff(expected.splitlines(True), actual.splitlines(True),
                                                     fromfile='expected', tofile=label)))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--peer', type=Path, help='Path to the other repository')
    parser.add_argument('--write', action='store_true', help='Refresh this checkout after reviewing a protocol change')
    args = parser.parse_args()
    here = snapshot(ROOT)
    if args.peer:
        peer = args.peer.resolve(strict=True)
        compare(here, snapshot(peer), peer.name)
        if not args.write:
            compare(here, (peer / MANIFEST).read_text(), peer.name + '/' + MANIFEST)
    if args.write:
        (ROOT / MANIFEST).write_text(here)
    else:
        compare((ROOT / MANIFEST).read_text(), here, ROOT.name)
    print(f'{ROOT.name}: {len(here.splitlines())} shared files, SHA-256 {hashlib.sha256(here.encode()).hexdigest()}')

if __name__ == '__main__':
    main()
