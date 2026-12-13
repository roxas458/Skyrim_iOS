#!/usr/bin/env python3
"""Create a short-lived Codemagic secret for an existing private GitHub release asset."""
import argparse
import base64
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


def descriptor(repo, asset_id, receipt):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+', repo) or repo.endswith(('/.', '/..')):
        raise ValueError('Expected owner/repository')
    if not str(asset_id).isdigit() or int(asset_id) < 1:
        raise ValueError('Expected a positive asset ID')
    metadata = api_request(repo)
    if metadata.get('private') is not True or metadata.get('full_name', '').lower() != repo.lower():
        raise ValueError('A matching private repository is required')
    source = f'{repo}/releases/assets/{asset_id}'
    asset = api_request(source)
    if (asset.get('state') != 'uploaded' or asset.get('name') != 'fnv-game-inputs.zip' or
            asset.get('size') != receipt['bytes'] or asset.get('digest') != 'sha256:' + receipt['sha256']):
        raise ValueError('The private asset differs from the local pack receipt')
    record = dict(url=api_request(source, binary=True), sha256=receipt['sha256'],
                  executable_sha256=receipt['executable_sha256'])
    encoded = base64.b64encode(json.dumps(record, separators=(',', ':')).encode()).decode()
    build_context({SECRET: encoded, 'CM_TRIGGER_SOURCE': 'api', 'BUILD_NUMBER': '1'})
    return encoded


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', required=True)
    parser.add_argument('--asset', required=True, type=int)
    parser.add_argument('--receipt', type=Path, required=True, help='JSON from game_inputs.py pack')
    parser.add_argument('--out', type=Path, required=True, help='new private text file outside Git')
    args = parser.parse_args()
    if args.out.resolve().is_relative_to(Path(__file__).resolve().parents[1]):
        parser.error('Write the temporary secret outside the source checkout')
    try:
        value = descriptor(args.repo, args.asset, json.loads(args.receipt.read_text()))
        with os.fdopen(os.open(args.out, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'w') as stream:
            stream.write(value)
        print(f'Created a short-lived {SECRET} descriptor. Keep the text file private.')
    except (ValueError, KeyError, OSError) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
