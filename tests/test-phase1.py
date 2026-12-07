#!/usr/bin/env python3
"""USB run lifecycle, hardware evidence and resumable v2 archive regressions."""

import io
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / "rootfs/opt/klburn/lib"
sys.path.insert(0, str(LIB))
import gpu_events
import inventory
import platform_upload as transport
import run_state as state


class PhaseOneTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.run = root / "run"
        self.raw = self.run / "raw"
        self.raw.mkdir(parents=True)
        self.uid, self.build = str(uuid.uuid4()), str(uuid.uuid4())
        self.cfg = dict(build_id=self.build, url="https://unit.invalid")
        self.live = patch.object(state, "LIVE", root / ".live")
        self.live.start()
        self.addCleanup(self.live.stop)
        state.init(
            self.run, self.uid, "full", "gpu", "invalid", self.build, os.getpid()
        )

    def test_unplug_heartbeat_and_invalid_clock(self):
        state.update(self.run, "burn")
        with (self.run / "events.jsonl").open("ab") as f:
            f.write(b'{"seq":')
        manifest = state.read(self.run / "run_manifest.json")
        manifest["boot_id"] = "previous-boot"
        state.atomic(self.run / "run_manifest.json", manifest)
        new = self.run.parent / "new"
        new.mkdir()
        state.init(new, str(uuid.uuid4()), "mem", "mem", "rtc", "", os.getpid())
        resumed = state.read(self.run / "run_manifest.json")
        self.assertEqual((resumed["state"], resumed["phase"]), ("interrupted", "burn"))
        self.assertIsNone(resumed["started_at_utc"])
        self.assertEqual(
            [r["seq"] for r in state.last_rows(self.run / "events.jsonl")], [1, 2, 3]
        )

    def test_frozen_archive_resume_and_verified_receipt(self):
        (self.raw / "evidence").write_bytes(os.urandom(8192))
        state.update(self.run, state="complete")
        manifest = state.read(self.run / "run_manifest.json")
        transport.sync_run(None, self.cfg, self.run, manifest, freeze_only=True)
        queue = state.status_path(self.run, manifest).parent

        class Portal:
            ack = 0
            received = bytearray()
            conflict = True
            interrupt = True
            bad = True

            def call(server, method, path, body=None, raw=None):
                if path.endswith("/init"):
                    return dict(
                        client_run_id=self.uid,
                        ack_seq=server.ack,
                        share_url=self.cfg["url"] + "/s/" + "x" * 48,
                    )
                if path.endswith("/events"):
                    self.assertEqual(body["seq"], server.ack + 1)
                    server.ack = body["seq"]
                    return {"ack_seq": server.ack}
                if path.endswith("/archive"):
                    return dict(received=len(server.received), chunkMax=1024, artifact_id=self.uid)
                if method == "PUT":
                    self.assertEqual(int(path.split("=")[1]), len(server.received))
                    if server.received and server.interrupt:
                        server.interrupt = False
                        raise transport.UploadError("offline")
                    if server.conflict and not server.interrupt:
                        server.conflict = False
                        server.received.extend(raw[:100])
                        raise transport.OffsetConflict(dict(received=len(server.received), artifact_id=self.uid))
                    server.received.extend(raw)
                    return {"received": len(server.received)}
                if path.endswith("/receipt"):
                    return dict(
                        status="DONE",
                        artifact_id=self.build,
                        client_run_id=self.uid,
                        bytes=len(server.received),
                        sha256="wrong"
                        if server.bad
                        else hashlib.sha256(server.received).hexdigest(),
                    )
                return {}

        portal = Portal()
        self.run.rename(self.run.parent / "moved")

        def send():
            return transport.sync_run(
                portal, self.cfg, self.run, manifest, queued=queue
            )

        with self.assertRaisesRegex(transport.UploadError, "offline"):
            send()
        self.assertEqual(len(portal.received), 1024)
        with self.assertRaisesRegex(transport.UploadError, "mismatch"):
            send()
        self.assertTrue((queue / "archive.tar.gz").is_file())
        portal.bad = False
        self.assertEqual(send(), len(portal.received))
        self.assertFalse((queue / "archive.tar.gz").exists())
        self.assertEqual(state.read(queue / "status.json")["receipt"]["artifact_id"], self.build)
        self.assertEqual(
            state.read(queue / "status.json")["receipt"]["client_run_id"], self.uid
        )

    def test_amd_thermal_headroom(self):
        sysfs = self.raw / "sys"
        def put(name, data):
            path = sysfs / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(str(data))

        for cpu, package in ((0, 4), (1, 4), (2, 7)):
            put(f"devices/system/cpu/cpu{cpu}/topology/physical_package_id", package)
        for i, (driver, cpus) in enumerate((("zenpower", "2"), ("k10temp", "0-1"), ("k10temp", "0-2"))):
            hw = f"class/hwmon/hwmon{i}"
            put(hw + "/name", driver)
            put(hw + "/device/local_cpulist", cpus)
            put(hw + "/temp1_label", "Tctl")
            put(hw + "/temp1_input", 80000)
            put(hw + "/temp2_label", "Tdie")
            put(hw + "/temp2_input", 60000)
        put("class/hwmon/hwmon1/temp1_crit", 95000)
        put("class/hwmon/hwmon0/temp2_crit", 58000)
        put("class/hwmon/hwmon2/temp1_crit", 1000)
        hardware = state.Hardware(sysfs)
        def readings():
            return {r["socket"]: (r["temp_c"], r["headroom_c"]) for r in hardware.sockets()}
        self.assertEqual(readings(), {4: (60, 15), 7: (60, -2)})
        (sysfs / "class/hwmon/hwmon0/temp2_crit").unlink()
        self.assertEqual(readings()[7], (60, None))

    def test_mixed_gpu(self):
        a, b = "0000:41:00.0", "0000:42:00.0"
        (self.raw / "gpu-index-bdf.txt").write_text("0, 00000000:42:00.0\n")
        (self.raw / "gpu-pci-bdfs.txt").write_text(a + "\n" + b + "\n")
        (self.raw / "gpu-modprobe-error.txt").write_text(
            f"NVRM: The NVIDIA GPU {a}\nNVRM: installed in this system is not supported by this driver\n"
        )
        result = list(
            gpu_events.classify(
                [
                    f"NVRM: GPU {a}: RmInitAdapter failed",
                    "NVRM: GPU0: GSP failed to wait for GFW boot complete",
                    "NVRM: RmInitAdapter failed",
                ],
                self.raw,
            )
        )
        self.assertCountEqual(
            result, [(a, "SKIP", "init"), (b, "FAIL", "gsp"), ("", "WARN", "init")]
        )

    def test_bmc_and_bert(self):
        sensors = self.raw / "bmc"
        sensors.write_text(
            "\n".join(
                f"{tag}|{v}|degrees C|{st}|na|na|na|na|110|na"
                for tag, v, st in [
                    ("empty", -60, "nr"),
                    ("empty2", 144, "ns"),
                    ("na", 150, "na"),
                    ("off", 150, "of"),
                    ("real", 77, "nr"),
                ]
            )
        )
        val = subprocess.check_output(
            [
                "bash",
                "-c",
                'source "$1/verify.sh"; ipmi_sensor_scan "$2"',
                "_",
                str(LIB),
                str(sensors),
            ],
            text=True,
        )
        self.assertEqual(len(val.splitlines()), 1)
        self.assertTrue(val.startswith("crit|real|"))
        (self.raw / "dmesg-pre.txt").touch()
        (self.raw / "dmesg-post.txt").write_text(
            "BERT: [Hardware Error]: Skipped 1 error records\nmce: [Hardware Error]: Machine Check Exception\n"
        )
        output = subprocess.check_output(
            [
                "bash",
                "-c",
                """
source "$1/core.sh"; source "$1/verify.sh"
RAW_DIR="$2"; MAIN_LOG=/dev/null
capture() { :; }; info() { :; }; result_add() { printf '%s %s\\n' "$1" "$3"; }
verify_dmesg""",
                "_",
                str(LIB),
                str(self.raw),
            ],
            text=True,
        )
        self.assertIn("verify_bert_delta WARN", output)
        self.assertIn("verify_dmesg FAIL", output)
        self.assertNotIn("BERT", (self.raw / "dmesg-errors.txt").read_text())

    def test_h2_live_frame_network_indicator(self):
        path = self.raw / "telemetry.json"
        for enabled in (False, True):
            with self.subTest(enabled=enabled):
                path.write_text(json.dumps({
                    "v": 2, "scope": "full", "phase": "burn",
                    "upload": {"enabled": enabled, "online": True, "stage": 2, "queued": 17},
                }))
                frame = subprocess.check_output([
                    "bash", "-c", 'source "$1/core.sh"; source "$1/ui.sh"; '
                    'KLBURN_LANG=en; KLB_TUI_ASCII=1; UI_ASCII=1; '
                    'dash_telemetry_panel 120 "$2" QUICK 10 600',
                    "_", str(LIB), str(path),
                ], text=True)
                self.assertEqual("* ONLINE" in frame.splitlines()[0], enabled)
                self.assertNotRegex(frame.lower(), r"upload|stage 2|queued")

    def test_customer_json_keeps_only_public_device_fields(self):
        sys.path.insert(0, str(LIB.parent / "report"))
        from customer_export import build_customer_payload
        report = build_customer_payload("full", "full", "PASS", [
            {"kind": "disk", "model": "Example SSD", "count": 2, "power_on_hours": 99}
        ], [])
        self.assertEqual(report["hardware"], [{"kind": "disk", "model": "Example SSD", "count": 2}])

    def test_http_conflict_only_realigns_archive_put(self):
        client = transport.Portal(dict(url="https://unit.invalid", token="fixture"), "test",
                                  state.time.monotonic() + 10)
        for method, path in (("PUT", "/archive?offset=5"), ("POST", "/events")):
            error = transport.urllib.error.HTTPError("https://unit.invalid", 409, "Offset", {},
                io.BytesIO(json.dumps({"code": "CHUNK_REJECTED", "received": 2,
                                       "artifact_id": self.uid}).encode()))
            with patch.object(transport.urllib.request, "urlopen", side_effect=error):
                with self.assertRaises(transport.UploadError) as caught:
                    client.call(method, path, raw=b"chunk")
                self.assertEqual(isinstance(caught.exception, transport.OffsetConflict), method == "PUT")

    def test_console_single_component_completion(self):
        factory = (LIB.parent / "factory-test.sh").read_text()
        summary = factory[factory.index('OVERALL="PASS"'):factory.index("# 大字之后")]
        shell = """
KLB_SCOPE=$1; RUN_DIR=$2; lang=$3; C_YEL=; C_RST=
panel_width(){ echo 80; }; brand_bar(){ echo "$2"; }; scope_has_stress(){ return 0; }
verdict_banner(){ echo "$1"; }; ui_is_cjk(){ [[ "$lang" == zh ]]; }; warn(){ :; }
""" + summary
        path = self.raw / "results.jsonl"
        for scope in ("cpu", "mem", "gpu", "disk"):
            for status, expected in ((None, "INCOMPLETE"), ("SKIP", "INCOMPLETE"),
                                     ("WARN", "PASS"), ("PASS", "PASS"), ("FAIL", "FAIL")):
                rows = [{"id": "inventory", "status": "PASS"}]
                if status:
                    rows.append({"id": "stress_" + scope, "status": status})
                path.write_text("".join(json.dumps(row) + "\n" for row in rows))
                actual = subprocess.check_output(["bash", "-c", shell, "_", scope, str(self.raw), "zh"], text=True)
                self.assertIn(expected, actual.splitlines())
                if expected == "INCOMPLETE":
                    self.assertIn("未完成", actual)
                    self.assertNotIn("PASS", actual)
        path.write_text('{"id":"gpu_detect","status":"FAIL"}\n{"id":"stress_gpu","status":"SKIP"}\n')
        actual = subprocess.check_output(["bash", "-c", shell, "_", "gpu", str(self.raw), "en"], text=True)
        self.assertEqual(actual.splitlines()[-1], "FAIL")

    def test_inventory_has_no_active_network_or_gpu(self):
        # Exercise the actual collector dispatch without accessing host hardware.
        trace = subprocess.check_output(["bash", "-c", """
source "$1/core.sh"; source "$1/collect.sh"; source "$1/gpu.sh"
KLB_SCOPE=info; RAW_DIR="$2"
for fn in section collect_system check_memory_capacity collect_sensors collect_smart collect_nic check_nic_speed collect_ipmi get_serial collect_raid collect_counters capture capture_json result_add lsscsi info python3; do
    eval "$fn() { :; }"
done
for fn in collect_fwts verify_dmesg_boot check_psu net_dhcp check_nic_selftest net_link_up_all lldp_start net_test start_live_upload modprobe nvidia-smi disk_selftest_start; do
    eval "$fn() { echo $fn; }"
done
lspci() { echo '0000:41:00.0 VGA compatible controller: NVIDIA'; }
INCLUDE_NVIDIA=1
collect_all
test "$GPU_PRESENT" -eq 1
""", "_", str(LIB), str(self.raw)], text=True)
        self.assertEqual(trace, "")

    def test_network_probes_finish_before_upload_lease(self):
        script = """
source "$1/core.sh"; source "$1/network.sh"
RAW_DIR="$2"; PLATFORM_UPLOAD_CONF="$2/conf"; touch "$PLATFORM_UPLOAD_CONF"
net_phys_ifaces() { printf 'demo0\n' ; printf 'demo1\n'; }
cat() { case "$1" in /sys/class/net/*/carrier) echo 1;; *) command cat "$@";; esac; }
net_dhcp() { echo "acquire $1" >> "$RAW_DIR/lease"; }
net_release() { echo "release $1" >> "$RAW_DIR/lease"; }
ip() { :; }; net_parse_addr() { echo 192.0.2.1; }; net_parse_gateway() { echo 192.0.2.2; }
capture() { :; }; net_parse_ping() { echo '1 1 1'; }
info() { :; }; result_add() { :; }
net_test
test "$PLATFORM_LEASE_IFACE" = demo0 && command cat "$RAW_DIR/lease"
"""
        trace = subprocess.check_output(["bash", "-c", script, "_", str(LIB), str(self.raw)], text=True)
        self.assertEqual(trace.splitlines(), ["acquire demo0", "release demo0",
                         "acquire demo1", "release demo1", "acquire demo0"])

    def test_worker_releases_retained_lease_after_stop(self):
        script = """
source "$1/core.sh"
net_release() { printf '%s' "$1"; ! kill -0 "$worker" 2>/dev/null; }
sleep 30 & worker=$!
LIVE_UPLOAD_PID=$worker
PLATFORM_LEASE_IFACE=eth7
run_stop_workers
run_stop_workers
test -z "$PLATFORM_LEASE_IFACE"
"""
        self.assertEqual(subprocess.check_output(["bash", "-c", script, "_", str(LIB)], text=True), "eth7")

    def test_upload_online_expires_independently_of_ack(self):
        m = state.read(self.run / "run_manifest.json")
        state.atomic(state.status_path(self.run, m), {"stage": 2, "ack_seq": 7})
        marker = state.LIVE / (self.uid + ".online")
        self.assertFalse(state.upload_status(self.run, m)["online"])
        state.atomic(marker, state.time.monotonic())
        self.assertTrue(state.upload_status(self.run, m)["online"])
        state.atomic(marker, state.time.monotonic() - 31)
        self.assertFalse(state.upload_status(self.run, m)["online"])

    def test_free_form_customer_models(self):
        sys.path.insert(0, str(LIB.parent / "report"))
        from customer_export import sanitize_public_model
        for text in ("SSD Data Units Written", "SSD 累计读取量", "SSD TBW", "SSD ｓｍａｒｔｃｔｌ"):
            self.assertIsNone(sanitize_public_model(text))
        self.assertEqual(sanitize_public_model("NVMe Example 960"), "NVMe Example 960")

    def test_selftest_requires_disk_scope_and_confirmation(self):
        for scope, confirmed, started in (("info", 1, False), ("full", 1, False),
                                          ("disk", 0, False), ("disk", 1, True)):
            subprocess.run(["bash", "-c", """
source "$1/collect.sh"
RAW_DIR="$2"; KLB_SCOPE="$3"; DISK_CONFIRMED="$4"
info() { :; }; have() { return 0; }
timeout() { echo simulated >> "$RAW_DIR/calls"; }
DISK_CAND=(/dev/demo); SMART_TARGETS=('demo|/dev/demo|')
disk_selftest_start
""", "_", str(LIB), str(self.raw), scope, str(confirmed)], check=True)
            calls = self.raw / "calls"
            self.assertEqual(calls.exists(), started, (scope, confirmed))
            calls.unlink(missing_ok=True)

    def test_exact_psn(self):
        subprocess.run([
            "bash", "-c",
            'source "$1/core.sh"; _serial_is_bogus "/PSN/" && ! _serial_is_bogus "PSN" && ! _serial_is_bogus "X-PSN-1"',
            "_", str(LIB)
        ], check=True)

    def test_passive_inventory(self):
        (self.raw / "dmidecode-psu.txt").write_text(
            "System Power Supply\n Location: PSU1\n Name: Unknown\n Manufacturer: Preserve\n"
        )
        (self.raw / "ipmi-fru.txt").write_text(
            "FRU Device Description : PSU1_FRU (ID 2)\n Product Serial : PS-1\n Product Name : Power 800\n Product Manufacturer: Other\nFRU Device Description : Builtin FRU Device (ID 0)\n Product Serial : SYSTEM-1\n"
        )
        (psu,) = inventory.psu_records(self.raw)
        self.assertEqual(
            (psu["model"], psu["manufacturer"], psu["serial"]),
            ("Power 800", "Preserve", "PS-1"),
        )
        serial = subprocess.check_output(
            [
                "bash",
                "-c",
                'source "$1/core.sh"; source "$1/conformance.sh"; RAW_DIR="$2"; dmidecode() { echo /psn/; }; get_serial',
                "_",
                str(LIB),
                str(self.raw),
            ],
            text=True,
        )
        self.assertEqual(serial.rstrip("\n"), "SYSTEM-1")
        (self.raw / "ipmi-sdr.txt").write_text(
            "CPU1 Temp | 01h | ok | 3.1 | 48 degrees C\nCPU2 Temp | 02h | nr | 3.2 | -60 degrees C\nCPU3 Temp | 03h | ns | 3.3 | 80 degrees C\n"
        )
        self.assertEqual(
            [r["temp_c"] for r in inventory.fallback_temps(self.raw)], [48]
        )
        zone = self.raw / "powercap/intel-rapl:0"
        zone.mkdir(parents=True)
        (zone / "name").write_text("package-0")
        (zone / "constraint_0_max_power_uw").write_text("240000000")
        self.assertEqual(inventory.power_limits(self.raw, zone.parent)[0]["watts"], 240)
        deep = self.raw / "deep"
        deep.mkdir()
        (deep / "msr-pkg-power-limit.txt").write_text("8780")
        self.assertEqual(inventory.power_limits(self.raw, deep), [])
        (deep / "msr-power-unit.txt").write_text("3")
        self.assertEqual(inventory.power_limits(self.raw, deep)[0]["watts"], 240)


if __name__ == "__main__":
    result = unittest.TextTestRunner().run(
        unittest.defaultTestLoader.loadTestsFromTestCase(PhaseOneTests)
    )
    failed = len(result.errors) + len(result.failures)
    print("通过 %d 项，失败 %d 项" % (result.testsRun - failed, failed))
    sys.exit(not result.wasSuccessful())
