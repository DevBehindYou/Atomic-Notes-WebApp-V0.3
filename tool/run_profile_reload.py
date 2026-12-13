"""Reload the compiled C31 store in two real documents in a disposable profile."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]


def prove():
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if not chrome:
        raise RuntimeError("Set CHROME_EXECUTABLE to an installed Chrome binary")
    with tempfile.TemporaryDirectory() as temp:
        output = Path(temp, "probe.js")
        subprocess.run([shutil.which("dart"), "compile", "js", "-O1", "-o",
                        str(output), "tool/profile_reload.dart"],
                       cwd=ROOT, check=True, timeout=150)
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
                elif self.path in ("/seed", "/reopen", "/pass", "/fail"):
                    events.append(self.path)
                    body = b'<script src="/probe.js"></script>' if len(events) < 3 else b""
                    mime = "text/html"
                else:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(body)
                if self.path in ("/pass", "/fail"):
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
                if not done.wait(90) or events != ["/seed", "/reopen", "/pass"]:
                    raise RuntimeError("Profile reload proof failed")
            finally:
                proc.terminate()
                proc.wait(timeout=60)
                server.shutdown()
                if os.name == "nt":
                    time.sleep(1)  # Chromium subprocesses release profile locks asynchronously.
        print("Passed C31 fresh-document IndexedDB reload")


if __name__ == "__main__":
    prove()
