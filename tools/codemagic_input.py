#!/usr/bin/env python3
"""Create a short-lived Codemagic secret for an existing private GitHub release asset."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
from urllib.error import HTTPError, URLError
from urllib.request import build_opener, HTTPRedirectHandler, Request

from codemagic_ios import SECRET, build_context

API = 'https://api.github.com/repos/'


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def api_request(path, binary=False):
    token = os.environ.get('GH_TOKEN')
    if not token:
        raise ValueError('GH_TOKEN required on the machine preparing the private asset')
    accept = 'application/octet-stream' if binary else 'application/vnd.github+json'
    request = Request(API + path, headers={'Accept': accept, 'Authorization': 'Bearer ' + token})
    try:
        with build_opener(NoRedirect).open(request, timeout=30) as response:
            if not binary:
                return json.load(response)
    except HTTPError as error:
        if binary and error.code == 302 and error.headers.get('Location'):
            return error.headers['Location']
        raise ValueError(f'GitHub asset request failed with HTTP {error.code}') from None
    except URLError:
        raise ValueError('Could not reach the GitHub API') from None
    raise ValueError('GitHub did not provide a temporary redirect')


def write_private(path, data):
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'wb') as stream:
        stream.write(data)


def seal(archive, receipt, folder):
    # Optional local dependency only. No account credentials are needed here.
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    data = archive.read_bytes()
    if len(data) != receipt['bytes'] or hashlib.sha256(data).hexdigest() != receipt['sha256']:
        raise ValueError('The archive differs from the local pack receipt')
    key = AESGCM.generate_key(bit_length=256)
    nonce = os.urandom(12)
    encrypted = nonce + AESGCM(key).encrypt(nonce, data, None)
    folder.mkdir(mode=0o700)
    write_private(folder / 'input.bin', encrypted)
    write_private(folder / 'local-key.json', json.dumps(dict(
        key=base64.b64encode(key).decode(), sealed_sha256=hashlib.sha256(encrypted).hexdigest(),
        sha256=receipt['sha256'])).encode())


def descriptor(repo, asset_id, receipt, sealed=None):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+', repo) or repo.endswith(('/.', '/..')):
        raise ValueError('Expected owner/repository')
    if not str(asset_id).isdigit() or int(asset_id) < 1:
        raise ValueError('Expected a positive asset ID')
    metadata = api_request(repo)
    if metadata.get('private') is not True or metadata.get('full_name', '').lower() != repo.lower():
        raise ValueError('A matching private repository is required')
    source = f'{repo}/releases/assets/{asset_id}'
    asset = api_request(source)
    name, size, sha = 'fnv-game-inputs.zip', receipt['bytes'], receipt['sha256']
    if sealed is not None:
        if sealed['sha256'] != sha:
            raise ValueError('The local key belongs to a different archive')
        name, size, sha = 'input.bin', size + 28, sealed['sealed_sha256']
    if (asset.get('state') != 'uploaded' or asset.get('name') != name or
            asset.get('size') != size or asset.get('digest') != 'sha256:' + sha):
        raise ValueError('The private asset differs from the local pack receipt')
    record = dict(url=api_request(source, binary=True), sha256=receipt['sha256'],
                  executable_sha256=receipt['executable_sha256'])
    if sealed is not None:
        record.update(key=sealed['key'], sealed_sha256=sha)
    encoded = base64.b64encode(json.dumps(record, separators=(',', ':')).encode()).decode()
    build_context({SECRET: encoded, 'CM_TRIGGER_SOURCE': 'api', 'BUILD_NUMBER': '1'})
    return encoded


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo')
    parser.add_argument('--asset', type=int)
    parser.add_argument('--seal', type=Path, help='encrypt a local packed ZIP into a new output directory')
    parser.add_argument('--local-key', type=Path, help='local-key.json from --seal')
    parser.add_argument('--receipt', type=Path, required=True, help='JSON from game_inputs.py pack')
    parser.add_argument('--out', type=Path, required=True, help='new private file or directory outside Git')
    args = parser.parse_args()
    if args.out.resolve().is_relative_to(Path(__file__).resolve().parents[1]):
        parser.error('Write the temporary secret outside the source checkout')
    try:
        receipt = json.loads(args.receipt.read_text())
        if args.seal:
            if args.repo or args.asset or args.local_key:
                parser.error('Use --seal separately from the release link operation')
            seal(args.seal, receipt, args.out)
            print('Upload only input.bin to the private draft. Keep local-key.json private.')
            return
        if not args.repo or not args.asset:
            parser.error('Supply --repo and --asset to request a temporary link')
        sealed = json.loads(args.local_key.read_text()) if args.local_key else None
        value = descriptor(args.repo, args.asset, receipt, sealed)
        write_private(args.out, value.encode())
        print(f'Created a short-lived {SECRET} descriptor. Keep the text file private.')
    except (ValueError, KeyError, OSError, ImportError) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
