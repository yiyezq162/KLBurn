"""Durable run lifecycle on USB; telemetry snapshots stay on tmpfs."""

import csv
import fcntl
import json
import os
import re
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from telemetry import Hardware, KernelEvents, portal_online
from inventory import fallback_temps, SLOT
from gpu_events import BDF

LIVE = Path(os.environ.get("KLBURN_RUNTIME_DIR", "/run/klburn"))


def read(path, default=None):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def atomic(path, value, durable=True):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as stream:
        try:
            json.dump(value, stream, ensure_ascii=False, separators=(",", ":"))
            stream.write("\n")
            stream.flush()
            if durable:
                os.fsync(stream.fileno())
            os.replace(stream.name, path)
            if durable:
                fd = os.open(path.parent, os.O_RDONLY)
                try:
                    os.fsync(fd)
                finally:
                    os.close(fd)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def mono():
    return time.monotonic_ns() // 1000000


def tail(path, limit=65536):
    try:
        with path.open("rb") as stream:
            start = max(0, stream.seek(0, 2) - limit)
            stream.seek(start)
            if start:
                stream.readline()
            return stream.read().decode(errors="replace").splitlines(keepends=True)
    except FileNotFoundError:
        return []


def last_rows(path):
    return [json.loads(line) for line in tail(path) if line.endswith("\n")]


def append(path, obj):
    with path.open("a+b") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        # Locate the last committed line without assuming a maximum JSON size.
        end = stream.seek(0, 2)
        cursor = end
        buf = b""
        while cursor and buf.count(b"\n") < 2:
            size = min(cursor, 8192)
            cursor -= size
            stream.seek(cursor)
            buf = stream.read(size) + buf
        committed, _, partial = buf.rpartition(b"\n")
        if partial:
            stream.truncate(end - len(partial))
        last = committed.rsplit(b"\n", 1)[-1]
        obj["seq"] = json.loads(last)["seq"] + 1 if last else 1
        stream.write(
            (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode()
        )
        stream.flush()
        os.fsync(stream.fileno())
    return obj["seq"]


def status_path(run, m):
    return (
        run.parent
        / ".klburn-outbox"
        / m["platform_build_id"]
        / m["client_run_id"]
        / "status.json"
    )


def update(run, phase=None, state=None):
    path = run / "run_manifest.json"
    m = read(path)
    if m["state"] != "running":
        return
    now = mono()
    if state != "interrupted":
        m["elapsed_ms"] = now - m["start_mono_ms"]
    m["phase"] = phase or m["phase"]
    m["state"] = state or m["state"]
    event = {k: m[k] for k in ("phase", "state", "elapsed_ms")}
    # Event payloads are durable before the manifest advances. A restart can
    # replay the same sequenced evidence without consulting the dead process.
    result_path = run / "results.jsonl"
    if result_path.exists():
        with result_path.open("rb") as results:
            results.seek(m.get("result_offset", 0))
            batch = []
            for line in results:
                if not line.endswith(b"\n"):
                    break
                r = json.loads(line)
                batch.append(
                    {k: r[k] for k in ("seq", "id", "status", "bdf", "ref") if k in r}
                )
                m["result_offset"] = results.tell()
            if batch:
                event["results"] = batch
    if state != "interrupted":
        event["mono_ms"] = now
    m["last_seq"] = append(run / "events.jsonl", event)
    if m["platform_build_id"]:
        m["share_url"] = (read(status_path(run, m), {}) or {}).get("share_url")
    m["customer_deliverables"] = {
        "html": run.name + ".html",
        "pdf": run.name + ".pdf",
        "json": "customer_report.json",
    }
    inventory = read(run / "raw/inventory.json", {})
    if inventory:
        m["inventory"] = inventory
    if state:
        m["artifacts"] = sorted(f.name for f in run.iterdir() if f.is_file())
    atomic(path, m)


def lock_run(run):
    LIVE.mkdir(exist_ok=True, parents=True)
    # All lifecycle mutations including the sampler are serialized on tmpfs.
    lock = (LIVE / "manifest.lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    return lock


def init(run, uid, edition, scope, quality, build, owner):
    with lock_run(run):
        boot_id = Path("/proc/sys/kernel/random/boot_id")
        boot = boot_id.read_text().strip() if boot_id.exists() else "local"
        for prior in run.parent.glob("*/run_manifest.json"):
            if prior.parent == run or prior.is_symlink() or prior.parent.is_symlink():
                continue
            try:
                m = read(prior)
                if m.get("state") == "running" and (
                    m.get("boot_id") != boot
                    or not Path("/proc", str(m["owner_pid"])).exists()
                ):
                    update(prior.parent, state="interrupted")
            except (KeyError, ValueError, OSError) as err:
                print(f"run recovery: {prior.parent.name}: {err}", file=sys.stderr)
        m = dict(
            v=2,
            client_run_id=uid,
            edition=edition,
            scope=scope,
            clock_quality=quality,
            started_at_utc=None
            if quality == "invalid"
            else datetime.now(timezone.utc).isoformat(),
            start_mono_ms=mono(),
            owner_pid=int(owner),
            boot_id=boot,
            platform_build_id=build,
            state="running",
            phase="inventory",
            elapsed_ms=0,
            last_seq=0,
            artifacts=[],
            share_url=None,
        )
        atomic(run / "run_manifest.json", m)
        update(run)


def number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def csv_tail(path):
    lines = tail(path)
    if not lines:
        return []
    with path.open() as f:
        keys = next(csv.reader([f.readline()]))
    return [
        dict(zip(keys, row))
        for row in csv.reader(lines)
        if len(row) == len(keys) and row != keys
    ]


def upload_status(run, m):
    upload = dict(enabled=bool(m["platform_build_id"]), online=False, stage=0, ack_seq=0, queued=0)
    if upload["enabled"]:
        last = read(LIVE / (m["client_run_id"] + ".online"))
        upload["online"] = portal_online(last)
        path = status_path(run, m)
        saved = read(path, {})
        upload.update(
            {k: saved[k] for k in ("stage", "ack_seq", "receipt") if k in saved}
        )
        upload["queued"] = int(not saved.get("receipt"))
        upload["queued"] += sum(
            1
            for p in path.parent.parent.glob("*/status.json")
            if p != path and not read(p, {}).get("receipt")
        )
    return upload


def snapshot(run, seq):
    m = read(run / "run_manifest.json")
    scope = m["scope"]
    now = mono()
    data = dict(
        v=2,
        client_run_id=m["client_run_id"],
        seq=seq,
        mono_ms=now,
        phase=m["phase"],
        state=m["state"],
        scope=scope,
        edition=m["edition"],
        cpu=[],
        gpu=[],
        mem=None,
        psu=[],
        power_w=[],
        fan_rpm=[],
        smart=[],
        aer=None,
        sel=None,
        bert=None,
        events=[],
    )
    results = last_rows(run / "results.jsonl")
    milestones = {
        "verify_smart": "硬盘健康复查",
        "verify_ecc": "内存 ECC 复查",
        "stress_mem": "内存压力测试",
        "stress_cpu": "处理器压力测试",
        "stress_gpu": "显卡压力测试",
        "verify_bmc_sensors": "温度及风扇复查",
        "check_dimm_serial": "内存序列号核对",
        "collect_system": "硬件清单采集",
        "verify_dmesg": "硬件事件复查",
    }
    data["events"] = [
        {
            "seq": r["seq"],
            "mono_ms": r["mono_ms"],
            "code": r["id"],
            "name": milestones[r["id"]],
            "status": r["status"],
        }
        for r in results
        if r["id"] in milestones
    ][-8:]
    data["upload"] = upload_status(run, m)
    raw = run / "raw"
    live_sensor = LIVE / (m["client_run_id"] + ".sensors")
    sensor = next(
        (
            p
            for p in (
                raw / "ipmi-sensors-post.txt",
                live_sensor,
                raw / "ipmi-sensors.txt",
            )
            if p.is_file()
        ),
        raw / "ipmi-sensors.txt",
    )
    inventory = read(raw / "inventory.json", {})
    data["cpu_power_limits"] = inventory.get("cpu_power_limits", [])
    data["cpu_temp_fallback"] = (
        fallback_temps(raw, live_sensor) if scope in ("full", "info", "cpu") else []
    )
    samples = csv_tail(run / "sys_metrics.csv")
    latest = samples[-1] if samples else {}
    if scope in ("full", "cpu", "info"):
        for i, temp in enumerate((latest.get("cpu_pkg_temps") or "").split(";")):
            if not temp:
                continue
            temps = [s.get("cpu_pkg_temps", "").split(";") for s in samples[-30:]]
            data["cpu"].append(
                dict(
                    socket=i,
                    temp_c=number(temp),
                    freq_mhz=None,
                    power_w=None,
                    headroom_c=None,
                    trend_c=[number(row[i]) for row in temps if len(row) > i],
                )
            )
        if len(data["cpu"]) == 1:
            data["cpu"][0].update(
                freq_mhz=number(latest.get("cpu_freq_mhz")),
                power_w=number(latest.get("cpu_power_w")),
            )
    if scope in ("full", "mem", "info"):
        text = "".join(tail(raw / "dmidecode-memory.txt", 1 << 20))
        topology = []
        for block in re.split(r"(?m)^Memory Device\s*$", text)[1:]:
            attrs = dict(re.findall(r"(?m)^\s+([^:\n]+): ([^\n]+)", block))
            if attrs.get("Size") not in (None, "No Module Installed"):
                topology.append(
                    {
                        "slot": attrs.get("Locator"),
                        "size": attrs["Size"],
                        "serial": attrs.get("Serial Number"),
                    }
                )
        metrics = {
            e["key"]: e["value"]
            for e in last_rows(run / "metrics.jsonl")
            if e.get("group") == "mem"
        }
        stress = "".join(tail(raw / "stress/mem-stressapptest.log"))
        copied = re.findall(
            r"Stats: (?:Completed:|Memory Copy:) ([\d.]+)M (?:in|at) ", stress
        )
        data["mem"] = dict(
            topology=topology,
            coverage_pct=number(metrics.get("占识别容量", "").rstrip("%")),
            verified_bytes=int(float(copied[-1]) * 1048576) if copied else None,
            edac_ce=number(latest.get("ecc_ce")),
            edac_ue=number(latest.get("ecc_ue")),
            serial_duplicates=number(metrics.get("序列号重复组数")),
        )
    if scope in ("full", "gpu", "info"):
        cards = {}
        for line in tail(raw / "gpu-lspci.txt"):
            parts = line.strip().split(None, 1)
            if len(parts) != 2:
                continue
            cards[parts[0].lower()] = dict(
                bdf=parts[0].lower(),
                model=parts[1],
                link=None,
                temp_c=None,
                power_w=None,
                clock_mhz=None,
                fan_pct=None,
                ecc=None,
                driver=None,
                gsp=None,
            )
        current = None
        for line in tail(raw / "gpu-smi-full.txt", 2 << 20):
            if line.startswith("GPU "):
                address = BDF.search(line)
                current = cards.get(address[1].lower()) if address else None
            elif current is not None and "GSP Firmware Version" in line:
                version = line.partition(":")[2].strip()
                current["gsp"] = version if version and version != "N/A" else None
        for row in csv_tail(run / "gpu_metrics.csv"):
            bdf = (
                row.get("pci_bus_id", "").lower().removeprefix("0000")
                if len(row.get("pci_bus_id", "")) == 16
                else row.get("pci_bus_id", "").lower()
            )
            if bdf not in cards:
                continue
            cards[bdf].update(
                model=row["name"],
                driver="ready",
                temp_c=number(row["temp_c"]),
                power_w=number(row["power_w"]),
                clock_mhz=number(row["clock_sm_mhz"]),
                fan_pct=number(row.get("fan_pct")),
                ecc={k: number(v) for k, v in row.items() if k.startswith("ecc_")},
            )
        for line in tail(raw / "dmesg-errors.txt"):
            for bdf, card in cards.items():
                if bdf in line and "GSP boot" in line:
                    card["gsp"] = "failed"
        for line in tail(raw / "gpu-delta.txt"):
            parts = line.strip().split("|")
            if len(parts) == 3 and parts[0] in cards and parts[1] == "FAIL":
                if "gsp" in parts[2]:
                    cards[parts[0]]["gsp"] = "failed"
                if "init" in parts[2] or "lost" in parts[2]:
                    cards[parts[0]]["driver"] = "failed"
        for line in tail(raw / "gpu-driver-mismatch-bdfs.txt"):
            if line.strip() in cards:
                cards[line.strip()]["driver"] = "unsupported"
        data["gpu"] = list(cards.values())
    if scope == "full":
        for line in tail(sensor):
            cols = [f.strip() for f in line.split("|")]
            if (
                len(cols) < 4
                or cols[3].lower() in ("ns", "na", "of")
                or number(cols[1]) is None
            ):
                continue
            if cols[2] == "RPM":
                data["fan_rpm"].append(dict(name=cols[0], rpm=number(cols[1])))
            if cols[2] == "Watts" and re.search(
                r"(?:PSU?|power supply).*?(?:out|pout)", cols[0], re.I
            ):
                data["psu"].append(dict(name=cols[0], watts=number(cols[1])))
        total = sum(p["watts"] for p in data["psu"])
        if data["psu"]:
            data["power_w"] = [total]
        for p in data["psu"]:
            p["share_pct"] = 100 * p["watts"] / total if total else None
        if sensor.exists():
            data["psu_sample_ns"] = sensor.stat().st_mtime_ns
        for k, stem in (
            ("aer", "verify_aer"),
            ("sel", "verify_sel"),
            ("bert", "verify_bert"),
        ):
            data[k] = [r["status"] for r in results if r["id"].startswith(stem)] or None
    data["psu_inventory"] = (
        inventory.get("psu", []) if scope in ("full", "info") else []
    )
    for supply in data["psu"]:
        slot = SLOT.search(supply["name"].replace("_", " "))
        matches = [
            p
            for p in data["psu_inventory"]
            if slot
            and (m2 := SLOT.search(p["slot"].replace("_", " ")))
            and m2[1] == slot[1]
        ]
        if len(matches) == 1:
            supply.update(matches[0])
    if scope in ("full", "disk", "info"):
        for file in sorted((raw / "smart-pre").glob("*.norm.json")):
            try:
                disk = read(file) or {}
            except ValueError:
                continue  # the passive collector may still be writing the file
            public = (
                "model",
                "firmware",
                "capacity_bytes",
                "temperature_c",
                "smart_passed",
                "realloc_sectors",
                "pending_sectors",
                "uncorrectable",
                "crc_errors",
                "media_errors",
                "critical_warning",
            )
            data["smart"].append(
                {
                    "device": file.name.removesuffix(".norm.json"),
                    "reading": {k: disk.get(k) for k in public},
                }
            )
    return data


def main():
    cmd, folder, *args = sys.argv[1:]
    run = Path(folder)
    if cmd == "init":
        init(run, *args)
    elif cmd == "result":
        ident, name, status, detail, ref, origin, stamp, *extra = args
        row = dict(
            v=2,
            id=ident,
            name=name,
            status=status,
            detail=detail,
            ref=ref,
            time=stamp,
            code=ident,
            bdf=extra[0] if extra and extra[0] else None,
            evidence_refs=[ref] if ref else [],
            mono_ms=mono(),
        )
        if read(run / "run_manifest.json")["clock_quality"] == "invalid":
            row["time"] = ""
        if origin:
            row["origin"] = origin
        append(run / "results.jsonl", row)
    elif cmd == "watch":
        parent = os.getppid()
        seq = 0
        hardware = Hardware()
        kernel = KernelEvents(
            run / "raw/kernel-live.txt", read(run / "run_manifest.json")["scope"]
        )
        data = {}
        while os.getppid() == parent:
            with lock_run(run):
                m = read(run / "run_manifest.json")
                if m["state"] == "running":
                    kernel.drain()
                    if seq and seq % 10 == 0:
                        update(run)
            seq += 1
            try:
                if not data or (m["state"] == "running" and seq % 5 == 0):
                    data = snapshot(run, seq)
                    hardware.enrich(data, run / "raw")
                if m["state"] != "running":
                    data["upload"] = upload_status(run, m)
                data.update(seq=seq, mono_ms=mono(), phase=m["phase"], state=m["state"])
                atomic(LIVE / "telemetry.json", data, False)
            except (ValueError, OSError) as err:
                print("telemetry:", err, file=sys.stderr)
            time.sleep(1)
    elif cmd == "publish":
        previous = read(LIVE / "telemetry.json", {})
        data = snapshot(run, previous.get("seq", 0) + 1)
        if previous.get("client_run_id") == data["client_run_id"]:
            for key in ("cpu", "power_w", "sample_mono_ms"):
                if key in previous:
                    data[key] = previous[key]
        if (run / (run.name + ".html")).is_file():
            data["events"].append(
                dict(
                    code="report_saved",
                    name="检测报告已保存",
                    status="PASS",
                    mono_ms=mono(),
                    seq=None,
                )
            )
        atomic(LIVE / "telemetry.json", data, False)
    elif cmd == "meta":
        meta = read(run / "meta.json")
        m = read(run / "run_manifest.json")
        meta.update(
            {
                k: m[k]
                for k in (
                    "client_run_id",
                    "clock_quality",
                    "started_at_utc",
                    "scope",
                    "share_url",
                )
            }
        )
        if m["clock_quality"] == "invalid":
            meta.update(start_time="", end_time="")
        meta.update(
            schema_version=2,
            open_source_url=args[0],
            internal_attribution_tpl=args[1],
            internal_attribution=args[2],
            internal_attribution_tpl_en="Built by {display_name}",
            internal_attribution_en=args[3],
        )
        atomic(run / "meta.json", meta)
    else:
        with lock_run(run):
            update(
                run,
                phase=args[0] if args else None,
                state="complete" if cmd == "finish" else None,
            )


if __name__ == "__main__":
    main()
