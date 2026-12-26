import copy
import unittest

from run_browser_c40_offline_proof import REQUIRED_SCENARIOS, verify_report


def _valid_report():
    return {
        "version": 1,
        "scope": "Real Chromium C40 offline local workspace proof",
        "sourceHead": "a" * 40,
        "outcome": "passed",
        "chromeVersion": "Google Chrome 158.0.0.0",
        "apiRequestCount": 0,
        "assetsServedLocally": True,
        "entryReadyViewports": ["desktop", "narrow"],
        "sameTabHardReloadVerified": True,
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "appBackupEnabled": False,
        "appVaultUiEnabled": False,
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
    }


class BrowserC40OfflineProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(verify_report(_valid_report(), expected_source_head="a" * 40))

    def test_wrong_or_missing_source_head_rejected(self):
        report = _valid_report()
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="b" * 40)
        report["sourceHead"] = None
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="a" * 40)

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

    def test_nonzero_api_calls_rejected(self):
        report = _valid_report()
        report["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_forbidden_keys_and_cloud_enabled_rejected(self):
        for key in ("title", "body", "items", "owner", "payload"):
            report = copy.deepcopy(_valid_report())
            report["leak"] = {key: "synthetic"}
            with self.assertRaises(ValueError):
                verify_report(report)
        report = _valid_report()
        report["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            verify_report(report)


if __name__ == "__main__":
    unittest.main()
