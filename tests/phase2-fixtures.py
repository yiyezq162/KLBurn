#!/usr/bin/env python3
"""Generate synthetic handoff runs through the shipping lifecycle and renderers."""

import csv
import json
import os
from pathlib import Path
import subprocess
import sys
import uuid
import shutil

ROOT = Path(__file__).resolve().parents[1] / "rootfs/opt/klburn"
sys.path.insert(0, str(ROOT / "lib"))
import run_state as state
from inventory import psu_records
from telemetry import Hardware


def command(run, name, *args):
    subprocess.run(
        [sys.executable, str(ROOT / "lib/run_state.py"), name, str(run), *args],
        check=True,
    )


def rows(file, header, data):
    with file.open("w", newline="") as out:
        w = csv.writer(out)
        w.writerow(header.split(","))
        w.writerows(data)


def generate(dest):
    dest.mkdir(parents=True, exist_ok=True)
    state.LIVE = dest / ".runtime"
    os.environ["KLBURN_RUNTIME_DIR"] = str(state.LIVE)
    cases = [
        ("full_pass", "full", "full"),
        ("gpu_gsp_fail", "gpu", "full"),
        ("info_ro", "info", "full"),
        ("mem_pass", "mem", "mem"),
        ("undated_rtc", "full", "full"),
    ]
    for key, scope, edition in cases:
        run = dest / ("run_" + key)
        raw = run / "raw"
        raw.mkdir(parents=True)
        uid = str(uuid.uuid5(uuid.NAMESPACE_DNS, "klburn.fixture." + key))
        invalid = key == "undated_rtc"
        internal = key == "gpu_gsp_fail"
        build = "cf29ba2a-08ef-4a56-9fb4-c555886ac059" if internal else ""
        state.init(
            run,
            uid,
            edition,
            scope,
            "invalid" if invalid else "synced",
            build,
            os.getpid(),
        )
        if internal:
            m = state.read(run / "run_manifest.json")
            state.atomic(
                state.status_path(run, m),
                dict(
                    stage=2,
                    ack_seq=m["last_seq"],
                    share_url="https://portal.example.invalid/s/" + "x" * 48,
                ),
            )
            state.update(run)
        tag = "undated_" + uid if invalid else run.name
        meta = dict(
            klburn_version="2.0.0-fixture",
            klburn_edition=edition,
            scope=scope,
            machine_tag=tag,
            run_stamp="undated_" + uid if invalid else "20261207_123000",
            start_time="" if invalid else "2026-12-07 12:30:00",
            serial="DEMO-" + key,
            elapsed_secs=150,
            planned_secs=150,
            clock_suspect=int(invalid),
            company_name="KLBurn",
            report_title="检测报告",
            platform_build_id=build,
        )
        state.atomic(run / "meta.json", meta)
        command(
            run,
            "meta",
            "https://github.com/yiyezq162/KLBurn",
            "由 {display_name} 构建",
            "由 演示实验室 构建" if internal else "",
            "Built by 演示实验室" if internal else "",
        )
        raw.joinpath("dmidecode-system.txt").write_text(
            "System Information\n\tManufacturer: Example\n\tProduct Name: Demo Server\n"
        )
        raw.joinpath("dmidecode-memory.txt").write_text(
            "Handle 0x1000, DMI type 17, 92 bytes\nMemory Device\n\tSize: 32 GB\n\tLocator: CPU0_DIMM_A1\n\tType: DDR5\n\tSerial Number: DEMO0001\n"
        )
        raw.joinpath("meminfo.txt").write_text("MemTotal:       33554432 kB\n")
        raw.joinpath("lscpu.txt").write_text(
            "Model name: AMD EPYC 9654\nSocket(s): 2\n"
        )
        run.joinpath("klburn.log").write_text("KLBurn synthetic contract fixture\n")
        run.joinpath("results.jsonl").touch()

        def result(code, title, status, ref="", bdf=""):
            command(
                run,
                "result",
                code,
                title,
                status,
                title,
                ref,
                "",
                "2026-12-07 12:30:00" if not invalid else "",
                bdf,
            )

        if edition == "mem":
            result(
                "check_dimm_serial",
                "内存序列号核对",
                "PASS",
                "raw/dmidecode-memory.txt",
            )
        else:
            result("collect_system", "硬件清单采集", "PASS", "raw/dmidecode-system.txt")
        if scope != "info":
            state.update(run, "burn")
        if scope in ("full", "gpu"):
            bdf = "0000:41:00.0"
            raw.joinpath("gpu-lspci.txt").write_text(
                bdf + " VGA compatible controller: NVIDIA GeForce RTX 4090\n"
            )
            rows(
                run / "gpu_metrics.csv",
                "time,index,name,temp_c,power_w,clock_sm_mhz,util_pct,mem_used_mb,fan_pct,temp_tlimit_c,pci_bus_id",
                [("12:31:00", 0, "RTX 4090", 70, 302, 2250, 98, 12000, 55, 17, bdf)],
            )
            result(
                "stress_gpu",
                "显卡压力测试",
                "PASS" if not internal else "SKIP",
                "raw/dmesg-errors.txt",
                bdf,
            )
            if internal:
                raw.joinpath("gpu-delta.txt").write_text(bdf + "|FAIL|gsp,init\n")
                raw.joinpath("dmesg-delta.txt").write_text(
                    f"NVRM: GPU {bdf}: GSP failed to wait for GFW boot complete\nNVRM: GPU {bdf}: RmInitAdapter failed!\n"
                )
                result(
                    "verify_gpu_adapter",
                    "显卡运行状态",
                    "FAIL",
                    "raw/gpu-delta.txt",
                    bdf,
                )
            raw.joinpath("dmesg-errors.txt").write_text(
                f"NVRM: GPU {bdf} GSP boot and adapter initialization failed\n"
                if internal
                else ""
            )
        if scope in ("full", "mem"):
            result(
                "stress_mem", "内存压力测试", "PASS", "raw/stress/mem-stressapptest.log"
            )
            (raw / "stress").mkdir()
            (raw / "stress/mem-stressapptest.log").write_text(
                "Stats: Memory Copy: 1048576M at 32000MB/s\nStatus: PASS\n"
            )
            run.joinpath("metrics.jsonl").write_text(
                '{"group":"mem","key":"占识别容量","value":"95%"}\n{"group":"mem","key":"序列号重复组数","value":"0"}\n'
            )
        if scope == "full":
            rows(
                run / "sys_metrics.csv",
                "time,phase,cpu_pkg_temps,cpu_freq_mhz,cpu_power_w,ecc_ce,ecc_ue",
                [
                    (
                        f"12:30:{i * 5:02d}",
                        "burn",
                        f"{62 + i};{65 + i}",
                        3210,
                        370,
                        0,
                        0,
                    )
                    for i in range(6)
                ],
            )
            raw.joinpath("ipmi-sensors.txt").write_text(
                "PS1 Pout | 270 | Watts | ok\nPS2 Pout | 260 | Watts | ok\nFAN1 | 7800 | RPM | ok\n"
            )
        if scope in ("full", "info"):
            raw.joinpath("ipmi-fru.txt").write_text(
                "FRU Device Description : PSU1_FRU (ID 2)\n Product Manufacturer : Example\n Product Name : Example 1300W\n Product Serial : PS-DEMO-1\n"
            )
            raw.joinpath("dmidecode-psu.txt").write_text(
                "System Power Supply\n\tLocation: PS1\n\tName: Not Specified\n"
            )
            state.atomic(
                raw / "inventory.json",
                dict(
                    psu=psu_records(raw),
                    cpu_power_limits=[
                        dict(
                            socket=i,
                            watts=360,
                            tdp_w=360,
                            source="constraint_0_max_power_uw",
                        )
                        for i in range(2)
                    ],
                ),
            )
            state.atomic(
                raw / "smart-pre/sda.norm.json",
                dict(
                    model="Demo SSD",
                    firmware="1.4",
                    temperature_c=37,
                    capacity_bytes=1920000000000,
                    smart_passed=True,
                ),
            )
        hw = Hardware(state.LIVE / "synthetic-sysfs")
        snap = state.snapshot(run, 8)
        if scope == "full":
            for total in (440, 480, 512):
                hw.power.append(total)
        hw.enrich(snap, raw)
        if key in ("full_pass", "gpu_gsp_fail"):
            state.atomic(
                dest
                / (
                    "telemetry_burn.json"
                    if key == "full_pass"
                    else "telemetry_gpu_fail.json"
                ),
                snap,
            )
        if scope != "info":
            state.update(run, "verify")
        state.update(run, "report")
        app = "generate_mem_report.py" if edition == "mem" else "generate_report.py"
        subprocess.run(
            [
                sys.executable,
                str(ROOT / "report" / app),
                "--run-dir",
                str(run),
                "--out",
                str(run / (tag + ".html")),
            ],
            check=True,
        )
        if shutil.which("weasyprint"):
            subprocess.run(
                ["weasyprint", str(run / (tag + ".html")), str(run / (tag + ".pdf"))],
                check=True,
            )
        verdict = "INFO" if scope == "info" else "FAIL" if internal else "PASS"
        state.atomic(
            run / "customer_report.json",
            dict(
                schema_version=2,
                edition=edition,
                scope=scope,
                verdict=verdict,
                hardware=[dict(kind="gpu", model="RTX 4090", count=1)]
                if internal
                else [
                    dict(kind="memory", model="DDR5", count=1, capacity_bytes=32 << 30)
                ],
                checks=[]
                if scope == "info"
                else [dict(component="gpu" if internal else "memory", status=verdict)],
            ),
        )
        state.update(run, state="complete")
        if invalid:
            # The fixture directory is a stable handoff alias for the on-media tag.
            m = state.read(run / "run_manifest.json")
            m["customer_deliverables"].update(html=tag + ".html", pdf=tag + ".pdf")
            state.atomic(run / "run_manifest.json", m)


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
