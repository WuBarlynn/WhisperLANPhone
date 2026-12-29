#!/usr/bin/env python3
"""Verify/download only pinned tokenizer fixtures, then run local-only SDK tests.

No model weights are downloaded or bundled. Network access requires --download.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import os
import urllib.parse
from model_catalog import OPENER, safe_path

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--download', action='store_true')
    args = parser.parse_args()
    cache = ROOT / '.build/tokenizer-audit'
    catalog = json.loads((ROOT / 'Apps/WhisperLANPhone/Resources/ModelCatalog.json').read_text())
    count = total = 0
    for model in catalog['models']:
        for file in model['files']:
            if file['source'] != 'tokenizer':
                continue
            relative = safe_path(file['local_path'])
            target = cache / model['model_id'] / model['tokenizer_revision'] / relative
            data = target.read_bytes() if target.exists() else b''
            valid = lambda body: len(body) == file['bytes'] and hashlib.sha256(body).hexdigest() == file['sha256']
            if not valid(data):
                if not args.download:
                    raise RuntimeError(f'Missing/invalid fixture: {target}; use --download to fetch pinned files')
                remote = urllib.parse.quote(str(safe_path(file['remote_path'])), safe='/')
                url = f"https://huggingface.co/{model['tokenizer_repo']}/resolve/{model['tokenizer_revision']}/{remote}"
                with OPENER.open(url, timeout=60) as response:
                    data = response.read(file['bytes'] + 1)
                if not valid(data):
                    raise RuntimeError(f'Fixture size/hash mismatch: {target.name}')
                target.parent.mkdir(parents=True, exist_ok=True)
                temporary = target.with_suffix(target.suffix + '.partial')
                temporary.write_bytes(data)
                temporary.replace(target)
            count += 1
            total += len(data)
    print(f'Verified tokenizer files: {count}; bytes: {total}; no model weights', flush=True)
    subprocess.run(['swift', 'test', '--package-path', str(ROOT / 'Vendor/WhisperKit'),
                    '--filter', 'LocalTokenizerTests'], check=True,
                   env=dict(os.environ, WHISPERLAN_MODEL_CACHE=str(cache)), cwd=ROOT)


if __name__ == '__main__':
    main()
