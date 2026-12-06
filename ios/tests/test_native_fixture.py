import pathlib
import tempfile
import unittest
from create_native_fixture import create, gm


class NativeFixtureTests(unittest.TestCase):
    def test_four_module_source_set(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            create(root)
            record = gm.verify_snapshot(root/"game", root/"gen", root/"inputs.json")
            self.assertEqual(len(record["sources"]), 12)
            self.assertEqual(len(record["modules"]), 4)
            for role in gm.MODULES:
                self.assertIn(f"g_fn_table_{role}", (root/"gen"/f"{role}_table.c").read_text())
            create(root)
            gm.make_header(root/"game", root/"gen", root/"manifest.h", root/"inputs.json")
            self.assertEqual((root/"manifest.h").read_text().count('"'), 8)
            (root/"gen"/"exe_00.c").write_text("changed")
            with self.assertRaises(ValueError):
                gm.verify_snapshot(root/"game", root/"gen", root/"inputs.json")


if __name__ == "__main__":
    unittest.main()
