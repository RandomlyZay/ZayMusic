#!/usr/bin/env python3
"""Build the iPhone app on Linux, without Xcode, a Mac or hosted CI.

  native-ios-linux.py typecheck   compile-check the app and its tests against the real iOS SDK
  native-ios-linux.py test        run the unit tests of the app's Foundation-only logic
  native-ios-linux.py ipa         build build/ZayMusic-unsigned.ipa
  native-ios-linux.py swift-bin   print the directory of the Swift toolchain it uses

Needs a Swift toolchain at least as new as the SDK and an Apple SDK unpacked by
`xtool sdk install` (https://github.com/xtool-org/xtool), plus Rust, clang and CMake.
Defaults can be overridden with ZAY_SWIFT_BIN (directory holding swiftc) and
ZAY_DARWIN_SDK (the darwin.xtoolsdk directory). ZAY_BUILD labels the build in the
app's About section; it defaults to the current commit.
"""
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import zipfile

import yaml

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'apps/ios'
WORK = ROOT / 'build/ios-linux'
BINDINGS = WORK / 'bindings'
RUST_TARGET = 'aarch64-apple-ios'
APP = 'ZayMusic'


def fail(message):
    raise SystemExit(f'native-ios-linux: {message}')


def run(args, **kwargs):
    subprocess.run([str(a) for a in args], check=True, cwd=ROOT, **kwargs)


def capture(*args):
    return subprocess.run([str(a) for a in args], check=True, cwd=ROOT, stdout=subprocess.PIPE, text=True).stdout.strip()


def swift_bin():
    if configured := os.environ.get('ZAY_SWIFT_BIN'):
        return Path(configured)
    def version(path):
        return tuple(int(n) if n.isdigit() else 0 for n in path.name.split('.'))
    managed = Path(os.environ.get('SWIFTLY_TOOLCHAINS_DIR', Path.home() / '.local/share/swiftly/toolchains'))
    for toolchain in sorted(managed.glob('[0-9]*'), key=version, reverse=True):
        if (toolchain / 'usr/bin/swiftc').is_file():
            return toolchain / 'usr/bin'
    found = shutil.which('swiftc')
    return Path(found).resolve().parent if found else fail('no swiftc; install a toolchain with swiftly or set ZAY_SWIFT_BIN')


class Toolchain:
    def __init__(self):
        self.swift = swift_bin()
        self.darwin = Path(os.environ.get('ZAY_DARWIN_SDK', Path.home() / '.config/xtool/darwin.xtoolsdk'))
        developer = self.darwin / 'Xcode.app/Contents/Developer'
        sdks = sorted((developer / 'Platforms/iPhoneOS.platform/Developer/SDKs').glob('iPhoneOS[0-9]*.sdk'))
        if not sdks:
            fail(f'no iPhoneOS SDK in {self.darwin}; run `xtool sdk install <Xcode.xip>` or set ZAY_DARWIN_SDK')
        self.sdk = sdks[-1]
        self.sdk_version = self.sdk.name.removeprefix('iPhoneOS').removesuffix('.sdk')
        self.resources = developer / 'Toolchains/XcodeDefault.xctoolchain/usr/lib/swift'
        self.minimum = capture(sys.executable, 'scripts/native-ios-platform.py', 'deployment-target')
        self.target = f'arm64-apple-ios{self.minimum}'
        run([sys.executable, 'scripts/native-ios-platform.py', 'sdk', self.sdk_version])

    def swiftc(self):
        toolset = self.darwin / 'toolset'
        return [self.swift / 'swiftc', '-target', self.target, '-sdk', self.sdk, '-resource-dir', self.resources,
                '-swift-version', '5', '-module-name', APP, '-module-cache-path', WORK / 'module-cache',
                '-external-plugin-path', f'{toolset}/plugins#{toolset}/bin/OpenAppleMacrosServer',
                '-Xfrontend', '-enable-cross-import-overlays', '-I', BINDINGS]


def bindings():
    """Generate the UniFFI Swift bridge from a host build of the core."""
    run(['cargo', 'build', '--locked', '-p', 'zay-core', '--features', 'bindgen'])
    BINDINGS.mkdir(parents=True, exist_ok=True)
    target = Path(os.environ.get('CARGO_TARGET_DIR', ROOT / 'target'))
    run(['cargo', 'run', '--locked', '-q', '-p', 'zay-core', '--features', 'bindgen', '--bin', 'uniffi-bindgen', '--',
         'generate', '--library', target / 'debug/libzay_core.so', '--language', 'swift', '--out-dir', BINDINGS])
    shutil.copy2(BINDINGS / 'zay_coreFFI.modulemap', BINDINGS / 'module.modulemap')
    return target


def sources():
    return [*sorted((IOS / APP).rglob('*.swift')), BINDINGS / 'zay_core.swift']


def typecheck(tools):
    bindings()
    run([*tools.swiftc(), '-enable-testing', '-emit-module', '-emit-module-path', WORK / f'{APP}.swiftmodule', *sources()])
    # The test bundles only run in a simulator, but they can always be kept compiling.
    platform = tools.sdk.parents[1]
    for bundle in (f'{APP}Tests', f'{APP}UITests'):
        command = [bundle if argument == APP else argument for argument in tools.swiftc()]
        run([*command, '-typecheck', '-I', WORK, '-I', platform / 'usr/lib', '-F', platform / 'Library/Frameworks',
             *sorted((IOS / bundle).rglob('*.swift'))])
    print(f'App and tests compile against iOS SDK {tools.sdk_version} (minimum iOS {tools.minimum})')


def rust_library(tools, target):
    # A clean buildbox gate can inherit compiled dependencies from the
    # working tree. CMake embeds the build path and rejects a relocated cache.
    build = target / RUST_TARGET / 'release/build'
    for cache in build.glob('opusic-sys*/**/out/build/CMakeCache.txt'):
        if f'CMAKE_CACHEFILE_DIR:INTERNAL={cache.parent.resolve()}' not in cache.read_text().splitlines():
            run(['cargo', 'clean', '--release', '--target', RUST_TARGET, '-p', 'opusic-sys'])
            break
    env = dict(os.environ, IPHONEOS_DEPLOYMENT_TARGET=tools.minimum, SDKROOT=str(tools.sdk))
    key = RUST_TARGET.replace('-', '_')
    env.setdefault(f'CC_{key}', str(tools.swift / 'clang'))
    env.setdefault(f'CXX_{key}', str(tools.swift / 'clang++'))
    env.setdefault(f'AR_{key}', str(tools.swift / 'llvm-ar'))
    # Only the static library: the crate's dylib would need a second Apple link.
    run(['cargo', 'rustc', '--locked', '-p', 'zay-core', '--lib', '--release', '--target', RUST_TARGET,
         '--crate-type', 'staticlib'], env=env)
    return target / RUST_TARGET / 'release/libzay_core.a'


def info_plist(tools):
    """The same metadata XcodeGen and Xcode produce, from the same project.yml."""
    project = yaml.safe_load((IOS / 'project.yml').read_text())
    info = dict(project['targets'][APP]['info']['properties'])
    build = os.environ.get('ZAY_BUILD')
    if not build:
        described = subprocess.run(['git', 'describe', '--always', '--dirty', '--exclude=*'], cwd=ROOT, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        build = described.stdout.strip() or 'local'
    info.update(
        ZayBuild=build, CFBundleDevelopmentRegion='en', CFBundleExecutable=APP, CFBundleInfoDictionaryVersion='6.0',
        CFBundleIdentifier=f"{project['options']['bundleIdPrefix']}.{APP}", CFBundleName=APP,
        CFBundlePackageType='APPL', CFBundleShortVersionString='1.0', CFBundleVersion='1',
        CFBundleSupportedPlatforms=['iPhoneOS'], MinimumOSVersion=tools.minimum, LSRequiresIPhoneOS=True,
        DTPlatformName='iphoneos', DTPlatformVersion=tools.sdk_version, DTSDKName=f'iphoneos{tools.sdk_version}',
        UIDeviceFamily=[1, 2], UIRequiredDeviceCapabilities=['arm64'],
    )
    return info


def ipa(tools):
    library = rust_library(tools, bindings())
    bundle = WORK / f'Payload/{APP}.app'
    shutil.rmtree(WORK / 'Payload', ignore_errors=True)
    bundle.mkdir(parents=True)
    project = yaml.safe_load((IOS / 'project.yml').read_text())
    link = [f'--ld-path={tools.darwin}/toolset/bin/ld64.lld', '-mlinker-version=1200', '-isysroot', tools.sdk,
            '-resource-dir', tools.resources / 'clang']
    run([*tools.swiftc(), '-O', '-whole-module-optimization', *sources(), library,
         *(arg for setting in link for arg in ('-Xclang-linker', setting)),
         '-Xlinker', '-no_adhoc_codesign', '-Xlinker', '-dead_strip', '-Xlinker', '-rpath', '-Xlinker', '/usr/lib/swift',
         *project['settings']['base']['OTHER_LDFLAGS'], '-o', bundle / APP])
    (bundle / 'Info.plist').write_bytes(plistlib.dumps(info_plist(tools), fmt=plistlib.FMT_BINARY))
    (bundle / 'PkgInfo').write_bytes(b'APPL????')
    shutil.copy2(IOS / APP / 'OpusNotices.txt', bundle / 'OpusNotices.txt')
    for icon in sorted((IOS / APP / 'AppIcon').glob('*.png')):
        shutil.copy2(icon, bundle / icon.name)
    verify(tools, bundle)
    output = ROOT / f'build/{APP}-unsigned.ipa'
    output.unlink(missing_ok=True)
    with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(bundle.rglob('*')):
            archive.write(path, path.relative_to(WORK))
    with zipfile.ZipFile(output) as archive:
        if archive.testzip():
            fail('the IPA is corrupt')
        if not archive.getinfo(f'Payload/{APP}.app/{APP}').external_attr >> 16 & stat.S_IXUSR:
            fail('the executable lost its executable mode')
    print(f'{output} ({output.stat().st_size:,} bytes)')


def verify(tools, bundle):
    run([sys.executable, 'scripts/native-ios-platform.py', 'app', bundle])
    headers = capture(tools.swift / 'llvm-objdump', '--macho', '--private-headers', bundle / APP)
    # SwiftUI picks the system design from the SDK recorded in the executable.
    for expected in ('platform ios', f'minos {tools.minimum}', f'sdk {tools.sdk_version}'):
        if expected not in headers.lower():
            fail(f'unexpected executable: missing "{expected}"')
    info = plistlib.loads((bundle / 'Info.plist').read_bytes())
    for icons in ('CFBundleIcons', 'CFBundleIcons~ipad'):
        for name in info[icons]['CFBundlePrimaryIcon']['CFBundleIconFiles']:
            if not (bundle / f'{name}@2x.png').is_file():
                fail(f'app icon {name}@2x.png is missing; run scripts/native-ios-icon.py')
    if 'LC_CODE_SIGNATURE' in headers:
        fail('LiveContainer delivery must remain unsigned')


if __name__ == '__main__':
    modes = {'typecheck': typecheck, 'ipa': ipa}
    if sys.argv[1:] == ['swift-bin']:
        print(swift_bin())
        raise SystemExit
    if sys.argv[1:] == ['test']:
        # The default build system can't read GNU ld's version output on Linux.
        raise SystemExit(subprocess.run(
            ['swift', 'test', '--build-system', 'native', '--package-path', 'apps/ios', '--scratch-path', 'build/swift-logic'],
            cwd=ROOT, env=dict(os.environ, PATH=f"{swift_bin()}:{os.environ['PATH']}")).returncode)
    if len(sys.argv) != 2 or sys.argv[1] not in modes:
        raise SystemExit(__doc__)
    WORK.mkdir(parents=True, exist_ok=True)
    try:
        modes[sys.argv[1]](Toolchain())
    except subprocess.CalledProcessError as error:
        fail(f'{Path(str(error.cmd[0])).name} failed with exit code {error.returncode}')
