"""Passive inventory with explicit source and socket/slot identity."""

import json
import re
import sys
from pathlib import Path

SLOT = re.compile(r"\b(?:PSU?|power supply)[\s_#-]*(\d+)\b", re.I)


def content(path):
    try:
        return path.read_text(errors="replace")
    except FileNotFoundError:
        return ""


def fields(block):
    pairs = (line.strip().partition(":") for line in block.splitlines())
    return {
        k.strip(): v.strip()
        for k, sep, v in pairs
        if sep
        and v.strip().lower()
        not in (
            "",
            "unknown",
            "not specified",
            "n/a",
            "none",
            "/psn/",
            "to be filled by o.e.m.",
        )
    }


def psu_records(raw):
    records = []
    for block in content(raw / "dmidecode-psu.txt").split("System Power Supply")[1:]:
        attrs = fields(block)
        slot = attrs.get("Location") or attrs.get("Name", "")
        records.append(
            dict(
                slot=slot,
                manufacturer=attrs.get("Manufacturer"),
                model=attrs.get("Name"),
                part=attrs.get("Model Part Number"),
                serial=attrs.get("Serial Number"),
            )
        )
    for block in re.split(
        r"(?im)^\s*FRU Device Description\s*:\s*", content(raw / "ipmi-fru.txt")
    )[1:]:
        label = block.splitlines()[0].split(" (ID")[0].strip()
        match = SLOT.search(label.replace("_", " "))
        if not match:
            continue
        attrs = fields(block)
        identity = dict(
            manufacturer=attrs.get("Product Manufacturer"),
            model=attrs.get("Product Name"),
            part=attrs.get("Product Part Number"),
            serial=attrs.get("Product Serial"),
        )
        if not any(identity.values()):
            continue
        matches = [
            r
            for r in records
            if (m := SLOT.search(r["slot"].replace("_", " "))) and m[1] == match[1]
        ]
        if len(matches) == 1:
            record = matches[0]
            record.update({k: v for k, v in identity.items() if v and not record[k]})
        else:
            record = dict(slot=label, **identity)
            records.append(record)
        record["fru"] = label
    return records


def fallback_temps(raw, live=None):
    # Never infer a socket id from the order of BMC sensors.
    for path in (
        live,
        raw / "ipmi-sensors-post.txt",
        raw / "ipmi-sensors.txt",
        raw / "ipmi-sdr.txt",
    ):
        if path is None:
            continue
        rows = []
        for line in content(path).splitlines():
            col = [v.strip() for v in line.split("|")]
            if len(col) < 3 or not re.fullmatch(
                r"(?:CPU|P)\s*\d*[ _-]*(?:Package[ _-]*)?Temp(?:erature)?", col[0], re.I
            ):
                continue
            if any(v.lower() in ("ns", "na", "n/a", "of") for v in col[2:4]):
                continue
            for reading in (" ".join(col[1:3]).replace("|", ""), col[-1], col[1]):
                m = re.fullmatch(r"(-?\d+(?:\.\d+)?)\s*(?:degrees C|C)", reading, re.I)
                if m and 0 < float(m[1]) < 150:
                    rows.append(
                        dict(label=col[0], temp_c=float(m[1]), source=path.name)
                    )
                    break
        if rows:
            return rows
    try:
        sensors = json.loads(content(raw / "sensors.json") or "{}")
    except ValueError:
        return []
    rows = []
    if not isinstance(sensors, dict):
        return []
    for chip, channels in sensors.items():
        if chip.split("-")[0] not in (
            "coretemp",
            "k10temp",
            "zenpower",
            "cpu_thermal",
        ) or not isinstance(channels, dict):
            continue
        temps = [
            v
            for channel in channels.values()
            if isinstance(channel, dict)
            for k, v in channel.items()
            if re.fullmatch(r"temp\d+_input", k)
            and isinstance(v, (float, int))
            and 0 < v < 150
        ]
        if temps:
            rows.append(dict(label=chip, temp_c=max(temps), source="sensors.json"))
    return rows


def power_limits(raw, powercap=Path("/sys/class/powercap")):
    limits = {}
    for zone in sorted((*powercap.glob("*rapl:*"), *powercap.glob("*rapl/*rapl:*"))):
        package = re.fullmatch(r"package-(\d+)", content(zone / "name").strip())
        value = content(zone / "constraint_0_max_power_uw").strip()
        if package and value.isdigit() and int(value) > 0:
            limits[int(package[1])] = dict(
                socket=int(package[1]),
                watts=int(value) / 1e6,
                tdp_w=int(value) / 1e6
                if content(zone / "constraint_0_name").strip() == "long_term"
                else None,
                source="constraint_0_max_power_uw",
            )
    if limits:
        return list(limits.values())
    # 0x610 is the configured PL1, not a vendor nameplate TDP.
    limit = content(raw / "deep/msr-pkg-power-limit.txt").strip()
    unit = content(raw / "deep/msr-power-unit.txt").strip()
    if all(re.fullmatch(r"[a-fA-F0-9]{1,16}", v) for v in (limit, unit)):
        bits = int(limit, 16)
        if bits & (1 << 15) and bits & 0x7FFF:
            return [
                dict(
                    socket=None,
                    watts=(bits & 0x7FFF) / 2 ** (int(unit, 16) & 15),
                    source="msr_pl1",
                    tdp_w=None,
                )
            ]
    return []


if __name__ == "__main__":
    raw = Path(sys.argv[2])
    if sys.argv[1] == "temps":
        for i, reading in enumerate(fallback_temps(raw, Path(sys.argv[3]))):
            print("CPU%d %d" % (i, reading["temp_c"]))
    else:
        print(
            json.dumps(
                dict(psu=psu_records(raw), cpu_power_limits=power_limits(raw)),
                ensure_ascii=False,
            )
        )
