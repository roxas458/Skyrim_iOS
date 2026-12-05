import importlib.util
import pathlib
import plistlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("selector", pathlib.Path(__file__).parents[1] / "tools/select_moltenvk.py")
selector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selector)

class SliceTest(unittest.TestCase):
    def test_select_and_reject_wrong_platform(self):
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d)
            xc = root / "static/MoltenVK.xcframework"
            xc.mkdir(parents=True)
            inc = root / "include/vulkan"
            inc.mkdir(parents=True)
            (inc / "vulkan.h").touch()
            entries = []
            for ident, variant in (("ios-arm64", None), ("ios-arm64-simulator", "simulator")):
                entry = dict(LibraryIdentifier=ident, LibraryPath="MoltenVK.framework",
                             SupportedPlatform="ios", SupportedArchitectures=["arm64"])
                if variant: entry["SupportedPlatformVariant"] = variant
                entries.append(entry)
                folder = xc / ident / "MoltenVK.framework"
                folder.mkdir(parents=True)
                (folder / "MoltenVK").touch()
            with (xc / "Info.plist").open("wb") as f:
                plistlib.dump({"AvailableLibraries": entries}, f)
            self.assertIn("/ios-arm64/", selector.select(root, "iphoneos")[0])
            self.assertIn("/ios-arm64-simulator/", selector.select(root, "iphonesimulator")[0])
            with (xc / "Info.plist").open("wb") as f:
                plistlib.dump({"AvailableLibraries": entries[:1]}, f)
            with self.assertRaises(ValueError):
                selector.select(root, "iphonesimulator")

if __name__ == "__main__":
    unittest.main()
