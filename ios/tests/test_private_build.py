import pathlib
import struct
import tempfile
import unittest
import sys
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import game_manifest as gm

class PrivateBuildTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root=pathlib.Path(self.temp.name)
        self.gen=self.root/"gen";self.gen.mkdir()
        for mod in gm.MODULES:
            for name in (f"{mod}_table.c",f"funcs_{mod}.h",f"{mod}_00.c"):
                (self.gen/name).write_text("/* synthetic test only */\n")
        pe=bytearray(128);pe[:2]=b"MZ";struct.pack_into("<I",pe,60,64)
        pe[64:68]=b"PE\0\0";pe[68:70]=b"L\x01";pe[88:90]=b"\x0b\x01"
        for name in ("TESV.exe",)+gm.DLLS:(self.root/name).write_bytes(pe)
        data=self.root/"Data";data.mkdir()
        (data/"Skyrim.esm").write_bytes(b"TES4")
        for name in ("Misc","Meshes","Textures"):(data/f"Skyrim - {name}.bsa").write_bytes(b"BSA\0")
        self.record=self.root/"private"/"inputs.json"
    def record_inputs(self):
        gm.record_snapshot(self.root,self.gen,self.record)
    def test_record_and_verify(self):
        self.record_inputs()
        gm.make_header(self.root,self.gen,self.root/"manifest.h",self.record)
        self.assertIn(gm.digest(self.root/"TESV.exe"),(self.root/"manifest.h").read_text())
        with self.assertRaises(ValueError):self.record_inputs()
    def test_changed_source(self):
        self.record_inputs()
        (self.gen/"exe_00.c").write_text("/* changed */")
        with self.assertRaises(ValueError):gm.verify_snapshot(self.root,self.gen,self.record)
    def test_added_source(self):
        self.record_inputs()
        (self.gen/"extra.c").touch()
        with self.assertRaises(ValueError):gm.verify_snapshot(self.root,self.gen,self.record)
    def test_changed_module(self):
        self.record_inputs()
        p=self.root/"TESV.exe";p.write_bytes(p.read_bytes()+b"changed")
        with self.assertRaises(ValueError):gm.verify_snapshot(self.root,self.gen,self.record)
    def test_missing_asset(self):
        (self.root/"Data"/"Skyrim.esm").unlink()
        with self.assertRaises(ValueError):self.record_inputs()
    def test_bad_archive(self):
        (self.root/"Data"/"Skyrim - Misc.bsa").write_bytes(b"bad")
        with self.assertRaises(ValueError):self.record_inputs()
    def test_no_record(self):
        with self.assertRaises(ValueError):gm.verify_snapshot(self.root,self.gen,self.record)
    def test_linked_source(self):
        p=self.gen/"exe_00.c";p.unlink();p.symlink_to(self.gen/"bink_00.c")
        with self.assertRaises(ValueError):self.record_inputs()
if __name__=="__main__":unittest.main()
