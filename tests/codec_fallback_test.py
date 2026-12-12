"""Offline checks for pinned release recovery without GitHub CLI credentials."""
import hashlib
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch
import zipfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "tools"))
import fetch_codecs as codecs

with tempfile.TemporaryDirectory() as work:
    folder = Path(work)
    output = folder / 'output'
    fixture = folder / 'fixture.zip'
    with zipfile.ZipFile(fixture, "w") as archive:
        archive.writestr("lib/example.a", b"test archive")
    payload = fixture.read_bytes()

    def download(cmd, check):
        assert cmd[0] == 'curl' and check
        assert cmd[-1] == ('https://github.com/arjuk95-dot/FNV-iOS-Shim/releases/download/'
                           'fnv-public-codecs-41685697032/FNV-public-codecs-ios.zip')
        Path(cmd[cmd.index("--output") + 1]).write_bytes(payload)

    def verify(path, platform):
        assert platform == 'ios' and (path/'lib/example.a').read_bytes() == b"test archive"
        return path

    with patch.object(codecs.shutil, "which", side_effect=lambda exe: "curl" if exe == "curl" else None), \
         patch.object(codecs.subprocess, "run", side_effect=download) as run, \
         patch.object(codecs, 'validate', side_effect=verify) as validate:
        for run_id, repo in [('111', codecs.PUBLIC_REPOSITORY), ('41685697032', 'owner/private')]:
            try:
                codecs.fetch(run_id, 'ios', output, repo)
                raise AssertionError('unexpected fallback')
            except RuntimeError:
                pass
        run.assert_not_called()
        try:
            codecs.fetch("41685697032", 'ios', output, codecs.PUBLIC_REPOSITORY)
            raise AssertionError('accepted incorrect digest')
        except ValueError as exc:
            assert 'SHA-256 mismatch' in str(exc)
        assert not output.exists()
        validate.assert_not_called()
        with patch.dict(codecs.PRESERVED_SHA, ios=hashlib.sha256(payload).hexdigest()):
            assert codecs.fetch("41685697032", 'ios', output, codecs.PUBLIC_REPOSITORY) == output
            assert codecs.fetch("41685697032", 'ios', output, codecs.PUBLIC_REPOSITORY) == output
            assert run.call_count == 2 and validate.call_count == 3
print('PASS: public codec recovery, SHA-256 rejection, cache reuse and repository isolation')
