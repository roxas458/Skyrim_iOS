import pathlib
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import private_environment as env


def fake(*args):
    if args[0]=="cmake":
        return "cmake version 3.30.0"
    if args[0]=="git":
        return "git version 2.45.0"
    if args[0]=="xcodebuild":
        return "Xcode 16.4"
    if args[0]=="xcrun":
        return "/mock/sdk-or-tool"
    return None


class Tests(unittest.TestCase):
    def test_windows_never_has_xcode(self):
        def run(*args):
            self.assertNotIn(args[0],("xcrun","xcodebuild"))
            return fake(*args)
        r=env.inspect(system="Windows",run=run)
        self.assertFalse(r["toolchain_ready"])
        self.assertFalse(r["generation_approval"])

    def test_mac_tools_are_not_game_approval(self):
        r=env.inspect(system="Darwin",run=fake)
        self.assertTrue(r["toolchain_ready"])
        self.assertFalse(r["environment_ready"])
        self.assertEqual(r["game_build"],"not_performed")

    def test_missing_and_old_tools(self):
        def run(*args):
            return "cmake version 3.21.9" if args[0]=="cmake" else None
        r=env.inspect(system="Darwin",run=run)
        self.assertFalse(r["toolchain_ready"])
        self.assertFalse(r["checks"]["cmake_3_22_or_newer"])

    def test_device_slice_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            package=pathlib.Path(tmp)
            xc=package/"static"/"MoltenVK.xcframework"
            binary=xc/"ios-arm64"/"libMoltenVK.a"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"synthetic layout only")
            header=package/"include"/"vulkan"/"vulkan.h"
            header.parent.mkdir(parents=True)
            header.touch()
            with (xc/"Info.plist").open("wb") as stream:
                plistlib.dump({"AvailableLibraries":[{
                    "LibraryIdentifier":"ios-arm64","LibraryPath":"libMoltenVK.a",
                    "SupportedPlatform":"ios","SupportedArchitectures":["arm64"]
                }]},stream)
            r=env.inspect(system="Darwin",package=package,run=fake)
            self.assertTrue(r["environment_ready"])
            self.assertFalse(r["generation_approval"])
            self.assertFalse(env.inspect(system="Darwin",sdk="iphonesimulator",package=package,run=fake)["environment_ready"])
            binary.unlink()
            self.assertFalse(env.inspect(system="Darwin",package=package,run=fake)["environment_ready"])


if __name__=="__main__":
    unittest.main()
