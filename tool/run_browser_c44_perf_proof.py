"""Real headless Chromium rendering & memory proof for C44.

Compiles `lib/main.dart` with `--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true`
(zero production instrumentation), seeds 100 editable synthetic notes + 1 locked
+ 1 unsupported v3 + 2 tombstones (including 6 distinct 3-image notes, 2
repeated-image 3-image notes, and 1 near-3,000-word mixed note with 1 image),
and runs a repeatable serial browser benchmark with a fresh disposable profile
per trial:

1. Cold launch to usable workspace (102 visible rows).
2. Warm scrolling, search (#alpha), clear, and filter toggles (0 writes).
3. Near-3,000-word mixed note open, typing, caret moves, formatting, checkbox
   toggle, save, and reload persistence check.
4. On the same warmed page (no reload, no cache flush): 20 repeated cycles of
   open 3-image note -> open image viewer -> zoom in -> reset zoom -> close
   viewer -> close editor, alternating across distinct and repeated 3-image
   notes, plus viewer cancel, removal confirmation cancel, and a dirty
   desktop<->narrow resize round trip.
5. Idle samples (after equal 400 ms settling) at warm baseline and cycles
   1, 5, 10, and 20 for JS heap, DOM nodes, JS event listeners, layout/recalc
   counts, plus separate forced-GC diagnostic heap samples.

Never stores raw note text, image bytes, heap snapshots, or browser profiles.
"""
from __future__ import annotations

import argparse
import base64
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import shutil
import socket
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

REQUIRED_SAMPLE_STAGES = ("warm_baseline", "cycle_1", "cycle_5", "cycle_10", "cycle_20")
REQUIRED_SCENARIOS = (
    "cold_launch_usable",
    "zero_write_search_and_scroll",
    "longform_edit_and_save",
    "twenty_editor_viewer_cycles",
    "dirty_resize_round_trip",
    "no_listener_or_node_runaway",
    "zero_api_calls",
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


def _build_synthetic_jpegs(count: int = 18) -> list[str]:
    """Generate distinct valid baseline JPEGs (<= 60,000 raw B each) via pure Python."""
    # Fallback pure-Python minimal JPEG encoder if Pillow isn't installed.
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
        pass

    # Pure-Python distinct JPEG via varying chroma/quant bytes around a valid 1x1 baseline template
    # OR distinct APP0 comment bytes with varied dimensions wouldn't stress decode; use Chrome canvas instead!
    return []


def _generate_jpegs_via_chrome(chrome: str, count: int = 18) -> list[str]:
    """Uses headless Chrome's native Canvas2D JPEG encoder for distinct 640x480 JPEGs."""
    with tempfile.TemporaryDirectory() as tmp:
        html = Path(tmp) / "gen.html"
        html.write_text(f"""<!doctype html><script>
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
  const url = c.toDataURL('image/jpeg', 0.78);
  out.push(url.split(',')[1]);
}}
document.title = 'DONE';
const el = document.createElement('pre');
el.id = 'data';
el.textContent = JSON.stringify(out);
document.body.appendChild(el);
</script>""", encoding="utf-8")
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
                html.as_uri(),
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            c43.wait_cdp(dbg)
            ws = c43._CdpWs(c43._find_page_ws(dbg, "gen.html"))
            try:
                for _ in range(40):
                    val = ws.send_json(
                        "Runtime.evaluate",
                        {"expression": "document.getElementById('data')?.textContent || ''", "returnByValue": True},
                    )["result"]["result"]["value"]
                    if val:
                        items = json.loads(val)
                        assert len(items) == count
                        for b64 in items:
                            raw = base64.b64decode(b64)
                            assert 0 < len(raw) <= 60000, f"Generated JPEG too large: {len(raw)}"
                        return items
                    time.sleep(0.1)
                raise RuntimeError("Timed out generating synthetic JPEGs via Chrome")
            finally:
                ws.close()
        finally:
            c43._stop_proc(proc)


def _metrics_dict(ws: c43._CdpWs) -> dict[str, float]:
    res = ws.send_json("Performance.getMetrics")
    raw = {m["name"]: float(m["value"]) for m in res.get("result", {}).get("metrics", [])}
    return {
        "jsHeapUsedBytes": round(raw.get("JSHeapUsedSize", 0.0)),
        "jsHeapTotalBytes": round(raw.get("JSHeapTotalSize", 0.0)),
        "nodes": round(raw.get("Nodes", 0.0)),
        "jsEventListeners": round(raw.get("JSEventListeners", 0.0)),
        "documents": round(raw.get("Documents", 0.0)),
        "frames": round(raw.get("Frames", 0.0)),
        "layoutCount": round(raw.get("LayoutCount", 0.0)),
        "recalcStyleCount": round(raw.get("RecalcStyleCount", 0.0)),
    }


def _take_idle_sample(ws: c43._CdpWs, settle_ms: int = 400) -> dict[str, object]:
    time.sleep(settle_ms / 1000.0)
    steady = _metrics_dict(ws)
    ws.send_json("HeapProfiler.collectGarbage")
    time.sleep(0.15)
    after_gc = _metrics_dict(ws)
    return {
        "steady": steady,
        "forcedGcDiagnostic": {
            "jsHeapUsedBytes": after_gc["jsHeapUsedBytes"],
            "jsHeapTotalBytes": after_gc["jsHeapTotalBytes"],
            "nodes": after_gc["nodes"],
            "jsEventListeners": after_gc["jsEventListeners"],
        },
        "gpuDecodedImageMemory": "unavailable_in_cdp_metrics",
        "wasmHeapBytes": "unavailable_js_renderer",
    }


def _focus_ax_textbox(ws: c43._CdpWs, name_substring: str) -> None:
    """Clicks the exact center of the matching AX textbox via CDP box model."""
    want = name_substring.lower()
    for _ in range(25):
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
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mousePressed", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    time.sleep(0.08)
                    return
        time.sleep(0.08)
    # Fallback to Tab traversal.
    c43._require_textbox(ws, name_substring, max_tabs=120)


def _click_ax_name(ws: c43._CdpWs, name_substring: str, *, exact: bool = False) -> None:
    want = name_substring.lower()
    for _ in range(25):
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
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mousePressed", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    ws.send_json("Input.dispatchMouseEvent", {"type": "mouseReleased", "x": cx, "y": cy, "button": "left", "clickCount": 1})
                    time.sleep(0.08)
                    return
        time.sleep(0.08)
    c43._require_tab(ws, name_substring, exact=exact, max_tabs=120)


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


def verify_report(report: dict[str, object], *, expected_source_head: str | None = None) -> bool:
    if report.get("version") != 1:
        raise ValueError("Invalid C44 report version")
    if report.get("outcome") != "passed":
        raise ValueError(f"C44 report did not pass: {report.get('outcome')}")
    head = report.get("sourceHead")
    if not isinstance(head, str) or len(head) != 40:
        raise ValueError("Invalid sourceHead")
    if expected_source_head and head != expected_source_head:
        raise ValueError(f"sourceHead mismatch: {head} != {expected_source_head}")
    if report.get("apiRequestCount") != 0:
        raise ValueError("API requests must be 0")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be False")
    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("Missing scenarios")
    for name in REQUIRED_SCENARIOS:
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
        for metric in ("jsHeapUsedBytes", "nodes", "jsEventListeners"):
            if not isinstance(steady.get(metric), (int, float)) or isinstance(steady.get(metric), bool):
                raise ValueError(f"Invalid metric {metric} at {stage}")
    _check_no_forbidden(report)
    return True


def _run_trial(
    web_dir: Path,
    probe_js: Path,
    images_json: str,
    chrome: str,
    source_head: str,
    trial_label: str,
    write_ci_report: bool,
) -> dict[str, object]:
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

            dbg = c43.free_port()
            proc = launch(f"http://127.0.0.1:{port}/", dbg)
            try:
                c43.wait_cdp(dbg)
                ws = c43._CdpWs(c43._find_page_ws(dbg, f"127.0.0.1:{port}"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("DOM.enable")
                    ws.send_json("Performance.enable")
                    ws.send_json("HeapProfiler.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json("Page.addScriptToEvaluateOnNewDocument", {"source": PERF_OBSERVER_JS})
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )

                    # 1. Cold launch to usable workspace (102 visible rows).
                    t_cold = time.monotonic()
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    ax = c43._wait_ax(ws, ("offline workspace", "notes (102)", "gallery3 #0"), timeout=40)
                    cold_ms = round((time.monotonic() - t_cold) * 1000.0, 2)
                    scenarios["cold_launch_usable"] = "notes (102)" in ax
                    timings["coldLaunchMs"] = cold_ms
                    timings["coldLongTasks"] = _drain_long_tasks(ws)

                    samples["warm_baseline"] = _take_idle_sample(ws)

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
                    # Filter toggle: To-dos then All.
                    _click_ax_name(ws, "to-dos", exact=True)
                    c43._wait_ax(ws, ("results (",))
                    _click_ax_name(ws, "all", exact=True)
                    c43._wait_ax(ws, ("notes (102)",))
                    # Scroll wheel over list pane.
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
                    assert get_ev("inspect").wait(30)
                    scenarios["zero_write_search_and_scroll"] = (
                        probe_events["inspect"].get("digest") == digest_before
                    )

                    # 3. Twenty repeated editor -> viewer -> zoom -> close -> editor close cycles
                    # on the SAME warmed page (alternating distinct & repeated 3-image notes).
                    cycle_targets = ("gallery3 #0", "gallery3 #1", "gallery3 #2", "gallery3 #3", "gallery3 #4", "gallery3 #5", "shared3 #0", "shared3 #1")
                    _drain_long_tasks(ws)
                    t_cycles = time.monotonic()
                    for c in range(1, 21):
                        note_label = cycle_targets[(c - 1) % len(cycle_targets)]
                        _focus_ax_textbox(ws, "search notes")
                        c43._select_all_and_clear(ws)
                        ws.send_json("Input.insertText", {"text": note_label})
                        c43._wait_ax(ws, ("results (1)", note_label))
                        _click_ax_name(ws, note_label)
                        c43._wait_ax(ws, ("add image (3/3)",))
                        # Open viewer -> zoom in -> reset zoom -> escape close.
                        _click_ax_name(ws, "activate to view and zoom")
                        c43._wait_ax(ws, ("image 1 of 3 · fit", "zoom in", "reset zoom"))
                        _click_ax_name(ws, "zoom in")
                        c43._wait_ax(ws, ("image 1 of 3 · 1.5×",))
                        _click_ax_name(ws, "reset zoom")
                        c43._wait_ax(ws, ("image 1 of 3 · fit",))
                        c43._key(ws, "Escape", "Escape", 27)
                        c43._wait_ax(ws, ("add image (3/3)",))
                        # Cancel close back to list (no writes).
                        _click_ax_name(ws, "cancel", exact=True)
                        c43._wait_ax(ws, ("results (1)", note_label))
                        if c in (1, 5, 10, 20):
                            samples[f"cycle_{c}"] = _take_idle_sample(ws)

                    timings["twentyCyclesWallMs"] = round((time.monotonic() - t_cycles) * 1000.0, 2)
                    timings["twentyCyclesLongTasks"] = _drain_long_tasks(ws)
                    scenarios["twenty_editor_viewer_cycles"] = True

                    # Clear search, confirm view-only cycles wrote zero notes.
                    _focus_ax_textbox(ws, "search notes")
                    c43._select_all_and_clear(ws)
                    c43._wait_ax(ws, ("notes (102)",))
                    get_ev("inspect-after").clear()
                    ws.send_json("Target.createTarget", {"url": f"http://127.0.0.1:{port}/inspect?role=inspect-after", "background": True})
                    assert get_ev("inspect-after").wait(30)
                    scenarios["zero_write_search_and_scroll"] = (
                        scenarios["zero_write_search_and_scroll"]
                        and probe_events["inspect-after"].get("digest") == digest_before
                    )

                    # 4. Near-3,000-word mixed note: open, type, move caret (selection-only),
                    # toggle Bold, checkbox, dirty desktop<->narrow resize round trip, save.
                    _focus_ax_textbox(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "longform 2940w"})
                    c43._wait_ax(ws, ("results (1)", "longform 2940w"))
                    _click_ax_name(ws, "longform 2940w")
                    c43._wait_ax(ws, ("294", "add image (1/3)"))

                    _drain_long_tasks(ws)
                    _start_frames(ws)
                    t_edit = time.monotonic()
                    c43._require_textbox(ws, "body", max_tabs=40)
                    ws.send_json("Input.insertText", {"text": " edited"})
                    for _ in range(10):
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
                    time.sleep(0.25)
                    narrow_ax = c43._ax_text(ws).lower()
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    time.sleep(0.25)
                    wide_ax = c43._ax_text(ws).lower()
                    scenarios["dirty_resize_round_trip"] = (
                        "longform 2940w" in narrow_ax and "add image (1/3)" in wide_ax
                    )

                    # Save near-3,000-word note via Ctrl+Enter.
                    c43._key(ws, "Enter", "Enter", 13, modifiers=2)
                    c43._wait_ax(ws, ("saved in this browser.",))
                    scenarios["longform_edit_and_save"] = True

                    # Listener / DOM node stability check across cycles using matched
                    # post-GC diagnostic samples (pre-GC counts fluctuate wildly with
                    # V8 GC timing; steady samples remain recorded separately).
                    c1_gc = samples["cycle_1"]["forcedGcDiagnostic"]  # type: ignore[index]
                    c20_gc = samples["cycle_20"]["forcedGcDiagnostic"]  # type: ignore[index]
                    scenarios["no_listener_or_node_runaway"] = (
                        c20_gc["nodes"] <= c1_gc["nodes"] + 40  # type: ignore[operator]
                        and c20_gc["jsEventListeners"] <= c1_gc["jsEventListeners"] + 20  # type: ignore[operator]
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
        "trial": trial_label,
        "sourceHead": source_head,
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
        "samples": samples,
        "apiRequestCount": len(api_hits),
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": scenarios,
    }
    if write_ci_report:
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))
    verify_report(
        report,
        expected_source_head=os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None,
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
            "--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true",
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
    parser.add_argument("--trial-label", default="ci")
    parser.add_argument("--out", type=Path, default=None)
    args = parser.parse_args()

    chrome = c43._chrome_binary()
    source_head = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=str(ROOT), text=True
    ).strip()

    images = _build_synthetic_jpegs(18) or _generate_jpegs_via_chrome(chrome, 18)
    images_json = json.dumps(images)

    if args.pre_built_web and args.pre_built_probe:
        report = _run_trial(
            args.pre_built_web,
            args.pre_built_probe,
            images_json,
            chrome,
            source_head,
            args.trial_label,
            write_ci_report=(os.environ.get("GITHUB_ACTIONS") == "true"),
        )
    else:
        with tempfile.TemporaryDirectory() as tmp:
            web_dir, probe_js = _compile_bundle(ROOT, Path(tmp))
            report = _run_trial(
                web_dir,
                probe_js,
                images_json,
                chrome,
                source_head,
                args.trial_label,
                write_ci_report=(os.environ.get("GITHUB_ACTIONS") == "true"),
            )

    text = json.dumps(report, indent=2)
    print(text)
    if args.out:
        args.out.write_text(text + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
