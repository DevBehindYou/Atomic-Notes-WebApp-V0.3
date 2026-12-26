"""Real headless Chromium keyboard-first proof for C41 local workspace.

Drives the compiled Flutter Web app (ATOMIC_WEB_OFFLINE_WORKSPACE=true) with
all /api/* requests refused (503) using real browser CDP keyboard events
(Input.dispatchKeyEvent). Only enables Flutter Web semantics via the hidden
flt-semantics-placeholder once so the Accessibility tree can be inspected.

Verifies:
1. Keyboard-only navigation to Shortcuts help dialog and Escape close.
2. Keyboard-only Text note creation, Title initial focus, typing, Ctrl+Enter
   save, and Escape close.
3. Keyboard-only Checklist creation, Add item, typing, Space checkbox toggle,
   Ctrl+Enter save, and Escape close.
4. Same-tab Page.reload(ignoreCache=true) durability of both keyboard-created
   notes.
5. ArrowDown/End traversal over a seeded multi-note list (skipping a locked
   sentinel note whose text never appears in the AX tree) and Enter to reopen a
   seeded named note.
6. Dirty-draft Escape dialog layering (Keep editing) plus wide->narrow->wide
   viewport resize preserving the active draft, with zero API calls.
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
from urllib.parse import urlparse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
SEED_ENTRY = ROOT / "tool" / "c41_seed_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c41-keyboard-proof.json"

REQUIRED_SCENARIOS = (
    "shortcuts_dialog_keyboard",
    "keyboard_create_text_and_save",
    "keyboard_create_checklist_and_save",
    "reload_persistence",
    "keyboard_find_and_open_seeded_note",
    "locked_sentinel_absent_from_ax",
    "dirty_escape_and_resize_preserve_draft",
    "zero_api_calls",
)

FORBIDDEN_KEYS = frozenset({
    "title",
    "body",
    "items",
    "content",
    "owner",
    "payload",
    "phrase",
    "verifier",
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
        if is_focused:
            for field in ("name", "value", "description"):
                entry = node.get(field)
                if isinstance(entry, dict) and isinstance(entry.get("value"), str):
                    text = entry["value"].strip()
                    if text:
                        candidate = text
                        break
    return candidate


def _wait_ax(ws: _CdpWs, markers: tuple[str, ...], timeout: float = 20.0) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        ws.send_json("Runtime.evaluate", {"expression": ENABLE_SEMANTICS_JS, "returnByValue": True})
        last = _ax_text(ws)
        if all(m.lower() in last for m in markers):
            return last
        time.sleep(0.25)
    missing = [m for m in markers if m.lower() not in last]
    raise RuntimeError(
        f"Timed out waiting for AX markers {missing!r}; focused={_focused_ax_name(ws)!r}; ax_sample={last[:500]!r}"
    )


def _key(ws: _CdpWs, key: str, code: str, vk: int, modifiers: int = 0) -> None:
    use_ctrl = bool(modifiers & 2)
    if use_ctrl:
        ws.send_json(
            "Input.dispatchKeyEvent",
            {
                "type": "rawKeyDown",
                "key": "Control",
                "code": "ControlLeft",
                "windowsVirtualKeyCode": 17,
                "nativeVirtualKeyCode": 17,
                "modifiers": 2,
            },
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
            {
                "type": "keyUp",
                "key": "Control",
                "code": "ControlLeft",
                "windowsVirtualKeyCode": 17,
                "nativeVirtualKeyCode": 17,
                "modifiers": 0,
            },
        )
    time.sleep(0.12)


def _tab_until(ws: _CdpWs, target_substring: str, max_tabs: int = 24) -> bool:
    needle = target_substring.lower()
    for _ in range(max_tabs):
        if needle in _focused_ax_name(ws).lower():
            return True
        _key(ws, "Tab", "Tab", 9)
    return needle in _focused_ax_name(ws).lower()


def _require_tab(ws: _CdpWs, target_substring: str, max_tabs: int = 24) -> None:
    if not _tab_until(ws, target_substring, max_tabs=max_tabs):
        raise RuntimeError(
            f"Failed to Tab to {target_substring!r}; focused={_focused_ax_name(ws)!r}; ax_sample={_ax_text(ws)[:500]!r}"
        )


def _type_text(ws: _CdpWs, text: str) -> None:
    ws.send_json("Input.insertText", {"text": text})
    time.sleep(0.12)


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
        seed_js = temp / "seed.js"
        subprocess.run(
            [dart, "compile", "js", "-O1", "--no-source-maps", "-o", str(seed_js), str(SEED_ENTRY)],
            cwd=ROOT,
            check=True,
            timeout=180,
        )
        seed_bytes = seed_js.read_bytes()

        lock = threading.Lock()
        api_hits: list[str] = []
        seed_done = threading.Event()
        seed_ok = False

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
                if parsed.path == "/seed.js":
                    self._send(200, seed_bytes, "text/javascript")
                    return
                if parsed.path == "/seed":
                    self._send(200, b'<!doctype html><script src="/seed.js"></script>', "text/html")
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
                nonlocal seed_ok
                parsed = urlparse(self.path)
                if parsed.path.startswith("/api/"):
                    with lock:
                        api_hits.append(parsed.path)
                    self._send(503, b'{"error":"offline_mode_blocked"}', "application/json")
                    return
                if parsed.path == "/seed-done":
                    length = int(self.headers.get("Content-Length", "0"))
                    raw = self.rfile.read(min(length, 4096)).decode("utf-8", errors="replace")
                    seed_ok = json.loads(raw).get("ok") is True
                    seed_done.set()
                    self._send(200, b"{}", "application/json")
                    return
                self._send(404, b"", "text/plain")

        port = free_port()
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        profile = temp / "profile_c41"
        scenarios = {name: False for name in REQUIRED_SCENARIOS}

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

        try:
            # 1. Seed 12 named notes + 1 locked sentinel on same origin.
            seed_proc = launch(f"http://127.0.0.1:{port}/seed")
            try:
                if not seed_done.wait(30) or not seed_ok:
                    raise RuntimeError("C41 seed probe failed or timed out")
            finally:
                _stop_proc(seed_proc)

            # 2. Launch compiled offline workspace and drive via CDP keyboard events.
            dbg = free_port()
            proc = launch(f"http://127.0.0.1:{port}/", dbg)
            try:
                wait_cdp(dbg)
                ws = _CdpWs(_find_page_ws(dbg, f"127.0.0.1:{port}"))
                try:
                    ws.send_json("Page.enable")
                    ws.send_json("Accessibility.enable")
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    initial_ax = _wait_ax(ws, ("offline workspace", "local only", "seeded note 11"))
                    scenarios["locked_sentinel_absent_from_ax"] = (
                        "locked-sentinel-c41" not in initial_ax
                        and "locked-sentinel-body-c41" not in initial_ax
                    )

                    # A. Open Shortcuts help dialog with Tab + Enter, close with Escape.
                    _require_tab(ws, "shortcuts")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("keyboard shortcuts", "ctrl+enter"))
                    _key(ws, "Escape", "Escape", 27)
                    time.sleep(0.25)
                    ax_after_help = _ax_text(ws)
                    scenarios["shortcuts_dialog_keyboard"] = (
                        "no delete/backspace shortcuts" not in ax_after_help
                    )

                    # B. Create Text note via keyboard, type, Ctrl+Enter save, Escape close.
                    _require_tab(ws, "text note")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("new text note",))
                    _type_text(ws, "KB chrome note")
                    _key(ws, "Tab", "Tab", 9)
                    _type_text(ws, "Saved by Ctrl+Enter")
                    _key(ws, "Enter", "Enter", 13, modifiers=2)  # Ctrl+Enter
                    _wait_ax(ws, ("saved in this browser.", "kb chrome note"))
                    _key(ws, "Escape", "Escape", 27)
                    ax_after_text = _wait_ax(ws, ("select a note or start fresh", "kb chrome note"))
                    scenarios["keyboard_create_text_and_save"] = (
                        "select a note or start fresh" in ax_after_text
                        and "edit text note" not in ax_after_text
                        and "kb chrome note" in ax_after_text
                    )

                    # C. Create Checklist via keyboard, add item, toggle Space, Ctrl+Enter save.
                    _require_tab(ws, "checklist")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("new checklist",))
                    _type_text(ws, "KB chrome list")
                    _require_tab(ws, "add item")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("item 1",))
                    _require_tab(ws, "item 1 complete")
                    _key(ws, " ", "Space", 32)
                    time.sleep(0.15)
                    cb_checked = any(
                        isinstance(p, dict)
                        and p.get("name") == "checked"
                        and isinstance(p.get("value"), dict)
                        and p["value"].get("value") == "true"
                        for n in _ax_nodes(ws)
                        if "item 1 complete"
                        in str(n.get("name", {}).get("value", "")).lower()
                        for p in (n.get("properties") or [])
                    )
                    # Move from Checkbox ("Item 1 complete") directly to Item 1 TextField.
                    _key(ws, "Tab", "Tab", 9)
                    _type_text(ws, "Pack cable")
                    _key(ws, "Enter", "Enter", 13, modifiers=2)  # Ctrl+Enter
                    _wait_ax(ws, ("edit checklist",))
                    _key(ws, "Escape", "Escape", 27)
                    ax_after_list = _wait_ax(ws, ("kb chrome list", "1/1 done"))
                    scenarios["keyboard_create_checklist_and_save"] = (
                        cb_checked
                        and "edit checklist" not in ax_after_list
                        and "kb chrome list" in ax_after_list
                        and "1/1 done" in ax_after_list
                    )

                    # D. Same-tab hard reload verifies durable persistence.
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    reloaded_ax = _wait_ax(
                        ws,
                        ("offline workspace", "kb chrome note", "kb chrome list", "1/1 done"),
                    )
                    scenarios["reload_persistence"] = (
                        "kb chrome note" in reloaded_ax
                        and "kb chrome list" in reloaded_ax
                        and "locked-sentinel-c41" not in reloaded_ax
                    )

                    # E. Navigate list via ArrowDown/End to find seeded named note 00, reopen via Enter.
                    _require_tab(ws, "text note")
                    _key(ws, "ArrowDown", "ArrowDown", 40)
                    _key(ws, "End", "End", 35)
                    time.sleep(0.45)
                    focused_label = _focused_ax_name(ws).lower()
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit text note", "seeded body 00"))
                    scenarios["keyboard_find_and_open_seeded_note"] = (
                        "seeded note 00" in focused_label
                        and "seeded body 00" in _ax_text(ws)
                    )

                    # F. Dirty draft Escape dialog + wide->narrow->wide resize keeps draft.
                    # Editor opened with focus on Title; wait briefly for post-frame focus.
                    time.sleep(0.3)
                    f_before_tab = _focused_ax_name(ws)
                    _key(ws, "Tab", "Tab", 9)
                    f_after_tab = _focused_ax_name(ws)
                    _type_text(ws, " UNSAVED")
                    _key(ws, "Escape", "Escape", 27)
                    try:
                        _wait_ax(ws, ("discard unsaved changes?", "keep editing"))
                    except RuntimeError as exc:
                        raise RuntimeError(
                            f"{exc}; f_before_tab={f_before_tab!r}; f_after_tab={f_after_tab!r}"
                        ) from exc
                    _key(ws, "Escape", "Escape", 27)
                    deadline_close = time.monotonic() + 5.0
                    while time.monotonic() < deadline_close:
                        if "discard unsaved changes?" not in _ax_text(ws):
                            break
                        time.sleep(0.15)
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 390, "height": 844, "deviceScaleFactor": 1, "mobile": True},
                    )
                    _wait_ax(ws, ("back to notes", "edit text note"), timeout=10.0)
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    _wait_ax(ws, ("edit text note",), timeout=10.0)
                    # Verify dirty guard still triggers after wide->narrow->wide resize.
                    _key(ws, "Escape", "Escape", 27)
                    _wait_ax(ws, ("discard unsaved changes?", "keep editing"), timeout=10.0)
                    _key(ws, "Escape", "Escape", 27)
                    deadline_close = time.monotonic() + 5.0
                    while time.monotonic() < deadline_close:
                        if "discard unsaved changes?" not in _ax_text(ws):
                            break
                        time.sleep(0.15)
                    # Save the resized draft with Ctrl+Enter and verify durable text after reload.
                    _key(ws, "Enter", "Enter", 13, modifiers=2)
                    _wait_ax(ws, ("saved in this browser.",), timeout=10.0)
                    ws.send_json("Page.reload", {"ignoreCache": True})
                    final_ax = _wait_ax(
                        ws,
                        ("offline workspace", "seeded note 00", "seeded body 00 unsaved"),
                        timeout=15.0,
                    )
                    scenarios["dirty_escape_and_resize_preserve_draft"] = (
                        "seeded body 00 unsaved" in final_ax
                        and "locked-sentinel-c41" not in final_ax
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
        "scope": "Real Chromium C41 keyboard-first local workspace proof",
        "sourceHead": source_head,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": _chrome_version(chrome),
        "apiRequestCount": len(api_hits),
        "modifierTested": "Ctrl+Enter (host Chrome)",
        "macModifierCoverage": "simulated in VM widget tests only",
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "scenarios": scenarios,
    }
    print(json.dumps(report, indent=2))
    verify_report(
        report,
        expected_source_head=os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None,
    )
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_C41_REPORT") == "1":
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    _run_proof()
