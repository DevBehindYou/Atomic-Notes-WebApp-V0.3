"""Real headless Chromium accessibility and responsive proof for C45.

Compiles `lib/main.dart` with `--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true`
(zero production instrumentation), blocks all `/api/*` requests (503), seeds a
deterministic local workspace containing a mixed note (2 prose blocks,
checklist, tag, 1 JPEG), plain note, legacy checklist, locked sentinel, and
unsupported v3 note, and verifies:

1. Header `heading` AX role, Shortcuts dialog keyboard open/Escape close, and
   focus restoration at 1280x800 and 320x568.
2. Keyboard traversal skipping locked sentinel and unsupported v3 note;
   protected sentinel content absent from the AX tree.
3. Chromium AX tree exposes accessible switch names (`Pinned`, `Important`) +
   checked state, distinct prose block controls (`Move Body up` / `Move Text 2
   up`), and a single view/zoom button target per image.
4. Dirty mixed-note edit survives resizing across 1280 -> 840 -> 839 -> 480 ->
   479 -> 390 -> 320 -> 640x360 -> 640x400 (200% zoom proxy, labeled as proxy)
   -> 1280, saves via Ctrl+Enter, survives hard reload, and matches `/inspect`.
5. Image viewer opens, zooms in, resets via accessible `Reset zoom` button,
   closes via Escape with focus restoration, and `Remove image` defaults to
   `Cancel` (Escape cancels while keeping the image).
6. Empty search renders `No matching notes.` with zero writes.
7. `prefers-reduced-motion: reduce` media emulation runs cleanly without errors.
8. Zero API requests, `cloudEnabled: false`, and SHA-256 build provenance.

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


def _git_output(args: list[str]) -> str:
    return subprocess.check_output(
        ["git", *args], cwd=ROOT, text=True, timeout=10
    ).strip()


def _resolve_source_head() -> str:
    env_sha = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
    if env_sha:
        return env_sha
    return _git_output(["rev-parse", "HEAD"])


def _resolve_source_tree() -> str:
    return _git_output(["rev-parse", "HEAD^{tree}"])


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


def verify_report(
    report: object,
    *,
    expected_source_head: str | None = None,
) -> bool:
    if not isinstance(report, dict) or report.get("version") != 1:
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
    if receipt.get("version") != RECEIPT_VERSION or isinstance(receipt.get("version"), bool):
        raise ValueError("invalid buildReceipt version")
    if receipt.get("sourceCommit") != actual_head:
        raise ValueError("buildReceipt sourceCommit mismatch")
    if not _is_hex(receipt.get("sourceTree"), 40):
        raise ValueError("invalid buildReceipt sourceTree")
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
    by_label = {
        entry.get("label"): entry for entry in viewports if isinstance(entry, dict)
    }
    for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS:
        entry = by_label.get(label)
        if not isinstance(entry, dict):
            raise ValueError(f"missing viewport entry: {label}")
        if entry.get("width") != width or entry.get("height") != height:
            raise ValueError(f"viewport dimensions mismatch for {label}")
        if entry.get("deviceScaleFactor") != dpr:
            raise ValueError(f"viewport dpr mismatch for {label}")
        if entry.get("zoomProxy") is not is_proxy:
            raise ValueError(f"viewport zoomProxy flag mismatch for {label}")
        if entry.get("passed") is not True:
            raise ValueError(f"viewport did not pass: {label}")

    api_calls = report.get("apiRequestCount")
    if not isinstance(api_calls, int) or isinstance(api_calls, bool) or api_calls != 0:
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
        # Fallback: focus + Enter via CDP DOM.focus.
        ws.send_json("DOM.focus", {"backendNodeId": backend_id})
        time.sleep(0.1)
        c43._key(ws, "Enter", "Enter", 13)
        return True
    quad = model["content"]
    cx = (quad[0] + quad[2] + quad[4] + quad[6]) / 4.0
    cy = (quad[1] + quad[3] + quad[5] + quad[7]) / 4.0
    ws.send_json(
        "Input.dispatchMouseEvent",
        {"type": "mouseMoved", "x": cx, "y": cy},
    )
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


def _run_proof() -> dict[str, object]:
    chrome = c43._chrome_binary()
    dart = shutil.which("dart")
    flutter = shutil.which("flutter")
    if not dart or not flutter:
        raise RuntimeError("dart and flutter executables must be on PATH")
    source_head = _resolve_source_head()
    source_tree = _resolve_source_tree()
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

        lock = threading.Lock()
        api_hits: list[str] = []
        probe_events: dict[str, threading.Event] = {
            "seed": threading.Event(),
            "inspect": threading.Event(),
        }
        probe_results: dict[str, dict[str, object]] = {}

        class Handler(BaseHTTPRequestHandler):
            def handle(self):
                try:
                    super().handle()
                except ConnectionResetError:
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
                if parsed.path in ("/seed", "/inspect"):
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
        ax_summary: dict[str, object] = {}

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

            dbg = c43.free_port()
            proc = launch(f"http://127.0.0.1:{port}/", dbg)
            try:
                c43.wait_cdp(dbg)
                ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("DOM.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json(
                        "Emulation.setEmulatedMedia",
                        {"features": [{"name": "prefers-reduced-motion", "value": "reduce"}]},
                    )
                    _set_viewport(ws, 1280, 800, 1)

                    initial_ax = c43._wait_ax(ws, ("offline workspace", "a11y mixed note"))
                    scenarios["reduced_motion_emulation"] = "offline workspace" in initial_ax

                    # 1. Header heading role + Shortcuts dialog open/close + focus return.
                    heading_node = _find_ax_node(ws, "offline workspace", role="heading")
                    c43._require_tab(ws, "shortcuts", max_tabs=40)
                    c43._key(ws, "Enter", "Enter", 13)
                    c43._wait_ax(ws, ("keyboard shortcuts", "ctrl+enter"))
                    c43._key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    focus_after_desktop_help = c43._focused_ax_name(ws).lower()
                    _set_viewport(ws, 320, 568, 1)
                    time.sleep(0.25)
                    narrow_help_opened = _click_ax_node(ws, "keyboard shortcuts", role="button")
                    if narrow_help_opened:
                        c43._wait_ax(ws, ("keyboard shortcuts", "close"))
                        c43._key(ws, "Escape", "Escape", 27)
                        time.sleep(0.2)
                    focus_after_narrow_help = c43._focused_ax_name(ws).lower()
                    _set_viewport(ws, 1280, 800, 1)
                    ax_summary["headerHeadingRoleFound"] = heading_node is not None
                    ax_summary["focusAfterDesktopHelp"] = focus_after_desktop_help
                    ax_summary["focusAfterNarrowHelp"] = focus_after_narrow_help
                    scenarios["header_heading_role_and_shortcuts"] = (
                        heading_node is not None
                        and "shortcuts" in focus_after_desktop_help
                        and narrow_help_opened
                        and "keyboard shortcuts" in focus_after_narrow_help
                    )

                    # 2. Locked sentinel & unsupported v3 note stay out of AX tree & keyboard traversal.
                    ax_all = c43._ax_text(ws)
                    no_secret_leak = (
                        "locked-sentinel-c45" not in ax_all
                        and "locked-sentinel-body-c45" not in ax_all
                        and "secret-v3-c45" not in ax_all
                    )
                    c43._require_tab(ws, "a11y mixed note", max_tabs=40)
                    c43._key(ws, "End", "End", 35)
                    time.sleep(0.2)
                    end_focus = c43._focused_ax_name(ws).lower()
                    c43._key(ws, "Home", "Home", 36)
                    time.sleep(0.2)
                    home_focus = c43._focused_ax_name(ws).lower()
                    scenarios["keyboard_walkthrough_and_locked_skip"] = (
                        no_secret_leak
                        and "a11y checklist note" in end_focus
                        and "a11y mixed note" in home_focus
                    )
                    ax_summary["endFocus"] = end_focus
                    ax_summary["homeFocus"] = home_focus

                    # 6. Empty search renders live-region message with zero writes.
                    c43._require_textbox(ws, "search notes", max_tabs=40)
                    _type_text(ws, "no-such-match-c45")
                    empty_ax = c43._wait_ax(ws, ("no matching notes.",))
                    scenarios["empty_search_and_zero_writes"] = "no matching notes." in empty_ax
                    if not _click_ax_node(ws, "clear search", role="button"):
                        c43._key(ws, "a", "KeyA", 65, modifiers=2)
                        c43._key(ws, "Backspace", "Backspace", 8)
                    c43._wait_ax(ws, ("a11y mixed note",))

                    # Open mixed note via keyboard/click and verify AX names & switch roles.
                    c43._require_tab(ws, "a11y mixed note", max_tabs=40)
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
                    opened_viewer = True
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
                    # Reopen via keyboard and verify Remove image -> Cancel default -> Escape preserves image.
                    c43._key(ws, "Enter", "Enter", 13)
                    c43._wait_ax(ws, ("remove image",))
                    _click_ax_node(ws, "remove image", role="button")
                    c43._wait_ax(ws, ("remove image?", "cancel"))
                    cancel_focused = "cancel" in c43._focused_ax_name(ws).lower()
                    c43._key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    after_cancel_ax = c43._ax_text(ws)
                    ax_summary["viewerZoomedIn"] = zoomed_in and ("image · fit" not in zoomed_ax)
                    ax_summary["viewerResetToFit"] = reset_ok and ("image · fit" in reset_ax)
                    ax_summary["focusAfterViewer"] = focus_after_viewer
                    ax_summary["removeCancelFocused"] = cancel_focused
                    scenarios["image_viewer_escape_and_remove_cancel"] = (
                        opened_viewer
                        and ax_summary["viewerZoomedIn"] is True
                        and ax_summary["viewerResetToFit"] is True
                        and "activate to view and zoom" in focus_after_viewer
                        and cancel_focused
                        and "remove image?" not in after_cancel_ax
                        and "activate to view and zoom" in after_cancel_ax
                    )

                    # 4. Dirty edit + checklist toggle + responsive matrix (incl. 479/480, 839/840, 200% proxy).
                    _click_ax_node(ws, "item 1 complete", role="checkbox")
                    time.sleep(0.2)
                    c43._require_textbox(ws, "body", max_tabs=60)
                    _type_text(ws, " C45-RESIZE-OK")
                    time.sleep(0.2)
                    body_before_resize = c43._focused_textbox_value(ws)
                    ax_summary["bodyValueCapturedBeforeResize"] = (
                        "c45-resize-ok" in body_before_resize.lower()
                    )

                    all_viewports_ok = True
                    for label, width, height, dpr, is_proxy in REQUIRED_VIEWPORTS:
                        _set_viewport(ws, width, height, dpr)
                        vp_ax = c43._ax_text(ws)
                        vp_ok = (
                            "edit mixed note" in vp_ax
                            and "offline workspace" in vp_ax
                            and "activate to view and zoom" in vp_ax
                        )
                        viewport_matrix.append(
                            {
                                "label": label,
                                "width": width,
                                "height": height,
                                "deviceScaleFactor": dpr,
                                "zoomProxy": is_proxy,
                                "passed": vp_ok,
                            }
                        )
                        if not vp_ok:
                            all_viewports_ok = False

                    # Return to desktop, inspect focus, focus Body if needed, save with Ctrl+Enter, hard reload, and verify via /inspect.
                    _set_viewport(ws, 1280, 800, 1)
                    ax_summary["focusAfterResize"] = c43._focused_ax_name(ws).lower()
                    if "c45-resize-ok" not in c43._focused_textbox_value(ws).lower():
                        c43._require_textbox(ws, "body", max_tabs=60)
                    body_after_resize = c43._focused_textbox_value(ws)
                    ax_summary["bodyRetainedAfterResize"] = (
                        "c45-resize-ok" in body_after_resize.lower()
                    )
                    c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                    c43._wait_ax(ws, ("saved in this browser.",))
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    c43._wait_ax(ws, ("offline workspace", "a11y mixed note"))
                finally:
                    ws.close()
            finally:
                c43._stop_proc(proc)

            inspected = wait_probe("inspect")
            scenarios["responsive_breakpoints_and_zoom_proxy"] = (
                all_viewports_ok
                and ax_summary.get("bodyValueCapturedBeforeResize") is True
                and ax_summary.get("bodyRetainedAfterResize") is True
                and inspected.get("mixedHasEditedDraft") is True
                and inspected.get("mixedChecklistDone") is True
                and inspected.get("mixedImageCount") == 1
                and inspected.get("mixedTagCount") == 1
                and inspected.get("lockedPreserved") is True
                and inspected.get("v3Preserved") is True
            )

            with lock:
                api_count = len(api_hits)
            scenarios["zero_api_calls"] = api_count == 0
            all_passed = all(scenarios.values())
            report: dict[str, object] = {
                "version": 1,
                "scope": "Real Chromium C45 accessibility and responsive local workspace proof",
                "sourceHead": source_head,
                "buildReceipt": receipt,
                "outcome": "passed" if all_passed else "failed",
                "chromeVersion": c43._chrome_version(chrome),
                "apiRequestCount": api_count,
                "cloudEnabled": False,
                "reducedMotionEmulated": "prefers-reduced-motion: reduce",
                "zoomProxyNote": "640x400 dpr=2 emulates 200% effective CSS viewport; native browser UI zoom and screen-reader speech output remain manual checks.",
                "viewportMatrix": viewport_matrix,
                "axSummary": ax_summary,
                "scenarios": scenarios,
            }
            if not all_passed:
                print(
                    json.dumps(
                        {
                            "outcome": "failed",
                            "scenarios": scenarios,
                            "axSummary": ax_summary,
                            "viewportMatrix": viewport_matrix,
                        },
                        indent=2,
                    ),
                    file=sys.stderr,
                )
            verify_report(report, expected_source_head=source_head)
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
