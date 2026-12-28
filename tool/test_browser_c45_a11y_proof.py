import copy
import unittest

from run_browser_c45_a11y_proof import (
    BUILD_DART_DEFINE,
    REQUIRED_SCENARIOS,
    REQUIRED_VIEWPORTS,
    verify_report,
)


def _valid_report():
    return {
        "version": 1,
        "scope": "Real Chromium C45 accessibility and responsive local workspace proof",
        "sourceHead": "a" * 40,
        "buildReceipt": {
            "version": 1,
            "sourceCommit": "a" * 40,
            "sourceTree": "b" * 40,
            "bundleSha256": "c" * 64,
            "probeSha256": "d" * 64,
            "harnessSha256": "e" * 64,
            "dartDefine": BUILD_DART_DEFINE,
        },
        "outcome": "passed",
        "chromeVersion": "Google Chrome 158.0.0.0",
        "apiRequestCount": 0,
        "cloudEnabled": False,
        "viewportMatrix": [
            {
                "label": label,
                "width": width,
                "height": height,
                "deviceScaleFactor": dpr,
                "zoomProxy": is_proxy,
                "passed": True,
            }
            for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS
        ],
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
    }


class BrowserC45A11yProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(verify_report(_valid_report(), expected_source_head="a" * 40))

    def test_source_head_and_receipt_mismatch_rejected(self):
        report = _valid_report()
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="f" * 40)
        report["buildReceipt"]["sourceCommit"] = "f" * 40
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["buildReceipt"]["bundleSha256"] = "short"
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["buildReceipt"]["dartDefine"] = "WRONG=true"
        with self.assertRaises(ValueError):
            verify_report(report)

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

    def test_missing_failed_or_unlabeled_proxy_viewport_rejected(self):
        report = _valid_report()
        report["viewportMatrix"].pop()
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["passed"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][-1]["zoomProxy"] = False
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_nonzero_api_cloud_and_forbidden_keys_rejected(self):
        report = _valid_report()
        report["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            verify_report(report)
        for key in ("title", "body", "items", "owner", "payload", "base64"):
            report = copy.deepcopy(_valid_report())
            report["axSummary"] = {key: "synthetic"}
            with self.assertRaises(ValueError):
                verify_report(report)


if __name__ == "__main__":
    unittest.main()
