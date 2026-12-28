"""Fail-closed parser and build-receipt controls for C44 proof reports."""
import copy
from pathlib import Path
import tempfile
import unittest

import run_browser_c44_perf_proof as proof


def _valid_receipt(
    source_head: str = "a" * 40,
    source_tree: str = "c" * 40,
) -> dict[str, object]:
    return {
        "version": 1,
        "sourceCommit": source_head,
        "sourceTree": source_tree,
        "bundleSha256": "1" * 64,
        "probeSha256": "2" * 64,
        "harnessSha256": "3" * 64,
        "imageFixtureSha256": "4" * 64,
        "dartDefine": proof.BUILD_DART_DEFINE,
    }


def _valid_sample(*, include_gc: bool = False) -> dict[str, object]:
    sample: dict[str, object] = {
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
        "gpuDecodedImageMemory": proof.UNAVAILABLE_CDP,
        "wasmHeapBytes": proof.UNAVAILABLE_JS_RENDERER,
    }
    if include_gc:
        sample["forcedGcDiagnostic"] = {
            "jsHeapUsedBytes": 10000000,
            "jsHeapTotalBytes": 18000000,
            "nodes": 400,
            "jsEventListeners": 120,
        }
    return sample


def _valid_report(
    source_head: str = "a" * 40,
    source_tree: str = "c" * 40,
    *,
    mode: str = "normal",
) -> dict[str, object]:
    force_gc = mode == "forced-gc"
    scenarios = {name: True for name in proof.REQUIRED_SCENARIOS}
    if force_gc:
        for name in proof.REQUIRED_FORCED_GC_SCENARIOS:
            scenarios[name] = True
    return {
        "version": 1,
        "scope": "Real Chromium C44 rendering and memory proof",
        "mode": mode,
        "forcedGcPerformed": force_gc,
        "stabilityCheckBasis": "forced_gc_diagnostic" if force_gc else "observed_only_no_forced_gc",
        "observedCycleDeltas": {
            "basis": "forced_gc_diagnostic" if force_gc else "steady_no_forced_gc",
            "cycle1Nodes": 400,
            "cycle20Nodes": 400,
            "nodesDelta": 0,
            "cycle1Listeners": 120,
            "cycle20Listeners": 120,
            "jsEventListenersDelta": 0,
            "jsHeapUsedBytesDelta": 0,
        },
        "memoryMeasurementNotes": "Synthetic local browser test; GPU/Wasm unmeasured.",
        "trial": "t1",
        "sourceHead": source_head,
        "sourceTree": source_tree,
        "buildReceipt": _valid_receipt(source_head, source_tree),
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
        "timings": {
            "coldLaunchMs": 1200.0,
            "searchWallMs": 220.0,
            "twentyCyclesWallMs": 18000.0,
            "longformInteractMs": 1500.0,
            "coldLongTasks": {"count": 1, "totalMs": 60.0, "maxMs": 60.0},
            "searchLongTasks": {"count": 0, "totalMs": 0.0, "maxMs": 0.0},
            "twentyCyclesLongTasks": {"count": 2, "totalMs": 110.0, "maxMs": 60.0},
            "longformLongTasks": {"count": 1, "totalMs": 55.0, "maxMs": 55.0},
            "searchAndScrollFrames": {"count": 10, "medianMs": 16.6, "maxMs": 33.3},
            "longformFrames": {"count": 8, "medianMs": 16.6, "maxMs": 50.0},
        },
        "viewerStats": {
            "cycles": 20,
            "opened": 20,
            "zoomed": 20,
            "reset": 20,
            "closed": 20,
            "retries": 0,
            "inputMode": "mouse",
        },
        "longformPersistence": {
            "editedBodyPersisted": True,
            "caretMarkerPersisted": True,
            "checklistToggledPersisted": True,
            "otherNotesUnchanged": True,
            "resizePreservedDraft": True,
            "resizePreservedChecklist": True,
            "resizePreservedCaret": True,
            "longformBlockCount": 3,
            "longformImageCount": 1,
        },
        "samples": {
            stage: _valid_sample(include_gc=force_gc)
            for stage in proof.REQUIRED_SAMPLE_STAGES
        },
        "apiRequestCount": 0,
        "coldNavigationMeasured": True,
        "coldLaunchBasis": "first_navigation_from_about_blank",
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": scenarios,
    }


class TestBrowserC44PerfProof(unittest.TestCase):
    def test_accepts_valid_normal_and_forced_gc_reports(self):
        self.assertTrue(
            proof.verify_report(
                _valid_report(mode="normal"),
                expected_source_head="a" * 40,
                expected_source_tree="c" * 40,
                expected_mode="normal",
            )
        )
        self.assertTrue(
            proof.verify_report(
                _valid_report(mode="forced-gc"),
                expected_source_head="a" * 40,
                expected_source_tree="c" * 40,
                expected_mode="forced-gc",
            )
        )

    def test_rejects_observer_missing_data_and_negative_metrics(self):
        for mode in ("normal", "forced-gc"):
            missing = copy.deepcopy(_valid_report(mode=mode))
            missing.pop("timings")
            missing.pop("corpus")
            for sample in missing["samples"].values():  # type: ignore[attr-defined]
                sample.pop("forcedGcDiagnostic", None)
            with self.assertRaises(ValueError):
                proof.verify_report(missing, expected_source_head="a" * 40)

            negative = copy.deepcopy(_valid_report(mode=mode))
            for sample in negative["samples"].values():  # type: ignore[attr-defined]
                sample["steady"]["jsHeapUsedBytes"] = -1
                sample["steady"]["nodes"] = -1
                sample["steady"]["jsEventListeners"] = -1
            with self.assertRaises(ValueError):
                proof.verify_report(negative, expected_source_head="a" * 40)

    def test_normal_mode_accepts_observed_201_to_794_listener_fluctuation(self):
        rep = copy.deepcopy(_valid_report(mode="normal"))
        rep["samples"]["cycle_1"]["steady"]["nodes"] = 534  # type: ignore[index]
        rep["samples"]["cycle_1"]["steady"]["jsEventListeners"] = 201  # type: ignore[index]
        rep["samples"]["cycle_20"]["steady"]["nodes"] = 1504  # type: ignore[index]
        rep["samples"]["cycle_20"]["steady"]["jsEventListeners"] = 794  # type: ignore[index]
        rep["observedCycleDeltas"] = {
            "basis": "steady_no_forced_gc",
            "cycle1Nodes": 534,
            "cycle20Nodes": 1504,
            "nodesDelta": 970,
            "cycle1Listeners": 201,
            "cycle20Listeners": 794,
            "jsEventListenersDelta": 593,
            "jsHeapUsedBytesDelta": 0,
        }
        self.assertTrue(
            proof.verify_report(
                rep,
                expected_source_head="a" * 40,
                expected_source_tree="c" * 40,
                expected_mode="normal",
            )
        )

        # Even larger normal-mode ratio passes without a ratio rule, while missing or
        # negative steady measurements still fail closed.
        rep["samples"]["cycle_1"]["steady"]["nodes"] = 100  # type: ignore[index]
        rep["samples"]["cycle_1"]["steady"]["jsEventListeners"] = 50  # type: ignore[index]
        rep["samples"]["cycle_20"]["steady"]["nodes"] = 2000  # type: ignore[index]
        rep["samples"]["cycle_20"]["steady"]["jsEventListeners"] = 2500  # type: ignore[index]
        self.assertTrue(proof.verify_report(rep, expected_mode="normal"))

        rep_bad = copy.deepcopy(rep)
        rep_bad["samples"]["cycle_20"]["steady"]["jsEventListeners"] = -1  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep_bad, expected_mode="normal")

    def test_forced_gc_rejects_retention_over_limit_and_accepts_boundary(self):
        # Exceeding listener limit (+21 > +20) must fail even if scenario flag claims True.
        over_listeners = copy.deepcopy(_valid_report(mode="forced-gc"))
        over_listeners["samples"]["cycle_1"]["forcedGcDiagnostic"]["jsEventListeners"] = 71  # type: ignore[index]
        over_listeners["samples"]["cycle_20"]["forcedGcDiagnostic"]["jsEventListeners"] = 92  # type: ignore[index]
        over_listeners["scenarios"]["no_listener_or_node_runaway"] = True  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(over_listeners, expected_mode="forced-gc")

        # Exceeding node limit (+41 > +40) must fail even if scenario flag claims True.
        over_nodes = copy.deepcopy(_valid_report(mode="forced-gc"))
        over_nodes["samples"]["cycle_1"]["forcedGcDiagnostic"]["nodes"] = 105  # type: ignore[index]
        over_nodes["samples"]["cycle_20"]["forcedGcDiagnostic"]["nodes"] = 146  # type: ignore[index]
        over_nodes["scenarios"]["no_listener_or_node_runaway"] = True  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(over_nodes, expected_mode="forced-gc")

        # False forced-gc scenario flag must fail.
        bad_flag = copy.deepcopy(_valid_report(mode="forced-gc"))
        bad_flag["scenarios"]["no_listener_or_node_runaway"] = False  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(bad_flag, expected_mode="forced-gc")

        # Exact boundary (+40 nodes, +20 listeners) remains accepted.
        at_limit = copy.deepcopy(_valid_report(mode="forced-gc"))
        at_limit["samples"]["cycle_1"]["forcedGcDiagnostic"]["nodes"] = 105  # type: ignore[index]
        at_limit["samples"]["cycle_20"]["forcedGcDiagnostic"]["nodes"] = 145  # type: ignore[index]
        at_limit["samples"]["cycle_1"]["forcedGcDiagnostic"]["jsEventListeners"] = 71  # type: ignore[index]
        at_limit["samples"]["cycle_20"]["forcedGcDiagnostic"]["jsEventListeners"] = 91  # type: ignore[index]
        self.assertTrue(proof.verify_report(at_limit, expected_mode="forced-gc"))

    def test_rejects_fractional_and_boolean_node_and_listener_counts(self):
        # Forced-GC fractional counts (105 -> 145.5 nodes, 71 -> 91.5 listeners) and
        # integer-valued floats/booleans must fail even with scenario flag True.
        for metric, start_val, bad_end in (
            ("nodes", 105, 145.5),
            ("nodes", 105, 145.0),
            ("nodes", 105, True),
            ("jsEventListeners", 71, 91.5),
            ("jsEventListeners", 71, 91.0),
            ("jsEventListeners", 71, True),
        ):
            rep = copy.deepcopy(_valid_report(mode="forced-gc"))
            rep["samples"]["cycle_1"]["forcedGcDiagnostic"][metric] = start_val  # type: ignore[index]
            rep["samples"]["cycle_20"]["forcedGcDiagnostic"][metric] = bad_end  # type: ignore[index]
            rep["scenarios"]["no_listener_or_node_runaway"] = True  # type: ignore[index]
            with self.assertRaises(ValueError):
                proof.verify_report(rep, expected_mode="forced-gc")

        # Direct retention helper also rejects non-integers without truncating via int().
        with self.assertRaises(ValueError):
            proof._within_forced_gc_retention_limits(
                {"nodes": 105, "jsEventListeners": 71},
                {"nodes": 145.5, "jsEventListeners": 71},
            )
        with self.assertRaises(ValueError):
            proof._within_forced_gc_retention_limits(
                {"nodes": 105, "jsEventListeners": 71},
                {"nodes": 105, "jsEventListeners": 91.5},
            )

        # Steady samples at every required stage also require integer counts in both modes.
        for mode in ("normal", "forced-gc"):
            for stage in proof.REQUIRED_SAMPLE_STAGES:
                for metric, bad_val in (("nodes", 400.5), ("jsEventListeners", 120.5), ("nodes", True)):
                    rep = copy.deepcopy(_valid_report(mode=mode))
                    rep["samples"][stage]["steady"][metric] = bad_val  # type: ignore[index]
                    with self.assertRaises(ValueError):
                        proof.verify_report(rep, expected_mode=mode)

    def test_rejects_missing_forced_gc_diagnostic_in_forced_gc_mode(self):
        rep = copy.deepcopy(_valid_report(mode="forced-gc"))
        del rep["samples"]["cycle_10"]["forcedGcDiagnostic"]  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep)

    def test_rejects_forced_gc_diagnostic_in_normal_mode(self):
        rep = copy.deepcopy(_valid_report(mode="normal"))
        rep["samples"]["cycle_1"]["forcedGcDiagnostic"] = {  # type: ignore[index]
            "jsHeapUsedBytes": 1,
            "jsHeapTotalBytes": 2,
            "nodes": 3,
            "jsEventListeners": 4,
        }
        with self.assertRaises(ValueError):
            proof.verify_report(rep)

    def test_rejects_non_finite_negative_and_bool_metrics(self):
        for bad in (float("nan"), float("inf"), float("-inf"), -0.5, True):
            rep = copy.deepcopy(_valid_report())
            rep["timings"]["coldLaunchMs"] = bad  # type: ignore[index]
            with self.assertRaises(ValueError):
                proof.verify_report(rep)

            rep2 = copy.deepcopy(_valid_report())
            rep2["samples"]["cycle_1"]["steady"]["nodes"] = bad  # type: ignore[index]
            with self.assertRaises(ValueError):
                proof.verify_report(rep2)

    def test_rejects_missing_cycle_stage_or_incomplete_metrics(self):
        for stage in proof.REQUIRED_SAMPLE_STAGES:
            rep = copy.deepcopy(_valid_report())
            del rep["samples"][stage]  # type: ignore[attr-defined]
            with self.assertRaises(ValueError):
                proof.verify_report(rep)

        rep_inc = copy.deepcopy(_valid_report())
        del rep_inc["samples"]["cycle_20"]["steady"]["jsEventListeners"]  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep_inc)

    def test_extract_metrics_fails_closed_on_missing_core_and_marks_optional(self):
        with self.assertRaises(RuntimeError):
            proof._extract_metrics({"Nodes": 10, "JSEventListeners": 5, "JSHeapTotalSize": 100})
        with self.assertRaises(RuntimeError):
            proof._extract_metrics({
                "JSHeapUsedSize": -1,
                "JSHeapTotalSize": 100,
                "Nodes": 10,
                "JSEventListeners": 5,
            })
        parsed = proof._extract_metrics({
            "JSHeapUsedSize": 50,
            "JSHeapTotalSize": 100,
            "Nodes": 10,
            "JSEventListeners": 5,
        })
        self.assertEqual(parsed["layoutCount"], proof.UNAVAILABLE_CDP)
        self.assertEqual(parsed["recalcStyleCount"], proof.UNAVAILABLE_CDP)

    def test_rejects_mismatched_source_receipt_and_cold_flag(self):
        with self.assertRaises(ValueError):
            proof.verify_report(_valid_report("a" * 40), expected_source_head="b" * 40)

        rep = copy.deepcopy(_valid_report("a" * 40, "c" * 40))
        rep["buildReceipt"]["sourceCommit"] = "b" * 40  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep)

        rep2 = copy.deepcopy(_valid_report())
        rep2["coldNavigationMeasured"] = False
        with self.assertRaises(ValueError):
            proof.verify_report(rep2)

    def test_verify_build_receipt_rejects_tampered_files_and_fixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            web = root / "web"
            web.mkdir()
            bundle = web / "main.dart.js"
            probe = root / "probe.js"
            harness = root / "harness.py"
            bundle.write_text("bundle-v1", encoding="utf-8")
            probe.write_text("probe-v1", encoding="utf-8")
            harness.write_text("harness-v1", encoding="utf-8")
            images_json = '["img0"]'
            receipt = proof.make_build_receipt(
                source_commit="a" * 40,
                source_tree="c" * 40,
                bundle_path=bundle,
                probe_path=probe,
                harness_path=harness,
                images_json=images_json,
            )
            self.assertEqual(
                proof.verify_build_receipt(
                    receipt,
                    web_dir=web,
                    probe_js=probe,
                    harness_path=harness,
                    images_json=images_json,
                    expected_source_head="a" * 40,
                    expected_source_tree="c" * 40,
                )["sourceCommit"],
                "a" * 40,
            )
            bundle.write_text("bundle-v2", encoding="utf-8")
            with self.assertRaises(ValueError):
                proof.verify_build_receipt(
                    receipt,
                    web_dir=web,
                    probe_js=probe,
                    harness_path=harness,
                    images_json=images_json,
                )
            bundle.write_text("bundle-v1", encoding="utf-8")
            with self.assertRaises(ValueError):
                proof.verify_build_receipt(
                    receipt,
                    web_dir=web,
                    probe_js=probe,
                    harness_path=harness,
                    images_json='["img1"]',
                )

    def test_rejects_viewer_short_count_persistence_failure_scenarios_and_forbidden_keys(self):
        rep = copy.deepcopy(_valid_report())
        rep["viewerStats"]["opened"] = 19  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep)

        rep_p = copy.deepcopy(_valid_report())
        rep_p["longformPersistence"]["checklistToggledPersisted"] = False  # type: ignore[index]
        with self.assertRaises(ValueError):
            proof.verify_report(rep_p)

        for name in proof.REQUIRED_SCENARIOS:
            rep_s = copy.deepcopy(_valid_report())
            rep_s["scenarios"][name] = False  # type: ignore[index]
            with self.assertRaises(ValueError):
                proof.verify_report(rep_s)

        for key in ("title", "body", "items", "owner", "image", "base64", "heapSnapshot"):
            rep_f = _valid_report()
            rep_f[key] = "redacted"
            with self.assertRaises(ValueError):
                proof.verify_report(rep_f)

        r1 = _valid_report()
        r1["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            proof.verify_report(r1)

        r2 = _valid_report()
        r2["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            proof.verify_report(r2)


if __name__ == "__main__":
    unittest.main()
