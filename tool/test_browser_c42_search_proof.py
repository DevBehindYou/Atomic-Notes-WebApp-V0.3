import copy
import unittest

from run_browser_c42_search_proof import REQUIRED_SCENARIOS, verify_report


def _valid_report():
    return {
        "version": 1,
        "scope": "Real Chromium C42 search and organization proof",
        "sourceHead": "a" * 40,
        "outcome": "passed",
        "chromeVersion": "Google Chrome 158.0.0.0",
        "corpusEditableNotes": 100,
        "corpusProtectedRows": 2,
        "corpusTombstones": 2,
        "observedSearchMs": 12.5,
        "apiRequestCount": 0,
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
    }


class BrowserC42SearchProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(verify_report(_valid_report(), expected_source_head="a" * 40))

    def test_missing_or_false_scenario_rejected(self):
        for name in REQUIRED_SCENARIOS:
            report = _valid_report()
            report["scenarios"][name] = False
            with self.assertRaises(ValueError):
                verify_report(report)
            report = _valid_report()
            del report["scenarios"][name]
            with self.assertRaises(ValueError):
                verify_report(report)

    def test_nonzero_api_calls_and_cloud_enabled_rejected(self):
        report = _valid_report()
        report["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_forbidden_keys_rejected(self):
        for key in ("title", "body", "items", "owner", "payload", "digest"):
            report = copy.deepcopy(_valid_report())
            report["leak"] = {key: "synthetic"}
            with self.assertRaises(ValueError):
                verify_report(report)


if __name__ == "__main__":
    unittest.main()
