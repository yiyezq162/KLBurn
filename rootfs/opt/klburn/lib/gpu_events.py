"""Classify events from a stress window using only explicit GPU identities."""

import re
import sys
from pathlib import Path

BDF = re.compile(
    r"(?<![0-9a-f])(?:0000)?([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7])\b", re.I
)


def devices(lines, indexes=None):
    unsupported, faults = set(), {}
    announced = None
    for raw in lines:
        if "NVRM:" not in raw:
            continue
        line = raw.split("NVRM:", 1)[1].strip()
        addr = BDF.search(line)
        key = addr[1].lower() if addr else None
        if line.startswith("The NVIDIA GPU "):
            announced = key
        if "not supported by" in line or "minimum required driver version" in line:
            if key or announced:
                unsupported.add(key or announced)
        if not line.startswith(("The NVIDIA GPU ", "installed in this system")):
            announced = None
        if key is None:
            index = re.search(r"\bGPU\s*(\d+)\b", line)
            key = (indexes or {}).get(index[1]) if index else None
        evidence = faults.setdefault(key, set())
        if "failed to wait for GFW boot complete" in line:
            evidence.add("gsp")
        if re.search(r"bad (?:register|read)", line, re.I):
            evidence.add("register")
        if "RmInitAdapter failed" in line:
            evidence.add("init")
        if re.search(
            r"GPU lost from the bus|NV_ERR_GPU_IS_LOST|has fallen off the bus", line
        ):
            evidence.add("lost")
    return unsupported, faults


def lines(path):
    return path.read_text(errors="replace").splitlines() if path.is_file() else []


def classify(delta, raw):
    indexes = {}
    for row in lines(raw / "gpu-index-bdf.txt"):
        index, _, device = row.partition(",")
        addr = BDF.search(device)
        if addr and index.strip().isdigit():
            indexes[index.strip()] = addr[1].lower()
    unsupported, faults = devices(delta, indexes)
    for name in ("gpu-modprobe-error.txt", "dmesg-pre.txt"):
        unsupported.update(devices(lines(raw / name))[0])
    physical = set(lines(raw / "gpu-pci-bdfs.txt"))
    if None in faults and len(physical) == 1:
        faults.setdefault(next(iter(physical)), set()).update(faults.pop(None))
    for key, evidence in faults.items():
        if not evidence:
            continue
        if key in unsupported and "lost" not in evidence:
            status = "SKIP"
        elif key is None and unsupported and "lost" not in evidence:
            status = "SKIP" if physical and physical <= unsupported else "WARN"
        elif evidence == {"register"}:
            status = "WARN"
        else:
            status = "FAIL"
        yield key or "", status, ",".join(sorted(evidence))


if __name__ == "__main__":
    mode, path = sys.argv[1], Path(sys.argv[2])
    if mode == "unsupported":
        for addr in sorted(devices(lines(path))[0]):
            print(addr)
    else:
        for row in classify(lines(path), path.parent):
            print("|".join(row))
