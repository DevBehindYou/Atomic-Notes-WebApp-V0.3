"""Real headless Chromium accessibility and responsive proof for C45.

Compiles `lib/main.dart` with `--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true`
(zero production instrumentation), blocks all `/api/*` requests (503), seeds a
deterministic local workspace containing a mixed note (2 prose blocks,
checklist, tag, 1 JPEG), plain note, legacy checklist, locked sentinel, and
unsupported v3 note, and verifies:

1. Header `heading` AX role, Shortcuts dialog keyboard open/Escape close,
   single non-duplicated narrow Shortcuts accessible name, and focus return.
2. Keyboard traversal skipping locked sentinel and unsupported v3 note;
   protected sentinel content absent from the AX tree.
3. Chromium AX tree exposes accessible switch names (`Pinned`, `Important`) +
   checked state, distinct prose block controls (`Move Body up` / `Move Text 2
   up`), and a single view/zoom button target per image.
4. Dirty mixed-note edit (with matching query `A11y Mixed` active!) survives
   resizing across 1280 -> 840 -> 839 -> 480 -> 479 -> 390 -> 320 -> 640x360 ->
   640x400 (200% zoom proxy, labeled as proxy) -> 1280, checks horizontal
   overflow, active query visibility, focus-before-refocus, text selection,
   saves via Ctrl+Enter, survives hard reload, and matches `/inspect`.
5. Image viewer opens via keyboard, zooms in, resets via accessible
   `Reset zoom` button, closes via Escape with focus restoration, and
   `Remove image` defaults to `Cancel` (Escape cancels while keeping image).
6. Empty search renders `No matching notes.`; IDB write counter + `/digest`
   prove zero storage writes during search, filter, and image viewing.
7. `prefers-reduced-motion: reduce` media emulation matches `matchMedia`, shows
   static accessible `'Refreshing local notes…'` status during a delayed Refresh
   read, and emits zero `progressbar` AX nodes.
8. Zero API requests, `cloudEnabled: false`, and strict source/tree/SHA-256
   build provenance bound before running.

Never stores raw note text, image bytes, or browser profiles. Native desktop
browser zoom (Ctrl+Plus UI zoom) and manual screen-reader speech output are
explicitly reported as unverified manual checks.
"""
from __future__ import annotations

import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
import run_browser_c43_editor_proof as c43  # noqa: E402

PROBE_ENTRY = ROOT / "tool" / "c45_seed_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c45-a11y-proof.json"
BUILD_DART_DEFINE = "ATOMIC_WEB_OFFLINE_WORKSPACE=true"
RECEIPT_VERSION = 1

REQUIRED_SCENARIOS = (
    "header_heading_role_and_shortcuts",
    "keyboard_walkthrough_and_locked_skip",
    "switches_and_block_action_names",
    "responsive_breakpoints_and_zoom_proxy",
    "image_viewer_escape_and_remove_cancel",
    "empty_search_and_zero_writes",
    "reduced_motion_emulation",
    "zero_api_calls",
)

REQUIRED_VIEWPORTS = (
    ("1280x800", 1280, 800, 1, False),
    ("840x800", 840, 800, 1, False),
    ("839x800", 839, 800, 1, False),
    ("480x800", 480, 800, 1, False),
    ("479x800", 479, 800, 1, False),
    ("390x844", 390, 844, 1, False),
    ("320x568", 320, 568, 1, False),
    ("640x360", 640, 360, 1, False),
    ("640x400_zoom200_proxy", 640, 400, 2, True),
)

REQUIRED_HEIGHT_BOUNDARIES = (800, 500, 260, 259, 150, 500, 800)

REQUIRED_PERSISTENCE_BOOLS = (
    "mixedHasEditedDraft",
    "mixedChecklistDone",
    "lockedPreserved",
    "v3Preserved",
)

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
})

IDB_INSTRUMENT_JS = """
(() => {
  window.__c45IdbWrites = 0;
  window.__c45ReadDelayMs = 0;
  const origPut = IDBObjectStore.prototype.put;
  const origAdd = IDBObjectStore.prototype.add;
  const origDel = IDBObjectStore.prototype.delete;
  const origClr = IDBObjectStore.prototype.clear;
  IDBObjectStore.prototype.put = function(...args) { window.__c45IdbWrites++; return origPut.apply(this, args); };
  IDBObjectStore.prototype.add = function(...args) { window.__c45IdbWrites++; return origAdd.apply(this, args); };
  IDBObjectStore.prototype.delete = function(...args) { window.__c45IdbWrites++; return origDel.apply(this, args); };
  IDBObjectStore.prototype.clear = function(...args) { window.__c45IdbWrites++; return origClr.apply(this, args); };
  const desc = Object.getOwnPropertyDescriptor(IDBTransaction.prototype, 'oncomplete');
  if (desc && desc.set) {
    Object.defineProperty(IDBTransaction.prototype, 'oncomplete', {
      configurable: true,
      get() { return desc.get ? desc.get.call(this) : null; },
      set(fn) {
        if (typeof fn === 'function' && this.mode === 'readonly' && window.__c45ReadDelayMs > 0) {
          const delay = window.__c45ReadDelayMs;
          const self = this;
          return desc.set.call(this, (ev) => setTimeout(() => fn.call(self, ev), delay));
        }
        return desc.set.call(this, fn);
      },
    });
  }
})()
"""


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _is_hex(value: object, length: int) -> bool:
    if not isinstance(value, str) or len(value) != length:
        return False
    return all(c in "0123456789abcdefABCDEF" for c in value)


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _git_output(args: list[str]) -> str:
    return subprocess.check_output(
        ["git", *args], cwd=ROOT, text=True, timeout=10
    ).strip()


def _resolve_source_head() -> str:
    env_sha = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
    if env_sha:
        return env_sha
    return _git_output(["rev-parse", "HEAD"])


def _resolve_source_tree(commit: str | None = None) -> str:
    ref = f"{commit}^{{tree}}" if commit else "HEAD^{tree}"
    return _git_output(["rev-parse", ref])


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


def _make_receipt(
    *,
    web_dir: Path,
    probe_js: Path,
    harness_path: Path,
    source_head: str,
    source_tree: str,
) -> dict[str, object]:
    return {
        "version": RECEIPT_VERSION,
        "sourceCommit": source_head,
        "sourceTree": source_tree,
        "bundleSha256": _sha256_file(web_dir / "main.dart.js"),
        "probeSha256": _sha256_file(probe_js),
        "harnessSha256": _sha256_file(harness_path),
        "dartDefine": BUILD_DART_DEFINE,
    }


def verify_build_receipt(
    receipt: object,
    *,
    web_dir: Path,
    probe_js: Path,
    harness_path: Path,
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
    if _sha256_file(web_dir / "main.dart.js") != receipt.get("bundleSha256"):
        raise ValueError("bundleSha256 mismatch")
    if _sha256_file(probe_js) != receipt.get("probeSha256"):
        raise ValueError("probeSha256 mismatch")
    if _sha256_file(harness_path) != receipt.get("harnessSha256"):
        raise ValueError("harnessSha256 mismatch")
    return receipt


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


def _require_str_contains(ax: dict[str, object], key: str, needle: str) -> None:
    val = ax.get(key)
    if not isinstance(val, str) or needle.lower() not in val.lower():
        raise ValueError(f"axSummary.{key} must contain {needle!r}, got {val!r}")


def verify_report(
    report: object,
    *,
    expected_source_head: str | None = None,
    expected_source_tree: str | None = None,
) -> bool:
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
    top_tree = report.get("sourceTree")
    if top_tree != actual_tree:
        raise ValueError(f"sourceTree mismatch: top={top_tree!r}, receipt={actual_tree!r}")
    resolved_tree = expected_source_tree
    if resolved_tree is None and expected_source_head is not None:
        resolved_tree = _try_resolve_git_tree(expected_source_head)
    if resolved_tree is not None and actual_tree != resolved_tree:
        raise ValueError(
            f"sourceTree mismatch: expected {resolved_tree}, got {actual_tree!r}"
        )
    for key in ("bundleSha256", "probeSha256", "harnessSha256"):
        if not _is_hex(receipt.get(key), 64):
            raise ValueError(f"invalid buildReceipt {key}")
    if receipt.get("dartDefine") != BUILD_DART_DEFINE:
        raise ValueError("invalid buildReceipt dartDefine")

    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("missing scenarios")
    for name in REQUIRED_SCENARIOS:
        if scenarios.get(name) is not True:
            raise ValueError(f"scenario failed or missing: {name}")

    viewports = report.get("viewportMatrix")
    if not isinstance(viewports, list):
        raise ValueError("missing viewportMatrix")
    expected_map = {
        label: (width, height, dpr, is_proxy)
        for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS
    }
    seen_labels: set[str] = set()
    for entry in viewports:
        if not isinstance(entry, dict):
            raise ValueError("viewport entry must be an object")
        label = entry.get("label")
        if not isinstance(label, str) or label not in expected_map:
            raise ValueError(f"unexpected viewport entry: {label!r}")
        if label in seen_labels:
            raise ValueError(f"duplicate viewport entry: {label}")
        seen_labels.add(label)
        width, height, dpr, is_proxy = expected_map[label]
        if not _is_int(entry.get("width")) or entry.get("width") != width:
            raise ValueError(f"viewport width mismatch for {label}")
        if not _is_int(entry.get("height")) or entry.get("height") != height:
            raise ValueError(f"viewport height mismatch for {label}")
        if not _is_int(entry.get("deviceScaleFactor")) or entry.get("deviceScaleFactor") != dpr:
            raise ValueError(f"viewport dpr mismatch for {label}")
        if entry.get("zoomProxy") is not is_proxy:
            raise ValueError(f"viewport zoomProxy flag mismatch for {label}")
        if entry.get("passed") is not True:
            raise ValueError(f"viewport did not pass: {label}")
        if entry.get("activeQueryVisible") is not True:
            raise ValueError(f"viewport activeQueryVisible must be true for {label}")
        overflow = entry.get("horizontalOverflowPx")
        if not _is_int(overflow) or overflow != 0:
            raise ValueError(f"viewport horizontalOverflowPx must be 0 for {label}, got {overflow!r}")
        focus_before = entry.get("focusBeforeRefocus")
        if not isinstance(focus_before, str) or focus_before.strip().lower() != "body":
            raise ValueError(
                f"viewport focusBeforeRefocus must be 'body' for {label}, got {focus_before!r}"
            )
        if entry.get("caretVisibleInViewport") is not True:
            raise ValueError(
                f"viewport caretVisibleInViewport must be true for {label}, got {entry.get('caretVisibleInViewport')!r}"
            )
        sel = entry.get("selectionBeforeRefocus")
        if (
            not isinstance(sel, list)
            or len(sel) != 2
            or not all(_is_int(x) and x >= 0 for x in sel)
        ):
            raise ValueError(
                f"viewport selectionBeforeRefocus must be 2 non-negative ints for {label}, got {sel!r}"
            )
    if seen_labels != set(expected_map):
        missing = sorted(set(expected_map) - seen_labels)
        raise ValueError(f"missing viewport entries: {missing}")

    boundaries = report.get("heightBoundaryMatrix")
    if not isinstance(boundaries, list) or len(boundaries) != len(REQUIRED_HEIGHT_BOUNDARIES):
        raise ValueError(
            f"heightBoundaryMatrix must contain {len(REQUIRED_HEIGHT_BOUNDARIES)} entries"
        )
    for entry, exp_h in zip(boundaries, REQUIRED_HEIGHT_BOUNDARIES):
        if not isinstance(entry, dict):
            raise ValueError("heightBoundaryMatrix entry must be an object")
        if not _is_int(entry.get("width")) or entry.get("width") != 1024:
            raise ValueError(f"heightBoundaryMatrix width must be 1024, got {entry.get('width')!r}")
        if not _is_int(entry.get("height")) or entry.get("height") != exp_h:
            raise ValueError(
                f"heightBoundaryMatrix height mismatch: expected {exp_h}, got {entry.get('height')!r}"
            )
        active_tag = entry.get("activeTag")
        if not isinstance(active_tag, str) or active_tag.upper() not in ("TEXTAREA", "INPUT"):
            raise ValueError(
                f"heightBoundaryMatrix activeTag must be TEXTAREA/INPUT at {exp_h}, got {active_tag!r}"
            )
        focus_b = entry.get("focusBeforeRefocus")
        if not isinstance(focus_b, str) or focus_b.strip().lower() != "body":
            raise ValueError(
                f"heightBoundaryMatrix focusBeforeRefocus must be 'body' at {exp_h}, got {focus_b!r}"
            )
        sel_b = entry.get("selection")
        if (
            not isinstance(sel_b, list)
            or len(sel_b) != 2
            or not all(_is_int(x) and x >= 0 for x in sel_b)
        ):
            raise ValueError(
                f"heightBoundaryMatrix selection must be 2 non-negative ints at {exp_h}, got {sel_b!r}"
            )
        if entry.get("caretVisibleInViewport") is not True:
            raise ValueError(
                f"heightBoundaryMatrix caretVisibleInViewport must be true at {exp_h}"
            )
        ov_b = entry.get("horizontalOverflowPx")
        if not _is_int(ov_b) or ov_b != 0:
            raise ValueError(
                f"heightBoundaryMatrix horizontalOverflowPx must be 0 at {exp_h}, got {ov_b!r}"
            )
        vp_top = entry.get("viewportTopPx")
        vp_bottom = entry.get("viewportBottomPx")
        if (
            not isinstance(vp_top, (int, float))
            or isinstance(vp_top, bool)
            or not isinstance(vp_bottom, (int, float))
            or isinstance(vp_bottom, bool)
            or vp_top < 0
            or vp_bottom <= vp_top
            or vp_bottom > exp_h + 1
        ):
            raise ValueError(
                f"heightBoundaryMatrix invalid viewport bounds at {exp_h}: top={vp_top!r}, bottom={vp_bottom!r}"
            )

    ax = report.get("axSummary")
    if not isinstance(ax, dict):
        raise ValueError("missing axSummary")
    for bool_key in (
        "headerHeadingRoleFound",
        "lockedLeakFree",
        "pinnedSwitchFound",
        "importantSwitchFound",
        "viewerZoomedIn",
        "viewerResetToFit",
        "removeCancelFocused",
        "removeCancelPreservedImage",
        "bodyValueCapturedBeforeResize",
        "bodyRetainedAfterResize",
        "bodySelectionPreservedAfterResize",
        "fixedWidth260To259Passed",
        "postResizeTypedCharPersisted",
        "activeQueryPreservedDuringResize",
        "searchAndViewDigestUnchanged",
        "reducedMotionQueryMatches",
        "reducedMotionBusyLabelVisible",
        "reducedMotionProgressRoleAbsent",
    ):
        if ax.get(bool_key) is not True:
            raise ValueError(f"axSummary.{bool_key} must be true, got {ax.get(bool_key)!r}")
    pinned_checked = ax.get("pinnedSwitchChecked")
    if pinned_checked is not True and pinned_checked != "true":
        raise ValueError(f"axSummary.pinnedSwitchChecked invalid: {pinned_checked!r}")
    if not _is_int(ax.get("imageButtonCount")) or ax.get("imageButtonCount") != 1:
        raise ValueError(f"axSummary.imageButtonCount must be 1, got {ax.get('imageButtonCount')!r}")
    if not _is_int(ax.get("searchAndViewWriteCount")) or ax.get("searchAndViewWriteCount") != 0:
        raise ValueError(
            f"axSummary.searchAndViewWriteCount must be 0, got {ax.get('searchAndViewWriteCount')!r}"
        )
    _require_str_contains(ax, "focusAfterDesktopHelp", "shortcuts")
    _require_str_contains(ax, "focusAfterNarrowHelp", "keyboard shortcuts")
    narrow_name = ax.get("narrowShortcutsAxName")
    if not isinstance(narrow_name, str) or narrow_name.strip().lower() != "keyboard shortcuts":
        raise ValueError(
            f"axSummary.narrowShortcutsAxName must equal 'keyboard shortcuts', got {narrow_name!r}"
        )
    _require_str_contains(ax, "endFocus", "a11y checklist note")
    _require_str_contains(ax, "homeFocus", "a11y mixed note")
    _require_str_contains(ax, "focusAfterViewer", "activate to view and zoom")
    focus_after_resize = ax.get("focusBeforeRefocusAfterResize")
    if not isinstance(focus_after_resize, str) or focus_after_resize.strip().lower() != "body":
        raise ValueError(
            f"axSummary.focusBeforeRefocusAfterResize must be 'body', got {focus_after_resize!r}"
        )

    persistence = report.get("persistenceSummary")
    if not isinstance(persistence, dict):
        raise ValueError("missing persistenceSummary")
    for bool_key in REQUIRED_PERSISTENCE_BOOLS:
        if persistence.get(bool_key) is not True:
            raise ValueError(
                f"persistenceSummary.{bool_key} must be true, got {persistence.get(bool_key)!r}"
            )
    if not _is_int(persistence.get("mixedImageCount")) or persistence.get("mixedImageCount") != 1:
        raise ValueError("persistenceSummary.mixedImageCount must be 1")
    if not _is_int(persistence.get("mixedTagCount")) or persistence.get("mixedTagCount") != 1:
        raise ValueError("persistenceSummary.mixedTagCount must be 1")

    api_calls = report.get("apiRequestCount")
    if not _is_int(api_calls) or api_calls != 0:
        raise ValueError(f"expected zero API calls, got {api_calls!r}")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be false")
    leaked = _walk_keys(report) & FORBIDDEN_KEYS
    if leaked:
        raise ValueError(f"forbidden keys in report: {sorted(leaked)}")
    return True


def _node_prop(node: dict[str, object], prop_name: str) -> object:
    props = node.get("properties")
    if not isinstance(props, list):
        return None
    for prop in props:
        if isinstance(prop, dict) and prop.get("name") == prop_name:
            val = prop.get("value")
            if isinstance(val, dict):
                return val.get("value")
    return None


def _node_role(node: dict[str, object]) -> str:
    role = node.get("role")
    return str(role.get("value", "")).lower() if isinstance(role, dict) else ""


def _node_name(node: dict[str, object]) -> str:
    entry = node.get("name")
    return str(entry.get("value", "")).strip() if isinstance(entry, dict) else ""


def _find_ax_node(
    ws: c43._CdpWs,
    needle: str,
    *,
    role: str | None = None,
) -> dict[str, object] | None:
    target = needle.lower()
    for node in c43._ax_nodes(ws):
        if role and _node_role(node) != role.lower():
            continue
        if target in _node_name(node).lower():
            return node
    return None


def _click_ax_node(ws: c43._CdpWs, needle: str, *, role: str | None = None) -> bool:
    ws.send_json("Runtime.evaluate", {"expression": c43.ENABLE_SEMANTICS_JS, "returnByValue": True})
    node = _find_ax_node(ws, needle, role=role)
    if node is None:
        return False
    backend_id = node.get("backendDOMNodeId")
    if not isinstance(backend_id, int):
        return False
    ws.send_json("DOM.scrollIntoViewIfNeeded", {"backendNodeId": backend_id})
    time.sleep(0.1)
    box_res = ws.send_json("DOM.getBoxModel", {"backendNodeId": backend_id})
    model = box_res.get("result", {}).get("model")
    if not isinstance(model, dict) or not isinstance(model.get("content"), list):
        ws.send_json("DOM.focus", {"backendNodeId": backend_id})
        time.sleep(0.1)
        c43._key(ws, "Enter", "Enter", 13)
        return True
    quad = model["content"]
    cx = (quad[0] + quad[2] + quad[4] + quad[6]) / 4.0
    cy = (quad[1] + quad[3] + quad[5] + quad[7]) / 4.0
    ws.send_json("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": cx, "y": cy})
    ws.send_json(
        "Input.dispatchMouseEvent",
        {"type": "mousePressed", "x": cx, "y": cy, "button": "left", "clickCount": 1},
    )
    ws.send_json(
        "Input.dispatchMouseEvent",
        {"type": "mouseReleased", "x": cx, "y": cy, "button": "left", "clickCount": 1},
    )
    time.sleep(0.2)
    return True


def _type_text(ws: c43._CdpWs, text: str) -> None:
    ws.send_json("Input.insertText", {"text": text})
    time.sleep(0.15)


def _eval_value(ws: c43._CdpWs, expression: str) -> object:
    res = ws.send_json(
        "Runtime.evaluate",
        {"expression": expression, "returnByValue": True},
    )
    return res.get("result", {}).get("result", {}).get("value")


def _selection_tuple(ws: c43._CdpWs) -> list[int] | None:
    val = _eval_value(
        ws,
        """(() => {
          const el = document.activeElement;
          if (!el || typeof el.selectionStart !== 'number') return null;
          return [el.selectionStart, el.selectionEnd];
        })()""",
    )
    if isinstance(val, list) and len(val) == 2 and all(_is_int(x) for x in val):
        return val
    return None


def _horizontal_overflow_px(ws: c43._CdpWs) -> int:
    val = _eval_value(
        ws,
        "Math.max(0, Math.round(document.documentElement.scrollWidth - document.documentElement.clientWidth))",
    )
    return int(val) if isinstance(val, (int, float)) and not isinstance(val, bool) else -1


def _set_viewport(ws: c43._CdpWs, width: int, height: int, dpr: int = 1) -> None:
    ws.send_json(
        "Emulation.setDeviceMetricsOverride",
        {
            "width": width,
            "height": height,
            "deviceScaleFactor": dpr,
            "mobile": width < 600,
        },
    )
    time.sleep(0.3)
    ws.send_json(
        "Runtime.evaluate",
        {"expression": c43.ENABLE_SEMANTICS_JS, "returnByValue": True},
    )


def _editor_viewport_metrics(
    ws: c43._CdpWs,
    *,
    expected_selection: list[int] | None,
) -> dict[str, object]:
    """Read active editor focus, selection, caret band, and real scroll viewport before any recovery."""
    active = _eval_value(
        ws,
        """(() => {
          const el = document.activeElement;
          const vw = window.innerWidth;
          const vh = Math.min(
            window.innerHeight,
            window.visualViewport ? window.visualViewport.height : window.innerHeight,
          );
          if (!el) return { tag: '', vw, vh, sel: null, rect: null, lineH: 0, caretY: null, caretTop: null, caretBot: null };
          const r = el.getBoundingClientRect();
          const cs = getComputedStyle(el);
          const sel = typeof el.selectionStart === 'number' ? [el.selectionStart, el.selectionEnd] : null;
          let lineH = parseFloat(cs.lineHeight);
          if (!Number.isFinite(lineH) || lineH <= 0) {
            const fs = parseFloat(cs.fontSize);
            lineH = (Number.isFinite(fs) && fs > 0 ? fs : 16) * 1.4;
          }
          let caretTop = r.top;
          let caretBot = r.bottom;
          if (sel && (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT')) {
            const padTop = parseFloat(cs.paddingTop) || 0;
            const before = (el.value || '').slice(0, sel[1]);
            const lines = before.split('\\n');
            const lineIdx = Math.max(0, lines.length - 1);
            const rawTop = r.top + padTop + lineIdx * lineH - (el.scrollTop || 0);
            const rawBot = rawTop + lineH;
            caretTop = Math.max(r.top, rawTop);
            caretBot = Math.min(r.bottom, Math.max(rawBot, caretTop + 1));
            if (caretBot <= caretTop) {
              caretTop = r.top;
              caretBot = Math.min(r.bottom, r.top + lineH);
            }
          }
          return {
            tag: (el.tagName || '').toUpperCase(),
            vw,
            vh,
            sel,
            rect: { top: r.top, bottom: r.bottom, left: r.left, right: r.right, width: r.width, height: r.height },
            lineH,
            caretTop,
            caretBot,
          };
        })()""",
    )
    if not isinstance(active, dict):
        active = {}
    vh = float(active.get("vh") or 0.0)
    vw = float(active.get("vw") or 0.0)
    vp_top = 0.0
    vp_bottom = vh
    vp_left = 0.0
    vp_right = vw

    # Intersect with the real enclosing scrollable <flt-semantics> ancestor of the Body AX node.
    body_node = _find_ax_node(ws, "body", role="textbox")
    if body_node and isinstance(body_node.get("backendDOMNodeId"), int):
        resolved = ws.send_json(
            "DOM.resolveNode",
            {"backendNodeId": body_node["backendDOMNodeId"]},
        )
        obj_id = resolved.get("result", {}).get("object", {}).get("objectId")
        if isinstance(obj_id, str) and obj_id:
            anc = ws.send_json(
                "Runtime.callFunctionOn",
                {
                    "objectId": obj_id,
                    "returnByValue": True,
                    "functionDeclaration": """function() {
                      let cur = this.parentElement;
                      while (cur && cur !== document.body && cur !== document.documentElement) {
                        const cs = getComputedStyle(cur);
                        const oy = cs.overflowY;
                        const r = cur.getBoundingClientRect();
                        if ((oy === 'scroll' || oy === 'auto' || cur.scrollHeight > cur.clientHeight + 2) && r.height > 0 && r.width > 0) {
                          return { top: r.top, bottom: r.bottom, left: r.left, right: r.right };
                        }
                        cur = cur.parentElement;
                      }
                      return null;
                    }""",
                },
            )
            anc_rect = anc.get("result", {}).get("result", {}).get("value")
            if isinstance(anc_rect, dict):
                vp_top = max(vp_top, float(anc_rect.get("top", 0.0)))
                vp_bottom = min(vp_bottom, float(anc_rect.get("bottom", vh)))
                vp_left = max(vp_left, float(anc_rect.get("left", 0.0)))
                vp_right = min(vp_right, float(anc_rect.get("right", vw)))

    # Also enforce staying strictly below the pinned Offline Workspace heading.
    heading_node = _find_ax_node(ws, "offline workspace", role="heading")
    if heading_node and isinstance(heading_node.get("backendDOMNodeId"), int):
        hbox = ws.send_json(
            "DOM.getBoxModel",
            {"backendNodeId": heading_node["backendDOMNodeId"]},
        ).get("result", {}).get("model")
        if isinstance(hbox, dict) and isinstance(hbox.get("border"), list) and len(hbox["border"]) == 8:
            quad = hbox["border"]
            heading_bottom = max(float(quad[1]), float(quad[3]), float(quad[5]), float(quad[7]))
            if heading_bottom < vp_bottom:
                vp_top = max(vp_top, heading_bottom)

    tag = str(active.get("tag", ""))
    sel = active.get("sel")
    sel_valid = isinstance(sel, list) and len(sel) == 2 and all(_is_int(x) and x >= 0 for x in sel)
    rect = active.get("rect")
    caret_visible = False
    if (
        tag in ("TEXTAREA", "INPUT")
        and isinstance(rect, dict)
        and float(rect.get("width", 0.0)) > 0
        and float(rect.get("height", 0.0)) > 0
        and vp_bottom > vp_top
    ):
        ct = float(active.get("caretTop", 0.0))
        cb = float(active.get("caretBot", 0.0))
        mid = (ct + cb) / 2.0
        rl = float(rect.get("left", 0.0))
        rr = float(rect.get("right", 0.0))
        caret_visible = (
            vp_top - 1.0 <= mid <= vp_bottom + 1.0
            and rl < vp_right
            and rr > vp_left
            and (expected_selection is None or (sel_valid and sel == expected_selection))
        )

    return {
        "activeTag": tag,
        "selection": sel if sel_valid else None,
        "viewportTopPx": round(vp_top, 2),
        "viewportBottomPx": round(vp_bottom, 2),
        "caretTopPx": round(float(active.get("caretTop", 0.0)), 2) if active.get("caretTop") is not None else None,
        "caretBottomPx": round(float(active.get("caretBot", 0.0)), 2) if active.get("caretBot") is not None else None,
        "caretVisibleInViewport": caret_visible,
    }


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
        probe_js = temp / "c45_probe.js"
        subprocess.run(
            [dart, "compile", "js", "-O1", "--no-source-maps", "-o", str(probe_js), str(PROBE_ENTRY)],
            cwd=ROOT,
            check=True,
            timeout=180,
        )
        probe_bytes = probe_js.read_bytes()
        receipt = _make_receipt(
            web_dir=app_out,
            probe_js=probe_js,
            harness_path=harness_path,
            source_head=source_head,
            source_tree=source_tree,
        )
        verify_build_receipt(
            receipt,
            web_dir=app_out,
            probe_js=probe_js,
            harness_path=harness_path,
            expected_source_head=source_head,
            expected_source_tree=source_tree,
        )

        lock = threading.Lock()
        api_hits: list[str] = []
        probe_events: dict[str, threading.Event] = {
            "seed": threading.Event(),
            "digest": threading.Event(),
            "inspect": threading.Event(),
        }
        probe_results: dict[str, dict[str, object]] = {}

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
                if parsed.path in ("/seed", "/digest", "/inspect"):
                    self._send(
                        200,
                        b'<!doctype html><script src="/probe.js"></script>',
                        "text/html",
                    )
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
                if parsed.path == "/probe-done":
                    role = parse_qs(parsed.query).get("role", ["unknown"])[0]
                    length = int(self.headers.get("Content-Length", "0"))
                    raw = self.rfile.read(min(length, 8192)).decode("utf-8", errors="replace")
                    payload = json.loads(raw) if raw else {}
                    with lock:
                        probe_results[role] = payload
                    ev = probe_events.get(role)
                    if ev is not None:
                        ev.set()
                    self._send(200, b"{}", "application/json")
                    return
                self._send(404, b"", "text/plain")

        port = c43.free_port()
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        profile = temp / "profile_c45"
        scenarios = {name: False for name in REQUIRED_SCENARIOS}
        viewport_matrix: list[dict[str, object]] = []
        height_boundary_matrix: list[dict[str, object]] = []
        ax_summary: dict[str, object] = {}
        persistence_summary: dict[str, object] = {}

        def launch(url: str, dbg_port: int | None = None) -> subprocess.Popen:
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
            return subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def wait_probe(role: str, timeout: float = 30.0) -> dict[str, object]:
            ev = probe_events[role]
            ev.clear()
            proc = launch(f"http://127.0.0.1:{port}/{role}")
            try:
                if not ev.wait(timeout):
                    raise RuntimeError(f"C45 probe /{role} timed out")
                result = probe_results.get(role, {})
                if result.get("ok") is not True:
                    raise RuntimeError(f"C45 probe /{role} failed: {result!r}")
                return result
            finally:
                c43._stop_proc(proc)

        try:
            wait_probe("seed")
            digest_before = wait_probe("digest").get("digest")

            dbg = c43.free_port()
            proc = launch(f"http://127.0.0.1:{port}/", dbg)
            try:
                c43.wait_cdp(dbg)
                ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("DOM.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json("Page.addScriptToEvaluateOnNewDocument", {"source": IDB_INSTRUMENT_JS})
                    ws.send_json(
                        "Emulation.setEmulatedMedia",
                        {"features": [{"name": "prefers-reduced-motion", "value": "reduce"}]},
                    )
                    # Navigate once more so the IDB observer runs before app startup.
                    ws.send_json("Page.navigate", {"url": f"http://127.0.0.1:{port}/"})
                    _set_viewport(ws, 1280, 800, 1)

                    initial_ax = c43._wait_ax(ws, ("offline workspace", "a11y mixed note"))
                    reduced_match = _eval_value(
                        ws, "window.matchMedia('(prefers-reduced-motion: reduce)').matches === true"
                    ) is True

                    # Observe real reduced-motion static busy status during a delayed Refresh read.
                    _eval_value(ws, "window.__c45ReadDelayMs = 600")
                    _click_ax_node(ws, "refresh", role="button")
                    busy_label_seen = False
                    progressbar_seen = False
                    deadline = time.monotonic() + 3.0
                    while time.monotonic() < deadline:
                        nodes = c43._ax_nodes(ws)
                        if any(_node_role(n) == "progressbar" for n in nodes):
                            progressbar_seen = True
                        if any("refreshing local notes" in _node_name(n).lower() for n in nodes):
                            busy_label_seen = True
                            break
                        time.sleep(0.05)
                    _eval_value(ws, "window.__c45ReadDelayMs = 0")
                    c43._wait_ax(ws, ("refreshed from this browser.",))
                    ax_summary["reducedMotionQueryMatches"] = reduced_match
                    ax_summary["reducedMotionBusyLabelVisible"] = busy_label_seen
                    ax_summary["reducedMotionProgressRoleAbsent"] = not progressbar_seen
                    scenarios["reduced_motion_emulation"] = (
                        "offline workspace" in initial_ax
                        and reduced_match
                        and busy_label_seen
                        and not progressbar_seen
                    )

                    # 1. Header heading role + Shortcuts dialog open/close + single narrow AX name.
                    heading_node = _find_ax_node(ws, "offline workspace", role="heading")
                    c43._require_tab(ws, "shortcuts", max_tabs=40)
                    c43._key(ws, "Enter", "Enter", 13)
                    c43._wait_ax(ws, ("keyboard shortcuts", "ctrl+enter"))
                    c43._key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    focus_after_desktop_help = c43._focused_ax_name(ws).lower()
                    _set_viewport(ws, 320, 568, 1)
                    time.sleep(0.25)
                    narrow_btn = _find_ax_node(ws, "keyboard shortcuts", role="button")
                    narrow_name = _node_name(narrow_btn) if narrow_btn else ""
                    narrow_help_opened = _click_ax_node(ws, "keyboard shortcuts", role="button")
                    if narrow_help_opened:
                        c43._wait_ax(ws, ("keyboard shortcuts", "close"))
                        c43._key(ws, "Escape", "Escape", 27)
                        time.sleep(0.25)
                    focus_after_narrow_help = c43._focused_ax_name(ws).lower()
                    _set_viewport(ws, 1280, 800, 1)
                    ax_summary["headerHeadingRoleFound"] = heading_node is not None
                    ax_summary["focusAfterDesktopHelp"] = focus_after_desktop_help
                    ax_summary["focusAfterNarrowHelp"] = focus_after_narrow_help
                    ax_summary["narrowShortcutsAxName"] = narrow_name
                    scenarios["header_heading_role_and_shortcuts"] = (
                        heading_node is not None
                        and "shortcuts" in focus_after_desktop_help
                        and narrow_help_opened
                        and "keyboard shortcuts" in focus_after_narrow_help
                        and narrow_name.strip().lower() == "keyboard shortcuts"
                    )

                    # 2. Locked sentinel & unsupported v3 note stay out of AX tree & keyboard traversal.
                    ax_all = c43._ax_text(ws)
                    no_secret_leak = (
                        "locked-sentinel-c45" not in ax_all
                        and "locked-sentinel-body-c45" not in ax_all
                        and "secret-v3-c45" not in ax_all
                    )
                    try:
                        c43._require_tab(ws, "a11y mixed note", max_tabs=40)
                    except RuntimeError as exc:
                        dbg_nodes = [
                            (_node_role(n), _node_name(n)[:120], _node_prop(n, "focusable"), _node_prop(n, "disabled"))
                            for n in c43._ax_nodes(ws)
                            if "a11y" in _node_name(n).lower() or "note" in _node_name(n).lower()
                        ]
                        raise RuntimeError(f"{exc}; dbg_nodes={dbg_nodes!r}") from exc
                    c43._key(ws, "End", "End", 35)
                    time.sleep(0.2)
                    end_focus = c43._focused_ax_name(ws).lower()
                    c43._key(ws, "Home", "Home", 36)
                    time.sleep(0.2)
                    home_focus = c43._focused_ax_name(ws).lower()
                    ax_summary["lockedLeakFree"] = no_secret_leak
                    ax_summary["endFocus"] = end_focus
                    ax_summary["homeFocus"] = home_focus
                    scenarios["keyboard_walkthrough_and_locked_skip"] = (
                        no_secret_leak
                        and "a11y checklist note" in end_focus
                        and "a11y mixed note" in home_focus
                    )

                    # 6. Empty search + matching query kept active while opening & viewing.
                    c43._require_textbox(ws, "search notes", max_tabs=40)
                    _type_text(ws, "no-such-match-c45")
                    empty_ax = c43._wait_ax(ws, ("no matching notes.",))
                    _click_ax_node(ws, "clear search", role="button")
                    c43._wait_ax(ws, ("a11y mixed note",))
                    c43._require_textbox(ws, "search notes", max_tabs=40)
                    _type_text(ws, "A11y Mixed")
                    time.sleep(0.2)

                    # Open mixed note via keyboard and verify AX names & switch roles.
                    try:
                        c43._require_tab(ws, "a11y mixed note", max_tabs=40)
                    except RuntimeError as exc:
                        dbg_nodes = [
                            (_node_role(n), _node_name(n)[:120], _node_prop(n, "focusable"), _node_prop(n, "disabled"))
                            for n in c43._ax_nodes(ws)
                            if "a11y" in _node_name(n).lower() or "note" in _node_name(n).lower()
                        ]
                        raise RuntimeError(f"{exc}; dbg_nodes={dbg_nodes!r}") from exc
                    c43._key(ws, "Enter", "Enter", 13)
                    editor_ax = c43._wait_ax(ws, ("edit mixed note", "move body up", "move text 2 up"))

                    pinned_sw = _find_ax_node(ws, "pinned", role="switch")
                    important_sw = _find_ax_node(ws, "important", role="switch")
                    img_buttons = [
                        n
                        for n in c43._ax_nodes(ws)
                        if _node_role(n) == "button"
                        and "activate to view and zoom" in _node_name(n).lower()
                    ]
                    ax_summary["pinnedSwitchFound"] = pinned_sw is not None
                    ax_summary["pinnedSwitchChecked"] = (
                        _node_prop(pinned_sw, "checked") if pinned_sw else None
                    )
                    ax_summary["importantSwitchFound"] = important_sw is not None
                    ax_summary["imageButtonCount"] = len(img_buttons)
                    scenarios["switches_and_block_action_names"] = (
                        pinned_sw is not None
                        and _node_prop(pinned_sw, "checked") in ("true", True)
                        and important_sw is not None
                        and "move body up" in editor_ax
                        and "move text 2 up" in editor_ax
                        and len(img_buttons) == 1
                    )

                    # 5. Image viewer: open via keyboard, zoom in, Reset zoom button, Escape focus return, Remove cancel.
                    c43._require_tab(ws, "activate to view and zoom", max_tabs=40)
                    c43._key(ws, "Enter", "Enter", 13)
                    c43._wait_ax(ws, ("image · fit", "reset zoom"))
                    zoomed_in = _click_ax_node(ws, "zoom in", role="button")
                    time.sleep(0.25)
                    zoomed_ax = c43._ax_text(ws)
                    reset_ok = _click_ax_node(ws, "reset zoom", role="button")
                    time.sleep(0.25)
                    reset_ax = c43._ax_text(ws)
                    c43._key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    focus_after_viewer = c43._focused_ax_name(ws).lower()
                    c43._key(ws, "Enter", "Enter", 13)
                    c43._wait_ax(ws, ("remove image",))
                    _click_ax_node(ws, "remove image", role="button")
                    c43._wait_ax(ws, ("remove image?", "cancel"))
                    cancel_focused = "cancel" in c43._focused_ax_name(ws).lower()
                    c43._key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    after_cancel_ax = c43._ax_text(ws)
                    preserved_img = (
                        "remove image?" not in after_cancel_ax
                        and "activate to view and zoom" in after_cancel_ax
                    )
                    ax_summary["viewerZoomedIn"] = zoomed_in and ("image · fit" not in zoomed_ax)
                    ax_summary["viewerResetToFit"] = reset_ok and ("image · fit" in reset_ax)
                    ax_summary["focusAfterViewer"] = focus_after_viewer
                    ax_summary["removeCancelFocused"] = cancel_focused
                    ax_summary["removeCancelPreservedImage"] = preserved_img
                    scenarios["image_viewer_escape_and_remove_cancel"] = (
                        ax_summary["viewerZoomedIn"] is True
                        and ax_summary["viewerResetToFit"] is True
                        and "activate to view and zoom" in focus_after_viewer
                        and cancel_focused
                        and preserved_img
                    )

                    # Read IDB write count directly after search + filter + viewer walkthrough.
                    write_count_raw = _eval_value(ws, "window.__c45IdbWrites")
                    write_count = int(write_count_raw) if _is_int(write_count_raw) else -1
                    ax_summary["searchAndViewWriteCount"] = write_count
                    ev_digest = probe_events["digest"]
                    ev_digest.clear()
                    digest_target = ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/digest"},
                    )
                    target_id = digest_target.get("result", {}).get("targetId")
                    try:
                        if not ev_digest.wait(30):
                            raise RuntimeError("C45 secondary-tab /digest timed out")
                        digest_resp = probe_results.get("digest", {})
                        if digest_resp.get("ok") is not True:
                            raise RuntimeError(f"C45 /digest failed: {digest_resp!r}")
                        digest_after_view = digest_resp.get("digest")
                    finally:
                        if isinstance(target_id, str) and target_id:
                            ws.send_json("Target.closeTarget", {"targetId": target_id})
                    digest_unchanged = digest_before == digest_after_view and isinstance(digest_before, str)
                    ax_summary["searchAndViewDigestUnchanged"] = digest_unchanged
                    scenarios["empty_search_and_zero_writes"] = (
                        "no matching notes." in empty_ax
                        and write_count == 0
                        and digest_unchanged
                    )

                    # 4. Dirty edit + checklist toggle + active query across responsive matrix (incl. 200% proxy).
                    _click_ax_node(ws, "item 1 complete", role="checkbox")
                    time.sleep(0.2)
                    c43._require_textbox(ws, "body", max_tabs=60)
                    _type_text(ws, " C45-RESIZE-OK")
                    c43._key(ws, "ArrowLeft", "ArrowLeft", 37)
                    c43._key(ws, "ArrowLeft", "ArrowLeft", 37)
                    time.sleep(0.15)
                    body_before_resize = c43._focused_textbox_value(ws)
                    selection_before = _selection_tuple(ws)
                    ax_summary["bodyValueCapturedBeforeResize"] = (
                        "c45-resize-ok" in body_before_resize.lower()
                    )

                    all_viewports_ok = True
                    for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS:
                        _set_viewport(ws, width, height, dpr)
                        vp_ax = c43._ax_text(ws)
                        overflow_px = _horizontal_overflow_px(ws)
                        # Record focus, selection, and caret visibility BEFORE any scroll/click/refocus.
                        focus_now = c43._focused_ax_name(ws).lower()
                        vp_metrics = _editor_viewport_metrics(
                            ws,
                            expected_selection=selection_before,
                        )
                        search_node = _find_ax_node(ws, "search notes", role="textbox")
                        # In narrow mobile editor mode the list pane is replaced by the editor;
                        # confirm editor stays open + no overflow, and when wide confirm query persists.
                        query_ok = True
                        if width >= 840:
                            q_val = ""
                            if search_node and isinstance(search_node.get("value"), dict):
                                q_val = str(search_node["value"].get("value", ""))
                            query_ok = "a11y mixed" in q_val.lower() or "a11y mixed" in vp_ax
                        vp_ok = (
                            "edit mixed note" in vp_ax
                            and "offline workspace" in vp_ax
                            and "activate to view and zoom" in vp_ax
                            and overflow_px == 0
                            and query_ok
                            and focus_now.strip().lower() == "body"
                            and vp_metrics["caretVisibleInViewport"] is True
                            and vp_metrics["selection"] == selection_before
                        )
                        viewport_matrix.append(
                            {
                                "label": label,
                                "width": width,
                                "height": height,
                                "deviceScaleFactor": dpr,
                                "zoomProxy": is_proxy,
                                "horizontalOverflowPx": overflow_px,
                                "activeQueryVisible": query_ok,
                                "focusBeforeRefocus": focus_now,
                                "selectionBeforeRefocus": vp_metrics["selection"],
                                "viewportTopPx": vp_metrics["viewportTopPx"],
                                "viewportBottomPx": vp_metrics["viewportBottomPx"],
                                "caretVisibleInViewport": vp_metrics["caretVisibleInViewport"],
                                "passed": vp_ok,
                            }
                        )
                        if not vp_ok:
                            all_viewports_ok = False

                    # Fixed-width 1024px 260/259 boundary transitions with zero recovery actions.
                    fixed_boundary_ok = True
                    for h in REQUIRED_HEIGHT_BOUNDARIES:
                        _set_viewport(ws, 1024, h, 1)
                        time.sleep(0.35)
                        overflow_b = _horizontal_overflow_px(ws)
                        focus_b = c43._focused_ax_name(ws).lower()
                        bm = _editor_viewport_metrics(
                            ws,
                            expected_selection=selection_before,
                        )
                        b_ok = (
                            bm["activeTag"] in ("TEXTAREA", "INPUT")
                            and focus_b.strip().lower() == "body"
                            and bm["selection"] == selection_before
                            and bm["caretVisibleInViewport"] is True
                            and overflow_b == 0
                        )
                        height_boundary_matrix.append(
                            {
                                "width": 1024,
                                "height": h,
                                "activeTag": bm["activeTag"],
                                "focusBeforeRefocus": focus_b,
                                "selection": bm["selection"],
                                "viewportTopPx": bm["viewportTopPx"],
                                "viewportBottomPx": bm["viewportBottomPx"],
                                "caretVisibleInViewport": bm["caretVisibleInViewport"],
                                "horizontalOverflowPx": overflow_b,
                            }
                        )
                        if not b_ok:
                            fixed_boundary_ok = False
                    ax_summary["fixedWidth260To259Passed"] = fixed_boundary_ok

                    # Return to desktop: record focus & selection BEFORE any recovery, then type '!' directly.
                    _set_viewport(ws, 1280, 800, 1)
                    focus_before_refocus = c43._focused_ax_name(ws).lower()
                    ax_summary["focusBeforeRefocusAfterResize"] = focus_before_refocus
                    selection_after = _selection_tuple(ws)
                    body_after_resize = c43._focused_textbox_value(ws)
                    ax_summary["bodyRetainedAfterResize"] = (
                        focus_before_refocus.strip().lower() == "body"
                        and "c45-resize-ok" in body_after_resize.lower()
                    )
                    ax_summary["bodySelectionPreservedAfterResize"] = (
                        selection_before is not None
                        and selection_after is not None
                        and selection_before == selection_after
                    )
                    # Insert '!' directly at the preserved mid-string caret without clicking or tabbing.
                    _type_text(ws, "!")
                    body_after_type = c43._focused_textbox_value(ws)
                    ax_summary["postResizeTypedCharPersisted"] = (
                        "c45-resize-!ok" in body_after_type.lower()
                    )
                    c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                    c43._wait_ax(ws, ("saved in this browser.",))
                    # Read Search notes actual live input value (Flutter Web exposes textbox value when focused).
                    c43._require_textbox(ws, "search notes", max_tabs=60)
                    q_after = c43._focused_textbox_value(ws)
                    list_after_ax = c43._ax_text(ws)
                    ax_summary["activeQueryPreservedDuringResize"] = (
                        "a11y mixed" in q_after.lower()
                        and "results (1)" in list_after_ax
                    )
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    c43._wait_ax(ws, ("offline workspace", "a11y mixed note"))
                finally:
                    ws.close()
            finally:
                c43._stop_proc(proc)

            inspected = wait_probe("inspect")
            persistence_summary = {
                "mixedHasEditedDraft": inspected.get("mixedHasEditedDraft") is True,
                "mixedChecklistDone": inspected.get("mixedChecklistDone") is True,
                "mixedImageCount": inspected.get("mixedImageCount"),
                "mixedTagCount": inspected.get("mixedTagCount"),
                "lockedPreserved": inspected.get("lockedPreserved") is True,
                "v3Preserved": inspected.get("v3Preserved") is True,
            }
            ax_summary["postResizeTypedCharPersisted"] = (
                ax_summary.get("postResizeTypedCharPersisted") is True
                and persistence_summary["mixedHasEditedDraft"] is True
            )
            scenarios["responsive_breakpoints_and_zoom_proxy"] = (
                all_viewports_ok
                and fixed_boundary_ok
                and ax_summary.get("bodyValueCapturedBeforeResize") is True
                and ax_summary.get("bodyRetainedAfterResize") is True
                and ax_summary.get("bodySelectionPreservedAfterResize") is True
                and ax_summary.get("postResizeTypedCharPersisted") is True
                and ax_summary.get("activeQueryPreservedDuringResize") is True
                and persistence_summary["mixedHasEditedDraft"] is True
                and persistence_summary["mixedChecklistDone"] is True
                and persistence_summary["mixedImageCount"] == 1
                and persistence_summary["mixedTagCount"] == 1
                and persistence_summary["lockedPreserved"] is True
                and persistence_summary["v3Preserved"] is True
            )

            with lock:
                api_count = len(api_hits)
            scenarios["zero_api_calls"] = api_count == 0
            all_passed = all(scenarios.values())
            report: dict[str, object] = {
                "version": 1,
                "scope": "Real Chromium C45 accessibility and responsive local workspace proof",
                "sourceHead": source_head,
                "sourceTree": source_tree,
                "buildReceipt": receipt,
                "outcome": "passed" if all_passed else "failed",
                "chromeVersion": c43._chrome_version(chrome),
                "apiRequestCount": api_count,
                "cloudEnabled": False,
                "reducedMotionEmulated": "prefers-reduced-motion: reduce",
                "zoomProxyNote": "640x400 dpr=2 emulates 200% effective CSS viewport; native browser UI zoom and screen-reader speech output remain manual checks.",
                "viewportMatrix": viewport_matrix,
                "heightBoundaryMatrix": height_boundary_matrix,
                "axSummary": ax_summary,
                "persistenceSummary": persistence_summary,
                "scenarios": scenarios,
            }
            if not all_passed:
                print(json.dumps(report, indent=2), file=sys.stderr)
            verify_report(
                report,
                expected_source_head=source_head,
                expected_source_tree=source_tree,
            )
            return report
        finally:
            server.shutdown()
            server.server_close()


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
