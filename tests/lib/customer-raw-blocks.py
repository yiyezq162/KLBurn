"""Render both customer reports and check each collapsed source against its own bytes."""
import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree

# Independent fixture inventory: keep each source paired with both customer captions.
LOGS = [
    ("dmidecode.txt", "主板与整机信息（BIOS 记录）", "System & Motherboard (BIOS DMI)"),
    ("lscpu.txt", "CPU 详细信息", "CPU Details"),
    ("dmidecode-memory.txt", "内存条明细", "Memory Module Details"),
    ("lspci.txt", "PCI 设备列表", "PCI Device List"),
    ("lsblk.txt", "块设备列表", "Block Device List"),
    ("nic-summary.txt", "网卡信息", "Network Interfaces"),
    ("nic-test.txt", "网卡连通性测试", "Network Connectivity Test"),
    ("dmidecode-psu.txt", "电源信息", "Power Supply Details"),
    ("ipmi-sensors.txt", "IPMI 传感器读数", "BMC Sensor Readings"),
    ("ipmi-sel-psu.txt", "BMC 电源相关事件", "BMC Power Events"),
    ("ipmi-sel-pre.txt", "IPMI 事件日志（测前）", "BMC Event Log (Pre)"),
    ("ipmi-sel-post.txt", "IPMI 事件日志（测后）", "BMC Event Log (Post)"),
    ("storcli-show.txt", "阵列卡信息", "RAID Controller Info"),
    ("gpu-smi-full.txt", "GPU 详细信息", "GPU Details"),
    ("sensors-post.txt", "温度传感器（测后）", "Temperature Sensors (Post)"),
    ("stress/cpu-stress-ng.log", "CPU 压测日志", "CPU Stress Log"),
    ("stress/mem-stressapptest.log", "内存压测日志", "Memory Stress Log"),
    ("stress/fio-rand.log", "硬盘压测日志（随机）", "Disk Stress Log (Random)"),
    ("stress/gpu-burn.log", "GPU 压测日志", "GPU Stress Log"),
    ("bench/gpu-bandwidth.log", "显卡数据传输带宽测试", "GPU Host-Device Bandwidth"),
    ("bench/gpu-p2p.log", "显卡间互联带宽测试", "GPU Peer-to-Peer Bandwidth"),
    ("bench/cpu-linpack.log", "CPU 浮点算力测试", "CPU Compute Benchmark"),
    ("bench/mem-bandwidth.log", "内存带宽测试", "Memory Bandwidth Benchmark"),
    ("dmesg-errors.txt", "内核日志中的硬件错误", "Kernel Hardware Errors"),
    ("dmesg-delta.txt", "内核日志（压测期间新增）", "Kernel Log Delta"),
]


def verify(generator, run):
    expected = {}
    for path, _, _ in LOGS:
        raw = run / "raw" / path
        raw.parent.mkdir(parents=True, exist_ok=True)
        content = f"first <sample & value> {path}\n  last {path}\n"
        raw.write_bytes(content.encode())
        expected[path] = content

    for lang, heading in (("zh", "原始日志"), ("en", "Raw Telemetry Logs")):
        output = run / f"{lang}.html"
        subprocess.run([sys.executable, generator, "--run-dir", run, "--out", output,
                        "--lang", lang], check=True, stdout=subprocess.DEVNULL)
        doc = output.read_text(encoding="utf-8")
        section = doc.split(heading + "</h2>")[1].split("<footer>")[0]
        blocks = ElementTree.fromstring("<section>" + section + "</section>").findall("details")
        assert len(blocks) == len(LOGS) == 25, (lang, len(blocks))
        for block, (path, zh, en) in zip(blocks, LOGS):
            assert "open" not in block.attrib, (lang, path, "expanded")
            assert block.findtext("summary") == (zh if lang == "zh" else en), (lang, path, "caption")
            assert block.findtext(".//pre") == expected[path], (lang, path, "body")

    for path, content in expected.items():
        assert (run / "raw" / path).read_bytes() == content.encode(), path


if __name__ == "__main__":
    verify(Path(sys.argv[1]), Path(sys.argv[2]))
