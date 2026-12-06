import pathlib
import struct
import sys
import tempfile
import unittest
from pe_fixture import synthetic_pe

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import engine_dependencies as ed
from pe_compat import PE32


class DependenciesTest(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path=pathlib.Path(tmp.name)/"test.exe"

    def test_name_and_ordinal(self):
        data=bytearray(synthetic_pe())
        struct.pack_into("<III",data,0x270,0x1090,0x80000007,0)
        data[0x290:0x29b]=b"\0\0TestName\0"
        self.path.write_bytes(data)
        self.assertEqual(ed.dependencies(PE32(self.path)),{"kernel32.dll":2})

    def test_invalid_name_pointer(self):
        data=bytearray(synthetic_pe())
        struct.pack_into("<I",data,0x270,0x7fffffff)
        self.path.write_bytes(data)
        with self.assertRaises(ValueError):
            ed.dependencies(PE32(self.path))

    def test_empty_lookup(self):
        self.path.write_bytes(synthetic_pe())
        self.assertEqual(ed.dependencies(PE32(self.path)),{"kernel32.dll":0})


if __name__=="__main__":
    unittest.main()
