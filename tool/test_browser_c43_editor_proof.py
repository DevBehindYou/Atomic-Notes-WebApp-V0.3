"""Fail-closed parser controls for C43 mixed editor Chromium proof reports."""
import copy
import unittest

import run_browser_c43_editor_proof as proof


def _valid_report(source_head: str = "a" * 40) -> dict[str, object]:
    return {
        "version": 1,
        "scope": "Real Chromium C43 mixed editor and image workflow proof",
        "sourceHead": source_head,
        "outcome": "passed",
        "chromeVersion": "Google Chrome 158.0.0.0",
        "imageRawBytes": 1234,
        "imageSha256": "b" * 64,
        "observedInsertMs": 42.5,
        "observedSaveMs": 18.2,
        "observedReopenMs": 220.4,
        "apiRequestCount": 0,
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": {name: True for name in proof.REQUIRED_SCENARIOS},
    }


class TestBrowserC43EditorProof(unittest.TestCase):
    def test_accepts_valid_report(self):
        self.assertTrue(proof.verify_report(_valid_report(), expected_source_head="a" * 40))

    def test_rejects_wrong_version_or_outcome(self):
        bad_ver = _valid_report()
        bad_ver["version"] = 2
        with self.assertRaises(ValueError):
            proof.verify_report(bad_ver)

        bad_out = _valid_report()
        bad_out["outcome"] = "failed"
        with self.assertRaises(ValueError):
            proof.verify_report(bad_out)

    def test_rejects_source_head_mismatch(self):
        with self.assertRaises(ValueError):
            proof.verify_report(_valid_report("a" * 40), expected_source_head="b" * 40)

    def test_rejects_missing_or_false_scenario(self):
        for name in proof.REQUIRED_SCENARIOS:
            rep = copy.deepcopy(_valid_report())
            rep["scenarios"][name] = False  # type: ignore[index]
            with self.assertRaises(ValueError):
                proof.verify_report(rep)

    def test_rejects_nonzero_api_calls_or_cloud_enabled(self):
        api_rep = _valid_report()
        api_rep["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            proof.verify_report(api_rep)

        cloud_rep = _valid_report()
        cloud_rep["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            proof.verify_report(cloud_rep)

    def test_rejects_invalid_image_byte_count(self):
        for bad in (0, -1, 60001, True):
            rep = _valid_report()
            rep["imageRawBytes"] = bad
            with self.assertRaises(ValueError):
                proof.verify_report(rep)

    def test_rejects_forbidden_keys(self):
        for key in ("title", "body", "items", "owner", "payload", "image", "base64"):
            rep = _valid_report()
            rep[key] = "redacted"
            with self.assertRaises(ValueError):
                proof.verify_report(rep)


if __name__ == "__main__":
    unittest.main()
