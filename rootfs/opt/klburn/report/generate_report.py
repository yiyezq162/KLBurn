#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
KLBurn 报告生成器

读取 factory-test.sh 落在 run-dir 里的原始数据，产出一个自包含的 report.html
（CSS 内嵌、图表用手写 SVG、不依赖任何外网资源，Windows 上双击就能看）。

用法:
    generate_report.py --run-dir /mnt/klburn-data/KLBurn-Reports/SN123_20260729-181500
"""
import argparse
import base64
import csv
import html
import json
import os
import re
import sys
from collections import OrderedDict, defaultdict
from functools import partial

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from customer_export import (  # noqa: E402
    build_customer_payload,
    embed_customer_json_script,
    parse_size_bytes,
    public_text,
    write_customer_json,
)
from qr_svg import qr_svg  # noqa: E402
from report_i18n import (  # noqa: E402
    EN_PROFILE,
    EN_SCOPE,
    EN_SCOPE_COVER,
    R1_CSS,
    is_clock_invalid,
    normalize_lang,
    translate_key,
    translate_val,
)

# ============================================================ 小工具

def read_text(path, default=""):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default if default is not None else {}


def read_jsonl(path):
    out = []
    for line in read_text(path).splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


def E(s):
    """HTML 转义。None 一律显示成 —"""
    if s is None or s == "":
        return "—"
    return html.escape(str(s))


def E_public(s):
    """仅过滤交付正文，内部报告和日志存证共用原始转义 E。"""
    return E(public_text(str(s)) if s is not None else None)


# 判定文案里用 **这样** 标重点，是给写代码的人看的记号（源码里一眼看得到
# 哪句是关键）。以前它一路原样进 HTML —— 客户看到的是
#     这是测试环境的容量限制，**不是内存故障** ——
# 字面的星号。那句话恰恰是最该让人看清的一句，结果被两串星号糟蹋了。
#
# 在**转义之后**做替换：html.escape 不碰星号，所以先转义再换标签是安全的，
# 反过来（先换标签再转义）会把 <b> 自己也转义掉。
_EMPH = re.compile(r"\*\*(.+?)\*\*", re.S)


def E_rich(s):
    """给判定文案用的转义：和 E() 一样安全，另外把 **重点** 渲染成粗体。"""
    return _EMPH.sub(r"<b>\1</b>", E_public(s))


BOGUS = {
    "to be filled by o.e.m.", "not specified", "default string", "none",
    "unknown", "n/a", "na", "no dimm", "not present", "empty", "o.e.m.",
    "system manufacturer", "system product name", "system serial number",
    "0123456789",
    # dmidecode 自己打出来的两个"这条读不出来"标记，不是厂商填的内容：
    #   <BAD INDEX>   字符串下标指到了字符串表外面（BIOS 填错了索引）
    #   <OUT OF SPEC> 枚举值不在 SMBIOS 规范里
    # Supermicro X11DPG-QT 的两路电源，厂商/型号/序列号四个字段全是 <BAD INDEX>，
    # 照抄进客户报告就是四格乱码。读不出来就写"读不出来"（表格里的 —）。
    "<bad index>", "<out of spec>",
    # smartctl 对读不到的字段给的就是一个横杠
    "-", "--",
    # 真机 out 目录里见过的：TBD by OEM 经 get_serial 的 tr -cd 会变成 TBDbyOEM；
    # /psn/ 是部分国产/OEM 主板未烧录序列号时的字面占位。
    "tbd by oem", "not applicable", "/psn/",
}


# "To be filled by O.E.M." 各家的大小写和尾巴都不一样：有的没有结尾的点、
# 有的写成 "To Be Filled By O.E.M. (dmi)"。BOGUS 是精确匹配，兜不住这些变体，
# 所以再加一道前缀。
#
# ⚠️ 这条前缀 lib/core.sh 的 _serial_is_bogus() 从一开始就有，Python 这边没有 ——
#    而两处的注释都写着"这份名单要和另一边保持一致"。后果和海光那台 `N/A`
#    是同一个方向、只是反过来：BIOS 写成 "To Be Filled By O.E.M"（没有结尾的点）
#    时 shell 认、Python 不认，于是这一格原样印进客户报告。
#    三份名单的一致性现在由 tests/test-hw-checks.sh 逐个值实测，不靠人记。
_BOGUS_PREFIX = "to be filled"


def clean(v):
    if v is None:
        return None
    s = str(v).strip()
    if (not s or s.lower() in BOGUS or s.lower().startswith(_BOGUS_PREFIX)
            or re.fullmatch(r"[._\s-]+", s) or "serial number" in s.lower()):
        return None
    return s


# 整机/主板序列号专用：`123456789`、`0123456789ABCDEF` 这类顺数串。
# 和 lib/core.sh 的 _serial_is_sequential 一致，同样**不并进 clean()** ——
# 内存条序列号一批全写 `12345678` 是"序列号重复"的证据，表格里得照原样印出来。
_SEQ_RUN = "0123456789abcdefghijklmnopqrstuvwxyz"


def clean_machine_serial(v):
    s = clean(v)
    if s and len(s) >= 6 and (_SEQ_RUN.startswith(s.lower())
                              or _SEQ_RUN[1:].startswith(s.lower())):
        return None
    return s


def fio_bw_mbs(stat):
    """将带宽读数换算为十进制 MB/s。"""
    if not isinstance(stat, dict):
        return 0.0
    try:
        bw_bytes = float(stat.get("bw_bytes") or 0)
        if bw_bytes > 0:
            return bw_bytes / 1000000.0
        return float(stat.get("bw") or 0) * 1024.0 / 1000000.0
    except (TypeError, ValueError):
        return 0.0


# DMI 的状态字段是英文的（`Present, OK` / `Populated, Enabled`），照抄进一份
# 中文报告里，客户还得自己猜。逗号分隔逐段翻，翻不出来的段原样留着 ——
# 见过一个词就整格退回英文，比夹着一个英文词更难读。
DMI_STATUS_CN = {
    "present": "在位",
    "not present": "未在位",
    "populated": "已安装",
    "unpopulated": "未安装",
    "enabled": "已启用",
    "disabled": "已禁用",
    "idle": "空闲",
    "ok": "正常",
    "non-critical": "轻度异常",
    "critical": "严重异常",
    "non-recoverable": "不可恢复故障",
    "failed": "故障",
    "unknown": "未知",
}


def dmi_status_cn(v):
    s = clean(v)
    if not s:
        return None
    parts = [x.strip() for x in s.split(",") if x.strip()]
    return "，".join(DMI_STATUS_CN.get(x.lower(), x) for x in parts) or None


# 「其他实测指标」那张表的分组列。metric_add 的第一个参数是**内部分组键**
# （cpu / mem / gpu / disk / nic / pcie，还有逐卡的 gpu0、gpu1……），
# 它是给 metrics.jsonl 和内部报告做归类用的，不是写给客户看的词。
# 一份中文报告里夹着一列 `mem` `pcie`，和 1.8.3 修掉的 `PCI`、`Present, OK`
# 是同一类：照抄内部写法。
METRIC_GROUP_CN = {
    "cpu": "处理器", "mem": "内存", "gpu": "显卡", "disk": "硬盘",
    "nic": "网卡", "pcie": "PCIe", "psu": "电源", "sys": "整机",
    # 1.9.0 起这三组在报告里有各自的小节（配置核对 / 平台设置 / 性能基准），
    # 一般不再混进「其他实测指标」那张大表。留在这里是为了两件事：
    # 认得出老 run-dir 的数据；以及**那一节没画出来的时候**（比如有 bench 指标
    # 却一条 bench 判定都没有），它们要退回这张大表而不是凭空消失 ——
    # 退回来的时候就要用得上这个中文名。
    # （内部报告用不着它：那份按内部分组键原样列，读者认得 conform / bench。）
    "conform": "配置核对", "platform": "平台设置", "bench": "性能基准",
}


def metric_group_cn(g):
    """内部分组键 -> 中文。认不出来的原样留着，绝不丢信息。"""
    s = (str(g) if g is not None else "").strip()
    if not s:
        return s
    base = METRIC_GROUP_CN.get(s.lower())
    if base:
        return base
    # 逐卡/逐路的分组带序号：gpu0 -> 显卡0、cpu1 -> 处理器1
    m = re.match(r"^([a-z]+)(\d+)$", s.lower())
    if m and m.group(1) in METRIC_GROUP_CN:
        return "%s%s" % (METRIC_GROUP_CN[m.group(1)], m.group(2))
    return s


# 指标名绝大多数本来就是中文（metric_add 的第二个参数），这里只收拾
# 混进英文的那几个。同样：认不出来的原样留着。
METRIC_KEY_CN = {
    "FAULTY卡数": "状态异常卡数",
}


def metric_key_cn(k):
    s = str(k) if k is not None else ""
    return METRIC_KEY_CN.get(s.strip(), s)


def nic_firmware_display(v):
    """`ethtool -i` 的 firmware-version -> 能放进「固件版本」那一格的写法。

    多数网卡给的是版本号（I350：`1.63, 0x800009fb, 1.791.0`），
    但一部分驱动给的是它**加载的固件文件名**，带着目录：
        r8169  ->  rtl_nic/rtl8168d-2.fw
    整串印进「固件版本」那一格，看着像我们把一条路径漏出去了。
    去掉目录只留文件名 —— 信息一点没少（这一格本来就是"这块卡在跑哪个固件"，
    出厂核对固件是否加载正是要看它），也不再像路径。

    只在"整串就是一个路径"时才动：含空格或逗号的多段版本号（I350 那种）
    一律原样留着，别拿一个 `/` 就去切人家的版本串。
    """
    s = clean(v)
    if s and re.match(r"^[^\s,]+/[^\s,]+$", s):
        return s.rsplit("/", 1)[-1]
    return s


def disk_serial_key(v):
    """硬盘序列号归一化，用来判断"这两行说的是不是同一块盘"。

    同一块盘从两条路读出来的序列号写法会有差别：lsblk / smartctl 直读的是
    `K48060R002933`，而阵列卡透传那条常常带补齐空格或大小写不同。
    只留字母数字并统一成大写，比较才稳。

    返回 None 表示这个序列号不可用于比对（空值、或 dmidecode 那类占位垃圾），
    **绝不能拿 None 去撞另一个 None**，否则两块都没有序列号的盘会被并成一块。
    """
    s = clean(v)
    if not s:
        return None
    key = re.sub(r"[^0-9A-Za-z]", "", s).upper()
    # 太短的不敢当唯一标识（见过阵列卡把序列号截成 "0"）
    return key if len(key) >= 4 else None


def human_bytes(n):
    try:
        n = float(n)
    except (TypeError, ValueError):
        return "—"
    if n <= 0:
        return "—"
    for unit in ("B", "KB", "MB", "GB", "TB", "PB"):
        if n < 1024 or unit == "PB":
            return "%.1f %s" % (n, unit) if unit not in ("B", "KB") else "%d %s" % (n, unit)
        n /= 1024.0
    return "—"


# 时长档位的中文名。报告里显示中文，meta.json 里存的仍是英文 key
# （屏幕上是英文，两边靠这张表对上）。认不出来的档位原样显示，不吞掉。
PROFILE_TEXT = {
    "QUICK":     "快速",
    "STANDARD":  "标准",
    "EXTENDED":  "加长",
    "LONG":      "长测",
    "SOAK":      "深度",
    "ENDURANCE": "耐久",
    # 「仅导出报告」那一档没有时长可选，也就没有档位（见 factory-test.sh）
    "INVENTORY": "不做压测",
}


def profile_text(p):
    if not p:
        return None
    return PROFILE_TEXT.get(str(p).upper(), p)


# ============================================================ 本轮测试范围
#
# meta.json 里的 scope 取值和 lib/core.sh 的 scope_tag()/scope_runs() 一一对应：
#     full / cpu / mem / gpu / disk / info
#
# ⚠️ 屏幕上是英文（Linux 文本控制台显示不了中文），报告里是中文 ——
#    所以这张中文表只能长在这里。它和 shell 那边的键必须一一对得上，
#    tests/test-hw-checks.sh 有一条逐键对账钉着。
#
# ⚠️⚠️ **范围模式的报告绝不能看起来像"这台机器全测过了"。**
#    一台只测了 CPU 的机器和一台全量测过的机器，报告上打一样的绿色 PASS，
#    半年后没人分得清 —— 那比不做这个功能还糟。所以：
#      * 抬头那一行必须写明本轮范围
#      * 结论块下面紧跟一句"哪些部件本轮没有测"
#      * info 档不出 PASS 大字（见 build_html 里的 verdict 那一段）
SCOPE_CN = {
    "full": "全量老化测试",
    "cpu":  "CPU 专项测试",
    "mem":  "内存专项测试",
    "gpu":  "显卡专项测试",
    "disk": "硬盘专项测试",
    "info": "仅导出硬件信息",
}

# 每个范围"这一轮测了哪些部件"的一句话。写给读报告的人，不是写给代码的。
SCOPE_COVER = {
    "full": None,           # 全量：不需要额外解释
    "cpu":  "本轮只对 <b>CPU</b> 做了压力测试与专项验证。"
            "内存、硬盘、显卡未做老化测试，本报告不对这几项的可靠性作出结论。",
    "mem":  "本轮只对 <b>内存</b> 做了压力测试与 ECC 复查。"
            "CPU、硬盘、显卡未做老化测试，本报告不对这几项的可靠性作出结论。",
    "gpu":  "本轮只对 <b>显卡</b> 做了压力测试与专项诊断。"
            "CPU、内存、硬盘未做老化测试，本报告不对这几项的可靠性作出结论。",
    "disk": "本轮只对 <b>硬盘</b> 做了压力测试与 SMART 复查。"
            "CPU、内存、显卡未做老化测试，本报告不对这几项的可靠性作出结论。",
    "info": "本轮<b>未进行任何老化压力测试</b>，只采集了硬件配置并做了配置核对。"
            "本报告是一份硬件配置清单，<b>不能作为出厂验收依据</b>。",
}


# ============================================================ 单项专测只留被测部件
#
# ⚠️⚠️ **单项专测是一把独立的工具，不是"全量报告删掉几行"。**
#
# 1.9.7 现场那份硬盘专项报告里有：逐路 CPU 频率与缓存、逐条内存明细、
# 整张网卡表、GPU、电源、PCIe 链路、平台关键设置、固件版本清单，还有一条
# 「内存混插 WARN」。客户拿到的是一份自称"本轮只对硬盘做了压力测试"、
# 却铺了满屏其它部件的报告 —— 他要的是一份硬盘测试单。
#
# 1.9.8 起的口径（用户 2026-08-11 拍板）：**照采不照报**。
#   raw/ 和内部报告 INTERNAL_*.html 一个字都不少（日后排查全靠它们），
#   交付报告只出「平台身份（整机 / CPU / 内存）+ 本轮被测的那个部件」。
#
# ⚠️⚠️ **WARN / FAIL 一条都不许藏**（见 build_html 里做过滤的那一行）。
#    藏掉 FAIL = 报告打着红色大字、底下却找不到任何理由；
#    藏掉 WARN = 一台有真实告警的机器拿着一份干净的专项报告出厂。
#    范围裁掉的是"没话说的行"和整块的清单表格，不是"这台机器有什么毛病"。
#    tests/test-report-render.sh 有成对断言、mutate.sh 里 scope-filter-hides-bad 守着。
# ⚠️ 这张名单管的是 **PASS / SKIP 那些"没话说的行"**。WARN 和 FAIL 不看它，
#    一条都不藏 —— 判据写在 build_html 里做过滤的那一行，不在这张表上。
SCOPE_KEEP_ALWAYS = frozenset((
    "collect_system",       # 硬件信息采集：整块硬件清单的来源，任何范围都要
    "check_virtual_dev",    # 运行环境核对：说明报告里的数据取自实机，一行
    "scope_target_missing", # 「本轮测试未执行」，藏了就没人知道这轮为什么是红的
))
SCOPE_KEEP = {
    "cpu":  frozenset(("verify_throttle", "verify_ecc")),
    "mem":  frozenset(("verify_ecc", "check_mem_cap", "check_dimm_uniform")),
    "gpu":  frozenset(("gpu_detect", "check_gpu_uniform", "check_gpu_ecc",
                       "check_gpu_ecc_aggregate", "check_gpu_remap",
                       "check_gpu_load", "verify_gpu_adapter")),
    "disk": frozenset(("collect_disk", "collect_raid", "check_disk_uniform",
                       "verify_smart", "verify_disk_temp", "verify_disk_selftest")),
}
# 这三类**只在范围里才会跑**（core.sh 的 scope_runs 管着），所以一律留。
# 白名单里再逐条列一遍，只会在以后加新判定时漏登记 —— 而漏登记的后果是
# 那一项从专项报告里静悄悄消失，没有任何人会发现。
SCOPE_KEEP_PREFIXES = ("bench_", "stress_", "validate_")


def scope_row_kept(scope, rid):
    """这条判定要不要出现在**专项**交付报告里。full / info 一律 True。"""
    if scope not in SCOPE_KEEP:
        return True
    rid = str(rid or "")
    return (rid in SCOPE_KEEP_ALWAYS
            or rid in SCOPE_KEEP[scope]
            or rid.startswith(SCOPE_KEEP_PREFIXES))


def scope_of(meta):
    """meta.json 里的 scope。老的 run-dir 没有这个字段，一律当全量。

    ⚠️ 默认必须是 full：1.9.4 以前的报告目录里没有 scope，而它们确实是
       全量跑出来的。默认成别的值会把历史报告全部重新解释一遍。
    """
    s = str((meta or {}).get("scope") or "full").lower()
    return s if s in SCOPE_CN else "full"


def scope_cn(meta):
    return SCOPE_CN[scope_of(meta)]


def fmt_dur(sec):
    try:
        sec = int(sec)
    except (TypeError, ValueError):
        return "—"
    h, m, s = sec // 3600, sec % 3600 // 60, sec % 60
    if h:
        return "%d小时%d分%d秒" % (h, m, s)
    if m:
        return "%d分%d秒" % (m, s)
    return "%d秒" % s


# ============================================================ dmidecode 解析

_BARE_DMI_TYPES = frozenset((
    "System Information", "Base Board Information", "BIOS Information",
    "Chassis Information", "Processor Information", "Memory Device",
    "System Power Supply",
))


def parse_dmidecode(text):
    """返回 [{'type': 'Memory Device', 'props': {...}}, ...]"""
    blocks = []
    cur = None
    expect_type = False
    for raw in text.splitlines():
        if raw.startswith("Handle "):
            cur = {"type": None, "props": OrderedDict()}
            blocks.append(cur)
            expect_type = True
            continue
        stripped = raw.strip()
        if not raw.startswith(("\t", " ")) and stripped in _BARE_DMI_TYPES:
            if cur is not None and expect_type:
                cur["type"] = stripped
                expect_type = False
            else:
                cur = {"type": stripped, "props": OrderedDict()}
                blocks.append(cur)
                expect_type = False
            continue
        if cur is None:
            continue
        if expect_type:
            if stripped:
                cur["type"] = stripped
                expect_type = False
            continue
        if raw.startswith(("\t", " ")) and ":" in raw:
            k, _, v = stripped.partition(":")
            cur["props"][k.strip()] = v.strip()
    return blocks


def dmi_blocks(blocks, typename):
    return [b for b in blocks if b["type"] == typename]


def dmi_first(blocks, typename):
    got = dmi_blocks(blocks, typename)
    return got[0]["props"] if got else {}


# ============================================================ SVG 折线图

PALETTE = ["#2f6fd0", "#d9534f", "#5cb85c", "#f0ad4e", "#8e5bd0",
           "#00a2b3", "#e0669a", "#7a8b99"]


def svg_line_chart(series, y_label="", y_suffix="", width=880, height=280,
                   y_min=None, y_max=None, lang="zh", escape=E):
    """
    series: [(label, [数值, ...]), ...]  —— x 轴按采样序号等距
    返回一段 <svg>，纯手写，不依赖任何图表库。
    """
    series = [(lab, [v for v in vals if v is not None]) for lab, vals in series]
    series = [(lab, vals) for lab, vals in series if len(vals) >= 2]
    if not series:
        return '<p class="muted">%s</p>' % ("(No sample data)" if lang == "en" else "（无采样数据）")

    # 先排好图例行，把 pad_t 留足，彻底避免 8 卡多行图例压住曲线顶部或向右溢出。
    pad_l, pad_r, pad_b = 70, 16, 34
    plot_w = width - pad_l - pad_r

    def _est_px(s):
        return sum(11.2 if ord(ch) > 127 else 6.6 for ch in s)

    leg_items = []
    for idx, (label, vals) in enumerate(series):
        color = PALETTE[idx % len(PALETTE)]
        peak = max(vals)
        txt = ("%s (Peak %.0f%s)" if lang == "en" else "%s (峰值 %.0f%s)") % (label, peak, y_suffix)
        leg_items.append((color, txt, 16 + max(72.0, _est_px(txt) + 14)))

    leg_rows = [[]]
    cur_x = 0.0
    for item in leg_items:
        w_it = item[2]
        if leg_rows[-1] and cur_x + w_it > plot_w:
            leg_rows.append([])
            cur_x = 0.0
        leg_rows[-1].append((cur_x, item[0], item[1]))
        cur_x += w_it

    leg_h = len(leg_rows) * 16
    pad_t = 14 + leg_h + 12
    height = max(height, pad_t + 195 + pad_b)
    plot_h = height - pad_t - pad_b

    all_vals = [v for _, vals in series for v in vals]
    lo = min(all_vals) if y_min is None else y_min
    hi = max(all_vals) if y_max is None else y_max
    if hi - lo < 1e-6:
        hi = lo + 1
    span = hi - lo
    lo -= span * 0.08
    hi += span * 0.08
    if lo < 0 and min(all_vals) >= 0:
        lo = 0

    n_max = max(len(v) for _, v in series)

    def px(i, n):
        return pad_l + (plot_w * i / max(1, n - 1))

    def py(v):
        return pad_t + plot_h - (plot_h * (v - lo) / (hi - lo))

    parts = ['<svg class="chart" viewBox="0 0 %d %d" '
             'preserveAspectRatio="xMidYMid meet" role="img">' % (width, height)]

    # ⚠️ 颜色和字号必须写成 SVG 的**呈现属性**，不能只靠外部 CSS 的 .grid/.axis。
    #
    # 浏览器会把外部样式表级联进内联 SVG，所以只写 CSS 时 HTML 看着是好的；
    # 但 PDF 渲染器（WeasyPrint）不会 —— 它直接丢掉 `fill:`/`stroke:` 这类规则
    # （转换时会打 "Ignored fill:#8a9099"），于是刻度文字退回默认字号 16px，
    # 一下子撑爆 pad_l 预留的宽度，最左边被裁掉半个字。
    # 写成属性，两边都对；CSS 里那几条留着不冲突（属性优先级更低，但值一样）。
    GRID = 'stroke="#cbd5e1" stroke-width="1" stroke-dasharray="3,3"'
    AXIS = 'font-size="11" fill="#64748b" font-family="sans-serif"'

    # 网格 + Y 轴刻度
    for i in range(5):
        v = lo + (hi - lo) * i / 4.0
        y = py(v)
        parts.append('<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" class="grid" %s/>'
                     % (pad_l, y, width - pad_r, y, GRID))
        parts.append('<text x="%.1f" y="%.1f" class="axis" %s text-anchor="end">%s%s</text>'
                     % (pad_l - 8, y + 4, AXIS,
                        ("%.0f" % v) if abs(v) >= 10 else ("%.1f" % v), y_suffix))

    # X 轴标注（起止）
    parts.append('<text x="%.1f" y="%.1f" class="axis" %s>%s</text>'
                 % (pad_l, height - 10, AXIS, "Start" if lang == "en" else "采样开始"))
    parts.append('<text x="%.1f" y="%.1f" class="axis" %s text-anchor="end">%s</text>'
                 % (width - pad_r, height - 10, AXIS, "End" if lang == "en" else "采样结束"))
    if y_label:
        parts.append('<text x="6" y="12" class="axis" %s>%s</text>' % (AXIS, E(y_label)))

    for idx, (label, vals) in enumerate(series):
        color = PALETTE[idx % len(PALETTE)]
        pts = " ".join("%.1f,%.1f" % (px(i, len(vals)), py(v)) for i, v in enumerate(vals))
        parts.append('<polyline points="%s" fill="none" stroke="%s" stroke-width="2" '
                     'stroke-linejoin="round"/>' % (pts, color))
        # Peak callout dot & label
        peak_i = max(range(len(vals)), key=lambda i: vals[i])
        peak_v = vals[peak_i]
        cx, cy = px(peak_i, len(vals)), py(peak_v)
        parts.append('<circle cx="%.1f" cy="%.1f" r="3.5" fill="%s" stroke="#fff" stroke-width="1.2"/>'
                     % (cx, cy, color))
        anchor = "end" if cx > width - 80 else "start"
        tx = cx - 6 if anchor == "end" else cx + 6
        ty = max(pad_t + 12, cy - 6)
        pv_txt = ("%.0f" % peak_v) if abs(peak_v) >= 10 else ("%.1f" % peak_v)
        parts.append('<text x="%.1f" y="%.1f" text-anchor="%s" font-size="10.5" font-weight="700" '
                     'fill="%s" font-family="sans-serif">%s%s</text>'
                     % (tx, ty, anchor, color, pv_txt, y_suffix))

    # 图例（位于绘图区上方预留带内，绝不压曲线、不超右边距）
    for r_i, r_items in enumerate(leg_rows):
        ly = 12 + r_i * 16
        for ox, color, txt in r_items:
            lx = pad_l + ox
            parts.append('<rect x="%.1f" y="%.1f" width="10" height="10" rx="2" fill="%s"/>'
                         % (lx, ly, color))
            parts.append('<text x="%.1f" y="%.1f" class="legend" '
                         'font-size="11" fill="#1e293b" font-family="sans-serif">%s</text>'
                         % (lx + 14, ly + 9, escape(txt)))

    parts.append("</svg>")
    return "".join(parts)


# ============================================================ 采集数据装配

class Data(object):
    def __init__(self, run_dir):
        self.run_dir = run_dir
        self.raw = os.path.join(run_dir, "raw")
        self.meta = read_json(os.path.join(run_dir, "meta.json"))
        self.manifest = read_json(os.path.join(run_dir, "run_manifest.json"))
        self.inventory = read_json(os.path.join(self.raw, "inventory.json"))
        self.results = read_jsonl(os.path.join(run_dir, "results.jsonl"))
        self.metrics = read_jsonl(os.path.join(run_dir, "metrics.jsonl"))
        dmi_text = read_text(os.path.join(self.raw, "dmidecode.txt"))
        if not dmi_text.strip():
            parts = [
                read_text(os.path.join(self.raw, fn))
                for fn in ("dmidecode-system.txt", "dmidecode-cpu.txt",
                           "dmidecode-memory.txt", "dmidecode-psu.txt")
            ]
            dmi_text = "\n\n".join(p for p in parts if p.strip())
        self.dmi = parse_dmidecode(dmi_text)
        self._sensors = None

    def share_url(self):
        url = str(self.meta.get("share_url") or self.manifest.get("share_url") or "").strip()
        return url if url.startswith(("https://", "http://")) else ""

    def fru_system_serial(self):
        txt = read_text(self.rawpath("ipmi-fru.txt"))
        if not txt:
            return None
        for blk in re.split(r"(?im)^\s*FRU Device Description\s*:\s*", txt)[1:]:
            head = blk.splitlines()[0].lower() if blk.splitlines() else ""
            if "psu" in head or "power" in head:
                continue
            for key in ("Product Serial", "Board Serial"):
                m = re.search(r"^\s*%s\s*:\s*(.+)$" % re.escape(key), blk, re.M)
                if m:
                    s = clean_machine_serial(m.group(1))
                    if s:
                        return s
        return None

    def rawpath(self, *p):
        return os.path.join(self.raw, *p)

    # ---------- IPMI 传感器 ----------
    # BMC 传感器表的输出 -> {传感器名(小写): (读数, 单位)}
    # （说明写成 # 注释而不是 docstring：那条"文案里不许出现工具名"的守卫
    #  用 "[^"]*" 抠字符串，会把三引号 docstring 整块当成一个字符串扫，
    #  里面同时有中文和工具名就误报。见 test-hw-checks.sh 里的说明。）
    def ipmi_sensors(self):
        if self._sensors is None:
            d = {}
            for line in read_text(self.rawpath("ipmi-sensors.txt")).splitlines():
                parts = [p.strip() for p in line.split("|")]
                if len(parts) >= 2 and parts[0]:
                    unit = parts[2].lower() if len(parts) >= 3 else ""
                    d.setdefault(parts[0].lower(), (parts[1], unit))
            self._sensors = d
        return self._sensors

    def bmc_ip(self):
        txt = read_text(self.rawpath("deep", "ipmi-lan.txt"))
        if not txt:
            return None
        m = re.search(r"^\s*IP Address\s*:\s*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)", txt, re.M)
        if m and m.group(1) not in ("0.0.0.0", "255.255.255.255"):
            return m.group(1)
        return None

    def _pci_vv_blocks(self):
        if getattr(self, "_vv_cache", None) is not None:
            return self._vv_cache
        blocks = {}
        cur_bdf, buf = None, []
        for line in read_text(self.rawpath("lspci-vv.txt")).splitlines():
            m = re.match(r"^(?:[0-9a-f]{4}:)?([0-9a-f]{2}:[0-9a-f]{2}\.[0-7])\s", line, re.I)
            if m and not line.startswith(("\t", " ")):
                if cur_bdf:
                    blocks[cur_bdf] = "\n".join(buf)
                cur_bdf = m.group(1).lower()
                buf = [line]
            elif cur_bdf is not None:
                buf.append(line)
        if cur_bdf:
            blocks[cur_bdf] = "\n".join(buf)
        self._vv_cache = blocks
        return blocks

    def pci_vpd_serial(self, bdf):
        if not bdf:
            return None
        key = re.sub(r"^[0-9a-f]{4}:", "", str(bdf).lower())
        blk = self._pci_vv_blocks().get(key) or ""
        m = re.search(r"\[SN\]\s*Serial number:\s*(.+)", blk, re.I)
        return clean(m.group(1)) if m else None

    def pci_link_text(self, bdf):
        if not bdf:
            return None
        key = re.sub(r"^[0-9a-f]{4}:", "", str(bdf).lower())
        blk = self._pci_vv_blocks().get(key) or ""
        if not blk:
            return None
        cap_m = re.search(r"LnkCap:[^\n]*Speed\s+([0-9.]+GT/s)[^\n]*Width\s+(x\d+)", blk)
        sta_m = re.search(r"LnkSta:[^\n]*Speed\s+([0-9.]+GT/s)[^\n]*Width\s+(x\d+)", blk)
        if sta_m and cap_m:
            return "%s %s (额定 %s %s)" % (sta_m.group(1), sta_m.group(2), cap_m.group(1), cap_m.group(2))
        if sta_m:
            return "%s %s" % (sta_m.group(1), sta_m.group(2))
        if cap_m:
            return "额定 %s %s" % (cap_m.group(1), cap_m.group(2))
        return None

    def nvme_fw_map(self):
        out = {}
        j = read_json(self.rawpath("nvme-list.json"), {})
        for dev in (j.get("Devices") or []):
            dp = dev.get("DevicePath") or ""
            fw = clean(dev.get("Firmware"))
            if dp and fw:
                out[os.path.basename(dp)] = fw
        ddir = self.rawpath("deep")
        if os.path.isdir(ddir):
            for fn in os.listdir(ddir):
                m = re.match(r"^nvme-id-ctrl-(.+)\.txt$", fn)
                if not m:
                    continue
                txt = read_text(os.path.join(ddir, fn))
                mf = re.search(r"^\s*fr\s*:\s*(.+)$", txt, re.M | re.I)
                if mf and clean(mf.group(1)):
                    out.setdefault(m.group(1), clean(mf.group(1)))
        return out

    def nic_mac_map(self):
        out, cur = {}, None
        for line in read_text(self.rawpath("nic-summary.txt")).splitlines():
            m = re.match(r"^=====\s*(\S+)\s*=====", line)
            if m:
                cur = m.group(1)
                continue
            if cur:
                mm = re.search(r"^\s*(?:MAC|Address)\s*:\s*([0-9a-f]{2}(?::[0-9a-f]{2}){5})", line, re.I)
                if mm:
                    out[cur] = mm.group(1).lower()
        cur = None
        for line in read_text(self.rawpath("deep", "ip-link-detail.txt")).splitlines():
            m = re.match(r"^\d+:\s*([^:@]+)", line)
            if m:
                cur = m.group(1).strip()
                continue
            if cur and cur not in out:
                mm = re.search(r"link/ether\s+([0-9a-f]{2}(?::[0-9a-f]{2}){5})", line, re.I)
                if mm:
                    out[cur] = mm.group(1).lower()
        return out

    def system(self):
        sysinfo = dmi_first(self.dmi, "System Information")
        board = dmi_first(self.dmi, "Base Board Information")
        bios = dmi_first(self.dmi, "BIOS Information")
        chassis = dmi_first(self.dmi, "Chassis Information")
        fru_sn = self.fru_system_serial()
        raw_sys_sn = clean_machine_serial(sysinfo.get("Serial Number"))
        raw_brd_sn = clean_machine_serial(board.get("Serial Number"))
        raw_chs_sn = clean_machine_serial(chassis.get("Serial Number"))
        serial = (
            raw_sys_sn
            or clean_machine_serial(self.meta.get("serial"))
            or raw_brd_sn
            or fru_sn
            or clean_machine_serial(self.meta.get("serial"))
            or ("BIOS 未填写" if (sysinfo and not raw_sys_sn) else None)
        )
        out = OrderedDict([
            ("整机厂商", clean(sysinfo.get("Manufacturer"))),
            ("整机型号", clean(sysinfo.get("Product Name"))),
            ("整机序列号", serial),
            ("主板厂商", clean(board.get("Manufacturer"))),
            ("主板型号", clean(board.get("Product Name"))),
            ("主板序列号", raw_brd_sn or ("BIOS 未填写" if board else None)),
        ])
        if raw_chs_sn:
            out["机箱序列号"] = raw_chs_sn
        if fru_sn and fru_sn != serial:
            out["FRU 序列号"] = fru_sn
        bmc_addr = self.bmc_ip()
        if bmc_addr:
            out["BMC IP"] = bmc_addr
        out["机箱类型"] = clean(chassis.get("Type"))
        out["BIOS 厂商"] = clean(bios.get("Vendor"))
        out["BIOS 版本"] = clean(bios.get("Version"))
        out["BIOS 日期"] = clean(bios.get("Release Date"))
        return out

    # ---------- CPU ----------
    def cpus(self):
        out = []
        for b in dmi_blocks(self.dmi, "Processor Information"):
            p = b["props"]
            status = p.get("Status", "")
            if "Unpopulated" in status or not clean(p.get("Version")):
                continue
            out.append(OrderedDict([
                ("插槽", clean(p.get("Socket Designation"))),
                ("型号", clean(p.get("Version"))),
                ("厂商", clean(p.get("Manufacturer"))),
                ("物理核心", clean(p.get("Core Count"))),
                ("线程数", clean(p.get("Thread Count"))),
                ("最大频率", clean(p.get("Max Speed"))),
                ("当前频率", clean(p.get("Current Speed"))),
                ("状态", dmi_status_cn(status)),
            ]))
        if not out:
            cs = self.cpu_summary()
            model = clean(cs.get("Model name"))
            if model:
                try:
                    n_sock = max(1, int(cs.get("Socket(s)") or 1))
                except (TypeError, ValueError):
                    n_sock = 1
                cps = clean(cs.get("Core(s) per socket"))
                tps = clean(cs.get("Thread(s) per core"))
                threads = None
                if cps and tps and cps.isdigit() and tps.isdigit():
                    threads = str(int(cps) * int(tps))
                for idx in range(n_sock):
                    out.append(OrderedDict([
                        ("插槽", "CPU%d" % idx),
                        ("型号", model),
                        ("厂商", clean(cs.get("Vendor ID"))),
                        ("物理核心", cps),
                        ("线程数", threads),
                        ("最大频率", clean(cs.get("CPU max MHz"))),
                        ("当前频率", clean(cs.get("CPU MHz"))),
                        ("状态", "已启用"),
                    ]))
        return out

    def cpu_summary(self):
        lscpu = read_json(self.rawpath("lscpu.json"))
        d = {}
        for item in (lscpu.get("lscpu") or []):
            f = item.get("field", "").rstrip(":")
            d[f] = item.get("data")
        if not d:
            for line in read_text(self.rawpath("lscpu.txt")).splitlines():
                if ":" in line:
                    k, _, v = line.partition(":")
                    d.setdefault(k.strip(), v.strip())
        return d

    def cpu_power_limit_text(self, lang="zh"):
        limits = self.inventory.get("cpu_power_limits") or []
        if not limits:
            return None
        watts = [x.get("watts") for x in limits if isinstance(x, dict) and x.get("watts")]
        if not watts:
            return None
        tdp_known = any(isinstance(x, dict) and x.get("tdp_w") for x in limits)
        uniq = sorted({int(round(float(w))) for w in watts})
        val = " / ".join("%d W" % w for w in uniq)
        if tdp_known:
            return ("%s (per socket TDP)" if lang == "en" else "%s（每路功耗上限 / TDP）") % val
        return ("%s (configured PL1)" if lang == "en" else "%s（当前配置功耗上限 PL1）") % val

    # ---------- 内存 ----------
    def dimms(self):
        out = []
        for b in dmi_blocks(self.dmi, "Memory Device"):
            p = b["props"]
            size = p.get("Size", "")
            if not size or "No Module" in size or size.lower() == "unknown":
                continue
            out.append(OrderedDict([
                ("插槽位置", clean(p.get("Locator"))),
                ("容量", clean(size)),
                ("类型", clean(p.get("Type"))),
                ("频率", clean(p.get("Configured Memory Speed")) or clean(p.get("Speed"))),
                ("厂商", clean(p.get("Manufacturer"))),
                ("颗粒/型号", clean(p.get("Part Number"))),
                ("序列号", clean(p.get("Serial Number"))),
                ("Rank", clean(p.get("Rank"))),
            ]))
        return out

    def dimm_slots_total(self):
        return len(dmi_blocks(self.dmi, "Memory Device"))

    def mem_capacity(self):
        """(装机容量MB, 系统识别MB)。取不到的那一项给 0。

        装机容量只累加 DMI 内存设备的 Size 字段。注意不能顺手把 DDR5 多打的
        "Volatile Size" 也加进来，否则容量翻倍。
        """
        installed = 0
        for b in dmi_blocks(self.dmi, "Memory Device"):
            size = (b["props"].get("Size") or "").strip()
            m = re.match(r"^(\d+)\s*(GB|MB|TB)$", size, re.I)
            if not m:
                continue
            n, unit = int(m.group(1)), m.group(2).upper()
            installed += n * {"MB": 1, "GB": 1024, "TB": 1048576}[unit]

        visible = 0
        m = re.search(r"^MemTotal:\s+(\d+)\s*kB", read_text(self.rawpath("meminfo.txt")), re.M)
        if m:
            visible = int(m.group(1)) // 1024
        return installed, visible

    # ---------- 电源 ----------
    def psu_ac_state(self, idx):
        """BMC 的输入电压/功率传感器 -> 这一路有没有进电。

        比 DMI 的 Status 可信：DMI 的 "Present, Critical" 既可能是没插电源线，
        也可能是模块真坏了，光看它分不出来。
        """
        prefix = r"^psu?_?\s*%s[\s_-]*" % re.escape(str(idx))
        voltage = r"(vin|ac[_ ]?in|input[_ ]?volt)"
        for kind in (voltage, r"(pin|input[_ ]?powe|ac[_ ]?in)"):
            pat = re.compile(prefix + kind)
            for name, (val, unit) in self.ipmi_sensors().items():
                if not pat.match(name):
                    continue
                if kind == voltage and (unit in ("watts", "amps") or re.search(r"pwr|pow|watt|curr", name)):
                    continue
                try:
                    return "正常" if float(val) > 1 else "未接入"
                except ValueError:
                    return "未接入"      # na / no reading = 这个模块没在工作
        return None

    def psu_ac_state_sdr(self, idx):
        """第二个来源：BMC 的**离散量**电源状态传感器（`ipmi-sdr.txt`）。

        不是所有 BMC 都有 `PSU1_Vin` 这种数值传感器。Supermicro X11DPG-QT
        只有离散量，1.8.2 的报告里「交流输入」那一列因此整列是破折号 ——
        而 sdr 里其实一直写着答案：

            PSU1_Status | BFh | ok | 10.8  | Presence detected, Failure detected, Power Supply AC lost
            PS1 Status  | C4h | ok | 10.92 | Presence detected
            PSU3_Status | 57h | ns | 10.24 | No Reading

        最后一栏是 IPMI Power Supply（传感器类型 08h）已置位的事件位。
        判读规则和 lib/collect.sh 的 psu_ac_state_sdr **必须一致**，
        那边的注释写了为什么是这个顺序（简单说：先看 "lost"，
        别拿 out-of-range 当判据 —— offset 5 明写着 "but present"；
        整串子串匹配，别按逗号切 —— offset 5 的名字自带逗号）。
        """
        pat = re.compile(r"^(psu|ps)_?\s*%s[\s_-]*status\b" % re.escape(str(idx)), re.I)
        for line in read_text(self.rawpath("ipmi-sdr.txt")).splitlines():
            cols = line.split("|")
            if len(cols) < 2 or not pat.match(cols[0].strip()):
                continue
            st = cols[-1].strip().lower()
            if "lost" in st:
                return "未接入"
            if "presence detected" in st:
                return "正常"
            return None                      # No Reading / Disabled = 读不到
        return None

    def psu_ac_state_any(self, idx):
        """数值传感器优先（那是直接量出来的），读不到才退到离散量。"""
        if idx is None:
            return None
        v = self.psu_ac_state(idx)
        if v is None:
            v = self.psu_ac_state_sdr(idx)
        if v is not None:
            return v
        # 输出负载只能补缺，不能盖过明确的交流输入丢失事件。
        pat_out = re.compile(r"^(psu|ps)_?\s*%s[\s_-]*(pout|out)" % re.escape(str(idx)))
        for name, (val, _) in self.ipmi_sensors().items():
            if not pat_out.match(name):
                continue
            try:
                if float(val) > 1:
                    return "正常"
            except ValueError:
                pass
        return None

    # 空的电源位，BIOS 照样报 `Present, OK` —— 6530 那台的 PSU4 就是：
    # 厂商/型号/序列号全是 "To Be Filled By O.E.M."、额定功率 0 W，状态却写着在位。
    # 列进表里客户一数电源就发现对不上（判定那边 lib/collect.sh 的
    # dmi_psu_list 用的是同一条规则，两边口径必须一致）。
    #
    # 三个条件**同时**成立才算幽灵，缺一不可（每条都对着一种会误杀真电源的写法）：
    #   1. Max Power Capacity 那行**显式存在**且值为 0
    #      —— 有些 BIOS 对真电源也不填额定功率，字段缺失不能当 0
    #   2. 身份字段（厂商/型号/序列号）**至少存在一个**
    #      —— 最小 DMI 只有 Location + Status，那是 BIOS 懒，不是空槽位
    #   3. 存在的身份字段**全是占位符**
    #      —— 同一台的 PSU3 厂商是占位符，但序列号和 2700W 都是真的
    #
    # ⚠️⚠️ **外加一条一票否决：BMC 说这一路进了电，就一定是真电源。**（1.9.4）
    #    上面三条只看得到 DMI。1.9.3 那台 6530 的 PSU4 三条全中，
    #    可 `ipmitool sdr` 上白纸黑字写着 `PSU4_Vin 220 Volts / PSU4_Pout 130 Watts`
    #    —— 那是一路正在给整机供电的真电源，只是 BIOS 没填它那一格。
    #    误杀的后果是三处口径全错：报告 1.8 电源表少一行、判定文案写「共 3 个在位」、
    #    而现场配置核对屏打的是「PSU 4/4 present」。
    #    判据和 report-policy 二-6 一致：**"读不出身份" ≠ "这个部件不存在"**。
    #    lib/collect.sh 的 psu_is_real 是同一条规则，两边必须一致。
    ID_KEYS = ("Manufacturer", "Name", "Model Part Number", "Serial Number")

    @staticmethod
    def psu_capacity(v):
        """DMI type 39 的 Max Power Capacity -> 能给客户看的额定功率，读不到就 None。

        这一格是 SMBIOS 里的一个 16 位整数。规范定义 `0x8000` 表示"未知"，
        dmidecode 遇到它会直接打 `Unknown`（走 clean() 就过滤掉了）。
        **但填 `0xFFFF` 的 BIOS 不在少数** —— Supermicro X11DPG-QT 就是，
        dmidecode 照实打成 `65535 W`，报告上于是写着「额定功率 65535 W」。
        那不是电源有 65 千瓦，那是 BIOS 这一格没填。

        判据不写死 65535，而是卡一个物理上说得通的区间：服务器电源额定
        几十瓦到几千瓦，一台机器上不会有 0 W 也不会有 10 kW 的模块。
        区间外的一律当"没读到"，宁可这一格空着，也不能让客户拿着一个
        荒唐的数字回来问。
        """
        s = clean(v)
        if not s:
            return None
        m = re.match(r"^\s*([0-9]+(?:\.[0-9]+)?)\s*W\s*$", s, re.I)
        if not m:
            return s                      # 不是"数字 + W"的写法，原样留着
        return s if 0 < float(m.group(1)) < 10000 else None

    @classmethod
    def _psu_is_phantom(cls, p):
        cap = p.get("Max Power Capacity")
        if cap is None:
            return False
        try:
            if float(re.sub(r"[^0-9.]", "", cap) or 0) > 0:
                return False
        except ValueError:
            return False
        present = [k for k in cls.ID_KEYS if k in p]
        if not present:
            return False
        return not any(clean(p.get(k)) for k in present)

    def _psu_fru_by_slot(self):
        by_num = {}
        for item in (self.inventory.get("psu") or []):
            if not isinstance(item, dict):
                continue
            slot = str(item.get("slot") or item.get("fru") or "")
            m = re.search(r"\d+", slot)
            if m:
                by_num.setdefault(m.group(0), dict(item))
        # Direct PSU*_FRU fallback from raw/ipmi-fru.txt
        fru_txt = read_text(self.rawpath("ipmi-fru.txt"))
        if fru_txt:
            for blk in re.split(r"(?im)^\s*FRU Device Description\s*:\s*", fru_txt)[1:]:
                head = blk.splitlines()[0] if blk.splitlines() else ""
                if not re.search(r"(?:psu|ps|power)", head, re.I):
                    continue
                m = re.search(r"\d+", head)
                if not m:
                    continue
                num = m.group(0)
                rec = by_num.setdefault(num, {"slot": "PS%s" % num})
                for fk, rk in (("Product Manufacturer", "manufacturer"),
                               ("Board Mfg", "manufacturer"),
                               ("Product Name", "model"),
                               ("Product Part Number", "part"),
                               ("Product Serial", "serial")):
                    if not clean(rec.get(rk)):
                        mf = re.search(r"^\s*%s\s*:\s*(.+)$" % re.escape(fk), blk, re.M)
                        if mf and clean(mf.group(1)):
                            rec[rk] = clean(mf.group(1))
        return by_num

    def psus(self):
        out = []
        fru_by_num = self._psu_fru_by_slot()
        # 与 collect.sh 的 psu_slot_list 一致，型号中的数字不能当槽位编号。
        slots = []
        for b in dmi_blocks(self.dmi, "System Power Supply"):
            p = b["props"]
            loc = clean(p.get("Location"))
            m = re.search(r"[0-9]+", loc or "")
            slots.append((p, loc, m.group(0) if m else None))
        reserved = {idx for _, _, idx in slots if idx is not None}
        bmc = {}
        for name in [*self.ipmi_sensors(), *read_text(self.rawpath("ipmi-sdr.txt")).splitlines()]:
            match = re.match(r"^\s*psu?_?\s*([0-9]+)", name, re.I)
            if match:
                bmc.setdefault(int(match[1]), match[1])
        available = (bmc[n] for n in sorted(bmc) if bmc[n] not in reserved)
        for p, loc, idx_key in slots:
            if idx_key is None:
                idx_key = next(available, None)
            if not loc and idx_key is not None:
                loc = "PSU%s" % idx_key
            fru = fru_by_num.get(idx_key) or {}
            # 幽灵槽位不列 —— 但 BMC 读到这一路进电或 FRU 有身份时它就不是幽灵
            has_fru_id = any(clean(fru.get(k)) for k in ("manufacturer", "model", "part", "serial"))
            if (self._psu_is_phantom(p)
                    and not has_fru_id
                    and self.psu_ac_state_any(idx_key) != "正常"):
                continue
            out.append(OrderedDict([
                ("位置", loc),
                ("厂商", clean(p.get("Manufacturer")) or clean(fru.get("manufacturer"))),
                ("型号", clean(p.get("Model Part Number")) or clean(p.get("Name"))
                 or clean(fru.get("part")) or clean(fru.get("model"))),
                ("序列号", clean(p.get("Serial Number")) or clean(fru.get("serial"))),
                ("额定功率", self.psu_capacity(p.get("Max Power Capacity"))),
                ("交流输入", self.psu_ac_state_any(idx_key)),
                ("状态", dmi_status_cn(p.get("Status"))),
            ]))
        if not out and fru_by_num:
            for idx_key, fru in sorted(fru_by_num.items()):
                out.append(OrderedDict([
                    ("位置", clean(fru.get("slot")) or ("PSU%s" % idx_key)),
                    ("厂商", clean(fru.get("manufacturer"))),
                    ("型号", clean(fru.get("part")) or clean(fru.get("model"))),
                    ("序列号", clean(fru.get("serial"))),
                    ("额定功率", None),
                    ("交流输入", self.psu_ac_state_any(idx_key)),
                    ("状态", None),
                ]))
        return out

    # ---------- 硬盘 ----------
    def raid_pd_keys(self):
        # 阵列卡后端物理盘的 SMART key -> [(逻辑盘或控制器名, 设备号, 完整前缀), ...]
        # 兼容 MegaRAID (*-pdN.norm.json) 以及 HBA/其它阵列卡 (*-cciss-N / *-areca-N / *-3ware-N)。
        d = self.rawpath("smart-pre")
        out = []
        if not os.path.isdir(d):
            return out
        for f in sorted(os.listdir(d)):
            m = re.match(r"^(.+)-pd(\d+)\.norm\.json$", f)
            if m:
                out.append((m.group(1), m.group(2)))
                continue
            m2 = re.match(r"^(.+-(?:cciss|areca|3ware))-(\d+)\.norm\.json$", f)
            if m2:
                out.append((m2.group(1), m2.group(2)))
        return out

    def disk_stress_ran(self):
        """现场这一轮到底跑没跑硬盘压测。

        99% 的情况下现场是跳过的（客户不让往盘里写破坏性数据），跳过时
        `stress_disk` / `verify_smart` 这两项以及所有和"硬盘压测"沾边的字段
        整个不进客户报告 —— 一行「SKIP 硬盘压力测试 现场选择跳过」只会让客户
        以为我们偷工减料，而跳过恰恰是客户自己的选择。

        判据取 results.jsonl 里 stress_disk 的真实状态，**不看 meta 的 budget**：
        老的 run-dir 里 disk_secs 可能是"候选时长"，跳过了也非零。
        """
        for r in self.results:
            if r.get("id") == "stress_disk":
                return r.get("status") != "SKIP"
        return False

    def disks(self, show_stress_col=True):
        lsblk = read_json(self.rawpath("lsblk.json"), {"blockdevices": []})

        # "本次压测" 只有在现场真的确认了破坏性写入之后才算数。
        # 0.3.0 及以前的 meta.json 会把"候选盘"也写进 disk_tested（哪怕最后跳过了），
        # 于是跳过压测的报告里这一列还是显示"是"，和下面 stress_disk 的 SKIP 打架。
        # 这里再用 disk_confirmed 卡一道，老的 run-dir 重新生成也能纠正过来。
        confirmed = str(self.meta.get("disk_confirmed")).strip().lower() in ("1", "true", "yes")
        tested = (self.meta.get("disk_tested") or "").split() if confirmed else []

        # KLBurn U 盘自己不算被测机器的硬件，不进清单。
        # 光看 lsblk 的 rm 标志不够——实测有些 USB 控制器下 rm 报的是 false，
        # 所以再用 tran==usb 和"数据分区所在的盘"两条线兜底。
        usb_parent = ""
        dp = self.meta.get("data_partition") or ""
        m = re.match(r"^/dev/(.+?)p?\d+$", dp)
        if m:
            usb_parent = m.group(1)

        out = []
        # 操作系统看得见的盘，按序列号记一份索引。
        #
        # 阵列卡跑 JBOD / 直通模式时，同一块物理盘**既有 /dev 节点、又能被阵列卡
        # 逐块读到**，于是下面那一圈会把它当成"阵列卡后面另一块盘"再列一次 ——
        # 1.7.8 现场就是这样：一块 FORESEE 128GB SSD（序列号 K48060R002933）
        # 在报告里出现了两行，客户看到的是"这台机器有两块盘"。
        #
        # RAID 模式下不会重复，那是因为操作系统看到的是**虚拟盘**（型号
        # AVAGO MR9361-16i，序列号是阵列卡自己编的），和后端物理盘本来就是
        # 两个不同的东西，两行都该在。所以判据只能是序列号，不能是"有没有阵列卡"。
        os_serial_row = {}
        nvme_fws = self.nvme_fw_map()
        # 后面挂着阵列卡物理盘的那些块设备名（smart 文件名形如 sda-pd0.norm.json）
        vd_names = set(vd for vd, _n in self.raid_pd_keys())
        for d in lsblk.get("blockdevices", []):
            if d.get("type") != "disk":
                continue
            name = d.get("name")
            path = d.get("path") or ("/dev/" + str(name))
            if d.get("rm") is True or d.get("hotplug") is True:
                continue
            if (d.get("tran") or "").lower() == "usb":
                continue
            if usb_parent and name == usb_parent:
                continue
            sm = read_json(self.rawpath("smart-pre", "%s.norm.json" % name), {})
            smp = read_json(self.rawpath("smart-post", "%s.norm.json" % name), {})
            # 这张表只列参与判定的字段。寿命类（通电时间/通电次数/累计读写量）
            # 不参与判定，完整数值在工程数据和内部报告里。
            # 盘好不好，看的是 SMART 健康状态和坏道计数压测前后有没有变化。
            # 这块"盘"其实是阵列卡做出来的逻辑盘（RAID 模式下操作系统看到的就是它）。
            #
            # 判据要两个条件同时成立，缺一不可：
            #   1) 它后面挂着阵列卡的物理盘
            #   2) 它自己读不出 SMART
            # 只看第 1 条会把 JBOD/直通的真盘也误判成逻辑盘 —— 直通时物理盘同样
            # 有 pd 文件，但它自己的 SMART 是读得出来的。
            is_vd = (name in vd_names) and (sm.get("smart_passed") is None)

            # 逻辑盘没有"转不转"，也没有自己的温度。
            # lsblk 对 MegaRAID 逻辑盘默认报 rota=1，照抄就会在报告上写"机械盘"——
            # 而它背后可能全是 SSD。温度那格同理，读出来的 0°C 是个假数。
            if is_vd:
                media = "阵列卡逻辑盘"
                temp = None
            else:
                media = "机械盘" if d.get("rota") else "固态盘"
                temp = (("%s°C" % smp.get("temperature_c"))
                        if smp.get("temperature_c") is not None else
                        (("%s°C" % sm.get("temperature_c"))
                         if sm.get("temperature_c") is not None else None))

            fw_3level = (
                clean(sm.get("firmware"))
                or clean(d.get("rev"))
                or nvme_fws.get(str(name or ""))
                or nvme_fws.get(re.sub(r"n\d+$", "", str(name or "")))
            )
            out.append(OrderedDict([
                ("设备", path),
                ("型号", clean(sm.get("model")) or clean(d.get("model"))),
                ("序列号", clean(sm.get("serial")) or clean(d.get("serial"))),
                ("固件", fw_3level),
                ("容量", human_bytes(d.get("size") or sm.get("capacity_bytes"))),
                ("接口", ("阵列卡" if is_vd else (d.get("tran") or "—"))),
                ("介质", media),
                ("当前温度", temp),
                ("SMART健康", "正常" if sm.get("smart_passed") is True
                    else ("异常" if sm.get("smart_passed") is False else None)),
            ]))
            # 没跑硬盘压测就整列不出现 —— 一列全是"否"等于在报告上写
            # "我们没测"，而那是客户自己选的，不该让他反过来怀疑我们
            if show_stress_col:
                out[-1]["本次压测"] = "是" if path in tested else "否"

            sn = disk_serial_key(out[-1]["序列号"])
            if sn:
                os_serial_row[sn] = out[-1]

        # 阵列卡后端的物理盘。它们没有自己的 /dev 节点，所以上面按 lsblk 那一圈
        # 扫不到 —— 但客户买的正是这些盘，报告里必须有。
        pd_files = set()
        for vd, n in self.raid_pd_keys():
            fname = "%s-pd%s.norm.json" % (vd, n)
            if not os.path.exists(self.rawpath("smart-pre", fname)):
                fname = "%s-%s.norm.json" % (vd, n)
            pd_files.add(fname)
            sm = read_json(self.rawpath("smart-pre", fname), {})
            smp = read_json(self.rawpath("smart-post", fname), {})
            if not sm:
                continue
            # 直通/JBOD：这块盘上面已经作为 /dev/sdX 列过了，不能再列一行。
            # 把已有那行的"接口"补成阵列卡直通即可 —— 客户既知道盘只有一块，
            # 也知道它是挂在阵列卡后面的。
            sn = disk_serial_key(clean(sm.get("serial")))
            if sn and sn in os_serial_row:
                os_serial_row[sn]["接口"] = "阵列卡直通"
                continue
            rota = sm.get("rotation_rate")
            out.append(OrderedDict([
                ("设备", "阵列卡 PD%s" % n),
                ("型号", clean(sm.get("model"))),
                ("序列号", clean(sm.get("serial"))),
                ("固件", clean(sm.get("firmware"))),
                ("容量", human_bytes(sm.get("capacity_bytes"))),
                ("接口", "阵列卡"),
                ("介质", "固态盘" if rota in (0, None) else "机械盘"),
                ("当前温度", ("%s°C" % smp.get("temperature_c"))
                    if smp.get("temperature_c") is not None else
                    (("%s°C" % sm.get("temperature_c")) if sm.get("temperature_c") is not None else None)),
                ("SMART健康", "正常" if sm.get("smart_passed") is True
                    else ("异常" if sm.get("smart_passed") is False else None)),
            ]))
            if show_stress_col:
                out[-1]["本次压测"] = "—"

        # 当缺少块设备快照时，从已采集的 SMART 摘要兜底还原硬盘列表，确保零信息丢失。
        if not out:
            spdir = self.rawpath("smart-pre")
            if os.path.isdir(spdir):
                for fn in sorted(os.listdir(spdir)):
                    if not fn.endswith(".norm.json") or fn in pd_files:
                        continue
                    dev_name = fn[:-len(".norm.json")]
                    sm = read_json(os.path.join(spdir, fn), {})
                    smp = read_json(self.rawpath("smart-post", fn), {})
                    if not sm:
                        continue
                    rota = sm.get("rotation_rate")
                    out.append(OrderedDict([
                        ("设备", "/dev/%s" % dev_name),
                        ("型号", clean(sm.get("model"))),
                        ("序列号", clean(sm.get("serial"))),
                        ("固件", clean(sm.get("firmware"))),
                        ("容量", human_bytes(sm.get("capacity_bytes"))),
                        ("接口", "—"),
                        ("介质", "固态盘" if rota in (0, None) else "机械盘"),
                        ("当前温度", ("%s°C" % smp.get("temperature_c"))
                            if smp.get("temperature_c") is not None else
                            (("%s°C" % sm.get("temperature_c")) if sm.get("temperature_c") is not None else None)),
                        ("SMART健康", "正常" if sm.get("smart_passed") is True
                            else ("异常" if sm.get("smart_passed") is False else None)),
                    ]))
                    if show_stress_col:
                        out[-1]["本次压测"] = "是" if ("/dev/" + dev_name) in tested else "否"
        return out

    # ---------- 网卡 ----------
    # lib/network.sh 写的单口测试结论 -> 报告里的中文。两边的关键字必须对齐。
    NIC_RESULT_TEXT = {
        "OK":         "已连通",
        "NO_LINK":    "未连接链路（未接网线）",
        "NO_DHCP":    "链路已连接，但未获取到 DHCP 地址",
        "NO_GATEWAY": "已获取地址，但 DHCP 未下发网关",
        "PING_FAIL":  "已获取地址，但 ping 网关不通",
        "NO_CLIENT":  "未测试（当前测试环境不具备该项检测条件）",
    }

    def virtual_nics(self):
        """管理控制器（BMC）通过 USB 塞进系统的虚拟网口，一律不参与判定。

        名单由采集阶段写在 nic-summary.txt 里（lib/collect.sh 的 collect_nic），
        判据在 lib/network.sh 的 net_iface_is_virtual —— 报告这边**不重新判**，
        两处各判一次迟早会不一致。
        """
        out, cur = set(), None
        for line in read_text(self.rawpath("nic-summary.txt")).splitlines():
            m = re.match(r"^=====\s*(\S+)\s*=====", line)
            if m:
                cur = m.group(1)
                continue
            if cur and re.match(r"^\s*Virtual\s*:\s*yes\s*$", line):
                out.add(cur)
        return out

    def nics(self):
        out = []
        nicdir = self.rawpath("nic")
        if not os.path.isdir(nicdir):
            return out
        virt = self.virtual_nics()
        macs = self.nic_mac_map()
        # 一个口有 -driver / -ethtool / -test / -ping / -dhcp 好几个文件，去重取口名
        names = sorted({f.rsplit("-", 1)[0] for f in os.listdir(nicdir)})
        for n in names:
            drv = read_text(os.path.join(nicdir, "%s-driver.txt" % n))
            eth = read_text(os.path.join(nicdir, "%s-ethtool.txt" % n))
            tst = read_text(os.path.join(nicdir, "%s-test.txt" % n))

            def grab(txt, key):
                m = re.search(r"^\s*%s\s*:\s*(.+)$" % re.escape(key), txt, re.M)
                v = m.group(1).strip() if m else None
                # 没插网线时 ethtool 打的是 "Unknown!" / "Unknown! (255)"，
                # 原样搬进客户报告像是采集出错，一律当没有这个值处理。
                if v is None or v.startswith("Unknown!") or v in ("-", "n/a"):
                    return None
                return v

            res = grab(tst, "Result")
            ping = grab(tst, "Ping")
            link = grab(eth, "Link detected")
            conn = None
            if n in virt:
                # ⚠️ 这个口**照列不照判**。它是 BMC 的带内管理通道，那头没有
                #    DHCP 服务器，永远拿不到网关 —— 1.9.7 之前它每台机器都会
                #    刷一条「网卡连通性 WARN」。列出来是因为现场看得到这个口，
                #    不列反而像我们漏采了。
                conn = "不参与判定（本机管理控制器提供的虚拟网口）"
            elif res is not None:
                conn = self.NIC_RESULT_TEXT.get(res, res)
                if ping:
                    conn = "%s（%s）" % (conn, ping)
            row = OrderedDict([
                ("接口名", n),
                ("型号", grab(drv, "model")),
                ("MAC 地址", macs.get(n)),
                ("驱动", grab(drv, "driver")),
                ("固件版本", nic_firmware_display(grab(drv, "firmware-version"))),
                ("总线地址", grab(drv, "bus-info")),
                ("协商速率", grab(eth, "Speed")),
                ("双工", grab(eth, "Duplex")),
                ("链路状态", "已连接" if link == "yes"
                    else ("未连接" if link == "no" else None)),
                ("IP 地址", grab(tst, "IPv4")),
                ("默认网关", grab(tst, "Gateway")),
                ("连通性测试", conn),
            ])
            out.append(row)
        if out and all(not r.get("MAC 地址") for r in out):
            for r in out:
                r.pop("MAC 地址", None)
        return out

    # ---------- 阵列卡 ----------
    RAID_PCI_RE = re.compile(r"RAID bus controller|Serial Attached SCSI|MegaRAID", re.I)

    def raid_pci_models(self):
        """lspci 里认到的阵列卡 / HBA -> [(BDF, 型号名), ...]，按 lspci 的顺序。

        **型号这一列必须有值。** 现场按报告备件、换卡，型号空着就可能装错。
        只要卡还在 PCI 总线上，这条路就一定拿得到名字 —— 不依赖任何厂商工具。
        """
        out = []
        for line in read_text(self.rawpath("lspci.txt")).splitlines():
            if not self.RAID_PCI_RE.search(line):
                continue
            m = re.match(r"^(?:[0-9a-f]{4}:)?([0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f])\s", line, re.I)
            bdf = (m.group(1).lower() if m else "")
            name = line.split(":", 2)[-1].strip()
            # 去掉尾巴上的 [1000:005d] (rev 02)：那串 ID 对客户没意义
            name = re.sub(r"\s*\[[0-9a-f]{4}:[0-9a-f]{4}\].*$", "", name, flags=re.I).strip()
            if name:
                out.append((bdf, name))
        return out

    # 厂商工具给的 `PCI Address = 00:28:00:00` -> lspci 的 `28:00.0`
    #
    # 四段是 域:总线:设备:功能，**总线那段是十六进制**（同一份输出里
    # `Bus Number = 40` 是十进制的 0x28，两边对得上）。多卡机器上靠它把
    # 控制器和 lspci 的条目一一对上，比按出现顺序配对可靠 ——
    # 顺序配对在「lspci 认到 2 张卡、工具只认得其中 1 张」时会串行。
    @staticmethod
    def _storcli_bdf(addr):
        if not addr:
            return ""
        p = [x.strip() for x in str(addr).split(":")]
        if len(p) != 4:
            return ""
        try:
            return "%s:%s.%d" % (p[1].lower(), p[2].lower(), int(p[3], 16))
        except ValueError:
            return ""

    # 某个控制器上配了几个逻辑盘。
    #
    # 「没配逻辑盘」和「读不到」是两回事，必须分开：前者是这台机器的事实
    # （卡跑直通/JBOD、盘直连就是这样），后者是我们没数据。
    # 读不到回 None，那一列留空 —— 别把"没查到"写成"没有"。
    #
    # ⚠️ 这段说明写成 # 注释而不是 docstring 是有原因的：
    #    tests/test-hw-checks.sh 的客户文案守卫用 `grep -oE '"[^"]*"'` 取引号串，
    #    三引号 docstring 会被当成一个巨大的字符串整块取出来，里面只要同时有
    #    中文和厂商工具名就会误报。docstring 进不了报告，但守卫看不出来。
    def raid_vd_of(self, cnum):
        txt = read_text(self.rawpath("storcli-vd.txt"))
        if not txt.strip():
            return None
        for block in re.split(r"\n(?=Controller\s*=\s*\d+\s*$)", txt, flags=re.M):
            m = re.search(r"^Controller\s*=\s*(\d+)\s*$", block, re.M)
            if not m or m.group(1) != cnum:
                continue
            if re.search(r"No VD'?s have been configured", block, re.I):
                return "未配置"
            n = len(re.findall(r"^\s*\d+/\d+\s+\S+", block, re.M))
            return ("%d 个" % n) if n else None
        return None

    # ---------- 硬盘背板（机框） ----------
    #
    # 只进内部报告，**不进交付报告**。
    # 理由是现场提的：这个数拿不准的时候宁可不写 —— 客户看到"4 盘位"
    # 而机器实际是 8 盘位（背板不上报、或者只挂了一半），会当成缺件。
    # 内部留档另说，回档查"这台当初什么背板"时这一条最值钱。
    #
    # 两条独立来源，都拿不到就是拿不到，绝不猜：
    #   1) 阵列卡自己报的机框：storcli /cX/eall show all -> Number of Slots
    #   2) SES 背板：sg_ses -p cf -> "number of possible elements"
    #      （元件类型是 "Array device slot" 那一项才是盘位）
    # 纯直连背板（没有 expander、也不带 SES 芯片）两条都问不出来，
    # 这种情况下返回空，报告那边写"未检测到"。
    def backplanes(self):
        out = []

        # ---- 来源 1：阵列卡机框 ----
        for fn in ("storcli-enclosure.txt", "raid/perccli64-enclosure.txt"):
            txt = read_text(self.rawpath(*fn.split("/")))
            if not txt.strip():
                continue
            # 按 "Enclosure /cX/eY :" 切块
            for block in re.split(r"\n(?=Enclosure\s+/c\d+/e\d+\s*:)", txt):
                mh = re.search(r"Enclosure\s+(/c(\d+)/e(\d+))\s*:", block)
                if not mh:
                    continue
                slots = re.search(r"^\s*Number of Slots\s*=\s*(\d+)", block, re.M)
                if not slots:
                    continue
                etype = re.search(r"^\s*Enclosure Type\s*=\s*(.+?)\s*$", block, re.M)
                vend = re.search(r"^\s*Vendor Identification\s*=\s*(.+?)\s*$", block, re.M)
                prod = re.search(r"^\s*Product Identification\s*=\s*(.+?)\s*$", block, re.M)
                pd = re.search(r"^\s*Number of PDs\s*=\s*(\d+)", block, re.M)
                out.append(OrderedDict([
                    ("背板", "控制器 %s / 机框 %s" % (mh.group(2), mh.group(3))),
                    ("盘位数", slots.group(1)),
                    ("在位硬盘", pd.group(1) if pd else None),
                    ("类型", clean(etype.group(1)) if etype else None),
                    ("厂商", clean(vend.group(1)) if vend else None),
                    ("型号", clean(prod.group(1)) if prod else None),
                    ("来源", "阵列卡"),
                ]))

        # ---- 来源 2：SES 背板 ----
        d = self.rawpath("deep")
        if os.path.isdir(d):
            for f in sorted(os.listdir(d)):
                if not f.startswith("sg_ses-cf-"):
                    continue
                txt = read_text(os.path.join(d, f))
                if not txt.strip():
                    continue
                # sg_ses -p cf 的元件行形如：
                #   Element type: Array device slot, subenclosure id: 0,
                #     number of possible elements: 12
                # 盘位只认 "Array device slot" / "Device slot" 两种类型，
                # 风扇、电源、温度传感器的数量不能混进来当盘位。
                slots = 0
                for m in re.finditer(
                        r"Element type:\s*(Array device slot|Device slot)\b"
                        r".*?number of possible elements:\s*(\d+)",
                        txt, re.S | re.I):
                    slots += int(m.group(2))
                if slots <= 0:
                    continue
                vend = re.search(r"vendor:\s*(.+?)\s*(?:product:|$)", txt, re.I | re.M)
                prod = re.search(r"product:\s*(.+?)\s*(?:rev:|$)", txt, re.I | re.M)
                out.append(OrderedDict([
                    ("背板", f[len("sg_ses-cf-"):].replace(".txt", "")),
                    ("盘位数", str(slots)),
                    ("在位硬盘", None),
                    ("类型", "SES"),
                    ("厂商", clean(vend.group(1)) if vend else None),
                    ("型号", clean(prod.group(1)) if prod else None),
                    ("来源", "SES"),
                ]))
        return out

    def backplane_summary(self):
        """把背板列表压成一句话：'12 盘位 x1'、'4 盘位 x3'。拿不到返回 None。"""
        bps = self.backplanes()
        if not bps:
            return None
        counts = OrderedDict()
        for b in bps:
            s = b.get("盘位数")
            if not s:
                continue
            counts[s] = counts.get(s, 0) + 1
        if not counts:
            return None
        return "、".join("%s 盘位 x%d" % (s, n) for s, n in counts.items())

    def raid(self):
        txt = read_text(self.rawpath("storcli-show.txt"))
        pci_models = self.raid_pci_models()
        pci_by_bdf = dict(pci_models)
        cards = []
        if txt:
            # 按 "Controller = N" 切块后逐字段取。
            # 不能用一条跨字段的大正则：storcli 输出里 Serial Number 出现在
            # Product Name 之前，顺序一变就整条匹配不上。
            seen = set()
            for block in re.split(r"\n(?=Controller\s*=\s*\d+\s*$)", txt, flags=re.M):
                mc = re.search(r"^Controller\s*=\s*(\d+)\s*$", block, re.M)
                if not mc:
                    continue

                def g(key, b=block):
                    m = re.search(r"^\s*%s\s*=\s*(.+?)\s*$" % re.escape(key), b, re.M)
                    return clean(m.group(1)) if m else None

                # 卡自己报的名字。Product Name 是正规商品名（OEM 卡上最准，
                # 比如 Dell 的 "PERC H730P Mini"）；有些固件只填 Model，
                # 而且填的是**人格/工作模式**而不是型号 —— 6530 那张 3108 自报的
                # 就是 "AVAGO JBOD"。所以它不能当唯一的型号来源。
                selfname = g("Product Name") or g("Model")
                serial = g("Serial Number")
                if not selfname and not serial:
                    continue          # storcli 输出顶部那个只有 Status 的块
                cnum = mc.group(1)
                key = (cnum, selfname or serial)
                if key in seen:
                    continue
                seen.add(key)

                # 固件版本：storcli 各版本键名不一样，长短两种都要认。
                # `/call show all` 的 Version 段用长键名（Firmware Package Build /
                # Firmware Version），`/cx show` 的紧凑输出用短键名（FW Package Build）。
                # 1.7.6 只认了短的，于是**真装了 storcli 的机器固件版本反而是空的** ——
                # raw/storcli-show.txt 里明明写着 24.21.0-0067，报告上是个破折号。
                fw = (g("Firmware Package Build") or g("FW Package Build")
                      or g("Firmware Version") or g("FW Version"))

                # 型号优先用 PCI 名（认得出、不会因为固件填了个模式名就变成 JBOD），
                # 拿不到才退回卡自报的。两个都留着，谁也不丢。
                bdf = self._storcli_bdf(g("PCI Address"))
                pci_name = pci_by_bdf.get(bdf)
                if not pci_name and len(cards) < len(pci_models):
                    pci_name = pci_models[len(cards)][1]   # 对不上地址时退回按顺序
                cards.append(OrderedDict([
                    ("控制器", "Controller %s" % cnum),
                    ("型号", pci_name or selfname),
                    ("控制器自报", selfname if selfname and selfname != pci_name else None),
                    ("序列号", serial),
                    ("固件版本", fw),
                    ("逻辑盘", self.raid_vd_of(cnum)),
                ]))
        if not cards:
            # 没有厂商工具、或者工具认不了这张卡（含卡本身是死的）—— 型号照样要有，
            # 走 PCI 那条路。「控制器」那格留空：这时候根本没有控制器编号可言，
            # 原先往里填的字面量 "PCI" 在客户眼里就是一格看不懂的英文，
            # 下面那圈会把整列去掉。
            for bdf, name in pci_models:
                vpd_sn = self.pci_vpd_serial(bdf)
                cards.append(OrderedDict([
                    ("控制器", None),
                    ("型号", name),
                    ("控制器自报", None),
                    ("序列号", vpd_sn or "未提供"),
                    ("固件版本", None),
                    ("逻辑盘", None),
                ]))

        # 「控制器」「控制器自报」「逻辑盘」是补充信息，一整列都空的时候整列去掉 ——
        # 一列破折号只会让人以为漏采了。核心三列（型号/序列号/固件版本）
        # 无论如何都留着：空着本身就是信息（"查过了，没有"）。
        for col in ("控制器", "控制器自报", "逻辑盘"):
            if cards and all(not c.get(col) for c in cards):
                for c in cards:
                    c.pop(col, None)
        return cards

    # ---------- GPU ----------
    def gpus(self):
        out = []
        managed_bdfs = []

        def norm_bdf(value):
            m = re.search(r"(?:[0-9A-Fa-f]{4,8}:)?([0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-7])",
                          value or "")
            return m.group(1).lower() if m else None

        delta_state = {}
        for line in read_text(self.rawpath("gpu-delta.txt")).splitlines():
            parts = line.strip().split("|")
            if len(parts) == 3:
                nb = norm_bdf(parts[0])
                if nb:
                    st, cause = parts[1], parts[2]
                    if st == "FAIL":
                        if "lost" in cause:
                            delta_state[nb] = "PCIe 总线掉线"
                        elif "gsp" in cause:
                            delta_state[nb] = "固件启动失败"
                        else:
                            delta_state[nb] = "适配器初始化失败"
                    elif st == "SKIP":
                        delta_state[nb] = "驱动版本不匹配"
                    elif st == "WARN":
                        delta_state[nb] = "初始化告警"
        mismatch_bdfs = set()
        for line in read_text(self.rawpath("gpu-driver-mismatch-bdfs.txt")).splitlines():
            nb = norm_bdf(line)
            if nb:
                mismatch_bdfs.add(nb)

        pci_rows = []
        for line in read_text(self.rawpath("gpu-lspci.txt")).splitlines():
            if not line.strip():
                continue
            parts = line.split(None, 1)
            bdf = norm_bdf(parts[0])
            description = parts[1] if len(parts) > 1 else ""
            description = description.partition(":")[2].strip() or description.strip()
            pci_rows.append((bdf, description))

        smi = read_text(self.rawpath("gpu-smi-full.txt"))
        if smi.strip():
            # nvidia-smi -q 的分卡段落
            chunks = re.split(r"\nGPU 00000000", smi)
            drv = re.search(r"Driver Version\s*:\s*(.+)", smi)
            drv = drv.group(1).strip() if drv else None
            for ch in chunks[1:]:
                bdf = norm_bdf(ch.splitlines()[0] if ch.splitlines() else "")

                def grab(key, b=ch):
                    m = re.search(r"^\s*%s\s*:\s*(.+)$" % re.escape(key), b, re.M)
                    v = m.group(1).strip() if m else None
                    return None if v in ("N/A", "Unknown Error") else v

                def grab_under(section, key, b=ch):
                    """nvidia-smi -q 里 Total / Max 这类键名重复出现在多个小节下，
                    必须限定在指定小节内取，否则会拿到别处的值。"""
                    m = re.search(r"^\s*%s\s*\n(?:.*\n)*?\s*%s\s*:\s*(.+)$"
                                  % (re.escape(section), re.escape(key)), b, re.M)
                    return m.group(1).strip() if m else None

                # 消费级 GeForce 卡没有序列号，nvidia-smi 给的是一个字面的 `0`
                # （只有数据中心卡才烧了真序列号）。印成「序列号 0」比空着更糟：
                # 客户会拿这个 0 去对货。全零一律当没读到。
                sn = grab("Serial Number")
                if sn is not None and not sn.strip("0 "):
                    sn = None

                out.append(OrderedDict([
                    ("型号", grab("Product Name")),
                    ("显存", grab_under("FB Memory Usage", "Total")),
                    ("序列号", sn),
                    ("BIOS版本", grab("VBIOS Version")),
                    ("驱动版本", drv),
                    ("PCIe最大代数", grab_under("PCIe Generation", "Max")),
                    # 卡上另外两处固件版本。验收单点名要"GPU 固件版本"时，
                    # 显示 BIOS 只是其中一处 —— GSP 是驱动加载后跑在卡上的
                    # 那颗微控制器的固件，InfoROM 是卡上那块记录板载信息的
                    # 存储的映像版本。两者都随卡走，同批次应当一致。
                    #
                    # ⚠️ 只取 nvidia-smi 真的给的这几样。验收单上那串
                    #    erot / hmc / pcie_retimer / nv_switch / main_switchboard
                    #    是 HGX 整机基板上的固件，要走 BMC 或厂商刷写工具才读得到，
                    #    PCIe 插卡的机器上压根没有这些部件 —— 读不到就是没有这几行，
                    #    绝不能凭空补一个"N/A"进固件清单让人以为读过了。
                    ("GSP固件", grab("GSP Firmware Version")),
                    ("InfoROM映像", grab_under("Inforom Version", "Image Version")),
                ]))
                managed_bdfs.append(bdf)

        if not out:
            for bdf, model in pci_rows:
                lnk = self.pci_link_text(bdf)
                row = OrderedDict([
                    ("型号", model), ("显存", "驱动未识别"), ("序列号", "驱动未识别"),
                    ("BIOS版本", "驱动未识别"), ("驱动版本", "驱动未识别"), ("PCIe链路", lnk),
                ])
                if bdf:
                    row["PCI地址"] = bdf
                    row["驱动状态"] = delta_state.get(bdf) or ("驱动版本不匹配" if bdf in mismatch_bdfs else "驱动未识别")
                out.append(row)
            return out

        missing = [(bdf, model) for bdf, model in pci_rows if bdf not in managed_bdfs]
        if missing or delta_state or mismatch_bdfs:
            for row, bdf in zip(out, managed_bdfs):
                row["PCI地址"] = bdf
                row["驱动状态"] = delta_state.get(bdf) or ("驱动版本不匹配" if bdf in mismatch_bdfs else "已由驱动识别")
            for bdf, model in missing:
                lnk = self.pci_link_text(bdf)
                out.append(OrderedDict([
                    ("型号", model), ("显存", "驱动未识别"), ("序列号", "驱动未识别"),
                    ("BIOS版本", "驱动未识别"), ("驱动版本", "驱动未识别"), ("PCIe最大代数", lnk),
                    ("GSP固件", "驱动未识别"), ("InfoROM映像", "驱动未识别"),
                    ("PCI地址", bdf),
                    ("驱动状态", delta_state.get(bdf) or ("驱动版本不匹配" if bdf in mismatch_bdfs else "PCI 可见，驱动未识别")),
                ]))
        return out

    # ---------- 采样曲线 ----------
    def sys_series_by_phase(self):
        """CPU 温度 / 频率 / 封装功耗，按采样器 phase 分开返回。

        CPU / 内存并发阶段使用 phase=cpu（或 2.0.0 的 phase=burn），硬盘阶段使用 phase=disk。
        两段时间不能拼成一条曲线，否则硬盘阶段的低负载读数会被误看成
        CPU 满载后半程降频。没有 phase 列的旧 run-dir 按 cpu 兼容。
        """
        path = os.path.join(self.run_dir, "sys_metrics.csv")
        out = defaultdict(lambda: [[], [], []])
        if not os.path.exists(path):
            return {}
        with open(path, newline="", encoding="utf-8", errors="replace") as f:
            for row in csv.DictReader(f):
                phase = (row.get("phase") or "cpu").strip() or "cpu"
                if phase == "burn":
                    phase = "cpu"
                t_val = None
                try:
                    t_val = float(row["cpu_temp_c"])
                except (ValueError, KeyError, TypeError):
                    raw_pkgs = (row.get("cpu_pkg_temps") or "").strip()
                    if raw_pkgs:
                        vals = []
                        for part in raw_pkgs.split(";"):
                            try:
                                vals.append(float(part))
                            except (ValueError, TypeError):
                                pass
                        if vals:
                            t_val = max(vals)
                if t_val is not None:
                    out[phase][0].append(t_val)
                for key, bucket in (("cpu_freq_mhz", out[phase][1]),
                                    ("cpu_power_w", out[phase][2])):
                    try:
                        bucket.append(float(row[key]))
                    except (ValueError, KeyError, TypeError):
                        pass
        return {phase: tuple(series) for phase, series in out.items()}

    def sys_series(self):
        """返回 CPU / 内存并发阶段的三条曲线，兼容旧的内部调用方。"""
        return self.sys_series_by_phase().get("cpu", ([], [], []))

    # ---------- 单项专测的加细数据 ----------
    #
    # 下面这几个方法只在**对应的专项范围**里被用到（CPU 专测、内存专测、
    # 硬盘专测）。做单项测试的人本来就是冲着那一个部件来的，报告里给他更细的
    # 东西是这个功能的一半价值；反过来，全量报告里再加这些只会把它撑得更长。
    #
    # ⚠️ 加细**不等于**放宽红线：这里出现的每一格都必须是参与判定或直接说明
    #    本轮测量的数据。寿命类字段（通电时间、累计写入量、磨损百分比）
    #    在任何范围下都不进交付报告（report-policy 二-3）。

    def pkg_temp_series(self):
        """逐颗物理 CPU 的封装温度曲线 -> {"0": [...], "1": [...]}。

        只读 CPU / 内存并发阶段；硬盘阶段的采样不能混进 CPU 专项曲线。
        """
        path = os.path.join(self.run_dir, "sys_metrics.csv")
        out = defaultdict(list)
        if not os.path.exists(path):
            return {}
        with open(path, newline="", encoding="utf-8", errors="replace") as f:
            for row in csv.DictReader(f):
                phase = (row.get("phase") or "cpu").strip() or "cpu"
                if phase not in ("cpu", "burn"):
                    continue
                raw = (row.get("cpu_pkg_temps") or "").strip()
                if not raw:
                    continue
                for i, part in enumerate(raw.split(";")):
                    try:
                        out[str(i)].append(float(part))
                    except (TypeError, ValueError):
                        pass
        return {k: v for k, v in out.items() if v}

    def ecc_delta_rows(self):
        """逐条内存的 ECC 计数（压测前 / 压测后 / 新增）。

        读 raw/counters-{pre,post}.txt 里 `ECC <标签> <可纠正> <不可纠正>` 那几行
        （lib/collect.sh 的 ecc_snapshot 落的）。内核没有 EDAC 接口的机器上
        这两份里一条 ECC 行都没有 —— 那就整张表不画，不铺一屏 0。
        """
        def snap(phase):
            got = {}
            for line in read_text(self.rawpath("counters-%s.txt" % phase)).splitlines():
                p = line.split()
                if len(p) >= 4 and p[0] == "ECC":
                    try:
                        got[p[1]] = (int(p[2]), int(p[3]))
                    except ValueError:
                        pass
            return got

        pre, post = snap("pre"), snap("post")
        if not post:
            return []
        rows = []
        for label in sorted(post):
            pce, pue = pre.get(label, (0, 0))
            cce, cue = post[label]
            rows.append(OrderedDict([
                ("内存位置", label.replace("_", " ")),
                ("可纠正错误（测前）", pce),
                ("可纠正错误（测后）", cce),
                ("不可纠正错误（测前）", pue),
                ("不可纠正错误（测后）", cue),
                ("本轮新增", (cce - pce) + (cue - pue)),
            ]))
        return rows

    def smart_delta_rows(self):
        """逐盘关键 SMART 项的压测前后对比。

        ⚠️ **只列参与判定的那几项。**通电时间 / 累计写入量 / 磨损百分比这类
           寿命字段回答不了"这台机器合不合格"，按 report-policy 二-3
           一律不进交付报告 —— 哪怕这一轮是硬盘专项测试。
        """
        fields = [
            ("realloc_sectors", "重分配扇区"),
            ("pending_sectors", "待处理扇区"),
            ("uncorrectable",   "不可修正错误"),
            ("crc_errors",      "接口 CRC 错误"),
            ("media_errors",    "介质错误"),
        ]
        rows = []
        d = self.rawpath("smart-post")
        if not os.path.isdir(d):
            return []
        for fn in sorted(os.listdir(d)):
            if not fn.endswith(".norm.json"):
                continue
            key = fn[: -len(".norm.json")]
            post = read_json(os.path.join(d, fn)) or {}
            pre = read_json(self.rawpath("smart-pre", fn)) or {}
            row = OrderedDict([("设备", key),
                               ("型号", clean(post.get("model")) or "—")])
            any_val = False
            for k, label in fields:
                a, b = pre.get(k), post.get(k)
                if a is None and b is None:
                    row[label] = "—"          # 这类盘没有这个属性（NVMe 没有 CRC 等）
                    continue
                any_val = True
                row[label] = "%s → %s" % ("—" if a is None else a,
                                          "—" if b is None else b)
            if any_val:
                rows.append(row)
        return rows

    def gpu_series(self):
        """返回 {gpu_index: {'temp': [...], 'power': [...], 'clock': [...],
                             'fan': [...], 'name': str}}

        clock / fan 是 1.9.5 才在报告里用起来的（采集从 1.9.0 就有了）：
        显卡专项测试要回答"这张卡满载时到底跑到了什么状态"，只看温度和功耗
        答不上来 —— 掉频和风扇转速才是。老 run-dir 没有这两列，取不到就是空。
        """
        path = os.path.join(self.run_dir, "gpu_metrics.csv")
        data = defaultdict(lambda: {"temp": [], "power": [], "clock": [], "fan": [],
                                    "name": ""})
        if not os.path.exists(path):
            return {}
        with open(path, newline="", encoding="utf-8", errors="replace") as f:
            for row in csv.DictReader(f):
                idx = row.get("index")
                if idx is None or idx == "":
                    continue
                d = data[idx]
                d["name"] = row.get("name") or d["name"]
                for k, col in (("temp", "temp_c"), ("power", "power_w"),
                               ("clock", "clock_sm_mhz"), ("fan", "fan_pct")):
                    try:
                        d[k].append(float(row[col]))
                    except (ValueError, KeyError, TypeError):
                        pass
        return dict(data)

    # ---------- fio ----------
    def fio_results(self):
        out = []
        for tag, fname in (("顺序写 1M", "fio-seq.json"), ("4K随机读写", "fio-rand.json")):
            j = read_json(self.rawpath(fname))
            for job in (j.get("jobs") or []):
                rd, wr = job.get("read", {}), job.get("write", {})
                out.append(OrderedDict([
                    ("测试项", tag),
                    ("目标", job.get("jobname")),
                    ("读带宽", "%.1f MB/s" % fio_bw_mbs(rd)),
                    ("读IOPS", "%.0f" % rd.get("iops", 0)),
                    ("写带宽", "%.1f MB/s" % fio_bw_mbs(wr)),
                    ("写IOPS", "%.0f" % wr.get("iops", 0)),
                    ("错误数", job.get("error", 0)),
                ]))
        return out

    # ---------- 性能基准：逐盘顺序读写带宽 ----------
    def bench_disk_rows(self):
        """raw/bench/fio-<盘>-<read|write>.json -> 每块盘一行。

        文件名里带着盘符和方向，job 名带着测试口径（libaio_read_128k_32_1）——
        **job 名按业界通行的写法保留**（引擎_方向_块大小_队列深度_线程数），
        客户拿自己那份验收表来对照时省得再翻译一遍。
        """
        d = self.rawpath("bench")
        if not os.path.isdir(d):
            return []
        rows = OrderedDict()
        jobs_of = {}
        for fn in sorted(os.listdir(d)):
            m = re.match(r"^fio-(.+)-(read|write)\.json$", fn)
            if not m:
                continue
            dev, rw = m.group(1), m.group(2)
            for job in (read_json(os.path.join(d, fn), {}).get("jobs") or []):
                bw = fio_bw_mbs(job.get(rw) or {})
                if not bw:
                    continue
                row = rows.setdefault(dev, OrderedDict([
                    ("硬盘", "/dev/%s" % dev), ("测试口径", None),
                    ("顺序读带宽", None), ("顺序写带宽", None),
                ]))
                # ⚠️ 「测试口径」是**逐个方向各一个** job 名
                # （libaio_read_128k_32_1 / libaio_write_128k_32_1），
                # 差别就在中间那个方向词上。写成 `row[...] = jobname` 的话，
                # 读写都跑了的那一行会被排在后面的写覆盖掉，于是「顺序读带宽」
                # 那一格的数字顶着一个 `_write_` 的口径 —— 客户拿它去和自己
                # 验收单上的 job 名对照时，对到的是另一个方向。
                jn = job.get("jobname")
                if jn and jn not in jobs_of.setdefault(dev, []):
                    jobs_of[dev].append(jn)
                row["测试口径"] = " / ".join(jobs_of[dev])
                row["顺序读带宽" if rw == "read" else "顺序写带宽"] = \
                    "%.1f MB/s" % bw
        out = list(rows.values())
        # 现场没确认破坏性写入时根本没跑写带宽，整列都是空的。
        # 留一列破折号等于在报告上写"我们没测"，而那是客户自己选的
        # （和 §11-26 硬盘压测那几项整个不进报告是同一把尺子）。
        if out and not any(r.get("顺序写带宽") for r in out):
            for r in out:
                r.pop("顺序写带宽", None)
        return out

    # ---------- 固件版本清单 ----------
    def firmware_rows(self):
        """一张表把这台机器上所有能读到的固件版本汇总起来。

        "同批次机器固件版本要一致"是很多出厂验收都有的一条，而它是**批次之间**
        比对的项，单台机器判不了。所以这里不判定，只把散在各处（BIOS 在 1.1、
        网卡在 1.6、硬盘在 1.4、显卡在 1.7）的版本号汇到一处 —— 拿两份报告
        并排一看就能对完，不用在报告里翻五个小节。
        """
        rows = []

        def add(part, where, ver):
            v = clean(ver)
            if v:
                rows.append(OrderedDict([("部件", part), ("位置 / 型号", clean(where) or "—"),
                                         ("版本", v)]))

        sysinfo = self.system()
        add("主板 BIOS", sysinfo.get("主板型号") or sysinfo.get("整机型号"),
            sysinfo.get("BIOS 版本"))

        # BMC 固件版本只有 `ipmitool mc info` 那一份，前面没有任何地方解析过
        mc = read_text(self.rawpath("ipmi-mcinfo.txt"))
        m = re.search(r"^\s*Firmware Revision\s*:\s*(.+)$", mc, re.M)
        if m:
            add("管理控制器（BMC）", "板载", m.group(1))

        for c in self.raid():
            add("阵列卡 / HBA", c.get("型号"), c.get("固件版本"))
        for n in self.nics():
            add("网卡", "%s（%s）" % (n.get("型号") or "—", n.get("接口名")),
                n.get("固件版本"))
        for dk in self.disks(show_stress_col=False):
            add("硬盘", "%s %s" % (dk.get("设备") or "", dk.get("型号") or ""),
                dk.get("固件"))
        # ⚠️ 只列显卡自己的显示 BIOS，**不列驱动版本**：驱动是我们这套测试环境
        #    带的，不是这台机器上的东西，混进"这台机器的固件清单"里会误导批次比对。
        for i, g in enumerate(self.gpus()):
            where = "显卡%d %s" % (i, g.get("型号") or "")
            add("显卡显示 BIOS", where, g.get("BIOS版本"))
            add("显卡 GSP 固件", where, g.get("GSP固件"))
            add("显卡 InfoROM", where, g.get("InfoROM映像"))
        return rows


# ============================================================ HTML 渲染

CSS = R1_CSS


def table(rows, empty_note="未安装", lang="zh", *, escape=E):
    """rows: [OrderedDict, ...] -> HTML 表格。空则给一句说明。"""
    if not rows:
        if lang == "en" and empty_note == "未安装":
            empty_note = "Not installed"
        return '<p class="muted">%s</p>' % escape(empty_note)
    cols = list(rows[0].keys())
    out = ['<div class="tablewrap"><table><thead><tr>']
    out += ["<th>%s</th>" % escape(translate_key(c, lang)) for c in cols]
    out.append("</tr></thead><tbody>")
    for r in rows:
        out.append("<tr>")
        for c in cols:
            out.append("<td>%s</td>" % escape(translate_val(r.get(c), lang)))
        out.append("</tr>")
    out.append("</tbody></table></div>")
    return "".join(out)


def kv_block(d, lang="zh", *, escape=E):
    items = [
        '<div><b>%s</b><span>%s</span></div>'
        % (escape(translate_key(k, lang)), escape(translate_val(v, lang)))
        for k, v in d.items()
    ]
    return '<div class="kv">%s</div>' % "".join(items)


def collapsible(title, content, is_pre=True):
    body = "<pre>%s</pre>" % E(content) if is_pre else content
    return "<details><summary>%s</summary><div>%s</div></details>" % (E(title), body)


# 采集失败时 capture() 会往文件里写这两种标记。它们是**我们这边环境**的记录
# （某个工具没带、某条命令超时），对客户没有任何意义，而且直接暴露了内部工具名 ——
# 比如 storcli-show.txt 里可能只有一行 "(command not found: storcli64)"。
# 这类行一律从交付的报告里剔掉；完整原文仍然留在 raw/ 和内部工程报告里。
CAPTURE_NOISE = re.compile(r"^\s*\((?:command not found:|TIMEOUT after)[^)]*\)\s*$", re.M)


def raw_file_block(data, title, relpath, limit=200000):
    p = data.rawpath(relpath)
    if not os.path.exists(p):
        return ""
    txt = CAPTURE_NOISE.sub("", read_text(p))
    if not txt.strip():
        # 整个文件只有采集失败的标记 —— 这一块整个不出现，
        # 而不是给客户看一个空的、或者写着某某工具没找到的折叠块。
        return ""
    if len(txt) > limit:
        txt = txt[:limit] + "\n...（内容过长已截断，完整数据见报告目录）"
    # ⚠️ 标题里不要带 raw/ 下的文件名。文件名里常常就是工具名
    # （storcli-show.txt / gpu-smi-full.txt），等于把内部实现直接印给客户看。
    # 上面那句"完整文件保存在报告目录的 raw/ 子目录下"已经说清去哪儿找了。
    return collapsible(title, txt)


def build_customer_report(data, overall, no_results, scope_missing, target_burn_skipped, shown):
    """Build sanitized customer_report.json payload matching Portal customer.go."""
    meta = data.meta
    scope = scope_of(meta)
    edition = str(meta.get("klburn_edition") or "full").lower()
    if edition not in ("full", "mem"):
        edition = "full"

    if overall == "FAIL" and not no_results:
        verdict = "FAIL"
    elif no_results:
        verdict = "INVALID"
    elif scope == "info" or target_burn_skipped:
        verdict = "INFO"
    else:
        verdict = "PASS"

    devices = []
    sysinfo = data.system()
    sys_model = sysinfo.get("整机型号") or sysinfo.get("主板型号")
    if sys_model:
        devices.append({"kind": "system", "model": sys_model, "count": 1})

    for cpu in data.cpus():
        if cpu.get("型号"):
            devices.append({"kind": "cpu", "model": cpu["型号"], "count": 1})

    for dm in data.dimms():
        model = dm.get("颗粒/型号") or dm.get("类型") or "Memory"
        cap = parse_size_bytes(dm.get("容量"))
        devices.append({"kind": "memory", "model": model, "count": 1, "capacity_bytes": cap})

    for dk in data.disks(show_stress_col=False):
        model = dk.get("型号") or dk.get("介质") or "Disk"
        cap = parse_size_bytes(dk.get("容量"))
        devices.append({"kind": "disk", "model": model, "count": 1, "capacity_bytes": cap})

    for rc in data.raid():
        if rc.get("型号"):
            devices.append({"kind": "raid", "model": rc["型号"], "count": 1})

    for nc in data.nics():
        if nc.get("连通性测试") and "虚拟网口" in str(nc.get("连通性测试")):
            continue
        model = nc.get("型号") or nc.get("接口名")
        if model:
            devices.append({"kind": "network", "model": model, "count": 1})

    for gp in data.gpus():
        if gp.get("型号"):
            cap = parse_size_bytes(gp.get("显存"))
            devices.append({"kind": "gpu", "model": gp["型号"], "count": 1, "capacity_bytes": cap})

    for ps in data.psus():
        model = ps.get("型号") or ps.get("厂商") or ps.get("位置")
        if model:
            devices.append({"kind": "psu", "model": model, "count": 1})

    checks = [{"id": r.get("id"), "status": r.get("status")} for r in shown]
    return build_customer_payload(edition, scope, verdict, devices, checks)


def build_html(data, lang="zh", return_customer=False):
    lang = normalize_lang(lang)
    # 只对本份交付报告应用禁词规则，保留内部报告共用函数的原始行为。
    E = E_public
    public_table = partial(table, lang=lang, escape=E)
    public_kv_block = partial(kv_block, lang=lang, escape=E)
    public_chart = partial(svg_line_chart, lang=lang, escape=E)
    en = (lang == "en")
    meta = data.meta
    results = data.results

    statuses = [r.get("status") for r in results]
    # 一条判定都没有 != 全都通过。
    #
    # results.jsonl 为空或读不出来（采集阶段就崩了、U 盘写满了、进程被收掉），
    # 以前会走进 else 分支打出绿色大字 PASS —— 一台什么都没测过的机器，报告上
    # 看起来是合格的。判不出来就得说判不出来，绝不能默认成合格。
    #
    # 注意这不是说机器坏了：下面的提示语写的是"本次测试无效、需重新测试"，
    # 不往硬件头上扣帽子（见 docs/report-policy.md）。
    no_results = not statuses
    # ⚠️ 整机结论永远看**全部**判定，不看下面过滤后的那份。过滤只影响"给客户看什么"，
    # 绝不能影响"这台机器合不合格"。
    overall = "FAIL" if ("FAIL" in statuses or no_results) else "PASS"

    # ---------------- 硬盘压测没跑时，把它那几项整个藏起来 ----------------
    #
    # 现场 99% 会跳过硬盘压测（客户不让往盘里写破坏性数据）。跳过时报告上留着
    # 一行「SKIP 硬盘压力测试 现场选择跳过（直接回车）」，客户看到的是
    # "他们少测了一项"，而那恰恰是客户自己的选择 —— 白白惹一次解释。
    # `verify_smart`（硬盘 SMART 复查）跟着一起藏：没跑压测的话它比的是
    # "空转前后"，单独留着反而更像凑数。
    #
    # ⚠️⚠️ **只藏 PASS / SKIP。WARN 和 FAIL 一律照常显示，一条都不许藏。**
    # 这是这个改动唯一不能犯的错：verify_smart 判 FAIL 的意思是这一轮盘上
    # 新增了坏道 —— 那和跑没跑硬盘压测无关（CPU/内存压测照样跑了十几分钟），
    # 是实打实的硬件问题，客户必须看到。藏掉它就等于把坏盘放出厂。
    # tests/test-report-render.sh 里有成对断言，mutate.sh 里有 disk-hide-fail 守着。
    DISK_STRESS_ROWS = ("stress_disk", "verify_smart")
    disk_ran = data.disk_stress_ran()
    if disk_ran:
        shown = results
    else:
        shown = [r for r in results
                 if not (r.get("id") in DISK_STRESS_ROWS
                         and r.get("status") in ("PASS", "SKIP"))]

    # ---------------- 判的是我们、不是机器的那些项 ----------------
    # 判断标准就一句：**这一项要是失败了，客户会在意吗？**
    #   collect_deep（扩展信息留档）失败 = 我们自己的存档薄了一点，
    #     客户拿到的报告一个字都不少 -> 不进客户报告
    #   collect_system（硬件信息采集）失败 = 报告里整块硬件清单都没了
    #     -> 客户当然在意，留着
    # 它的文案本身也是内部口径（"供日后追溯"），按 report-policy 二-1 就不该外发。
    #
    # 和上面硬盘那组不同，这条**无条件**藏：它任何状态下都不回答
    # "这台机器合不合格"。results.jsonl 和内部报告照常完整。
    #
    # `collect_fwts`（固件自检留档，1.9.2 加）同一把尺子，而且更极端一点：
    # ACPI 表上的告警在**完全正常**的服务器上极其常见（几乎每台都有若干条）。
    # 印给客户的结果是每台机器都刷一片黄，而且刷的是他看不懂、也无从处理的
    # 东西 —— 白白让人去找机器的毛病。它对**我们**有价值（同一批板子的 BIOS
    # 有没有共性问题），所以留在 results.jsonl 和内部报告里，不外发。
    #
    # `check_sn_consistency`（序列号一致性，1.9.4 加进来）同一把尺子。它查的是
    # **文书**对不对得上（主板 BIOS / BMC / 机身标签三处），不是硬件有没有毛病，
    # 而整机结论只回答后者。组装机上 BIOS 那一格本来就没人填，也没地方填 ——
    # 报告于是每台都挂一条黄的「主板 BIOS 未填写整机序列号，建议出货前补写」，
    # 客户读到的是"这台机器有问题"，而它连硬件都不是。
    # 整机序列号本身照常印在报告抬头和 1.1 整机那张表里，一个字没少；
    # 三处对不对得上留在内部报告里，那才是我们自己要盯的事。
    INTERNAL_ONLY_ROWS = ("collect_deep", "collect_fwts", "check_sn_consistency")
    shown = [r for r in shown if r.get("id") not in INTERNAL_ONLY_ROWS]

    # ---------------- 纯采集行：PASS 的时候没话可说 ----------------
    #
    # ⚠️ 下面这几条**只在 PASS 时**不进交付报告（1.10.1，用户现场提的）。
    #
    #     PASS  硬件信息采集   主板/BIOS/CPU/内存信息采集完成
    #     PASS  硬盘信息采集   共 1 块盘，已采集型号/序列号/固件/容量与 SMART 健康状态
    #     PASS  网卡          共 4 个物理网口，已采集型号/固件/协商速率/链路状态
    #     PASS  GPU          识别到 1 张显卡：0, NVIDIA RTX A6000
    #     PASS  IPMI/BMC     BMC 在线，已采集传感器读数
    #     PASS  阵列卡        已采集阵列卡型号、固件版本与逻辑盘状态
    #     PASS  扩展信息留档   已完整保存本机的固件版本、插槽、传感器…
    #
    # 这几行说的全是**"我们跑过这条命令了"**，一个字都不回答"这台机器硬件
    # 有没有毛病"。而它们采到的东西本来就在「一、硬件清单」里逐条摆着：
    # 板号、BIOS 版本、每块盘的型号序列号、每个网口的型号固件、每张卡的型号，
    # 客户要核对的是那几张表，不是这里的七行"完成"。
    # 一份 47 条判定的报告里有 8 条是这种，读的人得先把它们跳过去才找得到
    # 真正的结论 —— 而"训练看报告的人跳行"正是 1.9.9 砍掉那条电源误报时
    # 说的同一件事。
    #
    # ⚠️⚠️ **只藏 PASS。WARN / FAIL / SKIP 一条都不许藏。**
    #    同一个 id 在别的状态下句句都是实话，而且往往是最要紧的那句：
    #      WARN  硬盘信息采集  本机未安装硬盘（未检测到任何内置存储设备）
    #      WARN  网卡         未发现物理网口
    #      FAIL  阵列卡        阵列卡报告逻辑盘降级
    #      SKIP  GPU          未安装独立显卡
    #      FAIL  硬件信息采集   未能读取主板 BIOS 记录的硬件信息
    #    这些讲的是**被测机器的事实**，客户有权知道 —— 和 origin=self
    #    那条的边界是同一把尺子（"这台机器上没有可测的东西"不是 self）。
    #
    # ⚠️ `check_psu`（电源）**故意不在这张表里**：它的 PASS 文案说的是
    #    「交流输入与模块状态均正常」/「PSU3 本次未接入交流电…仍具备电源冗余」，
    #    那是实打实的判定结论，不是"我们采集完了"。
    COLLECT_ONLY_ROWS = (
        "collect_system", "collect_disk", "collect_nic",
        "collect_ipmi", "collect_raid", "collect_extra", "gpu_detect",
    )
    shown = [r for r in shown
             if not (r.get("status") == "PASS"
                     and r.get("id") in COLLECT_ONLY_ROWS)]

    # ---------------- 「我们没测到」的那些 SKIP ----------------
    #
    # `origin=self` 是产生结论的那一处自己打的标（lib/core.sh 的 result_add）：
    # **这条 SKIP 的原因在我们这边，不在被测机器上** —— 盘里没带那个基准/诊断
    # 程序，或者程序跑了没给出有效结果。
    #
    # 客户报告里印一行
    #     SKIP  显卡专项诊断  当前测试环境未包含显卡厂商诊断程序，本项未做核对
    # 他读到的不是"这台机器没问题"，是"这家供应商的工具箱是破的"。
    # 这一行对他做"收还是不收"的决定没有任何帮助，属于二-5「判的是我们、
    # 不是机器」那一类。1.9.3 印出去过，客户当面骂了一次。
    #
    # ⚠️ 三条边界，改之前先读：
    #   1. **只藏 SKIP。**origin 对别的状态没有意义，也不该有 —— 部件自己
    #      给的 FAIL（`validate_*` 判出"这颗 CPU 会算错"）是真故障，
    #      一条都不许藏（二-5-2 最后那段）。
    #   2. **判据是 origin，不是文案。**别改成"看看句子里有没有'未包含'" ——
    #      措辞一改那条判据就静悄悄失效，而失效的方向是漏出去。
    #   3. **"这台机器上没有可测的东西"不是 self。**「本机只安装了 1 张显卡，
    #      没有卡间互联可测」「未发现可测试的本机硬盘」讲的是被测机器的事实，
    #      客户有权知道哪些没测，照常印。那些地方不传 origin。
    shown = [r for r in shown
             if not (r.get("status") == "SKIP" and r.get("origin") == "self")]

    # ---------------- 单项专测：只留被测部件那几条 ----------------
    #
    # 口径和名单见文件上方 SCOPE_KEEP 那一大段。这里只强调一件事：
    #
    # ⚠️⚠️ **只藏 PASS / SKIP。WARN 和 FAIL 一条都不许藏。**
    #
    # 和 1.7.6 给"硬盘压测没跑"立的那条、和 report-policy 三节那条是同一把尺子。
    #   * 藏掉一条 FAIL —— 一台在 CPU 专测里被 dmesg 复查抓出阵列卡故障的机器，
    #     报告顶上是红色大字、底下却找不到任何理由。
    #   * 藏掉一条 WARN —— 只压了 CPU 的那一轮里 PCIe 报了新增 AER、BMC 记了
    #     电源掉电，那仍然是**这台机器**的毛病，和压了哪个部件无关。
    #     一台有真实告警的机器拿着一份干净的专项报告出厂，比多印两行糟得多。
    # 范围裁掉的是那些"没话说的行"（PASS / SKIP）和整块的清单表格，
    # 不是"这台机器有什么毛病"。
    scope = scope_of(meta)
    shown = [r for r in shown
             if r.get("status") in ("FAIL", "WARN")
             or scope_row_kept(scope, r.get("id"))]

    # ---------------- 判定按"读者关心的三件事"分组 ----------------
    #
    # 出厂验收表大多是分段写的：配置检查一段、性能数值一段、老化一段。
    # 以前报告把二十几条判定平铺成一张长列表，客户要自己在里面找哪条对应
    # 他单子上的哪一行。分成三段之后，报告的结构就和他手里那张表对得上。
    #
    # ⚠️ **分组只影响"印在哪一节"，不影响任何判定。**整机结论仍然只看
    # 全部判定里有没有 FAIL（上面那行 overall 已经算完了，在分组之前）。
    # 认不出来的 id 一律落到"压测与复查"那一段 —— 新加判定忘了登记的话，
    # 后果是它出现在一个不太贴切的小节里，而**不是从报告里消失**。
    #
    # `check_sn_consistency` 留在这张表里是**故意**的：它已经被
    # INTERNAL_ONLY_ROWS 滤掉了，这里登记的是"万一以后又放出来，它该印在哪一节"。
    # 从表里删掉的话，将来一放出来它就落到"压测与复查"那一段去了。
    #
    # `validate_*`（部件专项验证）没登记，所以落到"压测与复查"那一段 ——
    # 它们查的是"部件自己怎么说"（这颗 CPU 会不会算错、厂商诊断过不过），
    # 和压测同属"扛不扛得住 / 有没有毛病"，落在那一节是对的。
    CONFORM_IDS = (
        "check_dimm_uniform", "check_nic_uniform", "check_disk_uniform",
        "check_gpu_uniform", "check_gpu_ecc", "check_gpu_ecc_aggregate",
        "check_gpu_remap",
        "check_bios_profile", "check_fan_policy",
        "check_virtual_dev", "check_sn_consistency",
        "check_mem_cap", "check_pcie_link", "check_nic_speed",
    )
    conform_rows = [r for r in shown if r.get("id") in CONFORM_IDS]
    bench_rows = [r for r in shown if str(r.get("id", "")).startswith("bench_")]
    other_rows = [r for r in shown
                  if r.get("id") not in CONFORM_IDS
                  and not str(r.get("id", "")).startswith("bench_")]
    # Firmware BERT: render cleanly as WARN if raw/bert-*.txt has records and no explicit row exists
    has_bert_row = any("bert" in str(r.get("id") or "").lower() for r in results)
    if not has_bert_row:
        bert_boot = read_text(data.rawpath("bert-boot.txt")).strip()
        bert_delta = read_text(data.rawpath("bert-delta.txt")).strip()
        if bert_boot or bert_delta:
            bert_row = {
                "id": "verify_bert",
                "name": "Firmware Historical Error Record (BERT)" if en else "固件历史错误记录（BERT）",
                "status": "WARN",
                "detail": (
                    "Platform firmware recorded historical boot error data (BERT); review before shipment."
                    if en else "主板固件记录了历史引导错误（BERT），不影响本次压测通过，建议出货前确认。"
                ),
            }
            shown.append(bert_row)
            other_rows.append(bert_row)

    # 计数按**客户实际看得到的那些**算，否则抬头写着"跳过 4 项"、
    # 下面只列得出 2 条，客户第一眼就会问剩下两条哪儿去了。
    # 「SMART 复查」这一项到底还在不在报告里 —— 上面 1.4 那句"详见下方…"
    # 得跟着它走，不能跟着 disk_ran 走：压测没跑但 SMART 复查判了 FAIL 时，
    # 那一项是留着的，指路的话就不该被删掉。
    smart_shown = any(r.get("id") == "verify_smart" for r in shown)
    shown_statuses = [r.get("status") for r in shown]
    n_pass = shown_statuses.count("PASS")
    n_fail = shown_statuses.count("FAIL")
    n_warn = shown_statuses.count("WARN")
    n_skip = shown_statuses.count("SKIP")

    sysinfo = data.system()
    serial = sysinfo.get("整机序列号") or meta.get("serial") or "UNKNOWN"

    H = []
    A = H.append

    # ---------------- 抬头 (TRUE R1 Obsidian Slate Hero + Integrated Verdict & QR) ----------------
    logo_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "logo.png")
    logo_html = ""
    if os.path.exists(logo_path):
        try:
            with open(logo_path, "rb") as f:
                b64 = base64.b64encode(f.read()).decode("ascii")
            logo_html = '<img class="logo" src="data:image/png;base64,%s" alt="logo">' % b64
        except OSError:
            pass

    scope_disp = EN_SCOPE.get(scope, scope) if en else scope_cn(meta)
    prof_raw = meta.get("profile")
    prof_disp = EN_PROFILE.get(str(prof_raw or "").upper(), prof_raw) if en else profile_text(prof_raw)
    clock_invalid = is_clock_invalid(meta, data.manifest)
    if clock_invalid and not meta.get("start_time"):
        time_disp = "Clock Unsynced (Undated)" if en else "时钟未校准（无有效时间）"
    else:
        time_disp = "%s ~ %s" % (E(meta.get("start_time")), E(meta.get("end_time")))

    # Pre-read summary hardware facts for Hero platform line & 4-tile Executive KPI Grid
    scope_all = scope in ("full", "info")
    cpus_kpi = data.cpus()
    cs_kpi = data.cpu_summary()
    dimms_kpi = data.dimms()
    inst_mb_kpi, vis_mb_kpi = data.mem_capacity()
    gpus_kpi = data.gpus() if (scope_all or scope == "gpu") else []
    disks_kpi = data.disks() if (scope_all or scope == "disk") else []
    psus_kpi = data.psus() if scope_all else []

    # Compact CPU / RAM / GPU summary strings for Hero & KPI cards
    def _short_cpu(model):
        s = re.sub(r"\(R\)|\(TM\)|\bCPU\b|\bProcessor\b", "", str(model or ""), flags=re.I)
        s = re.sub(r"@.*$", "", s).strip()
        s = re.sub(r"\s+", " ", s)
        return s or "—"

    cpu_count = len(cpus_kpi) or (int(cs_kpi.get("Socket(s)")) if str(cs_kpi.get("Socket(s)") or "").isdigit() else 0)
    cpu_model_short = _short_cpu(cpus_kpi[0].get("型号")) if cpus_kpi else "—"
    if cpu_count > 0 and cpu_model_short != "—":
        kpi_cpu_val = "%d× %s" % (cpu_count, cpu_model_short)
    elif cpu_model_short != "—":
        kpi_cpu_val = cpu_model_short
    else:
        kpi_cpu_val = "Not detected" if en else "未检测到"
    cpu_sub_bits = []
    if cs_kpi.get("Core(s) per socket") and cs_kpi.get("CPU(s)"):
        try:
            tot_c = int(cs_kpi["Core(s) per socket"]) * max(1, cpu_count)
            cpu_sub_bits.append("%dC / %sT" % (tot_c, cs_kpi["CPU(s)"]))
        except (TypeError, ValueError):
            pass
    elif cpus_kpi and cpus_kpi[0].get("物理核心"):
        try:
            tot_c = sum(int(c.get("物理核心") or 0) for c in cpus_kpi)
            tot_t = sum(int(c.get("线程数") or 0) for c in cpus_kpi)
            if tot_c:
                cpu_sub_bits.append("%dC / %dT" % (tot_c, tot_t or tot_c))
        except (TypeError, ValueError):
            pass
    if cpus_kpi and clean(cpus_kpi[0].get("当前频率")):
        cpu_sub_bits.append(str(cpus_kpi[0].get("当前频率")))
    elif data.cpu_power_limit_text(lang=lang):
        cpu_sub_bits.append(data.cpu_power_limit_text(lang=lang))
    kpi_cpu_sub = " · ".join(cpu_sub_bits) or (("Socket(s): %d" % cpu_count) if (en and cpu_count) else (("%d 路处理器" % cpu_count) if cpu_count else "—"))

    mem_gb = int(round((inst_mb_kpi or vis_mb_kpi or 0) / 1024.0))
    mem_type = clean(dimms_kpi[0].get("类型")) if dimms_kpi else None
    mem_spd = clean(dimms_kpi[0].get("频率")) if dimms_kpi else None
    mem_one = clean(dimms_kpi[0].get("容量")) if dimms_kpi else None
    kpi_mem_val = ("%d GB%s" % (mem_gb, (" " + mem_type) if mem_type else "")) if mem_gb > 0 else ("—" if not dimms_kpi else ("%d DIMM(s)" % len(dimms_kpi)))
    mem_sub_bits = []
    if dimms_kpi and mem_one:
        mem_sub_bits.append("%d× %s" % (len(dimms_kpi), mem_one))
    elif dimms_kpi:
        mem_sub_bits.append("%d DIMM" % len(dimms_kpi) if en else "%d 条内存" % len(dimms_kpi))
    if mem_spd:
        mem_sub_bits.append(mem_spd)
    kpi_mem_sub = " · ".join(mem_sub_bits) or ("OS visible %d GB" % int(round((vis_mb_kpi or 0) / 1024.0)) if (en and vis_mb_kpi) else ("系统识别 %d GB" % int(round((vis_mb_kpi or 0) / 1024.0)) if vis_mb_kpi else "—"))

    if scope_all or scope == "gpu":
        if gpus_kpi:
            g0_mod = re.sub(r"^NVIDIA\s+(?:GeForce\s+)?", "", str(gpus_kpi[0].get("型号") or "GPU")).strip()
            kpi_gpu_val = "%d× %s" % (len(gpus_kpi), g0_mod)
            g_vram_raw = clean(gpus_kpi[0].get("显存"))
            g_vram = None
            if g_vram_raw:
                mv = re.search(r"(\d+)\s*MiB", g_vram_raw, re.I)
                if mv:
                    g_vram = ("%d GB VRAM" if en else "%d GB 显存") % int(round(int(mv.group(1)) / 1024.0))
                else:
                    g_vram = g_vram_raw
            g_link = clean(gpus_kpi[0].get("PCIe链路"))
            if not g_link:
                g_gen = clean(gpus_kpi[0].get("PCIe最大代数"))
                if g_gen:
                    g_link = ("PCIe Gen%s" % g_gen) if g_gen.isdigit() else g_gen
            g_drv = clean(gpus_kpi[0].get("驱动状态"))
            g_sub_bits = [x for x in (g_vram, g_link, translate_val(g_drv, lang) if g_drv else None) if x]
            kpi_gpu_sub = " · ".join(g_sub_bits) or ("%d GPU(s)" % len(gpus_kpi) if en else "共 %d 张加速卡" % len(gpus_kpi))
        else:
            kpi_gpu_val = "None" if en else "未安装"
            kpi_gpu_sub = "No discrete GPU detected" if en else "未检测到独立加速卡"
    else:
        kpi_gpu_val = "Outside Scope" if en else "本轮未测"
        kpi_gpu_sub = "Not in selected scope" if en else "不在本次测试范围内"

    if scope_all or scope == "disk":
        if disks_kpi:
            def _kpi_disk_kind(dk):
                iface = str(dk.get("接口") or "").strip().lower()
                dev = str(dk.get("设备") or "").strip().lower()
                mod = str(dk.get("型号") or "").strip().lower()
                if "nvme" in iface or "nvme" in dev:
                    return "NVMe"
                if "sas" in iface or "sas" in mod:
                    return "SAS"
                if "sata" in iface or "ata" in iface:
                    return "SATA"
                if "scsi" in iface:
                    return "SCSI"
                if "阵列卡" in iface or "raid" in iface or "阵列卡" in dev:
                    return "RAID" if en else "阵列盘"
                if re.search(r"(?:^|/)sd[a-z]", dev):
                    return "SATA"
                return "Disk" if en else "硬盘"

            kind_counts = OrderedDict()
            for dk in disks_kpi:
                k = _kpi_disk_kind(dk)
                kind_counts[k] = kind_counts.get(k, 0) + 1
            order = ("NVMe", "SAS", "SATA", "SCSI", "RAID", "阵列盘", "Disk", "硬盘")
            ordered_kinds = [k for k in order if k in kind_counts] + [k for k in kind_counts if k not in order]
            if len(ordered_kinds) == 1 and ordered_kinds[0] in ("Disk", "硬盘"):
                kpi_sto_val = ("%d× Disk" if en else "%d 块硬盘") % len(disks_kpi)
            else:
                kpi_sto_val = " + ".join("%d× %s" % (kind_counts[k], k) for k in ordered_kinds)
        else:
            kpi_sto_val = "0 Disks" if en else "未安装硬盘"
        sto_sub_bits = []
        if disks_kpi:
            bad_d = sum(1 for dk in disks_kpi if dk.get("SMART健康") == "异常")
            sto_sub_bits.append(("SMART %d Fault" % bad_d if bad_d else "SMART OK") if en else ("SMART %d 块异常" % bad_d if bad_d else "SMART 正常"))
        if psus_kpi:
            p_cap = clean(psus_kpi[0].get("额定功率"))
            p_txt = ("%d× PSU%s" % (len(psus_kpi), (" " + p_cap) if p_cap else "")) if en else ("%d 路电源%s" % (len(psus_kpi), (" " + p_cap) if p_cap else ""))
            sto_sub_bits.append(p_txt)
        kpi_sto_sub = " · ".join(sto_sub_bits) or "—"
    else:
        kpi_sto_val = "Outside Scope" if en else "本轮未测"
        kpi_sto_sub = "Not in selected scope" if en else "不在本次测试范围内"

    plat_bits = [b for b in (kpi_cpu_val if cpu_count else None, kpi_mem_val if mem_gb else None) if b]
    plat_str = " · ".join(plat_bits) if plat_bits else (clean(sysinfo.get("整机型号")) or "—")

    # Compute Verdict BEFORE hero so Verdict Box is integrated INSIDE #0F172A Hero Header!
    scope_missing = any(r.get("id") == "scope_target_missing" for r in results)

    SCOPE_STRESS_ROW = {"cpu": "stress_cpu", "mem": "stress_mem",
                        "gpu": "stress_gpu", "disk": "stress_disk"}
    target_burn_skipped, target_burn_why = False, ""
    _sid = SCOPE_STRESS_ROW.get(scope)
    if _sid and not scope_missing:
        _row = next((r for r in results if r.get("id") == _sid), None)
        if _row is None or _row.get("status") == "SKIP":
            target_burn_skipped = True
            target_burn_why = (_row or {}).get("detail") or ""

    customer_payload = build_customer_report(
        data, overall, no_results, scope_missing, target_burn_skipped, shown
    )

    if overall == "PASS" and scope == "info":
        v_cls = "v-INFO"
        v_main = "INFO"
        v_sub = "Inventory Only · Not Tested" if en else "仅硬件信息 · 未做测试"
    elif overall == "PASS" and target_burn_skipped:
        v_cls = "v-INFO"
        v_main = "INCOMPLETE" if en else "未完成"
        v_sub = "INCOMPLETE · BURN-IN NOT RUN" if en else "未完成 · 本轮未做该部件老化测试"
    else:
        v_cls = "v-%s" % overall
        v_main = overall
        if overall == "PASS":
            v_sub = "Hardware Checks Passed" if en else "硬件检测通过"
        elif no_results:
            v_sub = "Run Invalid" if en else "本轮测试无效"
        elif scope_missing:
            v_sub = "Target Not Installed" if en else "目标部件未安装"
        else:
            v_sub = "Hardware Checks Failed" if en else "存在未通过项"

    share = data.share_url()
    qr_card_html = ""
    if share:
        try:
            svg = qr_svg(share, px=64, border=2)
            qtitle = "Online Report (Scan QR)" if en else "在线报告（扫码查看）"
            qr_card_html = (
                '<div class="r1-qr-card">'
                '<div class="qr-box">%s</div>'
                '<div class="r1-qr-meta">'
                '<div class="r1-qr-title">%s</div>'
                '<div class="r1-share-pill"><code>%s</code></div>'
                '</div></div>' % (svg, E(qtitle), E(share))
            )
        except ValueError:
            qr_card_html = ""

    A('<div class="wrap"><header class="r1-header"><div class="r1-hero-row"><div class="r1-hero-main">')
    A(logo_html)
    A('<div class="r1-eyebrow">')
    A('<span class="r1-scope-pill">%s</span>' % (("Scope <b>%s</b>" if en else "本轮范围 <b>%s</b>") % E(scope_disp)))
    comp_txt = E(meta.get("company_name"))
    ver_html = ("Report Version <b>%s</b>" if en else "报告版本 <b>%s</b>") % E(meta.get("klburn_version"))
    A('<span class="company">%s · %s</span>' % (comp_txt, ver_html))
    A("</div>")
    default_title = "Server Factory Burn-in Report" if en else "服务器出厂老化测试报告"
    A("<h1>%s</h1>" % E(default_title if (en and meta.get("report_title") in (None, "", "服务器出厂老化测试报告", "检测报告")) else (meta.get("report_title") or default_title)))
    if en:
        head_bits = [
            "<span>Serial <b>%s</b></span>" % E(serial),
            "<span>Platform <b>%s</b></span>" % E(plat_str),
            "<span>Window <b>%s</b></span>" % time_disp,
        ]
        if scope != "info":
            head_bits.append("<span>Profile <b>%s</b></span>" % E(prof_disp))
        head_bits.append("<span>Elapsed <b>%s</b></span>" % E(fmt_dur(meta.get("elapsed_secs"))))
    else:
        head_bits = [
            "<span>整机序列号：<b>%s</b></span>" % E(serial),
            "<span>平台配置：<b>%s</b></span>" % E(plat_str),
            "<span>测试时间：<b>%s</b></span>" % time_disp,
        ]
        if scope != "info":
            head_bits.append("<span>测试模式：<b>%s</b></span>" % E(prof_disp))
        head_bits.append("<span>实际耗时：<b>%s</b></span>" % E(fmt_dur(meta.get("elapsed_secs"))))
    A('<div class="sub">%s</div>' % "".join(head_bits))
    A("</div>")

    A('<div class="r1-hero-cards">')
    A('<div class="verdict %s"><div class="verdict-main">%s</div><div class="verdict-sub">%s</div></div>'
      % (v_cls, E(v_main), E(v_sub)))
    if qr_card_html:
        A(qr_card_html)
    A("</div></div>")

    if clock_invalid:
        rtc_msg = ("Motherboard clock unsynced; recorded timestamps are for reference only."
                   if en else "主板时钟未校准，记录时间仅供参考")
        A('<div class="r1-rtc-note">%s</div>' % E(rtc_msg))
    A("</header>")

    # ---------------- 结论摘要条 (Conclusion Summary Strip) ----------------
    if en:
        counts_html = "PASS %d | FAIL %d | WARN %d | SKIP %d" % (n_pass, n_fail, n_warn, n_skip)
        if overall == "PASS" and scope == "info":
            sum_lead = "Hardware inventory and passive checks only; no burn-in stress was executed."
        elif overall == "PASS" and target_burn_skipped:
            sum_lead = "Target burn-in stress was skipped; this document cannot serve as a pass certificate."
        elif overall == "PASS":
            sum_lead = "Completed %s verification with zero failing checks." % E(scope_disp)
        else:
            sum_lead = "One or more checks failed during %s; review highlighted findings below." % E(scope_disp)
        A('<div class="r1-summary-strip"><div><b>Summary: </b>%s</div><div class="r1-summary-counts">%s</div></div>'
          % (sum_lead, counts_html))
    else:
        counts_html = "通过 %d 项 ｜ 失败 %d 项 ｜ 告警 %d 项 ｜ 跳过 %d 项" % (n_pass, n_fail, n_warn, n_skip)
        if overall == "PASS" and scope == "info":
            sum_lead = "本轮仅完成硬件清单采集与基础核对，未执行老化压力测试。"
        elif overall == "PASS" and target_burn_skipped:
            sum_lead = "本轮未执行所选部件的老化压力测试，不能作为该部件验收依据。"
        elif overall == "PASS":
            sum_lead = "本轮已完成%s验证，所有参与判定项均未检出硬件故障。" % E(scope_disp)
        else:
            sum_lead = "本轮%s检出未通过项，请重点查看下方标红的检测结论与实测依据。" % E(scope_disp)
        A('<div class="r1-summary-strip"><div><b>结论说明：</b>%s</div><div class="r1-summary-counts">%s</div></div>'
          % (sum_lead, counts_html))

    # ---------------- 4-Tile Executive Hardware KPI Grid ----------------
    kpi_tiles = [
        ("Processor (CPU)" if en else "处理器 (CPU)", kpi_cpu_val, kpi_cpu_sub),
        ("Memory (RAM)" if en else "系统内存 (RAM)", kpi_mem_val, kpi_mem_sub),
        ("Accelerators (GPU)" if en else "加速卡 (GPU)", kpi_gpu_val, kpi_gpu_sub),
        ("Storage & Power" if en else "存储与供电", kpi_sto_val, kpi_sto_sub),
    ]
    A('<div class="r1-kpi-grid">')
    for klbl, kval, ksub in kpi_tiles:
        A('<div class="r1-kpi-card"><div class="r1-kpi-label">%s</div>'
          '<div class="r1-kpi-val">%s</div><div class="r1-kpi-sub">%s</div></div>'
          % (E(klbl), E(kval), E(ksub)))
    A("</div>")

    A('<div class="r1-body">')

    cover = (EN_SCOPE_COVER if en else SCOPE_COVER).get(scope)
    if cover and not scope_missing and not target_burn_skipped:
        A('<div class="notice notice-info">%s</div>' % cover)

    if no_results:
        if en:
            A('<div class="notice notice-warn"><b>No check results were recorded; this report is invalid.</b> '
              "The test run did not complete normally. Please re-run and use the new report.</div>")
        else:
            A('<div class="notice notice-warn"><b>本次测试未产生任何判定结果，'
              "本报告无效。</b>测试过程未能正常完成，请重新测试后以新报告为准。</div>")
    elif scope_missing:
        if en:
            A('<div class="notice notice-warn"><b>Run aborted: no target component found for %s.</b> '
              "<b>This is not a hardware fault</b> — the selected component is not installed in this server.</div>"
              % E(scope_disp))
        else:
            A('<div class="notice notice-warn"><b>本轮测试未执行：所选的测试范围'
              "（%s）在本机上没有可测的部件。</b>"
              "<b>这不是硬件故障</b> —— 本机未安装该部件，测试无从进行。"
              "请确认是不是选错了测试范围、或者测错了机器，重新测试后以新报告为准。</div>"
              % E(scope_disp))
    elif overall == "FAIL":
        if en:
            A('<div class="notice notice-warn"><b>One or more checks failed; do not ship this server.</b> '
              "Inspect the red-highlighted items below.</div>")
        else:
            A('<div class="notice notice-warn"><b>本机存在未通过项，不建议出货。</b>'
              "请查看下方标红的测试项详情。</div>")
    elif target_burn_skipped:
        if en:
            A('<div class="notice notice-warn"><b>%s was selected, but burn-in stress was NOT executed; '
              "this report cannot be used for acceptance.</b> "
              "<b>This is not a hardware fault</b> — inventory and passive checks remain valid. %s</div>"
              % (E(scope_disp), ("Reason: %s." % E_rich(target_burn_why)) if target_burn_why else ""))
        else:
            A('<div class="notice notice-warn"><b>本轮选择的是%s，但该部件的老化压力测试'
              "<b>未执行</b>，本报告不能作为该部件的验收依据。</b>"
              "<b>这不是硬件故障</b> —— 已采集到的硬件信息与检查结论照常有效，"
              "只是这一轮没有对它做老化测试。%s请重新测试并完成该项后以新报告为准。</div>"
              % (E(scope_disp),
                 ("原因：%s。" % E_rich(target_burn_why)) if target_burn_why else ""))

    warn_items = [r for r in shown if r.get("status") == "WARN"]
    if warn_items:
        if en:
            A('<div class="notice notice-warn"><b>%d warning(s) below do not fail the verdict, '
              'but should be verified before shipment:</b><ul style="margin:6px 0 0;padding-left:22px">' % len(warn_items))
        else:
            A('<div class="notice notice-warn"><b>以下 %d 项为告警，不影响总体结论，'
              '但建议出货前确认：</b><ul style="margin:6px 0 0;padding-left:22px">' % len(warn_items))
        for r in warn_items:
            A("<li>%s：%s</li>" % (E(r.get("name")), E_rich(r.get("detail"))))
        A("</ul></div>")

    clock_src = str(meta.get("clock_source") or
                    ("network" if str(meta.get("clock_synced")) == "1" else "rtc"))
    if clock_src == "bmc":
        if en:
            A('<div class="notice notice-info">No network time source was reachable; report timestamps were taken from the BMC clock.</div>')
        else:
            A('<div class="notice notice-info">本机现场没有可用的网络时间源，'
              "报告时间取自本机管理控制器（BMC）的时钟。</div>")
    if str(meta.get("clock_suspect")) == "1" or clock_invalid:
        if en:
            A('<div class="notice notice-info">System clock could not be synchronized; timestamps are omitted or for reference only. Test results are unaffected.</div>')
        elif clock_src != "rtc":
            A('<div class="notice notice-info">已自动校时，但测试时间戳看起来仍有异常，'
              "以下时间仅供参考，测试内容与结论不受影响。</div>")
        else:
            A('<div class="notice notice-info">本机未能自动校时'
              "（现场无网络连接、连接不到时间服务器，管理控制器也未提供可用时钟），"
              "测试时间沿用主板 RTC 原有设置，可能不准。测试内容与结论不受影响。</div>")

    if meta.get("data_partition") in (None, "", "none"):
        if en:
            A('<div class="notice notice-warn">USB data partition was not found; report was written to volatile memory.</div>')
        else:
            A('<div class="notice notice-warn">本次测试未找到 U 盘数据分区，'
              "报告曾写入 /tmp（关机即丢失）。</div>")

    CN_SEC = ("一", "二", "三", "四", "五", "六", "七", "八")
    sec_no = [0]

    def SEC(title_zh, title_en=None):
        sec_no[0] += 1
        if en:
            return "<h2>%d. %s</h2>" % (sec_no[0], title_en or title_zh)
        return "<h2>%s、%s</h2>" % (CN_SEC[sec_no[0] - 1], title_zh)

    cpu_detail = scope_all or scope == "cpu"
    mem_detail = scope_all or scope == "mem"
    show_disk_inv = scope_all or scope == "disk"
    show_gpu_inv = scope_all or scope == "gpu"
    show_nic_inv = scope_all
    show_psu_inv = scope_all

    A(SEC("硬件清单", "Hardware Inventory"))
    if not scope_all:
        if en:
            A('<p class="sub">Scope is %s; tables below list platform identity and tested components only.</p>' % E(scope_disp))
        else:
            A('<p class="sub">本轮是%s，下表只列出<b>整机身份</b>与<b>本轮实际测试的部件</b>。'
              "这台机器上其它部件的详细信息本轮未列入本报告。</p>" % E(scope_disp))

    inv_no = [0]

    def INV(title_zh, title_en=None):
        inv_no[0] += 1
        return "<h3>1.%d %s</h3>" % (inv_no[0], (title_en or title_zh) if en else title_zh)

    A(INV("整机", "System"))
    A(public_kv_block(sysinfo))

    A(INV("CPU", "CPU"))
    cpus = data.cpus()
    A(public_table(cpus, "No CPU information detected" if en else "未检测到 CPU 信息"))
    cs = data.cpu_summary()
    pwr_lim = data.cpu_power_limit_text(lang=lang)
    if (cs or pwr_lim) and cpu_detail:
        cpu_kv = OrderedDict()
        if cs:
            cpu_kv["逻辑处理器"] = cs.get("CPU(s)")
            cpu_kv["每核线程"] = cs.get("Thread(s) per core")
            cpu_kv["每路核心"] = cs.get("Core(s) per socket")
            cpu_kv["物理插槽"] = cs.get("Socket(s)")
            cpu_kv["NUMA 节点"] = cs.get("NUMA node(s)")
            cpu_kv["架构"] = cs.get("Architecture")
            l3_raw = cs.get("L3 cache") or ""
            cpu_kv["L3 缓存"] = (l3_raw if en else re.sub(r"\s*\(\s*(\d+)\s+instances?\s*\)", r"（共 \1 组）", l3_raw)) or None
            cpu_kv["虚拟化"] = cs.get("Virtualization")
        if pwr_lim:
            cpu_kv["功耗上限"] = pwr_lim
        A(public_kv_block(cpu_kv))

    A(INV("内存", "Memory"))
    dimms = data.dimms()
    installed_mb, visible_mb = data.mem_capacity()
    if dimms and mem_detail:
        if en:
            A('<p class="sub">%d module(s) installed across %d total memory slots.</p>'
              % (len(dimms), data.dimm_slots_total()))
        else:
            A('<p class="sub">已装 %d 条，主板共 %d 个内存插槽。'
              "每条的厂商 / 颗粒型号 / 序列号如下，可逐条核对品牌与规格是否一致。</p>"
              % (len(dimms), data.dimm_slots_total()))
    if installed_mb and visible_mb:
        A(public_kv_block(OrderedDict([
            ("装机容量", ("%d GB (%d modules)" if en else "%d GB（%d 条）") % (installed_mb // 1024, len(dimms))),
            ("系统识别容量", "%d GB" % (visible_mb // 1024)),
        ])))
    if mem_detail:
        A(public_table(dimms, "No memory module details detected" if en else "未检测到内存条信息"))

    if show_disk_inv:
        A(INV("硬盘", "Storage Drives"))
        disks = data.disks(show_stress_col=disk_ran)
        if disks:
            if en:
                A('<p class="sub">Model, serial, firmware, capacity, and SMART health for installed drives.</p>')
            else:
                A('<p class="sub">下表为本机硬盘的型号 / 序列号 / 固件 / 容量与 SMART 健康状态。%s</p>'
                  % ("坏道类计数在压测前后的变化见下方「硬盘 SMART 复查」。" if smart_shown else ""))
            if data.raid_pd_keys() and not en:
                A('<p class="sub">标注为「阵列卡 PD<i>n</i>」的是接在阵列卡后面的物理盘 —— '
                  "它们在操作系统里看不到独立的盘符，这里的信息是通过阵列卡逐块读取的。</p>")
        A(public_table(disks, "No local drives detected" if en else "未检测到本机硬盘"))

        A(INV("阵列卡", "RAID / HBA Controllers"))
        A(public_table(data.raid(), "No RAID controller installed" if en else "未安装阵列卡"))

    if show_nic_inv:
        A(INV("网卡", "Network Interfaces"))
        nics = data.nics()
        if nics:
            if en:
                A('<p class="sub">Each physical port is brought up, tested via DHCP and gateway ping; unplugged ports do not fail the verdict.</p>')
            else:
                A('<p class="sub">每个网口都会拉起链路、用 DHCP 取地址并 ping 默认网关；'
                  "未接网线的口显示「未连接链路」，不计为故障。</p>")
                if data.virtual_nics():
                    A('<p class="sub">表中标注「不参与判定」的是本机管理控制器（BMC）'
                      "在操作系统里注册的虚拟网口，它是管理通道、不是这台机器对外的网口，"
                      "本身不接网线也拿不到网关，因此不计入网口数量、也不参与任何判定。</p>")
        A(public_table(nics, "No physical network interfaces detected" if en else "未检测到物理网卡"))

    if show_gpu_inv:
        A(INV("GPU 显卡", "GPUs"))
        gpus = data.gpus()
        if gpus:
            A(public_table(gpus))
        else:
            A('<p class="muted">%s</p>' % ("No discrete GPU installed" if en else "未安装独立显卡"))

    psus = []
    if show_psu_inv:
        A(INV("电源", "Power Supplies"))
        psus = data.psus()
        A(public_table(psus, "Not reported by BIOS" if en else "BIOS 未上报"))
    if any(not any(p.get(k) for k in ("厂商", "型号", "序列号", "额定功率"))
           for p in psus):
        if en:
            A('<p class="sub">Some PSU identity fields were left blank by BIOS and are shown as "—". Refer to the Power Supply check below for presence and AC status.</p>')
        else:
            A('<p class="sub">本机 BIOS 未填写部分电源模块的厂商 / 型号 / 序列号 / 额定功率，'
              "表中显示为「—」。这几项由主板 BIOS 提供，读不到不代表电源有问题 —— "
              "电源是否在位、是否进电，以第二节「电源」那一项的结论为准。</p>")

    # 判定行的渲染，三个小节共用一份（结构化现代检验表）
    def result_list(rows):
        if not rows:
            return
        h_name = "Check Item" if en else "检测项目"
        h_st = "Status" if en else "状态"
        h_det = "Basis & Measured Detail" if en else "判定依据与实测说明"
        A('<div class="tablewrap"><table class="check-table"><thead><tr>'
          '<th>%s</th><th>%s</th><th>%s</th></tr></thead><tbody>'
          % (h_name, h_st, h_det))
        for r in rows:
            st = r.get("status", "SKIP")
            A('<tr class="result-row r-%s">'
              '<td class="ck-name"><span class="rn">%s</span></td>'
              '<td class="ck-st"><span class="badge b-%s">%s</span></td>'
              '<td class="ck-detail"><span class="rd">%s</span></td></tr>'
              % (st, E(r.get("name")), st, st, E_rich(r.get("detail"))))
        A("</tbody></table></div>")

    def metrics_of(group):
        return [m for m in data.metrics if m.get("group") == group]

    def metric_kv(group):
        return public_kv_block(OrderedDict(
            (metric_key_cn(m.get("key")), m.get("value")) for m in metrics_of(group)))

    def metric_table(group, col="项目"):
        """把一组零散数值排成两列表格。

        值长的时候（内存两种颗粒型号并排、网卡型号加一长串固件版本）
        kv_block 那个网格会折得很难看 —— 表格反而稳。
        """
        return public_table([OrderedDict([(col, metric_key_cn(m.get("key"))),
                                   ("实测值", m.get("value"))])
                      for m in metrics_of(group)])

    # 这里以前还有一个 metric_value(key)：按 key 去 bench 组里捞一个数。
    # 它唯一的调用点是那张"实测数值汇总"表，表删掉之后函数留在了原地 ——
    # 一个谁也不调的函数看着像"这个数还有别的地方在用"，下次改 bench 组的
    # key 名时会有人特意去维护它。删掉重构后没人走的死路，和删那张表是一件事。

    # ⚠️ **性能基准这一节里没有"参考值 / 是否达标"这种东西，也不要再加回来。**
    #    这张盘是插上就跑、无人值守的，没有任何地方能拿到"这台机器应该达到多少"——
    #    凭空印一个数上去，等于我们替客户定了一个他没定过的标准，再拿它去说
    #    这台机器行不行。**报告里只有实测值**，谁做验收谁拿自己那份要求来对。
    #    tests/test-report-render.sh 里有一组断言钉着这一点。

    # ================================================================
    # 「配置核对」整节只在真的核对了什么的时候才出现。
    #
    # 单项专测里这一节大多只剩一两条（硬盘专测就只剩「硬盘型号一致性」），
    # 而「平台关键设置」「核对依据的实测值」「固件版本清单」三张表回答的是
    # "这台机器整体装得对不对"—— 那是全量报告和「仅导出信息」那一档的事，
    # 一份硬盘测试单上不需要（用户 2026-08-11 明确点名了这三张表）。
    plat = metrics_of("platform") if scope_all else []
    conf_m = metrics_of("conform") if scope_all else []
    fwrows = data.firmware_rows() if scope_all else []
    conform_shown = bool(conform_rows or plat or conf_m or fwrows)

    if conform_shown:
        A(SEC("配置核对", "Configuration Verification"))
        if en:
            A('<p class="sub">Verifies component uniformity, firmware consistency, and platform profile settings.</p>')
        else:
            A('<p class="sub">这一节回答的是「这台机器装的东西对不对、齐不齐、一不一致」。'
              "同规格的部件在同一台机器里应当型号一致、固件版本一致；"
              "整机序列号在主板与管理控制器两处应当对得上。</p>")

        conf_no = [0]

        def CSUB(title_zh, title_en=None):
            conf_no[0] += 1
            return "<h3>%d.%d %s</h3>" % (sec_no[0], conf_no[0], (title_en or title_zh) if en else title_zh)

        A(CSUB("核对结论", "Verification Summary"))
        if conform_rows:
            result_list(conform_rows)
        else:
            A('<p class="muted">%s</p>' % ("No configuration checks recorded." if en else "本次未产生配置核对结论。"))

        if plat:
            A(CSUB("平台关键设置", "Platform Settings"))
            if en:
                A('<p class="sub">Actual firmware/OS platform settings observed; informational only.</p>')
            else:
                A('<p class="sub">以下为操作系统读到的实际状态，可与订单要求逐项比对。'
                  "这些是主板设置项，与硬件好坏无关。</p>")
            A(metric_kv("platform"))

        if conf_m:
            A(CSUB("核对依据的实测值", "Supporting Measurements"))
            if en:
                A('<p class="sub">Measured values backing the verification items above.</p>')
            else:
                A('<p class="sub">上面每一条结论所依据的原始读数，逐项列在这里。</p>')
            A(metric_table("conform"))

        if fwrows:
            A(CSUB("固件版本清单", "Firmware Inventory"))
            if en:
                A('<p class="sub">Summary of observed firmware revisions across components in this server.</p>')
            else:
                A('<p class="sub">同一批次的机器，这张表应当逐行一致。'
                  "本表只汇总本机实测到的版本号，不做批次间比对。</p>")
            A(public_table(fwrows))

    bench_disk = data.bench_disk_rows()
    bench_shown = bool(bench_rows or bench_disk)
    if bench_shown:
        A(SEC("性能基准", "Performance Benchmarks"))
        if en:
            A('<p class="sub">Measured on an idle system prior to burn-in. <b>Measured values are reported as-is with no pass/fail threshold and do not affect the overall verdict.</b></p>')
        else:
            A('<p class="sub">以下数值在机器空闲时测得（不与老化压测同时进行，'
              "否则数值会被互相干扰）。<b>本节只如实报出实测数值，不做合格与否的判断，"
              "也不影响整机结论</b> —— 不同用途对性能的要求各不相同，"
              "请对照贵方的验收要求核对这些数值。</p>")
        bench_no = [0]

        def BSUB(title_zh, title_en=None):
            bench_no[0] += 1
            return "<h3>%d.%d %s</h3>" % (sec_no[0], bench_no[0], (title_en or title_zh) if en else title_zh)

        if bench_rows:
            A(BSUB("各项结论", "Benchmark Results"))
            result_list(bench_rows)

        if bench_disk:
            if any("顺序写带宽" in r for r in bench_disk):
                title, title_en, way = "硬盘顺序读写带宽", "Sequential Read/Write Disk Bandwidth", "顺序读写"
                safety = ""
            else:
                title, title_en, way = "硬盘顺序读带宽", "Sequential Read Disk Bandwidth", "顺序读"
                safety = "本项全程只从硬盘读取、未向硬盘写入任何数据，盘上原有数据不受影响。"
            A(BSUB(title, title_en))
            if en:
                A('<p class="sub">128KB sequential transfer per drive. Read-only mode writes zero bytes to storage.</p>')
            else:
                A('<p class="sub">128KB 大块%s，逐块单独测量。%s'
                  "「测试口径」一列是本次实际使用的参数，格式为"
                  "「引擎_方向_块大小_队列深度_线程数」。</p>" % (way, safety))
            A(public_table(bench_disk))

    budget = meta.get("budget") or {}

    def bsec(key):
        try:
            return int(budget.get(key) or 0)
        except (TypeError, ValueError):
            return 0

    burn_ran = bsec("cpu_secs") + bsec("mem_secs") + bsec("gpu_secs") + bsec("disk_secs") > 0

    # ================================================================
    A(SEC("压力测试结果", "Stress Test Results") if burn_ran else SEC("其他检查结论", "Additional Checks"))
    sub_prefix = sec_no[0]

    if burn_ran:
        dur = OrderedDict([
            ("测试模式" if not en else "Profile", prof_disp),
            ("计划总时长" if not en else "Planned Duration", fmt_dur(meta.get("planned_secs"))),
            ("实际总耗时" if not en else "Actual Elapsed", fmt_dur(meta.get("elapsed_secs"))),
        ])
        for label_zh, label_en, key, is_shown in (
            ("CPU 压测时长", "CPU Stress Duration", "cpu_secs", bsec("cpu_secs") > 0),
            ("内存压测时长", "Memory Stress Duration", "mem_secs", bsec("mem_secs") > 0),
            ("硬盘压测时长", "Disk Stress Duration", "disk_secs", disk_ran),
            ("GPU 压测时长", "GPU Stress Duration", "gpu_secs", bsec("gpu_secs") > 0),
        ):
            if is_shown:
                dur[label_en if en else label_zh] = fmt_dur(budget.get(key))
        if bsec("bench_secs") > 0:
            dur["Benchmark Duration" if en else "性能基准耗时"] = fmt_dur(budget.get("bench_secs"))
        A(public_kv_block(dur))

        conc = [n for n, k in (("CPU", "cpu_secs"), ("Memory" if en else "内存", "mem_secs"), ("GPU", "gpu_secs"))
                if bsec(k) > 0]
        if en:
            lead = "Concurrent %s stress run." % " / ".join(conc) if len(conc) > 1 else (
                "Dedicated %s stress run." % conc[0] if len(conc) == 1 else "Dedicated disk stress run."
            )
            A('<p class="sub">%s</p>' % lead)
        else:
            if len(conc) > 1:
                lead = "%s 三项并发压测（互不占用彼此的时间，选多长测多长）。" % " / ".join(conc) \
                    if len(conc) == 3 else \
                    "%s 并发压测（互不占用彼此的时间，选多长测多长）。" % " / ".join(conc)
            elif len(conc) == 1:
                lead = "本轮为 %s 专项压测，全部时长都用在这一项上。" % conc[0]
            else:
                lead = "本轮为硬盘专项压测。"
            A('<p class="sub">%s%s</p>'
              % (lead, "硬盘单独测试，不与上述项目同时进行，所以以上时长不能直接相加算总耗时。"
                 if disk_ran and conc else ""))
    else:
        if en:
            A('<p class="sub">No burn-in stress testing was executed on this run; items below reflect inventory and passive checks only.</p>')
        else:
            A('<p class="sub">本轮<b>未进行老化压力测试</b>，以下为采集与配置检查阶段产生的结论。'
              "各部件的可靠性需另行安排老化测试后才能判断。</p>")

    sub_no = [0]

    def SUB(title_zh, title_en=None):
        sub_no[0] += 1
        return "<h3>%d.%d %s</h3>" % (sub_prefix, sub_no[0], (title_en or title_zh) if en else title_zh)

    A(SUB("各项结论", "Per-Item Results"))
    result_list(other_rows)

    if scope == "cpu":
        pkg = data.pkg_temp_series()
        if len(pkg) >= 1:
            A(SUB("逐颗 CPU 满载温度", "Per-Socket CPU Package Temperatures"))
            if not en:
                A('<p class="sub">多路机器上一颗温度明显高于另一颗，通常是散热器安装'
                  "或风道的问题，而不是 CPU 本身有毛病。以下为压测全程的逐颗读数。</p>")
            A(public_table([OrderedDict([
                ("物理 CPU", "第 %d 颗" % (int(k) + 1)),
                ("峰值温度", "%d°C" % max(v)),
                ("平均温度", "%d°C" % round(sum(v) / len(v))),
            ]) for k, v in sorted(pkg.items(), key=lambda kv: int(kv[0]))]))
            if len(pkg) > 1:
                A(svg_line_chart(
                    [(("CPU %d" if en else "第 %d 颗") % (int(k) + 1), v)
                     for k, v in sorted(pkg.items(), key=lambda kv: int(kv[0]))],
                    y_label="°C", y_suffix="°C", lang=lang))

    if scope == "mem":
        ecc = data.ecc_delta_rows()
        if ecc:
            A(SUB("逐条内存 ECC 计数（压测前后对比）", "Per-DIMM ECC Delta (Pre vs Post)"))
            if not en:
                A('<p class="sub">ECC 是内存的纠错机制。<b>可纠正错误</b>已被硬件自动纠正、'
                  "数据没有出错；<b>不可纠正错误</b>才是必须更换的信号。"
                  "本表列出压测前后每一条内存的计数，便于定位是哪一条。</p>")
            A(public_table(ecc))

    if scope == "gpu":
        gs_detail = data.gpu_series()
        clocks = [(("GPU%s " % i) + (gs_detail[i]["name"] or ""), gs_detail[i]["clock"])
                  for i in sorted(gs_detail, key=lambda x: int(x) if str(x).isdigit() else 0)
                  if gs_detail[i]["clock"]]
        fans = [(("GPU%s " % i) + (gs_detail[i]["name"] or ""), gs_detail[i]["fan"])
                for i in sorted(gs_detail, key=lambda x: int(x) if str(x).isdigit() else 0)
                if gs_detail[i]["fan"]]
        if clocks or fans:
            A(SUB("逐卡满载频率 / 风扇曲线", "Per-GPU Clock & Fan Curves"))
            if not en:
                A('<p class="sub">满载期间的实测读数。频率随温度下降是显卡的正常保护行为；'
                  "这里<b>只如实报出读数，不做合格与否的判断</b>——"
                  "不同型号的显卡满载频率差别很大，请对照该型号的规格核对。</p>")
            if clocks:
                A(public_chart(clocks, y_label="MHz", y_suffix="MHz"))
            if fans:
                A(public_chart(fans, y_label="%", y_suffix="%"))

    if scope == "disk":
        sm = data.smart_delta_rows()
        if sm:
            A(SUB("逐盘 SMART 关键项（压测前后对比）", "Per-Drive SMART Delta (Pre vs Post)"))
            if not en:
                A('<p class="sub">下表为每块盘在压测前后的关键计数。'
                  "<b>数值没有变化说明这一轮压测没有引入新的坏道</b>；"
                  "「—」表示该型号的盘不提供这一项。"
                  "本表只列参与判定的项目。</p>")
            A(public_table(sm))

    def thr(key, default):
        try:
            v = (meta.get("thresholds") or {}).get(key)
            return int(float(v))
        except (TypeError, ValueError):
            return default

    CPU_TEMP_WARN, CPU_TEMP_FAIL = thr("cpu_temp_warn", 95), thr("cpu_temp_fail", 100)
    GPU_TEMP_WARN, GPU_TEMP_FAIL = thr("gpu_temp_warn", 90), thr("gpu_temp_fail", 95)
    gpu_thr_src = ""
    try:
        if int((meta.get("thresholds") or {}).get("gpu_temp_from_card") or 0) == 1:
            gpu_thr_src = ", both reported by GPU firmware" if en else "，两条线均取自显卡自身上报的限值"
    except (TypeError, ValueError):
        gpu_thr_src = ""
    phase_series = data.sys_series_by_phase()

    def render_sys_phase(title_zh, title_en, note_zh, note_en, series):
        temps, freqs, powers = series
        if not (temps or freqs or powers):
            return
        A(SUB(title_zh, title_en))
        A('<p class="sub">%s</p>' % (note_en if en else note_zh))
        if temps:
            if en:
                A('<p class="sub">Peak Temperature %d°C (Warn %s°C, Fail %s°C)</p>'
                  % (max(temps), CPU_TEMP_WARN, CPU_TEMP_FAIL))
            else:
                A('<p class="sub">温度峰值 %d°C（告警线 %s°C，判故障线 %s°C）</p>'
                  % (max(temps), CPU_TEMP_WARN, CPU_TEMP_FAIL))
            A(svg_line_chart([("CPU Temp" if en else "CPU 温度", temps)], y_label="°C", y_suffix="°C", lang=lang))
        else:
            A('<p class="sub">%s</p>' % ("Platform did not report CPU temperature." if en else "平台未提供温度读数"))
        if freqs:
            A(svg_line_chart([("CPU Avg Freq" if en else "CPU 平均频率", freqs)], y_label="MHz", y_suffix="MHz", lang=lang))
        if powers:
            if en:
                A('<p class="sub">Peak Package Power %d W (summed across sockets)</p>' % max(powers))
            else:
                A('<p class="sub">封装功耗峰值 %d W（读自 RAPL 能量计数器，多路 CPU 已求和）</p>'
                  % max(powers))
            A(svg_line_chart([("CPU Package Power" if en else "CPU 封装功耗", powers)], y_label="W", y_suffix="W", lang=lang))

    render_sys_phase(
        "CPU 温度 / 频率 / 功耗曲线",
        "CPU Temperature / Frequency / Power",
        "采样间隔 5 秒，以下曲线仅覆盖 CPU / 内存并发压测阶段。"
        "硬盘压测单独计时，不混入本图；读不到的项目不画图，不影响判定。",
        "5s sampling interval covering the concurrent CPU/memory burn-in phase.",
        phase_series.get("cpu", ([], [], [])),
    )
    render_sys_phase(
        "硬盘压测期间 CPU 温度 / 频率 / 功耗曲线",
        "CPU Telemetry During Disk Stress",
        "采样间隔 5 秒。硬盘压测与 CPU / 内存 / GPU 分开计时，"
        "以下读数只记录硬盘阶段，不代表 CPU / 内存满载表现。",
        "5s sampling interval recorded during the dedicated disk stress phase.",
        phase_series.get("disk", ([], [], [])),
    )

    gs = data.gpu_series()
    if gs:
        A(SUB("GPU 温度 / 功耗曲线", "GPU Temperature / Power"))
        temp_series, power_series = [], []
        card_means, peak_candidates, peak_p = [], [], []
        for idx in sorted(gs.keys(), key=lambda x: int(x) if str(x).isdigit() else 0):
            label = "GPU%s %s" % (idx, gs[idx]["name"])
            temp_series.append((label, gs[idx]["temp"]))
            power_series.append((label, gs[idx]["power"]))
            if gs[idx]["temp"]:
                card_means.append(sum(gs[idx]["temp"]) / len(gs[idx]["temp"]))
                peak_candidates.append((max(gs[idx]["temp"]), idx))
            if gs[idx]["power"]:
                peak_p.append("GPU%s %dW" % (idx, max(gs[idx]["power"])))
        if card_means and peak_candidates:
            top_temp, top_idx = max(peak_candidates,
                                    key=lambda x: (x[0], -int(x[1])
                                                   if str(x[1]).isdigit() else 0))
            all_card_avg = sum(card_means) / len(card_means)
            if en:
                A('<p class="sub">Average across %d GPU(s): %.1f°C; peak GPU%s %d°C (Warn %s°C, Fail %s°C%s)</p>'
                  % (len(card_means), all_card_avg, E(top_idx), top_temp,
                     GPU_TEMP_WARN, GPU_TEMP_FAIL, gpu_thr_src))
            else:
                A('<p class="sub">全部 %d 张卡全程平均温度 %.1f°C；最高温为 GPU%s %d°C'
                  '（告警线 %s°C，判故障线 %s°C%s）</p>'
                  % (len(card_means), all_card_avg, E(top_idx), top_temp,
                     GPU_TEMP_WARN, GPU_TEMP_FAIL, gpu_thr_src))
        A(public_chart(temp_series, y_label="°C", y_suffix="°C"))
        if peak_p:
            if en:
                A('<p class="sub">Per-GPU Peak Power: %s</p>' % E(", ".join(peak_p)))
            else:
                A('<p class="sub">逐卡功耗峰值：%s</p>' % E("、".join(peak_p)))
        A(public_chart(power_series, y_label="W", y_suffix="W"))
        if en:
            A('<p class="sub">5s sampling from GPU driver telemetry; missed samples are not backfilled.</p>')
        else:
            A('<p class="sub">采样间隔 5 秒，数据取自显卡驱动的实时读数。'
              "图中只显示成功取得的采样点；采样失败处不沿用旧值补齐。</p>")

    fio = data.fio_results()
    if fio:
        A(SUB("硬盘性能数据", "Disk Stress Throughput"))
        A(public_table(fio))

    INTERNAL_ONLY_METRICS = {
        ("cpu", "失败压测项"), ("mem", "测试工具"),
        ("gpu", "显存ECC可纠正"), ("gpu", "显存ECC不可纠正"),
        ("gpu", "显存重映射不可纠正行"),
        ("gpu", "显存ECC分项-SRAM可纠正"), ("gpu", "显存ECC分项-SRAM不可纠正"),
        ("gpu", "显存ECC分项-DRAM可纠正"), ("gpu", "显存ECC分项-DRAM不可纠正"),
        ("gpu", "缓存历史可纠正"), ("gpu", "缓存历史不可纠正"),
    }
    INTERNAL_ONLY_GPU_LOAD_KEYS = {
        "满载最低频率MHz", "满载平均频率MHz", "满载平均功耗W",
        "峰值风扇转速%", "距温度上限最小余量", "距降频阈值最小余量",
        "热降频采样占比",
    }

    def _internal_only(m):
        g, k = m.get("group"), m.get("key")
        if (g, k) in INTERNAL_ONLY_METRICS:
            return True
        return bool(re.match(r"^gpu\d+$", str(g or ""))) and k in INTERNAL_ONLY_GPU_LOAD_KEYS

    OWN_SECTION_GROUPS = {"platform", "conform"} | ({"bench"} if bench_shown else set())
    shown_metrics = [m for m in data.metrics
                     if not _internal_only(m)
                     and m.get("group") not in OWN_SECTION_GROUPS]
    if shown_metrics:
        A(SUB("其他实测指标", "Additional Measured Metrics"))
        groups = OrderedDict()
        for m in shown_metrics:
            groups.setdefault(m.get("group"), []).append(m)
        rows = []
        for g, items in groups.items():
            for it in items:
                rows.append(OrderedDict([
                    ("分组", g if en else metric_group_cn(g)),
                    ("指标", metric_key_cn(it.get("key"))),
                    ("数值", it.get("value")),
                ]))
        A(public_table(rows))

    A(SEC("原始日志", "Raw Telemetry Logs"))
    A('<p class="sub">%s</p>' % (
        "Supporting raw hardware telemetry captured during this run."
        if en else "以下为支撑本报告结论的原始采集输出。"
    ))

    for title, title_en, rel, only in [
        ("主板与整机信息（BIOS 记录）", "System & Motherboard (BIOS DMI)", "dmidecode.txt", "whole"),
        ("CPU 详细信息", "CPU Details", "lscpu.txt", "cpu"),
        ("内存条明细", "Memory Module Details", "dmidecode-memory.txt", "mem"),
        ("PCI 设备列表", "PCI Device List", "lspci.txt", "whole"),
        ("块设备列表", "Block Device List", "lsblk.txt", "disk"),
        ("网卡信息", "Network Interfaces", "nic-summary.txt", "whole"),
        ("网卡连通性测试", "Network Connectivity Test", "nic-test.txt", "whole"),
        ("电源信息", "Power Supply Details", "dmidecode-psu.txt", "whole"),
        ("IPMI 传感器读数", "BMC Sensor Readings", "ipmi-sensors.txt", "whole"),
        ("BMC 电源相关事件", "BMC Power Events", "ipmi-sel-psu.txt", "whole"),
        ("IPMI 事件日志（测前）", "BMC Event Log (Pre)", "ipmi-sel-pre.txt", "whole"),
        ("IPMI 事件日志（测后）", "BMC Event Log (Post)", "ipmi-sel-post.txt", "whole"),
        ("阵列卡信息", "RAID Controller Info", "storcli-show.txt", "disk"),
        ("GPU 详细信息", "GPU Details", "gpu-smi-full.txt", "gpu"),
        ("温度传感器（测后）", "Temperature Sensors (Post)", "sensors-post.txt", None),
        ("CPU 压测日志", "CPU Stress Log", "stress/cpu-stress-ng.log", None),
        ("内存压测日志", "Memory Stress Log", "stress/mem-stressapptest.log", None),
        ("硬盘压测日志（随机）", "Disk Stress Log (Random)", "stress/fio-rand.log", None),
        ("GPU 压测日志", "GPU Stress Log", "stress/gpu-burn.log", None),
        ("显卡数据传输带宽测试", "GPU Host-Device Bandwidth", "bench/gpu-bandwidth.log", None),
        ("显卡间互联带宽测试", "GPU Peer-to-Peer Bandwidth", "bench/gpu-p2p.log", None),
        ("CPU 浮点算力测试", "CPU Compute Benchmark", "bench/cpu-linpack.log", None),
        ("内存带宽测试", "Memory Bandwidth Benchmark", "bench/mem-bandwidth.log", None),
        ("内核日志中的硬件错误", "Kernel Hardware Errors", "dmesg-errors.txt", None),
        ("内核日志（压测期间新增）", "Kernel Log Delta", "dmesg-delta.txt", None),
    ]:
        if only is None or scope_all or only == scope:
            A(raw_file_block(data, title_en if en else title, rel))

    open_src = meta.get("open_source_url") or "https://github.com/yiyezq162/KLBurn"
    ver = E(meta.get("klburn_version") or "2.0.0")
    attrib = (meta.get("internal_attribution_en") or meta.get("internal_attribution") or "") if en else (meta.get("internal_attribution") or "")
    if not attrib and clean(meta.get("display_name")):
        attrib = ("Built by %s" if en else "由 %s 构建") % clean(meta.get("display_name"))
    A("<footer>")
    if en:
        A("Generated automatically from live hardware measurements without manual modification. Report ID: %s"
          % E(os.path.basename(data.run_dir)))
        right_txt = ("%s · Report Version %s" % (E(attrib), ver)) if attrib else ("Report Version %s" % ver)
        A('<div class="footer-row"><span>Open Source: <code>%s</code></span><span>%s</span></div>'
          % (E(open_src), right_txt))
    else:
        A("本报告自动生成，所有数据来自被测机器实测采集，未经人工修改。报告编号：%s"
          % E(os.path.basename(data.run_dir)))
        right_txt = ("%s · 报告版本 %s" % (E(attrib), ver)) if attrib else ("报告版本 %s" % ver)
        A('<div class="footer-row"><span>项目开源地址：<code>%s</code></span><span>%s</span></div>'
          % (E(open_src), right_txt))
    A("</footer></div></div>")
    A(embed_customer_json_script(customer_payload))

    html_lang = "en" if en else "zh-CN"
    doc_title = ("Factory Test Report %s" if en else "出厂测试报告 %s") % E(serial)
    doc = ('<!DOCTYPE html><html lang="%s"><head><meta charset="utf-8">'
           '<meta name="viewport" content="width=device-width,initial-scale=1">'
           "<title>%s</title><style>%s</style></head><body>%s</body></html>"
           % (html_lang, doc_title, CSS, "".join(H)))
    if return_customer:
        return doc, customer_payload
    return doc


# ============================================================ main

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run-dir", required=True)
    ap.add_argument("--out", default=None)
    ap.add_argument("--lang", default=None, choices=("zh", "en"))
    a = ap.parse_args()

    if not os.path.isdir(a.run_dir):
        print("run-dir does not exist: %s" % a.run_dir, file=sys.stderr)
        return 1

    data = Data(a.run_dir)
    out = a.out or os.path.join(a.run_dir, "report.html")
    lang = normalize_lang(a.lang or data.meta.get("lang") or os.environ.get("KLBURN_REPORT_LANG") or "zh")

    try:
        doc, customer_payload = build_html(data, lang=lang, return_customer=True)
    except Exception as e:  # 报告生成失败绝不能吞掉原始数据
        import traceback
        print("Report generator failed: %s" % e, file=sys.stderr)
        traceback.print_exc()
        return 1

    with open(out, "w", encoding="utf-8") as f:
        f.write(doc)

    try:
        write_customer_json(a.run_dir, customer_payload)
    except OSError as e:
        print("Warning: failed to write customer_report.json: %s" % e, file=sys.stderr)

    print("Report written: %s (%.1f KB)" % (out, os.path.getsize(out) / 1024.0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
