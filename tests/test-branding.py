#!/usr/bin/env python3
"""Brand input boundaries: actual shell roundtrip, not string matching."""
import importlib.util
import hashlib
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("branding", ROOT / "build/branding.py")
branding = importlib.util.module_from_spec(spec)
spec.loader.exec_module(branding)


class BrandingTests(unittest.TestCase):
    def setUp(self):
        # Test the official defaults independently of this checkout's selected brand.
        # A real customized checkout must run the same suite without losing its label.
        self.data = {
            "schema": 1, "display_name": "KLBurn", "console_name": "KLBurn",
            "report_title": "服务器出厂老化测试报告", "mem_report_title": "内存专用测试报告",
            "tagline": "Server Factory Burn-in Test", "custom": False,
            "logo": "", "logo_sha256": "",
            "open_source_url": "https://github.com/yiyezq162/KLBurn",
            "internal_attribution_tpl": "由 {display_name} 构建",
            "internal_attribution_tpl_en": "Built by {display_name}",
        }

    def test_checkout_brand_and_provenance(self):
        selected = branding.load_brand(ROOT / "build/branding.json")
        if not selected["custom"]:
            self.assertEqual(selected, self.data)
            return
        provenance = json.loads((ROOT / "build/custom-build.json").read_text(encoding="utf-8"))
        canonical = json.dumps(selected, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
        self.assertEqual(provenance["branding_sha256"], hashlib.sha256(canonical.encode()).hexdigest())
        self.assertIs(provenance["official"], False)
        self.assertEqual(provenance["publication"], "disabled")
        for edition in ("full", "mem"):
            values = branding.constants(selected, edition)
            self.assertEqual(values["COMPANY_NAME"], selected["display_name"] + "（定制构建）")
            self.assertEqual(values["BRAND_CUSTOM"], "1")
            self.assertEqual(values["BRAND_SHA256"], provenance["branding_sha256"])

    def load(self, data):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "branding.json"
            path.write_text(json.dumps(data), encoding="utf-8")
            return branding.load_brand(path)

    def test_default_both_editions(self):
        for edition in ("full", "mem"):
            values = branding.constants(self.data, edition)
            self.assertEqual(values["COMPANY_NAME"], "KLBurn")
            self.assertEqual(values["BRAND_CUSTOM"], "0")
            self.assertEqual(len(values["BRAND_SHA256"]), 64)
        self.assertNotEqual(branding.constants(self.data, "full")["REPORT_TITLE"],
                            branding.constants(self.data, "mem")["REPORT_TITLE"])

    def test_chinese_spaces_and_shell_roundtrip(self):
        self.data.update(display_name="示例 实验室 ' \" $HOME $(exit 42) `exit 43` <script>", custom=True)
        data = self.load(self.data)
        for edition in ("full", "mem"):
            values = branding.constants(data, edition)
            script = "\n".join(k + "=" + shlex.quote(v) for k, v in values.items())
            script += '\nprintf "%s" "$COMPANY_NAME"'
            result = subprocess.check_output(["bash", "-c", script], text=True)
            self.assertEqual(result, self.data["display_name"] + "（定制构建）")

    def test_path_traversal_rejected(self):
        for value in ("../logo.png", "/tmp/a.png", "a/b.png", "https://example.com/a.png"):
            with self.subTest(value=value):
                self.data["logo"] = value
                with self.assertRaises(ValueError):
                    self.load(self.data)

    def test_controls_rejected(self):
        for value in ("x\ny", "x\x1by", "x\u202ey", "x\x00y"):
            with self.subTest(value=repr(value)):
                self.data["display_name"] = value
                with self.assertRaises(ValueError):
                    self.load(self.data)

    def test_console_input_rejected(self):
        for value in ("中文", "$(id)", "a'", "a" * 41, "-option"):
            with self.subTest(value=value):
                self.data["console_name"] = value
                with self.assertRaises(ValueError):
                    self.load(self.data)

    def upload_data(self, **changes):
        data = {"schema": 1, "url": "https://klburn.example.com", "token": "ab" * 32,
                "build_id": "0f3c2a51-7d43-4b1e-9c2a-5b8e1d0c4a77"}
        data.update(changes)
        return data

    def test_upload_config_boundaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "platform-upload.json"
            path.write_text(json.dumps(self.upload_data()), encoding="utf-8")
            self.assertEqual(branding.load_upload(path)["build_id"], self.upload_data()["build_id"])
            for bad in (self.upload_data(url="http://klburn.example.com"),
                        self.upload_data(url="https://klburn.example.com/api"),
                        self.upload_data(url="https://u:p@klburn.example.com"),
                        self.upload_data(url="https://klburn.example.com?x=1"),
                        self.upload_data(token="AB" * 32),
                        self.upload_data(token="ab" * 31),
                        self.upload_data(build_id="../../etc"),
                        self.upload_data(schema=2),
                        dict(self.upload_data(), extra="x")):
                with self.subTest(bad=bad):
                    path.write_text(json.dumps(bad), encoding="utf-8")
                    with self.assertRaises(ValueError):
                        branding.load_upload(path)

    def constants_cli(self, upload):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "branding.json"
            config.write_text(json.dumps(self.data), encoding="utf-8")
            if upload is not None:
                (Path(tmp) / "platform-upload.json").write_text(json.dumps(upload), encoding="utf-8")
            return subprocess.run([sys.executable, str(ROOT / "build/branding.py"), "--config", str(config),
                                   "--edition", "full"], capture_output=True, text=True)

    def test_public_build_has_no_platform_id(self):
        result = self.constants_cli(None)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PLATFORM_BUILD_ID=''", result.stdout.splitlines())

    def test_platform_build_id_without_token(self):
        upload = self.upload_data()
        result = self.constants_cli(upload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PLATFORM_BUILD_ID=" + upload["build_id"], result.stdout.splitlines())
        # The token lives only in the 0600 file inside the ISO, never in shell constants.
        self.assertNotIn(upload["token"], result.stdout)
        self.assertNotEqual(self.constants_cli(self.upload_data(token="x")).returncode, 0)

    def test_digest_covers_identity(self):
        before = branding.constants(self.data, "full")["BRAND_SHA256"]
        self.data["display_name"] = "示例 实验室"
        self.assertNotEqual(before, branding.constants(self.data, "full")["BRAND_SHA256"])


if __name__ == "__main__":
    result = unittest.TextTestRunner().run(unittest.defaultTestLoader.loadTestsFromTestCase(BrandingTests))
    failed = len(result.failures) + len(result.errors)
    print("通过 %d 项，失败 %d 项" % (result.testsRun - failed - len(result.skipped), failed))
    sys.exit(not result.wasSuccessful())
