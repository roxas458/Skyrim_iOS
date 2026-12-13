"""Case-sensitive fixture. Use a dedicated APFS image on macOS and a temporary directory on Linux."""
import sys
from pathlib import Path
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]
def run(*args):subprocess.run([str(a) for a in args],check=True)
with tempfile.TemporaryDirectory(prefix='fnv-file-test-') as temp:
    base=Path(temp);image=base/'case.sparseimage';mount=base/'volume';mount.mkdir()
    apple = sys.platform == 'darwin'
    if apple:
        run('hdiutil','create','-size','128m','-type','SPARSE','-fs','Case-sensitive APFS','-volname','FNVCaseFixture',image)
    attached=False
    try:
        if apple:
            run('hdiutil','attach',image,'-mountpoint',mount,'-nobrowse');attached=True
        fixture=mount/'fixture';(fixture/'Data').mkdir(parents=True)
        (fixture/'Data/Skyrim - Misc.bsa').write_bytes(b'marker')
        ini=fixture/'UserDocuments/My Games/Skyrim/SKYRIM.INI';ini.parent.mkdir(parents=True)
        ini.write_text('[Archive]\nsResourceArchiveList=example.bsa\n')
        assert not (fixture/'data').exists(),'Test fixture must actually distinguish path case'
        binary=base/'file-shims-test'
        compiler = ['xcrun','clang'] if apple else ['cc','-D_GNU_SOURCE','-pthread','-include',ROOT/'tests/linux_time.h']
        run(*compiler,'-O1','-I',ROOT/'upstream/recomp/host','-I',ROOT/'upstream/recomp',
            ROOT/'tests/file_shims_case_test.c',ROOT/'upstream/recomp/host/shims_files.c','-o',binary)
        run(binary,fixture)
        assert not list(fixture.rglob('.fnv-write-*')), 'Failed write left a staged file'
    finally:
        if attached:run('hdiutil','detach',mount)
