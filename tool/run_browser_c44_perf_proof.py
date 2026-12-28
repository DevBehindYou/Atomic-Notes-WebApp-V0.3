"""Real headless Chromium rendering & memory proof for C44.

Compiles `lib/main.dart` with `--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true`
(zero production instrumentation), seeds 100 editable synthetic notes + 1 locked
+ 1 unsupported v3 + 2 tombstones (including 6 distinct 3-image notes, 2
repeated-image 3-image notes, and 1 near-3,000-word mixed note with 1 image),
and runs a repeatable serial browser benchmark with a fresh disposable profile
per trial:

1. Cold navigation from `about:blank` (observers installed before navigation)
   to usable workspace (102 visible rows).
2. Warm scrolling, search (#alpha), clear, and filter toggles (0 writes).
3. On the same warmed page (no reload, no cache flush): 20 repeated cycles of
   open 3-image note -> open image viewer -> zoom in (1.5x) -> reset zoom (Fit)
   -> close viewer -> close editor, alternating across distinct and repeated
   3-image notes, verifying every viewer state transition and zero writes.
4. Near-3,000-word mixed note: open, toggle checklist (verify AX checked),
   edit Body, move caret, toggle Bold, resize 1280x800 -> 390x844 -> 1280x800
   verifying draft text, checklist state, and exact caret survival, save
   (Ctrl+Enter), hard reload, reopen, and verify durable state + unchanged
   other notes via `/inspect`.
5. Idle samples (equal 400 ms settle) at warm baseline and cycles 1, 5, 10,
   and 20 for JS heap, DOM nodes, JS event listeners, and layout/recalc counts:
   - `--mode normal` (default): NO forced GC during the 20 cycles.
   - `--mode forced-gc`: separate diagnostic run with forced GC after steady.
   Decoded GPU/image memory and Wasm bytes are reported explicitly as
   unavailable; results do not prove globally bounded memory or leak absence.

Build provenance is bound by a SHA-256 build receipt covering source commit,
source tree, served bundle (`main.dart.js`), probe JS, harness script, and the
shared synthetic image fixture. Mismatched receipts are rejected before timing.
Never stores raw note text, image bytes, heap snapshots, or browser profiles.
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
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse

# Reuse minimal CDP / Chrome helpers from existing C43 proof.
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))
import run_browser_c43_editor_proof as c43  # noqa: E402

PROBE_ENTRY = ROOT / "tool" / "c44_seed_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c44-perf-proof.json"
BUILD_DART_DEFINE = "ATOMIC_WEB_OFFLINE_WORKSPACE=true"
RECEIPT_VERSION = 1
VALID_MODES = ("normal", "forced-gc")
VALID_VIEWER_INPUTS = ("mouse", "keyboard")
UNAVAILABLE_CDP = "unavailable_in_cdp_metrics"
UNAVAILABLE_JS_RENDERER = "unavailable_js_renderer"

REQUIRED_CORE_METRICS = (
    "jsHeapUsedBytes",
    "jsHeapTotalBytes",
    "nodes",
    "jsEventListeners",
)
REQUIRED_COUNT_METRICS = (
    "nodes",
    "jsEventListeners",
)
OPTIONAL_CDP_METRICS = (
    "documents",
    "frames",
    "layoutCount",
    "recalcStyleCount",
)
REQUIRED_SAMPLE_STAGES = ("warm_baseline", "cycle_1", "cycle_5", "cycle_10", "cycle_20")
FORCED_GC_MAX_NODE_DELTA = 40
FORCED_GC_MAX_LISTENER_DELTA = 20
REQUIRED_SCENARIOS = (
    "cold_launch_usable",
    "zero_write_search_and_scroll",
    "viewer_state_verified",
    "twenty_editor_viewer_cycles",
    "longform_edit_and_save",
    "dirty_resize_round_trip",
    "longform_reload_verified",
    "zero_api_calls",
)
REQUIRED_FORCED_GC_SCENARIOS = ("no_listener_or_node_runaway",)
REQUIRED_LONG_TASK_KEYS = (
    "coldLongTasks",
    "searchLongTasks",
    "twentyCyclesLongTasks",
    "longformLongTasks",
)
REQUIRED_FRAME_KEYS = (
    "searchAndScrollFrames",
    "longformFrames",
)
REQUIRED_SCALAR_TIMING_KEYS = (
    "coldLaunchMs",
    "searchWallMs",
    "twentyCyclesWallMs",
    "longformInteractMs",
)
REQUIRED_PERSISTENCE_BOOLS = (
    "editedBodyPersisted",
    "caretMarkerPersisted",
    "checklistToggledPersisted",
    "otherNotesUnchanged",
    "resizePreservedDraft",
    "resizePreservedChecklist",
    "resizePreservedCaret",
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
    "heapSnapshot",
})

PERF_OBSERVER_JS = """
(() => {
  window.__c44LongTasks = [];
  window.__c44Frames = [];
  window.__c44MeasuringFrames = false;
  try {
    const obs = new PerformanceObserver((list) => {
      for (const e of list.getEntries()) {
        window.__c44LongTasks.push({start: Math.round(e.startTime), dur: Math.round(e.duration * 100) / 100});
      }
    });
    obs.observe({entryTypes: ['longtask']});
  } catch (_) {}
  let lastTs = null;
  function tick(ts) {
    if (window.__c44MeasuringFrames && lastTs !== null) {
      window.__c44Frames.push(Math.round((ts - lastTs) * 100) / 100);
    }
    lastTs = ts;
    requestAnimationFrame(tick);
  }
  requestAnimationFrame(tick);
})();
"""


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_file(path: Path) -> str:
    return _sha256_bytes(path.read_bytes())


def _is_hex(value: object, length: int) -> bool:
    if not isinstance(value, str) or len(value) != length:
        return False
    try:
        int(value, 16)
    except ValueError:
        return False
    return value == value.lower()


def _is_nonneg_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _is_nonneg_num(value: object) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(float(value))
        and float(value) >= 0.0
    )


def _git_rev(repo_root: Path, ref: str) -> str:
    return subprocess.check_output(
        ["git", "rev-parse", ref], cwd=str(repo_root), text=True
    ).strip()


def make_build_receipt(
    *,
    source_commit: str,
    source_tree: str,
    bundle_path: Path,
    probe_path: Path,
    harness_path: Path,
    images_json: str,
) -> dict[str, object]:
    if not _is_hex(source_commit, 40):
        raise ValueError(f"Invalid sourceCommit: {source_commit!r}")
    if not _is_hex(source_tree, 40):
        raise ValueError(f"Invalid sourceTree: {source_tree!r}")
    return {
        "version": RECEIPT_VERSION,
        "sourceCommit": source_commit,
        "sourceTree": source_tree,
        "bundleSha256": _sha256_file(bundle_path),
        "probeSha256": _sha256_file(probe_path),
        "harnessSha256": _sha256_file(harness_path),
        "imageFixtureSha256": _sha256_bytes(images_json.encode("utf-8")),
        "dartDefine": BUILD_DART_DEFINE,
    }


def _validate_receipt_shape(receipt: object) -> dict[str, object]:
    if not isinstance(receipt, dict):
        raise ValueError("buildReceipt must be an object")
    if receipt.get("version") != RECEIPT_VERSION or isinstance(receipt.get("version"), bool):
        raise ValueError("Invalid buildReceipt version")
    if not _is_hex(receipt.get("sourceCommit"), 40):
        raise ValueError("Invalid buildReceipt sourceCommit")
    if not _is_hex(receipt.get("sourceTree"), 40):
        raise ValueError("Invalid buildReceipt sourceTree")
    for key in ("bundleSha256", "probeSha256", "harnessSha256", "imageFixtureSha256"):
        if not _is_hex(receipt.get(key), 64):
            raise ValueError(f"Invalid buildReceipt {key}")
    if receipt.get("dartDefine") != BUILD_DART_DEFINE:
        raise ValueError(f"Invalid buildReceipt dartDefine: {receipt.get('dartDefine')!r}")
    return receipt


def verify_build_receipt(
    receipt: object,
    *,
    web_dir: Path,
    probe_js: Path,
    harness_path: Path,
    images_json: str,
    expected_source_head: str | None = None,
    expected_source_tree: str | None = None,
) -> dict[str, object]:
    rec = _validate_receipt_shape(receipt)
    bundle_path = web_dir / "main.dart.js"
    if not bundle_path.is_file():
        raise ValueError(f"Served bundle missing: {bundle_path}")
    if not probe_js.is_file():
        raise ValueError(f"Probe JS missing: {probe_js}")
    if not harness_path.is_file():
        raise ValueError(f"Harness file missing: {harness_path}")
    if expected_source_head and rec["sourceCommit"] != expected_source_head:
        raise ValueError(
            f"buildReceipt sourceCommit mismatch: {rec['sourceCommit']} != {expected_source_head}"
        )
    if expected_source_tree and rec["sourceTree"] != expected_source_tree:
        raise ValueError(
            f"buildReceipt sourceTree mismatch: {rec['sourceTree']} != {expected_source_tree}"
        )
    actual_bundle = _sha256_file(bundle_path)
    if actual_bundle != rec["bundleSha256"]:
        raise ValueError(f"bundleSha256 mismatch: {actual_bundle} != {rec['bundleSha256']}")
    actual_probe = _sha256_file(probe_js)
    if actual_probe != rec["probeSha256"]:
        raise ValueError(f"probeSha256 mismatch: {actual_probe} != {rec['probeSha256']}")
    actual_harness = _sha256_file(harness_path)
    if actual_harness != rec["harnessSha256"]:
        raise ValueError(f"harnessSha256 mismatch: {actual_harness} != {rec['harnessSha256']}")
    actual_fixture = _sha256_bytes(images_json.encode("utf-8"))
    if actual_fixture != rec["imageFixtureSha256"]:
        raise ValueError(
            f"imageFixtureSha256 mismatch: {actual_fixture} != {rec['imageFixtureSha256']}"
        )
    return rec


def _build_synthetic_jpegs(count: int = 18) -> list[str]:
    """Generate distinct valid baseline JPEGs (<= 60,000 raw B each) via Pillow if installed."""
    try:
        import io
        from PIL import Image, ImageDraw  # type: ignore[import-not-found]
        out: list[str] = []
        for idx in range(count):
            img = Image.new("RGB", (640, 480), ((idx * 37) % 255, (idx * 73) % 255, (idx * 113) % 255))
            draw = ImageDraw.Draw(img)
            for k in range(12):
                x0 = (idx * 19 + k * 47) % 600
                y0 = (idx * 29 + k * 37) % 440
                draw.rectangle([x0, y0, x0 + 60, y0 + 50], fill=((idx * 13 + k * 41) % 255, (k * 67) % 255, (idx * 53) % 255))
            buf = io.BytesIO()
            img.save(buf, format="JPEG", quality=78)
            raw = buf.getvalue()
            assert 0 < len(raw) <= 60000, f"Unexpected JPEG size {len(raw)}"
            out.append(base64.b64encode(raw).decode("ascii"))
        return out
    except ImportError:
        return []


def _generate_jpegs_via_chrome(chrome: str, count: int = 18) -> list[str]:
    """Uses headless Chrome's native Canvas2D JPEG encoder for distinct 640x480 JPEGs."""
    with tempfile.TemporaryDirectory() as tmp:
        dbg = c43.free_port()
        profile = Path(tmp) / "prof"
        proc = subprocess.Popen(
            [
                chrome,
                "--headless=new",
                "--disable-gpu",
                "--no-first-run",
                "--disable-default-apps",
                f"--user-data-dir={profile}",
                f"--remote-debugging-port={dbg}",
                "about:blank",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            c43.wait_cdp(dbg)
            ws = c43._CdpWs(c43._find_page_ws(dbg, "about:blank"))
            try:
                expr = f"""(() => {{
  const out = [];
  for (let idx = 0; idx < {count}; idx++) {{
    const c = document.createElement('canvas');
    c.width = 640; c.height = 480;
    const ctx = c.getContext('2d');
    ctx.fillStyle = `rgb(${{(idx*37)%255}},${{(idx*73)%255}},${{(idx*113)%255}})`;
    ctx.fillRect(0, 0, 640, 480);
    for (let k = 0; k < 24; k++) {{
      ctx.fillStyle = `rgb(${{(idx*13+k*41)%255}},${{(k*67)%255}},${{(idx*53+k*19)%255}})`;
      ctx.fillRect((idx*19+k*23)%580, (idx*29+k*17)%420, 80, 60);
    }}
    ctx.fillStyle = '#111';
    ctx.font = 'bold 48px sans-serif';
    ctx.fillText('SYN ' + idx, 40, 120);
    out.push(c.toDataURL('image/jpeg', 0.78).split(',')[1]);
  }}
  return out;
}})()"""
                res = ws.send_json(
                    "Runtime.evaluate",
                    {"expression": expr, "returnByValue": True},
                )
                items = res.get("result", {}).get("result", {}).get("value")
                if not isinstance(items, list) or len(items) != count:
                    raise RuntimeError(
                        f"Failed generating synthetic JPEGs via Chrome: {res.get('result', {}).get('exceptionDetails')}"
                    )
                for b64 in items:
                    raw = base64.b64decode(b64)
                    assert 0 < len(raw) <= 60000, f"Generated JPEG too large: {len(raw)}"
                return items
            finally:
                ws.close()
        finally:
            c43._stop_proc(proc)


def _extract_metrics(raw_metrics: dict[str, object]) -> dict[str, object]:
    mapping = {
        "jsHeapUsedBytes": "JSHeapUsedSize",
        "jsHeapTotalBytes": "JSHeapTotalSize",
        "nodes": "Nodes",
        "jsEventListeners": "JSEventListeners",
        "documents": "Documents",
        "frames": "Frames",
        "layoutCount": "LayoutCount",
        "recalcStyleCount": "RecalcStyleCount",
    }
    out: dict[str, object] = {}
    for out_key, cdp_key in mapping.items():
        if cdp_key not in raw_metrics:
            if out_key in REQUIRED_CORE_METRICS:
                raise RuntimeError(f"Missing required CDP metric: {cdp_key}")
            out[out_key] = UNAVAILABLE_CDP
            continue
        val = raw_metrics[cdp_key]
        if isinstance(val, bool) or not isinstance(val, (int, float)):
            raise RuntimeError(f"Invalid CDP metric type for {cdp_key}: {val!r}")
        fval = float(val)
        if not math.isfinite(fval) or fval < 0.0:
            raise RuntimeError(f"Invalid CDP metric value for {cdp_key}: {val!r}")
        out[out_key] = round(fval)
    return out


def _metrics_dict(ws: c43._CdpWs) -> dict[str, object]:
    res = ws.send_json("Performance.getMetrics")
    items = res.get("result", {}).get("metrics")
    if not isinstance(items, list):
        raise RuntimeError("Performance.getMetrics did not return a metrics list")
    raw: dict[str, object] = {}
    for item in items:
        if isinstance(item, dict) and isinstance(item.get("name"), str):
            raw[item["name"]] = item.get("value")
    return _extract_metrics(raw)


def _take_idle_sample(ws: c43._CdpWs, *, force_gc: bool, settle_ms: int = 400) -> dict[str, object]:
    time.sleep(settle_ms / 1000.0)
    steady = _metrics_dict(ws)
    sample: dict[str, object] = {
        "steady": steady,
        "gpuDecodedImageMemory": UNAVAILABLE_CDP,
        "wasmHeapBytes": UNAVAILABLE_JS_RENDERER,
    }
    if force_gc:
        ws.send_json("HeapProfiler.collectGarbage")
        time.sleep(0.15)
        after_gc = _metrics_dict(ws)
        sample["forcedGcDiagnostic"] = {
            "jsHeapUsedBytes": after_gc["jsHeapUsedBytes"],
            "jsHeapTotalBytes": after_gc["jsHeapTotalBytes"],
            "nodes": after_gc["nodes"],
            "jsEventListeners": after_gc["jsEventListeners"],
        }
    return sample


def _ax_checkbox_checked(ws: c43._CdpWs, label_substring: str) -> str | None:
    want = label_substring.lower()
    for node in c43._ax_nodes(ws):
        role = str(node.get("role", {}).get("value", "")).lower()
        name = str(node.get("name", {}).get("value", "")).lower()
        if role == "checkbox" and want in name:
            props = node.get("properties")
            if isinstance(props, list):
                for prop in props:
                    if isinstance(prop, dict) and prop.get("name") == "checked":
                        val = prop.get("value", {}).get("value")
                        if isinstance(val, bool):
                            return "true" if val else "false"
                        if isinstance(val, str):
                            return val.lower()
            return "unknown"
    return None


def _ax_textbox_value(ws: c43._CdpWs, name_substring: str) -> str | None:
    want = name_substring.lower()
    for node in c43._ax_nodes(ws):
        role = str(node.get("role", {}).get("value", "")).lower()
        name = str(node.get("name", {}).get("value", "")).lower()
        if role in ("textbox", "searchbox", "combobox") and want in name:
            val_entry = node.get("value")
            if isinstance(val_entry, dict) and isinstance(val_entry.get("value"), str):
                return val_entry["value"]
    return None


def _viewport_size(ws: c43._CdpWs) -> tuple[float, float]:
    res = ws.send_json(
        "Runtime.evaluate",
        {"expression": "[window.innerWidth, window.innerHeight]", "returnByValue": True},
    )
    vals = res.get("result", {}).get("result", {}).get("value")
    if isinstance(vals, list) and len(vals) == 2:
        return float(vals[0]), float(vals[1])
    return 1280.0, 800.0


def _focus_ax_textbox(ws: c43._CdpWs, name_substring: str) -> None:
    """Clicks the exact center of the matching in-viewport AX textbox via CDP box model."""
    want = name_substring.lower()
    vw, vh = _viewport_size(ws)
    for _ in range(15):
        tree = ws.send_json("Accessibility.getFullAXTree")
        for node in tree.get("result", {}).get("nodes", []):
            role = str(node.get("role", {}).get("value", "")).lower()
            name = str(node.get("name", {}).get("value", "")).lower()
            backend_id = node.get("backendDOMNodeId")
            if role == "textbox" and want in name and isinstance(backend_id, int):
                box = ws.send_json("DOM.getBoxModel", {"backendNodeId": backend_id})
                quad = box.get("result", {}).get("model", {}).get("content")
                if isinstance(quad, list) and len(quad) >= 8:
                    cx = (quad[0] + quad[4]) / 2.0
                    cy = (quad[1] + quad[5]) / 2.0
                    width = abs(quad[2] - quad[0])
                    height = abs(quad[5] - quad[1])
                    if width > 1 and height > 1 and 0 <= cx < vw and 0 <= cy < vh:
                        ws.send_json("Input.dispatchMouseEvent", {"type": "mousePressed", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                        ws.send_json("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                        time.sleep(0.08)
                        if want in c43._focused_textbox_name(ws).lower():
                            return
        time.sleep(0.08)
    # Try Shift+Tab briefly (useful when returning upward from a later block), then forward Tab.
    for _ in range(15):
        if want in c43._focused_textbox_name(ws).lower():
            return
        c43._key(ws, "Tab", "Tab", 9, modifiers=8)
    c43._require_textbox(ws, name_substring, max_tabs=120)


def _try_mouse_click_ax(ws: c43._CdpWs, name_substring: str, *, exact: bool = False) -> bool:
    want = name_substring.lower()
    vw, vh = _viewport_size(ws)
    tree = ws.send_json("Accessibility.getFullAXTree")
    for node in tree.get("result", {}).get("nodes", []):
        name = str(node.get("name", {}).get("value", "")).strip().lower()
        backend_id = node.get("backendDOMNodeId")
        role = str(node.get("role", {}).get("value", "")).lower()
        matched = (name == want) if exact else (want in name)
        if matched and role not in ("rootwebarea", "none", "genericcontainer") and isinstance(backend_id, int):
            box = ws.send_json("DOM.getBoxModel", {"backendNodeId": backend_id})
            quad = box.get("result", {}).get("model", {}).get("content")
            if isinstance(quad, list) and len(quad) >= 8:
                cx = (quad[0] + quad[4]) / 2.0
                cy = (quad[1] + quad[5]) / 2.0
                width = abs(quad[2] - quad[0])
                height = abs(quad[5] - quad[1])
                if width > 1 and height > 1 and 0 <= cx < vw and 0 <= cy < vh:
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mousePressed", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    time.sleep(0.08)
                    return True
    return False


def _wait_checkbox_state(ws: c43._CdpWs, label_substring: str, target: str, timeout: float = 3.0) -> str:
    deadline = time.monotonic() + timeout
    last = _ax_checkbox_checked(ws, label_substring) or "missing"
    while time.monotonic() < deadline:
        if last == target:
            return last
        time.sleep(0.1)
        last = _ax_checkbox_checked(ws, label_substring) or "missing"
    return last


def _toggle_checkbox_and_verify(ws: c43._CdpWs, label_substring: str, target: str = "true") -> None:
    if _try_mouse_click_ax(ws, label_substring):
        if _wait_checkbox_state(ws, label_substring, target, timeout=2.0) == target:
            return
    # Tab focuses and scrolls the checkbox into view in Flutter Web; Space toggles Material Checkbox.
    c43._require_tab(ws, label_substring, max_tabs=120)
    c43._key(ws, " ", "Space", 32)
    state = _wait_checkbox_state(ws, label_substring, target, timeout=3.0)
    if state == target:
        return
    # Final fallback: click now-scrolled checkbox box center.
    if _try_mouse_click_ax(ws, label_substring):
        state = _wait_checkbox_state(ws, label_substring, target, timeout=3.0)
        if state == target:
            return
    raise RuntimeError(f"Checklist toggle did not reach {target!r}, got {state!r}")


def _click_ax_name(ws: c43._CdpWs, name_substring: str, *, exact: bool = False) -> str:
    for _ in range(25):
        if _try_mouse_click_ax(ws, name_substring, exact=exact):
            return "mouse"
        time.sleep(0.08)
    # Tab fallback MUST activate the control (Enter), never return after focus only.
    c43._require_tab(ws, name_substring, exact=exact, max_tabs=120)
    c43._key(ws, "Enter", "Enter", 13)
    return "keyboard_fallback"


def _wait_ax_state(
    ws: c43._CdpWs,
    present: tuple[str, ...],
    absent: tuple[str, ...] = (),
    timeout: float = 12.0,
) -> tuple[bool, str]:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        ws.send_json("Runtime.evaluate", {"expression": c43.ENABLE_SEMANTICS_JS, "returnByValue": True})
        last = c43._ax_text(ws)
        if all(m.lower() in last for m in present) and all(m.lower() not in last for m in absent):
            return True, last
        time.sleep(0.15)
    return False, last


def _activate_and_verify(
    ws: c43._CdpWs,
    name_substring: str,
    expect_present: tuple[str, ...],
    *,
    expect_absent: tuple[str, ...] = (),
    exact: bool = False,
    input_mode: str = "mouse",
    attempts: int = 3,
    timeout: float = 8.0,
) -> int:
    """Activates a control and verifies the expected AX state transition occurred."""
    last_ax = ""
    for attempt in range(1, attempts + 1):
        try:
            if input_mode == "keyboard":
                c43._require_tab(ws, name_substring, exact=exact, max_tabs=120)
                c43._key(ws, "Enter", "Enter", 13)
            elif attempt == 1:
                _click_ax_name(ws, name_substring, exact=exact)
            else:
                # Alternate to explicit Tab+Enter activation on retry.
                if attempt == 2:
                    c43._require_tab(ws, name_substring, exact=exact, max_tabs=120)
                    c43._key(ws, "Enter", "Enter", 13)
                else:
                    _try_mouse_click_ax(ws, name_substring, exact=exact)
        except RuntimeError:
            if attempt == attempts:
                raise
            time.sleep(0.15)
            continue
        ok, last_ax = _wait_ax_state(ws, expect_present, expect_absent, timeout=timeout)
        if ok:
            return attempt - 1
    raise RuntimeError(
        f"Activating {name_substring!r} (mode={input_mode}) failed to reach "
        f"present={expect_present!r} absent={expect_absent!r}; ax_sample={last_ax[:400]!r}"
    )


def _drain_long_tasks(ws: c43._CdpWs) -> dict[str, object]:
    tasks = ws.send_json(
        "Runtime.evaluate",
        {
            "expression": "(() => { const t = window.__c44LongTasks || []; window.__c44LongTasks = []; return t; })()",
            "returnByValue": True,
        },
    )["result"]["result"].get("value", [])
    durs = [float(t["dur"]) for t in tasks] if isinstance(tasks, list) else []
    return {
        "count": len(durs),
        "totalMs": round(sum(durs), 2),
        "maxMs": round(max(durs), 2) if durs else 0.0,
    }


def _start_frames(ws: c43._CdpWs) -> None:
    ws.send_json(
        "Runtime.evaluate",
        {"expression": "window.__c44Frames = []; window.__c44MeasuringFrames = true;"},
    )


def _stop_frames(ws: c43._CdpWs) -> dict[str, object]:
    frames = ws.send_json(
        "Runtime.evaluate",
        {
            "expression": "(() => { window.__c44MeasuringFrames = false; const f = window.__c44Frames || []; window.__c44Frames = []; return f; })()",
            "returnByValue": True,
        },
    )["result"]["result"].get("value", [])
    vals = [float(x) for x in frames] if isinstance(frames, list) else []
    return {
        "count": len(vals),
        "medianMs": round(statistics.median(vals), 2) if vals else 0.0,
        "maxMs": round(max(vals), 2) if vals else 0.0,
    }


def _check_no_forbidden(obj: object) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k in FORBIDDEN_KEYS:
                raise ValueError(f"Forbidden key in C44 report: {k}")
            _check_no_forbidden(v)
    elif isinstance(obj, list):
        for item in obj:
            _check_no_forbidden(item)


def _check_all_numbers_finite(obj: object, path: str = "$") -> None:
    if isinstance(obj, bool):
        return
    if isinstance(obj, float):
        if not math.isfinite(obj):
            raise ValueError(f"Non-finite number at {path}: {obj!r}")
    elif isinstance(obj, dict):
        for k, v in obj.items():
            _check_all_numbers_finite(v, f"{path}.{k}")
    elif isinstance(obj, list):
        for i, item in enumerate(obj):
            _check_all_numbers_finite(item, f"{path}[{i}]")


def _within_forced_gc_retention_limits(
    c1_gc: dict[str, object],
    c20_gc: dict[str, object],
) -> bool:
    for label, sample in (("cycle_1", c1_gc), ("cycle_20", c20_gc)):
        for metric in REQUIRED_COUNT_METRICS:
            val = sample.get(metric)
            if not _is_nonneg_int(val):
                raise ValueError(
                    f"Invalid integer forcedGcDiagnostic.{metric} at {label}: {val!r}"
                )
    return (
        c20_gc["nodes"] <= c1_gc["nodes"] + FORCED_GC_MAX_NODE_DELTA  # type: ignore[operator]
        and c20_gc["jsEventListeners"] <= c1_gc["jsEventListeners"] + FORCED_GC_MAX_LISTENER_DELTA  # type: ignore[operator]
    )


def verify_report(
    report: dict[str, object],
    *,
    expected_source_head: str | None = None,
    expected_source_tree: str | None = None,
    expected_mode: str | None = None,
) -> bool:
    if not isinstance(report, dict):
        raise ValueError("Report must be an object")
    _check_all_numbers_finite(report)
    if report.get("version") != 1 or isinstance(report.get("version"), bool):
        raise ValueError("Invalid C44 report version")
    if report.get("outcome") != "passed":
        raise ValueError(f"C44 report did not pass: {report.get('outcome')}")
    mode = report.get("mode")
    if mode not in VALID_MODES:
        raise ValueError(f"Invalid mode: {mode!r}")
    if expected_mode and mode != expected_mode:
        raise ValueError(f"mode mismatch: {mode!r} != {expected_mode!r}")
    forced_gc = report.get("forcedGcPerformed")
    if mode == "normal" and forced_gc is not False:
        raise ValueError("normal mode report must have forcedGcPerformed=False")
    if mode == "forced-gc" and forced_gc is not True:
        raise ValueError("forced-gc mode report must have forcedGcPerformed=True")

    head = report.get("sourceHead")
    tree = report.get("sourceTree")
    if not _is_hex(head, 40):
        raise ValueError("Invalid sourceHead")
    if not _is_hex(tree, 40):
        raise ValueError("Invalid sourceTree")
    if expected_source_head and head != expected_source_head:
        raise ValueError(f"sourceHead mismatch: {head} != {expected_source_head}")
    if expected_source_tree and tree != expected_source_tree:
        raise ValueError(f"sourceTree mismatch: {tree} != {expected_source_tree}")

    receipt = _validate_receipt_shape(report.get("buildReceipt"))
    if receipt["sourceCommit"] != head:
        raise ValueError("buildReceipt sourceCommit does not match sourceHead")
    if receipt["sourceTree"] != tree:
        raise ValueError("buildReceipt sourceTree does not match sourceTree")

    if report.get("apiRequestCount") != 0 or isinstance(report.get("apiRequestCount"), bool):
        raise ValueError("API requests must be 0")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be False")
    if report.get("coldNavigationMeasured") is not True:
        raise ValueError("coldNavigationMeasured must be True")

    corpus = report.get("corpus")
    if not isinstance(corpus, dict):
        raise ValueError("Missing corpus")
    for key, expected_val in (("editable", 100), ("locked", 1), ("unsupported", 1), ("deleted", 2)):
        val = corpus.get(key)
        if not _is_nonneg_int(val) or val != expected_val:
            raise ValueError(f"Invalid corpus.{key}: {val!r}")
    if not _is_nonneg_int(corpus.get("distinctImages")) or corpus["distinctImages"] < 18:  # type: ignore[operator]
        raise ValueError("Invalid corpus.distinctImages")
    if not _is_nonneg_int(corpus.get("distinctImageBytes")) or corpus["distinctImageBytes"] <= 0:  # type: ignore[operator]
        raise ValueError("Invalid corpus.distinctImageBytes")

    timings = report.get("timings")
    if not isinstance(timings, dict):
        raise ValueError("Missing timings")
    for key in REQUIRED_SCALAR_TIMING_KEYS:
        if not _is_nonneg_num(timings.get(key)):
            raise ValueError(f"Invalid timings.{key}: {timings.get(key)!r}")
    for key in REQUIRED_LONG_TASK_KEYS:
        lt = timings.get(key)
        if not isinstance(lt, dict):
            raise ValueError(f"Missing timings.{key}")
        if not _is_nonneg_int(lt.get("count")):
            raise ValueError(f"Invalid timings.{key}.count")
        if not _is_nonneg_num(lt.get("totalMs")) or not _is_nonneg_num(lt.get("maxMs")):
            raise ValueError(f"Invalid timings.{key} durations")
    for key in REQUIRED_FRAME_KEYS:
        fr = timings.get(key)
        if not isinstance(fr, dict):
            raise ValueError(f"Missing timings.{key}")
        if not _is_nonneg_int(fr.get("count")):
            raise ValueError(f"Invalid timings.{key}.count")
        if not _is_nonneg_num(fr.get("medianMs")) or not _is_nonneg_num(fr.get("maxMs")):
            raise ValueError(f"Invalid timings.{key} durations")

    viewer_stats = report.get("viewerStats")
    if not isinstance(viewer_stats, dict):
        raise ValueError("Missing viewerStats")
    for key in ("cycles", "opened", "zoomed", "reset", "closed"):
        if not _is_nonneg_int(viewer_stats.get(key)) or viewer_stats[key] != 20:
            raise ValueError(f"Invalid viewerStats.{key}: {viewer_stats.get(key)!r}")
    if not _is_nonneg_int(viewer_stats.get("retries")):
        raise ValueError("Invalid viewerStats.retries")
    if viewer_stats.get("inputMode") not in VALID_VIEWER_INPUTS:
        raise ValueError("Invalid viewerStats.inputMode")

    persistence = report.get("longformPersistence")
    if not isinstance(persistence, dict):
        raise ValueError("Missing longformPersistence")
    for key in REQUIRED_PERSISTENCE_BOOLS:
        if persistence.get(key) is not True:
            raise ValueError(f"longformPersistence.{key} must be True")
    if persistence.get("longformBlockCount") != 3 or isinstance(persistence.get("longformBlockCount"), bool):
        raise ValueError("Invalid longformPersistence.longformBlockCount")
    if persistence.get("longformImageCount") != 1 or isinstance(persistence.get("longformImageCount"), bool):
        raise ValueError("Invalid longformPersistence.longformImageCount")

    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("Missing scenarios")
    for name in REQUIRED_SCENARIOS:
        if scenarios.get(name) is not True:
            raise ValueError(f"Scenario failed or missing: {name}")
    if mode == "forced-gc":
        for name in REQUIRED_FORCED_GC_SCENARIOS:
            if scenarios.get(name) is not True:
                raise ValueError(f"Scenario failed or missing: {name}")

    samples = report.get("samples")
    if not isinstance(samples, dict):
        raise ValueError("Missing samples")
    for stage in REQUIRED_SAMPLE_STAGES:
        entry = samples.get(stage)
        if not isinstance(entry, dict) or not isinstance(entry.get("steady"), dict):
            raise ValueError(f"Missing sample stage: {stage}")
        steady = entry["steady"]
        for metric in REQUIRED_CORE_METRICS:
            val = steady.get(metric)
            if metric in REQUIRED_COUNT_METRICS:
                if not _is_nonneg_int(val):
                    raise ValueError(f"Invalid integer metric {metric} at {stage}: {val!r}")
            elif not _is_nonneg_num(val):
                raise ValueError(f"Invalid metric {metric} at {stage}: {val!r}")
        for metric in OPTIONAL_CDP_METRICS:
            val = steady.get(metric)
            if val != UNAVAILABLE_CDP and not _is_nonneg_num(val):
                raise ValueError(f"Invalid optional metric {metric} at {stage}: {val!r}")
        if entry.get("gpuDecodedImageMemory") != UNAVAILABLE_CDP:
            raise ValueError(f"Invalid gpuDecodedImageMemory label at {stage}")
        if entry.get("wasmHeapBytes") != UNAVAILABLE_JS_RENDERER:
            raise ValueError(f"Invalid wasmHeapBytes label at {stage}")
        if mode == "normal":
            if "forcedGcDiagnostic" in entry:
                raise ValueError(f"normal mode sample {stage} must not contain forcedGcDiagnostic")
        else:
            gc = entry.get("forcedGcDiagnostic")
            if not isinstance(gc, dict):
                raise ValueError(f"Missing forcedGcDiagnostic at {stage}")
            for metric in REQUIRED_CORE_METRICS:
                val = gc.get(metric)
                if metric in REQUIRED_COUNT_METRICS:
                    if not _is_nonneg_int(val):
                        raise ValueError(f"Invalid integer forcedGcDiagnostic.{metric} at {stage}: {val!r}")
                elif not _is_nonneg_num(val):
                    raise ValueError(f"Invalid forcedGcDiagnostic.{metric} at {stage}: {val!r}")

    if mode == "forced-gc":
        c1_gc = samples["cycle_1"]["forcedGcDiagnostic"]  # type: ignore[index]
        c20_gc = samples["cycle_20"]["forcedGcDiagnostic"]  # type: ignore[index]
        if not _within_forced_gc_retention_limits(c1_gc, c20_gc):
            raise ValueError(
                "forced-gc retention limit exceeded: "
                f"nodes {c1_gc['nodes']}->{c20_gc['nodes']} (max +{FORCED_GC_MAX_NODE_DELTA}), "
                f"listeners {c1_gc['jsEventListeners']}->{c20_gc['jsEventListeners']} "
                f"(max +{FORCED_GC_MAX_LISTENER_DELTA})"
            )

    _check_no_forbidden(report)
    return True


def _run_trial(
    web_dir: Path,
    probe_js: Path,
    images_json: str,
    chrome: str,
    build_receipt: dict[str, object],
    trial_label: str,
    write_ci_report: bool,
    *,
    mode: str = "normal",
    viewer_input: str = "mouse",
) -> dict[str, object]:
    if mode not in VALID_MODES:
        raise ValueError(f"Invalid mode: {mode!r}")
    if viewer_input not in VALID_VIEWER_INPUTS:
        raise ValueError(f"Invalid viewer_input: {viewer_input!r}")

    verified_receipt = verify_build_receipt(
        build_receipt,
        web_dir=web_dir,
        probe_js=probe_js,
        harness_path=Path(__file__).resolve(),
        images_json=images_json,
    )
    source_head = str(verified_receipt["sourceCommit"])
    source_tree = str(verified_receipt["sourceTree"])
    force_gc = mode == "forced-gc"

    api_hits: list[str] = []
    probe_events: dict[str, dict[str, object]] = {}
    probe_ready: dict[str, threading.Event] = {}

    def get_ev(role: str) -> threading.Event:
        return probe_ready.setdefault(role, threading.Event())

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def _send(self, code: int, body: bytes, ctype: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            if parsed.path.startswith("/api/"):
                api_hits.append(parsed.path)
                self._send(503, b'{"error":"offline"}', "application/json")
                return
            if parsed.path == "/fixtures/images.json":
                self._send(200, images_json.encode("utf-8"), "application/json")
                return
            if parsed.path in ("/seed", "/inspect"):
                self._send(
                    200,
                    b"<!doctype html><script src='/probe.js'></script>",
                    "text/html; charset=utf-8",
                )
                return
            if parsed.path == "/probe.js":
                self._send(200, probe_js.read_bytes(), "application/javascript")
                return
            rel = parsed.path.lstrip("/") or "index.html"
            target = (web_dir / rel).resolve()
            if not str(target).startswith(str(web_dir.resolve())) or not target.is_file():
                target = web_dir / "index.html"
            ctype = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
            self._send(200, target.read_bytes(), ctype)

        def do_POST(self) -> None:
            parsed = urlparse(self.path)
            if parsed.path == "/probe-done":
                role = parse_qs(parsed.query).get("role", ["unknown"])[0]
                length = int(self.headers.get("Content-Length", "0"))
                data = json.loads(self.rfile.read(length).decode("utf-8"))
                probe_events[role] = data
                get_ev(role).set()
                self._send(200, b'{"ok":true}', "application/json")
                return
            self._send(404, b"", "text/plain")

    def handle_error(request: object, client_address: object) -> None:
        return

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.handle_error = handle_error  # type: ignore[method-assign]
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    scenarios: dict[str, bool] = {}
    samples: dict[str, object] = {}
    timings: dict[str, object] = {}
    viewer_stats: dict[str, object] = {
        "cycles": 20,
        "opened": 0,
        "zoomed": 0,
        "reset": 0,
        "closed": 0,
        "retries": 0,
        "inputMode": viewer_input,
    }
    persistence: dict[str, object] = {
        "editedBodyPersisted": False,
        "caretMarkerPersisted": False,
        "checklistToggledPersisted": False,
        "otherNotesUnchanged": False,
        "resizePreservedDraft": False,
        "resizePreservedChecklist": False,
        "resizePreservedCaret": False,
        "longformBlockCount": 0,
        "longformImageCount": 0,
    }

    with tempfile.TemporaryDirectory() as profile_dir:
        profile = Path(profile_dir)

        def launch(url: str, dbg_port: int | None = None) -> subprocess.Popen[bytes]:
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

        def run_probe(role: str, path: str) -> dict[str, object]:
            get_ev(role).clear()
            proc = launch(f"http://127.0.0.1:{port}{path}")
            try:
                if not get_ev(role).wait(45):
                    raise RuntimeError(f"Probe {role} timed out")
                ev = probe_events.get(role, {})
                if ev.get("ok") is not True:
                    raise RuntimeError(f"Probe {role} failed: {ev}")
                return ev
            finally:
                c43._stop_proc(proc)

        try:
            seed_ev = run_probe("seed", "/seed")
            digest_before = str(seed_ev["digest"])
            other_notes_digest_before = str(seed_ev["otherNotesDigest"])

            dbg = c43.free_port()
            # Start on about:blank so observers are installed BEFORE the very first navigation.
            proc = launch("about:blank", dbg)
            try:
                c43.wait_cdp(dbg)
                ws = c43._CdpWs(c43._find_page_ws(dbg, "about:blank"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("DOM.enable")
                    ws.send_json("Performance.enable")
                    if force_gc:
                        ws.send_json("HeapProfiler.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json("Page.addScriptToEvaluateOnNewDocument", {"source": PERF_OBSERVER_JS})
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )

                    # 1. Cold launch from about:blank (first navigation to app origin).
                    t_cold = time.monotonic()
                    ws.send_json("Page.navigate", {"url": f"http://127.0.0.1:{port}/"})
                    ax = c43._wait_ax(ws, ("offline workspace", "notes (102)", "gallery3 #0"), timeout=40)
                    cold_ms = round((time.monotonic() - t_cold) * 1000.0, 2)
                    scenarios["cold_launch_usable"] = "notes (102)" in ax
                    timings["coldLaunchMs"] = cold_ms
                    timings["coldLongTasks"] = _drain_long_tasks(ws)

                    samples["warm_baseline"] = _take_idle_sample(ws, force_gc=force_gc)

                    # 2. Warm scroll, search (#alpha), clear, filter toggles (zero writes).
                    _drain_long_tasks(ws)
                    _start_frames(ws)
                    t_search = time.monotonic()
                    _focus_ax_textbox(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "#alpha"})
                    c43._wait_ax(ws, ("results (", "longform 2940w"))
                    search_ms = round((time.monotonic() - t_search) * 1000.0, 2)
                    c43._select_all_and_clear(ws)
                    c43._wait_ax(ws, ("notes (102)",))
                    _activate_and_verify(ws, "to-dos", ("results (",), exact=True, input_mode="mouse")
                    _activate_and_verify(ws, "all", ("notes (102)",), exact=True, input_mode="mouse")
                    for _ in range(4):
                        ws.send_json("Input.dispatchMouseEvent", {
                            "type": "mouseWheel", "x": 220, "y": 500, "deltaX": 0, "deltaY": 600,
                        })
                        time.sleep(0.08)
                    for _ in range(4):
                        ws.send_json("Input.dispatchMouseEvent", {
                            "type": "mouseWheel", "x": 220, "y": 500, "deltaX": 0, "deltaY": -600,
                        })
                        time.sleep(0.08)
                    timings["searchAndScrollFrames"] = _stop_frames(ws)
                    timings["searchLongTasks"] = _drain_long_tasks(ws)
                    timings["searchWallMs"] = search_ms

                    # Verify zero writes after search & scroll.
                    get_ev("inspect").clear()
                    ws.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/inspect", "background": True})
                    if not get_ev("inspect").wait(30):
                        raise RuntimeError("inspect probe timed out")
                    zero_writes_search = probe_events["inspect"].get("digest") == digest_before

                    # 3. Twenty repeated editor -> viewer -> zoom -> reset -> close -> editor close cycles
                    # on the SAME warmed page (alternating distinct & repeated 3-image notes).
                    cycle_targets = ("gallery3 #0", "gallery3 #1", "gallery3 #2", "gallery3 #3", "gallery3 #4", "gallery3 #5", "shared3 #0", "shared3 #1")
                    _drain_long_tasks(ws)
                    t_cycles = time.monotonic()
                    retries = 0
                    for c in range(1, 21):
                        note_label = cycle_targets[(c - 1) % len(cycle_targets)]
                        _focus_ax_textbox(ws, "search notes")
                        c43._select_all_and_clear(ws)
                        ws.send_json("Input.insertText", {"text": note_label})
                        c43._wait_ax(ws, ("results (1)", note_label))
                        retries += _activate_and_verify(
                            ws,
                            note_label,
                            ("add image (3/3)", "activate to view and zoom"),
                            input_mode="mouse",
                        )
                        time.sleep(0.12)
                        # Open viewer -> verify Fit -> zoom in -> verify 1.5x -> reset -> verify Fit -> close -> verify closed.
                        retries += _activate_and_verify(
                            ws,
                            "activate to view and zoom",
                            ("image 1 of 3 · fit", "zoom in", "reset zoom"),
                            input_mode=viewer_input,
                        )
                        viewer_stats["opened"] = int(viewer_stats["opened"]) + 1  # type: ignore[arg-type]
                        time.sleep(0.12)
                        retries += _activate_and_verify(
                            ws,
                            "zoom in",
                            ("image 1 of 3 · 1.5×",),
                            input_mode=viewer_input,
                        )
                        viewer_stats["zoomed"] = int(viewer_stats["zoomed"]) + 1  # type: ignore[arg-type]
                        retries += _activate_and_verify(
                            ws,
                            "reset zoom",
                            ("image 1 of 3 · fit",),
                            input_mode=viewer_input,
                        )
                        viewer_stats["reset"] = int(viewer_stats["reset"]) + 1  # type: ignore[arg-type]
                        c43._key(ws, "Escape", "Escape", 27)
                        closed_ok, _ = _wait_ax_state(
                            ws,
                            ("add image (3/3)",),
                            ("zoom in",),
                            timeout=6.0,
                        )
                        if not closed_ok:
                            retries += 1 + _activate_and_verify(
                                ws,
                                "close image",
                                ("add image (3/3)",),
                                expect_absent=("zoom in",),
                                input_mode=viewer_input,
                            )
                        viewer_stats["closed"] = int(viewer_stats["closed"]) + 1  # type: ignore[arg-type]
                        retries += _activate_and_verify(
                            ws,
                            "cancel",
                            ("results (1)", note_label),
                            exact=True,
                            input_mode="mouse",
                        )
                        if c in (1, 5, 10, 20):
                            samples[f"cycle_{c}"] = _take_idle_sample(ws, force_gc=force_gc)

                    viewer_stats["retries"] = retries
                    timings["twentyCyclesWallMs"] = round((time.monotonic() - t_cycles) * 1000.0, 2)
                    timings["twentyCyclesLongTasks"] = _drain_long_tasks(ws)
                    scenarios["viewer_state_verified"] = (
                        viewer_stats["opened"] == 20
                        and viewer_stats["zoomed"] == 20
                        and viewer_stats["reset"] == 20
                        and viewer_stats["closed"] == 20
                    )
                    scenarios["twenty_editor_viewer_cycles"] = scenarios["viewer_state_verified"]

                    # Clear search, confirm view-only cycles wrote zero notes.
                    _focus_ax_textbox(ws, "search notes")
                    c43._select_all_and_clear(ws)
                    c43._wait_ax(ws, ("notes (102)",))
                    get_ev("inspect-after").clear()
                    ws.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/inspect?role=inspect-after", "background": True})
                    if not get_ev("inspect-after").wait(30):
                        raise RuntimeError("inspect-after probe timed out")
                    scenarios["zero_write_search_and_scroll"] = (
                        zero_writes_search
                        and probe_events["inspect-after"].get("digest") == digest_before
                    )

                    # 4. Near-3,000-word mixed note: toggle checklist, edit Body, move caret,
                    # toggle Bold, resize 1280x800 <-> 390x844 verifying draft/checklist/caret,
                    # save, hard reload, reopen, and verify durable persistence via /inspect.
                    _focus_ax_textbox(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "longform 2940w"})
                    c43._wait_ax(ws, ("results (1)", "longform 2940w"))
                    _activate_and_verify(
                        ws,
                        "longform 2940w",
                        ("294", "add image (1/3)", "item 1 complete"),
                        input_mode="mouse",
                    )

                    # Toggle checklist item FIRST and confirm AX checked transitions false -> true.
                    checked_before = _ax_checkbox_checked(ws, "item 1 complete")
                    if checked_before != "false":
                        raise RuntimeError(f"Expected initial checklist state 'false', got {checked_before!r}")
                    _toggle_checkbox_and_verify(ws, "item 1 complete", "true")

                    # Now focus Body, edit, move caret into 'c44e|dit', and toggle Bold.
                    _drain_long_tasks(ws)
                    _start_frames(ws)
                    t_edit = time.monotonic()
                    _focus_ax_textbox(ws, "body")
                    c43._key(ws, "End", "End", 35, modifiers=2)
                    ws.send_json("Input.insertText", {"text": " c44edit"})
                    for _ in range(3):
                        c43._key(ws, "ArrowLeft", "ArrowLeft", 37)
                    c43._key(ws, "b", "KeyB", 66, modifiers=2)
                    timings["longformInteractMs"] = round((time.monotonic() - t_edit) * 1000.0, 2)
                    timings["longformFrames"] = _stop_frames(ws)
                    timings["longformLongTasks"] = _drain_long_tasks(ws)

                    # Dirty resize round trip (1280x800 -> 390x844 -> 1280x800).
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 390, "height": 844, "deviceScaleFactor": 2, "mobile": True},
                    )
                    time.sleep(0.3)
                    narrow_ax = c43._ax_text(ws).lower()
                    narrow_body = _ax_textbox_value(ws, "body") or ""
                    narrow_chk = _ax_checkbox_checked(ws, "item 1 complete")
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    time.sleep(0.3)
                    wide_ax = c43._ax_text(ws).lower()
                    wide_body = _ax_textbox_value(ws, "body") or ""
                    wide_chk = _ax_checkbox_checked(ws, "item 1 complete")

                    # Insert 'X' without refocusing: lands inside 'c44eXdit' iff focus & caret survived resize.
                    ws.send_json("Input.insertText", {"text": "X"})
                    time.sleep(0.15)
                    post_resize_body = _ax_textbox_value(ws, "body") or ""

                    persistence["resizePreservedDraft"] = (
                        "c44edit" in narrow_body.lower() and "c44edit" in wide_body.lower()
                    )
                    persistence["resizePreservedChecklist"] = (
                        narrow_chk == "true" and wide_chk == "true"
                    )
                    persistence["resizePreservedCaret"] = "c44exdit" in post_resize_body.lower()
                    scenarios["dirty_resize_round_trip"] = (
                        "longform 2940w" in narrow_ax
                        and "add image (1/3)" in wide_ax
                        and persistence["resizePreservedDraft"] is True
                        and persistence["resizePreservedChecklist"] is True
                        and persistence["resizePreservedCaret"] is True
                    )

                    # Save near-3,000-word note via Ctrl+Enter.
                    c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                    c43._wait_ax(ws, ("saved in this browser.",))
                    scenarios["longform_edit_and_save"] = True

                    # Hard reload, reopen longform note, verify durable AX & IndexedDB state.
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    c43._wait_ax(ws, ("offline workspace", "notes (102)"), timeout=40)
                    _focus_ax_textbox(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "longform 2940w"})
                    c43._wait_ax(ws, ("results (1)", "longform 2940w"))
                    _activate_and_verify(
                        ws,
                        "longform 2940w",
                        ("add image (1/3)", "item 1 complete"),
                        input_mode="mouse",
                    )
                    # Focus Body so Flutter Web populates the full textarea AX value.
                    _focus_ax_textbox(ws, "body")
                    time.sleep(0.2)
                    reopened_body = _ax_textbox_value(ws, "body") or ""
                    reopened_chk = _ax_checkbox_checked(ws, "item 1 complete")

                    get_ev("inspect-final").clear()
                    ws.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/inspect?role=inspect-final", "background": True})
                    if not get_ev("inspect-final").wait(30):
                        raise RuntimeError("inspect-final probe timed out")
                    fin = probe_events["inspect-final"]
                    idb_edited = bool(fin.get("longformHasEditedText"))
                    idb_caret = bool(fin.get("longformHasCaretMarker"))
                    ax_edited = "c44edit" in reopened_body.lower() or "c44exdit" in reopened_body.lower()
                    ax_caret = "c44exdit" in reopened_body.lower()
                    persistence["idbEditedBody"] = idb_edited
                    persistence["idbCaretMarker"] = idb_caret
                    persistence["axReopenedHasEdit"] = ax_edited
                    persistence["axReopenedHasCaret"] = ax_caret
                    persistence["reopenedBodyLen"] = len(reopened_body)
                    persistence["editedBodyPersisted"] = idb_edited and ax_edited
                    persistence["caretMarkerPersisted"] = idb_caret and ax_caret
                    persistence["checklistToggledPersisted"] = (
                        bool(fin.get("longformChecklistDone")) and reopened_chk == "true"
                    )
                    persistence["otherNotesUnchanged"] = (
                        fin.get("otherNotesDigest") == other_notes_digest_before
                        and fin.get("visibleCount") == 102
                        and fin.get("deletedCount") == 2
                        and fin.get("lockedCount") == 1
                    )
                    persistence["longformBlockCount"] = fin.get("longformBlockCount", 0)
                    persistence["longformImageCount"] = fin.get("longformImageCount", 0)
                    scenarios["longform_reload_verified"] = (
                        persistence["editedBodyPersisted"] is True
                        and persistence["caretMarkerPersisted"] is True
                        and persistence["checklistToggledPersisted"] is True
                        and persistence["otherNotesUnchanged"] is True
                        and persistence["longformBlockCount"] == 3
                        and persistence["longformImageCount"] == 1
                    )

                    # Record cycle 1 -> 20 counts and deltas. Only the separate forced-gc
                    # diagnostic gates retention; normal-mode pre-GC counts fluctuate with
                    # automatic V8 GC timing and are reported strictly as observations.
                    basis_key = "forcedGcDiagnostic" if force_gc else "steady"
                    c1_s = samples["cycle_1"][basis_key]  # type: ignore[index]
                    c20_s = samples["cycle_20"][basis_key]  # type: ignore[index]
                    observed_deltas: dict[str, object] = {
                        "basis": "forced_gc_diagnostic" if force_gc else "steady_no_forced_gc",
                        "cycle1Nodes": int(c1_s["nodes"]),  # type: ignore[arg-type]
                        "cycle20Nodes": int(c20_s["nodes"]),  # type: ignore[arg-type]
                        "nodesDelta": int(c20_s["nodes"]) - int(c1_s["nodes"]),  # type: ignore[arg-type]
                        "cycle1Listeners": int(c1_s["jsEventListeners"]),  # type: ignore[arg-type]
                        "cycle20Listeners": int(c20_s["jsEventListeners"]),  # type: ignore[arg-type]
                        "jsEventListenersDelta": int(c20_s["jsEventListeners"]) - int(c1_s["jsEventListeners"]),  # type: ignore[arg-type]
                        "jsHeapUsedBytesDelta": int(c20_s["jsHeapUsedBytes"]) - int(c1_s["jsHeapUsedBytes"]),  # type: ignore[arg-type]
                    }
                    if force_gc:
                        scenarios["no_listener_or_node_runaway"] = _within_forced_gc_retention_limits(
                            c1_s,  # type: ignore[arg-type]
                            c20_s,  # type: ignore[arg-type]
                        )
                finally:
                    ws.close()
            finally:
                c43._stop_proc(proc)
        finally:
            server.shutdown()

    scenarios["zero_api_calls"] = len(api_hits) == 0
    report: dict[str, object] = {
        "version": 1,
        "scope": "Real Chromium C44 rendering and memory proof",
        "mode": mode,
        "forcedGcPerformed": force_gc,
        "stabilityCheckBasis": "forced_gc_diagnostic" if force_gc else "observed_only_no_forced_gc",
        "observedCycleDeltas": observed_deltas,
        "memoryMeasurementNotes": (
            f"Forced GC executed after each sampled settle; diagnostic retention limits "
            f"(<= +{FORCED_GC_MAX_NODE_DELTA} nodes, <= +{FORCED_GC_MAX_LISTENER_DELTA} listeners "
            f"from cycle 1 to cycle 20) enforced. JS heap only; decoded GPU/image and Wasm bytes "
            f"unavailable in CDP metrics. Does not prove globally bounded memory or leak elimination."
            if force_gc
            else "No forced GC executed during cycles; node and listener counts and deltas are "
            "reported as observations only with no ratio pass/fail rule (use separate "
            "--mode forced-gc diagnostic and deterministic Flutter cache tests for retention). "
            "JS heap only; decoded GPU/image and Wasm bytes unavailable in CDP metrics. "
            "Does not prove globally bounded memory or leak elimination."
        ),
        "trial": trial_label,
        "sourceHead": source_head,
        "sourceTree": source_tree,
        "buildReceipt": verified_receipt,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": c43._chrome_version(chrome),
        "corpus": {
            "editable": 100,
            "locked": 1,
            "unsupported": 1,
            "deleted": 2,
            "distinctImages": seed_ev.get("distinctImages"),
            "distinctImageBytes": seed_ev.get("distinctImageBytes"),
        },
        "timings": timings,
        "viewerStats": viewer_stats,
        "longformPersistence": persistence,
        "samples": samples,
        "apiRequestCount": len(api_hits),
        "coldNavigationMeasured": True,
        "coldLaunchBasis": "first_navigation_from_about_blank",
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": scenarios,
    }
    if write_ci_report:
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if report["outcome"] != "passed":
        print(json.dumps({
            "trial": trial_label,
            "outcome": report["outcome"],
            "scenarios": scenarios,
            "longformPersistence": persistence,
            "viewerStats": viewer_stats,
            "samples": samples,
            "timings": timings,
        }, indent=2), flush=True)
    verify_report(
        report,
        expected_source_head=source_head,
        expected_source_tree=source_tree,
        expected_mode=mode,
    )
    return report


def _compile_bundle(repo_root: Path, out_dir: Path) -> tuple[Path, Path]:
    web_dir = out_dir / "offline_web"
    probe_js = out_dir / "probe.js"
    flutter = shutil.which("flutter") or "flutter"
    subprocess.run(
        [
            flutter,
            "build",
            "web",
            "--release",
            "--no-pub",
            f"--dart-define={BUILD_DART_DEFINE}",
            "-o",
            str(web_dir),
        ],
        cwd=str(repo_root),
        check=True,
    )
    dart = shutil.which("dart") or "dart"
    subprocess.run(
        [
            dart,
            "compile",
            "js",
            "-O2",
            f"--packages={repo_root / '.dart_tool' / 'package_config.json'}",
            str(PROBE_ENTRY),
            "-o",
            str(probe_js),
        ],
        cwd=str(repo_root),
        check=True,
    )
    return web_dir, probe_js


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--pre-built-web", type=Path, default=None)
    parser.add_argument("--pre-built-probe", type=Path, default=None)
    parser.add_argument("--build-receipt", type=Path, default=None)
    parser.add_argument("--receipt-out", type=Path, default=None)
    parser.add_argument("--images-fixture", type=Path, default=None)
    parser.add_argument("--write-images-fixture", type=Path, default=None)
    parser.add_argument("--mode", choices=VALID_MODES, default="normal")
    parser.add_argument("--viewer-input", choices=VALID_VIEWER_INPUTS, default="mouse")
    parser.add_argument("--trial-label", default="ci")
    parser.add_argument("--out", type=Path, default=None)
    parser.add_argument("--write-ci-report", action="store_true")
    args = parser.parse_args()

    chrome = c43._chrome_binary()
    if args.images_fixture:
        images_json = args.images_fixture.read_text(encoding="utf-8")
        decoded = json.loads(images_json)
        if not isinstance(decoded, list) or len(decoded) < 18:
            raise ValueError("images fixture must contain at least 18 base64 JPEGs")
    else:
        images = _build_synthetic_jpegs(18) or _generate_jpegs_via_chrome(chrome, 18)
        images_json = json.dumps(images)
        if args.write_images_fixture:
            args.write_images_fixture.write_text(images_json, encoding="utf-8")

    harness_path = Path(__file__).resolve()
    write_ci = args.write_ci_report or (os.environ.get("GITHUB_ACTIONS") == "true")

    if bool(args.pre_built_web) != bool(args.pre_built_probe):
        raise ValueError("Pass both --pre-built-web and --pre-built-probe together")

    if args.pre_built_web and args.pre_built_probe:
        if not args.build_receipt:
            raise ValueError("--build-receipt is required when using pre-built bundles")
        receipt_obj = json.loads(args.build_receipt.read_text(encoding="utf-8"))
        env_head = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None
        receipt = verify_build_receipt(
            receipt_obj,
            web_dir=args.pre_built_web,
            probe_js=args.pre_built_probe,
            harness_path=harness_path,
            images_json=images_json,
            expected_source_head=env_head,
        )
        report = _run_trial(
            args.pre_built_web,
            args.pre_built_probe,
            images_json,
            chrome,
            receipt,
            args.trial_label,
            write_ci_report=write_ci,
            mode=args.mode,
            viewer_input=args.viewer_input,
        )
    else:
        source_head = _git_rev(ROOT, "HEAD")
        source_tree = _git_rev(ROOT, "HEAD^{tree}")
        env_head = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
        if env_head and env_head != source_head:
            raise ValueError(f"ATOMIC_WEB_SOURCE_HEAD mismatch: {env_head} != {source_head}")
        with tempfile.TemporaryDirectory() as tmp:
            web_dir, probe_js = _compile_bundle(ROOT, Path(tmp))
            receipt = make_build_receipt(
                source_commit=source_head,
                source_tree=source_tree,
                bundle_path=web_dir / "main.dart.js",
                probe_path=probe_js,
                harness_path=harness_path,
                images_json=images_json,
            )
            if args.receipt_out:
                args.receipt_out.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
            report = _run_trial(
                web_dir,
                probe_js,
                images_json,
                chrome,
                receipt,
                args.trial_label,
                write_ci_report=write_ci,
                mode=args.mode,
                viewer_input=args.viewer_input,
            )

    text = json.dumps(report, indent=2)
    print(text)
    if args.out:
        args.out.write_text(text + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
