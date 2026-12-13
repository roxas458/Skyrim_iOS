"""Structural IPA checks using synthetic non-runnable Mach-O headers and ZIPs."""
import io
import json
from pathlib import Path
import plistlib
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
from app_identity import app_identity
from build_ios import bundle_notices, publish_catalyst, publish_ipa
from ios_object_cache import digest
from verify_ipa import check_executable, verify


def macho(platform=2, minimum=18, framework='UIKit', cpu=0x0100000C,
          entry=512, signature=False, extra=b''):
    lib = f'/System/Library/Frameworks/{framework}.framework/{framework}\0'.encode()
    lib += bytes(-len(lib) % 8)
    commands = [
        struct.pack('<II16sQQQQIIII', 0x19, 72, b'__TEXT', 0, 528, 0, 528, 5, 5, 0, 0),
        struct.pack('<6I', 0x32, 24, platform, minimum << 16, 26 << 16, 0),
        struct.pack('<IIQQ', 0x80000028, 24, entry, 0),
        struct.pack('<6I', 0xC, 24 + len(lib), 24, 0, 0, 0) + lib,
    ]
    if signature:
        commands.append(struct.pack('<4I', 0x1D, 16, 520, 8))
    if extra:
        commands.append(extra)
    table = b''.join(commands)
    return (struct.pack('<8I', 0xFEEDFACF, cpu, 0, 2, len(commands), len(table), 0, 0)
            + table).ljust(528, b'\0')


class PackageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.temp = Path(tmp.name)
        self.staged = self.temp / 'pending.ipa'

    def package(self, target='probe', binary=None, overrides=None, extra=None,
                omit=None, mode=stat.S_IFREG | 0o755):
        identity = app_identity(target)
        name = identity['name']
        prefix = f'Payload/{name}.app/'
        info = dict(CFBundleExecutable=name, CFBundleName=name, CFBundleDisplayName=name,
                    CFBundlePackageType='APPL', CFBundleSupportedPlatforms=['iPhoneOS'],
                    CFBundleIdentifier=identity['bundle_id'], CFBundleVersion='2',
                    CFBundleShortVersionString=identity['bundle_version'],
                    FNVDevelopmentVersion=identity['version'], UIDeviceFamily=[1, 2],
                    LSRequiresIPhoneOS=True, UIFileSharingEnabled=True, MinimumOSVersion='18.0',
                    LSSupportsOpeningDocumentsInPlace=True, FNVGuestCallTraceEnabled=False,
                    FNVCompilerOptimization='-O2',
                    UIApplicationSceneManifest={'UISceneConfigurations': {
                        'UIWindowSceneSessionRoleApplication': [{'UISceneDelegateClassName': 'App'}]}})
        if target == 'game':
            info['FNVExecutableSHA256'] = 'a' * 64
            info['CFBundleIcons'] = {'CFBundlePrimaryIcon': {'CFBundleIconName': 'AppIcon'}}
        info.update(overrides or {})
        with zipfile.ZipFile(self.staged, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
            archive.writestr(prefix + 'Info.plist', plistlib.dumps(info))
            if omit != 'Licenses/host-MIT.txt':
                archive.writestr(prefix + 'Licenses/host-MIT.txt', (ROOT / 'upstream/LICENSE').read_bytes())
            exe = zipfile.ZipInfo(prefix + name)
            exe.external_attr = mode << 16
            archive.writestr(exe, binary if binary is not None else macho())
            if target == 'game':
                for path in ['Assets.car', 'SKSEPluginPack.zip', 'LauncherBackground.jpg',
                             'Licenses/ogg-COPYING', 'Licenses/vorbis-COPYING']:
                    if path != omit:
                        archive.writestr(prefix + path, b'fixture')
            if extra:
                archive.writestr(prefix + extra, b'fixture')

    def test_valid_package_metadata(self):
        for target in ('game', 'probe'):
            self.package(target)
            result = verify(self.staged, target)
            self.assertTrue(result['unsigned'])
            self.assertEqual(result['minimum_os'], '18.0')
            self.assertEqual(result['sha256'], digest(self.staged))
            self.assertEqual(result['has_app_icon'], target == 'game')
        self.package(binary=macho(signature=True))
        result = verify(self.staged, 'probe')
        self.assertFalse(result['unsigned'])
        self.assertEqual(result['signature_verification'], 'not performed')

    def test_optimized_python_must_still_reject_invalid_ipa(self):
        self.package(binary=bytes(32))
        result = subprocess.run([sys.executable, '-O', ROOT / 'tools/verify_ipa.py',
                                 self.staged, '--target', 'probe'], text=True, capture_output=True)
        self.assertEqual(result.returncode, 2, result)
        self.assertIn('arm64', result.stderr)

    def test_plist_types_and_identity(self):
        for key, value in [('CFBundleIdentifier', 'wrong'), ('CFBundleVersion', '0'),
                           ('CFBundleShortVersionString', '0.4.0.1'), ('MinimumOSVersion', '17.0'),
                           ('FNVCompilerOptimization', ''), ('FNVGuestCallTraceEnabled', True),
                           ('UIDeviceFamily', [True, 2]), ('LSRequiresIPhoneOS', 1),
                           ('UIApplicationSceneManifest', {})]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.package(overrides={key: value})
                verify(self.staged, 'probe')

    def test_missing_game_payload_and_invalid_source_hash(self):
        for path in ['Assets.car', 'SKSEPluginPack.zip', 'LauncherBackground.jpg',
                     'Licenses/ogg-COPYING', 'Licenses/vorbis-COPYING']:
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, path):
                self.package('game', omit=path)
                verify(self.staged, 'game')
        self.package('game', overrides={'FNVExecutableSHA256': 'x' * 64})
        with self.assertRaisesRegex(ValueError, 'SHA256'):
            verify(self.staged, 'game')

    def test_unsafe_members(self):
        for name in ['../bad', '..\\bad', 'info.PLIST', 'Data/example.esm', 'copy.exe', 'test.ess']:
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.package(extra=name)
                verify(self.staged, 'probe')
        for mode in [stat.S_IFREG | 0o644, stat.S_IFLNK | 0o777]:
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                self.package(mode=mode)
                verify(self.staged, 'probe')

    def test_macho_boundaries(self):
        for binary in [macho(platform=7), macho(minimum=17), macho(framework='AppKit'),
                       macho(cpu=7), macho(entry=528), macho(entry=1),
                       macho(extra=struct.pack('<II', 0xC, 8)),
                       macho(extra=struct.pack('<II', 0x32, 8)),
                       macho(extra=struct.pack('<II', 1, 0))]:
            with self.assertRaises(ValueError):
                check_executable(io.BytesIO(binary), len(binary))
        good = macho()
        for size in range(len(good)):
            with self.subTest(size=size), self.assertRaises(ValueError):
                check_executable(io.BytesIO(good[:size]), size)

    def test_host_notices_and_catalyst_signing_failure(self):
        self.package(omit='Licenses/host-MIT.txt')
        with self.assertRaisesRegex(ValueError, 'host-MIT'):
            verify(self.staged, 'probe')
        staged, output = self.temp / 'new.app', self.temp / 'current.app'
        output.mkdir()
        (output / 'previous').write_bytes(b'old')
        codec = self.temp / 'codec'
        (codec / 'licenses').mkdir(parents=True)
        (codec / 'licenses/ogg-COPYING').write_bytes(b'notice')
        ffmpeg = self.temp / 'ffmpeg'
        (ffmpeg / 'licenses').mkdir(parents=True)
        (ffmpeg / 'licenses/ffmpeg-COPYING.LGPLv2.1').write_bytes(b'FFmpeg notice')
        (ffmpeg / 'licenses/extra.bin').write_bytes(b'private')
        bundle_notices(staged, codec, True, ffmpeg)
        notices = staged / 'Contents/Resources/Licenses'
        self.assertEqual((notices / 'host-MIT.txt').read_bytes(), (ROOT / 'upstream/LICENSE').read_bytes())
        self.assertEqual((notices / 'ogg-COPYING').read_bytes(), b'notice')
        self.assertEqual((notices / 'ffmpeg-COPYING.LGPLv2.1').read_bytes(), b'FFmpeg notice')
        self.assertFalse((notices / 'extra.bin').exists())
        with patch('build_ios.run', side_effect=[None, subprocess.CalledProcessError(1, 'codesign')]):
            with self.assertRaises(subprocess.CalledProcessError):
                publish_catalyst(staged, output)
        self.assertEqual((output / 'previous').read_bytes(), b'old')

    def test_failed_validation_preserves_previous_ipa_and_receipt(self):
        output = self.temp / 'release.ipa'
        receipt = self.temp / 'receipt.json'
        output.write_bytes(b'old package')
        receipt.write_bytes(b'old receipt')
        self.package(binary=bytes(32))
        with self.assertRaises(ValueError):
            publish_ipa(self.staged, output, 'probe', receipt)
        self.assertEqual(output.read_bytes(), b'old package')
        self.assertEqual(receipt.read_bytes(), b'old receipt')
        self.package()
        with self.assertRaisesRegex(ValueError, 'overwrite'):
            publish_ipa(self.staged, output, 'probe', output)
        publish_ipa(self.staged, output, 'probe', receipt)
        self.assertEqual(json.loads(receipt.read_text()), verify(output, 'probe'))


if __name__ == '__main__':
    unittest.main()
