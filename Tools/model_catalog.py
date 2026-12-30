#!/usr/bin/env python3
"""Resolve immutable inventories, then optionally download actual bytes to produce a catalog.

No credentials, raw PyTorch weights, or remote paths supplied by a peer are used.
Inventory metadata is NOT a verified release catalog. Downloads are explicit and can exceed 2 GB.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import urllib.parse
import urllib.request

SDK_REVISION = 'e2adabbe7d98dc4d0ab9a5b75424ecc42a9cdbef'
MODELS_V1 = ('base.en', 'small.en', 'medium.en')
MODELS_V2 = ('base', 'small')
MODELS = MODELS_V1 + MODELS_V2

def capabilities(model_id):
    if model_id in MODELS_V1:
        return dict(multilingual=False, asr_languages=['en'], translation_pairs=[])
    return dict(multilingual=True, asr_languages=['en', 'zh'],
                translation_pairs=['en>zh-Hans', 'zh-Hans>en'])
TOKENIZER_FILES = {'tokenizer.json', 'tokenizer_config.json', 'config.json', 'special_tokens_map.json',
                   'vocab.json', 'merges.txt', 'normalizer.json', 'added_tokens.json', 'generation_config.json'}

class HTTPSRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != 'https':
            raise ValueError('Non-HTTPS redirect rejected')
        return super().redirect_request(req, fp, code, msg, headers, newurl)

OPENER = urllib.request.build_opener(HTTPSRedirect())

def safe_path(value):
    path = PurePosixPath(value)
    if not value or path.is_absolute() or '\\' in value or any(p in ('', '.', '..') for p in value.split('/')):
        raise ValueError('Unsafe relative path')
    return path

def metadata(repo):
    url = f'https://huggingface.co/api/models/{repo}/revision/main?blobs=true'
    with OPENER.open(url, timeout=60) as response:
        data = response.read(4 * 1024 * 1024 + 1)
    if len(data) > 4 * 1024 * 1024:
        raise ValueError('Repository metadata too large')
    result = json.loads(data)
    if not re.fullmatch(r'[0-9a-f]{40}', result['sha']):
        raise ValueError('Expected immutable repository commit')
    return result

def inventory():
    core = metadata('argmaxinc/whisperkit-coreml')
    entries = []
    for name in MODELS:
        tokenizer_repo = 'openai/whisper-' + name
        tokenizer = metadata(tokenizer_repo)
        folder = 'openai_whisper-' + name
        files = []
        for source, data in [('model', core), ('tokenizer', tokenizer)]:
            for item in data['siblings']:
                remote = item['rfilename']
                if source == 'model':
                    if not remote.startswith(folder + '/'):
                        continue
                    local = 'model/' + remote[len(folder) + 1:]
                else:
                    if remote not in TOKENIZER_FILES:
                        continue
                    local = 'tokenizer/' + remote
                safe_path(remote); safe_path(local)
                size = item.get('size')
                if not isinstance(size, int) or size <= 0:
                    raise ValueError(f'Missing positive byte count: {remote}')
                files.append(dict(source=source, remote_path=remote, local_path=local, bytes=size,
                                  upstream_lfs_sha256=item.get('lfs', {}).get('sha256'),
                                  upstream_git_blob=item.get('blobId')))
        paths = {item['local_path'] for item in files}
        required = {'model/config.json', 'model/generation_config.json', 'tokenizer/tokenizer.json',
                    'tokenizer/config.json', 'tokenizer/tokenizer_config.json'}
        if not required <= paths or not all(any(p.startswith('model/' + component + '/') for p in paths)
                for component in ('AudioEncoder.mlmodelc', 'MelSpectrogram.mlmodelc', 'TextDecoder.mlmodelc')):
            raise ValueError(f'Incomplete model tree: {name}')
        entries.append(dict(model_id=name, model_repo='argmaxinc/whisperkit-coreml', model_revision=core['sha'],
                            model_subdirectory=folder, tokenizer_repo=tokenizer_repo,
                            tokenizer_revision=tokenizer['sha'], whisperkit_revision=SDK_REVISION,
                            capabilities=capabilities(name),
                            total_bytes=sum(f['bytes'] for f in files), files=sorted(files, key=lambda f: f['local_path'])))
    return dict(inventory_version=1, verified_file_bytes=False,
                generated_at=datetime.now(timezone.utc).isoformat(), models=entries)

def verify_file(path, item):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != item['bytes']:
        raise ValueError(f'Incorrect file type or size: {item["local_path"]}')
    sha = hashlib.sha256()
    git = hashlib.sha1(f'blob {item["bytes"]}\0'.encode())
    with path.open('rb') as handle:
        first = handle.read(1024 * 1024)
        if first.startswith(b'version https://git-lfs.github.com/spec/'):
            raise ValueError('LFS pointer is not a model file')
        chunk = first
        while chunk:
            sha.update(chunk); git.update(chunk); chunk = handle.read(1024 * 1024)
    digest = sha.hexdigest()
    expected = item.get('upstream_lfs_sha256')
    if expected and digest != expected:
        raise ValueError('LFS SHA-256 mismatch')
    if not expected and item.get('upstream_git_blob') and git.hexdigest() != item['upstream_git_blob']:
        raise ValueError('Git blob integrity mismatch')
    if path.suffix == '.json':
        with path.open() as handle: json.load(handle)
    return digest

def download_catalog(source, cache, metadata_hashes=False):
    if source.get('inventory_version') != 1 or {m['model_id'] for m in source['models']} != set(MODELS):
        raise ValueError('Expected the three English and two multilingual model inventories')
    if any(m.get('capabilities') != capabilities(m['model_id']) for m in source['models']):
        raise ValueError('Model capabilities do not match the catalog version')
    cache.mkdir(parents=True, exist_ok=True)
    cache = cache.resolve()
    entries = []
    for model in source['models']:
        files = []
        for item in model['files']:
            relative = safe_path(item['local_path'])
            repo = model[item['source'] + '_repo']
            revision = model[item['source'] + '_revision']
            if repo not in {'argmaxinc/whisperkit-coreml', 'openai/whisper-' + model['model_id']} or not re.fullmatch('[0-9a-f]{40}', revision):
                raise ValueError('Unexpected repository or revision')
            safe_path(item['remote_path'])
            path = cache / model['model_id'] / revision / relative
            # Hugging Face publishes the LFS SHA-256 before download. Large weights can
            # therefore be pinned without fetching them here; small JSON/tokenizer files
            # are downloaded and hashed so every listed file remains byte-verifiable.
            digest = item.get('upstream_lfs_sha256') if metadata_hashes else None
            if digest is not None:
                if not re.fullmatch(r'[0-9a-f]{64}', digest):
                    raise ValueError('Unexpected LFS digest')
                files.append({**{k: item[k] for k in ('source', 'remote_path', 'local_path', 'bytes')}, 'sha256': digest})
                continue
            # Reject symlinks even if they happen to resolve inside the cache.
            if any(p.is_symlink() for p in [path, *path.parents] if p != cache.parent):
                raise ValueError('Symlink in download path')
            path.parent.mkdir(parents=True, exist_ok=True)
            try:
                digest = verify_file(path, item)
            except (ValueError, FileNotFoundError):
                url = f'https://huggingface.co/{repo}/resolve/{revision}/{urllib.parse.quote(item["remote_path"], safe="/")}'
                temporary = path.with_name(path.name + '.partial')
                if temporary.is_symlink(): raise ValueError('Symlink staging file')
                try:
                    with OPENER.open(url, timeout=120) as response, temporary.open('wb') as handle:
                        written = 0
                        while chunk := response.read(1024 * 1024):
                            written += len(chunk)
                            if written > item['bytes']: raise ValueError('Download exceeds expected size')
                            handle.write(chunk)
                    digest = verify_file(temporary, item)
                    if path.suffix == '.json':
                        with temporary.open() as handle: json.load(handle)
                    temporary.replace(path)
                finally:
                    temporary.unlink(missing_ok=True)
            files.append({**{k: item[k] for k in ('source', 'remote_path', 'local_path', 'bytes')}, 'sha256': digest})
        entries.append({**{k: v for k, v in model.items() if k != 'files'}, 'files': files})
    return dict(catalog_version=2, verified_file_bytes=True, generated_at=datetime.now(timezone.utc).isoformat(), models=entries)

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--inventory', type=Path, help='Read an existing pinned inventory instead of resolving main')
    parser.add_argument('--download', action='store_true', help='Build a verified catalog (over 2 GB unless --metadata-hashes is used)')
    parser.add_argument('--metadata-hashes', action='store_true',
                        help='Trust Hugging Face LFS SHA-256 values and download only non-LFS files to hash them')
    parser.add_argument('--cache', type=Path, default=Path('.build/model-cache'))
    args = parser.parse_args()
    result = json.loads(args.inventory.read_text()) if args.inventory else inventory()
    if args.download: result = download_catalog(result, args.cache, metadata_hashes=args.metadata_hashes)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temp = args.output.with_name(args.output.name + '.tmp')
    temp.write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    temp.replace(args.output)
    for model in result['models']:
        print(f'{model["model_id"]}: {len(model["files"])} files, {model["total_bytes"]:,} bytes, revision {model["model_revision"]}')
    print('Verified byte catalog' if args.download else 'Inventory only: no weights downloaded; not a release catalog')

if __name__ == '__main__':
    main()
