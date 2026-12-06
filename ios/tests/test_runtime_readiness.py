import pathlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(pathlib.Path(__file__).parents[1]/"tools"))
import runtime_readiness as rr


class ReadinessTests(unittest.TestCase):
    def test_format_match_cannot_approve_generation(self):
        for prefix in ("different","match_not_identity_proof"):
            with patch.object(rr.ir,"review",return_value={
                "format_and_asset_preflight":"passed",
                "checks":{"upstream_reference_prefix":prefix,"external_import_counts":{"exe":12}}
            }):
                result=rr.summarize(pathlib.Path("."))
                self.assertFalse(result["generation_approval"])
                self.assertEqual(result["status"],"blocked_pending_independent_review")
                self.assertEqual(result["authentication"],"not_validated")
                self.assertEqual(result["import_resolution"],"not_tested_on_game")

    def test_missing_installation(self):
        with tempfile.TemporaryDirectory() as tmp:
            result=rr.summarize(pathlib.Path(tmp))
            self.assertEqual(result["format_and_asset_preflight"],"failed")
            self.assertFalse(result["generation_approval"])


if __name__=="__main__":
    unittest.main()
