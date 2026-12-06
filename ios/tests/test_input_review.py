import json
import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch

from pe_fixture import synthetic_pe
sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import game_manifest as gm
import input_review as ir


class ReviewTests(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=pathlib.Path(tmp.name)
        for name in ("TESV.exe",)+gm.DLLS:
            (self.root/name).write_bytes(synthetic_pe(dll=name!="TESV.exe"))
        data=self.root/"Data"; data.mkdir()
        (data/"Skyrim.esm").write_bytes(b"TES4")
        for name in ("Misc","Meshes","Textures"):
            (data/f"Skyrim - {name}.bsa").write_bytes(b"BSA\0")

    def test_format_not_approval(self):
        before={p:gm.digest(p) for p in self.root.rglob("*") if p.is_file()}
        report=ir.review(self.root)
        self.assertEqual(report["format_and_asset_preflight"],"passed")
        self.assertEqual(report["checks"]["upstream_reference_prefix"],"different")
        self.assertFalse(report["generation_approval"])
        self.assertEqual(report["status"],"not_approved")
        self.assertEqual(report["runtime_compatibility"],"unverified")
        self.assertEqual(before,{p:gm.digest(p) for p in self.root.rglob("*") if p.is_file()})

    def test_reference_prefix_not_approval(self):
        with patch.object(ir,"sha1_prefix",return_value=ir.REFERENCE_SHA1_PREFIX):
            report=ir.review(self.root)
        self.assertEqual(report["checks"]["upstream_reference_prefix"],"match_not_identity_proof")
        self.assertFalse(report["generation_approval"])

    def test_wrong_version(self):
        (self.root/"TESV.exe").write_bytes(synthetic_pe(version=(1,9,31,0)))
        self.assertEqual(ir.review(self.root)["format_and_asset_preflight"],"failed")

    def test_missing_dll(self):
        (self.root/gm.DLLS[0]).unlink()
        report=ir.review(self.root)
        self.assertEqual(report["checks"]["required_modules"][gm.DLLS[0]],"missing_or_linked")
        self.assertFalse(report["generation_approval"])

    def test_missing_asset(self):
        (self.root/"Data"/"Skyrim.esm").unlink()
        self.assertEqual(ir.review(self.root)["checks"]["core_asset_headers"],"failed")

    def test_alternate_name(self):
        (self.root/"TESV_unpacked.exe").write_bytes(b"synthetic")
        report=ir.review(self.root)
        self.assertFalse(report["checks"]["canonical_names"])
        self.assertEqual(report["format_and_asset_preflight"],"failed")

    def test_report_not_generation_record(self):
        report=ir.review(self.root)
        self.assertNotEqual(report["status"],"reviewed_compatible")
        self.assertNotIn("module_sha256",report)
        self.assertNotIn("profile_id",report)
        json.dumps(report)


if __name__=="__main__":
    unittest.main()
