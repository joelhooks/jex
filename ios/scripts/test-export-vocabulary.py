import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class VocabularyExportTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.path = Path(root.name) / "words.hexwords"
        self.source = {"version": 1, "status": "vocabulary", "entries": [
            {"term": "Cafe\u0301Kit", "sounds_like": ["cafe kit"]}, {"term": "Rune"}]}

    def export(self, *options):
        return subprocess.run(
            [sys.executable, str(Path(__file__).with_name("export-vocabulary.py")), *options, str(self.path)],
            input=json.dumps(self.source), capture_output=True, text=True)

    def test_terms_only_and_no_overwrite(self):
        result = self.export()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertNotEqual(self.export("--include-sounds-like").returncode, 0)
        self.assertEqual(json.loads(self.path.read_bytes()), {
            "format": "hex.words", "version": 1, "vocabulary": [{"term": "CaféKit"}, {"term": "Rune"}]})

    def test_opt_in_maps_aliases(self):
        self.assertEqual(self.export("--include-sounds-like").returncode, 0)
        self.assertEqual(json.loads(self.path.read_bytes())["vocabulary"][0]["soundsLike"], ["cafe kit"])

    def test_rejected_input_creates_nothing(self):
        for invalid in ({"status": "error"}, [], {"status": "vocabulary", "entries": [{"term": ""}]}):
            self.source = invalid
            self.assertNotEqual(self.export().returncode, 0)
            self.assertFalse(self.path.exists())


if __name__ == "__main__":
    unittest.main()
