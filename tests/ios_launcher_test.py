"""Builds and runs ios_launcher_test.m for Mac Catalyst:
tests FNVProtobuf, FNVSteamVDF (binary + text), FNVLzmaDec + FNVSteamChunk (VZip + ZIP + AES +
Adler32 + filename decryption), FNVSteamIDFromRefreshTokenJWT, FNVSteamParseManifestData,
FNVSteamStubUnpacker end-to-end on a synthetic PE32 wrapped binary, FNVLauncherInspectGameRoot,
FNVQRCodeImageForString, and FNVLauncherViewController UI states (Ready & MissingGame QR)."""
import lzma
from pathlib import Path
import struct
import subprocess
import tempfile
import zipfile
import zlib

root = Path(__file__).resolve().parents[1]


def build_manifest_bytes(encrypted_name_b64=None):
    # Minimal protobuf helpers inside Python for generating a test manifest fixture
    def varint(n):
        out = bytearray()
        while True:
            b = n & 0x7F
            n >>= 7
            if n:
                out.append(b | 0x80)
            else:
                out.append(b)
                break
        return bytes(out)

    def pb_bytes(field, data):
        return varint((field << 3) | 2) + varint(len(data)) + data

    def pb_varint(field, val):
        return varint((field << 3) | 0) + varint(val)

    def pb_fixed32(field, val):
        return varint((field << 3) | 5) + struct.pack('<I', val)

    chunk_data = (
        pb_bytes(1, b'\xAB' * 20) +
        pb_fixed32(2, 0x12345678) +
        pb_varint(3, 0) +
        pb_varint(4, 512) +
        pb_varint(5, 128)
    )
    name = encrypted_name_b64 if encrypted_name_b64 else b'Data\\Skyrim.esm'
    mapping = (
        pb_bytes(1, name) +
        pb_varint(2, 512) +
        pb_varint(3, 32) +        # Executable flag (0x20) must NOT be skipped
        pb_bytes(4, b'\x11' * 20) +  # sha_filename
        pb_bytes(5, b'\x22' * 20) +  # sha_content
        pb_bytes(6, chunk_data)      # repeated chunks
    )
    payload = pb_bytes(1, mapping)
    meta = (
        pb_varint(4, 1 if encrypted_name_b64 else 0) +  # filenames_encrypted
        pb_varint(5, 5000000)                           # cb_disk_original (non-zero must NOT trigger decrypt)
    )
    return (
        struct.pack('<II', 0x71F617D0, len(payload)) + payload +
        struct.pack('<II', 0x1F4812BE, len(meta)) + meta +
        struct.pack('<I', 0x32C415AB)
    )


def main():
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    with tempfile.TemporaryDirectory() as temp:
        tdir = Path(temp)

        # Fixture 1: Real LZMA1-compressed Steam VZip blob from Python lzma.FORMAT_ALONE
        plain = (b'The Elder Scrolls V: Skyrim iOS Launcher VZip Test Payload!\n' * 64)
        lzma_alone = lzma.compress(plain, format=lzma.FORMAT_ALONE, preset=6)
        props = lzma_alone[:5]
        raw_stream = lzma_alone[13:]  # skip 5-byte props + 8-byte size
        crc = zlib.crc32(plain) & 0xFFFFFFFF
        vzip = b'VZa\x01\x00\x00\x00' + props + raw_stream + struct.pack('<II', crc, len(plain)) + b'zv'
        (tdir / 'vzip_plain.bin').write_bytes(plain)
        (tdir / 'vzip_blob.bin').write_bytes(vzip)

        # Fixture 2: Real ZIP-compressed Steam chunk
        chunk_zip_path = tdir / 'chunk.zip'
        with zipfile.ZipFile(chunk_zip_path, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr('chunk', plain)

        # Fixture 3: Real ZIP-compressed manifest
        manifest_raw = build_manifest_bytes()
        manifest_zip_path = tdir / 'manifest.zip'
        with zipfile.ZipFile(manifest_zip_path, 'w', compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr('manifest', manifest_raw)

        binary = tdir / 'ios-launcher-test'
        sources = [
            root / 'tests/ios_launcher_test.m',
            root / 'ios/steam/FNVProtobuf.c',
            root / 'ios/steam/FNVSteamVDF.c',
            root / 'ios/steam/FNVLzmaDec.c',
            root / 'ios/steam/FNVSteamChunk.m',
            root / 'ios/steam/FNVSteamStubUnpacker.c',
            root / 'ios/steam/FNVSteamClient.m',
            root / 'ios/steam/FNVSteamDownloader.m',
            root / 'ios/steam/FNVSteamAuthStore.m',
            root / 'ios/steam/FNVSteamCloud.m',
            root / 'ios/FNVLauncherViewController.m',
            root / 'ios/FNVLauncherInfoViewController.m',
            root / 'ios/FNVSaveManagerViewController.m',
            root / 'ios/FNVSaveStore.c',
            root / 'ios/FNVShaderPrewarm.m',
            root / 'ios/mods/FNVModArchive.m',
            root / 'ios/mods/FNVFomodParser.m',
            root / 'ios/mods/FNVModManager.m',
            root / 'ios/mods/FNVNexusAPI.m',
            root / 'ios/mods/FNVFomodWizardViewController.m',
            root / 'ios/mods/FNVModOrganizerViewController.m',
            root / 'upstream/recomp/host/mod_vfs.c',
            root / 'ios/FNVSettings.m',
            root / 'ios/FNVGameGraphics.m',
            root / 'ios/FNVSettingsViewController.m',
            root / 'ios/FNVDisplay.c',
            root / 'upstream/recomp/host/bc_to_astc.c',
            root / 'upstream/recomp/host/astc_cache.c',
            root / 'upstream/recomp/host/sm2msl.c',
        ]
        subprocess.run([
            'xcrun', 'clang', '-O1', '-fobjc-arc',
            '-target', 'arm64-apple-ios18.0-macabi',
            '-isysroot', sdk,
            '-iframework', sdk + '/System/iOSSupport/System/Library/Frameworks',
            '-isystem', sdk + '/System/iOSSupport/usr/include',
            '-I', str(root / 'ios'),
            '-I', str(root / 'ios/steam'),
            '-I', str(root / 'ios/mods'),
            '-I', str(root / 'upstream/recomp/host'),
            *[str(s) for s in sources],
            '-lz',
            '-larchive',
            '-framework', 'Foundation',
            '-framework', 'UIKit',
            '-framework', 'WebKit',
            '-framework', 'UniformTypeIdentifiers',
            '-framework', 'Metal',
            '-framework', 'CoreGraphics',
            '-framework', 'QuartzCore',
            '-framework', 'CoreImage',
            '-framework', 'Security',
            '-o', str(binary),
        ], check=True)
        subprocess.run([str(binary), str(tdir)], check=True, timeout=30)


if __name__ == '__main__':
    main()
