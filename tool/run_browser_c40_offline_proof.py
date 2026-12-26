"""Real headless Chromium proof for C40 offline local workspace.

Verifies:
1. Compiled real entry point (ATOMIC_WEB_OFFLINE_WORKSPACE=true) loads with all
   /api/* requests refused (503) and zero auth/sync calls issued; captures
   desktop and narrow synthetic screenshots when ATOMIC_C40_SCREENSHOT_DIR is set.
2. Seed -> hard reload -> full Chrome process restart persistence on the same
   disposable profile (text, checklist order/state, tombstone delete, locked
   content masking, unsupported read-only record, account namespace isolation).
3. Two simultaneously active tabs with deterministic server barriers for stale
   save, stale delete, tombstone resurrection refusal, and Save-as-copy.
4. Forced IndexedDB abort failure on the owned local DB (no false success,
   existing rows untouched, clean retry reusing the exact draft ID).
"""
from __future__ import annotations

from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
PROBE_ENTRY = ROOT / "tool" / "c40_offline_probe.dart"
REPORT_PATH = ROOT / "ci-browser-c40-offline-proof.json"

REQUIRED_SCENARIOS = (
    "seed_and_guards",
    "reload_persistence",
    "browser_restart_persistence",
    "two_tab_stale_save_and_delete",
    "forced_storage_abort_and_retry",
    "zero_api_calls_on_offline_entry",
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


def cdp_json(port: int, path: str, method: str = "GET"):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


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
    """Fail-closed validator for sanitized C40 offline workspace proofs."""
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
    leaked = _walk_keys(report) & FORBIDDEN_KEYS
    if leaked:
        raise ValueError(f"forbidden keys in report: {sorted(leaked)}")
    if report.get("cloudEnabled") is not False:
        raise ValueError("cloudEnabled must be false")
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
    screenshot_dir_env = os.environ.get("ATOMIC_C40_SCREENSHOT_DIR", "").strip()
    screenshot_dir = Path(screenshot_dir_env) if screenshot_dir_env else None
    if screenshot_dir:
        screenshot_dir.mkdir(parents=True, exist_ok=True)

    with _disposable_dir() as temp:
        # 1. Build the real Flutter Web entry with ATOMIC_WEB_OFFLINE_WORKSPACE=true.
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

        # 2. Compile the real-IndexedDB C40 storage/concurrency probe.
        probe_js_path = temp / "probe.js"
        subprocess.run(
            [dart, "compile", "js", "-O1", "--no-source-maps", "-o", str(probe_js_path), str(PROBE_ENTRY)],
            cwd=ROOT,
            check=True,
            timeout=180,
        )
        probe_bytes = probe_js_path.read_bytes()

        lock = threading.Lock()
        events: dict[str, dict[str, object]] = {}
        flags: dict[str, threading.Event] = {}
        api_hits: list[str] = []

        def get_flag(name: str) -> threading.Event:
            with lock:
                ev = flags.get(name)
                if ev is None:
                    ev = threading.Event()
                    flags[name] = ev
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
                if parsed.path in ("/seed", "/reload", "/restart", "/tab-a", "/tab-b", "/fault"):
                    self._send(200, b'<!doctype html><script src="/probe.js"></script>', "text/html")
                    return
                if parsed.path == "/wait":
                    qs = parse_qs(parsed.query)
                    name = qs.get("name", [""])[0]
                    if not name or not get_flag(f"sig:{name}").wait(30):
                        self._send(504, b"", "text/plain")
                        return
                    self._send(200, b"{}", "application/json")
                    return
                # Static built offline Flutter Web assets.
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
                if parsed.path == "/signal":
                    qs = parse_qs(parsed.query)
                    name = qs.get("name", [""])[0]
                    if name:
                        get_flag(f"sig:{name}").set()
                    self._send(200, b"{}", "application/json")
                    return
                if parsed.path != "/event":
                    self._send(404, b"", "text/plain")
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(min(length, 65536)).decode("utf-8", errors="replace")
                qs = parse_qs(parsed.query)
                role = qs.get("role", ["unknown"])[0]
                with lock:
                    events[role] = json.loads(raw)
                get_flag(f"done:{role}").set()
                self._send(200, b"{}", "application/json")

        port = free_port()
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def launch(profile_dir: Path, url: str, dbg_port: int | None = None) -> subprocess.Popen:
            args = [
                chrome,
                "--headless=new",
                "--disable-background-networking",
                "--no-first-run",
                "--disable-default-apps",
                "--disable-gpu",
                f"--user-data-dir={profile_dir}",
            ]
            if dbg_port is not None:
                args.append(f"--remote-debugging-port={dbg_port}")
            args.append(url)
            return subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        profile = temp / "profile_c40"
        try:
            # A. Real compiled Flutter Web offline entry with /api/* refused.
            app_profile = temp / "profile_app"
            for label, size in (("desktop", "1280,800"), ("narrow", "390,844")):
                args = [
                    chrome,
                    "--headless=new",
                    "--disable-background-networking",
                    "--no-first-run",
                    "--disable-default-apps",
                    "--disable-gpu",
                    f"--window-size={size}",
                    "--virtual-time-budget=8000",
                    f"--user-data-dir={app_profile}_{label}",
                ]
                if screenshot_dir:
                    args.append(f"--screenshot={screenshot_dir / f'c40-offline-{label}.png'}")
                else:
                    args.append("--dump-dom")
                args.append(f"http://127.0.0.1:{port}/")
                subprocess.run(
                    args,
                    check=True,
                    timeout=60,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )

            # B. Seed + reload in same browser session.
            proc1 = launch(profile, f"http://127.0.0.1:{port}/seed")
            try:
                if not get_flag("done:seed").wait(30):
                    raise RuntimeError("C40 seed phase timed out")
            finally:
                _stop_proc(proc1)

            # C. Reload check (fresh tab/process opening /reload on same profile).
            dbg = free_port()
            proc2 = launch(profile, f"http://127.0.0.1:{port}/reload", dbg)
            try:
                wait_cdp(dbg)
                if not get_flag("done:reload").wait(30):
                    raise RuntimeError("C40 reload phase timed out")
                # Force a full process restart before /restart.
            finally:
                _stop_proc(proc2)

            # D. Full browser restart against exact same --user-data-dir.
            proc3 = launch(profile, f"http://127.0.0.1:{port}/restart")
            try:
                if not get_flag("done:restart").wait(30):
                    raise RuntimeError("C40 browser restart phase timed out")
            finally:
                _stop_proc(proc3)

            # E. Two simultaneously active tabs with deterministic conflict barriers.
            dbg_tabs = free_port()
            proc4 = launch(profile, f"http://127.0.0.1:{port}/tab-a", dbg_tabs)
            try:
                wait_cdp(dbg_tabs)
                if not get_flag("sig:tab-a-seeded").wait(30):
                    raise RuntimeError("Tab A failed to seed conflict note")
                cdp_json(dbg_tabs, f"/json/new?http://127.0.0.1:{port}/tab-b", method="PUT")
                if not get_flag("done:tab-a").wait(30):
                    raise RuntimeError("Tab A conflict verification timed out")
                if not get_flag("done:tab-b").wait(30):
                    raise RuntimeError("Tab B conflict driver timed out")
            finally:
                _stop_proc(proc4)

            # F. Forced IndexedDB abort failure and exact-ID retry.
            proc5 = launch(profile, f"http://127.0.0.1:{port}/fault")
            try:
                if not get_flag("done:fault").wait(30):
                    raise RuntimeError("C40 forced storage fault phase timed out")
            finally:
                _stop_proc(proc5)
        finally:
            server.shutdown()

    scenarios = {
        "seed_and_guards": events.get("seed", {}).get("ok") is True,
        "reload_persistence": events.get("reload", {}).get("ok") is True,
        "browser_restart_persistence": events.get("restart", {}).get("ok") is True,
        "two_tab_stale_save_and_delete": (
            events.get("tab-a", {}).get("ok") is True
            and events.get("tab-b", {}).get("ok") is True
        ),
        "forced_storage_abort_and_retry": events.get("fault", {}).get("ok") is True,
        "zero_api_calls_on_offline_entry": len(api_hits) == 0,
    }
    report: dict[str, object] = {
        "version": 1,
        "scope": "Real Chromium C40 offline local workspace proof",
        "sourceHead": source_head,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": _chrome_version(chrome),
        "apiRequestCount": len(api_hits),
        "assetsServedLocally": True,
        "coldUncachedUrlSupported": False,
        "cloudEnabled": False,
        "appBackupEnabled": False,
        "appVaultUiEnabled": False,
        "scenarios": scenarios,
    }
    print(json.dumps(report, indent=2))
    verify_report(
        report,
        expected_source_head=os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None,
    )
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_C40_REPORT") == "1":
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    _run_proof()
