"""Real headless Chromium proof for C34 browser backup/import and IDB staging."""
import base64
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import threading
import time

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

ROOT = Path(__file__).resolve().parents[1]
EXPECTED_STEPS = [
    "/seed",
    "/export",
    "/stage-crash",
    "/after-stage-crash",
    "/commit-crash",
    "/after-commit-crash",
    "/verify-reload",
    "/outbox-guard",
    "/adapter-guards",
    "/pass",
]
EXPECTED_PORTABLE_KEYS = [
    "id", "kind", "title", "body", "items",
    "pinned", "important", "deleted", "createdAt", "updatedAt",
]
TEST_KEY = bytes(range(32))
TEST_SALT = bytes(range(100, 116))


@contextmanager
def disposable_profile():
    directory = tempfile.TemporaryDirectory()
    try:
        yield directory.name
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


def find_chrome():
    chrome = os.environ.get("CHROME_EXECUTABLE") or shutil.which("google-chrome")
    if chrome:
        return chrome
    if os.name == "nt":
        for candidate in (
            r"C:\Program Files\Google\Chrome\Application\chrome.exe",
            r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
        ):
            if Path(candidate).exists():
                return candidate
    raise RuntimeError("Set CHROME_EXECUTABLE to an installed Chrome binary")


def verify_atna_bytes(data: bytes, *, decrypt_key: bytes | None = None) -> dict:
    """Independent App C11/C12 wire-format verifier (no Dart code shared)."""
    if len(data) < 6 or data[:4] != b"ATNA" or data[4] != 1:
        raise ValueError("invalid ATNA header")
    mode = data[5]
    if decrypt_key is None:
        if mode != 0:
            raise ValueError("expected plain mode")
        header_len = 6
        aes = None
    else:
        if mode != 1 or len(data) < 32 or data[6] != 1:
            raise ValueError("expected password mode with Argon2id")
        memory, iterations, parallelism = struct.unpack(">IIB", data[7:16])
        if (memory, iterations, parallelism) != (65536, 3, 1):
            raise ValueError("unsupported KDF profile")
        if data[16:32] != TEST_SALT:
            raise ValueError("unexpected salt")
        header_len = 32
        aes = AESGCM(decrypt_key)

    header_hash = hashlib.sha256(data[:header_len]).digest()
    offset = header_len
    index = 0

    def next_frame(is_trailer: bool = False) -> bytes:
        nonlocal offset, index
        if offset + 4 > len(data):
            raise ValueError("truncated frame length")
        length = struct.unpack(">I", data[offset:offset + 4])[0]
        offset += 4
        if offset + length > len(data):
            raise ValueError("truncated frame body")
        body = data[offset:offset + length]
        offset += length
        cur = index
        index += 1
        if aes is None:
            return body
        if length < 28:
            raise ValueError("encrypted frame too short")
        nonce, ct = body[:12], body[12:]
        aad = header_hash + struct.pack(">IB", cur, 1 if is_trailer else 0)
        return aes.decrypt(nonce, ct, aad)

    manifest = json.loads(next_frame().decode("utf-8"))
    if manifest["format"] != "atomic-notes-archive" or manifest["version"] != 1:
        raise ValueError("invalid manifest format/version")
    if manifest["requires"] != []:
        raise ValueError("unexpected requires")
    entries = manifest["entries"]
    if len(entries) != 5:
        raise ValueError(f"expected 5 entries, got {len(entries)}")

    notes = {}
    for entry in entries:
        raw = next_frame()
        if len(raw) != entry["bytes"]:
            raise ValueError("entry byte-length mismatch")
        if hashlib.sha256(raw).hexdigest() != entry["sha256"]:
            raise ValueError("entry sha256 mismatch")
        note = json.loads(raw.decode("utf-8"))
        if list(note.keys()) != EXPECTED_PORTABLE_KEYS:
            raise ValueError(f"unexpected field order: {list(note.keys())}")
        if entry["path"] != f"notes/{entry['id']}.json":
            raise ValueError("unexpected entry path")
        notes[note["id"]] = note

    trailer = json.loads(next_frame(is_trailer=True).decode("utf-8"))
    if trailer != {"entries": len(entries)}:
        raise ValueError("invalid trailer")
    if offset != len(data):
        raise ValueError("trailing bytes after trailer")

    todo = notes["22222222-2222-4222-8222-222222222222"]
    if not (todo["pinned"] and todo["important"] and todo["updatedAt"] == "2026-11-02T18:05:07.123456Z"):
        raise ValueError("checklist metadata or microseconds lost")
    if [(i["t"], i["d"]) for i in todo["items"]] != [
        ("Buy milk", False), ("Ship", True), ("Verify", False)
    ]:
        raise ValueError("checklist order or checked states lost")
    if not notes["55555555-5555-4555-8555-555555555555"]["deleted"]:
        raise ValueError("tombstone lost")
    rich = json.loads(notes["33333333-3333-4333-8333-333333333333"]["body"])
    if rich["v"] != 2 or rich["tags"] != ["work", "\U0001F468\u200D\U0001F469"]:
        raise ValueError("rich-document:v2 tags lost")
    return {"entries": len(entries), "encrypted": decrypt_key is not None}


def prove():
    chrome = find_chrome()
    dart = shutil.which("dart")
    if not dart:
        raise RuntimeError("dart not found on PATH")
    with disposable_profile() as temp:
        output = Path(temp, "probe.js")
        subprocess.run(
            [dart, "compile", "js", "-O1", "-o", str(output),
             "tool/browser_backup_probe.dart"],
            cwd=ROOT, check=True, timeout=180,
        )
        events = []
        verified = []
        done = threading.Event()

        class Handler(BaseHTTPRequestHandler):
            def handle(self):
                try:
                    super().handle()
                except ConnectionResetError:
                    pass

            def log_message(self, *_):
                pass

            def do_POST(self):
                if self.path != "/verify-atna":
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    payload = json.loads(self.rfile.read(length).decode("utf-8"))
                    plain_info = verify_atna_bytes(base64.b64decode(payload["plain"]))
                    enc_info = verify_atna_bytes(
                        base64.b64decode(payload["encrypted"]),
                        decrypt_key=TEST_KEY,
                    )
                    verified.extend([plain_info, enc_info])
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"ok")
                except Exception:
                    self.send_response(400)
                    self.end_headers()
                    self.wfile.write(b"bad")

            def do_GET(self):
                if self.path == "/probe.js":
                    body = output.read_bytes()
                    mime = "text/javascript"
                elif self.path in EXPECTED_STEPS or self.path == "/fail":
                    events.append(self.path)
                    running = (
                        events == EXPECTED_STEPS[:len(events)]
                        and self.path != "/pass"
                    )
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
                if self.path in ("/pass", "/fail") or events != EXPECTED_STEPS[:len(events)]:
                    done.set()

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            proc = subprocess.Popen(
                [
                    chrome, "--headless=new", "--disable-background-networking",
                    "--no-first-run", "--disable-default-apps", "--disable-gpu",
                    f"--user-data-dir={Path(temp, 'browser')}",
                    f"http://127.0.0.1:{server.server_port}/seed",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            try:
                if not done.wait(120) or events != EXPECTED_STEPS or len(verified) != 2:
                    raise RuntimeError(
                        f"C34 backup browser proof failed at {events} (verified={len(verified)})"
                    )
            finally:
                proc.terminate()
                proc.wait(timeout=60)
                server.shutdown()
    print("Passed C34 Chromium backup proof: export (plain+encrypted ATNA -> App C11/C12), staging rollback, committing resume+cleanup, reload persistence, outbox guard")


if __name__ == "__main__":
    prove()
