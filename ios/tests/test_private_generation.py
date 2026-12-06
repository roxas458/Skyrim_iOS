"""Independent tiny fixtures only; never accesses installed games."""
import json
import pathlib
import sys
import tempfile
import unittest

from test_generation_smoke import test_pe
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import private_generation as pg
import game_manifest as gm


class GenerationTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=pathlib.Path(tmp.name)
        self.game=self.root/"game"
        self.game.mkdir()
        for index,name in enumerate(("TESV.exe",)+gm.DLLS):
            (self.game/name).write_bytes(test_pe(index))
        data=self.game/"Data"; data.mkdir()
        (data/"Skyrim.esm").write_bytes(b"TES4")
        for name in ("Misc","Meshes","Textures"):
            (data/f"Skyrim - {name}.bsa").write_bytes(b"BSA\0")
        profile=gm.compatibility_profile(gm.selected(self.game))
        self.review=self.root/"review.json"
        # This review is only for the independently authored synthetic fixture.
        self.review.write_text(json.dumps({
            "schema":1,"status":"reviewed_compatible",
            "profile_id":profile["profile_id"],
            "module_sha256":{role:value["sha256"] for role,value in profile["modules"].items()}
        }),encoding="utf-8")
        self.out=self.root/"private-output"

    def test_real_generator_on_synthetic_inputs(self):
        pg.generate(self.game,self.review,self.out,timeout=120)
        report=json.loads((self.out/"generation-result.json").read_text())
        self.assertEqual(report["status"],"translated_not_runtime_validated")
        self.assertEqual(set(report["modules"]),set(gm.MODULES))
        self.assertTrue(all(v["lifted"]==1 for v in report["modules"].values()))
        gm.verify_snapshot(self.game,self.out/"gen",self.out/"inputs.json")
        with self.assertRaises(FileExistsError):
            pg.generate(self.game,self.review,self.out)

    def test_changed_input_rejected(self):
        p=self.game/"TESV.exe"
        p.write_bytes(p.read_bytes()+b"changed")
        with self.assertRaises(ValueError):
            pg.generate(self.game,self.review,self.out)
        self.assertFalse(self.out.exists())

    def test_unreviewed_input_rejected(self):
        self.review.write_text("{}",encoding="utf-8")
        with self.assertRaises(ValueError):
            pg.generate(self.game,self.review,self.out)
        self.assertFalse(self.out.exists())

    def test_output_inside_game_rejected(self):
        with self.assertRaises(ValueError):
            pg.generate(self.game,self.review,self.game/"gen")

    def test_missing_data_rejected(self):
        (self.game/"Data"/"Skyrim.esm").unlink()
        with self.assertRaises((ValueError,OSError)):
            pg.generate(self.game,self.review,self.out)


if __name__=="__main__":
    unittest.main()
