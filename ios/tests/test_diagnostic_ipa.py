import pathlib
import plistlib
import stat
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import diagnostic_ipa as d


class PackagingTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root=pathlib.Path(self.temp.name)
        self.payload=self.root/"Payload"
        self.app=self.payload/"SkyrimIOS.app"
        self.app.mkdir(parents=True)
        self.out=self.root/"test.ipa"
        self.exe=self.app/"SkyrimIOS"
        self.exe.write_bytes(b"synthetic executable")
        self.exe.chmod(0o755)
        self.plist( d.IDENTIFIER )

    def plist(self,identifier):
        (self.app/"Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier":identifier,"CFBundleExecutable":"SkyrimIOS"}))

    @unittest.skipIf(sys.platform=="win32","POSIX executable bits required")
    def test_public_bundle_archive(self):
        d.pack(self.payload,self.out)
        with zipfile.ZipFile(self.out) as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual(set(archive.namelist()),{d.ROOT+"Info.plist",d.ROOT+"SkyrimIOS"})
            self.assertTrue(archive.getinfo(d.ROOT+"SkyrimIOS").external_attr>>16&stat.S_IXUSR)

    @unittest.skipIf(sys.platform=="win32","POSIX executable bits required")
    def test_graphics_bundle_separate(self):
        new=self.payload/"SkyrimIOSIntegration.app"
        self.app.rename(new)
        (new/"SkyrimIOS").rename(new/"SkyrimIOSIntegration")
        (new/"Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier":"org.skyrimport.ios.integration",
            "CFBundleExecutable":"SkyrimIOSIntegration"}))
        with self.assertRaises(ValueError):
            d.pack(self.payload,self.out)
        d.pack(self.payload,self.out,graphics=True)
        with zipfile.ZipFile(self.out) as archive:
            self.assertEqual(set(archive.namelist()),{
                "Payload/SkyrimIOSIntegration.app/Info.plist",
                "Payload/SkyrimIOSIntegration.app/SkyrimIOSIntegration"})
            self.assertIsNone(archive.testzip())

    def test_wrong_bundle(self):
        self.plist("org.skyrimport.ios")
        with self.assertRaises(ValueError):
            d.pack(self.payload,self.out)
        self.assertFalse(self.out.exists())

    def test_private_content(self):
        for name in ("TESV.exe","asset.bsa","inputs.json","embedded.mobileprovision","module.c"):
            path=self.app/name
            path.touch()
            with self.assertRaises(ValueError):
                d.pack(self.payload,self.out)
            path.unlink()
        for name in ("Game","Data","gen","_CodeSignature"):
            path=self.app/name
            path.mkdir()
            with self.assertRaises(ValueError):
                d.pack(self.payload,self.out)
            path.rmdir()
        self.assertFalse(self.out.exists())

    @unittest.skipIf(sys.platform=="win32","POSIX executable bits required")
    def test_existing_archive_preserved(self):
        self.out.write_bytes(b"existing")
        with self.assertRaises(FileExistsError):
            d.pack(self.payload,self.out)
        self.assertEqual(self.out.read_bytes(),b"existing")

    @unittest.skipIf(sys.platform=="win32","symlink test requires privileges")
    def test_link_rejected(self):
        (self.app/"link").symlink_to(self.exe)
        with self.assertRaises(ValueError):
            d.pack(self.payload,self.out)


if __name__=="__main__":
    unittest.main()
