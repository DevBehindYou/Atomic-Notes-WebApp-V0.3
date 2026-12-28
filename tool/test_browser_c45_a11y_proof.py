import copy
import unittest

from run_browser_c45_a11y_proof import (
    BUILD_DART_DEFINE,
    REQUIRED_HEIGHT_BOUNDARIES,
    REQUIRED_SCENARIOS,
    REQUIRED_VIEWPORTS,
    verify_report,
)


def _valid_report():
    return {
        "version": 1,
        "scope": "Real Chromium C45 accessibility and responsive local workspace proof",
        "sourceHead": "a" * 40,
        "sourceTree": "b" * 40,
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
        "chromeVersion": "Google Chrome 159.0.0.0",
        "apiRequestCount": 0,
        "cloudEnabled": False,
        "viewportMatrix": [
            {
                "label": label,
                "width": width,
                "height": height,
                "deviceScaleFactor": dpr,
                "zoomProxy": is_proxy,
                "horizontalOverflowPx": 0,
                "activeQueryVisible": True,
                "focusBeforeRefocus": "body",
                "selectionBeforeRefocus": [10, 10],
                "caretVisibleInViewport": True,
                "passed": True,
            }
            for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS
        ],
        "heightBoundaryMatrix": [
            {
                "width": 1024,
                "height": h,
                "activeTag": "TEXTAREA",
                "focusBeforeRefocus": "body",
                "selection": [10, 10],
                "viewportTopPx": 57.0,
                "viewportBottomPx": float(h),
                "caretVisibleInViewport": True,
                "horizontalOverflowPx": 0,
            }
            for h in REQUIRED_HEIGHT_BOUNDARIES
        ],
        "axSummary": {
            "headerHeadingRoleFound": True,
            "focusAfterDesktopHelp": "shortcuts",
            "focusAfterNarrowHelp": "keyboard shortcuts",
            "narrowShortcutsAxName": "Keyboard shortcuts",
            "endFocus": "checklist a11y checklist note 1/1 done",
            "homeFocus": "mixed a11y mixed note",
            "lockedLeakFree": True,
            "pinnedSwitchFound": True,
            "pinnedSwitchChecked": "true",
            "importantSwitchFound": True,
            "imageButtonCount": 1,
            "viewerZoomedIn": True,
            "viewerResetToFit": True,
            "focusAfterViewer": "image (0.2 kb). activate to view and zoom.",
            "removeCancelFocused": True,
            "removeCancelPreservedImage": True,
            "bodyValueCapturedBeforeResize": True,
            "bodyRetainedAfterResize": True,
            "bodySelectionPreservedAfterResize": True,
            "focusBeforeRefocusAfterResize": "body",
            "fixedWidth260To259Passed": True,
            "postResizeTypedCharPersisted": True,
            "activeQueryPreservedDuringResize": True,
            "searchAndViewWriteCount": 0,
            "searchAndViewDigestUnchanged": True,
            "reducedMotionQueryMatches": True,
            "reducedMotionBusyLabelVisible": True,
            "reducedMotionProgressRoleAbsent": True,
        },
        "persistenceSummary": {
            "mixedHasEditedDraft": True,
            "mixedChecklistDone": True,
            "mixedImageCount": 1,
            "mixedTagCount": 1,
            "lockedPreserved": True,
            "v3Preserved": True,
        },
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
    }


class BrowserC45A11yProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(
            verify_report(
                _valid_report(),
                expected_source_head="a" * 40,
                expected_source_tree="b" * 40,
            )
        )

    def test_source_head_tree_and_receipt_mismatch_rejected(self):
        report = _valid_report()
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="f" * 40)
        with self.assertRaises(ValueError):
            verify_report(
                report,
                expected_source_head="a" * 40,
                expected_source_tree="f" * 40,
            )
        report["buildReceipt"]["sourceCommit"] = "f" * 40
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["buildReceipt"]["sourceTree"] = "f" * 40
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="a" * 40)
        report = _valid_report()
        report["sourceTree"] = "f" * 40
        with self.assertRaises(ValueError):
            verify_report(report, expected_source_head="a" * 40)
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

    def test_missing_failed_duplicate_extra_and_overflow_viewport_rejected(self):
        report = _valid_report()
        report["viewportMatrix"].pop()
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["passed"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"].insert(
            0, dict(report["viewportMatrix"][0], passed=False)
        )
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"].append(dict(report["viewportMatrix"][0]))
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][-1]["zoomProxy"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["horizontalOverflowPx"] = 4
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["activeQueryVisible"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        # check-more.py extra controls: empty focus at 320px, caret clipped, bad selection, boundary loss.
        report = _valid_report()
        report["viewportMatrix"][6]["focusBeforeRefocus"] = ""
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["caretVisibleInViewport"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["viewportMatrix"][0]["selectionBeforeRefocus"] = [True, 1]
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["heightBoundaryMatrix"][3]["activeTag"] = "BODY"
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["heightBoundaryMatrix"][3]["focusBeforeRefocus"] = ""
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["heightBoundaryMatrix"][3]["caretVisibleInViewport"] = False
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["heightBoundaryMatrix"].pop()
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["heightBoundaryMatrix"][3]["viewportBottomPx"] = 400.0
        with self.assertRaises(ValueError):
            verify_report(report)

    def test_missing_or_contradictory_ax_and_persistence_measurements_rejected(self):
        report = _valid_report()
        del report["axSummary"]
        with self.assertRaises(ValueError):
            verify_report(report)
        contradictions = [
            ("bodyRetainedAfterResize", False),
            ("bodySelectionPreservedAfterResize", False),
            ("activeQueryPreservedDuringResize", False),
            ("imageButtonCount", 2),
            ("imageButtonCount", True),
            ("viewerResetToFit", False),
            ("removeCancelFocused", False),
            ("removeCancelPreservedImage", False),
            ("pinnedSwitchFound", False),
            ("pinnedSwitchChecked", "false"),
            ("pinnedSwitchChecked", False),
            ("pinnedSwitchChecked", 1),
            ("pinnedSwitchChecked", 0),
            ("focusBeforeRefocusAfterResize", ""),
            ("focusBeforeRefocusAfterResize", "search notes"),
            ("fixedWidth260To259Passed", False),
            ("postResizeTypedCharPersisted", False),
            ("headerHeadingRoleFound", False),
            ("narrowShortcutsAxName", "Keyboard shortcuts Keyboard shortcuts"),
            ("searchAndViewWriteCount", 1),
            ("searchAndViewWriteCount", False),
            ("searchAndViewDigestUnchanged", False),
            ("reducedMotionQueryMatches", False),
            ("reducedMotionBusyLabelVisible", False),
            ("reducedMotionProgressRoleAbsent", False),
        ]
        for field, bad_value in contradictions:
            report = _valid_report()
            report["axSummary"][field] = bad_value
            with self.assertRaises(ValueError, msg=f"should reject {field}={bad_value!r}"):
                verify_report(report)
        report = _valid_report()
        del report["persistenceSummary"]
        with self.assertRaises(ValueError):
            verify_report(report)
        report = _valid_report()
        report["persistenceSummary"]["mixedImageCount"] = 0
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
            report["axSummary"] = dict(report["axSummary"], **{key: "synthetic"})
            with self.assertRaises(ValueError):
                verify_report(report)


if __name__ == "__main__":
    unittest.main()
