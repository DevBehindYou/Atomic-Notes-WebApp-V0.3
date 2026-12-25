import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class WebAppHealthMarkerTest(unittest.TestCase):
    def test_static_health_marker_shape_and_size(self) -> None:
        marker_path = ROOT / "web" / "atomic-health.json"
        raw = marker_path.read_text(encoding="utf-8")
        self.assertLessEqual(len(raw.encode("utf-8")), 256)
        payload = json.loads(raw)
        self.assertEqual(
            payload,
            {"status": "ok", "service": "atomic-notes-webapp"},
        )
        # Must never carry a guessed version, environment, or secret field.
        self.assertNotIn("version", payload)
        self.assertNotIn("environment", payload)

    def test_vercel_config_preserves_rewrites_and_sets_no_store_headers(self) -> None:
        config = json.loads((ROOT / "vercel.json").read_text(encoding="utf-8"))
        headers = {entry["source"]: entry["headers"] for entry in config["headers"]}
        self.assertIn("/atomic-health.json", headers)
        header_map = {h["key"]: h["value"] for h in headers["/atomic-health.json"]}
        self.assertEqual(
            header_map.get("Cache-Control"),
            "no-store, no-cache, must-revalidate",
        )
        self.assertEqual(header_map.get("X-Content-Type-Options"), "nosniff")
        self.assertIn("application/json", header_map.get("Content-Type", ""))

        # Existing /api/* rewrites must stay intact and no SPA HTML fallback is added.
        sources = {entry["source"] for entry in config["rewrites"]}
        self.assertIn("/api/health", sources)
        self.assertIn("/api/ready", sources)
        self.assertNotIn("/atomic-health.json", sources)
        self.assertNotIn("/(.*)", sources)
        self.assertNotIn("/:path*", sources)


if __name__ == "__main__":
    unittest.main()
