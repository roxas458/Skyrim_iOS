#!/usr/bin/env python3
"""Check the structure of a locally built iPhoneOS IPA without executing it."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import tempfile
import unicodedata
from xml.parsers.expat import ExpatError
import zipfile

from app_identity import app_identity, validate_build_number
from ios_object_cache import digest


def require(condition, message):
    # These are release checks. Python's -O flag must never remove them.
    if not condition:
        raise ValueError(message)


def check_members(archive, prefix):
    seen = set()
    members = {}
    for entry in archive.infolist():
        name = entry.filename
        parts = name.rstrip('/').split('/')
        require(entry.orig_filename == name and '\\' not in name
                and all(part not in ('', '.', '..') for part in parts),
                f'Unsafe ZIP member path: {name!r}')
        canonical = unicodedata.normalize('NFC', name.rstrip('/')).casefold()
        require(canonical not in seen, f'Duplicate ZIP member: {name}')
        seen.add(canonical)
        require(name.startswith(prefix) or name == 'Payload/', f'Unexpected bundle path: {name}')
        kind = stat.S_IFMT(entry.external_attr >> 16)
        require(kind in (0, stat.S_IFDIR if entry.is_dir() else stat.S_IFREG),
                f'Unexpected ZIP member type: {name}')
        require(not canonical.endswith(('.exe', '.bsa', '.esm', '.esp', '.ess', '.bik')),
                f'Private game file in package: {name}')
        if not entry.is_dir():
            members[name] = entry
    bad = archive.testzip()
    require(bad is None, f'ZIP integrity failure: {bad}')
    return members


def check_plist(info, target, identity):
    require(isinstance(info, dict), 'Expected Info.plist dictionary')
    name = identity['name']
    expected = dict(CFBundleExecutable=name, CFBundleName=name, CFBundleDisplayName=name,
                    CFBundleIdentifier=identity['bundle_id'], CFBundlePackageType='APPL',
                    CFBundleShortVersionString=identity['bundle_version'],
                    FNVDevelopmentVersion=identity['version'], MinimumOSVersion='18.0',
                    CFBundleSupportedPlatforms=['iPhoneOS'], UIDeviceFamily=[1, 2],
                    LSRequiresIPhoneOS=True, UIFileSharingEnabled=True,
                    LSSupportsOpeningDocumentsInPlace=True)
    for key, value in expected.items():
        actual = info.get(key)
        require(type(actual) is type(value) and actual == value, f'Invalid {key}')
    require(all(type(i) is int for i in info['UIDeviceFamily']), 'Invalid UIDeviceFamily')
    validate_build_number(info.get('CFBundleVersion'))
    trace = info.get('FNVGuestCallTraceEnabled')
    require(isinstance(trace, bool) and (target != 'probe' or not trace), 'Invalid call trace setting')
    opt = info.get('FNVCompilerOptimization')
    require(isinstance(opt, str) and opt.strip(), 'Invalid optimization setting')
    manifest = info.get('UIApplicationSceneManifest')
    configs = manifest.get('UISceneConfigurations') if isinstance(manifest, dict) else None
    scenes = configs.get('UIWindowSceneSessionRoleApplication') if isinstance(configs, dict) else None
    require(isinstance(scenes, list) and any(isinstance(scene, dict)
            and scene.get('UISceneDelegateClassName') == 'App' for scene in scenes),
            'Missing App scene delegate')
    if target == 'game':
        sha = info.get('FNVExecutableSHA256')
        require(isinstance(sha, str) and re.fullmatch('[0-9a-fA-F]{64}', sha),
                'Invalid FNVExecutableSHA256')
        icons = info.get('CFBundleIcons')
        require(isinstance(icons, dict) and isinstance(icons.get('CFBundlePrimaryIcon'), dict)
                and icons['CFBundlePrimaryIcon'], 'Missing primary app icon')


def check_executable(stream, length):
    """Read only the 64-bit Mach-O header and load commands, even for large IPAs."""
    header = stream.read(32)
    require(len(header) == 32, 'Truncated Mach-O header')
    magic, cpu, _, filetype, ncmds, size, _, _ = struct.unpack('<8I', header)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C and filetype == 2,
            'Expected thin little-endian arm64 Mach-O executable')
    require(ncmds * 8 <= size <= min(length - 32, 16 << 20), 'Invalid load command table size')
    commands = stream.read(size)
    require(len(commands) == size, 'Truncated load command table')
    cursor = 0
    frameworks, platforms, entries, text_segments = [], [], [], []
    has_signature = False
    for _ in range(ncmds):
        require(cursor + 8 <= size, 'Missing Mach-O load command')
        kind, count = struct.unpack_from('<II', commands, cursor)
        require(count >= 8 and count % 8 == 0 and cursor + count <= size, 'Invalid load command size')
        if kind == 0x32:  # LC_BUILD_VERSION
            require(count >= 24, 'Truncated build version')
            platform, minimum, sdk, tools = struct.unpack_from('<4I', commands, cursor + 8)
            require(count == 24 + 8 * tools and minimum == (18 << 16) and sdk >= minimum,
                    'Invalid iOS deployment target or SDK')
            platforms.append(platform)
        elif kind in (0xC, 0x80000018, 0x8000001F, 0x80000023):  # dylib loads
            require(count >= 24, 'Truncated dylib command')
            offset, = struct.unpack_from('<I', commands, cursor + 8)
            require(24 <= offset < count, 'Invalid dylib name offset')
            start = cursor + offset
            end = commands.find(b'\0', start, cursor + count)
            require(end > start, 'Invalid dylib name')
            frameworks.append(commands[start:end].decode())
        elif kind == 0x19:  # LC_SEGMENT_64
            require(count >= 72, 'Truncated segment command')
            fileoff, filesize, _, prot, nsects = struct.unpack_from('<QQIII', commands, cursor + 40)
            require(count == 72 + 80 * nsects and fileoff + filesize <= length,
                    'Invalid segment bounds')
            if prot & 4:  # VM_PROT_EXECUTE
                text_segments.append((fileoff, fileoff + filesize))
        elif kind == 0x80000028:  # LC_MAIN
            require(count == 24, 'Invalid entry command')
            entries.append(struct.unpack_from('<Q', commands, cursor + 8)[0])
        elif kind == 0x1D:  # LC_CODE_SIGNATURE, possibly ad hoc
            require(count == 16 and not has_signature, 'Invalid signature command')
            offset, data_size = struct.unpack_from('<II', commands, cursor + 8)
            require(offset >= size + 32 and data_size and offset + data_size <= length,
                    'Invalid signature bounds')
            has_signature = True
        cursor += count
    require(cursor == size, 'Load command count mismatch')
    require(platforms == [2], f'Expected iOS device platform, got {platforms}')
    require(len(entries) == 1 and entries[0] >= size + 32
            and any(start <= entries[0] < end for start, end in text_segments),
            'Missing entry point in executable segment')
    require(any('/UIKit.framework/' in item for item in frameworks), 'UIKit missing')
    require(not any('/AppKit.framework/' in item for item in frameworks), 'AppKit linked')
    return frameworks, has_signature


def verify(path, target):
    require(target in ('probe', 'game'), 'Expected an iOS package target')
    identity = app_identity(target)
    name = identity['name']
    prefix = f'Payload/{name}.app/'
    with zipfile.ZipFile(path) as archive:
        members = check_members(archive, prefix)
        required = [name, 'Info.plist', 'Licenses/host-MIT.txt']
        if target == 'game':
            required += ['Assets.car', 'LauncherBackground.jpg', 'SKSEPluginPack.zip',
                         'Licenses/ogg-COPYING', 'Licenses/vorbis-COPYING']
        for filename in required:
            member = members.get(prefix + filename)
            require(member and member.file_size, f'Missing or empty {filename}')
        require(members[prefix + 'Info.plist'].file_size <= (1 << 20), 'Oversized Info.plist')
        try:
            info = plistlib.loads(archive.read(prefix + 'Info.plist'))
        except (plistlib.InvalidFileException, ExpatError, ValueError, TypeError, IndexError) as error:
            raise ValueError('Malformed Info.plist') from error
        check_plist(info, target, identity)
        executable = members[prefix + name]
        mode = executable.external_attr >> 16
        require(stat.S_ISREG(mode) and mode & 0o111, 'Executable ZIP mode missing')
        with archive.open(executable) as stream:
            frameworks, has_signature = check_executable(stream, executable.file_size)
        return dict(target=target, ipa=str(path.resolve()), sha256=digest(path),
                    bytes=path.stat().st_size, bundle_id=info['CFBundleIdentifier'], architecture='arm64',
                    platform='iPhoneOS', minimum_os=info['MinimumOSVersion'], executable_mode=oct(mode & 0o777),
                    zip_members=len(archive.infolist()), has_app_icon=(prefix + 'Assets.car') in members,
                    dylibs=frameworks, unsigned=not has_signature, signature_verification='not performed',
                    executable_sha256=info.get('FNVExecutableSHA256'),
                    build_source_commit=info.get('FNVBuildSourceCommit'), build_version=info['CFBundleVersion'],
                    call_trace=info['FNVGuestCallTraceEnabled'], optimization=info['FNVCompilerOptimization'])


def write_receipt(path, result):
    require(path.resolve() != Path(result['ipa']), 'Receipt cannot overwrite the IPA')
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        pending = Path(temp) / 'receipt.json'
        pending.write_text(json.dumps(result, indent=2) + '\n')
        os.replace(pending, path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ipa', type=Path)
    parser.add_argument('--target', choices=['probe', 'game'], required=True)
    parser.add_argument('--receipt', type=Path)
    args = parser.parse_args()
    try:
        result = verify(args.ipa, args.target)
        if args.receipt:
            write_receipt(args.receipt, result)
    except (OSError, ValueError, zipfile.BadZipFile, RuntimeError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
