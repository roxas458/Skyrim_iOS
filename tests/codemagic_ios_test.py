"""Portable checks for the manual macOS build. No network or game files."""
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
import codemagic_ios as cm
import codemagic_input as source
import verify_ipa_test

URL = 'https://release-assets.githubusercontent.com/fixture?sig=temporary'
SHA = 'a' * 64
REV = 'b' * 40


def context(url=URL, extra=None, **env):
    data = dict(url=url, sha256=SHA, executable_sha256=SHA, **(extra or {}))
    return dict({cm.SECRET: base64.b64encode(json.dumps(data).encode()).decode(),
                 'CM_TRIGGER_SOURCE': 'api', 'CM_PULL_REQUEST': 'false',
                 'PROJECT_BUILD_NUMBER': '2'}, **env)


class CodemagicTests(unittest.TestCase):
    def test_signed_mirror_is_bound_to_commit_and_ciphertext(self):
        primary = f'https://raw.githubusercontent.com/user/repo/{REV}/input.bin?token=test'
        mirror = f'https://codeload.github.com/user/repo/legacy.zip/{REV}?token=other'
        data = b'encrypted' * 8
        extra = dict(key=base64.b64encode(b'k' * 32).decode(),
                     sealed_sha256=hashlib.sha256(data).hexdigest(), mirror=mirror)
        src = cm.build_context(context(primary, extra))[1]
        self.assertEqual(src.mirror, mirror)
        for bad in [mirror.replace(REV, 'main'), mirror.replace('repo', 'other'),
                    mirror.replace('codeload', 'other'), mirror + '\nfoo', mirror.split('?')[0]]:
            with self.assertRaises(ValueError):
                cm.build_context(context(primary, dict(extra, mirror=bad)))
        with tempfile.TemporaryDirectory() as d, patch.object(cm, 'fetch'):
            sealed = Path(d) / 'input.bin'
            for name, value in [('other/input.bin', data), ('repo/../input.bin', data),
                                ('repo/input.bin', b'x' * 60), ('repo/input.bin', data)]:
                with zipfile.ZipFile(Path(d) / 'mirror.zip', 'w') as archive:
                    archive.writestr('repo/', b'')
                    archive.writestr(name, value)
                if name != 'repo/input.bin' or value != data:
                    with self.assertRaises(ValueError):
                        cm.download_mirror(src, sealed)
                else:
                    cm.download_mirror(src, sealed)
                    self.assertEqual(sealed.read_bytes(), data)

    def test_mirror_used_only_for_transport_errors(self):
        src = cm.Sealed('private', b'k' * 32, SHA, 'mirror')
        with tempfile.TemporaryDirectory() as d, patch.object(cm, 'download') as get, \
                patch.object(cm, 'download_mirror', side_effect=ValueError('mirror called')) as mirror:
            archive = Path(d) / 'archive.zip'
            get.side_effect = ValueError('digest')
            with self.assertRaisesRegex(ValueError, 'digest'):
                cm.retrieve(src, archive, SHA)
            mirror.assert_not_called()
            get.side_effect = cm.DownloadError('HTTP 404')
            with self.assertRaisesRegex(ValueError, 'mirror called'), patch('builtins.print'):
                cm.retrieve(src, archive, SHA)

    def test_require_encryption_and_pinned_commit_for_raw_file(self):
        url = f'https://raw.githubusercontent.com/user/repo/{REV}/input.bin?token=test'
        extra = dict(key=base64.b64encode(b'k' * 32).decode(), sealed_sha256=SHA)
        source = cm.build_context(context(url, extra))[1]
        self.assertEqual(source, cm.Sealed(url, b'k' * 32, SHA))
        self.assertNotIn('token', str(source))
        for bad, fields in [(url, {}), (url, dict(extra, key='YQ==')),
                            (url, dict(extra, sealed_sha256='wrong')),
                            (url.replace(REV, 'main'), extra), (url.split('?')[0], extra)]:
            with self.assertRaises(ValueError):
                cm.build_context(context(bad, fields))

    def test_signed_release_supports_authenticated_encryption(self):
        extra = dict(key=base64.b64encode(b'k' * 32).decode(), sealed_sha256=SHA)
        source = cm.build_context(context(URL, extra))[1]
        self.assertEqual(source, cm.Sealed(URL, b'k' * 32, SHA))
        for fields in [dict(key=extra['key']), dict(sealed_sha256=SHA),
                       dict(extra, mirror=URL), dict(extra, key='')]:
            with self.assertRaises(ValueError):
                cm.build_context(context(URL, fields))

    def test_require_exact_encrypted_release_before_requesting_a_link(self):
        repo = 'tester/mirror'
        info = dict(private=True, full_name=repo)
        receipt = dict(bytes=17, sha256=SHA, executable_sha256=SHA)
        local = dict(sha256=SHA, sealed_sha256='e'*64, key=base64.b64encode(b'k'*32).decode())
        asset = dict(state='uploaded', name='input.bin', size=45, digest='sha256:' + 'e'*64)
        with patch.object(source, 'api_request', side_effect=[info, asset, URL]):
            encoded = source.descriptor(repo, 1, receipt, local)
            self.assertEqual(cm.build_context(context(**{cm.SECRET: encoded}))[1],
                             cm.Sealed(URL, b'k'*32, 'e'*64))
        for bad in [dict(asset, size=17), dict(asset, name='local-key.json'),
                    dict(asset, digest='sha256:' + SHA)]:
            with patch.object(source, 'api_request', side_effect=[info, bad]) as get:
                with self.assertRaises(ValueError):
                    source.descriptor(repo, 1, receipt, local)
                self.assertEqual(get.call_count, 2)

    def test_sealed_input_checks_both_digests_and_uses_stdin(self):
        src = cm.Sealed('private-url', b'k' * 32, SHA)
        with tempfile.TemporaryDirectory() as d, patch.object(cm, 'download') as get, \
                patch.object(cm.subprocess, 'run') as swift:
            archive = Path(d) / 'archive.zip'
            swift.return_value.returncode = 1
            with self.assertRaisesRegex(ValueError, 'decrypt'):
                cm.retrieve(src, archive, SHA)
            self.assertEqual(swift.call_args.kwargs['input'], src.key)
            self.assertNotIn(src.key.decode(), str(swift.call_args.args[0]))
            self.assertEqual(get.call_args.args[2], src.sha256)
            swift.return_value.returncode = 0
            archive.write_bytes(b'zip')
            with self.assertRaisesRegex(ValueError, 'SHA-256'):
                cm.retrieve(src, archive, SHA)
            cm.retrieve(src, archive, cm.digest(archive))
            get.side_effect = ValueError('cipher digest')
            swift.reset_mock()
            with self.assertRaisesRegex(ValueError, 'cipher digest'):
                cm.retrieve(src, archive, SHA)
            swift.assert_not_called()

    def test_only_manual_trusted_inputs(self):
        env = context()
        self.assertEqual(cm.build_context(env), ('2', URL, SHA, SHA))
        self.assertNotIn(cm.SECRET, env)
        for override in [dict(CM_TRIGGER_SOURCE='webhook'), dict(CM_TRIGGER_SOURCE='schedule'),
                         dict(CM_PULL_REQUEST='true'), dict(CM_PULL_REQUEST_NUMBER='7'),
                         dict(CM_TAG='beta'), dict(PROJECT_BUILD_NUMBER='-1'),
                         {cm.SECRET: 'bad'}, {cm.SECRET: 'W10='}]:
            with self.assertRaises(ValueError):
                cm.build_context(context(**override))

    def test_deny_insecure_and_injected_addresses(self):
        for url in [URL.replace('https:', 'http:'), URL.replace('.com/', '.com.example/'),
                    URL + '\noutput = "other"', URL.replace('//', '//name@'),
                    URL + '\\', URL.split('?')[0]]:
            with self.assertRaises(ValueError) as error:
                cm.build_context(context(url))
            self.assertNotIn('sig=', str(error.exception))

    def test_require_private_repo_and_exact_asset_before_requesting_a_link(self):
        repo = 'tester/mirror'
        info = dict(private=True, full_name=repo)
        asset = dict(state='uploaded', name='fnv-game-inputs.zip', size=37, digest='sha256:' + SHA)
        receipt = dict(bytes=37, sha256=SHA, executable_sha256=SHA)
        with patch.object(source, 'api_request', side_effect=[info, asset, URL]) as fetch:
            encoded = source.descriptor(repo, 1, receipt)
            self.assertEqual(cm.build_context(context(**{cm.SECRET: encoded})), ('2', URL, SHA, SHA))
            fetch.assert_called_with(repo + '/releases/assets/1', binary=True)
        for replies in [[dict(info, private=False)], [dict(info, full_name='other/project')],
                        [info, dict(asset, digest='sha256:' + 'b'*64)], [info, dict(asset, size=34)]]:
            with patch.object(source, 'api_request', side_effect=replies) as fetch:
                with self.assertRaises(ValueError):
                    source.descriptor(repo, 1, receipt)
                self.assertEqual(fetch.call_count, len(replies))
        for bad in ['https://other.invalid/private', 'repo/..', 'repo/x?new', 'repo/name/other']:
            with patch.object(source, 'api_request') as fetch:
                with self.assertRaises(ValueError):
                    source.descriptor(bad, 1, receipt)
                fetch.assert_not_called()

    def test_download_confidentiality_and_digest(self):
        with tempfile.TemporaryDirectory() as d:
            archive = Path(d) / 'input.zip'
            archive.write_bytes(b'local-fixture')
            with patch.object(cm.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
                cm.retrieve(URL, archive, hashlib.sha256(b'local-fixture').hexdigest())
                self.assertNotIn(URL, str(run.call_args.args[0]))
                self.assertIn(URL, run.call_args.kwargs['input'])
                self.assertNotIn('--location', run.call_args.args[0])
                with self.assertRaisesRegex(ValueError, 'SHA-256'):
                    cm.retrieve(URL, archive, SHA)
                run.return_value = subprocess.CompletedProcess([], 22)
                with self.assertRaisesRegex(ValueError, 'download failed'):
                    cm.retrieve(URL, archive, SHA)

    def test_provenance_and_required_allocator_bodies(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            generated = folder / 'generated'
            generated.mkdir()
            manifest = folder / 'input-manifest.json'
            manifest.write_text('{}')
            with self.assertRaisesRegex(ValueError, 'translation tools'):
                cm.check_translation(folder)
            manifest.write_text(json.dumps({'generator': {
                'emitter_sha256': cm.digest(ROOT / 'tools/translate/emit.py'),
                'flag_analysis_sha256': cm.digest(ROOT / 'tools/translate/flaglive.py')}}))
            (generated / 'tu_1.c').write_text('void g_orig_a48d60(CPU *c){} void g_orig_a487b0(CPU *c);')
            with self.assertRaisesRegex(ValueError, 'allocator'):
                cm.check_translation(folder)
            (generated / 'tu_2.c').write_text('void g_orig_a487b0(CPU *c){}')
            cm.check_translation(folder)

    def test_export_only_verified_game_and_sanitized_receipt(self):
        fixture = verify_ipa_test.PackageTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        out = fixture.temp
        dest = out / 'published'
        source = out / 'Skyrim_iOS.ipa'
        info = {'FNVBuildSourceCommit': REV}
        fixture.package('game', overrides=info)
        fixture.staged.replace(source)
        with self.assertRaises(KeyError):
            cm.publish(out, dest, SHA, '2', REV)
        fixture.package('game', overrides=info, extra='Licenses/ffmpeg-COPYING.LGPLv2.1')
        fixture.staged.replace(source)
        for args in [(SHA, '3', REV), ('c'*64, '2', REV), (SHA, '2', 'd'*40)]:
            with self.assertRaises(ValueError):
                cm.publish(out, dest, *args)
            self.assertFalse(dest.exists())
        cm.publish(out, dest, SHA, '2', REV)
        self.assertEqual({p.name for p in dest.iterdir()}, {'Skyrim_iOS.ipa', 'game-validation.json'})
        receipt = (dest / 'game-validation.json').read_text()
        self.assertNotIn(SHA, receipt)
        self.assertNotIn(str(out), receipt)
        self.assertEqual(json.loads(receipt)['sha256'], cm.digest(dest / source.name))


if __name__ == '__main__':
    unittest.main()
