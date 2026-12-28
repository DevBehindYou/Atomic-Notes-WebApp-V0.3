import copy
import unittest

from run_browser_c47_e2e_proof import (
    BUILD_DART_DEFINE,
    HEIGHT_BOUNDARIES,
    PINNED_GATEWAY_MAIN,
    PINNED_SERVER_MAIN,
    REQUIRED_SCENARIOS,
    SCENARIO_LAYERS,
    verify_report,
)


def _valid_report():
    return {
        "version": 1,
        "scope": "Real headless Chromium C47 end-to-end sequence suite (offline/local + browser adapter)",
        "sourceHead": "a" * 40,
        "sourceTree": "b" * 40,
        "buildReceipt": {
            "version": 1,
            "sourceCommit": "a" * 40,
            "sourceTree": "b" * 40,
            "bundleSha256": "c" * 64,
            "probeSha256": "d" * 64,
            "harnessSha256": "e" * 64,
            "imageFixtureSha256": "1" * 64,
            "dartDefine": BUILD_DART_DEFINE,
        },
        "outcome": "passed",
        "chromeVersion": "Google Chrome 159.0.0.0",
        "flutterVersion": "3.44.8",
        "apiRequestCount": 0,
        "cloudEnabled": False,
        "coldUncachedUrlSupported": False,
        "firstFailure": None,
        "scenarios": {name: True for name in REQUIRED_SCENARIOS},
        "scenarioDetails": [
            {
                "name": name,
                "coverageLayer": SCENARIO_LAYERS[name],
                "passed": True,
                "elapsedMs": 120.5,
                "firstFailure": None,
                "observations": (
                    {"backupUiExposed": False, "backupControlCount": 0}
                    if name == "archive_continuity"
                    else {}
                ),
            }
            for name in REQUIRED_SCENARIOS
        ],
        "persistence": {
            "editAndReload": {
                "recordCount": 1,
                "hasE2eText": True,
                "hasBold": True,
                "hasChecklistDone": True,
                "hasDirty": True,
                "tagCount": 1,
                "imageCount": 1,
                "imageRawBytes": 1234,
                "imageSha256": "2" * 64,
            },
            "offlineRetry": {
                "boundedFailureObserved": True,
                "lastDurableIntact": True,
                "recordCount": 1,
                "hasRetryText": True,
                "hasChecklistDone": True,
                "imageCount": 1,
            },
            "twoTabReload": {
                "recordCount": 1,
                "hasTabAWins": True,
                "hasTabBStale": False,
                "uiReloadedTabAWins": True,
            },
            "twoTabSaveAsCopy": {
                "recordCount": 2,
                "originalHasTabAOriginal": True,
                "copyHasTabBCopy": True,
            },
            "archiveContinuity": {
                "plainAtnaVerified": True,
                "encryptedAtnaVerified": True,
                "sourceUnchanged": True,
                "stagingCrashPreservedPrior": True,
                "stagingResumeClearedMarker": True,
                "commitCrashEnteredCommitting": True,
                "commitResumeFinishedExact": True,
                "commitResumeClearedMarker": True,
                "backupEntryPreserved": True,
                "targetRestoredExact": True,
                "corruptRestoreRefused": True,
                "outboxGuardRefused": True,
                "rejectedRestorePreservedPrior": True,
                "uiSourceIsolationOk": True,
                "backupUiExposed": False,
                "backupControlCount": 0,
                "exportedRawImageBytes": 120,
            },
            "focusContinuity": {
                "expectedSelection": [13, 13],
                "boundaries": [
                    {
                        "height": h,
                        "activeTag": "TEXTAREA",
                        "focusBeforeRefocus": "body",
                        "selection": [13, 13],
                        "viewportTopPx": 57.0,
                        "viewportBottomPx": float(h),
                        "caretVisibleInViewport": True,
                        "horizontalOverflowPx": 0,
                    }
                    for h in HEIGHT_BOUNDARIES
                ],
                "recordCount": 1,
                "hasFocusTypedText": True,
                "imageCount": 1,
                "tagCount": 1,
            },
        },
        "cleanup": {
            "verified": True,
            "spawnedProcesses": 10,
            "leakedProcesses": 0,
            "disposableProfilesCreated": 6,
            "disposableProfilesCleaned": 6,
            "leakedTempDirs": 0,
        },
        "externalIntegration": {
            "disposableGatewayServerRan": False,
            "pinnedGatewayMain": PINNED_GATEWAY_MAIN,
            "pinnedServerMain": PINNED_SERVER_MAIN,
            "missingPrerequisite": "MongoDB replica set",
            "standaloneGatewayCommand": "npm test",
            "c39LivePilotPending": True,
            "mockOnlyBrowserSequences": False,
        },
    }


class BrowserC47E2eProofParserTest(unittest.TestCase):
    def test_valid_report_passes(self):
        self.assertTrue(
            verify_report(
                _valid_report(),
                expected_source_head="a" * 40,
                expected_source_tree="b" * 40,
            )
        )

    def test_mismatched_source_tree_and_bundle_rejected(self):
        r = _valid_report()
        with self.assertRaises(ValueError):
            verify_report(r, expected_source_head="f" * 40)
        with self.assertRaises(ValueError):
            verify_report(r, expected_source_head="a" * 40, expected_source_tree="f" * 40)
        for key in ("sourceCommit", "sourceTree", "bundleSha256", "probeSha256", "harnessSha256", "imageFixtureSha256"):
            bad = _valid_report()
            bad["buildReceipt"][key] = "bad"
            with self.assertRaises(ValueError, msg=key):
                verify_report(bad)
        bad = _valid_report()
        bad["buildReceipt"]["dartDefine"] = "WRONG=true"
        with self.assertRaises(ValueError):
            verify_report(bad)

    def test_missing_failed_duplicate_extra_scenario_rejected(self):
        for name in REQUIRED_SCENARIOS:
            bad = _valid_report()
            bad["scenarios"][name] = False
            with self.assertRaises(ValueError, msg=name):
                verify_report(bad)
            bad = _valid_report()
            del bad["scenarios"][name]
            with self.assertRaises(ValueError, msg=name):
                verify_report(bad)
        bad = _valid_report()
        bad["scenarios"]["extra"] = True
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["scenarioDetails"].append(dict(bad["scenarioDetails"][0]))
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["scenarioDetails"][0]["coverageLayer"] = "mock_or_stub"
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["scenarioDetails"][0]["firstFailure"] = {"stage": "x"}
        with self.assertRaises(ValueError):
            verify_report(bad)

    def test_false_recovery_or_persistence_rejected(self):
        mutations = [
            lambda d: d["persistence"]["editAndReload"].update(recordCount=2),
            lambda d: d["persistence"]["editAndReload"].update(imageRawBytes=60001),
            lambda d: d["persistence"]["offlineRetry"].update(lastDurableIntact=False),
            lambda d: d["persistence"]["offlineRetry"].update(recordCount=2),
            lambda d: d["persistence"]["twoTabReload"].update(hasTabBStale=True),
            lambda d: d["persistence"]["twoTabSaveAsCopy"].update(recordCount=1),
            lambda d: d["persistence"]["archiveContinuity"].update(targetRestoredExact=False),
            lambda d: d["persistence"]["archiveContinuity"].update(rejectedRestorePreservedPrior=False),
            lambda d: d["persistence"]["archiveContinuity"].update(uiSourceIsolationOk=False),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(activeTag="BODY"),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(caretVisibleInViewport=False),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].pop("selection"),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(selection=[0, 0]),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(selection=[True, 13]),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(selection=[14, 13]),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=200, viewportBottomPx=100),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=100, viewportBottomPx=100),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=-1, viewportBottomPx=100),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=50, viewportBottomPx=300),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=float("nan"), viewportBottomPx=100),
            lambda d: d["persistence"]["focusContinuity"]["boundaries"][3].update(viewportTopPx=50, viewportBottomPx=float("inf")),
            lambda d: d["persistence"]["focusContinuity"].pop("expectedSelection"),
            lambda d: d["persistence"]["focusContinuity"].update(recordCount=True),
            lambda d: d["persistence"]["focusContinuity"].update(imageCount=True),
            lambda d: d["persistence"]["focusContinuity"].update(tagCount=True),
            lambda d: d["persistence"]["focusContinuity"].update(hasFocusTypedText=False),
            lambda d: d["persistence"]["archiveContinuity"].update(backupUiExposed=True),
            lambda d: d["persistence"]["archiveContinuity"].update(backupControlCount=1),
            lambda d: d["persistence"]["archiveContinuity"].update(backupControlCount=False),
            lambda d: next(r for r in d["scenarioDetails"] if r["name"] == "archive_continuity")["observations"].update(backupUiExposed=True),
            lambda d: next(r for r in d["scenarioDetails"] if r["name"] == "archive_continuity")["observations"].pop("backupUiExposed"),
            lambda d: next(r for r in d["scenarioDetails"] if r["name"] == "archive_continuity")["observations"].update(backupControlCount=1),
        ]
        for idx, mutate in enumerate(mutations):
            bad = copy.deepcopy(_valid_report())
            mutate(bad)
            with self.assertRaises(ValueError, msg=f"mutation {idx}"):
                verify_report(bad)

    def test_failed_cleanup_rejected_even_when_outcome_passed(self):
        for field, val in (
            ("verified", False),
            ("leakedProcesses", 1),
            ("leakedTempDirs", 1),
            ("spawnedProcesses", 0),
            ("disposableProfilesCreated", 4),
            ("disposableProfilesCleaned", 0),
            ("disposableProfilesCleaned", 5),
            ("disposableProfilesCleaned", 7),
            ("disposableProfilesCleaned", -1),
            ("disposableProfilesCleaned", True),
        ):
            bad = _valid_report()
            bad["cleanup"][field] = val
            with self.assertRaises(ValueError, msg=f"{field}={val!r}"):
                verify_report(bad)
        bad = _valid_report()
        del bad["cleanup"]["disposableProfilesCleaned"]
        with self.assertRaises(ValueError, msg="missing disposableProfilesCleaned"):
            verify_report(bad)

    def test_api_cloud_external_and_forbidden_keys_rejected(self):
        bad = _valid_report()
        bad["apiRequestCount"] = 1
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["cloudEnabled"] = True
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["externalIntegration"]["c39LivePilotPending"] = False
        with self.assertRaises(ValueError):
            verify_report(bad)
        bad = _valid_report()
        bad["firstFailure"] = {"stage": "edit_and_reload"}
        with self.assertRaises(ValueError):
            verify_report(bad)
        for key in ("title", "body", "items", "owner", "payload", "base64", "cookie", "token", "secret"):
            bad = copy.deepcopy(_valid_report())
            bad["persistence"]["editAndReload"][key] = "synthetic"
            with self.assertRaises(ValueError, msg=key):
                verify_report(bad)


if __name__ == "__main__":
    unittest.main()
