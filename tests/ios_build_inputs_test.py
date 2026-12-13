"""Check the local build gate offline. No game files or Xcode required."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/"tools"))
import build_ios

with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    exe = folder/"test.exe"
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
