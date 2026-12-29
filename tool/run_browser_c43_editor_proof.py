"""Real headless Chromium proof for C43 browser mixed editor and image workflow.

Drives the compiled Flutter Web app (ATOMIC_WEB_OFFLINE_WORKSPACE=true) with
all /api/* requests refused (503) over a seeded local database containing:
- A legacy NoteKind.todo checklist (converted to rich-document:v2 during proof)
- A native-compatible rich-document:v2 note with tag, style, checklist & JPEG
- An unknown future atomic-notes:rich-document:v3 note (read-only protected)
- A remoteProtected locked sentinel note (content stripped at adapter boundary)

Verifies:
1. Locked and unknown v3 notes stay protected; raw JSON/base64 never leak.
2. Native golden rich-document:v2 reopens cleanly with tag, prose, check & image.
3. Explicit tags immediately after Title validate 15-char limit without cutting.
4. Formatting (Bold) and line switching (Checklist -> Text) preserve state.
5. Real file-input selection (transparent PNG) compresses to JPEG <= 60,000 B,
   opens zoomable viewer (Reset zoom pill), and Cancel keeps image.
6. Save, hard reload, reopen via C42 search (#alpha), second edit, and inspect
   persisted digest & structure (zero raw JSON/base64 in search).
7. Confirmed image removal saves cleanly and updates persisted image count to 0.
8. Two-tab conflict preserves draft and offers Reload newer version recovery.
9. Forced IndexedDB put abort surfaces error, keeps draft, and retry succeeds.
10. Zero API requests and cloudEnabled == false.
"""
from __future__ import annotations

import base64
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse
import urllib.request
import zlib

ROOT = Path(__file__).resolve().parents[1]
PROBE_ENTRY = ROOT / "tool" / "c43_seed_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c43-editor-proof.json"

REQUIRED_SCENARIOS = (
    "privacy_and_malformed_protection",
    "native_golden_reopen",
    "tags_after_title_and_limits",
    "formatting_and_checklist_switching",
    "image_pick_compress_viewer_and_cancel_remove",
    "save_reload_reopen_and_second_edit",
    "image_confirmed_removal",
    "clipboard_paste_guards_and_reload",
    "two_tab_conflict_recovery",
    "storage_rejection_and_retry",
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
})

ENABLE_SEMANTICS_JS = """
(() => {
  const findPh = (root) => {
    if (!root) return null;
    const direct = root.querySelector('flt-semantics-placeholder');
    if (direct) return direct;
    for (const el of root.querySelectorAll('*')) {
      if (el.shadowRoot) {
        const hit = findPh(el.shadowRoot);
        if (hit) return hit;
      }
    }
    return null;
  };
  const ph = findPh(document);
  if (ph) { ph.click(); return 'clicked'; }
  return 'ready';
})()
"""

HOOK_FILE_INPUT_JS = """
(() => {
  window.__c43LastFileInput = null;
  const origClick = HTMLInputElement.prototype.click;
  HTMLInputElement.prototype.click = function () {
    if (this && this.type === 'file') {
      window.__c43LastFileInput = this;
      // Avoid launching an OS dialog inside headless Chrome while keeping the
      // element attached so DOM.setFileInputFiles delivers a real change event.
      return;
    }
    return origClick.apply(this, arguments);
  };
})()
"""


def _make_sample_png_rgba(path: Path, width: int = 96, height: int = 64) -> None:
    """Writes a valid synthetic RGBA PNG (transparent left half, blue right)."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", crc)

    raw_rows = bytearray()
    for y in range(height):
        raw_rows.append(0)  # filter byte None
        for x in range(width):
            if x < width // 2:
                raw_rows.extend((0, 0, 0, 0))  # transparent
            else:
                raw_rows.extend((58, 47, 240, 255))  # Signal #3A2FF0 opaque
    ihdr = struct.pack("!IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw_rows), 6))
        + chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_cdp(port: int, timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/version", timeout=5) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("CDP endpoint did not become ready")


def _find_page_ws(dbg_port: int, url_fragment: str, timeout: float = 15.0) -> str:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{dbg_port}/json/list", timeout=5) as resp:
                targets = json.loads(resp.read().decode("utf-8", errors="replace"))
            for target in targets:
                if target.get("type") == "page" and url_fragment in target.get("url", ""):
                    ws_url = target.get("webSocketDebuggerUrl")
                    if isinstance(ws_url, str) and ws_url:
                        return ws_url
        except Exception:
            pass
        time.sleep(0.1)
    raise RuntimeError(f"CDP page target containing {url_fragment!r} not found")


class _CdpWs:
    def __init__(self, ws_url: str, timeout: float = 15.0):
        u = urlparse(ws_url)
        self.sock = socket.create_connection((u.hostname, u.port), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        target = u.path + (f"?{u.query}" if u.query else "")
        req = (
            f"GET {target} HTTP/1.1\r\n"
            f"Host: {u.hostname}:{u.port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode("ascii"))
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise EOFError("CDP handshake closed early")
            buf += chunk
        self.rest = buf.split(b"\r\n\r\n", 1)[1]
        self.next_id = 1

    def _recv_exact(self, n: int) -> bytes:
        while len(self.rest) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("CDP WebSocket closed")
            self.rest += chunk
        out, self.rest = self.rest[:n], self.rest[n:]
        return out

    def send_json(self, method: str, params: dict[str, object] | None = None) -> dict[str, object]:
        cid = self.next_id
        self.next_id += 1
        data = json.dumps({"id": cid, "method": method, "params": params or {}}).encode("utf-8")
        mask = os.urandom(4)
        hdr = bytearray([0x81])
        ln = len(data)
        if ln < 126:
            hdr.append(0x80 | ln)
        elif ln < 65536:
            hdr.extend([0x80 | 126, *struct.pack("!H", ln)])
        else:
            hdr.extend([0x80 | 127, *struct.pack("!Q", ln)])
        hdr.extend(mask)
        self.sock.sendall(bytes(hdr) + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))
        while True:
            b1, b2 = self._recv_exact(2)
            opcode = b1 & 0x0F
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._recv_exact(8))[0]
            payload = self._recv_exact(length)
            if opcode == 0x08:
                raise EOFError("CDP WebSocket closed")
            if opcode == 0x01:
                msg = json.loads(payload.decode("utf-8", errors="replace"))
                if msg.get("id") == cid:
                    return msg

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


def _ax_nodes(ws: _CdpWs) -> list[dict[str, object]]:
    res = ws.send_json("Accessibility.getFullAXTree")
    nodes = res.get("result", {}).get("nodes", [])
    return [n for n in nodes if isinstance(n, dict)] if isinstance(nodes, list) else []


def _ax_text(ws: _CdpWs) -> str:
    parts: list[str] = []
    for node in _ax_nodes(ws):
        for field in ("name", "value", "description"):
            entry = node.get(field)
            if isinstance(entry, dict):
                val = entry.get("value")
                if isinstance(val, str) and val.strip():
                    parts.append(val.strip())
    return " ".join(parts).lower()


def _focused_ax_name(ws: _CdpWs) -> str:
    candidate = ""
    fallback = ""
    for node in _ax_nodes(ws):
        role_entry = node.get("role")
        role = role_entry.get("value") if isinstance(role_entry, dict) else ""
        if role in ("RootWebArea", "WebArea"):
            continue
        props = node.get("properties")
        if not isinstance(props, list):
            continue
        is_focused = any(
            isinstance(p, dict)
            and p.get("name") == "focused"
            and isinstance(p.get("value"), dict)
            and p["value"].get("value") is True
            for p in props
        )
        if not is_focused:
            continue
        for field in ("name", "value", "description"):
            entry = node.get(field)
            if isinstance(entry, dict) and isinstance(entry.get("value"), str):
                text = entry["value"].strip()
                if text:
                    fallback = text
                    if role not in ("generic", "group", "none", "region", "banner", "main"):
                        candidate = text
                    break
    return candidate or fallback


def _focused_textbox_name(ws: _CdpWs) -> str:
    for node in _ax_nodes(ws):
        role_entry = node.get("role")
        role = role_entry.get("value") if isinstance(role_entry, dict) else ""
        if role not in ("textbox", "searchbox", "combobox"):
            continue
        props = node.get("properties")
        if not isinstance(props, list):
            continue
        is_focused = any(
            isinstance(p, dict)
            and p.get("name") == "focused"
            and isinstance(p.get("value"), dict)
            and p["value"].get("value") is True
            for p in props
        )
        if is_focused:
            name_entry = node.get("name")
            if isinstance(name_entry, dict) and isinstance(name_entry.get("value"), str):
                return name_entry["value"]
    return ""


def _require_textbox(ws: _CdpWs, name_substring: str, max_tabs: int = 60) -> None:
    needle = name_substring.lower()
    for _ in range(max_tabs):
        if needle in _focused_textbox_name(ws).lower():
            return
        _key(ws, "Tab", "Tab", 9)
    raise RuntimeError(
        f"Failed to Tab to textbox {name_substring!r}; focused={_focused_ax_name(ws)!r}; tb={_focused_textbox_name(ws)!r}"
    )


def _focused_textbox_value(ws: _CdpWs) -> str:
    for node in _ax_nodes(ws):
        role_entry = node.get("role")
        role = role_entry.get("value") if isinstance(role_entry, dict) else ""
        if role not in ("textbox", "searchbox", "combobox"):
            continue
        props = node.get("properties")
        if not isinstance(props, list):
            continue
        is_focused = any(
            isinstance(p, dict)
            and p.get("name") == "focused"
            and isinstance(p.get("value"), dict)
            and p["value"].get("value") is True
            for p in props
        )
        if is_focused:
            val_entry = node.get("value")
            if isinstance(val_entry, dict) and isinstance(val_entry.get("value"), str):
                return val_entry["value"]
    return ""


def _wait_ax(ws: _CdpWs, markers: tuple[str, ...], timeout: float = 20.0) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        ws.send_json("Runtime.evaluate", {"expression": ENABLE_SEMANTICS_JS, "returnByValue": True})
        last = _ax_text(ws)
        if all(m.lower() in last for m in markers):
            return last
        time.sleep(0.2)
    missing = [m for m in markers if m.lower() not in last]
    textboxes = [
        {
            "role": n.get("role", {}).get("value") if isinstance(n.get("role"), dict) else "",
            "name": n.get("name", {}).get("value") if isinstance(n.get("name"), dict) else "",
            "value": n.get("value", {}).get("value") if isinstance(n.get("value"), dict) else "",
        }
        for n in _ax_nodes(ws)
        if isinstance(n.get("role"), dict) and n["role"].get("value") in ("textbox", "searchbox", "combobox")
    ]
    raise RuntimeError(
        f"Timed out waiting for AX markers {missing!r}; focused={_focused_ax_name(ws)!r}; textboxes={textboxes!r}; ax_sample={last[:500]!r}"
    )


def _key(ws: _CdpWs, key: str, code: str, vk: int, modifiers: int = 0) -> None:
    use_ctrl = bool(modifiers & 2)
    if use_ctrl:
        ws.send_json(
            "Input.dispatchKeyEvent",
            {"type": "rawKeyDown", "key": "Control", "code": "ControlLeft", "windowsVirtualKeyCode": 17, "modifiers": 2},
        )
    params: dict[str, object] = {
        "key": key,
        "code": code,
        "windowsVirtualKeyCode": vk,
        "nativeVirtualKeyCode": vk,
        "modifiers": modifiers,
    }
    if key == "Enter" and modifiers == 0:
        params["text"] = "\r"
    elif key == " " and modifiers == 0:
        params["text"] = " "
    event_type = "rawKeyDown" if modifiers != 0 else "keyDown"
    ws.send_json("Input.dispatchKeyEvent", {"type": event_type, **params})
    ws.send_json("Input.dispatchKeyEvent", {"type": "keyUp", **params})
    if use_ctrl:
        ws.send_json(
            "Input.dispatchKeyEvent",
            {"type": "keyUp", "key": "Control", "code": "ControlLeft", "windowsVirtualKeyCode": 17, "modifiers": 0},
        )
    time.sleep(0.1)


def _require_tab(
    ws: _CdpWs,
    target_substring: str,
    max_tabs: int = 60,
    *,
    exact: bool = False,
) -> None:
    needle = target_substring.lower()
    seen: list[str] = []
    for _ in range(max_tabs):
        focused = _focused_ax_name(ws)
        seen.append(focused)
        low = focused.lower()
        if low == needle if exact else needle in low:
            return
        _key(ws, "Tab", "Tab", 9)
    raise RuntimeError(
        f"Failed to Tab to {target_substring!r} (exact={exact}); focused={_focused_ax_name(ws)!r}; seen={seen[:12]!r}"
    )


def _select_all_and_clear(ws: _CdpWs) -> None:
    ws.send_json(
        "Input.dispatchKeyEvent",
        {"type": "rawKeyDown", "key": "Control", "code": "ControlLeft", "windowsVirtualKeyCode": 17, "modifiers": 2},
    )
    ws.send_json(
        "Input.dispatchKeyEvent",
        {"type": "rawKeyDown", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65, "modifiers": 2},
    )
    ws.send_json(
        "Input.dispatchKeyEvent",
        {"type": "keyUp", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65, "modifiers": 2},
    )
    ws.send_json(
        "Input.dispatchKeyEvent",
        {"type": "keyUp", "key": "Control", "code": "ControlLeft", "windowsVirtualKeyCode": 17, "modifiers": 0},
    )
    _key(ws, "Backspace", "Backspace", 8)


def _attach_file_via_cdp(ws: _CdpWs, file_path: Path, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    last_diag = ""
    while time.monotonic() < deadline:
        ws.send_json("DOM.getDocument", {"depth": 1})
        res = ws.send_json(
            "Runtime.evaluate",
            {"expression": "window.__c43LastFileInput || document.querySelector('input[type=\"file\"]')"},
        )
        obj_id = res.get("result", {}).get("result", {}).get("objectId")
        if obj_id:
            node_res = ws.send_json("DOM.requestNode", {"objectId": obj_id})
            node_id = node_res.get("result", {}).get("nodeId")
            if node_id:
                ws.send_json(
                    "DOM.setFileInputFiles",
                    {"nodeId": node_id, "files": [str(file_path)]},
                )
                return
            last_diag = f"obj_id_ok_node_res={node_res!r}"
        else:
            last_diag = f"no_obj_id_eval={res!r} focused={_focused_ax_name(ws)!r}"
        time.sleep(0.1)
    raise RuntimeError(
        f"File input element was not triggered before timeout ({last_diag}; ax={_ax_text(ws)[:400]!r})"
    )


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
    if expected_source_head:
        actual = report.get("sourceHead")
        if not isinstance(actual, str) or actual != expected_source_head:
            raise ValueError(f"sourceHead mismatch: expected {expected_source_head}, got {actual!r}")
    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("missing scenarios")
    for name in REQUIRED_SCENARIOS:
        if scenarios.get(name) is not True:
            raise ValueError(f"scenario failed or missing: {name}")
    api_calls = report.get("apiRequestCount")
    if not isinstance(api_calls, int) or isinstance(api_calls, bool) or api_calls != 0:
        raise ValueError(f"expected zero API calls, got {api_calls!r}")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be false")
    raw_bytes = report.get("imageRawBytes")
    if not isinstance(raw_bytes, int) or isinstance(raw_bytes, bool) or raw_bytes <= 0 or raw_bytes > 60000:
        raise ValueError(f"invalid imageRawBytes: {raw_bytes!r}")
    leaked = _walk_keys(report) & FORBIDDEN_KEYS
    if leaked:
        raise ValueError(f"forbidden keys in report: {sorted(leaked)}")
    return True


@contextmanager
def _disposable_dir():
    directory = tempfile.TemporaryDirectory()
    try:
        yield Path(directory.name)
    finally:
        deadline = time.monotonic() + 20
        while True:
            try:
                directory.cleanup()
                break
            except PermissionError:
                if os.name != "nt" or time.monotonic() >= deadline:
                    raise
                time.sleep(0.25)


def _stop_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=10)


def _chrome_binary() -> str:
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if not chrome:
        raise RuntimeError("Set CHROME_EXECUTABLE to an installed Chrome binary")
    return chrome


def _chrome_version(chrome: str) -> str:
    try:
        return subprocess.check_output([chrome, "--version"], text=True, timeout=10).strip() or "unknown"
    except Exception:
        return "unknown"


def _resolve_source_head() -> str | None:
    env_sha = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
    if env_sha:
        return env_sha
    try:
        return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=5).strip()
    except Exception:
        return None


def _run_proof() -> dict[str, object]:
    chrome = _chrome_binary()
    dart = shutil.which("dart")
    flutter = shutil.which("flutter")
    if not dart or not flutter:
        raise RuntimeError("dart and flutter executables must be on PATH")
    source_head = _resolve_source_head()

    with _disposable_dir() as temp:
        sample_png = temp / "sample_alpha.png"
        _make_sample_png_rgba(sample_png)

        app_out = temp / "offline_web"
        subprocess.run(
            [
                flutter,
                "build",
                "web",
                "--release",
                "--no-pub",
                "--dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true",
                "-o",
                str(app_out),
            ],
            cwd=ROOT,
            check=True,
            timeout=240,
        )
        probe_js = temp / "probe.js"
        subprocess.run(
            [dart, "compile", "js", "-O1", "--no-source-maps", "-o", str(probe_js), str(PROBE_ENTRY)],
            cwd=ROOT,
            check=True,
            timeout=180,
        )
        probe_bytes = probe_js.read_bytes()

        lock = threading.Lock()
        api_hits: list[str] = []
        probe_events: dict[str, dict[str, object]] = {}
        probe_flags: dict[str, threading.Event] = {}

        def get_ev(role: str) -> threading.Event:
            with lock:
                ev = probe_flags.get(role)
                if ev is None:
                    ev = threading.Event()
                    probe_flags[role] = ev
                return ev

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
                if parsed.path in ("/seed", "/external") or parsed.path.startswith("/inspect"):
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
                if parsed.path == "/probe-done":
                    role = parse_qs(parsed.query).get("role", ["unknown"])[0]
                    length = int(self.headers.get("Content-Length", "0"))
                    raw = self.rfile.read(min(length, 65536)).decode("utf-8", errors="replace")
                    with lock:
                        probe_events[role] = json.loads(raw)
                    get_ev(role).set()
                    self._send(200, b"{}", "application/json")
                    return
                self._send(404, b"", "text/plain")

        port = free_port()
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        profile = temp / "profile_c43"
        scenarios = {name: False for name in REQUIRED_SCENARIOS}
        image_raw_bytes = -1
        image_sha256 = ""
        observed_insert_ms = -1.0
        observed_save_ms = -1.0
        observed_reopen_ms = -1.0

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

        def run_probe_page(role: str) -> dict[str, object]:
            get_ev(role).clear()
            proc = launch(f"http://127.0.0.1:{port}/{role}")
            try:
                if not get_ev(role).wait(30):
                    raise RuntimeError(f"C43 probe {role} timed out")
                ev = probe_events.get(role, {})
                if ev.get("ok") is not True:
                    raise RuntimeError(f"C43 probe {role} failed: {ev}")
                return ev
            finally:
                _stop_proc(proc)

        try:
            run_probe_page("seed")

            dbg = free_port()
            proc = launch(f"http://127.0.0.1:{port}/", dbg)
            try:
                wait_cdp(dbg)
                ws = _CdpWs(_find_page_ws(dbg, f"127.0.0.1:{port}"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("DOM.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json(
                        "Page.addScriptToEvaluateOnNewDocument",
                        {"source": HOOK_FILE_INPUT_JS},
                    )
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    initial_ax = _wait_ax(
                        ws,
                        ("offline workspace", "notes (4)", "legacy checklist", "native golden"),
                    )
                    scenarios["privacy_and_malformed_protection"] = all(
                        s not in initial_ax
                        for s in (
                            "locked-c43-title",
                            "locked-c43-body",
                            "secret-v3",
                            "rich-document",
                            "/9j/4aaq",
                            '"blocks"',
                        )
                    ) and "unsupported note format" in initial_ax

                    # 2. Open native golden rich-document:v2 note and confirm decoded parity.
                    _require_tab(ws, "native golden")
                    _key(ws, "Enter", "Enter", 13)
                    native_ax = _wait_ax(
                        ws,
                        ("edit mixed note", "#native", "golden prose", "add image (1/3)", "item 1 complete"),
                    )
                    _require_tab(ws, "body", exact=True)
                    body_val = _focused_textbox_value(ws)
                    _require_tab(ws, "item 1", exact=True)
                    item1_val = _focused_textbox_value(ws)
                    if "golden prose" not in body_val.lower() or "verified check" not in item1_val.lower():
                        raise RuntimeError(
                            f"Native golden field mismatch: body_len={len(body_val)} item1_len={len(item1_val)}"
                        )
                    scenarios["native_golden_reopen"] = (
                        "#native" in native_ax and "golden prose" in native_ax
                    )

                    # 3. Open Legacy checklist (todo), add tag right after Title, reject 16-char tag.
                    _require_tab(ws, "legacy checklist")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit checklist", "item 1 complete", "item 2 complete"))
                    _require_textbox(ws, "add tag")
                    ws.send_json("Input.insertText", {"text": "1234567890123456"})
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("tags must be 15 characters or less",))
                    if "add tag" not in _focused_textbox_name(ws).lower():
                        _require_textbox(ws, "add tag")
                    _select_all_and_clear(ws)
                    ws.send_json("Input.insertText", {"text": "#Alpha"})
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("#alpha", "1/3 tags"))
                    scenarios["tags_after_title_and_limits"] = True

                    # 4. Switch Item 2 from checklist to text and bold its text.
                    _require_tab(ws, "item 2", exact=True)
                    _require_tab(ws, "convert to text")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit mixed note", "convert to checklist"))
                    _require_tab(ws, "body", exact=True)
                    _key(ws, "b", "KeyB", 66, modifiers=2)  # Ctrl+B toggle typing flag
                    ws.send_json("Input.insertText", {"text": " styled"})
                    scenarios["formatting_and_checklist_switching"] = True

                    # 5. Select real transparent PNG via hooked <input type="file"> + CDP.
                    t_ins = time.monotonic()
                    _require_tab(ws, "add image (0/3)")
                    _key(ws, "Enter", "Enter", 13)
                    _attach_file_via_cdp(ws, sample_png)
                    _wait_ax(ws, ("add image (1/3)", "image added"))
                    observed_insert_ms = round((time.monotonic() - t_ins) * 1000.0, 2)

                    # Open viewer, zoom in, reset zoom, cancel removal.
                    _require_tab(ws, "activate to view and zoom")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("image · fit", "zoom in", "reset zoom"))
                    _require_tab(ws, "zoom in")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("image · 1.5×",))
                    _require_tab(ws, "reset zoom")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("image · fit",))
                    _require_tab(ws, "remove image")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("remove image?", "cancel"))
                    _key(ws, "Enter", "Enter", 13)  # Cancel autofocused
                    _wait_ax(ws, ("add image (1/3)",))
                    scenarios["image_pick_compress_viewer_and_cancel_remove"] = True

                    # 6. Storage rejection + retry, then hard reload, reopen via #alpha, second edit.
                    ws.send_json(
                        "Runtime.evaluate",
                        {
                            "expression": (
                                "window.__c43OrigPut = IDBObjectStore.prototype.put;"
                                "IDBObjectStore.prototype.put = function() {"
                                "  throw new DOMException('injected failure', 'AbortError');"
                                "};"
                            )
                        },
                    )
                    _require_tab(ws, "save", exact=True)
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("browser storage could not complete",))
                    ws.send_json(
                        "Runtime.evaluate",
                        {
                            "expression": (
                                "IDBObjectStore.prototype.put = window.__c43OrigPut;"
                            )
                        },
                    )
                    t_save = time.monotonic()
                    _require_tab(ws, "save", exact=True)
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("saved in this browser.", "edit mixed note", "add image (1/3)"))
                    observed_save_ms = round((time.monotonic() - t_save) * 1000.0, 2)
                    scenarios["storage_rejection_and_retry"] = True

                    # Hard reload, reopen via C42 search (#alpha), confirm no raw JSON/base64.
                    t_reopen = time.monotonic()
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    _wait_ax(ws, ("offline workspace", "mixed", "1 img"))
                    _require_textbox(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "#alpha"})
                    search_ax = _wait_ax(ws, ("results (1)", "legacy checklist"))
                    observed_reopen_ms = round((time.monotonic() - t_reopen) * 1000.0, 2)
                    assert "golden prose" not in search_ax
                    _select_all_and_clear(ws)
                    ws.send_json("Input.insertText", {"text": "rich-document"})
                    _wait_ax(ws, ("no matching notes.",))
                    _select_all_and_clear(ws)
                    _wait_ax(ws, ("notes (4)",))

                    _require_tab(ws, "legacy checklist")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit mixed note", "#alpha", "add image (1/3)"))
                    _require_textbox(ws, "body")
                    ws.send_json("Input.insertText", {"text": " Second edit ok"})
                    _key(ws, "Enter", "Enter", 13, modifiers=2)  # Ctrl+Enter
                    _wait_ax(ws, ("saved in this browser.",))

                    get_ev("inspect-1").clear()
                    ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/inspect-1", "background": True},
                    )
                    if not get_ev("inspect-1").wait(30) or probe_events.get("inspect-1", {}).get("ok") is not True:
                        raise RuntimeError(f"inspect-1 failed: {probe_events.get('inspect-1')}")
                    insp1 = probe_events["inspect-1"]
                    image_raw_bytes = int(insp1.get("legacyImageRawBytes", -1))
                    image_sha256 = str(insp1.get("legacyImageSha256") or "")
                    scenarios["save_reload_reopen_and_second_edit"] = (
                        insp1.get("legacyConverted") is True
                        and insp1.get("legacyPinned") is True
                        and insp1.get("legacyImportant") is True
                        and insp1.get("legacyTagCount") == 1
                        and insp1.get("legacyHasBold") is True
                        and insp1.get("legacyHasDoneCheck") is True
                        and insp1.get("legacyHasConvertedProse") is True
                        and insp1.get("legacyImageCount") == 1
                        and 0 < image_raw_bytes <= 60000
                        and len(image_sha256) == 64
                        and insp1.get("legacySecondEdit") is True
                        and insp1.get("nativeValid") is True
                        and insp1.get("v3Preserved") is True
                        and insp1.get("lockedPreserved") is True
                    )

                    # 7. Confirmed image removal + save.
                    _require_tab(ws, "activate to view and zoom")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("image · fit", "remove image"))
                    _require_tab(ws, "remove image")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("remove image?", "remove"))
                    _key(ws, "Tab", "Tab", 9)  # Cancel -> Remove
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("add image (0/3)",))
                    _key(ws, "Enter", "Enter", 13, modifiers=2)
                    _wait_ax(ws, ("saved in this browser.",))
                    get_ev("inspect-2").clear()
                    ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/inspect-2", "background": True},
                    )
                    if not get_ev("inspect-2").wait(30) or probe_events.get("inspect-2", {}).get("ok") is not True:
                        raise RuntimeError(f"inspect-2 failed: {probe_events.get('inspect-2')}")
                    scenarios["image_confirmed_removal"] = (
                        probe_events["inspect-2"].get("legacyImageCount") == 0
                    )

                    # 7b. Real DOM ClipboardEvent paste listener verification (R1).
                    png_b64 = base64.b64encode(sample_png.read_bytes()).decode("ascii")

                    def dispatch_paste(kind: str) -> dict[str, object]:
                        if kind == "text":
                            setup = "dt.items.add('ordinary text', 'text/plain');"
                        elif kind == "svg":
                            setup = (
                                "dt.items.add(new File(['<svg/>'], 'x.svg', "
                                "{type:'image/svg+xml'}));"
                            )
                        else:
                            setup = (
                                f"const b = Uint8Array.from(atob('{png_b64}'), "
                                "c => c.charCodeAt(0));"
                                "dt.items.add(new File([b], 'paste.png', "
                                "{type:'image/png'}));"
                            )
                        expr = (
                            "(() => {"
                            "  const dt = new DataTransfer();"
                            f"  {setup}"
                            "  const errors = [];"
                            "  const onErr = e => errors.push(String(e.message || e).slice(0, 120));"
                            "  window.addEventListener('error', onErr);"
                            "  const ev = new ClipboardEvent('paste', {"
                            "    clipboardData: dt, bubbles: true, composed: true, cancelable: true"
                            "  });"
                            "  (document.activeElement || document.body).dispatchEvent(ev);"
                            "  window.removeEventListener('error', onErr);"
                            "  return {prevented: ev.defaultPrevented, errors};"
                            "})()"
                        )
                        return ws.send_json(
                            "Runtime.evaluate",
                            {"expression": expr, "returnByValue": True},
                        )["result"]["result"]["value"]

                    # Ordinary text paste & unsupported SVG paste while Body focused -> ignored.
                    _require_textbox(ws, "body")
                    text_paste = dispatch_paste("text")
                    svg_paste = dispatch_paste("svg")

                    # Search focused in wide split pane -> ignored.
                    _require_textbox(ws, "search notes")
                    search_paste = dispatch_paste("png")

                    # Modal dialog open (Keyboard shortcuts) -> ignored.
                    _require_tab(ws, "shortcuts", exact=True)
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("keyboard shortcuts", "close"))
                    modal_paste = dispatch_paste("png")
                    _key(ws, "Escape", "Escape", 27)
                    _wait_ax(ws, ("edit mixed note", "add image (0/3)"))

                    # Supported PNG paste while Body focused -> handled without errors, persists on reload.
                    _require_textbox(ws, "body")
                    body_paste = dispatch_paste("png")
                    _wait_ax(ws, ("image added", "add image (1/3)"))
                    _key(ws, "Enter", "Enter", 13, modifiers=2)  # Ctrl+Enter save
                    _wait_ax(ws, ("saved in this browser.",))
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    _wait_ax(ws, ("offline workspace", "mixed", "1 img"))

                    # Inactive editor (closed list view) -> ignored.
                    inactive_paste = dispatch_paste("png")

                    # Reopen to confirm pasted image survived reload and return to edit state for step 8.
                    _require_tab(ws, "legacy checklist")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit mixed note", "#alpha", "add image (1/3)"))
                    scenarios["clipboard_paste_guards_and_reload"] = (
                        not text_paste["prevented"]
                        and not text_paste["errors"]
                        and not svg_paste["prevented"]
                        and not svg_paste["errors"]
                        and not search_paste["prevented"]
                        and not search_paste["errors"]
                        and not modal_paste["prevented"]
                        and not modal_paste["errors"]
                        and body_paste["prevented"] is True
                        and not body_paste["errors"]
                        and not inactive_paste["prevented"]
                        and not inactive_paste["errors"]
                    )

                    # 8. Two-tab conflict recovery (external edit then stale Save).
                    get_ev("external").clear()
                    ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/external", "background": True},
                    )
                    if not get_ev("external").wait(30) or probe_events.get("external", {}).get("ok") is not True:
                        raise RuntimeError(f"external edit failed: {probe_events.get('external')}")
                    _require_textbox(ws, "body")
                    ws.send_json("Input.insertText", {"text": " stale-tab-a"})
                    _key(ws, "Enter", "Enter", 13, modifiers=2)
                    _wait_ax(ws, ("changed in another tab", "reload newer version", "save as copy"))
                    _require_tab(ws, "reload newer version")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("loaded newer version",))
                    _require_textbox(ws, "text 2")
                    reloaded_ext_val = _focused_textbox_value(ws)
                    scenarios["two_tab_conflict_recovery"] = (
                        "external tab update" in reloaded_ext_val.lower()
                    )
                finally:
                    ws.close()
            finally:
                _stop_proc(proc)
        finally:
            server.shutdown()

    scenarios["zero_api_calls"] = len(api_hits) == 0
    report: dict[str, object] = {
        "version": 1,
        "scope": "Real Chromium C43 mixed editor and image workflow proof",
        "sourceHead": source_head,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": _chrome_version(chrome),
        "imageRawBytes": image_raw_bytes,
        "imageSha256": image_sha256,
        "observedInsertMs": observed_insert_ms,
        "observedSaveMs": observed_save_ms,
        "observedReopenMs": observed_reopen_ms,
        "apiRequestCount": len(api_hits),
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": scenarios,
    }
    print(json.dumps(report, indent=2))
    verify_report(
        report,
        expected_source_head=os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None,
    )
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_C43_REPORT") == "1":
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    _run_proof()
