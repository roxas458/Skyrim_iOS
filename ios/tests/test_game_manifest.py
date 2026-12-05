import pathlib
import sys
import tempfile
import unittest
import struct
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import game_manifest as gm
class ManifestTest(unittest.TestCase):
    def test_synthetic_modules(self):
        with tempfile.TemporaryDirectory() as d:
            root=pathlib.Path(d);gen=root/"gen";gen.mkdir()
            for mod in gm.MODULES:
                (gen/f"{mod}_table.c").touch()
                (gen/f"funcs_{mod}.h").touch()
                (gen/f"{mod}_00.c").touch()
            pe=bytearray(128);pe[:2]=b"MZ";struct.pack_into("<I",pe,60,64)
            pe[64:68]=b"PE\0\0";pe[68:70]=b"L\x01";pe[88:90]=b"\x0b\x01"
            for name in ("TESV.exe",)+gm.DLLS: (root/name).write_bytes(pe)
            out=root/"manifest.h";gm.make_header(root,gen,out)
            self.assertEqual(out.read_text().count(gm.digest(root/"TESV.exe")),4)
            (root/"TESV.exe").write_bytes(b"bad")
            with self.assertRaises(ValueError): gm.make_header(root,gen,out)
            (gen/"exe_table.c").unlink()
            with self.assertRaises(ValueError): gm.check_generated(gen)
if __name__=="__main__": unittest.main()
