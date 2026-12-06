import pathlib
import plistlib
import struct
import sys
import tempfile
import unittest
import zipfile

from create_native_fixture import create
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import private_ipa as ipa


def macho(platform=2):
    # Synthetic Mach-O header only, not a runnable application.
    return struct.pack("<8I6I",0xfeedfacf,0x0100000c,0,2,1,24,0,0,
                       0x32,24,platform,0xf0000,0x120000,0)


class Tests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=pathlib.Path(tmp.name)
        create(self.root)
        self.game=self.root/"game"
        self.app=self.root/ipa.APP_NAME
        self.app.mkdir()
        (self.app/ipa.EXE).write_bytes(macho())
        info={"CFBundleIdentifier":ipa.BUNDLE_ID,"CFBundleExecutable":ipa.EXE,
              "CFBundleShortVersionString":ipa.VERSION,"CFBundleVersion":ipa.BUILD,
              "CFBundlePackageType":"APPL"}
        (self.app/"Info.plist").write_bytes(plistlib.dumps(info))
        self.rec=self.root/"receipt.json"
        self.out=self.root/"SkyrimIOS.ipa"
        ipa.receipt(self.app,self.game,self.root/"gen",self.root/"inputs.json",self.rec)

    def pack(self):
        return ipa.pack(self.app,self.game,self.rec,self.out)

    def test_package(self):
        (self.game/"VERYHIGH.INI").write_text("fixture")
        (self.game/"Data"/"Update.esm").write_bytes(b"TES4")
        self.pack()
        with zipfile.ZipFile(self.out) as z:
            self.assertIsNone(z.testzip())
            self.assertEqual(z.read(ipa.PREFIX+"Game/Data/Update.esm"),b"TES4")
            self.assertEqual(z.read(ipa.PREFIX+"Game/VeryHigh.ini"),b"fixture")
            self.assertEqual(z.getinfo(ipa.PREFIX+ipa.EXE).external_attr>>16 & 0o777,0o755)
            self.assertNotIn(ipa.PREFIX+"receipt.json",z.namelist())
        with self.assertRaises(ValueError):
            self.pack()

    def test_simulator_rejected(self):
        (self.app/ipa.EXE).write_bytes(macho(7))
        with self.assertRaises(ValueError):
            self.pack()

    def test_diagnostic_rejected(self):
        p=self.app/"Info.plist"
        info=plistlib.loads(p.read_bytes())
        info["CFBundleIdentifier"]="org.skyrimport.ios.nativefixture"
        p.write_bytes(plistlib.dumps(info))
        with self.assertRaises(ValueError):
            self.pack()

    def test_changed_binary(self):
        p=self.app/ipa.EXE
        p.write_bytes(p.read_bytes()+b"changed")
        with self.assertRaises(ValueError):
            self.pack()

    def test_changed_module(self):
        p=self.game/"TESV.exe"
        p.write_bytes(p.read_bytes()+b"changed")
        with self.assertRaises(ValueError):
            self.pack()

    def test_missing_data(self):
        (self.game/"Data"/"Skyrim.esm").unlink()
        with self.assertRaises((ValueError,OSError)):
            self.pack()

    def test_signed_bundle_rejected(self):
        (self.app/"_CodeSignature").mkdir()
        with self.assertRaises(ValueError):
            self.pack()

    def test_alternate_executable_rejected(self):
        (self.game/"TESV_unpacked.exe").write_bytes(b"synthetic")
        with self.assertRaises(ValueError):
            self.pack()

    def test_invalid_archive_path(self):
        # A trailing dot is normalized by Windows, so reject it where supported.
        if sys.platform=="win32":
            return
        (self.game/"Data"/"bad.").write_bytes(b"x")
        with self.assertRaises(ValueError):
            self.pack()


if __name__=="__main__":
    unittest.main()
