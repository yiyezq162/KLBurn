#!/usr/bin/env python3
"""Exercise the actual customization CLI against disposable Git repositories."""
import json
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import unittest
from unittest import mock
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("builder", ROOT / "tools/customize/klburn-builder.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


class CustomizeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.source = self.base / "original"
        (self.source / "build").mkdir(parents=True)
        for name in ("branding.json", "branding.py"):
            shutil.copy2(ROOT / "build" / name, self.source / "build" / name)
        (self.source / "tests").mkdir()
        shutil.copy2(ROOT / "tests/test-branding.py", self.source / "tests/test-branding.py")
        (self.source / "build/config.sh").write_text('KLBURN_VERSION="1.11.0"\n', encoding="utf-8")
        (self.source / ".gitignore").write_text("vendor/\ntest_out/\n", encoding="utf-8")
        self.git("init", "-q")
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "synthetic source fixture")
        self.original = self.git("rev-parse", "HEAD")
        self.workspace = self.base / "custom workspace"

    def git(self, *args, cwd=None):
        return subprocess.check_output(["git", *args], cwd=cwd or self.source, text=True).strip()

    def command(self, *extra):
        return subprocess.run([sys.executable, str(ROOT / "tools/customize/klburn-builder.py"),
                               "--source", str(self.source), "--ref", "HEAD",
                               "--workspace", str(self.workspace), "--backend", "prepare", *extra],
                              capture_output=True, text=True)

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        target = self.workspace / "source"
        self.assertEqual(self.git("status", "--porcelain", cwd=target), "")
        self.assertEqual(self.git("remote", cwd=target), "")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.original)
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertIn("NOT_RUN", result.stdout)
        # Actual generated source must pass its brand suite, not only CLI preparation.
        check = subprocess.run([sys.executable, str(target / "tests/test-branding.py")],
                               capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        return target

    def test_default_brand_private_commit(self):
        target = self.assert_success(self.command())
        data = json.loads((target / "build/branding.json").read_text())
        self.assertEqual(data["display_name"], "KLBurn")
        self.assertTrue(data["custom"])
        self.assertIn("-custom.", (target / "build/config.sh").read_text())
        self.assertEqual(json.loads((target / "build/custom-build.json").read_text())["upstream_commit"], self.original)

    def test_platform_upload_config_committed_privately(self):
        token = "cd" * 32
        build_id = "0f3c2a51-7d43-4b1e-9c2a-5b8e1d0c4a77"
        config = self.base / "upload.json"
        config.write_text(json.dumps({"schema": 1, "url": "https://klburn.example.com",
                                      "token": token, "build_id": build_id}))
        result = self.command("--upload-config", str(config))
        target = self.assert_success(result)
        # Token travels by file only: never echoed by the builder.
        self.assertNotIn(token, result.stdout + result.stderr)
        self.assertEqual(json.loads((target / "build/platform-upload.json").read_text())["token"], token)
        self.assertIn("build/platform-upload.json", self.git("ls-files", "build", cwd=target).splitlines())
        provenance = json.loads((target / "build/custom-build.json").read_text())
        self.assertIs(provenance["log_upload"], True)
        self.assertEqual(provenance["platform_build_id"], build_id)
        self.assertNotIn(token, json.dumps(provenance))
        # The original source never receives the token.
        self.assertFalse((self.source / "build/platform-upload.json").exists())

    def test_no_upload_config_by_default(self):
        target = self.assert_success(self.command())
        self.assertFalse((target / "build/platform-upload.json").exists())
        self.assertIs(json.loads((target / "build/custom-build.json").read_text())["log_upload"], False)

    def test_invalid_upload_config_refused(self):
        config = self.base / "upload.json"
        config.write_text(json.dumps({"schema": 1, "url": "http://klburn.example.com",
                                      "token": "cd" * 32, "build_id": "0f3c2a51-7d43-4b1e-9c2a-5b8e1d0c4a77"}))
        self.assertNotEqual(self.command("--upload-config", str(config)).returncode, 0)

    def test_tag_without_backend_global_identity(self):
        isolated_home = self.base / "isolated-home"
        isolated_home.mkdir()
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith(("GIT_", "EMAIL"))}
        environment.update(GIT_CONFIG_NOSYSTEM="1",
                           GIT_CONFIG_GLOBAL=str(isolated_home / "absent-global-config"),
                           GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="user.useConfigOnly",
                           GIT_CONFIG_VALUE_0="true")
        with mock.patch.dict(os.environ, environment, clear=True):
            target = self.assert_success(self.command())
            tag = subprocess.run(["git", "-c", "safe.directory=" + str(target),
                                  "tag", "-a", "private-fixture", "-m", "synthetic acceptance"],
                                 cwd=target, capture_output=True, text=True)
            self.assertEqual(tag.returncode, 0, tag.stdout + tag.stderr)
            self.assertEqual(self.git("cat-file", "-t", "private-fixture", cwd=target), "tag")
            self.assertEqual(self.git("rev-parse", "private-fixture^{}", cwd=target),
                             self.git("rev-parse", "HEAD", cwd=target))
        self.assertEqual(list(isolated_home.iterdir()), [])
        self.assertEqual(subprocess.run(["git", "config", "--local", "--get", "user.email"],
                                       cwd=self.source, capture_output=True).returncode, 1)

    def test_chinese_space_and_injection_as_data(self):
        name = '示例 实验室 $(exit 9) <script> "'
        target = self.assert_success(self.command("--name", name, "--console-name", "Example Lab"))
        self.assertEqual(json.loads((target / "build/branding.json").read_text())["display_name"], name)

    def test_existing_workspace_preserved(self):
        self.workspace.mkdir()
        marker = self.workspace / "keep.txt"
        marker.write_text("preserve me")
        self.assertNotEqual(self.command().returncode, 0)
        self.assertEqual(marker.read_text(), "preserve me")

    def test_unsafe_console_refused(self):
        self.assertNotEqual(self.command("--console-name", "$(touch injected)").returncode, 0)
        self.assertFalse((self.source / "injected").exists())
        self.assertEqual(self.git("rev-parse", "HEAD"), self.original)

    def test_non_png_logo_refused(self):
        logo = self.base / "logo.svg"
        logo.write_text('<svg onload="alert(1)"/>')
        self.assertNotEqual(self.command("--logo", str(logo)).returncode, 0)

    def collected_fixture(self):
        version = "1.11.0-custom.012345abcdef"
        output_dir = self.base / "collected"
        receipt_path = output_dir / ("release-" + version) / "manifest.json"
        receipt_path.parent.mkdir(parents=True)
        artifacts = {}
        for edition, prefix in (("full", "KLBurn-"), ("mem", "KLBurn-MEM-")):
            name = prefix + version + "-20261015.iso"
            payload = ("synthetic " + edition).encode()
            digest = hashlib.sha256(payload).hexdigest()
            (output_dir / name).write_bytes(payload)
            (output_dir / (name + ".sha256")).write_text(digest + "\n")
            artifacts[edition] = {"file": name, "bytes": len(payload), "sha256": digest}
        receipt = {"version": version, "commit": self.original, "artifacts": artifacts}
        receipt_path.write_text(json.dumps(receipt))
        return output_dir, version, receipt_path, receipt

    def test_collected_pair(self):
        path, version, _, receipt = self.collected_fixture()
        self.assertEqual(builder.verify_collected(path, version, self.original), receipt)

    def test_empty_collection_rejected(self):
        with self.assertRaises(ValueError):
            builder.verify_collected(self.base, "1.11.0-custom.012345abcdef", self.original)

    def test_missing_edition_rejected(self):
        path, version, receipt_path, receipt = self.collected_fixture()
        del receipt["artifacts"]["mem"]
        receipt_path.write_text(json.dumps(receipt))
        with self.assertRaises(ValueError):
            builder.verify_collected(path, version, self.original)

    def test_wrong_commit_rejected(self):
        path, version, _, _ = self.collected_fixture()
        with self.assertRaises(ValueError):
            builder.verify_collected(path, version, "0" * 40)

    def test_tampered_bytes_rejected(self):
        path, version, _, receipt = self.collected_fixture()
        iso = path / receipt["artifacts"]["mem"]["file"]
        iso.write_bytes(b"x" * iso.stat().st_size)
        with self.assertRaises(ValueError):
            builder.verify_collected(path, version, self.original)

    def test_receipt_path_traversal_rejected(self):
        path, version, receipt_path, receipt = self.collected_fixture()
        receipt["artifacts"]["full"]["file"] = "../private.iso"
        receipt_path.write_text(json.dumps(receipt))
        with self.assertRaises(ValueError):
            builder.verify_collected(path, version, self.original)

    def test_remote_early_failure_preserves_session_log(self):
        self.workspace.mkdir()
        real_run = subprocess.run
        def fail(command, **kwargs):
            if command[0] not in ("ssh", "scp"):
                return real_run(command, **kwargs)
            kwargs["stdout"].write(b"synthetic early backend failure\n")
            return subprocess.CompletedProcess(command, 1)
        with mock.patch.object(builder, "run"), mock.patch.object(builder.subprocess, "run", side_effect=fail):
            with self.assertRaises(ValueError):
                builder.build_ssh(SimpleNamespace(ssh="builder@example.invalid"), self.source, self.workspace)
        log = (self.workspace / "ssh-session.log").read_text()
        self.assertEqual(log.count("synthetic early backend failure"), 2)
        receipt = json.loads((self.workspace / "remote-build.json").read_text())
        self.assertEqual(receipt["session_log"], "ssh-session.log")
        self.assertEqual(self.git("status", "--porcelain"), "")

    @unittest.skipUnless(os.name == "posix", "receiver integration requires POSIX execution")
    def test_ssh_git_modes_survive_sender_permission_loss(self):
        entry = self.source / "可执行 入口.sh"
        entry.write_text("#!/bin/sh\nprintf 'RECEIVER_ENTRY_RAN\\n'\n")
        entry.chmod(0o755)
        ordinary = self.source / "ordinary.sh"
        ordinary.write_text("data, deliberately not executable\n")
        ordinary.chmod(0o644)
        remote_tool = self.source / "tools/customize/klburn-builder.py"
        remote_tool.parent.mkdir(parents=True)
        remote_tool.write_text(
            "import pathlib,subprocess,sys\n"
            "root=pathlib.Path(sys.argv[2])/'source'\n"
            "entry=root/'可执行 入口.sh'\n"
            "assert subprocess.check_output([str(entry)])==b'RECEIVER_ENTRY_RAN\\n'\n"
            "assert not subprocess.check_output(['git','-C',str(root),'status','--porcelain'])\n"
            "entry.chmod(0o644)\n"
            "assert subprocess.check_output(['git','-C',str(root),'status','--porcelain'])\n"
            "entry.chmod(0o755)\n"
            "print('POSIX_RECEIVER_AND_MODE_GUARD_OK')\n", encoding="utf-8")
        self.git("config", "core.filemode", "true")
        self.git("add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "executable transport fixture")
        # A Windows sender can report clean while its filesystem loses executable bits.
        self.git("config", "core.filemode", "false")
        for name in self.git("ls-files", "-z").split("\0"):
            if name: (self.source / name).chmod(0o644)
        ordinary.chmod(0o666)
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.workspace.mkdir()
        receiver = tempfile.TemporaryDirectory(prefix="klburn-custom-", dir="/var/tmp")
        self.addCleanup(receiver.cleanup)
        remote = Path(receiver.name)
        observed = {}
        real_run = subprocess.run
        class ReceiverReached(Exception):
            pass
        def network_boundary(command, **kwargs):
            if command[0] != "ssh":
                return real_run(command, **kwargs)
            self.assertIn("builder@example.invalid", command)
            if command[-1].startswith("mkdir -m 700 -- "):
                return subprocess.CompletedProcess(command, 0)
            if command[-1].startswith("tar --no-same-owner "):
                with tarfile.open(self.workspace / "source.tar") as archive:
                    observed["entry_mode"] = archive.getmember("source/可执行 入口.sh").mode
                    observed["ordinary_mode"] = archive.getmember("source/ordinary.sh").mode
                return real_run(["bash", "-c", command[-1]], timeout=30, **kwargs)
            observed["receiver_returncode"] = real_run(
                ["bash", "-c", command[-1]], timeout=30, **kwargs).returncode
            raise ReceiverReached()
        with mock.patch.object(builder.uuid, "uuid4", return_value=SimpleNamespace(
                hex=remote.name.removeprefix("klburn-custom-"))), \
                mock.patch.object(builder.subprocess, "run", side_effect=network_boundary):
            with self.assertRaises(ReceiverReached):
                builder.build_ssh(SimpleNamespace(ssh="builder@example.invalid"), self.source, self.workspace)
        log = (self.workspace / "ssh-session.log").read_text()
        self.assertEqual(observed["entry_mode"], 0o755)
        self.assertEqual(observed["ordinary_mode"], 0o644)
        self.assertEqual(observed["receiver_returncode"], 0, log)
        self.assertIn("POSIX_RECEIVER_AND_MODE_GUARD_OK", log)
        self.assertEqual(self.git("config", "--local", "core.filemode"), "false")
        self.assertEqual(self.git("status", "--porcelain"), "")

    def local_build_command(self, environment):
        self.workspace.mkdir()
        (self.source / "vendor").mkdir()
        (self.source / "vendor/full-vendor.sha256").write_text("synthetic test input\n")
        (self.source / "test_out").mkdir()
        # Only test invocation construction; no ISO or environment preflight is mocked as PASS.
        with mock.patch.dict(os.environ, environment, clear=True), \
                mock.patch.object(builder, "preflight"), mock.patch.object(builder.os, "chdir"), \
                mock.patch("builtins.print"), \
                mock.patch.object(builder.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as invoke:
            builder.build_local(self.source, self.workspace)
        return invoke.call_args.args[0]

    def test_existing_proxy_names_preserved_without_values_in_command(self):
        proxy = "http://fixture:example@proxy.example.invalid:3128"
        command = self.local_build_command({"https_proxy": proxy, "NO_PROXY": "localhost",
                                            "UNRELATED_SECRET": "synthetic", "HTTP_PROXY": ""})
        self.assertIn("--preserve-env=https_proxy,NO_PROXY", command)
        self.assertNotIn(proxy, repr(command))
        self.assertNotIn("UNRELATED_SECRET", repr(command))
        self.assertNotIn("-E", command)
        self.assertEqual(command[-2:], ["./build/release.sh", "--mutate"])

    def test_no_proxy_does_not_preserve_extra_environment(self):
        command = self.local_build_command({"UNRELATED_SECRET": "synthetic"})
        self.assertEqual(command[:3], ["sudo", "-n", "env"])
        self.assertFalse(any(arg.startswith("--preserve-env") for arg in command))


if __name__ == "__main__":
    result = unittest.TextTestRunner().run(unittest.defaultTestLoader.loadTestsFromTestCase(CustomizeTests))
    failed = len(result.failures) + len(result.errors)
    print("通过 %d 项，失败 %d 项" % (result.testsRun - failed - len(result.skipped), failed))
    sys.exit(not result.wasSuccessful())
