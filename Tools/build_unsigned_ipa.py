#!/usr/bin/env python3
"""Build a device Release app and package an unsigned IPA for the user's own signing."""
from pathlib import Path
import hashlib
import json
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / '.build/unsigned-phone'
DIST = ROOT / 'dist'
DIST.mkdir(exist_ok=True)
version = json.loads((ROOT / 'Version.json').read_text())
log_path = DIST / 'WhisperLANPhone-build.log'
with log_path.open('w') as log:
    subprocess.run([
        'xcodebuild', '-project', str(ROOT / 'WhisperLANPhone.xcodeproj'), '-onlyUsePackageVersionsFromResolvedFile',
        '-scheme', 'WhisperLANPhone', '-configuration', 'Release',
        '-destination', 'generic/platform=iOS', '-derivedDataPath', str(BUILD),
        'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGN_IDENTITY=',
        f'MARKETING_VERSION={version["preview_version"]}', f'CURRENT_PROJECT_VERSION={version["build"]}', 'build'
    ], check=True, stdout=log, stderr=subprocess.STDOUT, cwd=ROOT)

def locked_dependencies(path):
    return {pin['identity']: pin['state'] for pin in json.loads(path.read_text())['pins']}

sdk_lock = locked_dependencies(ROOT / 'Vendor/WhisperKit/Package.resolved')
app_lock = locked_dependencies(ROOT / 'WhisperLANPhone.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')
transport_lock = locked_dependencies(ROOT / 'Packages/WhisperLANTransport/Package.resolved')
if app_lock != sdk_lock | transport_lock:
    raise RuntimeError('App and package dependency lock files differ; resolve them before packaging')

app = BUILD / 'Build/Products/Release-iphoneos/WhisperLANPhone.app'
info = plistlib.loads((app / 'Info.plist').read_bytes())
if info.get('CFBundleShortVersionString') != version['preview_version'] or info.get('CFBundleVersion') != str(version['build']):
    raise RuntimeError('Built app version does not match Version.json')
if info.get('CFBundleSupportedPlatforms') != ['iPhoneOS']:
    raise RuntimeError('Expected a device build, not a simulator build')
ipa = DIST / f'WhisperLANPhone-{info["CFBundleShortVersionString"]}-unsigned.ipa'

with tempfile.TemporaryDirectory(prefix='ipa-', dir=BUILD) as temporary:
    payload = Path(temporary) / 'Payload'
    payload.mkdir()
    copied = payload / app.name
    shutil.copytree(app, copied, symlinks=True)
    # Apple Silicon's linker may insert ad-hoc signatures even when Xcode signing is disabled.
    # Strip them only from our copied build artifacts, never the original installed app.
    macho_magics = {b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'}
    binaries = []
    for path in copied.rglob('*'):
        if path.is_symlink() or not path.is_file():
            continue
        with path.open('rb') as handle:
            magic = handle.read(4)
        if magic in macho_magics:
            binaries.append(path)
            status = subprocess.run(['codesign', '-d', str(path)], capture_output=True)
            if status.returncode == 0:
                subprocess.run(['codesign', '--remove-signature', str(path)], check=True)
    for signature in list(copied.rglob('_CodeSignature')):
        if signature.is_dir(): shutil.rmtree(signature)
    for provision in list(copied.rglob('embedded.mobileprovision')):
        provision.unlink()
    for binary in binaries:
        result = subprocess.run(['codesign', '-d', str(binary)], capture_output=True, text=True)
        if result.returncode == 0 or 'not signed at all' not in result.stderr:
            raise RuntimeError(f'Cannot confirm unsigned binary: {binary.name}')
    architectures = subprocess.check_output(['lipo', '-archs', str(copied / info['CFBundleExecutable'])], text=True).strip()
    if architectures != 'arm64':
        raise RuntimeError(f'Unexpected iPhone architectures: {architectures}')
    archive_temp = Path(temporary) / 'result.ipa'
    subprocess.run(['ditto', '-c', '-k', '--norsrc', '--keepParent', str(payload), str(archive_temp)], check=True)
    with zipfile.ZipFile(archive_temp) as archive:
        if archive.testzip() is not None:
            raise RuntimeError('ZIP CRC verification failed')
        names = archive.namelist()
        if f'Payload/{app.name}/{info["CFBundleExecutable"]}' not in names:
            raise RuntimeError('Missing executable in IPA')
        if any('_CodeSignature/' in name or name.endswith('embedded.mobileprovision') for name in names):
            raise RuntimeError('Signing materials unexpectedly included')
        if any('.mlmodelc/' in name or name.endswith(('.mlmodel', '.mlpackage', 'weight.bin', 'model.safetensors')) for name in names):
            raise RuntimeError('Model weights must never be bundled in the IPA')
        catalog_path = f'Payload/{app.name}/ModelCatalog.json'
        if info['CFBundleShortVersionString'] != '0.1.0' and catalog_path not in names:
            raise RuntimeError('Missing on-demand download catalog')
    archive_temp.replace(ipa)

digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
(DIST / (ipa.name + '.sha256')).write_text(f'{digest}  {ipa.name}\n')
print(f'IPA: {ipa}\nArchitecture: {architectures}\nMinimum iOS: {info.get("MinimumOSVersion")}\nSHA-256: {digest}\nBuild log: {log_path}')
