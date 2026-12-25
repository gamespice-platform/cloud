#!/usr/bin/env python3
"""Tests for check_world_models.py: python3 -I tools/test_check_world_models.py"""
import json, os, subprocess, sys, tempfile, unittest

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "check_world_models.py")


class WorldModels(unittest.TestCase):
    def run_pack(self, store, have):
        with tempfile.TemporaryDirectory() as d:
            w = os.path.join(d, "worlds", "a")
            os.makedirs(os.path.join(w, "models"))
            if have:
                open(os.path.join(w, "models", "v.glb"), "w").close()
            doc = {"licence": {"model_store": store, "model_stand_ins": [{"stand_in": "lib/v", "store_file": "v.glb"}]},
                   "props": [{"stand_in": "lib/v"}]}
            with open(os.path.join(w, "a.json"), "w") as f:
                json.dump(doc, f)
            return subprocess.run([sys.executable, "-I", TOOL, d], capture_output=True, text=True)

    def test_bundled_pack_passes(self):
        r = self.run_pack("models", True)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_repository_path_refused(self):
        r = self.run_pack("../../../model-library", True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not a folder of this pack", r.stderr)

    def test_missing_model_refused(self):
        self.assertEqual(self.run_pack("models", False).returncode, 1)


if __name__ == "__main__":
    unittest.main()
