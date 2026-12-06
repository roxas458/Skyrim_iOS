import pathlib
import struct
import sys
import tempfile
import unittest
from pe_fixture import synthetic_pe

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import engine_import_compat as e
from pe_compat import PE32


class ImportTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path=pathlib.Path(tmp.name)/"test.exe"

    def pe(self,b):
        self.path.write_bytes(b)
        return PE32(self.path)

    def test_ordinary_names_and_ordinals(self):
        b=bytearray(synthetic_pe())
        struct.pack_into("<III",b,0x270,0x1090,0x80000007,0)
        b[0x290:0x29b]=b"\0\0TestName\0"
        self.assertEqual(e.import_entries(self.pe(b)),[("kernel32.dll","TestName"),("kernel32.dll","#7")])

    def delay_fixture(self):
        b=bytearray(synthetic_pe(version=None))
        struct.pack_into("<II",b,0x98+96+13*8,0x1100,64)
        struct.pack_into("<8I",b,0x300,1,0x1140,0,0x1180,0x1160,0,0,0)
        b[0x340:0x34c]=b"fixture.dll\0"
        struct.pack_into("<II",b,0x360,0x11a0,0)
        b[0x3a0:0x3a6]=b"\0\0Foo\0"
        return b

    def test_delay_rva(self):
        self.assertEqual(e.import_entries(self.pe(self.delay_fixture()),True),[("fixture.dll","Foo")])

    def test_delay_invalid_pointer(self):
        b=self.delay_fixture()
        struct.pack_into("<I",b,0x360,0x70000000)
        with self.assertRaises(ValueError):
            e.import_entries(self.pe(b),True)

    def test_delay_va(self):
        b=self.delay_fixture()
        struct.pack_into("<8I",b,0x300,0,0x401140,0,0x401180,0x401160,0,0,0)
        struct.pack_into("<I",b,0x360,0x4011a0)
        self.assertEqual(e.import_entries(self.pe(b),True),[("fixture.dll","Foo")])

    def test_tls_metadata(self):
        b=bytearray(synthetic_pe(version=None))
        struct.pack_into("<II",b,0x98+96+9*8,0x1100,24)
        struct.pack_into("<I",b,0x30c,0x401200)
        self.assertEqual(e.tls_metadata(self.pe(b)),{"present":True,"callback_table_present":True})

    def test_registry_real_source_candidates(self):
        pairs=e.source_candidates(e.RUNTIME)
        for pair in (("kernel32.dll","Sleep"),("user32.dll","GetDC"),
                     ("gdi32.dll","GetPixel"),("msvcrt.dll","malloc"),
                     ("wsock32.dll","#1"),("msvcrt.dll","_iob")):
            self.assertIn(pair,pairs)

    def test_auth_never_counted_as_supported(self):
        entries=[("steam_api.dll","Example"),("fixture.dll","Foo"),("local.dll","Bar"),("unknown.dll","Baz")]
        r=e.classify(entries,{("steam_api.dll","Example"),("fixture.dll","Foo")},{"local.dll"})
        self.assertEqual(r["counts"],{"authentication_unvalidated":1,"source_candidate_not_tested":1,
                                       "local_export_not_verified":1,"no_source_match":1})
        self.assertEqual(r["unmatched_non_authentication"],[{"dll":"unknown.dll","symbol":"Baz"}])


if __name__=="__main__":
    unittest.main()
