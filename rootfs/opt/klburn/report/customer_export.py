#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Sanitized customer_report.json builder matching KLBurnPortal internal/logs/customer.go.

Also provides shared R1 Obsidian Slate CSS, BOGUS placeholder sync, and safe JSON
embedding for HTML reports.
"""

import json
import os
import re
import tempfile
import unicodedata

# Mirrors KLBurnPortal/internal/logs/customer.go publicKinds & internalTerms exactly.
PUBLIC_KINDS = frozenset(("system", "cpu", "memory", "disk", "raid", "network", "gpu", "psu"))
PUBLIC_STATUSES = frozenset(("PASS", "FAIL", "WARN", "SKIP"))
PUBLIC_SCOPES = frozenset(("full", "cpu", "mem", "disk", "gpu", "info"))
PUBLIC_EDITIONS = frozenset(("full", "mem"))

_INTERNAL_TERMS_RE = re.compile(
    r"累计[读写]|读写总量|读取总量|异常掉电|非正常关机|已用百分比|使用小时|使用时长|损耗|剩余耐久|上电|data[ _-]*units[ _-]*(read|written)|total[ _-]*(host[ _-]*)?(bytes|lbas)[ _-]*(read|written)|host[ _-]*(reads|writes)|lifetime|endurance[ _-]*(used|remaining)|media[ _-]*wearout|percent(age)?[ _-]*(life[ _-]*)?(used|remaining)|total[ _-]*(nand|host)?[ _-]*writes|nand[ _-]*writes|\b(tbw|dwpd|smartmontools|hdparm|smartd|badblocks|lsusb|lscpu|lshw|lsscsi|rdmsr|dcgmi|fwts|fwupdmgr|memtest86|mcelog|lsmod|numactl|lspci|sysfs|procfs)\b|"
    r"internal|客户版|内部报告|原始日志|raw (telemetry )?logs\b|通电|寿命|磨损|写入总量|"
    r"power[ _-]*on|wear|percentage.used|smartctl|fio\b|nvme-cli|ipmitool|"
    r"stress(?:-ng|apptest)|nvidia-smi|gpu.burn|dmidecode|lspci|storcli|"
    r"weasyprint|open(?:dcdiag|blas)|memtester|sysbench|ethtool|lsblk|"
    r"numactl|turbostat|mstflint|lldpctl|rasdaemon|edac-util|bandwidthtest|"
    r"p2pbandwidth|xlinpack|mlc_avx512|perccli|ssacli|arcconf|megacli|"
    r"power[ _-]*cycles|unsafe.shutdowns|available.spare|"
    r"results\.jsonl|klburn\.log|run_manifest|customer_report\.json",
    re.I | re.ASCII,  # Go 的 \b 只认 ASCII 单词边界。
)

# Exact match for Go regexp: ^[\p{L}\p{N} ._()+®™-]{1,100}$
_ALLOWED_PUNCT = set(" ._()+®™-")


def _is_public_char(ch):
    if ch in _ALLOWED_PUNCT:
        return True
    cat = unicodedata.category(ch)
    return bool(cat) and cat[0] in ("L", "N")


def public_text(text):
    """Filter dynamic customer text without normalizing harmless display names."""
    normalized = unicodedata.normalize("NFKC", text)
    if not _INTERNAL_TERMS_RE.search(normalized):
        return text
    # A replacement may expose a word boundary, e.g. fioSMARTCTL -> fio…
    while _INTERNAL_TERMS_RE.search(normalized):
        normalized = _INTERNAL_TERMS_RE.sub("…", normalized)
    return normalized


def sanitize_public_model(raw):
    """Sanitize a hardware model string to satisfy Portal customer.go's closed contract."""
    if not raw:
        return None
    s = unicodedata.normalize("NFKC", str(raw)).strip()
    if not s or _INTERNAL_TERMS_RE.search(s):
        return None
    cleaned = "".join(ch if _is_public_char(ch) else " " for ch in s)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    if not cleaned:
        return None
    if len(cleaned) > 100:
        cleaned = cleaned[:100].rstrip()
    if not cleaned or _INTERNAL_TERMS_RE.search(cleaned):
        return None
    return cleaned


def parse_size_bytes(val):
    """Parse human capacity string ('32 GB', '1.9 TB', '24564 MiB') or integer bytes -> int >= 0 or None."""
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, (int, float)):
        n = int(val)
        return n if n >= 0 else None
    s = str(val).strip()
    if not s:
        return None
    m = re.match(r"^(\d+(?:\.\d+)?)\s*(B|KB|KiB|MB|MiB|GB|GiB|TB|TiB|PB|PiB)\b", s, re.I)
    if not m:
        return None
    num = float(m.group(1))
    unit = m.group(2).lower()
    scale = {
        "b": 1,
        "kb": 1024, "kib": 1024,
        "mb": 1024 ** 2, "mib": 1024 ** 2,
        "gb": 1024 ** 3, "gib": 1024 ** 3,
        "tb": 1024 ** 4, "tib": 1024 ** 4,
        "pb": 1024 ** 5, "pib": 1024 ** 5,
    }.get(unit, 1)
    n = int(round(num * scale))
    return n if n >= 0 else None


def map_check_component(check_id):
    """Map an internal KLBurn result id to one of Portal customer.go's 8 public kinds."""
    cid = str(check_id or "").lower()
    if not cid:
        return "system"
    if any(k in cid for k in ("cpu", "throttle", "linpack")):
        return "cpu"
    if any(k in cid for k in ("mem", "dimm", "ecc", "spd")) and "gpu" not in cid:
        return "memory"
    if "gpu" in cid:
        return "gpu"
    if "raid" in cid:
        return "raid"
    if any(k in cid for k in ("disk", "smart", "fio")):
        return "disk"
    if "nic" in cid or "net" in cid:
        return "network"
    if "psu" in cid:
        return "psu"
    return "system"


def build_customer_payload(edition, scope, verdict, devices, checks):
    """Assemble a strictly validated CustomerReport dict matching Portal customer.go."""
    ed = str(edition or "full").lower()
    if ed not in PUBLIC_EDITIONS:
        ed = "full"
    sc = str(scope or "full").lower()
    if ed == "mem":
        sc = "mem"
    elif sc not in PUBLIC_SCOPES:
        sc = "full"

    vd = str(verdict or "INVALID").upper()
    if vd not in ("PASS", "FAIL", "WARN", "INFO", "INVALID"):
        vd = "INVALID"
    if sc == "info" and vd == "PASS":
        vd = "INFO"

    # Aggregate identical (kind, model, capacity_bytes) entries into count 1..65535
    grouped = {}
    order = []
    for item in (devices or []):
        kind = str(item.get("kind") or "").lower()
        if kind not in PUBLIC_KINDS:
            continue
        model = sanitize_public_model(item.get("model"))
        if not model:
            continue
        cnt = item.get("count", 1)
        try:
            cnt = int(cnt)
        except (TypeError, ValueError):
            cnt = 1
        if cnt < 1:
            continue
        cap = item.get("capacity_bytes")
        if cap is not None:
            try:
                cap = int(cap)
                if not 0 <= cap <= 2**63 - 1:
                    cap = None
            except (TypeError, ValueError):
                cap = None
        key = (kind, model, cap)
        if key not in grouped:
            grouped[key] = 0
            order.append(key)
        grouped[key] = min(65535, grouped[key] + cnt)

    hw_list = []
    for kind, model, cap in order[:4096]:
        entry = {"kind": kind, "model": model, "count": grouped[(kind, model, cap)]}
        if cap is not None:
            entry["capacity_bytes"] = cap
        hw_list.append(entry)

    chk_list = []
    for item in (checks or []):
        if len(chk_list) >= 4096:
            break
        comp = str(item.get("component") or "").lower()
        if comp not in PUBLIC_KINDS:
            comp = map_check_component(item.get("id"))
        st = str(item.get("status") or "").upper()
        if st not in PUBLIC_STATUSES:
            continue
        chk_list.append({"component": comp, "status": st})

    return {
        "schema_version": 2,
        "edition": ed,
        "scope": sc,
        "verdict": vd,
        "hardware": hw_list,
        "checks": chk_list,
    }


def write_customer_json(run_dir, payload):
    """Atomically write <run_dir>/customer_report.json."""
    target = os.path.join(run_dir, "customer_report.json")
    fd, tmp_name = tempfile.mkstemp(dir=run_dir, prefix=".customer_report.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_name, target)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return target


def embed_customer_json_script(payload):
    """Return an inert application/json <script> block safe for sandboxed HTML."""
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    safe = raw.replace("</", "<\\/").replace("<!--", "<\\!--")
    return '<script type="application/json" id="klburn-report-data">%s</script>' % safe
