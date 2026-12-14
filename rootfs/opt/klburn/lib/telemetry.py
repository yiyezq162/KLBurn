"""Read-only Linux telemetry. No hardware command is started by the renderer."""

from collections import deque
from pathlib import Path
import re
import time


def text(path):
    try:
        return path.read_text().strip()
    except OSError:
        return ""


def value(path, divisor=1):
    s = text(path)
    return int(s) / divisor if s.lstrip("-").isdigit() else None


def portal_online(last_contact):
    """A recent Portal response on this boot, independent of durable upload progress."""
    return isinstance(last_contact, (int, float)) and 0 <= time.monotonic() - last_contact <= 30


class Hardware:
    def __init__(self, sysfs=Path("/sys")):
        self.sysfs = sysfs
        self.energy = {}
        self.temps = {}
        self.power = deque(maxlen=30)
        self.last_sensors = None

    def sockets(self):
        devices = self.sysfs / "devices/system/cpu"
        sockets = {}
        cpu_packages = {}
        for core in devices.glob("cpu[0-9]*/topology/physical_package_id"):
            socket = text(core)
            if not socket.isdigit():
                continue
            socket = int(socket)
            cpu_packages[int(core.parents[1].name[3:])] = socket
            row = sockets.setdefault(
                socket,
                {
                    "socket": socket,
                    "freqs": [],
                    "temp_c": None,
                    "headroom_c": None,
                    "power_w": None,
                },
            )
            freq = value(core.parents[1] / "cpufreq/scaling_cur_freq", 1000)
            if freq is not None:
                row["freqs"].append(freq)
        for hw in (self.sysfs / "class/hwmon").glob("hwmon*"):
            driver = text(hw / "name")
            amd = driver in ("k10temp", "zenpower")
            package = None
            if amd:
                if len(sockets) == 1:
                    package = next(iter(sockets))
                else:
                    node = text(hw / "device/numa_node")
                    cpus = text(self.sysfs / "devices/system/node" / ("node" + node) / "cpulist") if node.isdigit() else ""
                    local = set()
                    for span in (cpus or text(hw / "device/local_cpulist")).split(","):
                        match = re.fullmatch(r"(\d+)(?:-(\d+))?", span)
                        if match:
                            first, last = int(match[1]), int(match[2] or match[1])
                            local.update(pkg for cpu, pkg in cpu_packages.items() if first <= cpu <= last)
                    if len(local) != 1:
                        continue
                    package = local.pop()
            for label in hw.glob("temp*_label"):
                name = text(label)
                if amd:
                    if name not in ("Tctl", "Tdie"):
                        continue
                else:
                    match = re.fullmatch(r"Package id (\d+)", name)
                    if not match or int(match[1]) not in sockets:
                        continue
                    package = int(match[1])
                temp = value(label.with_name(label.name.replace("_label", "_input")), 1000)
                if temp is None:
                    continue
                crit = value(label.with_name(label.name.replace("_label", "_crit")), 1000)
                row = sockets[package]
                # Tctl and Tdie may use different scales. Compare each input only
                # with its own critical limit and retain the tightest margin.
                if crit is not None:
                    margin = crit - temp
                    if row["headroom_c"] is None or margin < row["headroom_c"]:
                        row["headroom_c"] = margin
                if name != "Tctl" or row["temp_c"] is None:
                    row["temp_c"] = temp
        now = time.monotonic()
        for zone in (self.sysfs / "class/powercap").glob("*rapl:*"):
            match = re.fullmatch(r"package-(\d+)", text(zone / "name"))
            if not match or int(match[1]) not in sockets:
                continue
            k = int(match[1])
            energy = value(zone / "energy_uj")
            if energy is None:
                continue
            if k in self.energy:
                before, previous = self.energy[k]
                delta = energy - previous
                if delta < 0:
                    delta += value(zone / "max_energy_range_uj") or 0
                if delta >= 0:
                    sockets[k]["power_w"] = round(delta / (now - before) / 1e6, 1)
            self.energy[k] = (now, energy)
        for k, row in sockets.items():
            freqs = row.pop("freqs")
            row["freq_mhz"] = round(sum(freqs) / len(freqs), 1) if freqs else None
            trend = self.temps.setdefault(k, deque(maxlen=30))
            trend.append(row["temp_c"])
            row["trend_c"] = list(trend)
        return list(sockets.values())

    def aer_since_baseline(self, raw):
        baseline = re.findall(
            r"^AER ([\da-f]{4}:[\da-f]{2}:[\da-f]{2}\.[0-7]) (\d+) (\d+) (\d+)$",
            text(raw / "counters-pre.txt"), re.M,
        )
        statuses = []
        for bdf, *before in baseline:
            dev = self.sysfs / "bus/pci/devices" / bdf
            deltas = []
            for kind, count in zip(("correctable", "fatal", "nonfatal"), before):
                total = re.search(
                    r"^TOTAL_ERR_\w+\s+(\d+)$",
                    text(dev / ("aer_dev_" + kind)), re.M,
                )
                if total and int(total[1]) >= int(count):
                    deltas.append(int(total[1]) - int(count))
                else:
                    deltas.append(None)
            if any(deltas[1:]):
                statuses.append("FAIL")
            elif deltas[0]:
                statuses.append("WARN")
            elif deltas == [0, 0, 0]:
                statuses.append("PASS")
        # An all-clear needs a complete read for every device in the baseline.
        if len(statuses) < len(baseline):
            statuses = [status for status in statuses if status != "PASS"]
        return statuses or None

    def enrich(self, data, raw):
        if data["scope"] in ("full", "cpu", "info"):
            measured = self.sockets()
            previous = {s["socket"]: s for s in data["cpu"]}
            for row in measured:
                old = previous.get(row["socket"], {})
                for field in ("temp_c", "freq_mhz", "power_w"):
                    if row[field] is None:
                        row[field] = old.get(field)
            if measured:
                data["cpu"] = measured
            missing = [r for r in data["cpu"] if r["temp_c"] is None]
            sensors = data.get("cpu_temp_fallback", [])
            labelled = {}
            for sensor in sensors:
                key = re.search(r"(?:CPU|P)\s*(\d+)", sensor["label"], re.I)
                if key:
                    labelled[int(key[1])] = sensor
            # Resolve one-based BMC numbering only when every socket is present.
            sockets = {r["socket"] for r in data["cpu"]}
            if set(labelled) == {s + 1 for s in sockets}:
                labelled = {k - 1: v for k, v in labelled.items()}
            elif set(labelled) != sockets:
                labelled = {}
            for row in missing:
                sensor = labelled.get(row["socket"])
                if sensor is None and len(sockets) == len(sensors) == 1:
                    sensor = sensors[0]
                if sensor:
                    row.update(temp_c=sensor["temp_c"], temp_source=sensor["source"])
                    trend = self.temps[row["socket"]]
                    if trend:
                        trend[-1] = sensor["temp_c"]
                    row["trend_c"] = list(trend)
        if data["mem"] is not None:
            for key in ("ce", "ue"):
                counts = [
                    value(path)
                    for path in (self.sysfs / "devices/system/edac/mc").glob(
                        "mc[0-9]*/" + key + "_count"
                    )
                ]
                if counts and all(x is not None for x in counts):
                    data["mem"]["edac_" + key] = int(sum(counts))
        for gpu in data["gpu"]:
            bdf = gpu["bdf"]
            if not re.fullmatch(r"[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]", bdf):
                continue
            dev = self.sysfs / "bus/pci/devices" / bdf
            driver = dev / "driver"
            if gpu["driver"] is None and driver.is_symlink():
                gpu["driver"] = driver.resolve().name
            link = {
                "speed": text(dev / "current_link_speed") or None,
                "width": value(dev / "current_link_width"),
                "max_speed": text(dev / "max_link_speed") or None,
                "max_width": value(dev / "max_link_width"),
            }
            if any(reading is not None for reading in link.values()):
                gpu["link"] = link
        if data["scope"] == "full" and data["aer"] is None:
            data["aer"] = self.aer_since_baseline(raw)
        if data["psu"]:
            stamp = data.get("psu_sample_ns")
            if stamp != self.last_sensors:
                self.power.append(sum(p["watts"] for p in data["psu"]))
                self.last_sensors = stamp
        data["power_w"] = list(self.power)
        data["sample_mono_ms"] = int(time.monotonic() * 1000)


class KernelEvents:
    """Follow new kernel messages without clearing the kernel's ring buffer."""

    def __init__(self, path, scope):
        self.fd = None
        self.path = path
        self.pattern = re.compile(
            r"EDAC|MCE|Machine Check|Hardware Error|uncorrectable", re.I
        )
        if scope != "mem":
            self.pattern = re.compile(
                self.pattern.pattern + r"|NVRM:|AER:|BERT:|PCIe Bus Error|I/O error",
                re.I,
            )
        try:
            import os

            self.fd = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
            os.lseek(self.fd, 0, os.SEEK_END)
        except OSError:
            if self.fd is not None:
                os.close(self.fd)
            self.fd = None

    def drain(self):
        import errno
        import os

        if self.fd is None:
            return
        lines = []
        for _ in range(4096):
            try:
                msg = os.read(self.fd, 8192).decode(errors="replace")
            except BlockingIOError:
                break
            except OSError as err:
                if err.errno == errno.EPIPE:
                    continue
                break
            if self.pattern.search(msg):
                lines.append(msg)
        if lines:
            with self.path.open("a") as log:
                log.writelines(lines)
                log.flush()
                os.fsync(log.fileno())
