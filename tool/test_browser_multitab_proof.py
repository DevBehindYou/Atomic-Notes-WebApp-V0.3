import unittest

from run_browser_multitab_proof import (
    REQUIRED_SCENARIOS,
    verify_concurrent,
    verify_crash_takeover,
    verify_receipt_reload,
    verify_report,
    verify_stale_delayed,
)


class BrowserMultitabProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        report = {
            "version": 1,
            "outcome": "passed",
            "scenarios": {name: True for name in REQUIRED_SCENARIOS},
        }
        self.assertTrue(verify_report(report))

    def test_missing_or_false_scenario_rejected(self):
        for name in REQUIRED_SCENARIOS:
            scenarios = {s: True for s in REQUIRED_SCENARIOS}
            scenarios[name] = False
            with self.assertRaises(ValueError):
                verify_report({"version": 1, "outcome": "passed", "scenarios": scenarios})

    def test_concurrent_rejects_duplicate_push(self):
        pushes = [
            {"tab": "tab-a", "requestId": "r1"},
            {"tab": "tab-b", "requestId": "r1"},
        ]
        events = [
            {"tab": "tab-a", "status": "done", "outcome": "current",
             "serverVersion": 1, "dirty": False, "pushPending": False},
            {"tab": "tab-b", "status": "done", "outcome": "ownership:held"},
        ]
        self.assertFalse(verify_concurrent(pushes, events, 2))
        self.assertTrue(verify_concurrent(pushes[:1], events, 1))

    def test_crash_takeover_requires_identical_request_id(self):
        events = [
            {"tab": "tab-b", "status": "done", "outcome": "current",
             "serverVersion": 1, "dirty": False, "pushPending": False},
        ]
        self.assertFalse(verify_crash_takeover([
            {"tab": "tab-a", "requestId": "r1"},
            {"tab": "tab-b", "requestId": "r2"},
        ], events))
        self.assertTrue(verify_crash_takeover([
            {"tab": "tab-a", "requestId": "r1"},
            {"tab": "tab-b", "requestId": "r1"},
        ], events))

    def test_receipt_reload_forbids_duplicate_push(self):
        events = [
            {"tab": "tab-b", "status": "done", "outcome": "current",
             "serverVersion": 1, "dirty": False, "pushPending": False},
        ]
        self.assertFalse(verify_receipt_reload([{"tab": "tab-b", "requestId": "r1"}], events))
        self.assertTrue(verify_receipt_reload([], events))

    def test_stale_delayed_requires_newer_edit_preserved(self):
        pushes = [
            {"tab": "tab-a", "requestId": "r1"},
            {"tab": "tab-b", "requestId": "r1"},
        ]
        events = [
            {"tab": "tab-b", "status": "done", "outcome": "current",
             "body": "newer-after-takeover"},
            {"tab": "tab-a", "status": "done", "outcome": "ownership:lost",
             "body": "newer-after-takeover", "dirty": True,
             "serverVersion": 1, "pushPending": False},
        ]
        self.assertTrue(verify_stale_delayed(pushes, events))
        events[1]["body"] = "stale-overwrite"
        self.assertFalse(verify_stale_delayed(pushes, events))
