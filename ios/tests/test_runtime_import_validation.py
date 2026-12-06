import pathlib
import struct
import sys
import tempfile
import unittest
from pe_fixture import synthetic_pe

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import runtime_import_validation as v
from pe_compat import PE32


class ValidationTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path=pathlib.Path(tmp.name)/"fixture"

    def test_registry(self):
        self.path.write_text("# ios-runtime-registry-v1\nKERNEL32\tSleep\tfunction\nkernel32\tSleep\tfunction\n# complete\n")
        self.assertEqual(v.registry(self.path),{("kernel32.dll","Sleep")})

    def test_incomplete(self):
        self.path.write_text("# ios-runtime-registry-v1\nkernel32\tSleep\tfunction\n")
        with self.assertRaises(ValueError):
            v.registry(self.path)

    def test_auth_registry_rejected(self):
        self.path.write_text("# ios-runtime-registry-v1\nsteam_api\tExample\tfunction\n# complete\n")
        with self.assertRaises(ValueError):
            v.registry(self.path)

    def export_fixture(self):
        b=bytearray(synthetic_pe(dll=True,version=None))
        struct.pack_into("<II",b,0x98+96,0x1100,0x100)
        struct.pack_into("<IIHHIIIIIII",b,0x300,0,0,0,0,0,1,2,1,0x1140,0x1150,0x1160)
        struct.pack_into("<II",b,0x340,0x1000,0x1180)
        struct.pack_into("<I",b,0x350,0x1170)
        struct.pack_into("<H",b,0x360,0)
        b[0x370:0x374]=b"Foo\0"
        b[0x380:0x38a]=b"other.Foo\0"
        return b

    def test_exports(self):
        self.path.write_bytes(self.export_fixture())
        self.assertEqual(v.exports(PE32(self.path)),{
            "#1":"export_metadata_present","#2":"forwarder_unresolved","Foo":"export_metadata_present"})

    def test_invalid_export_ordinal(self):
        b=self.export_fixture()
        struct.pack_into("<H",b,0x360,10)
        self.path.write_bytes(b)
        with self.assertRaises(ValueError):
            v.exports(PE32(self.path))

    def test_classification(self):
        result=v.classify([("steam_api.dll","Example"),("fixture.dll","Foo"),
            ("local.dll","Bar"),("local.dll","Missing"),("unknown.dll","Baz")],
            {("fixture.dll","Foo")},{"local.dll":{"Bar":"export_metadata_present"}})
        self.assertEqual(result["counts"],{"authentication_unvalidated":1,
            "registered_resolution_observed":1,"export_metadata_present":1,
            "local_export_missing":1,"not_in_observed_registry":1})


if __name__=="__main__":
    unittest.main()
