"""Exercise the release certificate preflight with synthetic local certificates."""

from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


NATIVE = Path(__file__).resolve().parents[1] / "native"
POWERSHELL = shutil.which("powershell") or shutil.which("pwsh")
OPENSSL = shutil.which("openssl")


@unittest.skipUnless(POWERSHELL and OPENSSL, "Requires PowerShell and OpenSSL")
class ReleaseCertificatePreflightTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "index.txt").touch()
        (self.root / "serial").write_text("01\n", encoding="ascii")
        (self.root / "openssl.cnf").write_text(
            "[req]\ndistinguished_name = dn\n[dn]\ncommonName = test\n"
            "[ca]\ndefault_ca = local\n[local]\ndatabase = index.txt\nserial = serial\n"
            "new_certs_dir = .\ndefault_md = sha256\ndefault_days = 365\n"
            "policy = policy\nunique_subject = no\n[policy]\ncommonName = supplied\n",
            encoding="ascii",
        )
        self.openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "openssl.cnf",
                     "-subj", "/CN=synthetic.invalid", "-keyout", "key.pem", "-out", "request.pem")

    def openssl(self, *args):
        subprocess.run([OPENSSL, *args], cwd=self.root, check=True, capture_output=True, timeout=15)

    def certificate(self, name, start_hours, end_hours):
        now = datetime.now(timezone.utc)
        start, end = (now + timedelta(hours=h) for h in (start_hours, end_hours))
        stamp = "%Y%m%d%H%M%SZ"
        self.openssl("ca", "-selfsign", "-batch", "-config", "openssl.cnf", "-keyfile", "key.pem",
                     "-in", "request.pem", "-startdate", start.strftime(stamp), "-enddate", end.strftime(stamp),
                     "-notext", "-out", name)
        return self.root / name

    def run_script(self, name, *args, minimum=None, certificate=None):
        env = {**os.environ, "TEMP": str(self.root), "TMP": str(self.root)}
        env.pop("PACE_PRIVATE_CLOUD_MIN_HOURS", None)
        env.pop("PACE_PRIVATE_CLOUD_CERT_FILE", None)
        env.pop("PACE_PRIVATE_CLOUD_IP", None)
        if minimum is not None:
            env["PACE_PRIVATE_CLOUD_MIN_HOURS"] = minimum
        if certificate is not None:
            env["PACE_PRIVATE_CLOUD_CERT_FILE"] = str(certificate)
        return subprocess.run([POWERSHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                               str(NATIVE / name), *map(str, args)],
                              env=env, capture_output=True, timeout=15)

    def preflight(self, cert, *, minimum=None):
        return self.run_script("check-cloud-certificate.ps1", "-CertificateFile", cert, minimum=minimum)

    def test_valid_private_leaf_and_configurable_remaining_lifetime(self):
        valid = self.certificate("valid.pem", -1, 720)
        self.assertEqual(self.preflight(valid).returncode, 0)
        short = self.certificate("short.pem", -1, 45)
        result = self.preflight(short)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"fewer than 168 hours", result.stderr)
        self.assertEqual(self.preflight(short, minimum="24").returncode, 0)
        self.assertNotEqual(self.preflight(valid, minimum="-1").returncode, 0)

    def test_expired_and_future_rejected_even_with_no_remaining_minimum(self):
        for name, start, end, message in (("expired.pem", -48, -5, b"has expired"),
                                           ("future.pem", 5, 720, b"not yet valid")):
            with self.subTest(name=name):
                result = self.preflight(self.certificate(name, start, end), minimum="0")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_build_rejects_mixed_pem_before_flutter_staging(self):
        cert = self.certificate("leaf.pem", -1, 720)
        mixed = self.root / "mixed.pem"
        mixed.write_bytes(cert.read_bytes() + (self.root / "key.pem").read_bytes())
        result = self.run_script("build.ps1", "-Platform", "windows", "-Distribution",
                                 "-CloudOrigin", "https://synthetic.invalid", "-OutputDirectory",
                                 self.root / "not-created", certificate=mixed)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"Expected exactly one public X.509 certificate PEM", result.stderr)
        self.assertFalse((self.root / "not-created").exists())
        self.assertEqual(list(self.root.glob("pace-flutter-*")), [])


if __name__ == "__main__":
    unittest.main()
