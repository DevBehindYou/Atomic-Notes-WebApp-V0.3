"""Real headless Chromium end-to-end sequence suite for C47 (offline/local scope).

Reuses one verified `flutter build web --release --no-pub
--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true` bundle across five isolated
disposable browser profiles (tabs A and B intentionally share one profile and
origin inside the two-tab conflict runs):

1. `edit_and_reload` (compiled_ui): create a synthetic mixed note with Title,
   Tag (`#e2e`), Bold prose, Checklist item (toggled done), and generated RGBA
   PNG attachment; save via Ctrl+Enter; search `#e2e`; hard reload; verify
   exact persisted state and single durable record.
2. `offline_save_failure_and_retry` (compiled_ui): seed mixed note, inject a
   bounded one-shot IndexedDB `put` AbortError, verify draft retained + last
   durable snapshot digest unchanged, retry Ctrl+Enter, hard reload, confirm
   single record with updated prose and checklist state.
3. `two_tab_conflict_reload` (compiled_ui, shared profile A+B): both tabs open
   the same mixed note; A commits first; B submits stale revision; verify UI
   conflict rejection and surviving A record; B invokes Reload newer version;
   hard reload and verify single record.
4. `two_tab_conflict_save_as_copy` (compiled_ui, shared profile A+B): both tabs
   open the same mixed note; A commits first; B submits stale revision; B
   invokes Save as copy; hard reload and verify two durable records (original
   from A intact, copy from B persisted).
5. `archive_continuity` (browser_adapter + compiled_ui post-check): exercise
   real `BrowserBackupAdapter` export (plain + encrypted ATNA cross-verified by
   independent Python wire parser), staging crash + resume, committing crash +
   resume into a second disposable namespace, corrupt archive & pending-outbox
   refusal on a third namespace, then open the compiled UI to confirm source
   namespace isolation and displayed note.
6. `focus_and_draft_continuity` (compiled_ui): create synthetic mixed note,
   cross C45's 1024 px 260/259 px height boundary sequence verifying focus,
   selection, and caret visibility before recovery, type `!` without refocus,
   save via Ctrl+Enter, hard reload, and verify persistence.

Live Gateway/Server integration and C39 protected consent / Drive readback are
explicitly recorded as pending/unrun in `externalIntegration` (no MongoDB
replica set on this host; cloud pilot remains OFF).

Outputs sanitized JSON only (counts, booleans, digests, timings, versions, and
cleanup status — never raw note bodies, titles, images, cookies, or local paths).
"""
from __future__ import annotations

import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import mimetypes
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse
import urllib.request

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
import run_browser_c43_editor_proof as c43  # noqa: E402
import run_browser_c45_a11y_proof as c45  # noqa: E402

PROBE_ENTRY = ROOT / "tool" / "c47_e2e_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c47-e2e-proof.json"
BUILD_DART_DEFINE = "ATOMIC_WEB_OFFLINE_WORKSPACE=true"
RECEIPT_VERSION = 1

PINNED_GATEWAY_MAIN = "5eb5df26e238a2fd935f5475b5ace63c28ecc15f"
PINNED_SERVER_MAIN = "a6a204d6468b1ab38327edbc2ae4f16810dd097d"

TEST_KEY = bytes(range(32))
TEST_SALT = bytes(range(100, 116))
EXPECTED_PORTABLE_KEYS = (
    "id", "kind", "title", "body", "items",
    "pinned", "important", "deleted", "createdAt", "updatedAt",
)

REQUIRED_SCENARIOS = (
    "edit_and_reload",
    "offline_save_failure_and_retry",
    "two_tab_conflict_reload",
    "two_tab_conflict_save_as_copy",
    "archive_continuity",
    "focus_and_draft_continuity",
    "zero_api_calls",
)

SCENARIO_LAYERS = {
    "edit_and_reload": "compiled_ui",
    "offline_save_failure_and_retry": "compiled_ui",
    "two_tab_conflict_reload": "compiled_ui",
    "two_tab_conflict_save_as_copy": "compiled_ui",
    "archive_continuity": "browser_adapter_and_compiled_ui",
    "focus_and_draft_continuity": "compiled_ui",
    "zero_api_calls": "compiled_ui",
}

ALLOWED_LAYERS = frozenset({
    "compiled_ui",
    "browser_adapter",
    "browser_adapter_and_compiled_ui",
    "disposable_gateway_server",
    "mock_or_stub",
})

HEIGHT_BOUNDARIES = (800, 500, 260, 259, 150, 500, 800)

FORBIDDEN_KEYS = frozenset({
    "title",
    "body",
    "items",
    "content",
    "owner",
    "payload",
    "image",
    "base64",
    "imageBase64",
    "dataUrl",
    "cookie",
    "secret",
    "token",
    "password",
    "phrase",
    "verifier",
})

BOUNDED_PUT_ABORT_HOOK_JS = """
(() => {
  window.__c47FailPuts = 0;
  window.__c47FailedPutsObserved = 0;
  const origPut = IDBObjectStore.prototype.put;
  IDBObjectStore.prototype.put = function (...args) {
    if (window.__c47FailPuts > 0) {
      window.__c47FailPuts--;
      window.__c47FailedPutsObserved++;
      throw new DOMException('injected bounded write failure', 'AbortError');
    }
    return origPut.apply(this, args);
  };
})()
"""


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _is_hex(value: object, length: int) -> bool:
    return (
        isinstance(value, str)
        and len(value) == length
        and all(c in "0123456789abcdefABCDEF" for c in value)
    )


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_finite_number(value: object) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def _is_valid_selection(value: object) -> bool:
    return (
        isinstance(value, list)
        and len(value) == 2
        and _is_int(value[0])
        and _is_int(value[1])
        and 0 <= value[0] <= value[1]
    )


def _git_output(args: list[str]) -> str:
    return subprocess.check_output(
        ["git", *args], cwd=ROOT, text=True, timeout=10
    ).strip()


def _resolve_source_head() -> str:
    env_sha = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
    if env_sha:
        return env_sha
    return _git_output(["rev-parse", "HEAD"])


def _resolve_source_tree(commit: str) -> str:
    return _git_output(["rev-parse", f"{commit}^{{tree}}"])


def _try_resolve_git_tree(commit: str) -> str | None:
    try:
        out = subprocess.check_output(
            ["git", "rev-parse", f"{commit}^{{tree}}"],
            cwd=ROOT,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=10,
        ).strip()
        return out if _is_hex(out, 40) else None
    except Exception:
        return None


def _flutter_version(flutter: str) -> str:
    try:
        out = subprocess.check_output(
            [flutter, "--version", "--machine"], text=True, timeout=15
        )
        data = json.loads(out)
        if isinstance(data, dict) and isinstance(data.get("frameworkVersion"), str):
            return str(data["frameworkVersion"])
    except Exception:
        pass
    return "unknown"


def _walk_keys(obj: object) -> set[str]:
    keys: set[str] = set()
    if isinstance(obj, dict):
        for k, v in obj.items():
            keys.add(str(k))
            keys.update(_walk_keys(v))
    elif isinstance(obj, list):
        for item in obj:
            keys.update(_walk_keys(item))
    return keys


def _verify_single_atna_bytes(data: bytes, *, decrypt_key: bytes | None = None) -> dict[str, object]:
    """Independent Python verifier for the exported C47 synthetic ATNA archive."""
    if len(data) < 6 or data[:4] != b"ATNA" or data[4] != 1:
        raise ValueError("invalid ATNA header")
    mode = data[5]
    if decrypt_key is None:
        if mode != 0:
            raise ValueError("expected plain mode")
        header_len = 6
        aes = None
    else:
        if mode != 1 or len(data) < 32 or data[6] != 1:
            raise ValueError("expected password mode with Argon2id")
        memory, iterations, parallelism = struct.unpack(">IIB", data[7:16])
        if (memory, iterations, parallelism) != (65536, 3, 1):
            raise ValueError("unsupported KDF profile")
        if data[16:32] != TEST_SALT:
            raise ValueError("unexpected salt")
        header_len = 32
        aes = AESGCM(decrypt_key)

    header_hash = hashlib.sha256(data[:header_len]).digest()
    offset = header_len
    index = 0

    def next_frame(is_trailer: bool = False) -> bytes:
        nonlocal offset, index
        if offset + 4 > len(data):
            raise ValueError("truncated frame length")
        length = struct.unpack(">I", data[offset : offset + 4])[0]
        offset += 4
        if offset + length > len(data):
            raise ValueError("truncated frame body")
        chunk = data[offset : offset + length]
        offset += length
        cur = index
        index += 1
        if aes is None:
            return chunk
        if length < 28:
            raise ValueError("encrypted frame too short")
        aad = header_hash + struct.pack(">IB", cur, 1 if is_trailer else 0)
        return aes.decrypt(chunk[:12], chunk[12:], aad)

    manifest = json.loads(next_frame().decode("utf-8"))
    if manifest.get("format") != "atomic-notes-archive" or manifest.get("version") != 1:
        raise ValueError("invalid manifest")
    entries = manifest.get("entries")
    if not isinstance(entries, list) or len(entries) != 1:
        raise ValueError(f"expected 1 archive entry, got {entries!r}")
    entry = entries[0]
    raw = next_frame()
    if len(raw) != entry["bytes"] or hashlib.sha256(raw).hexdigest() != entry["sha256"]:
        raise ValueError("entry length or sha256 mismatch")
    note = json.loads(raw.decode("utf-8"))
    if tuple(note.keys()) != EXPECTED_PORTABLE_KEYS:
        raise ValueError(f"unexpected portable field order: {list(note.keys())}")
    if not (note["pinned"] and note["important"] and note["updatedAt"] == "2026-12-28T10:15:30.654321Z"):
        raise ValueError("archive flags or microseconds lost")
    rich = json.loads(note["body"])
    if rich.get("v") != 2 or rich.get("tags") != ["archive"]:
        raise ValueError("rich-document:v2 metadata lost")
    blocks = rich.get("blocks")
    if not isinstance(blocks, list) or len(blocks) != 3:
        raise ValueError("unexpected rich block count")
    if not (blocks[1].get("checklist") is True and blocks[1].get("done") is True):
        raise ValueError("archive checklist state lost")
    if not isinstance(blocks[2].get("image"), str) or not blocks[2]["image"]:
        raise ValueError("archive image block missing")
    trailer = json.loads(next_frame(is_trailer=True).decode("utf-8"))
    if trailer != {"entries": 1} or offset != len(data):
        raise ValueError("invalid trailer or trailing bytes")
    return {"entries": 1, "encrypted": decrypt_key is not None}


def verify_build_receipt(
    receipt: object,
    *,
    web_dir: Path,
    probe_js: Path,
    harness_path: Path,
    png_path: Path,
    expected_source_head: str,
    expected_source_tree: str,
) -> dict[str, object]:
    if not isinstance(receipt, dict):
        raise ValueError("buildReceipt must be an object")
    if not _is_int(receipt.get("version")) or receipt.get("version") != RECEIPT_VERSION:
        raise ValueError("invalid buildReceipt version")
    if receipt.get("sourceCommit") != expected_source_head:
        raise ValueError("buildReceipt sourceCommit mismatch")
    if receipt.get("sourceTree") != expected_source_tree:
        raise ValueError("buildReceipt sourceTree mismatch")
    if receipt.get("dartDefine") != BUILD_DART_DEFINE:
        raise ValueError("invalid buildReceipt dartDefine")
    checks = (
        ("bundleSha256", web_dir / "main.dart.js"),
        ("probeSha256", probe_js),
        ("harnessSha256", harness_path),
        ("imageFixtureSha256", png_path),
    )
    for key, path in checks:
        if _sha256_file(path) != receipt.get(key):
            raise ValueError(f"{key} mismatch")
    return receipt


def verify_report(
    report: object,
    *,
    expected_source_head: str | None = None,
    expected_source_tree: str | None = None,
) -> bool:
    """Fail-closed validator for sanitized C47 end-to-end proof reports."""
    if not isinstance(report, dict) or not _is_int(report.get("version")) or report.get("version") != 1:
        raise ValueError("invalid report version")
    if report.get("outcome") != "passed":
        raise ValueError("overall outcome not passed")
    actual_head = report.get("sourceHead")
    if not _is_hex(actual_head, 40):
        raise ValueError(f"invalid sourceHead: {actual_head!r}")
    if expected_source_head and actual_head != expected_source_head:
        raise ValueError(
            f"sourceHead mismatch: expected {expected_source_head}, got {actual_head!r}"
        )
    receipt = report.get("buildReceipt")
    if not isinstance(receipt, dict):
        raise ValueError("missing buildReceipt")
    if not _is_int(receipt.get("version")) or receipt.get("version") != RECEIPT_VERSION:
        raise ValueError("invalid buildReceipt version")
    if receipt.get("sourceCommit") != actual_head:
        raise ValueError("buildReceipt sourceCommit mismatch")
    actual_tree = receipt.get("sourceTree")
    if not _is_hex(actual_tree, 40):
        raise ValueError("invalid buildReceipt sourceTree")
    if report.get("sourceTree") != actual_tree:
        raise ValueError("sourceTree mismatch")
    resolved_tree = expected_source_tree
    if resolved_tree is None and expected_source_head is not None:
        resolved_tree = _try_resolve_git_tree(expected_source_head)
    if resolved_tree is not None and actual_tree != resolved_tree:
        raise ValueError(
            f"sourceTree mismatch: expected {resolved_tree}, got {actual_tree!r}"
        )
    for key in ("bundleSha256", "probeSha256", "harnessSha256", "imageFixtureSha256"):
        if not _is_hex(receipt.get(key), 64):
            raise ValueError(f"invalid buildReceipt {key}")
    if receipt.get("dartDefine") != BUILD_DART_DEFINE:
        raise ValueError("invalid buildReceipt dartDefine")

    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("missing scenarios")
    if set(scenarios.keys()) != set(REQUIRED_SCENARIOS):
        raise ValueError(
            f"scenario key set mismatch: got {sorted(scenarios.keys())}"
        )
    for name in REQUIRED_SCENARIOS:
        if scenarios.get(name) is not True:
            raise ValueError(f"scenario failed or missing: {name}")

    details = report.get("scenarioDetails")
    if not isinstance(details, list):
        raise ValueError("missing scenarioDetails")
    seen: set[str] = set()
    for row in details:
        if not isinstance(row, dict):
            raise ValueError("scenarioDetails entry must be an object")
        name = row.get("name")
        if not isinstance(name, str) or name not in SCENARIO_LAYERS:
            raise ValueError(f"unexpected scenarioDetails entry: {name!r}")
        if name in seen:
            raise ValueError(f"duplicate scenarioDetails entry: {name}")
        seen.add(name)
        layer = row.get("coverageLayer")
        if layer not in ALLOWED_LAYERS or layer != SCENARIO_LAYERS[name]:
            raise ValueError(f"invalid coverageLayer for {name}: {layer!r}")
        if row.get("passed") is not True:
            raise ValueError(f"scenarioDetails did not pass: {name}")
        if row.get("firstFailure") is not None:
            raise ValueError(f"scenarioDetails carries firstFailure on pass: {name}")
        if name == "archive_continuity":
            obs = row.get("observations")
            if not isinstance(obs, dict) or obs.get("backupUiExposed") is not False:
                raise ValueError("archive_continuity observations.backupUiExposed must be false")
            bcount = obs.get("backupControlCount")
            if not _is_int(bcount) or bcount != 0:
                raise ValueError(
                    f"archive_continuity observations.backupControlCount must be 0, got {bcount!r}"
                )
    if seen != set(REQUIRED_SCENARIOS):
        raise ValueError(f"missing scenarioDetails entries: {sorted(set(REQUIRED_SCENARIOS) - seen)}")

    persistence = report.get("persistence")
    if not isinstance(persistence, dict):
        raise ValueError("missing persistence")

    er = persistence.get("editAndReload")
    if not isinstance(er, dict):
        raise ValueError("missing persistence.editAndReload")
    if not _is_int(er.get("recordCount")) or er.get("recordCount") != 1:
        raise ValueError("editAndReload.recordCount must be 1")
    for k in ("hasE2eText", "hasBold", "hasChecklistDone", "hasDirty"):
        if er.get(k) is not True:
            raise ValueError(f"editAndReload.{k} must be true")
    if not _is_int(er.get("tagCount")) or er.get("tagCount") != 1:
        raise ValueError("editAndReload.tagCount must be 1")
    if not _is_int(er.get("imageCount")) or er.get("imageCount") != 1:
        raise ValueError("editAndReload.imageCount must be 1")
    if not _is_int(er.get("imageRawBytes")) or not (0 < er["imageRawBytes"] <= 60000):
        raise ValueError("editAndReload.imageRawBytes out of range")
    if not _is_hex(er.get("imageSha256"), 64):
        raise ValueError("editAndReload.imageSha256 invalid")

    off = persistence.get("offlineRetry")
    if not isinstance(off, dict):
        raise ValueError("missing persistence.offlineRetry")
    for k in ("boundedFailureObserved", "lastDurableIntact", "hasRetryText", "hasChecklistDone"):
        if off.get(k) is not True:
            raise ValueError(f"offlineRetry.{k} must be true")
    if not _is_int(off.get("recordCount")) or off.get("recordCount") != 1:
        raise ValueError("offlineRetry.recordCount must be 1")
    if not _is_int(off.get("imageCount")) or off.get("imageCount") != 1:
        raise ValueError("offlineRetry.imageCount must be 1")

    cr = persistence.get("twoTabReload")
    if not isinstance(cr, dict):
        raise ValueError("missing persistence.twoTabReload")
    if not _is_int(cr.get("recordCount")) or cr.get("recordCount") != 1:
        raise ValueError("twoTabReload.recordCount must be 1")
    if cr.get("hasTabAWins") is not True or cr.get("hasTabBStale") is not False:
        raise ValueError("twoTabReload surviving record mismatch")
    if cr.get("uiReloadedTabAWins") is not True:
        raise ValueError("twoTabReload UI reload check failed")

    cc = persistence.get("twoTabSaveAsCopy")
    if not isinstance(cc, dict):
        raise ValueError("missing persistence.twoTabSaveAsCopy")
    if not _is_int(cc.get("recordCount")) or cc.get("recordCount") != 2:
        raise ValueError("twoTabSaveAsCopy.recordCount must be 2")
    if cc.get("originalHasTabAOriginal") is not True or cc.get("copyHasTabBCopy") is not True:
        raise ValueError("twoTabSaveAsCopy original/copy mismatch")

    ar = persistence.get("archiveContinuity")
    if not isinstance(ar, dict):
        raise ValueError("missing persistence.archiveContinuity")
    for k in (
        "plainAtnaVerified",
        "encryptedAtnaVerified",
        "sourceUnchanged",
        "stagingCrashPreservedPrior",
        "stagingResumeClearedMarker",
        "commitCrashEnteredCommitting",
        "commitResumeFinishedExact",
        "commitResumeClearedMarker",
        "backupEntryPreserved",
        "targetRestoredExact",
        "corruptRestoreRefused",
        "outboxGuardRefused",
        "rejectedRestorePreservedPrior",
        "uiSourceIsolationOk",
    ):
        if ar.get(k) is not True:
            raise ValueError(f"archiveContinuity.{k} must be true")
    if ar.get("backupUiExposed") is not False:
        raise ValueError("archiveContinuity.backupUiExposed must be false")
    if not _is_int(ar.get("backupControlCount")) or ar["backupControlCount"] != 0:
        raise ValueError("archiveContinuity.backupControlCount must be 0")
    if not _is_int(ar.get("exportedRawImageBytes")) or not (0 < ar["exportedRawImageBytes"] <= 60000):
        raise ValueError("archiveContinuity.exportedRawImageBytes invalid")

    fc = persistence.get("focusContinuity")
    if not isinstance(fc, dict):
        raise ValueError("missing persistence.focusContinuity")
    expected_sel = fc.get("expectedSelection")
    if not _is_valid_selection(expected_sel):
        raise ValueError(
            f"focusContinuity.expectedSelection must be 2 ordered nonnegative ints, got {expected_sel!r}"
        )
    boundaries = fc.get("boundaries")
    if not isinstance(boundaries, list) or len(boundaries) != len(HEIGHT_BOUNDARIES):
        raise ValueError("focusContinuity.boundaries length mismatch")
    for row, exp_h in zip(boundaries, HEIGHT_BOUNDARIES):
        if not isinstance(row, dict) or not _is_int(row.get("height")) or row["height"] != exp_h:
            raise ValueError(f"focusContinuity boundary height mismatch: {exp_h}")
        if row.get("activeTag") not in ("TEXTAREA", "INPUT"):
            raise ValueError(f"focusContinuity lost textarea at {exp_h}")
        if not isinstance(row.get("focusBeforeRefocus"), str) or row["focusBeforeRefocus"].strip().lower() != "body":
            raise ValueError(f"focusContinuity lost Body focus at {exp_h}")
        row_sel = row.get("selection")
        if not _is_valid_selection(row_sel) or row_sel != expected_sel:
            raise ValueError(
                f"focusContinuity selection mismatch at {exp_h}: expected {expected_sel!r}, got {row_sel!r}"
            )
        vp_top = row.get("viewportTopPx")
        vp_bottom = row.get("viewportBottomPx")
        if (
            not _is_finite_number(vp_top)
            or not _is_finite_number(vp_bottom)
            or vp_top < 0
            or vp_bottom <= vp_top
            or vp_bottom > exp_h + 1
        ):
            raise ValueError(
                f"focusContinuity invalid viewport bounds at {exp_h}: top={vp_top!r}, bottom={vp_bottom!r}"
            )
        if row.get("caretVisibleInViewport") is not True:
            raise ValueError(f"focusContinuity clipped caret at {exp_h}")
        if not _is_int(row.get("horizontalOverflowPx")) or row["horizontalOverflowPx"] != 0:
            raise ValueError(f"focusContinuity overflow at {exp_h}")
    if fc.get("hasFocusTypedText") is not True:
        raise ValueError("focusContinuity.hasFocusTypedText must be true")
    if not _is_int(fc.get("recordCount")) or fc["recordCount"] != 1:
        raise ValueError(
            f"focusContinuity.recordCount must be integer 1, got {fc.get('recordCount')!r}"
        )
    if not _is_int(fc.get("imageCount")) or fc["imageCount"] != 1:
        raise ValueError(
            f"focusContinuity.imageCount must be integer 1, got {fc.get('imageCount')!r}"
        )
    if not _is_int(fc.get("tagCount")) or fc["tagCount"] != 1:
        raise ValueError(
            f"focusContinuity.tagCount must be integer 1, got {fc.get('tagCount')!r}"
        )

    cleanup = report.get("cleanup")
    if not isinstance(cleanup, dict):
        raise ValueError("missing cleanup")
    if cleanup.get("verified") is not True:
        raise ValueError("cleanup.verified must be true")
    for k in ("leakedProcesses", "leakedTempDirs"):
        val = cleanup.get(k)
        if not _is_int(val) or val != 0:
            raise ValueError(f"cleanup.{k} must be 0, got {val!r}")
    if not _is_int(cleanup.get("spawnedProcesses")) or cleanup["spawnedProcesses"] < 1:
        raise ValueError("cleanup.spawnedProcesses must be >= 1")
    created_count = cleanup.get("disposableProfilesCreated")
    cleaned_count = cleanup.get("disposableProfilesCleaned")
    if not _is_int(created_count) or created_count < 5:
        raise ValueError("cleanup.disposableProfilesCreated must be >= 5")
    if not _is_int(cleaned_count) or cleaned_count < 0 or cleaned_count != created_count:
        raise ValueError(
            f"cleanup.disposableProfilesCleaned must equal created ({created_count}), got {cleaned_count!r}"
        )

    ext = report.get("externalIntegration")
    if not isinstance(ext, dict):
        raise ValueError("missing externalIntegration")
    if ext.get("disposableGatewayServerRan") is not False:
        raise ValueError("disposableGatewayServerRan must be false for local-only suite")
    if ext.get("c39LivePilotPending") is not True:
        raise ValueError("c39LivePilotPending must be true")

    api_calls = report.get("apiRequestCount")
    if not _is_int(api_calls) or api_calls != 0:
        raise ValueError(f"expected zero API calls, got {api_calls!r}")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be false")
    if report.get("firstFailure") is not None:
        raise ValueError("firstFailure must be null when outcome is passed")

    leaked = _walk_keys(report) & FORBIDDEN_KEYS
    if leaked:
        raise ValueError(f"forbidden keys in report: {sorted(leaked)}")
    return True


def _eval(ws: c43._CdpWs, expression: str) -> object:
    res = ws.send_json(
        "Runtime.evaluate", {"expression": expression, "returnByValue": True}
    )
    return res.get("result", {}).get("result", {}).get("value")


def _find_target_ws_by_id(dbg_port: int, target_id: str, timeout: float = 15.0) -> str:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{dbg_port}/json/list", timeout=5) as resp:
                targets = json.loads(resp.read().decode("utf-8", errors="replace"))
            for t in targets:
                if t.get("id") == target_id and isinstance(t.get("webSocketDebuggerUrl"), str):
                    return t["webSocketDebuggerUrl"]
        except Exception:
            pass
        time.sleep(0.1)
    raise RuntimeError(f"CDP target {target_id!r} not found")


def _enable_tab(ws: c43._CdpWs, scripts: tuple[str, ...] = ()) -> None:
    ws.send_json("Page.enable")
    ws.send_json("DOM.enable")
    ws.send_json("Accessibility.enable")
    for src in scripts:
        ws.send_json("Page.addScriptToEvaluateOnNewDocument", {"source": src})


def _set_vp(ws: c43._CdpWs, width: int, height: int) -> None:
    c45._set_viewport(ws, width, height, 1)


def _create_mixed_note_via_ui(
    ws: c43._CdpWs,
    *,
    title: str,
    tag: str,
    prose: str,
    check_text: str,
    check_done: bool,
    sample_png: Path,
) -> None:
    c43._require_tab(ws, "text note", max_tabs=40)
    c43._key(ws, "Enter", "Enter", 13)
    c43._wait_ax(ws, ("new text note", "add tag"))
    c43._require_textbox(ws, "title", max_tabs=40)
    ws.send_json("Input.insertText", {"text": title})
    c43._require_textbox(ws, "add tag", max_tabs=40)
    ws.send_json("Input.insertText", {"text": tag})
    c43._key(ws, "Enter", "Enter", 13)
    c43._wait_ax(ws, ("1/3 tags", tag.lower()))
    c43._require_textbox(ws, "body", max_tabs=40)
    c43._key(ws, "b", "KeyB", 66, modifiers=2)
    ws.send_json("Input.insertText", {"text": prose})
    c43._require_tab(ws, "add item", max_tabs=40)
    c43._key(ws, "Enter", "Enter", 13)
    c43._wait_ax(ws, ("item 1", "item 1 complete"))
    c43._require_textbox(ws, "item 1", max_tabs=40)
    ws.send_json("Input.insertText", {"text": check_text})
    if check_done:
        c45._click_ax_node(ws, "item 1 complete", role="checkbox")
        time.sleep(0.15)
    c43._require_tab(ws, "add image (0/3)", max_tabs=40)
    c43._key(ws, "Enter", "Enter", 13)
    c43._attach_file_via_cdp(ws, sample_png)
    c43._wait_ax(ws, ("add image (1/3)", "image added"))


def _run_proof() -> dict[str, object]:
    chrome = c43._chrome_binary()
    dart = shutil.which("dart")
    flutter = shutil.which("flutter")
    if not dart or not flutter:
        raise RuntimeError("dart and flutter executables must be on PATH")
    source_head = _resolve_source_head()
    source_tree = _resolve_source_tree(source_head)
    actual_head = _git_output(["rev-parse", "HEAD"])
    if source_head != actual_head:
        raise RuntimeError(
            f"Checkout HEAD ({actual_head}) does not match ATOMIC_WEB_SOURCE_HEAD ({source_head})"
        )
    harness_path = Path(__file__).resolve()
    chrome_ver = c43._chrome_version(chrome)
    flutter_ver = _flutter_version(flutter)

    spawned_procs: list[subprocess.Popen] = []
    created_profiles: list[Path] = []
    cleaned_profiles = 0
    leaked_temp_dirs = 0
    first_failure: dict[str, str] | None = None
    scenarios = {name: False for name in REQUIRED_SCENARIOS}
    scenario_details: list[dict[str, object]] = []
    persistence: dict[str, object] = {}
    api_hits: list[str] = []
    lock = threading.Lock()
    probe_events: dict[str, threading.Event] = {}
    probe_results: dict[str, dict[str, object]] = {}
    atna_verified: list[dict[str, object]] = []

    def get_ev(role: str) -> threading.Event:
        with lock:
            ev = probe_events.get(role)
            if ev is None:
                ev = threading.Event()
                probe_events[role] = ev
            return ev

    with c43._disposable_dir() as temp:
        app_out = temp / "offline_web"
        subprocess.run(
            [
                flutter,
                "build",
                "web",
                "--release",
                "--no-pub",
                f"--dart-define={BUILD_DART_DEFINE}",
                "-o",
                str(app_out),
            ],
            cwd=ROOT,
            check=True,
            timeout=240,
        )
        probe_js = temp / "c47_probe.js"
        subprocess.run(
            [dart, "compile", "js", "-O1", "--no-source-maps", "-o", str(probe_js), str(PROBE_ENTRY)],
            cwd=ROOT,
            check=True,
            timeout=180,
        )
        sample_png = temp / "c47_sample.png"
        c43._make_sample_png_rgba(sample_png, width=96, height=64)
        probe_bytes = probe_js.read_bytes()

        receipt = {
            "version": RECEIPT_VERSION,
            "sourceCommit": source_head,
            "sourceTree": source_tree,
            "bundleSha256": _sha256_file(app_out / "main.dart.js"),
            "probeSha256": _sha256_file(probe_js),
            "harnessSha256": _sha256_file(harness_path),
            "imageFixtureSha256": _sha256_file(sample_png),
            "dartDefine": BUILD_DART_DEFINE,
        }
        verify_build_receipt(
            receipt,
            web_dir=app_out,
            probe_js=probe_js,
            harness_path=harness_path,
            png_path=sample_png,
            expected_source_head=source_head,
            expected_source_tree=source_tree,
        )

        class Handler(BaseHTTPRequestHandler):
            def handle(self):
                try:
                    super().handle()
                except (ConnectionResetError, ConnectionAbortedError):
                    pass

            def log_message(self, *_):
                pass

            def _send(self, code: int, body: bytes, mime: str):
                self.send_response(code)
                self.send_header("Content-Type", mime)
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                parsed = urlparse(self.path)
                if parsed.path.startswith("/api/"):
                    with lock:
                        api_hits.append(parsed.path)
                    self._send(503, b'{"error":"offline_mode_blocked"}', "application/json")
                    return
                if parsed.path == "/probe.js":
                    self._send(200, probe_bytes, "text/javascript")
                    return
                if parsed.path in ("/inspect", "/seed-retry", "/seed-conflict", "/archive-roundtrip"):
                    self._send(200, b'<!doctype html><script src="/probe.js"></script>', "text/html")
                    return
                rel = parsed.path.lstrip("/") or "index.html"
                candidate = (app_out / rel).resolve()
                if not str(candidate).startswith(str(app_out.resolve())) or not candidate.is_file():
                    candidate = app_out / "index.html"
                mime = mimetypes.guess_type(candidate.name)[0] or "application/octet-stream"
                if candidate.suffix == ".js":
                    mime = "text/javascript"
                elif candidate.suffix == ".wasm":
                    mime = "application/wasm"
                self._send(200, candidate.read_bytes(), mime)

            def do_POST(self):
                parsed = urlparse(self.path)
                if parsed.path.startswith("/api/"):
                    with lock:
                        api_hits.append(parsed.path)
                    self._send(503, b'{"error":"offline_mode_blocked"}', "application/json")
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(min(length, 2_000_000)).decode("utf-8", errors="replace")
                if parsed.path == "/verify-atna":
                    try:
                        payload = json.loads(raw)
                        plain_info = _verify_single_atna_bytes(base64.b64decode(payload["plain"]))
                        enc_info = _verify_single_atna_bytes(
                            base64.b64decode(payload["encrypted"]), decrypt_key=TEST_KEY
                        )
                        with lock:
                            atna_verified.extend([plain_info, enc_info])
                        self._send(200, b"ok", "text/plain")
                    except Exception:
                        self._send(400, b"bad", "text/plain")
                    return
                if parsed.path == "/probe-done":
                    role = parse_qs(parsed.query).get("role", ["unknown"])[0]
                    payload = json.loads(raw) if raw else {}
                    with lock:
                        probe_results[role] = payload
                    get_ev(role).set()
                    self._send(200, b"{}", "application/json")
                    return
                self._send(404, b"", "text/plain")

        port = c43.free_port()
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def make_profile(tag: str) -> Path:
            p = temp / f"profile_{tag}"
            p.mkdir(parents=True, exist_ok=True)
            created_profiles.append(p)
            return p

        def launch(profile: Path, url: str, dbg_port: int | None = None) -> subprocess.Popen:
            args = [
                chrome,
                "--headless=new",
                "--disable-background-networking",
                "--no-first-run",
                "--disable-default-apps",
                "--disable-gpu",
                f"--user-data-dir={profile}",
            ]
            if dbg_port is not None:
                args.append(f"--remote-debugging-port={dbg_port}")
            args.append(url)
            proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            spawned_procs.append(proc)
            return proc

        def run_probe_standalone(profile: Path, path: str, role: str, timeout: float = 45.0) -> dict[str, object]:
            ev = get_ev(role)
            ev.clear()
            proc = launch(profile, f"http://127.0.0.1:{port}{path}?role={role}")
            try:
                if not ev.wait(timeout):
                    raise RuntimeError(f"probe {path}?role={role} timed out")
                res = probe_results.get(role, {})
                if res.get("ok") is not True:
                    raise RuntimeError(
                        f"probe {path}?role={role} failed: {res.get('type', 'unknown')} ({res.get('reason', '')})"
                    )
                return res
            finally:
                c43._stop_proc(proc)

        def run_probe_in_tab(ws: c43._CdpWs, path: str, role: str, timeout: float = 30.0) -> dict[str, object]:
            ev = get_ev(role)
            ev.clear()
            target = ws.send_json(
                "Target.createTarget",
                {"url": f"http://127.0.0.1:{port}{path}?role={role}", "background": True},
            )
            tid = target.get("result", {}).get("targetId")
            try:
                if not ev.wait(timeout):
                    raise RuntimeError(f"tab probe {path}?role={role} timed out")
                res = probe_results.get(role, {})
                if res.get("ok") is not True:
                    raise RuntimeError(
                        f"tab probe {path}?role={role} failed: {res.get('type', 'unknown')} ({res.get('reason', '')})"
                    )
                return res
            finally:
                if isinstance(tid, str) and tid:
                    ws.send_json("Target.closeTarget", {"targetId": tid})

        def record_stage(name: str, fn) -> None:
            nonlocal first_failure
            t0 = time.monotonic()
            try:
                obs = fn()
                scenarios[name] = True
                scenario_details.append({
                    "name": name,
                    "coverageLayer": SCENARIO_LAYERS[name],
                    "passed": True,
                    "elapsedMs": round((time.monotonic() - t0) * 1000.0, 2),
                    "firstFailure": None,
                    "observations": obs,
                })
            except Exception as exc:
                err_info = {
                    "stage": name,
                    "errorType": type(exc).__name__,
                    "summary": str(exc)[:240],
                }
                if first_failure is None:
                    first_failure = err_info
                scenario_details.append({
                    "name": name,
                    "coverageLayer": SCENARIO_LAYERS[name],
                    "passed": False,
                    "elapsedMs": round((time.monotonic() - t0) * 1000.0, 2),
                    "firstFailure": err_info,
                    "observations": {},
                })

        try:
            # 1. Edit and reload (compiled_ui, fresh profile P1).
            def s_edit_and_reload() -> dict[str, object]:
                prof = make_profile("s1_edit_reload")
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    try:
                        _enable_tab(ws, (c43.HOOK_FILE_INPUT_JS,))
                        ws.send_json("Page.navigate", {"url": f"http://127.0.0.1:{port}/"})
                        _set_vp(ws, 1280, 800)
                        c43._wait_ax(ws, ("offline workspace", "no local notes yet."))
                        _create_mixed_note_via_ui(
                            ws,
                            title="C47 Mixed Journey",
                            tag="#e2e",
                            prose="C47 prose line",
                            check_text="C47 checklist item",
                            check_done=True,
                            sample_png=sample_png,
                        )
                        c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws, ("saved in this browser.", "edit mixed note", "add image (1/3)"))
                        c43._key(ws, "Escape", "Escape", 27)
                        time.sleep(0.2)
                        c43._require_textbox(ws, "search notes", max_tabs=40)
                        ws.send_json("Input.insertText", {"text": "#e2e"})
                        c43._wait_ax(ws, ("results (1)", "c47 mixed journey"))
                        c43._require_tab(ws, "c47 mixed journey", max_tabs=40)
                        c43._key(ws, "Enter", "Enter", 13)
                        c43._wait_ax(ws, ("edit mixed note", "#e2e", "add image (1/3)"))
                        ws.send_json("Page.reload", {"ignoreCache": True})
                        c43._wait_ax(ws, ("offline workspace", "c47 mixed journey", "1 img"))
                        insp = run_probe_in_tab(ws, "/inspect", "s1-inspect")
                        summary = {
                            "recordCount": insp["recordCount"],
                            "hasE2eText": insp["hasE2eText"],
                            "hasBold": insp["hasBold"],
                            "hasChecklistDone": insp["hasChecklistDone"],
                            "hasDirty": insp["hasDirty"],
                            "tagCount": insp["tagCount"],
                            "imageCount": insp["imageCount"],
                            "imageRawBytes": insp["imageRawBytes"],
                            "imageSha256": insp["imageSha256"],
                        }
                        persistence["editAndReload"] = summary
                        assert summary["recordCount"] == 1
                        assert summary["hasE2eText"] is True
                        assert summary["hasBold"] is True
                        assert summary["hasChecklistDone"] is True
                        assert summary["tagCount"] == 1
                        assert summary["imageCount"] == 1
                        assert 0 < int(summary["imageRawBytes"]) <= 60000
                        return {"profile": "p1_disposable", "reloaded": True}
                    finally:
                        ws.close()
                finally:
                    c43._stop_proc(proc)

            record_stage("edit_and_reload", s_edit_and_reload)

            # 2. Offline save failure and bounded retry (compiled_ui, fresh profile P2).
            def s_offline_retry() -> dict[str, object]:
                prof = make_profile("s2_offline_retry")
                seeded = run_probe_standalone(prof, "/seed-retry", "s2-seed")
                before_digest = seeded["digest"]
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    try:
                        _enable_tab(ws, (BOUNDED_PUT_ABORT_HOOK_JS,))
                        ws.send_json("Page.navigate", {"url": f"http://127.0.0.1:{port}/"})
                        _set_vp(ws, 1280, 800)
                        c43._wait_ax(ws, ("offline workspace", "c47 retry note"))
                        c43._require_tab(ws, "c47 retry note", max_tabs=40)
                        c43._key(ws, "Enter", "Enter", 13)
                        c43._wait_ax(ws, ("edit mixed note", "#retry", "item 1 complete"))
                        c43._require_textbox(ws, "body", max_tabs=40)
                        ws.send_json("Input.insertText", {"text": " pending-retry"})
                        c45._click_ax_node(ws, "item 1 complete", role="checkbox")
                        time.sleep(0.15)
                        _eval(ws, "window.__c47FailPuts = 1")
                        c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws, ("browser storage could not complete",))
                        observed = _eval(ws, "window.__c47FailedPutsObserved")
                        during_fail = run_probe_in_tab(ws, "/inspect", "s2-during-fail")
                        last_durable_intact = (
                            during_fail["digest"] == before_digest
                            and during_fail["recordCount"] == 1
                            and during_fail["hasChecklistDone"] is False
                            and during_fail["hasRetryText"] is False
                        )
                        assert observed == 1, f"expected 1 injected abort, got {observed!r}"
                        assert last_durable_intact, "durable state mutated during failed save"
                        # Draft remains in editor; retry Ctrl+Enter without editing again.
                        assert c45._click_ax_node(ws, "body", role="textbox")
                        body_kept = c43._focused_textbox_value(ws)
                        assert "pending-retry" in body_kept.lower()
                        c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws, ("saved in this browser.",))
                        ws.send_json("Page.reload", {"ignoreCache": True})
                        c43._wait_ax(ws, ("offline workspace", "c47 retry note"))
                        after = run_probe_in_tab(ws, "/inspect", "s2-after-retry")
                        summary = {
                            "boundedFailureObserved": observed == 1,
                            "lastDurableIntact": last_durable_intact,
                            "recordCount": after["recordCount"],
                            "hasRetryText": after["hasRetryText"],
                            "hasChecklistDone": after["hasChecklistDone"],
                            "imageCount": after["imageCount"],
                        }
                        persistence["offlineRetry"] = summary
                        assert summary["recordCount"] == 1
                        assert summary["hasRetryText"] is True
                        assert summary["hasChecklistDone"] is True
                        assert summary["imageCount"] == 1
                        return {"profile": "p2_disposable", "injectedAborts": 1}
                    finally:
                        ws.close()
                finally:
                    c43._stop_proc(proc)

            record_stage("offline_save_failure_and_retry", s_offline_retry)

            # 3. Two-tab conflict + Reload newer version (shared profile P3a).
            def s_two_tab_reload() -> dict[str, object]:
                prof = make_profile("s3a_conflict_reload")
                run_probe_standalone(prof, "/seed-conflict", "s3a-seed")
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws_a = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    ws_b = None
                    tid_b = None
                    try:
                        _enable_tab(ws_a)
                        _set_vp(ws_a, 1280, 800)
                        c43._wait_ax(ws_a, ("offline workspace", "c47 conflict note"))
                        res_b = ws_a.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/"})
                        tid_b = res_b.get("result", {}).get("targetId")
                        ws_b = c43._CdpWs(_find_target_ws_by_id(dbg, tid_b))
                        _enable_tab(ws_b)
                        _set_vp(ws_b, 1280, 800)
                        c43._wait_ax(ws_b, ("offline workspace", "c47 conflict note"))

                        # Both tabs open the same revision before either writes.
                        ws_a.send_json("Page.bringToFront")
                        c43._require_tab(ws_a, "c47 conflict note", max_tabs=40)
                        c43._key(ws_a, "Enter", "Enter", 13)
                        c43._wait_ax(ws_a, ("edit mixed note", "#sync"))
                        ws_b.send_json("Page.bringToFront")
                        c43._require_tab(ws_b, "c47 conflict note", max_tabs=40)
                        c43._key(ws_b, "Enter", "Enter", 13)
                        c43._wait_ax(ws_b, ("edit mixed note", "#sync"))

                        # Tab A commits first.
                        ws_a.send_json("Page.bringToFront")
                        c43._require_textbox(ws_a, "body", max_tabs=40)
                        ws_a.send_json("Input.insertText", {"text": " tab-a-wins"})
                        c43._key(ws_a, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws_a, ("saved in this browser.",))

                        # Tab B attempts stale save.
                        ws_b.send_json("Page.bringToFront")
                        c43._require_textbox(ws_b, "body", max_tabs=40)
                        ws_b.send_json("Input.insertText", {"text": " tab-b-stale"})
                        c43._key(ws_b, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws_b, ("changed in another tab", "reload newer version", "save as copy"))

                        mid = run_probe_in_tab(ws_b, "/inspect", "s3a-mid")
                        assert mid["recordCount"] == 1 and mid["hasTabAWins"] is True and mid["hasTabBStale"] is False

                        # Recover via Reload newer version.
                        ws_b.send_json("Page.bringToFront")
                        c43._require_tab(ws_b, "reload newer version", max_tabs=40)
                        c43._key(ws_b, "Enter", "Enter", 13)
                        c43._wait_ax(ws_b, ("loaded newer version from this browser.",))
                        c43._require_textbox(ws_b, "body", max_tabs=40)
                        ui_reloaded = "tab-a-wins" in c43._focused_textbox_value(ws_b).lower()
                        ws_b.send_json("Page.reload", {"ignoreCache": True})
                        c43._wait_ax(ws_b, ("offline workspace", "c47 conflict note"))
                        after = run_probe_in_tab(ws_b, "/inspect", "s3a-after")
                        summary = {
                            "recordCount": after["recordCount"],
                            "hasTabAWins": after["hasTabAWins"],
                            "hasTabBStale": after["hasTabBStale"],
                            "uiReloadedTabAWins": ui_reloaded,
                        }
                        persistence["twoTabReload"] = summary
                        assert summary["recordCount"] == 1
                        assert summary["hasTabAWins"] is True and summary["hasTabBStale"] is False
                        assert ui_reloaded is True
                        return {"profile": "p3a_shared_two_tabs", "recovery": "reload_newer"}
                    finally:
                        if ws_b is not None:
                            ws_b.close()
                        if isinstance(tid_b, str) and tid_b:
                            try:
                                ws_a.send_json("Target.closeTarget", {"targetId": tid_b})
                            except Exception:
                                pass
                        ws_a.close()
                finally:
                    c43._stop_proc(proc)

            record_stage("two_tab_conflict_reload", s_two_tab_reload)

            # 4. Two-tab conflict + Save as copy (shared profile P3b).
            def s_two_tab_copy() -> dict[str, object]:
                prof = make_profile("s3b_conflict_copy")
                run_probe_standalone(prof, "/seed-conflict", "s3b-seed")
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws_a = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    ws_b = None
                    tid_b = None
                    try:
                        _enable_tab(ws_a)
                        _set_vp(ws_a, 1280, 800)
                        c43._wait_ax(ws_a, ("offline workspace", "c47 conflict note"))
                        res_b = ws_a.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/"})
                        tid_b = res_b.get("result", {}).get("targetId")
                        ws_b = c43._CdpWs(_find_target_ws_by_id(dbg, tid_b))
                        _enable_tab(ws_b)
                        _set_vp(ws_b, 1280, 800)
                        c43._wait_ax(ws_b, ("offline workspace", "c47 conflict note"))

                        ws_a.send_json("Page.bringToFront")
                        c43._require_tab(ws_a, "c47 conflict note", max_tabs=40)
                        c43._key(ws_a, "Enter", "Enter", 13)
                        c43._wait_ax(ws_a, ("edit mixed note", "#sync"))
                        ws_b.send_json("Page.bringToFront")
                        c43._require_tab(ws_b, "c47 conflict note", max_tabs=40)
                        c43._key(ws_b, "Enter", "Enter", 13)
                        c43._wait_ax(ws_b, ("edit mixed note", "#sync"))

                        ws_a.send_json("Page.bringToFront")
                        c43._require_textbox(ws_a, "body", max_tabs=40)
                        ws_a.send_json("Input.insertText", {"text": " tab-a-original"})
                        c43._key(ws_a, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws_a, ("saved in this browser.",))

                        ws_b.send_json("Page.bringToFront")
                        c43._require_textbox(ws_b, "body", max_tabs=40)
                        ws_b.send_json("Input.insertText", {"text": " tab-b-copy"})
                        c43._key(ws_b, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws_b, ("changed in another tab", "save as copy"))

                        c43._require_tab(ws_b, "save as copy", max_tabs=40)
                        c43._key(ws_b, "Enter", "Enter", 13)
                        c43._wait_ax(ws_b, ("saved as a copy in this browser.",))
                        ws_b.send_json("Page.reload", {"ignoreCache": True})
                        c43._wait_ax(ws_b, ("offline workspace", "notes (2)"))
                        after = run_probe_in_tab(ws_b, "/inspect", "s3b-after")
                        summary = {
                            "recordCount": after["recordCount"],
                            "originalHasTabAOriginal": after["originalHasTabAOriginal"],
                            "copyHasTabBCopy": after["copyHasTabBCopy"],
                        }
                        persistence["twoTabSaveAsCopy"] = summary
                        assert summary["recordCount"] == 2
                        assert summary["originalHasTabAOriginal"] is True
                        assert summary["copyHasTabBCopy"] is True
                        return {"profile": "p3b_shared_two_tabs", "recovery": "save_as_copy"}
                    finally:
                        if ws_b is not None:
                            ws_b.close()
                        if isinstance(tid_b, str) and tid_b:
                            try:
                                ws_a.send_json("Target.closeTarget", {"targetId": tid_b})
                            except Exception:
                                pass
                        ws_a.close()
                finally:
                    c43._stop_proc(proc)

            record_stage("two_tab_conflict_save_as_copy", s_two_tab_copy)

            # 5. Archive continuity (browser_adapter + compiled_ui post-check, fresh profile P4).
            def s_archive_continuity() -> dict[str, object]:
                prof = make_profile("s4_archive")
                with lock:
                    atna_verified.clear()
                res = run_probe_standalone(prof, "/archive-roundtrip", "s4-archive", timeout=90.0)
                with lock:
                    plain_ok = any(x.get("encrypted") is False for x in atna_verified)
                    enc_ok = any(x.get("encrypted") is True for x in atna_verified)

                # Confirm what the compiled browser UI actually opens afterward (source namespace isolated from target).
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    try:
                        _enable_tab(ws)
                        _set_vp(ws, 1280, 800)
                        ui_ax = c43._wait_ax(ws, ("offline workspace", "c47 archive mixed", "notes (1)", "1 img"))
                        ui_isolation_ok = "device only" not in ui_ax and "pending guard note" not in ui_ax
                        backup_terms = ("export", "import", "restore", "backup", "archive")
                        backup_controls = [
                            node
                            for node in c43._ax_nodes(ws)
                            if c45._node_role(node) in ("button", "link", "menuitem", "switch", "tab")
                            and "c47 archive mixed" not in c45._node_name(node).lower()
                            and any(term in c45._node_name(node).lower() for term in backup_terms)
                        ]
                        backup_control_count = len(backup_controls)
                        backup_ui_exposed = backup_control_count > 0
                    finally:
                        ws.close()
                finally:
                    c43._stop_proc(proc)

                summary = {
                    "plainAtnaVerified": plain_ok,
                    "encryptedAtnaVerified": enc_ok,
                    "sourceUnchanged": res["sourceUnchanged"] is True,
                    "stagingCrashPreservedPrior": res["stagingCrashPreservedPrior"] is True,
                    "stagingResumeClearedMarker": res["stagingResumeClearedMarker"] is True,
                    "commitCrashEnteredCommitting": res["commitCrashEnteredCommitting"] is True,
                    "commitResumeFinishedExact": res["commitResumeFinishedExact"] is True,
                    "commitResumeClearedMarker": res["commitResumeClearedMarker"] is True,
                    "backupEntryPreserved": res["backupEntryPreserved"] is True,
                    "targetRestoredExact": res["targetRestoredExact"] is True,
                    "corruptRestoreRefused": res["corruptRestoreRefused"] is True,
                    "outboxGuardRefused": res["outboxGuardRefused"] is True,
                    "rejectedRestorePreservedPrior": res["rejectedRestorePreservedPrior"] is True,
                    "uiSourceIsolationOk": ui_isolation_ok,
                    "backupUiExposed": backup_ui_exposed,
                    "backupControlCount": backup_control_count,
                    "exportedRawImageBytes": res["exportedRawImageBytes"],
                }
                persistence["archiveContinuity"] = summary
                for k, v in summary.items():
                    if k == "exportedRawImageBytes":
                        continue
                    if k == "backupUiExposed":
                        assert v is False, "backup control unexpectedly exposed in UI"
                    elif k == "backupControlCount":
                        assert v == 0, f"expected 0 backup controls, got {v!r}"
                    else:
                        assert v is True, f"archive check failed: {k}={v!r}"
                assert 0 < int(summary["exportedRawImageBytes"]) <= 60000
                return {
                    "profile": "p4_disposable",
                    "backupUiExposed": backup_ui_exposed,
                    "backupControlCount": backup_control_count,
                }

            record_stage("archive_continuity", s_archive_continuity)

            # 6. Focus and draft continuity across 1024px 260/259 boundary (compiled_ui, fresh profile P5).
            def s_focus_continuity() -> dict[str, object]:
                prof = make_profile("s5_focus")
                dbg = c43.free_port()
                proc = launch(prof, f"http://127.0.0.1:{port}/", dbg)
                try:
                    c43.wait_cdp(dbg)
                    ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                    try:
                        _enable_tab(ws, (c43.HOOK_FILE_INPUT_JS,))
                        ws.send_json("Page.navigate", {"url": f"http://127.0.0.1:{port}/"})
                        _set_vp(ws, 1280, 800)
                        c43._wait_ax(ws, ("offline workspace", "no local notes yet."))
                        _create_mixed_note_via_ui(
                            ws,
                            title="C47 Focus Note",
                            tag="#focus",
                            prose="C47 focus draft",
                            check_text="Keep focus",
                            check_done=False,
                            sample_png=sample_png,
                        )
                        c43._require_textbox(ws, "body", max_tabs=40)
                        c43._key(ws, "ArrowLeft", "ArrowLeft", 37)
                        c43._key(ws, "ArrowLeft", "ArrowLeft", 37)
                        time.sleep(0.15)
                        sel_before = c45._selection_tuple(ws)
                        assert sel_before is not None

                        boundaries: list[dict[str, object]] = []
                        for h in HEIGHT_BOUNDARIES:
                            _set_vp(ws, 1024, h)
                            time.sleep(0.35)
                            ov = c45._horizontal_overflow_px(ws)
                            focus_now = c43._focused_ax_name(ws).lower()
                            metrics = c45._editor_viewport_metrics(
                                ws, expected_selection=sel_before
                            )
                            boundaries.append({
                                "height": h,
                                "activeTag": metrics["activeTag"],
                                "focusBeforeRefocus": focus_now,
                                "selection": metrics["selection"],
                                "viewportTopPx": metrics["viewportTopPx"],
                                "viewportBottomPx": metrics["viewportBottomPx"],
                                "caretVisibleInViewport": metrics["caretVisibleInViewport"],
                                "horizontalOverflowPx": ov,
                            })
                            assert metrics["activeTag"] in ("TEXTAREA", "INPUT")
                            assert focus_now.strip().lower() == "body"
                            assert metrics["selection"] == sel_before
                            assert metrics["caretVisibleInViewport"] is True
                            assert ov == 0

                        # Type without refocusing or clicking, save, hard reload, inspect.
                        ws.send_json("Input.insertText", {"text": "!"})
                        time.sleep(0.15)
                        assert "c47 focus dra!ft" in c43._focused_textbox_value(ws).lower()
                        c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                        c43._wait_ax(ws, ("saved in this browser.",))
                        ws.send_json("Page.reload", {"ignoreCache": True})
                        c43._wait_ax(ws, ("offline workspace", "c47 focus note"))
                        after = run_probe_in_tab(ws, "/inspect", "s5-after")
                        summary = {
                            "expectedSelection": sel_before,
                            "boundaries": boundaries,
                            "recordCount": after["recordCount"],
                            "hasFocusTypedText": after["hasFocusTypedText"],
                            "imageCount": after["imageCount"],
                            "tagCount": after["tagCount"],
                        }
                        persistence["focusContinuity"] = summary
                        assert summary["recordCount"] == 1
                        assert summary["hasFocusTypedText"] is True
                        return {"profile": "p5_disposable", "boundaryCount": len(boundaries)}
                    finally:
                        ws.close()
                finally:
                    c43._stop_proc(proc)

            record_stage("focus_and_draft_continuity", s_focus_continuity)

            with lock:
                api_count = len(api_hits)
            zero_ok = api_count == 0
            scenarios["zero_api_calls"] = zero_ok
            scenario_details.append({
                "name": "zero_api_calls",
                "coverageLayer": SCENARIO_LAYERS["zero_api_calls"],
                "passed": zero_ok,
                "elapsedMs": 0.0,
                "firstFailure": None if zero_ok else {
                    "stage": "zero_api_calls",
                    "errorType": "AssertionError",
                    "summary": f"observed {api_count} /api/* calls",
                },
                "observations": {"apiRequestCount": api_count},
            })
        finally:
            server.shutdown()
            server.server_close()
            for proc in spawned_procs:
                try:
                    c43._stop_proc(proc)
                except Exception:
                    pass
            for prof in created_profiles:
                try:
                    if prof.exists():
                        shutil.rmtree(prof, ignore_errors=False)
                    cleaned_profiles += 1
                except Exception:
                    leaked_temp_dirs += 1

    leaked_procs = sum(1 for p in spawned_procs if p.poll() is None)
    cleanup_verified = (
        leaked_procs == 0
        and leaked_temp_dirs == 0
        and cleaned_profiles == len(created_profiles)
    )
    all_passed = all(scenarios.values()) and cleanup_verified and first_failure is None

    report: dict[str, object] = {
        "version": 1,
        "scope": "Real headless Chromium C47 end-to-end sequence suite (offline/local + browser adapter)",
        "sourceHead": source_head,
        "sourceTree": source_tree,
        "buildReceipt": receipt,
        "outcome": "passed" if all_passed else "failed",
        "chromeVersion": chrome_ver,
        "flutterVersion": flutter_ver,
        "apiRequestCount": len(api_hits),
        "cloudEnabled": False,
        "coldUncachedUrlSupported": False,
        "firstFailure": first_failure,
        "scenarios": scenarios,
        "scenarioDetails": scenario_details,
        "persistence": persistence,
        "cleanup": {
            "verified": cleanup_verified,
            "spawnedProcesses": len(spawned_procs),
            "leakedProcesses": leaked_procs,
            "disposableProfilesCreated": len(created_profiles),
            "disposableProfilesCleaned": cleaned_profiles,
            "leakedTempDirs": leaked_temp_dirs,
        },
        "externalIntegration": {
            "disposableGatewayServerRan": False,
            "pinnedGatewayMain": PINNED_GATEWAY_MAIN,
            "pinnedServerMain": PINNED_SERVER_MAIN,
            "missingPrerequisite": "MongoDB replica set (MONGODB_URI) for Atomic-Notes-Server-V0.3/tests/clientFixture.ts; neither mongod nor docker is installed on this host.",
            "standaloneGatewayCommand": "npm test (Atomic-Notes-WebApp-Server-V0.3 @ 5eb5df26, mocked upstream)",
            "c39LivePilotPending": True,
            "mockOnlyBrowserSequences": False,
        },
    }
    if not all_passed:
        print(json.dumps(report, indent=2), file=sys.stderr)
    verify_report(
        report,
        expected_source_head=source_head,
        expected_source_tree=source_tree,
    )
    return report


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", default=str(REPORT_PATH))
    args = parser.parse_args()
    out_path = Path(args.output)
    report = _run_proof()
    out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out_path} ({report['outcome']})")
    return 0 if report["outcome"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
