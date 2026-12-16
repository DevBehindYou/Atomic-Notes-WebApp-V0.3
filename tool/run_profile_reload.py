"""Reload C31 notes and each C32 journal checkpoint in a disposable profile."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]


@contextmanager
def disposable_profile():
    directory = tempfile.TemporaryDirectory()
    try:
        yield directory.name
    finally:
        # Windows Chrome children can hold cache handles after the parent exits.
        deadline = time.monotonic() + 20
        while True:
            try:
                directory.cleanup()
                break
            except PermissionError:
                if os.name != "nt" or time.monotonic() >= deadline:
                    raise
                time.sleep(0.25)


def prove():
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if not chrome:
        raise RuntimeError("Set CHROME_EXECUTABLE to an installed Chrome binary")
    with disposable_profile() as temp:
        output = Path(temp, "probe.js")
        subprocess.run([shutil.which("dart"), "compile", "js", "-O1", "-o",
                        str(output), "tool/profile_reload.dart"],
                       cwd=ROOT, check=True, timeout=150)
        expected = ["/seed", "/reopen", "/pending", "/pending",
                    "/receipt", "/settled", "/pass"]
        events = []
        done = threading.Event()

        class Handler(BaseHTTPRequestHandler):
            def handle(self):
                try:
                    super().handle()
                except ConnectionResetError:
                    pass  # Headless Chrome may close unused speculative sockets.

            def log_message(self, *_):
                pass

            def do_GET(self):
                if self.path == "/probe.js":
                    body = output.read_bytes()
                    mime = "text/javascript"
                elif self.path in expected or self.path == "/fail":
                    events.append(self.path)
                    running = events == expected[:len(events)] and self.path != "/pass"
                    body = b'<script src="/probe.js"></script>' if running else b""
                    mime = "text/html"
                else:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
                if self.path in ("/pass", "/fail") or events != expected[:len(events)]:
                    done.set()

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            proc = subprocess.Popen([
                chrome, "--headless=new", "--disable-background-networking",
                "--no-first-run", "--disable-default-apps", "--disable-gpu",
                f"--user-data-dir={Path(temp, 'browser')}",
                f"http://127.0.0.1:{server.server_port}/seed",
            ], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                if not done.wait(90) or events != expected:
                    raise RuntimeError(f"Profile reload proof failed at {events}")
            finally:
                proc.terminate()
                proc.wait(timeout=60)
                server.shutdown()
    print("Passed C31/C32 IndexedDB reload: draft, frozen retry, edit, receipt, settlement")


if __name__ == "__main__":
    prove()
