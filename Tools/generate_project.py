#!/usr/bin/env python3
"""Deterministic, dependency-free Xcode project generator; does not touch signing credentials."""
from pathlib import Path
import hashlib
import json
import plistlib

ROOT = Path(__file__).resolve().parents[1]
RELEASE = json.loads((ROOT / 'Version.json').read_text())
objects = {}

def ident(name):
    return hashlib.sha256(name.encode()).hexdigest()[:24].upper()

def add(object_name, isa, **fields):
    key = ident(object_name)
    objects[key] = dict(isa=isa, **fields)
    return key

def config_list(name, settings):
    configs = []
    for mode in ('Debug', 'Release'):
        settings_mode = dict(settings, SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG' if mode == 'Debug' else '', SWIFT_OPTIMIZATION_LEVEL='-Onone' if mode == 'Debug' else '-O',
                             ONLY_ACTIVE_ARCH='YES' if mode == 'Debug' else 'NO')
        configs.append(add(name + mode, 'XCBuildConfiguration', name=mode, buildSettings=settings_mode))
    return add(name + 'configs', 'XCConfigurationList', buildConfigurations=configs,
               defaultConfigurationIsVisible='0', defaultConfigurationName='Release')

def serialize(value):
    if isinstance(value, dict):
        return '{\n' + ''.join(f'{json.dumps(k)} = {serialize(v)};\n' for k, v in value.items()) + '}'
    if isinstance(value, list):
        return '(' + ', '.join(serialize(v) for v in value) + ')'
    return json.dumps(str(value))

package = add('core-package', 'XCLocalSwiftPackageReference', relativePath='Packages/WhisperLANCore')
whisper = add('whisper-package', 'XCLocalSwiftPackageReference', relativePath='Vendor/WhisperKit')
transport = add('transport-package', 'XCLocalSwiftPackageReference', relativePath='Packages/WhisperLANTransport')
products, groups, targets = [], [], []
name = 'WhisperLANPhone'
files, builds = [], []
for path in sorted((ROOT / 'Apps' / name).glob('*.swift')):
    ref = add(str(path.relative_to(ROOT)), 'PBXFileReference', lastKnownFileType='sourcecode.swift',
              path=str(path.relative_to(ROOT)), sourceTree='<group>')
    files.append(ref)
    builds.append(add(str(path.relative_to(ROOT)) + '-build', 'PBXBuildFile', fileRef=ref))
groups.append(add(name + 'group', 'PBXGroup', name=name, children=files, sourceTree='<group>'))
product = add(name + '.app', 'PBXFileReference', explicitFileType='wrapper.application',
              path=name + '.app', sourceTree='BUILT_PRODUCTS_DIR')
products.append(product)
dependency = add(name + 'core', 'XCSwiftPackageProductDependency', package=package, productName='WhisperLANCore')
link = add(name + 'core-build', 'PBXBuildFile', productRef=dependency)
dependencies = [dependency]
links = [link]
network = add(name + 'transport', 'XCSwiftPackageProductDependency', package=transport, productName='WhisperLANTransport')
dependencies.append(network)
links.append(add(name + 'transport-build', 'PBXBuildFile', productRef=network))
resources = []
sdk = add(name + 'whisper', 'XCSwiftPackageProductDependency', package=whisper, productName='WhisperKit')
dependencies.append(sdk)
links.append(add(name + 'whisper-build', 'PBXBuildFile', productRef=sdk))
for path in sorted((ROOT / 'Apps' / name / 'Resources').glob('*')):
    if path.suffix not in ('.json', '.txt'):
        raise ValueError('Only small catalogs/notices may be bundled; never model weights')
    if path.stat().st_size > 2_000_000:
        raise ValueError('Oversized app resource')
    ref = add(str(path.relative_to(ROOT)), 'PBXFileReference', path=str(path.relative_to(ROOT)), sourceTree='<group>')
    files.append(ref)
    resources.append(add(str(path.relative_to(ROOT)) + '-resource', 'PBXBuildFile', fileRef=ref))
phases = [add(name + 'sources', 'PBXSourcesBuildPhase', buildActionMask='2147483647', files=builds, runOnlyForDeploymentPostprocessing='0'),
          add(name + 'frameworks', 'PBXFrameworksBuildPhase', buildActionMask='2147483647', files=links, runOnlyForDeploymentPostprocessing='0'),
          add(name + 'resources', 'PBXResourcesBuildPhase', buildActionMask='2147483647', files=resources, runOnlyForDeploymentPostprocessing='0')]
settings = dict(PRODUCT_NAME='$(TARGET_NAME)', PRODUCT_BUNDLE_IDENTIFIER='local.whisperlan.phone',
                SWIFT_VERSION='6.0', SDKROOT='iphoneos', GENERATE_INFOPLIST_FILE='NO',
                INFOPLIST_FILE=f'Apps/{name}/Info.plist', CODE_SIGN_STYLE='Automatic',
                CURRENT_PROJECT_VERSION=str(RELEASE['build']), MARKETING_VERSION=RELEASE['preview_version'],
                ENABLE_USER_SCRIPT_SANDBOXING='YES', SWIFT_STRICT_CONCURRENCY='complete')
settings.update(IPHONEOS_DEPLOYMENT_TARGET='18.0', TARGETED_DEVICE_FAMILY='1',
                SUPPORTED_PLATFORMS='iphoneos iphonesimulator', SUPPORTS_MACCATALYST='NO')
target = add(name, 'PBXNativeTarget', name=name, productName=name, productReference=product,
             productType='com.apple.product-type.application', buildConfigurationList=config_list(name, settings),
             buildPhases=phases, buildRules=[], dependencies=[], packageProductDependencies=dependencies)
targets.append(target)
info = dict(CFBundleIdentifier='$(PRODUCT_BUNDLE_IDENTIFIER)', CFBundleExecutable='$(EXECUTABLE_NAME)',
            CFBundleName=name, CFBundlePackageType='APPL', CFBundleShortVersionString='$(MARKETING_VERSION)', CFBundleVersion='$(CURRENT_PROJECT_VERSION)',
            NSLocalNetworkUsageDescription='发现并连接您的 Mac 和 iPhone，在局域网内传输会议音频及字幕。',
            NSBonjourServices=['_wlcap-mac._tcp', '_wlcap-ios._tcp'])
info['NSCameraUsageDescription'] = '扫描您 Mac 上的 WhisperCaption 配对二维码，不拍照或保存视频。'
info.update(UILaunchScreen={}, UISupportedInterfaceOrientations=['UIInterfaceOrientationPortrait'])
(ROOT / f'Apps/{name}/Info.plist').write_bytes(plistlib.dumps(info))

products_group = add('Products', 'PBXGroup', name='Products', children=products, sourceTree='<group>')
main = add('main', 'PBXGroup', children=groups + [products_group], sourceTree='<group>')
project = add('project', 'PBXProject', compatibilityVersion='Xcode 14.0', developmentRegion='en',
              knownRegions=['en', 'zh-Hans', 'Base'], mainGroup=main, productRefGroup=products_group,
              projectDirPath='', projectRoot='', targets=targets, packageReferences=[package, whisper, transport],
              buildConfigurationList=config_list('project', {'CLANG_ENABLE_MODULES': 'YES'}),
              attributes={'BuildIndependentTargetsInParallel': 'YES', 'LastUpgradeCheck': '2630'})
project_dir = ROOT / 'WhisperLANPhone.xcodeproj'
project_dir.mkdir(exist_ok=True)
(project_dir / 'project.pbxproj').write_text('// !$*UTF8*$!\n' + serialize(dict(
    archiveVersion='1', classes={}, objectVersion='56', objects=objects, rootObject=project)) + '\n')
schemes = project_dir / 'xcshareddata/xcschemes'
schemes.mkdir(parents=True, exist_ok=True)
ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ident(name)}" BuildableName="{name}.app" BlueprintName="{name}" ReferencedContainer="container:WhisperLANPhone.xcodeproj"/>'
(schemes / f'{name}.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2630" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>\n''')
print('Generated WhisperLANPhone.xcodeproj (iOS 18, Swift 6).')
