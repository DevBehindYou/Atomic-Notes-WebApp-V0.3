"""Real multi-tab Chromium ownership & recovery proof for C33."""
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
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlparse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
REQUIRED_SCENARIOS = (
    "concurrent",
    "crash_takeover",
    "receipt_reload",
    "stale_delayed",
    "isolated_context",
)


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def cdp_json(port, path, method="GET"):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))


def cdp_text(port, path, method="GET"):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return resp.read().decode("utf-8", errors="replace")


def wait_cdp(port, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            cdp_json(port, "/json/version")
            return
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("CDP endpoint did not become ready")


def verify_report(report):
    """Fail-closed validation of sanitized C33 multi-tab proof outcomes."""
    if not isinstance(report, dict) or report.get("version") != 1:
        raise ValueError("report version")
    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict):
        raise ValueError("missing scenarios")
    for name in REQUIRED_SCENARIOS:
        if scenarios.get(name) is not True:
            raise ValueError(f"scenario failed: {name}")
    if report.get("outcome") != "passed":
        raise ValueError("overall outcome not passed")
    return True


def verify_concurrent(pushes, events, max_concurrent):
    tab_a = next((e for e in events if e.get("tab") == "tab-a" and e.get("status") == "done"), None)
    tab_b = next((e for e in events if e.get("tab") == "tab-b" and e.get("status") == "done"), None)
    return (
        max_concurrent == 1
        and len(pushes) == 1
        and pushes[0]["tab"] == "tab-a"
        and tab_a is not None
        and tab_a.get("outcome") == "current"
        and tab_a.get("serverVersion") == 1
        and tab_a.get("dirty") is False
        and tab_a.get("pushPending") is False
        and tab_b is not None
        and tab_b.get("outcome") == "ownership:held"
    )


def verify_crash_takeover(pushes, events):
    tab_b = next((e for e in events if e.get("tab") == "tab-b" and e.get("status") == "done"), None)
    req_ids = {p["requestId"] for p in pushes}
    return (
        len(pushes) == 2
        and pushes[0]["tab"] == "tab-a"
        and pushes[1]["tab"] == "tab-b"
        and len(req_ids) == 1
        and tab_b is not None
        and tab_b.get("outcome") == "current"
        and tab_b.get("serverVersion") == 1
        and tab_b.get("dirty") is False
        and tab_b.get("pushPending") is False
    )


def verify_receipt_reload(pushes, events):
    tab_b = next((e for e in events if e.get("tab") == "tab-b" and e.get("status") == "done"), None)
    return (
        len(pushes) == 0
        and tab_b is not None
        and tab_b.get("outcome") == "current"
        and tab_b.get("serverVersion") == 1
        and tab_b.get("dirty") is False
        and tab_b.get("pushPending") is False
    )


def verify_stale_delayed(pushes, events):
    tab_a = next((e for e in events if e.get("tab") == "tab-a" and e.get("status") == "done"), None)
    tab_b = next((e for e in events if e.get("tab") == "tab-b" and e.get("status") == "done"), None)
    req_ids = {p["requestId"] for p in pushes}
    return (
        len(pushes) == 2
        and pushes[0]["tab"] == "tab-a"
        and pushes[1]["tab"] == "tab-b"
        and len(req_ids) == 1
        and tab_b is not None
        and tab_b.get("outcome") == "current"
        and tab_b.get("body") == "newer-after-takeover"
        and tab_a is not None
        and tab_a.get("outcome") == "ownership:lost"
        and tab_a.get("body") == "newer-after-takeover"
        and tab_a.get("dirty") is True
        and tab_a.get("serverVersion") == 1
        and tab_a.get("pushPending") is False
    )


@contextmanager
def disposable_dir():
    d = tempfile.TemporaryDirectory()
    try:
        yield d.name
    finally:
        deadline = time.monotonic() + 20
        while True:
            try:
                d.cleanup()
                break
            except PermissionError:
                if os.name != "nt" or time.monotonic() >= deadline:
                    raise
                time.sleep(0.25)


def sha256_file(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_proof():
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if not chrome:
        win_chrome = Path(r"C:\Program Files\Google\Chrome\Application\chrome.exe")
        chrome = str(win_chrome) if win_chrome.exists() else None
    if not chrome:
        raise RuntimeError("Chrome binary not found; set CHROME_EXECUTABLE")

    head_env = os.environ.get("ATOMIC_WEB_SOURCE_HEAD", "")
    report = {
        "version": 1,
        "scope": "Real Chromium multi-tab ownership and recovery proof (C33)",
        "sourceHead": head_env if re.fullmatch("[0-9a-f]{40}", head_env) else None,
        "outcome": "failed",
        "leaseSha256": sha256_file(ROOT / "lib/platform/browser_tab_lease.dart"),
        "fenceSha256": sha256_file(ROOT / "lib/platform/browser_owner_fence.dart"),
        "syncSha256": sha256_file(ROOT / "lib/api/browser_sync.dart"),
        "scenarios": {name: False for name in REQUIRED_SCENARIOS},
        "cloudEnabled": False,
        "appEditingEnabled": False,
    }

    chrome_ver = subprocess.run([chrome, "--version"], capture_output=True, text=True)
    report["chromeVersion"] = chrome_ver.stdout.strip() or None

    with disposable_dir() as temp:
        out_js = Path(temp, "probe.js")
        subprocess.run(
            [shutil.which("dart"), "compile", "js", "-O1", "-o", str(out_js),
             "tool/browser_multitab_probe.dart"],
            cwd=ROOT, check=True, timeout=150,
        )

        lock = threading.Lock()
        state = {
            "events": [],
            "pushes": [],
            "active": {},
            "max_concurrent": {},
            "flags": {},
        }

        def flag(key):
            with lock:
                if key not in state["flags"]:
                    state["flags"][key] = threading.Event()
                return state["flags"][key]

        def scenario_data(name):
            with lock:
                return (
                    [p for p in state["pushes"] if p["scenario"] == name],
                    [e for e in state["events"] if e.get("scenario") == name],
                    state["max_concurrent"].get(name, 0),
                )

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def handle(self):
                try:
                    super().handle()
                except (ConnectionResetError, BrokenPipeError):
                    pass

            def _send_json(self, status, payload):
                data = json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                parsed = urlparse(self.path)
                q = parse_qs(parsed.query)
                if parsed.path == "/probe.js":
                    body = out_js.read_bytes()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/javascript")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if parsed.path in ("/seed", "/tab-a", "/tab-b", "/iso"):
                    body = b'<script src="/probe.js"></script>'
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if parsed.path == "/wait":
                    key = q.get("key", [""])[0]
                    ok = flag(key).wait(20)
                    self._send_json(200, {"ready": ok})
                    return
                if parsed.path == "/gw/pull":
                    after = int(q.get("after", ["0"])[0])
                    self._send_json(200, {
                        "nextCursor": after,
                        "hasMore": False,
                        "rows": [],
                        "skipped": 0,
                    })
                    return
                self.send_error(404)

            def do_POST(self):
                parsed = urlparse(self.path)
                q = parse_qs(parsed.query)
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length else b"{}"
                data = json.loads(raw.decode("utf-8"))
                if parsed.path == "/event":
                    with lock:
                        state["events"].append(data)
                        sc = data.get("scenario", "")
                        if data.get("status") == "seeded":
                            state["flags"].setdefault(f"{sc}-seeded", threading.Event()).set()
                        if sc == "isolated_context":
                            state["flags"].setdefault("isolated-done", threading.Event()).set()
                        if data.get("status") == "done":
                            tab = data.get("tab")
                            state["flags"].setdefault(f"{sc}-{tab}-done", threading.Event()).set()
                    self._send_json(200, {"ok": True})
                    return
                if parsed.path == "/gw/push":
                    sc = q.get("scenario", [""])[0]
                    tab = q.get("tab", [""])[0]
                    row = data["rows"][0]
                    req_id = data["requestId"]
                    with lock:
                        cnt = state["active"].get(sc, 0) + 1
                        state["active"][sc] = cnt
                        state["max_concurrent"][sc] = max(state["max_concurrent"].get(sc, 0), cnt)
                        state["pushes"].append({
                            "scenario": sc,
                            "tab": tab,
                            "requestId": req_id,
                        })
                    if sc == "concurrent" and tab == "tab-a":
                        flag("concurrent-a-inflight").set()
                        flag("concurrent-tab-b-done").wait(5)
                    elif sc == "crash_takeover" and tab == "tab-a":
                        flag("crash-a-inflight").set()
                        # Keep socket open until CDP kills Tab A abruptly.
                        flag("crash-a-closed").wait(10)
                        with lock:
                            state["active"][sc] = max(0, state["active"][sc] - 1)
                        return
                    elif sc == "stale_delayed" and tab == "tab-a":
                        flag("stale-a-inflight").set()
                        flag("stale_delayed-tab-b-done").wait(12)
                    with lock:
                        state["active"][sc] = max(0, state["active"][sc] - 1)
                    self._send_json(200, {
                        "ok": True,
                        "results": [{
                            "id": row["id"],
                            "ok": True,
                            "version": 1,
                            "updated_at": "2026-12-23T12:00:00.000Z",
                        }],
                    })
                    return
                self.send_error(404)

        def launch(profile_dir, url, dbg_port=None):
            args = [
                chrome, "--headless=new", "--disable-gpu", "--no-first-run",
                "--disable-default-apps", "--disable-background-networking",
                "--disable-background-timer-throttling",
                "--disable-renderer-backgrounding",
                f"--user-data-dir={profile_dir}",
            ]
            if dbg_port is not None:
                args.append(f"--remote-debugging-port={dbg_port}")
            args.append(url)
            return subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def stop(proc):
            proc.terminate()
            proc.wait(timeout=30)

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as srv:
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()

            def seed_profile(sc, pdir):
                p = launch(pdir, f"http://127.0.0.1:{port}/seed?scenario={sc}")
                try:
                    if not flag(f"{sc}-seeded").wait(30):
                        raise RuntimeError(f"Seed timed out for {sc}")
                finally:
                    stop(p)

            # S1: concurrent two tabs sharing profile & origin
            p1 = Path(temp, "s1_concurrent")
            seed_profile("concurrent", p1)
            dbg = free_port()
            proc = launch(p1, f"http://127.0.0.1:{port}/tab-a?scenario=concurrent", dbg)
            try:
                wait_cdp(dbg)
                cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/tab-b?scenario=concurrent", method="PUT")
                flag("concurrent-tab-a-done").wait(25)
                flag("concurrent-tab-b-done").wait(25)
            finally:
                stop(proc)
            report["scenarios"]["concurrent"] = verify_concurrent(*scenario_data("concurrent"))

            # S2: abrupt Tab A crash/close via CDP while push is in flight
            p2 = Path(temp, "s2_crash")
            seed_profile("crash_takeover", p2)
            dbg = free_port()
            proc = launch(p2, f"http://127.0.0.1:{port}/tab-a?scenario=crash_takeover", dbg)
            try:
                wait_cdp(dbg)
                targets = cdp_json(dbg, "/json/list")
                tab_a_id = next(t["id"] for t in targets if "/tab-a" in t.get("url", ""))
                cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/tab-b?scenario=crash_takeover", method="PUT")
                if not flag("crash-a-inflight").wait(20):
                    raise RuntimeError("crash_takeover Tab A never entered push")
                cdp_text(dbg, f"/json/close/{tab_a_id}")
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    alive = {t["id"] for t in cdp_json(dbg, "/json/list")}
                    if tab_a_id not in alive:
                        break
                    time.sleep(0.1)
                flag("crash-a-closed").set()
                flag("crash_takeover-tab-b-done").wait(25)
            finally:
                stop(proc)
            report["scenarios"]["crash_takeover"] = verify_crash_takeover(*scenario_data("crash_takeover")[:2])

            # S3: receipt persisted before settlement + hard reopen
            p3 = Path(temp, "s3_receipt")
            seed_profile("receipt_reload", p3)
            proc = launch(p3, f"http://127.0.0.1:{port}/tab-b?scenario=receipt_reload")
            try:
                flag("receipt_reload-tab-b-done").wait(25)
            finally:
                stop(proc)
            report["scenarios"]["receipt_reload"] = verify_receipt_reload(*scenario_data("receipt_reload")[:2])

            # S4: stale/suspended lease (no Web Locks fallback) + delayed Tab A response
            p4 = Path(temp, "s4_stale")
            seed_profile("stale_delayed", p4)
            dbg = free_port()
            proc = launch(p4, f"http://127.0.0.1:{port}/tab-a?scenario=stale_delayed", dbg)
            try:
                wait_cdp(dbg)
                cdp_json(dbg, f"/json/new?http://127.0.0.1:{port}/tab-b?scenario=stale_delayed", method="PUT")
                flag("stale_delayed-tab-b-done").wait(25)
                flag("stale_delayed-tab-a-done").wait(25)
            finally:
                stop(proc)
            report["scenarios"]["stale_delayed"] = verify_stale_delayed(*scenario_data("stale_delayed")[:2])

            # S5: separate isolated browser context & owner isolation
            p5 = Path(temp, "s5_isolated")
            proc = launch(p5, f"http://127.0.0.1:{port}/iso?scenario=isolated_context")
            try:
                flag("isolated-done").wait(25)
            finally:
                stop(proc)
            _, iso_events, _ = scenario_data("isolated_context")
            report["scenarios"]["isolated_context"] = (
                len(iso_events) == 1
                and iso_events[0].get("status") == "pass"
                and iso_events[0].get("noteCount") == 0
            )

            srv.shutdown()

    if all(report["scenarios"].values()):
        report["outcome"] = "passed"
    else:
        for name, ok in report["scenarios"].items():
            if not ok:
                p, ev, mc = scenario_data(name)
                print(f"FAIL_DIAG {name}: max_concurrent={mc} pushes={p} events={ev}")
    print(json.dumps(report, indent=2))
    verify_report(report)
    out_path = ROOT / "ci-browser-multitab-proof.json"
    if os.environ.get("GITHUB_ACTIONS") == "true" or os.environ.get("ATOMIC_WRITE_MULTITAB_REPORT") == "1":
        out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    run_proof()
