"""Portable checks for consistent iOS package branding."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from app_identity import app_identity, validate_build_number

class IdentityTests(unittest.TestCase):
    def test_game(self):
        self.assertEqual(app_identity("game"), {
            "name": "Skyrim_iOS", "bundle_id": "dev.fnvshim.game",
            "version": "0.4.0.1", "bundle_version": "0.4.0",
        })

    def test_probe(self):
        self.assertEqual(app_identity("probe")["name"], "FNVShimProbe")
        self.assertEqual(app_identity("probe")["bundle_id"], "dev.fnvshim.probe")

    def test_unknown_target(self):
        with self.assertRaises(ValueError):
            app_identity("invalid")

    def test_build_numbers(self):
        for value in ("1", "42", "2147483647"):
            self.assertEqual(validate_build_number(value), value)
        for value in ("", "0", "01", "-1", "1.2", "2147483648", "１２", None):
            with self.subTest(value=value), self.assertRaises(ValueError):
                validate_build_number(value)

if __name__ == "__main__":
    unittest.main()
