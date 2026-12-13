"""Check the local build gate offline. No game files or Xcode required."""
from pathlib import Path
import os
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/"tools"))
import build_ios

def expect_invalid(exe, image, reason):
    exe.write_bytes(image)
    try:
        build_ios.skse_hooks.verify_exe(exe)
    except ValueError as exc:
        assert reason in str(exc), exc
    else:
        raise AssertionError(f'accepted bad image: {reason}')


with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    exe = folder/"test.exe"
    image = bytearray(512)
    image[:2] = b'MZ'
    struct.pack_into('<I', image, 60, 64)
    struct.pack_into('<4sHH', image, 64, b'PE\0\0', 0x14c, 1)
    struct.pack_into('<H', image, 84, 224)
    struct.pack_into('<H', image, 88, 0x10b)
    image[312:317] = b'.bind'
    expect_invalid(exe, image[:100], 'section table')
    expect_invalid(exe, image, '.bind')
    image[312:317] = b'.text'
    expect_invalid(exe, image, 'register_papyrus')
    struct.pack_into('<II', image, 328, 64, 500)
    expect_invalid(exe, image, 'truncated PE section')
    struct.pack_into('<H', image, 68, 0x8664)
    expect_invalid(exe, image, '32-bit x86')
    assert build_ios.skse_hooks._va_offset([(10, 5, 50)], 10, 5) == 50
    assert build_ios.skse_hooks._va_offset([(10, 5, 50)], 11, 5) is None
    exe.write_bytes(b"synthetic truncated input")
    generated = folder/"translate-123456789abc"/"generated"
    generated.mkdir(parents=True)
    (generated/"table.c").write_bytes(b"/* fixture */")
    (generated/"stubs.c").touch()
    (generated/"tu_01.c").write_bytes(b"/* no hook sites */")
    result = subprocess.run(["bash", "scripts/build-ios.sh", "--check-only"],
        env=dict(os.environ, SKYRIM_EXE=str(exe), SKYRIM_GENERATED=str(generated),
                 SKYRIM_DEPS=str(folder)), cwd=root, text=True, capture_output=True)
    assert result.returncode == 2, result
    assert "Traceback" not in result.stderr, result.stderr
    for message in ["SKSE hooks", "stubs.c", "different executable", "SKSE sites", "Ogg/Vorbis"]:
        assert message in result.stderr, result.stderr
    (generated/"stubs.c").write_bytes(b"/* fixture */")
    args = SimpleNamespace(exe=exe, generated=generated, check_only=True,
                           codec_prefix=folder, catalyst=False)
    with patch.object(build_ios.skse_hooks, "verify_exe"), \
         patch.object(build_ios.skse_hooks, "instrument", return_value=(b"", build_ios.skse_hooks.REQUIRED_HOOKS)), \
         patch.object(build_ios, "validate_codecs", return_value=folder):
        assert len(build_ios.check_game_inputs(args)[0]) == 1
        dest = folder/("translate-" + build_ios.digest(exe)[:12])
        generated.parent.rename(dest)
        args.generated = dest/"generated"
        assert build_ios.check_game_inputs(args) == ([], folder)
        with patch.dict(os.environ, {'HOME': work, 'SKYRIM_GENERATED': ''}):
            assert build_ios.generated_directory(exe, None) == folder/'Library/Caches/skyrim-macos'/dest.name/'generated'
            os.environ['SKYRIM_GENERATED'] = str(args.generated)
            assert build_ios.generated_directory(exe, None) == args.generated
            assert build_ios.generated_directory(exe, folder) == folder
    print("PASS: aggregated input errors and digest-specific cache selection")
