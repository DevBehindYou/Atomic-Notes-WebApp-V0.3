import copy
import json
import unittest

from run_browser_vault_worker_proof import (
    REQUIRED_SCENARIOS,
    verify_report,
)


def _valid_report():
    return {
        "version": 1,
        "scope": "Real Chromium dedicated vault worker and lifecycle proof (C35)",
        "sourceHead": "a" * 40,
        "outcome": "passed",
        "chromeVersion": "Google Chrome 158.0.0.0",
        "worker": {
            "output": "vault_worker.js",
            "sha256": "b" * 64,
            "sizeBytes": 123456,
            "flags": ["-O2", "--no-source-maps"],
        },
        "metrics": {
            "unlockElapsedMs": 850,
            "heartbeatSamples": 40,
            "maxHeartbeatGapMs": 32,
            "cancelSettleMs": 12,
            "deterministicCancelDispatched": True,
            "distinctConcurrentSessionRefs": True,
            "peakActiveJobs": 1,
        },
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
        "mainThreadFallback": False,
        "persistentKeyCache": False,
        "cloudEnabled": False,
        "appEditingEnabled": False,
    }


class BrowserVaultWorkerProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(
            verify_report(
                _valid_report(),
                expected_source_head="a" * 40,
                forbidden_sentinels=("secret-word", "00000000-0000-4000-8000-000000c35001"),
            )
        )

    def test_after_revalidation_scenarios_are_required(self):
        for name in (
            "after_revalidation_stale_owner",
            "after_revalidation_stale_epoch",
            "after_revalidation_current_control",
        ):
            self.assertIn(name, REQUIRED_SCENARIOS)
            report = _valid_report()
            del report["scenarios"][name]
            with self.assertRaises(ValueError):
                verify_report(report)
            report = _valid_report()
            report["scenarios"][name] = False
            with self.assertRaises(ValueError):
                verify_report(report)

    def test_wrong_or_missing_source_head_rejected(self):
        report = _valid_report()
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="c" * 40)
        report["sourceHead"] = None
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="a" * 40)

    def test_missing_or_failed_scenario_rejected(self):
        for name in REQUIRED_SCENARIOS:
            report = _valid_report()
            report["scenarios"][name] = False
            with self.assertRaises(ValueError):
                verify_report(report)
            report = _valid_report()
            del report["scenarios"][name]
            with self.assertRaises(ValueError):
                verify_report(report)

    def test_failed_outcome_and_bad_version_rejected(self):
        report = _valid_report()
        report["outcome"] = "failed"
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["version"] = 2
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_invalid_metrics_and_peak_jobs_rejected(self):
        for field, bad_value in [
            ("unlockElapsedMs", 0),
            ("heartbeatSamples", 1),
            ("maxHeartbeatGapMs", -1),
            ("cancelSettleMs", True),
            ("deterministicCancelDispatched", False),
            ("distinctConcurrentSessionRefs", False),
            ("peakActiveJobs", 2),
        ]:
            report = _valid_report()
            report["metrics"][field] = bad_value
            with self.assertRaises(ValueError):
                verify_report(report)

    def test_invalid_worker_metadata_rejected(self):
        report = _valid_report()
        report["worker"]["sha256"] = "not-a-sha"
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["worker"]["sizeBytes"] = 0
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_forbidden_keys_and_sentinels_rejected(self):
        for key in ("phrase", "keyHex", "verifier", "payload", "sessionRef", "owner"):
            report = copy.deepcopy(_valid_report())
            report["debug"] = {key: "opaque"}
            with self.assertRaises(ValueError):
                verify_report(report)
        report = _valid_report()
        report["note"] = "contains-synthetic-sentinel"
        with self.assertRaises(ValueError):
            verify_report(report, forbidden_sentinels=("synthetic-sentinel",))
        # Ensure JSON stays valid and never raises unexpectedly when clean.
        self.assertTrue(json.loads(json.dumps(_valid_report()))["outcome"] == "passed")


if __name__ == "__main__":
    unittest.main()
