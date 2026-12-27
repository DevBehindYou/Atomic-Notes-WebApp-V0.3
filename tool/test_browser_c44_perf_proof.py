"""Fail-closed parser controls for C44 rendering and memory proof reports."""
import copy
import unittest

import run_browser_c44_perf_proof as proof


def _valid_sample() -> dict[str, object]:
    return {
        "steady": {
            "jsHeapUsedBytes": 12000000,
            "jsHeapTotalBytes": 20000000,
            "nodes": 400,
            "jsEventListeners": 120,
            "documents": 1,
            "frames": 1,
            "layoutCount": 12,
            "recalcStyleCount": 15,
        },
        "forcedGcDiagnostic": {
            "jsHeapUsedBytes": 10000000,
            "jsHeapTotalBytes": 18000000,
            "nodes": 400,
            "jsEventListeners": 120,
        },
        "gpuDecodedImageMemory": "unavailable_in_cdp_metrics",
        "wasmHeapBytes": "unavailable_js_renderer",
    }


def _valid_report(source_head: str = "a" * 40) -> dict[str, object]:
    return {
        "version": 1,
        "scope": "Real Chromium C44 rendering and memory proof",
        "trial": "t1",
        "sourceHead": source_head,
        "outcome": "passed",
        "chromeVersion": "Google Chrome 159.0.0.0",
        "corpus": {
            "editable": 100,
            "locked": 1,
            "unsupported": 1,
            "deleted": 2,
            "distinctImages": 18,
            "distinctImageBytes": 180000,
        },
        "timings": {"coldLaunchMs": 1200.0},
        "samples": {stage: _valid_sample() for stage in proof.REQUIRED_SAMPLE_STAGES},
        "apiRequestCount": 0,
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": {name: True for name in proof.REQUIRED_SCENARIOS},
    }


class TestBrowserC44PerfProof(unittest.TestCase):
    def test_accepts_valid_report(self):
        self.assertTrue(proof.verify_report(_valid_report(), expected_source_head="a" * 40))

    def test_rejects_missing_cycle_stage(self):
        for stage in proof.REQUIRED_SAMPLE_STAGES:
            rep = copy.deepcopy(_valid_report())
            del rep["samples"][stage]  # type: ignore[attr-defined]
            with self.assertRaises(ValueError):
                proof.verify_report(rep)

    def test_rejects_incomplete_metrics(self):
        rep = copy.deepcopy(_valid_report())
        del rep["samples"]["cycle_20"]["steady"]["jsEventListeners"]  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep)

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
        r1 = _valid_report()
        r1["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            proof.verify_report(r1)

        r2 = _valid_report()
        r2["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            proof.verify_report(r2)

    def test_rejects_forbidden_keys(self):
        for key in ("title", "body", "items", "owner", "image", "base64", "heapSnapshot"):
            rep = _valid_report()
            rep[key] = "redacted"
            with self.assertRaises(ValueError):
                proof.verify_report(rep)


if __name__ == "__main__":
    unittest.main()
