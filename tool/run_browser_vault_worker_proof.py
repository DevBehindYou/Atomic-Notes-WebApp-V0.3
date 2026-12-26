"""Real headless Chromium dedicated Web Worker & lifecycle proof for C35.

Builds tool/vault_worker_entry.dart in release mode (-O2 --no-source-maps)
into a disposable directory outside tracked Git files, serves the built
vault_worker.js under a strict same-origin CSP (worker-src 'self'), executes
real production-cost Argon2id (65536/3/1) and browser lifecycle checks across
tabs in disposable Chromium profiles, and emits a small sanitized JSON report.
"""
from __future__ import annotations

from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse
import urllib.request

from build_vault_worker import WORKER_FILENAME, build_vault_worker

ROOT = Path(__file__).resolve().parents[1]
PROBE_ENTRY = ROOT / "tool" / "vault_worker_probe.dart"
REPORT_PATH = ROOT / "ci-browser-vault-worker-proof.json"

REQUIRED_SCENARIOS = (
    "production_unlock_roundtrip",
    "dedupe_and_busy",
    "rejections_leave_locked",
    "cancel_and_retry",
    "lifecycle_visibility_pagehide_bfcache",
    "logout_ordering",
    "owner_epoch_and_stale_reply",
    "stale_requests_blocked_until_revalidated",
    "after_revalidation_stale_owner",
    "after_revalidation_stale_epoch",
    "after_revalidation_current_control",
    "missing_worker",
    "csp_blocked_worker",
    "malformed_worker",
    "two_tab_isolation_and_reopen",
    "simultaneous_two_tab_independent_lifecycle",
    "storage_and_redaction_audit",
)

FORBIDDEN_KEYS = frozenset({
    "phrase",
    "phraseBytes",
    "rawPhrase",
    "canonicalPhrase",
    "key",
    "secretKey",
    "keyBytes",
    "keyHex",
    "verifier",
    "salt",
    "payload",
    "ciphertext",
    "title",
    "body",
    "items",
    "content",
    "sessionRef",
    "owner",
})

CSP_SELF = "default-src 'none'; script-src 'self'; worker-src 'self'; connect-src 'self'"
CSP_BLOCKED = "default-src 'none'; script-src 'self'; worker-src 'none'; connect-src 'self'"


# Start after the initial pageshow. Attaching the lifecycle hooks earlier
# can cancel a pending unlock before the two-tab scenario even starts.
PROBE_PAGE = b'<!doctype html><script src="/start.js"></script>'
PROBE_START = b"""
window.addEventListener("pageshow", () => {
    const script = document.createElement("script");
    script.src = "/probe.js";
    document.head.appendChild(script);
}, {once: true});
"""


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def cdp_json(port: int, path: str, method: str = "GET"):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def cdp_text(port: int, path: str, method: str = "GET") -> str:
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return resp.read().decode("utf-8", errors="replace")


def wait_cdp(port: int, timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            cdp_json(port, "/json/version")
            return
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("CDP endpoint did not become ready")


def _walk_keys(obj: object) -> set[str]:
    found: set[str] = set()
    if isinstance(obj, dict):
        for k, v in obj.items():
            found.add(str(k))
            found.update(_walk_keys(v))
    elif isinstance(obj, list):
        for item in obj:
            found.update(_walk_keys(item))
    return found


def verify_report(
    report: object,
    *,
    expected_source_head: str | None = None,
    forbidden_sentinels: tuple[str, ...] = (),
) -> bool:
    """Fail-closed validation of sanitized C35 vault worker proof reports."""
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

    metrics = report.get("metrics")
    if not isinstance(metrics, dict):
        raise ValueError("missing metrics")
    elapsed = metrics.get("unlockElapsedMs")
    samples = metrics.get("heartbeatSamples")
    max_gap = metrics.get("maxHeartbeatGapMs")
    cancel_ms = metrics.get("cancelSettleMs")
    peak_jobs = metrics.get("peakActiveJobs")
    if not isinstance(elapsed, (int, float)) or isinstance(elapsed, bool) or elapsed <= 0:
        raise ValueError("invalid unlockElapsedMs")
    if not isinstance(samples, int) or isinstance(samples, bool) or samples < 2:
        raise ValueError("insufficient heartbeatSamples")
    if not isinstance(max_gap, (int, float)) or isinstance(max_gap, bool) or max_gap < 0:
        raise ValueError("invalid maxHeartbeatGapMs")
    if not isinstance(cancel_ms, (int, float)) or isinstance(cancel_ms, bool) or cancel_ms < 0:
        raise ValueError("invalid cancelSettleMs")
    if peak_jobs != 1 or isinstance(peak_jobs, bool):
        raise ValueError(f"peakActiveJobs must be 1, got {peak_jobs!r}")
    if metrics.get("deterministicCancelDispatched") is not True:
        raise ValueError("deterministicCancelDispatched must be true")
    if metrics.get("distinctConcurrentSessionRefs") is not True:
        raise ValueError("distinctConcurrentSessionRefs must be true")

    worker = report.get("worker")
    if not isinstance(worker, dict):
        raise ValueError("missing worker metadata")
    sha = worker.get("sha256")
    size = worker.get("sizeBytes")
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{64}", sha):
        raise ValueError("invalid worker sha256")
    if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
        raise ValueError("invalid worker sizeBytes")

    leaked_keys = _walk_keys(report) & FORBIDDEN_KEYS
    if leaked_keys:
        raise ValueError(f"forbidden keys in report: {sorted(leaked_keys)}")

    serialized = json.dumps(report)
    for sentinel in forbidden_sentinels:
        if sentinel and sentinel in serialized:
            raise ValueError("forbidden sentinel leaked in report")

    return True


def _extract_fixture_sentinels() -> tuple[str, ...]:
    """Pull synthetic literal markers from vault_vectors.dart for leak scanning."""
    path = ROOT / "test" / "fixtures" / "security" / "vault_vectors.dart"
    if not path.is_file():
        return ()
    text = path.read_text(encoding="utf-8")
    sentinels: list[str] = []
    for var in ("kFixturePhrase", "kFixtureWrongPhrase"):
        for match in re.finditer(rf"{var}\s*=\s*(?:<String>)?\[([^\]]+)\]", text):
            sentinels.extend(re.findall(r"'([^']+)'", match.group(1)))
    for var in ("kFixtureOwner", "kFixtureOtherOwner"):
        for match in re.finditer(rf"{var}\s*=\s*'([^']+)'", text):
            sentinels.append(match.group(1))
    for match in re.finditer(r"kFixtureProductionVerifier\s*=\s*'([^']+)'", text):
        v = match.group(1)
        if len(v) >= 16:
            sentinels.append(v[:16])
    for match in re.finditer(r"(?:title|body|sealedPayload):\s*'([^']{8,})'", text):
        v = match.group(1)
        sentinels.append(v[:16] if len(v) > 24 else v)
    return tuple(dict.fromkeys(sentinels))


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


def _chrome_binary() -> str:
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if not chrome:
        raise RuntimeError("Set CHROME_EXECUTABLE to an installed Chrome binary")
    return chrome


def _chrome_version(chrome: str) -> str:
    try:
        out = subprocess.check_output([chrome, "--version"], text=True, timeout=10).strip()
        return out or "unknown"
    except Exception:
        return "unknown"


def _stop_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=10)


def _resolve_source_head() -> str | None:
    env_sha = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip()
    if env_sha:
        return env_sha
    try:
        return subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=5
        ).strip()
    except Exception:
        return None


def _run_proof() -> dict[str, object]:
    chrome = _chrome_binary()
    dart = shutil.which("dart")
    if not dart:
        raise RuntimeError("dart executable not found on PATH")
    source_head = _resolve_source_head()
    sentinels = _extract_fixture_sentinels()

    malformed_worker_js = (
        b"self.postMessage({type:'ready',protocol:1});"
        b"self.onmessage=function(){self.postMessage({type:'bogus',extra:123});};"
    )

    with _disposable_dir() as temp:
        worker_dir = temp / "worker_dist"
        manifest = build_vault_worker(worker_dir)
        worker_bytes = (worker_dir / WORKER_FILENAME).read_bytes()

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
        session_tags: dict[str, str] = {}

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

            def _send(self, code: int, body: bytes, mime: str, csp: str | None = None):
                self.send_response(code)
                self.send_header("Content-Type", mime)
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                if csp:
                    self.send_header("Content-Security-Policy", csp)
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                parsed = urlparse(self.path)
                if parsed.path == "/start.js":
                    self._send(200, PROBE_START, "text/javascript", CSP_SELF)
                elif parsed.path == "/probe.js":
                    self._send(200, probe_bytes, "text/javascript", CSP_SELF)
                elif parsed.path == "/vault_worker.js":
                    self._send(200, worker_bytes, "text/javascript", CSP_SELF)
                elif parsed.path == "/malformed_worker.js":
                    self._send(200, malformed_worker_js, "text/javascript", CSP_SELF)
                elif parsed.path == "/missing_worker.js":
                    self._send(404, b"", "text/plain", CSP_SELF)
                elif parsed.path in ("/main", "/tab-a", "/tab-b", "/reopen"):
                    self._send(200, PROBE_PAGE, "text/html", CSP_SELF)
                elif parsed.path == "/wait":
                    qs = parse_qs(parsed.query)
                    name = qs.get("name", [""])[0]
                    if not name or not get_flag(f"sig:{name}").wait(60):
                        self._send(504, b"", "text/plain", CSP_SELF)
                        return
                    self._send(200, b"{}", "application/json", CSP_SELF)
                elif parsed.path == "/csp-blocked":
                    self._send(200, PROBE_PAGE, "text/html", CSP_BLOCKED)
                else:
                    self._send(404, b"", "text/plain")

            def do_POST(self):
                parsed = urlparse(self.path)
                if parsed.path == "/diag":
                    qs = parse_qs(parsed.query)
                    step = qs.get("step", ["?"])[0]
                    print(f"DIAG {step}", flush=True)
                    self._send(200, b"{}", "application/json", CSP_SELF)
                    return
                if parsed.path == "/signal":
                    qs = parse_qs(parsed.query)
                    name = qs.get("name", [""])[0]
                    if name:
                        get_flag(f"sig:{name}").set()
                    self._send(200, b"{}", "application/json", CSP_SELF)
                    return
                if parsed.path == "/tag":
                    length = int(self.headers.get("Content-Length", "0"))
                    raw = self.rfile.read(min(length, 4096)).decode("utf-8", errors="replace")
                    qs = parse_qs(parsed.query)
                    tab = qs.get("tab", [""])[0]
                    body = json.loads(raw)
                    tag = body.get("tag")
                    if tab in ("tab-a", "tab-b") and isinstance(tag, str) and re.fullmatch(r"[0-9a-f]{64}", tag):
                        with lock:
                            session_tags[tab] = tag
                    self._send(200, b"{}", "application/json", CSP_SELF)
                    return
                if parsed.path != "/event":
                    self._send(404, b"", "text/plain")
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(min(length, 65536)).decode("utf-8", errors="replace")
                qs = parse_qs(parsed.query)
                role = qs.get("role", ["unknown"])[0]
                payload = json.loads(raw)
                with lock:
                    events[role] = payload
                get_flag(f"done:{role}").set()
                self._send(200, b"{}", "application/json", CSP_SELF)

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

        try:
            # Phase 1: main tab.
            dbg = free_port()
            proc = launch(temp / "profile_main", f"http://127.0.0.1:{port}/main", dbg)
            try:
                wait_cdp(dbg)
                if not get_flag("done:main").wait(240):
                    raise RuntimeError("Main vault worker probe timed out")
                targets = cdp_json(dbg, "/json/list")
                main_target_id = next(t["id"] for t in targets if "/main" in t.get("url", ""))

                # Two simultaneously active tabs in the same browser profile with
                # independent lifecycle transitions coordinated by server barriers.
                tab_a_target = cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/tab-a", method="PUT")
                tab_a_id = tab_a_target["id"]
                if not get_flag("sig:tab-a-unlocked").wait(60):
                    raise RuntimeError("Tab A failed to unlock for simultaneous check")
                # The probe signals even on failure. Require proof of an actual
                # unlock before changing focus and triggering the hidden event.
                with lock:
                    if "tab-a" not in session_tags:
                        raise RuntimeError("Tab A signaled readiness without an unlocked session")
                tab_b_target = cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/tab-b", method="PUT")
                tab_b_id = tab_b_target["id"]
                if not get_flag("done:tab-b").wait(90):
                    raise RuntimeError("Simultaneous Tab B probe timed out")
                if not get_flag("done:tab-a").wait(30):
                    raise RuntimeError("Simultaneous Tab A probe timed out")

                # Close all active tabs before reopening to verify clean locked start.
                for target_id in (main_target_id, tab_a_id, tab_b_id):
                    cdp_text(dbg, f"/json/close/{target_id}")
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    alive = {t["id"] for t in cdp_json(dbg, "/json/list")}
                    if not ({main_target_id, tab_a_id, tab_b_id} & alive):
                        break
                    time.sleep(0.1)
                cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/reopen", method="PUT")
                if not get_flag("done:reopen").wait(30):
                    raise RuntimeError("Reopen probe timed out")
            finally:
                _stop_proc(proc)

            # Phase 2: strict worker-src 'none' CSP page.
            proc2 = launch(temp / "profile_csp", f"http://127.0.0.1:{port}/csp-blocked")
            try:
                if not get_flag("done:csp-blocked").wait(30):
                    raise RuntimeError("CSP-blocked worker probe timed out")
            finally:
                _stop_proc(proc2)
        finally:
            server.shutdown()

    main_res = events.get("main", {})
    tab_a_res = events.get("tab-a", {})
    tab_b_res = events.get("tab-b", {})
    reopen_res = events.get("reopen", {})
    csp_res = events.get("csp-blocked", {})

    tag_a = session_tags.get("tab-a")
    tag_b = session_tags.get("tab-b")
    distinct_tags = bool(tag_a and tag_b and tag_a != tag_b)

    main_scenarios = main_res.get("scenarios") if isinstance(main_res.get("scenarios"), dict) else {}
    two_tab_ok = (
        tab_b_res.get("startsLocked") is True
        and tab_b_res.get("storageClean") is True
        and reopen_res.get("startsLocked") is True
        and reopen_res.get("storageClean") is True
    )
    simultaneous_ok = (
        tab_a_res.get("ok") is True
        and tab_b_res.get("ok") is True
        and distinct_tags
    )
    csp_ok = csp_res.get("cspBlocked") is True

    scenarios: dict[str, bool] = {
        name: bool(main_scenarios.get(name) is True)
        for name in REQUIRED_SCENARIOS
        if name not in (
            "csp_blocked_worker",
            "two_tab_isolation_and_reopen",
            "simultaneous_two_tab_independent_lifecycle",
        )
    }
    scenarios["csp_blocked_worker"] = csp_ok
    scenarios["two_tab_isolation_and_reopen"] = two_tab_ok
    scenarios["simultaneous_two_tab_independent_lifecycle"] = simultaneous_ok

    raw_metrics = main_res.get("metrics") if isinstance(main_res.get("metrics"), dict) else {}
    report: dict[str, object] = {
        "version": 1,
        "scope": "Real Chromium dedicated vault worker and lifecycle proof (C35)",
        "sourceHead": source_head,
        "outcome": "passed" if all(scenarios.values()) else "failed",
        "chromeVersion": _chrome_version(chrome),
        "worker": {
            "output": manifest["output"],
            "sha256": manifest["sha256"],
            "sizeBytes": manifest["sizeBytes"],
            "flags": manifest["flags"],
        },
        "metrics": {
            "unlockElapsedMs": raw_metrics.get("unlockElapsedMs"),
            "heartbeatSamples": raw_metrics.get("heartbeatSamples"),
            "maxHeartbeatGapMs": raw_metrics.get("maxHeartbeatGapMs"),
            "cancelSettleMs": raw_metrics.get("cancelSettleMs"),
            "deterministicCancelDispatched": raw_metrics.get("deterministicCancelDispatched"),
            "distinctConcurrentSessionRefs": distinct_tags,
            "tabARealVisibilityHidden": tab_a_res.get("realHiddenObserved") is True,
            "peakActiveJobs": raw_metrics.get("peakActiveJobs"),
            "roundtripSealOpenMs": raw_metrics.get("roundtripSealOpenMs"),
            "wrongPhraseElapsedMs": raw_metrics.get("wrongPhraseElapsedMs"),
        },
        "scenarios": scenarios,
        "mainThreadFallback": False,
        "persistentKeyCache": False,
        "cloudEnabled": False,
        "appEditingEnabled": False,
    }

    print(json.dumps(report, indent=2))
    verify_report(
        report,
        expected_source_head=os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "").strip() or None,
        forbidden_sentinels=sentinels,
    )
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_VAULT_WORKER_REPORT") == "1":
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    _run_proof()
