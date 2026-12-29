"""Real headless Chromium proof for C42 search and organization filters.

Drives the compiled Flutter Web app (ATOMIC_WEB_OFFLINE_WORKSPACE=true) with
all /api/* requests refused (503) over a 100-note mixed synthetic corpus plus
tombstones, locked sentinels, an unsupported oversized note, and a separate
account ProfileStore.

Verifies:
1. Initial ready UI excludes tombstone, account, locked, and unsupported text.
2. Hashtag search (#work) matches inline #workshop, excludes homework/locked/
   unsupported/tombstone/account, and reports observed query elapsed ms.
3. Combined type/flag filters (To-dos + Pinned + Important) narrow accurately,
   no-matches differs from empty workspace, and Reset restores Results/Notes.
4. Search/filter-only session produces zero durable record changes (exact
   snapshot digest comparison before and after).
5. External second-tab edit + tombstone delete reflected immediately after
   clicking Refresh.
6. Keyboard navigation over filtered results and wide->narrow->wide resize with
   active filter and unsaved draft preserve draft state and make zero API calls.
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

ROOT = Path(__file__).resolve().parents[1]
PROBE_ENTRY = ROOT / "tool" / "c42_seed_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c42-search-proof.json"

REQUIRED_SCENARIOS = (
    "privacy_and_isolation",
    "hashtag_search_and_boundaries",
    "url_fragment_excluded_link_text_found",
    "combined_type_flag_filters",
    "no_matches_and_reset",
    "zero_writes_durable_digest_unchanged",
    "two_tab_external_update_refresh",
    "filtered_keyboard_and_resize_draft",
    "zero_api_calls",
)

FORBIDDEN_KEYS = frozenset({
    "title",
    "body",
    "items",
    "content",
    "owner",
    "payload",
    "digest",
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
    raise RuntimeError(
        f"Timed out waiting for AX markers {missing!r}; focused={_focused_ax_name(ws)!r}; ax_sample={last[:500]!r}"
    )


def _key(ws: _CdpWs, key: str, code: str, vk: int, modifiers: int = 0) -> None:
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
    ws.send_json("Input.dispatchKeyEvent", {"type": "keyDown", **params})
    ws.send_json("Input.dispatchKeyEvent", {"type": "keyUp", **params})
    time.sleep(0.1)


def _require_tab(
    ws: _CdpWs,
    target_substring: str,
    max_tabs: int = 24,
    *,
    exact: bool = False,
) -> None:
    needle = target_substring.lower()
    for _ in range(max_tabs):
        focused = _focused_ax_name(ws).lower()
        if focused == needle if exact else needle in focused:
            return
        _key(ws, "Tab", "Tab", 9)
    raise RuntimeError(
        f"Failed to Tab to {target_substring!r} (exact={exact}); focused={_focused_ax_name(ws)!r}"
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
                if parsed.path in ("/seed", "/snapshot", "/external"):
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
        profile = temp / "profile_c42"
        scenarios = {name: False for name in REQUIRED_SCENARIOS}
        search_elapsed_ms = -1.0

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
                    raise RuntimeError(f"C42 probe {role} timed out")
                ev = probe_events.get(role, {})
                if ev.get("ok") is not True:
                    raise RuntimeError(f"C42 probe {role} failed: {ev}")
                return ev
            finally:
                _stop_proc(proc)

        try:
            seed_ev = run_probe_page("seed")
            pre_digest = str(seed_ev["digest"])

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
                    initial_ax = _wait_ax(ws, ("offline workspace", "search notes", "notes (103)"))
                    scenarios["privacy_and_isolation"] = all(
                        secret not in initial_ax
                        for secret in (
                            "locked-c42-tag",
                            "locked-c42-body",
                            "secretc42",
                            "account-only-c42",
                            "account-body-c42",
                            "tomb-c42",
                            "unsup-c42",
                        )
                    )

                    # 2. Hashtag search (#work) on 100-note corpus.
                    _require_tab(ws, "search notes")
                    t0 = time.monotonic()
                    ws.send_json("Input.insertText", {"text": "#work"})
                    work_ax = _wait_ax(ws, ("results (2)", "workshop agenda"))
                    search_elapsed_ms = round((time.monotonic() - t0) * 1000.0, 2)
                    scenarios["hashtag_search_and_boundaries"] = (
                        "homework plain" not in work_ax
                        and "link reference" not in work_ax
                        and "locked-c42-tag" not in work_ax
                        and "account-only-c42" not in work_ax
                        and "deleted #workshop" not in work_ax
                    )

                    # 2b. Ordinary substring search over link URLs still finds Link reference.
                    _select_all_and_clear(ws)
                    _wait_ax(ws, ("notes (103)",))
                    ws.send_json("Input.insertText", {"text": "guide/#workshop"})
                    link_ax = _wait_ax(ws, ("results (1)", "link reference"))
                    scenarios["url_fragment_excluded_link_text_found"] = (
                        "link reference" in link_ax
                        and "workshop agenda" not in link_ax
                        and "homework plain" not in link_ax
                    )

                    # 3. Clear search, combine To-dos + Pinned + Important.
                    _select_all_and_clear(ws)
                    _wait_ax(ws, ("notes (103)",))
                    _require_tab(ws, "to-dos")
                    _key(ws, " ", "Space", 32)
                    _require_tab(ws, "filter notes")
                    _key(ws, "Enter", "Enter", 13)
                    _require_tab(ws, "pinned")
                    _key(ws, " ", "Space", 32)
                    _require_tab(ws, "important")
                    _key(ws, " ", "Space", 32)
                    combo_ax = _wait_ax(ws, ("results (", "corpus item 000"))
                    scenarios["combined_type_flag_filters"] = (
                        "workshop agenda" not in combo_ax
                        and "homework plain" not in combo_ax
                        and "locked note" not in combo_ax
                    )

                    # 4. No matches + Reset.
                    _require_tab(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "zzznomatchtoken"})
                    _wait_ax(ws, ("no matching notes.", "reset search and filters"))
                    _require_tab(ws, "reset search and filters")
                    _key(ws, "Enter", "Enter", 13)
                    reset_ax = _wait_ax(ws, ("notes (103)",))
                    scenarios["no_matches_and_reset"] = "no matching notes." not in reset_ax

                    # 5. Open a filtered result via keyboard, leave unsaved draft, resize wide->narrow->wide.
                    _require_tab(ws, "search notes")
                    ws.send_json("Input.insertText", {"text": "#workshop"})
                    _wait_ax(ws, ("results (2)", "workshop agenda"))
                    _key(ws, "Tab", "Tab", 9)  # leaves search into Clear/All chip
                    _require_tab(ws, "workshop agenda")
                    _key(ws, "Enter", "Enter", 13)
                    _wait_ax(ws, ("edit text note", "workshop agenda"))
                    _require_tab(ws, "body")
                    ws.send_json("Input.insertText", {"text": " UNSAVED"})
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 390, "height": 844, "deviceScaleFactor": 1, "mobile": True},
                    )
                    _wait_ax(ws, ("back to notes", "edit text note"))
                    ws.send_json(
                        "Emulation.setDeviceMetricsOverride",
                        {"width": 1280, "height": 800, "deviceScaleFactor": 1, "mobile": False},
                    )
                    _wait_ax(ws, ("edit text note",))
                    _key(ws, "Escape", "Escape", 27)
                    _wait_ax(ws, ("discard unsaved changes?", "keep editing"))
                    _key(ws, "Tab", "Tab", 9)
                    _key(ws, "Enter", "Enter", 13)  # Discard
                    _wait_ax(ws, ("select a note or start fresh",))
                    scenarios["filtered_keyboard_and_resize_draft"] = True

                    # Snapshot BEFORE external tab update proves search/filter/discard wrote zero records.
                    get_ev("snapshot").clear()
                    ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/snapshot", "background": True},
                    )
                    if not get_ev("snapshot").wait(30) or probe_events.get("snapshot", {}).get("ok") is not True:
                        raise RuntimeError(f"C42 snapshot probe failed: {probe_events.get('snapshot')}")
                    scenarios["zero_writes_durable_digest_unchanged"] = (
                        str(probe_events["snapshot"]["digest"]) == pre_digest
                    )

                    # 6. While this app tab remains open with #workshop active,
                    # run a second tab (/external) editing + tombstoning, then click Refresh!
                    get_ev("external").clear()
                    ws.send_json(
                        "Target.createTarget",
                        {"url": f"http://127.0.0.1:{port}/external", "background": True},
                    )
                    if not get_ev("external").wait(30) or probe_events.get("external", {}).get("ok") is not True:
                        raise RuntimeError(f"C42 external tab update failed: {probe_events.get('external')}")
                    _require_tab(ws, "refresh", exact=True)
                    _key(ws, "Enter", "Enter", 13)
                    ext_ax = _wait_ax(ws, ("results (1)", "workshop renamed externally"))
                    scenarios["two_tab_external_update_refresh"] = (
                        "external delete candidate" not in ext_ax
                        and "link reference" not in ext_ax
                        and "workshop renamed externally" in ext_ax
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
        "scope": "Real Chromium C42 search and organization proof",
        "sourceHead": source_head,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": _chrome_version(chrome),
        "corpusEditableNotes": 100,
        "corpusProtectedRows": 2,
        "corpusTombstones": 2,
        "observedSearchMs": search_elapsed_ms,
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
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_C42_REPORT") == "1":
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    _run_proof()
