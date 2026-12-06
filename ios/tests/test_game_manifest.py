import pathlib
import sys
import tempfile
import unittest
import struct
from pe_fixture import synthetic_pe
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
            for name in ("TESV.exe",)+gm.DLLS:
                (root/name).write_bytes(synthetic_pe(dll=name!="TESV.exe"))
            out=root/"manifest.h";gm.make_header(root,gen,out)
            self.assertEqual(out.read_text().count(gm.digest(root/"TESV.exe")),1)
            self.assertEqual(len(gm.compatibility_profile(gm.selected(root))["modules"]),4)
            (root/"TESV.exe").write_bytes(b"bad")
            with self.assertRaises(ValueError): gm.make_header(root,gen,out)
            (gen/"exe_table.c").unlink()
            with self.assertRaises(ValueError): gm.check_generated(gen)
    def test_versions_languages_and_imports(self):
        with tempfile.TemporaryDirectory() as d:
            root=pathlib.Path(d)
            for name in gm.DLLS:
                (root/name).write_bytes(synthetic_pe(dll=True,version=None))
            exe=root/"TESV.exe"
            exe.write_bytes(synthetic_pe(lang=1033))
            a=gm.compatibility_profile(gm.selected(root))
            self.assertEqual(a["modules"]["exe"]["imports"],["kernel32.dll"])
            self.assertEqual(a["modules"]["exe"]["versions"][0]["language_id"],1033)
            exe.write_bytes(synthetic_pe(lang=1049))
            b=gm.compatibility_profile(gm.selected(root))
            self.assertNotEqual(a["profile_id"],b["profile_id"])
            self.assertEqual(b["modules"]["exe"]["versions"][0]["language_id"],1049)
            for version in (None,(1,9,31,0)):
                exe.write_bytes(synthetic_pe(version=version))
                with self.assertRaises(ValueError):
                    gm.compatibility_profile(gm.selected(root))

    def test_malformed_pe(self):
        with tempfile.TemporaryDirectory() as d:
            p=pathlib.Path(d)/"test.exe"
            for off, fmt, value in ((0x84,"<H",0x8664),
                                    (0x98,"<H",0x20b),
                                    (0x98+60,"<I",0x100),
                                    (0x98+224+20,"<I",0xffffff00),
                                    (0x98+104,"<I",0xffffff00),
                                    (0x314,"<I",0xffffffff)):
                data=bytearray(synthetic_pe())
                struct.pack_into(fmt,data,off,value)
                p.write_bytes(data)
                with self.assertRaises(ValueError):
                    gm.validate_pe(p)
            p.write_bytes(synthetic_pe()[:300])
            with self.assertRaises(ValueError):
                gm.validate_pe(p)

if __name__=="__main__": unittest.main()
