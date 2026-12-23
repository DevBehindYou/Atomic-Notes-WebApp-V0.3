"""Unit tests for the C34 independent App C11/C12 ATNA verifier."""
import base64
import hashlib
import json
from pathlib import Path
import struct
import sys
import unittest

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

sys.path.insert(0, str(Path(__file__).resolve().parent))
from run_browser_backup_proof import TEST_KEY, TEST_SALT, verify_atna_bytes


def _compact(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def _sample_notes():
    return [
        {
            "id": "11111111-1111-4111-8111-111111111111",
            "kind": "text",
            "title": "Plan",
            "body": "First line",
            "items": [],
            "pinned": False,
            "important": False,
            "deleted": False,
            "createdAt": "2026-11-01T09:30:00.000123Z",
            "updatedAt": "2026-11-02T18:05:07.123456Z",
        },
        {
            "id": "22222222-2222-4222-8222-222222222222",
            "kind": "todo",
            "title": "Checklist",
            "body": "",
            "items": [
                {"t": "Buy milk", "d": False},
                {"t": "Ship", "d": True},
                {"t": "Verify", "d": False},
            ],
            "pinned": True,
            "important": True,
            "deleted": False,
            "createdAt": "2026-11-01T09:30:00.000123Z",
            "updatedAt": "2026-11-02T18:05:07.123456Z",
        },
        {
            "id": "33333333-3333-4333-8333-333333333333",
            "kind": "text",
            "title": "Rich",
            "body": json.dumps(
                {"v": 2, "tags": ["work", "\U0001F468\u200D\U0001F469"], "blocks": []},
                separators=(",", ":"),
                ensure_ascii=False,
            ),
            "items": [{"t": "atomic-notes:rich-document:v2", "d": False}],
            "pinned": False,
            "important": False,
            "deleted": False,
            "createdAt": "2026-11-01T09:30:00.000123Z",
            "updatedAt": "2026-11-02T18:05:07.123456Z",
        },
        {
            "id": "44444444-4444-4444-8444-444444444444",
            "kind": "text",
            "title": "Task",
            "body": "Header",
            "items": [{"t": "atomic-notes:task-lines:v1", "d": False}],
            "pinned": False,
            "important": False,
            "deleted": False,
            "createdAt": "2026-11-01T09:30:00.000123Z",
            "updatedAt": "2026-11-02T18:05:07.123456Z",
        },
        {
            "id": "55555555-5555-4555-8555-555555555555",
            "kind": "text",
            "title": "Deleted",
            "body": "Tombstone",
            "items": [],
            "pinned": False,
            "important": False,
            "deleted": True,
            "createdAt": "2026-11-01T09:30:00.000123Z",
            "updatedAt": "2026-11-02T18:05:07.123456Z",
        },
    ]


def _build(notes, *, key=None):
    encoded = [_compact(n) for n in notes]
    manifest = {
        "format": "atomic-notes-archive",
        "version": 1,
        "requires": [],
        "createdAt": "2026-11-07T00:00:00.000Z",
        "vault": {"encVersion": 1, "kdf": {"memory": 65536, "iterations": 3, "parallelism": 1}},
        "entries": [
            {
                "id": n["id"],
                "path": f"notes/{n['id']}.json",
                "kind": n["kind"],
                "deleted": n["deleted"],
                "sealed": False,
                "bytes": len(b),
                "sha256": hashlib.sha256(b).hexdigest(),
                "updatedAt": n["updatedAt"],
            }
            for n, b in zip(notes, encoded)
        ],
    }
    if key is None:
        header = b"ATNA" + bytes([1, 0])
        aes = None
    else:
        header = b"ATNA" + bytes([1, 1, 1]) + struct.pack(">IIB", 65536, 3, 1) + TEST_SALT
        aes = AESGCM(key)
    hh = hashlib.sha256(header).digest()
    out = bytearray(header)
    payloads = [(_compact(manifest), False)] + [(b, False) for b in encoded] + [(_compact({"entries": len(notes)}), True)]
    for idx, (p, tr) in enumerate(payloads):
        if aes is None:
            body = p
        else:
            nonce = bytes([(idx * 13 + i) & 0xFF for i in range(12)])
            aad = hh + struct.pack(">IB", idx, 1 if tr else 0)
            body = nonce + aes.encrypt(nonce, p, aad)
        out.extend(struct.pack(">I", len(body)))
        out.extend(body)
    return bytes(out)


class BrowserBackupProofTest(unittest.TestCase):
    def test_accepts_plain_and_encrypted_valid_atna(self):
        notes = _sample_notes()
        self.assertEqual(verify_atna_bytes(_build(notes)), {"entries": 5, "encrypted": False})
        self.assertEqual(
            verify_atna_bytes(_build(notes, key=TEST_KEY), decrypt_key=TEST_KEY),
            {"entries": 5, "encrypted": True},
        )

    def test_rejects_trailing_bytes(self):
        with self.assertRaises(ValueError):
            verify_atna_bytes(_build(_sample_notes()) + b"\x00")

    def test_rejects_wrong_key_and_tamper(self):
        enc = bytearray(_build(_sample_notes(), key=TEST_KEY))
        with self.assertRaises(Exception):
            verify_atna_bytes(bytes(enc), decrypt_key=bytes(32))
        enc[-1] ^= 1
        with self.assertRaises(Exception):
            verify_atna_bytes(bytes(enc), decrypt_key=TEST_KEY)

    def test_rejects_bad_magic_and_field_order(self):
        plain = bytearray(_build(_sample_notes()))
        plain[0] = ord("X")
        with self.assertRaises(ValueError):
            verify_atna_bytes(bytes(plain))

        notes = _sample_notes()
        reordered = {"title": notes[0]["title"], "id": notes[0]["id"], **{k: v for k, v in notes[0].items() if k not in ("title", "id")}}
        notes[0] = reordered
        with self.assertRaises(ValueError):
            verify_atna_bytes(_build(notes))

    def test_base64_roundtrip_smoke(self):
        encoded = base64.b64encode(_build(_sample_notes())).decode("ascii")
        self.assertEqual(verify_atna_bytes(base64.b64decode(encoded))["entries"], 5)


if __name__ == "__main__":
    unittest.main()
