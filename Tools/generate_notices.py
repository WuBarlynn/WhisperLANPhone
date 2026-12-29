#!/usr/bin/env python3
"""Generate app notices from the exact checked-out build dependencies, without fetching anything."""
from pathlib import Path
import json

ROOT = Path(__file__).resolve().parents[1]
version = json.loads((ROOT / 'Version.json').read_text())['preview_version']
checkouts = ROOT / '.build/unsigned-phone/SourcePackages/checkouts'
pins = {p['identity']: p['state']['version'] for p in json.loads(
    (ROOT / 'WhisperLANPhone.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved').read_text())['pins']}

def notice(name, directory, license_file):
    heading = name + (' ' + pins[name] if name in pins else '')
    result = heading + '\n' + '=' * 72 + '\n' + (directory / license_file).read_text()
    for extra in ('NOTICE.txt', 'NOTICE'):
        if (directory / extra).exists():
            result += '\n\n' + (directory / extra).read_text()
    return result + '\n\n'

transport = f'WhisperCaption / WhisperLAN {version} — Transport Third Party Notices\n\n'
for name in ('swift-certificates', 'swift-asn1', 'swift-crypto'):
    transport += notice(name, checkouts / name, 'LICENSE.txt')
phone = f'WhisperLAN Phone {version} — Third Party Notices\nModels are downloaded on request; no model weights are bundled.\n\n'
phone += notice('WhisperKit / ArgmaxCore 0.18.0 (modified local-only tokenizer)', ROOT / 'Vendor/WhisperKit', 'LICENSE')
for name, filename in (('swift-transformers', 'LICENSE'), ('swift-jinja', 'LICENSE'), ('swift-collections', 'LICENSE.txt')):
    phone += notice(name, checkouts / name, filename)
phone += transport
(ROOT / 'Apps/WhisperLANPhone/Resources/ThirdPartyNotices.txt').write_text(phone)
print('Updated iPhone notices from pinned dependency checkouts.')
