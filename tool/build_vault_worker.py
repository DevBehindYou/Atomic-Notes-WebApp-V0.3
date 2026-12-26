"""Reproducible release-mode builder for the C35 dedicated browser vault worker.

Compiles tool/vault_worker_entry.dart with dart2js (-O2 --no-source-maps) using
the pinned pubspec.lock dependencies and emits vault_worker.js plus a small
SHA-256 build manifest into an output directory outside tracked Git files.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
ENTRY = ROOT / "tool" / "vault_worker_entry.dart"
WORKER_FILENAME = "vault_worker.js"
MANIFEST_FILENAME = "vault_worker.manifest.json"
COMPILER_FLAGS = ("-O2", "--no-source-maps")


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def build_vault_worker(
    output_dir: Path,
    *,
    entry: Path = ENTRY,
    timeout: int = 180,
) -> dict[str, object]:
    """Compile the worker JS bundle in release mode and return its manifest."""
    dart = shutil.which("dart")
    if not dart:
        raise RuntimeError("dart executable not found on PATH")
    if not entry.is_file():
        raise FileNotFoundError(f"Worker entry point missing: {entry}")

    out_dir = output_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    worker_path = out_dir / WORKER_FILENAME
    manifest_path = out_dir / MANIFEST_FILENAME

    cmd = [dart, "compile", "js", *COMPILER_FLAGS, "-o", str(worker_path), str(entry)]
    subprocess.run(cmd, cwd=ROOT, check=True, timeout=timeout)

    if not worker_path.is_file() or worker_path.stat().st_size == 0:
        raise RuntimeError(f"Worker compilation produced empty output: {worker_path}")

    # Refuse generated artifacts that accidentally sit at the repo's tracked web/ root.
    if out_dir == (ROOT / "web").resolve():
        raise RuntimeError("Refusing to write generated vault_worker.js into tracked web/")

    worker_bytes = worker_path.stat().st_size
    worker_sha = _sha256_file(worker_path)
    entry_sha = _sha256_file(entry)
    manifest: dict[str, object] = {
        "version": 1,
        "entry": entry.relative_to(ROOT).as_posix() if entry.is_relative_to(ROOT) else entry.name,
        "entrySha256": entry_sha,
        "output": WORKER_FILENAME,
        "sizeBytes": worker_bytes,
        "sha256": worker_sha,
        "compiler": "dart compile js",
        "flags": list(COMPILER_FLAGS),
    }
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build the C35 dedicated browser vault worker.")
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=ROOT / "build" / "vault_worker",
        help="Output directory for vault_worker.js and manifest (default: build/vault_worker).",
    )
    args = parser.parse_args(argv)
    manifest = build_vault_worker(args.output_dir)
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
