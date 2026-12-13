#!/usr/bin/env python3
"""Build a private unsigned game IPA on a manually selected Codemagic branch."""
import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import NamedTuple
from urllib.parse import urlsplit
import zipfile

from app_identity import validate_build_number
from ios_object_cache import digest
from verify_ipa import verify

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / 'tools'
PYTHON = sys.executable
SECRET = 'SKYRIM_INPUT_B64'
ASSET_HOSTS = {'release-assets.githubusercontent.com', 'objects.githubusercontent.com'}


class Sealed(NamedTuple):
    url: str
    key: bytes
    sha256: str
    mirror: str = ''

    def __repr__(self):
        return 'Sealed(<private>)'


class DownloadError(ValueError):
    """Network failure without URL, headers or response contents."""


def valid_url(url):
    address = urlsplit(url)
    return (address.scheme == 'https' and address.query and not address.fragment
            and url.isascii() and not re.search(r'[\x00-\x20\x7f"\\]', url))


def build_context(env):
    if (env.get('CM_TRIGGER_SOURCE') != 'api' or env.get('CM_PULL_REQUEST', '').lower()
            not in ('false', '') or env.get('CM_PULL_REQUEST_NUMBER') or env.get('CM_TAG')):
        raise ValueError('Use a manual branch build for private inputs')
    number = validate_build_number(env.get('PROJECT_BUILD_NUMBER') or env.get('BUILD_NUMBER', ''))
    encoded = env.pop(SECRET, '')
    try:
        record = json.loads(base64.b64decode(encoded, validate=True))
        url, archive_sha, exe_sha = (record[k] for k in ('url', 'sha256', 'executable_sha256'))
        address = urlsplit(url)
        valid = (valid_url(url) and
                 all(re.fullmatch('[a-f0-9]{64}', sha) for sha in (archive_sha, exe_sha)))
        raw_file = address.netloc == 'raw.githubusercontent.com'
        if raw_file or (address.netloc in ASSET_HOSTS and 'key' in record):
            key = base64.b64decode(record['key'], validate=True)
            sealed_sha = record['sealed_sha256']
            valid = valid and len(key) == 32 and re.fullmatch('[a-f0-9]{64}', sealed_sha)
            if raw_file:
                valid = valid and re.fullmatch(r'/[\w.-]+/[\w.-]+/[0-9a-f]{40}/input\.bin', address.path)
            mirror = record.get('mirror', '')
            if mirror:
                # GitHub's archive must contain the same pinned revision as the raw file.
                repo, commit, _ = address.path.rsplit('/', 2)
                fallback = urlsplit(mirror)
                valid = (valid and raw_file and valid_url(mirror) and fallback.netloc == 'codeload.github.com'
                         and fallback.path == f'{repo}/legacy.zip/{commit}')
            url = Sealed(url, key, sealed_sha, mirror)
        else:
            valid = (valid and address.netloc in ASSET_HOSTS and 'key' not in record
                     and 'sealed_sha256' not in record and 'mirror' not in record)
    except (ValueError, KeyError, TypeError, AttributeError):
        valid = False
    if not valid:
        raise ValueError('Missing or invalid temporary input descriptor in skyrim_private')
    return number, url, archive_sha, exe_sha


def fetch(url, archive):
    # A signed URL grants temporary access. Keep it out of process arguments,
    # environment snapshots, logs, receipts, and any subsequent subprocess.
    result = subprocess.run(
        ['curl', '-q', '--config', '-', '--proto', '=https', '--fail', '--silent',
         '--max-time', '480', '--max-filesize', str(2 * 1024**3), '--output', str(archive),
         '--write-out', '%{http_code}'],
        input=f'url = "{url}"\n', text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if result.returncode or not archive.is_file():
        status = result.stdout if re.fullmatch('[0-9]{3}', result.stdout or '') else 'unknown'
        raise DownloadError(f'Private download failed (curl {result.returncode}, HTTP {status})')


def download(url, archive, expected):
    fetch(url, archive)
    if digest(archive) != expected:
        raise ValueError('Private archive SHA-256 mismatch')


def download_mirror(source, sealed):
    wrapper = sealed.with_name('mirror.zip')
    fetch(source.mirror, wrapper)
    with zipfile.ZipFile(wrapper) as z:
        members = z.infolist()
        if not (len(members) == 2 and members[0].is_dir()
                and re.fullmatch(r'[\w.-]+/', members[0].filename)
                and members[1].filename == members[0].filename + 'input.bin'
                and 28 < members[1].file_size <= 100 * 1024**2):
            raise ValueError('Invalid encrypted input archive layout')
        # Never use a path from the archive as a filesystem destination.
        with z.open(members[1]) as src, sealed.open('wb') as out:
            shutil.copyfileobj(src, out)
    if digest(sealed) != source.sha256:
        raise ValueError('Encrypted input SHA-256 mismatch')


def retrieve(source, archive, expected):
    if not isinstance(source, Sealed):
        return download(source, archive, expected)
    with tempfile.TemporaryDirectory(dir=archive.parent) as tmp:
        sealed = Path(tmp) / 'input.bin'
        try:
            download(source.url, sealed, source.sha256)
        except DownloadError as exc:
            if not source.mirror:
                raise
            print(exc, 'Trying the same commit via the signed GitHub archive.')
            download_mirror(source, sealed)
        # CryptoKit authenticates the AES-GCM tag before writing any plaintext.
        result = subprocess.run(
            ['xcrun', 'swift', TOOLS / 'unseal.swift', sealed, archive],
            input=source.key, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if result.returncode or not archive.is_file():
            raise ValueError('Could not authenticate or decrypt the private input')
        if digest(archive) != expected:
            raise ValueError('Decrypted archive SHA-256 mismatch')


def check_translation(folder):
    generator = json.loads((folder / 'input-manifest.json').read_text()).get('generator')
    expected = {'emitter_sha256': digest(TOOLS / 'translate/emit.py'),
                'flag_analysis_sha256': digest(TOOLS / 'translate/flaglive.py')}
    if generator != expected:
        raise ValueError('The archive must come from this revision of the translation tools')
    # The two original allocators are referenced even when the host override is off.
    missing = {b'g_orig_a48d60', b'g_orig_a487b0'}
    for unit in (folder / 'generated').glob('tu_*.c'):
        missing.difference_update(re.findall(rb'\bvoid\s+(g_orig_a(?:48d60|487b0))\s*\([^)]*\)\s*\{',
                                             unit.read_bytes()))
        if not missing:
            return
    raise ValueError('Missing native allocator definitions in the translation')


def publish(out, destination, exe_sha, version, revision):
    ipa = out / 'Skyrim_iOS.ipa'
    receipt = verify(ipa, 'game')
    if (receipt['executable_sha256'] != exe_sha or receipt['build_version'] != version or
            receipt.get('build_source_commit') != revision):
        raise ValueError('Built IPA does not match the requested inputs, version and revision')
    with zipfile.ZipFile(ipa) as z:
        if not z.getinfo('Payload/Skyrim_iOS.app/Licenses/ffmpeg-COPYING.LGPLv2.1').file_size:
            raise ValueError('Missing FFmpeg notice')
    receipt.pop('executable_sha256')
    receipt['ipa'] = ipa.name
    # Codemagic also collects artifacts on failed jobs. Expose both files only
    # after all the checks have passed, with a single same-volume rename.
    staged = out / 'verified'
    staged.mkdir()
    (staged / 'game-validation.json').write_text(json.dumps(receipt, indent=2) + '\n')
    ipa.replace(staged / ipa.name)
    staged.rename(destination)


def run(*args, private=False):
    if not private:
        subprocess.run(args, cwd=ROOT, check=True)
        return
    # Compiler diagnostics may embed generated code, so keep the private log on the worker.
    with tempfile.TemporaryFile() as log:
        with subprocess.Popen(args, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT) as job:
            while True:
                try:
                    rc = job.wait(timeout=60)
                    break
                except subprocess.TimeoutExpired:
                    print('Private build step still running', flush=True)
        if rc:
            log.seek(0)
            for raw in log:
                # Report location and category only, never source lines or compiler commands.
                match = re.search(rb'(tu_[0-9a-f]+\.c|stubs\.c|table\.c):([0-9]+):[0-9]+: (?:fatal )?error:', raw)
                if match:
                    print('Compiler error in', match[1].decode(), 'line', match[2].decode())
                    break
                if b'Undefined symbols for architecture' in raw:
                    print('Linker error: undefined symbols')
                    break
                if b'duplicate symbol' in raw:
                    print('Linker error: duplicate symbol')
                    break
                for marker, category in ((b'library not found', 'Missing library'),
                                         (b'library ', 'Library lookup failed'),
                                         (b'IPA verification or publication failed', 'Package validation failed'),
                                         (b'actool: error', 'App icon compilation failed')):
                    if marker in raw and not raw.startswith(b' '):
                        print(category)
                        break
                else:
                    continue
                break
            raise ValueError(f'Private step failed with exit status {rc}')


def main():
    os.umask(0o077)
    version, url, archive_sha, exe_sha = build_context(os.environ)
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    if revision != os.environ.get('CM_COMMIT'):
        raise ValueError('Unexpected checkout revision')
    root = ROOT / 'build'
    root.mkdir(exist_ok=True)
    destination = root / 'verified'
    if destination.exists():
        raise ValueError('Use a fresh build directory')
    run('xcrun', '--sdk', 'iphoneos', '--show-sdk-version')
    with tempfile.TemporaryDirectory(dir=root) as work:
        stage = Path(work)
        inp = stage / 'inputs'
        archive = stage / 'private.zip'
        print('Checking private archive, manifest, executable and translation')
        retrieve(url, archive, archive_sha)
        run(PYTHON, TOOLS / 'game_inputs.py', 'unpack', archive, inp, '--archive-sha256',
            archive_sha, '--exe-sha256', exe_sha, private=True)
        check_translation(inp)
        print('Private archive verified and unpacked. Remote asset can now be removed.')
        codec = ROOT / 'deps/codecs-ios/prefix'
        ffmpeg = ROOT / 'deps/ffmpeg-ios'
        run(PYTHON, TOOLS / 'fetch_codecs.py', 'ios', '--out', codec)
        build = [PYTHON, TOOLS / 'build_ios.py', 'game', '--exe', inp / 'TESV.exe',
                 '--generated', inp / 'generated', '--codec-prefix', codec, '--ffmpeg-prefix', ffmpeg,
                 '--out', stage, '--jobs', '4', '--version', version]
        print('Checking mandatory SKSE sites before compiling libraries')
        run(*build, '--check-only', private=True)
        print('Building iPhoneOS FFmpeg with xWMA support')
        run('bash', 'scripts/build-ffmpeg-ios.sh')
        print('Compiling the game with Xcode and verifying the staged IPA')
        run(*build, private=True)
        publish(stage, destination, exe_sha, version, revision)
    print('Verified Skyrim_iOS.ipa for iPhoneOS arm64. Device signing is a separate step.')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, zipfile.BadZipFile) as exc:
        sys.exit(f'Build stopped: {exc}')
