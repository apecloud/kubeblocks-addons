import gzip
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from retain_events import retain


class RetentionTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.first = self.root / "events.00000001"
        self.first.write_bytes(b"one")

    def test_rotation(self):
        for name in ["events.00000002", "events.00000003", "events.00000004.partial", "other"]:
            (self.root / name).write_bytes(b"test")
        retain(self.root, 1)
        retain(self.root, 1)
        self.assertFalse(self.first.exists())
        self.assertFalse((self.root / "events.00000001.gz").exists())
        self.assertEqual(gzip.decompress((self.root / "events.00000002.gz").read_bytes()), b"test")
        for name in ["events.00000003", "events.00000004.partial", "other"]:
            self.assertEqual((self.root / name).read_bytes(), b"test")

    def test_ambiguous(self):
        (self.root / "events.00000002.gz").touch()
        with self.assertRaises(OSError):
            retain(self.root, 1)
        self.assertEqual(self.first.read_bytes(), b"one")

    def test_failure_preserves_original(self):
        (self.root / "events.00000002").touch()
        with patch("shutil.copyfileobj", side_effect=OSError):
            with self.assertRaises(OSError):
                retain(self.root, 1)
        self.assertEqual(self.first.read_bytes(), b"one")
        self.assertEqual(len(list(self.root.iterdir())), 2)

    def test_bad_count(self):
        with self.assertRaises(ValueError):
            retain(self.root, 0)


if __name__ == "__main__":
    unittest.main()
