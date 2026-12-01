"""Verify the committed import byte bindings without external source access."""
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parent.parent
manifest = json.loads((root / 'docs/IMPORT_MANIFEST.json').read_text())
assert manifest['sourceCommit'] == '7468460d7e36c4936f03f9fa29084c611975e0e1'
for item in manifest['files']:
    actual = hashlib.sha256((root / item['path']).read_bytes()).hexdigest()
    if actual != item['importedSha256']:
        raise SystemExit('Import hash mismatch: ' + item['path'])
print(f"Verified {len(manifest['files'])} imported file hashes")
