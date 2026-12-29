import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from pace.wifi import pairing_token, serve


class WifiTest(unittest.TestCase):
    def test_pairing_token_persists(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = pairing_token(Path(tmp))
            self.assertGreaterEqual(len(first), 32)
            self.assertEqual(first, pairing_token(Path(tmp)))

    def test_public_and_wildcard_addresses_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            for address in ("0.0.0.0", "8.8.8.8", "169.254.1.1"):
                with self.subTest(address=address), self.assertRaises(ValueError):
                    serve(address, 18765, tmp, True)


if __name__ == "__main__":
    unittest.main()
