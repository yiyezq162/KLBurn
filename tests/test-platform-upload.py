#!/usr/bin/env python3
"""Platform-build log upload: a local fake portal, the real uploader and the real
bash wrapper. Public ISOs carry no upload config and must never send anything."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
import urllib.parse

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "rootfs/opt/klburn/lib"
UPLOADER = LIB / "platform_upload.py"
TOKEN = "ab" * 32
BUILD_ID = "0f3c2a51-7d43-4b1e-9c2a-5b8e1d0c4a77"


class FakePortal(BaseHTTPRequestHandler):
    """The three ingest endpoints, with the same chunk rules as the portal."""
    state = None

    def log_message(self, *_):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorised(self):
        st = self.state
        st["calls"].append((self.command, self.path))
        if self.headers.get("Authorization") != "Bearer " + TOKEN or st["revoked"]:
            self.reply(401, {"code": "UNAUTHENTICATED"})
            return False
        return True

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length", 0)))

    def do_POST(self):
        if not self.authorised():
            return
        st = self.state
        if self.path == "/api/ingest/uploads":
            req = json.loads(self.body())
            st["filename"], st["bytes"] = req["filename"], req["bytes"]
            self.reply(200, {"id": "11111111-2222-3333-4444-555555555555", "received": 0, "chunkMax": st["chunk"]})
        elif self.path.endswith("/complete"):
            self.body()
            st["complete"] = len(st["data"]) == st["bytes"]
            self.reply(200 if st["complete"] else 409, {"status": "QUEUED"})
        else:
            self.reply(404, {})

    def do_PUT(self):
        if not self.authorised():
            return
        st = self.state
        offset = int(urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)["offset"][0])
        chunk = self.body()
        if offset != len(st["data"]) or len(chunk) > st["chunk"]:
            self.reply(409, {"code": "CHUNK_REJECTED", "received": len(st["data"])})
            return
        st["data"] += chunk
        self.reply(200, {"received": len(st["data"])})


class PlatformUploadTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        FakePortal.state = {"calls": [], "data": b"", "chunk": 4096, "revoked": False, "complete": False}
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), FakePortal)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.config = self.base / "platform-upload.json"
        self.config.write_text(json.dumps({"schema": 1, "url": "http://127.0.0.1:%d" % self.server.server_port,
                                           "token": TOKEN, "build_id": BUILD_ID}))
        self.run_dir = self.base / "out" / "20261028-1200_PASS_SN123"
        (self.run_dir / "raw").mkdir(parents=True)
        (self.run_dir / "results.jsonl").write_text('{"id":"x","status":"PASS"}\n')
        # Incompressible bytes so the archive spans several 4 KiB chunks.
        (self.run_dir / "raw" / "dmesg.txt").write_bytes(os.urandom(20000))

    def uploader(self, *extra, config=None):
        return subprocess.run([sys.executable, "-I", str(UPLOADER), "--config", str(config or self.config),
                               "--run-dir", str(self.run_dir), "--version", "1.11.14", *extra],
                              capture_output=True, text=True, timeout=60)

    def received_names(self):
        with tarfile.open(fileobj=io.BytesIO(FakePortal.state["data"]), mode="r:gz") as tar:
            return sorted(tar.getnames())

    def test_uploads_only_this_run_in_chunks(self):
        # A neighbouring older run must not travel along.
        old = self.run_dir.parent / "20261027-0900_FAIL_SN999"
        old.mkdir()
        (old / "results.jsonl").write_text("{}\n")
        result = self.uploader()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        st = FakePortal.state
        self.assertTrue(st["complete"])
        self.assertEqual(st["filename"], self.run_dir.name + ".tar.gz")
        self.assertGreater(sum(1 for c in st["calls"] if c[0] == "PUT"), 3)
        self.assertEqual(self.received_names(), [self.run_dir.name, self.run_dir.name + "/raw",
                                                 self.run_dir.name + "/raw/dmesg.txt",
                                                 self.run_dir.name + "/results.jsonl"])
        self.assertIn("uploaded", result.stdout)
        self.assertNotIn(TOKEN, result.stdout + result.stderr)

    def test_revoked_token_fails_fast_without_retry(self):
        FakePortal.state["revoked"] = True
        started = time.monotonic()
        result = self.uploader()
        self.assertEqual(result.returncode, 1)
        self.assertIn("refused the upload token", result.stdout)
        self.assertEqual(len(FakePortal.state["calls"]), 1)
        self.assertLess(time.monotonic() - started, 10)

    def test_unreachable_portal_is_bounded(self):
        port = self.server.server_port
        self.server.shutdown()
        self.server.server_close()
        self.config.write_text(json.dumps({"schema": 1, "url": "http://127.0.0.1:%d" % port,
                                           "token": TOKEN, "build_id": BUILD_ID}))
        started = time.monotonic()
        result = self.uploader("--seconds", "8")
        self.assertEqual(result.returncode, 1)
        self.assertLess(time.monotonic() - started, 15)

    def test_bad_config_never_connects(self):
        for bad in ({"schema": 1, "url": "http://example.com", "token": TOKEN, "build_id": BUILD_ID},
                    {"schema": 1, "url": "https://example.com/x?y", "token": TOKEN, "build_id": BUILD_ID},
                    {"schema": 1, "url": "https://user@example.com", "token": TOKEN, "build_id": BUILD_ID},
                    {"schema": 1, "url": "https://example.com", "token": "short", "build_id": BUILD_ID},
                    {"schema": 2, "url": "https://example.com", "token": TOKEN, "build_id": BUILD_ID}):
            with self.subTest(bad=bad):
                path = self.base / "bad.json"
                path.write_text(json.dumps(bad))
                self.assertEqual(self.uploader(config=path).returncode, 1)
        self.assertEqual(FakePortal.state["calls"], [])

    def bash(self, script, config):
        # The real wrapper with the network stubbed: one NIC with link and DHCP.
        prelude = f"""
set -uo pipefail
NO_COLOR=1
PLATFORM_UPLOAD_CONF={config}
PLATFORM_UPLOAD_LOG={self.base / 'upload.log'}
source {LIB / 'core.sh'}
source {LIB / 'network.sh'}
# core.sh pins KLB_ROOT to the ISO path; point the wrapper at this checkout.
KLB_ROOT={ROOT / 'rootfs/opt/klburn'}
net_link_up_all() {{ :; }}
net_phys_ifaces() {{ printf 'eth0\\n'; }}
net_iface_has_carrier() {{ :; }}
net_dhcp() {{ printf '%s\\n' "$RAW_DIR" > {self.base / 'dhcp-raw-dir'}; }}
net_release() {{ :; }}
"""
        return subprocess.run(["bash", "-c", prelude + script], capture_output=True, text=True, timeout=60)

    def test_public_iso_has_no_config_and_sends_nothing(self):
        result = self.bash(f'platform_upload_run {self.run_dir}; echo "rc=$? state=$PLATFORM_UPLOAD_STATE"; '
                           'printf "[%s]" "$(platform_upload_line)"', self.base / "absent.json")
        self.assertIn("rc=0 state=off", result.stdout, result.stderr)
        self.assertIn("[]", result.stdout)
        self.assertEqual(FakePortal.state["calls"], [])
        self.assertFalse((self.base / "dhcp-raw-dir").exists())

    def test_wrapper_uploads_and_keeps_dhcp_log_out_of_run_dir(self):
        result = self.bash(f'RAW_DIR={self.run_dir}/raw; platform_upload_run {self.run_dir}; '
                           'echo "rc=$? state=$PLATFORM_UPLOAD_STATE"; platform_upload_line', self.config)
        self.assertIn("rc=0 state=done", result.stdout, result.stderr)
        self.assertIn("uploaded to the KLBurn platform", result.stdout)
        self.assertTrue(FakePortal.state["complete"])
        self.assertEqual((self.base / "dhcp-raw-dir").read_text().strip(), "/tmp")

    def test_wrapper_failure_is_one_line_not_a_verdict(self):
        FakePortal.state["revoked"] = True
        result = self.bash(f'platform_upload_run {self.run_dir}; echo "rc=$? state=$PLATFORM_UPLOAD_STATE"; '
                           'platform_upload_line', self.config)
        self.assertIn("rc=1 state=failed", result.stdout, result.stderr)
        self.assertIn("NOT uploaded (platform refused the upload token", result.stdout)
        self.assertFalse((self.run_dir / "results.jsonl").read_text().count("upload"))


if __name__ == "__main__":
    result = unittest.TextTestRunner().run(unittest.defaultTestLoader.loadTestsFromTestCase(PlatformUploadTests))
    failed = len(result.failures) + len(result.errors)
    print("通过 %d 项，失败 %d 项" % (result.testsRun - failed - len(result.skipped), failed))
    sys.exit(not result.wasSuccessful())
