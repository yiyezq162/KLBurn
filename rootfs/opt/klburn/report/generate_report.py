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
    return _EMPH.sub(r"<b>\1</b>", E(s))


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
    # 真机 out 目录里见过的：TBD by OEM 经 get_serial 的 tr -cd 会变成 TBDbyOEM
    "tbd by oem", "not applicable",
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
                       "check_gpu_load")),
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
        if cur is None:
            continue
        if expect_type:
            if raw.strip():
                cur["type"] = raw.strip()
                expect_type = False
            continue
        if raw.startswith(("\t", "    ")) and ":" in raw:
            k, _, v = raw.strip().partition(":")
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
                   y_min=None, y_max=None):
    """
    series: [(label, [数值, ...]), ...]  —— x 轴按采样序号等距
    返回一段 <svg>，纯手写，不依赖任何图表库。
    """
    series = [(lab, [v for v in vals if v is not None]) for lab, vals in series]
    series = [(lab, vals) for lab, vals in series if len(vals) >= 2]
    if not series:
        return '<p class="muted">（无采样数据）</p>'

    # pad_l 是留给 Y 轴刻度文字的宽度。刻度用 text-anchor="end" 贴着 pad_l-8 画，
    # 所以它必须容得下最长的一条刻度（"28935MB" / "3000MHz" 这种 7 个字符）。
    # 58 太紧，1.8.0 转 PDF 时最左边一列被切掉了半个字。
    pad_l, pad_r, pad_t, pad_b = 70, 16, 16, 34
    plot_w = width - pad_l - pad_r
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
    GRID = 'stroke="#eef0f3" stroke-width="1"'
    AXIS = 'font-size="11" fill="#8a9099" font-family="sans-serif"'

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
    parts.append('<text x="%.1f" y="%.1f" class="axis" %s>采样开始</text>'
                 % (pad_l, height - 10, AXIS))
    parts.append('<text x="%.1f" y="%.1f" class="axis" %s text-anchor="end">采样结束</text>'
                 % (width - pad_r, height - 10, AXIS))
    if y_label:
        parts.append('<text x="6" y="12" class="axis" %s>%s</text>' % (AXIS, E(y_label)))

    for idx, (label, vals) in enumerate(series):
        color = PALETTE[idx % len(PALETTE)]
        pts = " ".join("%.1f,%.1f" % (px(i, len(vals)), py(v)) for i, v in enumerate(vals))
        parts.append('<polyline points="%s" fill="none" stroke="%s" stroke-width="2" '
                     'stroke-linejoin="round"/>' % (pts, color))

    # 图例
    lx = pad_l
    for idx, (label, vals) in enumerate(series):
        color = PALETTE[idx % len(PALETTE)]
        peak = max(vals)
        txt = "%s (峰值 %.0f%s)" % (label, peak, y_suffix)
        parts.append('<rect x="%.1f" y="%.1f" width="10" height="10" fill="%s"/>'
                     % (lx, pad_t - 2, color))
        parts.append('<text x="%.1f" y="%.1f" class="legend" '
                     'font-size="11" fill="#333" font-family="sans-serif">%s</text>'
                     % (lx + 14, pad_t + 7, E(txt)))
        lx += 14 + max(90, len(txt) * 7.2)
        if lx > width - 120:
            lx = pad_l
            pad_t += 14

    parts.append("</svg>")
    return "".join(parts)


# ============================================================ 采集数据装配

class Data(object):
    def __init__(self, run_dir):
        self.run_dir = run_dir
        self.raw = os.path.join(run_dir, "raw")
        self.meta = read_json(os.path.join(run_dir, "meta.json"))
        self.results = read_jsonl(os.path.join(run_dir, "results.jsonl"))
        self.metrics = read_jsonl(os.path.join(run_dir, "metrics.jsonl"))
        self.dmi = parse_dmidecode(read_text(os.path.join(self.raw, "dmidecode.txt")))
        self._sensors = None

    def rawpath(self, *p):
        return os.path.join(self.raw, *p)

    # ---------- IPMI 传感器 ----------
    # BMC 传感器表的输出 -> {传感器名(小写): 读数}
    # （说明写成 # 注释而不是 docstring：那条"文案里不许出现工具名"的守卫
    #  用 "[^"]*" 抠字符串，会把三引号 docstring 整块当成一个字符串扫，
    #  里面同时有中文和工具名就误报。见 test-hw-checks.sh 里的说明。）
    def ipmi_sensors(self):
        if self._sensors is None:
            d = {}
            for line in read_text(self.rawpath("ipmi-sensors.txt")).splitlines():
                parts = [p.strip() for p in line.split("|")]
                if len(parts) >= 2 and parts[0]:
                    d.setdefault(parts[0].lower(), parts[1])
            self._sensors = d
        return self._sensors

    # ---------- 整机 ----------
    def system(self):
        sysinfo = dmi_first(self.dmi, "System Information")
        board = dmi_first(self.dmi, "Base Board Information")
        bios = dmi_first(self.dmi, "BIOS Information")
        chassis = dmi_first(self.dmi, "Chassis Information")
        return OrderedDict([
            ("整机厂商", clean(sysinfo.get("Manufacturer"))),
            ("整机型号", clean(sysinfo.get("Product Name"))),
            ("整机序列号", clean_machine_serial(sysinfo.get("Serial Number")) or self.meta.get("serial")),
            ("主板厂商", clean(board.get("Manufacturer"))),
            ("主板型号", clean(board.get("Product Name"))),
            ("主板序列号", clean_machine_serial(board.get("Serial Number"))),
            ("机箱类型", clean(chassis.get("Type"))),
            ("BIOS 厂商", clean(bios.get("Vendor"))),
            ("BIOS 版本", clean(bios.get("Version"))),
            ("BIOS 日期", clean(bios.get("Release Date"))),
        ])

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
        return out

    def cpu_summary(self):
        lscpu = read_json(self.rawpath("lscpu.json"))
        d = {}
        for item in (lscpu.get("lscpu") or []):
            f = item.get("field", "").rstrip(":")
            d[f] = item.get("data")
        return d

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
        pat = re.compile(r"^(psu|ps)_?%s[\s_-]*(vin|ac[_ ]?in|input[_ ]?volt|pin)" % re.escape(str(idx)))
        for name, val in self.ipmi_sensors().items():
            if not pat.match(name):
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
        v = self.psu_ac_state(idx)
        return v if v is not None else self.psu_ac_state_sdr(idx)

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

    def psus(self):
        out = []
        for i, b in enumerate(dmi_blocks(self.dmi, "System Power Supply"), 1):
            p = b["props"]
            loc = clean(p.get("Location")) or clean(p.get("Name")) or ("PSU%d" % i)
            m = re.search(r"\d+", loc)
            # 幽灵槽位不列 —— 但 BMC 读到这一路进电时它就不是幽灵（见 ID_KEYS 上面）
            if (self._psu_is_phantom(p)
                    and self.psu_ac_state_any(m.group(0) if m else i) != "正常"):
                continue
            out.append(OrderedDict([
                ("位置", loc),
                ("厂商", clean(p.get("Manufacturer"))),
                ("型号", clean(p.get("Model Part Number"))),
                ("序列号", clean(p.get("Serial Number"))),
                ("额定功率", self.psu_capacity(p.get("Max Power Capacity"))),
                ("交流输入", self.psu_ac_state_any(m.group(0) if m else i)),
                ("状态", dmi_status_cn(p.get("Status"))),
            ]))
        return out

    # ---------- 硬盘 ----------
    def raid_pd_keys(self):
        """阵列卡后端物理盘的 SMART key -> [(逻辑盘名, 设备号), ...]

        阵列卡跑 RAID 模式时物理盘没有 /dev 节点，它们的 SMART 是通过阵列卡
        透传读的（`smartctl -d megaraid,N`），落盘文件名形如 sda-pd8.norm.json。
        """
        d = self.rawpath("smart-pre")
        out = []
        if not os.path.isdir(d):
            return out
        for f in sorted(os.listdir(d)):
            m = re.match(r"^(.+)-pd(\d+)\.norm\.json$", f)
            if m:
                out.append((m.group(1), m.group(2)))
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

            out.append(OrderedDict([
                ("设备", path),
                ("型号", clean(sm.get("model")) or clean(d.get("model"))),
                ("序列号", clean(sm.get("serial")) or clean(d.get("serial"))),
                ("固件", clean(sm.get("firmware"))),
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
        for vd, n in self.raid_pd_keys():
            sm = read_json(self.rawpath("smart-pre", "%s-pd%s.norm.json" % (vd, n)), {})
            smp = read_json(self.rawpath("smart-post", "%s-pd%s.norm.json" % (vd, n)), {})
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
            out.append(OrderedDict([
                ("接口名", n),
                ("型号", grab(drv, "model")),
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
            ]))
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
            m = re.match(r"^([0-9a-f]{2,4}:?[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f])\s", line, re.I)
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
            for _bdf, name in pci_models:
                cards.append(OrderedDict([
                    ("控制器", None),
                    ("型号", name),
                    ("控制器自报", None),
                    ("序列号", None),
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
            m = re.search(r"(?:[0-9A-Fa-f]{8}:)?([0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}\.[0-7])",
                          value or "")
            return m.group(1).lower() if m else None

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
            for _bdf, model in pci_rows:
                out.append(OrderedDict([
                    ("型号", model), ("显存", None), ("序列号", None),
                    ("BIOS版本", None), ("驱动版本", None), ("PCIe链路", None),
                ]))
            return out

        missing = [(bdf, model) for bdf, model in pci_rows if bdf not in managed_bdfs]
        if missing:
            for row, bdf in zip(out, managed_bdfs):
                row["PCI地址"] = bdf
                row["驱动状态"] = "已由驱动识别"
            for bdf, model in missing:
                out.append(OrderedDict([
                    ("型号", model), ("显存", None), ("序列号", None),
                    ("BIOS版本", None), ("驱动版本", None), ("PCIe最大代数", None),
                    ("GSP固件", None), ("InfoROM映像", None),
                    ("PCI地址", bdf), ("驱动状态", "PCI 可见，驱动未识别"),
                ]))
        return out

    # ---------- 采样曲线 ----------
    def sys_series_by_phase(self):
        """CPU 温度 / 频率 / 封装功耗，按采样器 phase 分开返回。

        CPU / 内存并发阶段使用 phase=cpu，硬盘阶段使用 phase=disk。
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
                for key, bucket in (("cpu_temp_c", out[phase][0]),
                                    ("cpu_freq_mhz", out[phase][1]),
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
                if phase != "cpu":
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

CSS = """
:root{--fg:#1a1d21;--muted:#6b7280;--line:#e2e5ea;--bg:#fff;--panel:#f7f8fa;
--pass:#1a7f37;--fail:#c1121f;--warn:#b45309;--skip:#6b7280;--accent:#2f6fd0}
*{box-sizing:border-box}
body{margin:0;padding:0 0 60px;background:var(--bg);color:var(--fg);
font-family:"Microsoft YaHei","PingFang SC","Hiragino Sans GB",-apple-system,"Segoe UI",sans-serif;
font-size:14px;line-height:1.6}
.wrap{max-width:1080px;margin:0 auto;padding:0 20px}
header{border-bottom:3px solid var(--accent);padding:26px 0 18px;margin-bottom:8px}
.company{font-size:20px;font-weight:700;letter-spacing:.5px}
.logo{max-height:52px;margin-bottom:10px}
h1{font-size:26px;margin:6px 0 2px}
h2{font-size:19px;margin:34px 0 12px;padding-left:11px;border-left:5px solid var(--accent)}
h3{font-size:15px;margin:20px 0 8px;color:#333}
.sub{color:var(--muted);font-size:13px}
.kv{display:grid;grid-template-columns:repeat(auto-fill,minmax(310px,1fr));gap:2px 26px;margin:10px 0}
.kv div{display:flex;gap:8px;padding:5px 0;border-bottom:1px dotted var(--line)}
.kv b{min-width:104px;color:var(--muted);font-weight:400}
table{border-collapse:collapse;width:100%;margin:10px 0;font-size:13px}
th,td{border:1px solid var(--line);padding:7px 10px;text-align:left;vertical-align:top}
th{background:var(--panel);font-weight:600;white-space:nowrap}
td.num{text-align:right;font-variant-numeric:tabular-nums}
.tablewrap{overflow-x:auto}
.verdict{display:inline-block;padding:12px 34px;border-radius:8px;font-size:34px;
font-weight:800;letter-spacing:4px;color:#fff}
.v-PASS{background:var(--pass)}.v-FAIL{background:var(--fail)}
/* 「仅导出硬件信息」那一档的结论块：灰色，绝不能是绿色 —— 绿在这份报告里
   就是"合格"的意思，而那一轮一个部件都没有做过测试。字号也小一截：
   它不是结论，是一句说明。
   （注意：这段注释会随 CSS 一起进 HTML，所以措辞受两条守卫管 ——
     不许带源码里那种星号重点记号，也不许带 test-internal-report.sh
     盯着的那几个否定式说法。） */
.v-INFO{background:var(--skip);font-size:19px;letter-spacing:2px;padding:10px 22px}
.badge{display:inline-block;min-width:52px;text-align:center;padding:2px 10px;
border-radius:4px;color:#fff;font-weight:700;font-size:12px;letter-spacing:1px}
.b-PASS{background:var(--pass)}.b-FAIL{background:var(--fail)}
.b-WARN{background:var(--warn)}.b-SKIP{background:var(--skip)}
.result-row{display:flex;gap:14px;align-items:flex-start;padding:11px 13px;
border:1px solid var(--line);border-left-width:5px;border-radius:5px;margin-bottom:8px;background:var(--panel)}
.r-PASS{border-left-color:var(--pass)}.r-FAIL{border-left-color:var(--fail)}
.r-WARN{border-left-color:var(--warn)}.r-SKIP{border-left-color:var(--skip)}
.result-row .rn{font-weight:700;min-width:150px}
.result-row .rd{flex:1;color:#333}
.muted{color:var(--muted)}
.chart{width:100%;height:auto;background:#fff;border:1px solid var(--line);border-radius:5px;margin:10px 0}
.grid{stroke:#eef0f3;stroke-width:1}
.axis{font-size:11px;fill:#8a9099;font-family:sans-serif}
.legend{font-size:11px;fill:#333;font-family:sans-serif}
details{margin:8px 0;border:1px solid var(--line);border-radius:5px;background:var(--panel)}
summary{cursor:pointer;padding:8px 12px;font-weight:600;user-select:none;font-size:13px}
details>div{padding:0 12px 12px}
pre{background:#1e2227;color:#d6dae0;padding:12px;border-radius:5px;overflow-x:auto;
font-size:11.5px;line-height:1.45;max-height:460px;font-family:Consolas,Monaco,monospace}
.notice{padding:11px 14px;border-radius:5px;margin:12px 0;border:1px solid}
.notice-warn{background:#fff8e6;border-color:#f0c96b;color:#7a5200}
.notice-info{background:#eef4fd;border-color:#b9d0f0;color:#1f4d8f}
footer{margin-top:44px;padding-top:14px;border-top:1px solid var(--line);
color:var(--muted);font-size:12px}
/* ================= 打印 / 转 PDF =================
   注意：CSS 注释是会跟着 <style> 一起进 HTML 的，所以这里不能用
   「星号星号」那种强调写法 —— test-report-render 有一条守卫在查
   「客户报告里不许出现字面的星号」，写进来就会跑红（写这段时刚踩过）。

   PDF 是「拿这份 HTML 渲染出来的」，不是另画一份 —— 所以改了报告内容，
   PDF 自动跟着变，不存在"改了个东西 PDF 那边没覆盖到"。
   下面这些只在出 PDF 时生效，屏幕上看 HTML 完全不受影响。

   1.8.0 之前少了这几条，一份真实报告转出来是 179 页，
   而其中只有 8 页是报告本身，剩下 171 页全是原始日志 —— 而且有三处是坏的。
   这三处都是"HTML 上一切正常、只有转成 PDF 才露出来"的，
   断言抓不到，只能把 PDF 渲成图去看（见 architecture.md §11-33）。 */
@page{size:A4;margin:14mm 12mm}
@media print{
  body{font-size:11pt}
  thead{display:table-header-group}
  tr,.chart,.result-row,details{break-inside:avoid;page-break-inside:avoid}
  h2,h3{break-after:avoid;page-break-after:avoid}

  /* (1) 判定行不能用 flex。
        PDF 渲染器对 flex 只支持一半，详情一长就换行错位 ——
        实测那台坏卡的报告里，FAIL 徽章、"内核日志复查"、和详情三样
        叠印在同一个位置，糊成一团完全没法读。
        退回块级布局：徽章和名称一行，详情另起一行。 */
  .result-row{display:block}
  .result-row .rn{display:inline-block;min-width:0;margin-right:8px}
  .result-row .rd{display:block;margin-top:5px}
  .badge{margin-right:8px}
  .kv div{display:block}
  .kv b{display:inline-block}

  /* (2) 折叠块在 PDF 里保持折叠。
        HTML 里这 20 块原始日志默认是收起来的（点开才看），
        而 PDF 渲染器不管 open 属性、一律全展开 —— 于是 171 页日志。
        光 GPU 压测日志就 40 页进度百分比，内核日志 38 页同一句话。
        PDF 应该长得像你打开 HTML 时看到的样子，所以这里让它保持收起，
        并在标题后注明去哪看全文（.html 就在同一个目录里，什么都没丢）。 */
  details:not([open]) > *:not(summary){display:none !important}
  details:not([open]) > summary::after{
    content:"　（完整原文见同目录的 .html）";font-weight:400;
    color:var(--muted);font-size:12px}

  /* (3) 长行必须换行。
        pre 用的是 overflow-x:auto —— 浏览器里给你一根横向滚动条，
        而纸上没有滚动条：超出的部分直接冲出代码块背景、
        跑到页面外面去，右边一大截被切掉，看着像叠在一起。 */
  pre{white-space:pre-wrap;word-break:break-all;overflow:visible;max-height:none}
  .tablewrap{overflow:visible}
  table{table-layout:fixed;font-size:8pt}
  th,td{padding:4px;white-space:normal;overflow-wrap:break-word;word-break:break-all}
}
"""


def table(rows, empty_note="未安装"):
    """rows: [OrderedDict, ...] -> HTML 表格。空则给一句说明。"""
    if not rows:
        return '<p class="muted">%s</p>' % E(empty_note)
    cols = list(rows[0].keys())
    out = ['<div class="tablewrap"><table><thead><tr>']
    out += ["<th>%s</th>" % E(c) for c in cols]
    out.append("</tr></thead><tbody>")
    for r in rows:
        out.append("<tr>")
        for c in cols:
            out.append("<td>%s</td>" % E(r.get(c)))
        out.append("</tr>")
    out.append("</tbody></table></div>")
    return "".join(out)


def kv_block(d):
    items = ['<div><b>%s</b><span>%s</span></div>' % (E(k), E(v)) for k, v in d.items()]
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


def build_html(data):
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

    # ---------------- 抬头 ----------------
    logo_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "logo.png")
    logo_html = ""
    if os.path.exists(logo_path):
        try:
            with open(logo_path, "rb") as f:
                b64 = base64.b64encode(f.read()).decode("ascii")
            logo_html = '<img class="logo" src="data:image/png;base64,%s" alt="logo">' % b64
        except OSError:
            pass

    A('<div class="wrap"><header>')
    A(logo_html)
    A('<div class="company">%s</div>' % E(meta.get("company_name")))
    # 抬头和标题都取自 meta.json（构建时钉进盘里的），不写死在代码里 ——
    # 换一家公司出盘时只改 build/config.sh，这里一行都不用动。
    A("<h1>%s</h1>" % E(meta.get("report_title") or "服务器出厂老化测试报告"))
    # 本轮范围排在**最前面**：读这份报告的人要回答的第一个问题是
    # "这台机器到底测了什么"，而不是"它测了多久"。
    #
    # ⚠️ 「测试模式」（快速/标准/长测…）只在**真的压过**的那几轮里有意义。
    #    「仅导出硬件信息」那一档压根没有时长菜单，硬印一句「测试模式 不做压测」
    #    就是和前面那句「本轮范围 仅导出硬件信息」在说同一件事 ——
    #    同一个信息在同一行里出现两遍（report-policy 二-10）。
    #    档位本身照常留在 meta.json 和内部报告里。
    head_bits = ["本轮范围 <b>%s</b>" % E(scope_cn(meta)),
                 "整机序列号 <b>%s</b>" % E(serial),
                 "测试时间 %s ~ %s" % (E(meta.get("start_time")), E(meta.get("end_time")))]
    if scope_of(meta) != "info":
        head_bits.append("测试模式 %s" % E(profile_text(meta.get("profile"))))
    head_bits.append("实际耗时 %s" % E(fmt_dur(meta.get("elapsed_secs"))))
    A('<div class="sub">%s</div>' % " ｜ ".join(head_bits))
    # 客户报告只保留可追溯的发布版本；产品内部名、基础系统和构建时间留在
    # meta.json 与内部工程报告，不进入交付正文。
    A('<div class="sub">报告版本 <b>%s</b></div>' % E(meta.get("klburn_version")))
    A("</header>")

    # ---------------- 总结论 ----------------
    #
    # ⚠️⚠️ **「仅导出硬件信息」那一档不许出现 PASS 大字。**
    #
    # 那一轮一个压测都没跑、一个部件都没验过。打一个和全量测试**一模一样**的
    # 绿色 PASS，读报告的人得到的信息是"这台机器合格" —— 而报告里根本没有
    # 任何东西支持这个结论。半年后拿这份报告去争，我们说不清楚。
    #
    # FAIL 照打不误：info 档里 FAIL 的来源是采集/配置核对真的判出了问题
    # （内存容量对不上、看到虚拟设备），那是实打实的、必须看见的东西。
    #
    # tests/mutate.sh 里有一条变异专门守着这里。
    #
    # 「本轮选的那个部件不在这台机器上」——选了显卡专项、机器却没有独立显卡。
    # 判据是主流程落的那条判定（factory-test.sh 的 SCOPE_ABORT 那一段）。
    scope_missing = any(r.get("id") == "scope_target_missing" for r in results)

    # ---------------- 专项选了、那个部件的压测却没跑成 ----------------
    #
    # ⚠️⚠️ **同一条道理再往前一步：选了硬盘专项，硬盘压测却是 SKIP 的。**
    #
    # 1.9.7 现场真跑出来过：DISK 那一轮的破坏性写入确认等了 120 秒无人应答，
    # 按默认跳过，`stress_disk` 落了一条 SKIP —— 而报告抬头照样是绿色大 PASS
    # 加一行「硬盘专项测试」，下面还写着"本轮只对硬盘做了压力测试与 SMART 复查"。
    # **这台机器的硬盘这一轮一个字节都没压过。**
    #
    # 和 info 档、和"部件不在这台机器上"是同一类：把"没测"包装成"通过"。
    # FAIL 照打不误（真判出问题时那条优先），只是不许再出绿色 PASS。
    SCOPE_STRESS_ROW = {"cpu": "stress_cpu", "mem": "stress_mem",
                        "gpu": "stress_gpu", "disk": "stress_disk"}
    target_burn_skipped, target_burn_why = False, ""
    _sid = SCOPE_STRESS_ROW.get(scope)
    if _sid and not scope_missing:
        _row = next((r for r in results if r.get("id") == _sid), None)
        # 只认"整个没跑"这一种。WARN 是跑了但有话说，那仍然是跑过了。
        if _row is None or _row.get("status") == "SKIP":
            target_burn_skipped = True
            target_burn_why = (_row or {}).get("detail") or ""

    if overall == "PASS" and scope == "info":
        A('<div style="margin:18px 0 8px"><span class="verdict v-INFO">仅硬件信息 · 未做测试</span>')
    elif overall == "PASS" and target_burn_skipped:
        A('<div style="margin:18px 0 8px">'
          '<span class="verdict v-INFO">未完成 · 本轮未做该部件老化测试</span>')
    else:
        A('<div style="margin:18px 0 8px"><span class="verdict v-%s">%s</span>' % (overall, overall))
    A('<span style="margin-left:18px" class="sub">通过 %d 项 ｜ 失败 %d 项 ｜ 告警 %d 项 ｜ 跳过 %d 项</span></div>'
      % (n_pass, n_fail, n_warn, n_skip))

    # 结论块下面紧跟一句"这一轮到底覆盖了什么"。
    # **必须紧贴结论，不能埋到下面某一节里** —— 一个孤零零的 PASS 加上一行
    # "本轮只测了 CPU"，和一个孤零零的 PASS，是两份完全不同的报告。
    #
    # ⚠️ 但"本轮选的部件不在这台机器上"那种情况**不能印这句**：
    #    它写死的是「本轮只对显卡做了压力测试与专项诊断」，而那一轮根本没做 ——
    #    说得比做得多（report-policy 六-4）。那一支由下面那条 notice 说清楚。
    # ⚠️ 那个部件的压测没跑成时同样不能印这句：它写死的是「本轮只对硬盘做了
    #    压力测试与 SMART 复查」，而这一轮压根没压 —— 又是说得比做得多。
    #    那一支由下面 target_burn_skipped 那条 notice 说清楚。
    cover = SCOPE_COVER.get(scope_of(meta))
    if cover and not scope_missing and not target_burn_skipped:
        A('<div class="notice notice-info">%s</div>' % cover)

    # 「本轮选的那个部件不在这台机器上」——选了显卡专项、机器却没有独立显卡。
    #
    # ⚠️ 这一条判 FAIL，但 FAIL 的含义是**「这一轮作废」，不是「这台机器坏了」**，
    #    所以**绝不能**套用下面那句「本机存在未通过项，不建议出货」——
    #    没装显卡的机器本身一点毛病都没有，那句话会把一台好机器拦在出货前
    #    （一号红线：能力缺失 ≠ 硬件故障）。
    #    和上面 no_results 那一支是同一类措辞：说这一轮没跑成，不说硬件不好。
    if no_results:
        # 措辞只说"这次测试没跑成"，不说机器有问题——两码事
        A('<div class="notice notice-warn"><b>本次测试未产生任何判定结果，'
          "本报告无效。</b>测试过程未能正常完成，请重新测试后以新报告为准。</div>")
    elif scope_missing:
        A('<div class="notice notice-warn"><b>本轮测试未执行：所选的测试范围'
          "（%s）在本机上没有可测的部件。</b>"
          "<b>这不是硬件故障</b> —— 本机未安装该部件，测试无从进行。"
          "请确认是不是选错了测试范围、或者测错了机器，重新测试后以新报告为准。</div>"
          % E(scope_cn(meta)))
    elif overall == "FAIL":
        A('<div class="notice notice-warn"><b>本机存在未通过项，不建议出货。</b>'
          "请查看下方标红的测试项详情。</div>")
    elif target_burn_skipped:
        # ⚠️ 措辞里一个字都不许扣到硬件头上：没压测是流程没走完，
        #    不是这台机器有毛病（一号红线）。但也绝不能含糊过去 ——
        #    这份报告**不能**当这个部件的验收依据，必须直说。
        A('<div class="notice notice-warn"><b>本轮选择的是%s，但该部件的老化压力测试'
          "<b>未执行</b>，本报告不能作为该部件的验收依据。</b>"
          "<b>这不是硬件故障</b> —— 已采集到的硬件信息与检查结论照常有效，"
          "只是这一轮没有对它做老化测试。%s请重新测试并完成该项后以新报告为准。</div>"
          % (E(scope_cn(meta)),
             ("原因：%s。" % E_rich(target_burn_why)) if target_burn_why else ""))

    # 告警项不影响总结论，但必须在抬头就点出来，不能只埋在下面的列表里等人翻。
    # 缺一条内存、少接一路电源线这种事，恰恰是最容易被漏看又最该在出厂拦住的。
    warn_items = [r for r in shown if r.get("status") == "WARN"]
    if warn_items:
        A('<div class="notice notice-warn"><b>以下 %d 项为告警，不影响总体结论，'
          "但建议出货前确认：</b><ul style=\"margin:6px 0 0;padding-left:22px\">" % len(warn_items))
        for r in warn_items:
            A("<li>%s：%s</li>" % (E(r.get("name")), E_rich(r.get("detail"))))
        A("</ul></div>")

    # ⚠️ 报告上那个时间到底是从哪儿来的，看报告的人有权知道。
    #    1.9.7 现场那台 7542：网是通的、ping 网关 4/4 通，但那个内网出不了公网，
    #    公网 NTP 全部拨不通，报告日期停在一个八个月前的假日期上 —— 而报告上
    #    只写着一句"未能通过网络自动校时"，没人分得清"时间准不准"。
    #    1.9.8 起校时有三级回退（DHCP 下发的 NTP / 默认网关 / BMC 时钟），
    #    来源记在 meta.json 的 clock_source 里，这里如实写明。
    clock_src = str(meta.get("clock_source") or
                    ("network" if str(meta.get("clock_synced")) == "1" else "rtc"))
    if clock_src == "bmc":
        A('<div class="notice notice-info">本机现场没有可用的网络时间源，'
          "报告时间取自本机管理控制器（BMC）的时钟。</div>")
    if str(meta.get("clock_suspect")) == "1":
        # 开机后会尝试校时（见 lib/network.sh），这条通知只在校时没成功、
        # 时间戳仍然看着不对时才出现——文案要如实反映"试过但没成"，
        # 不能再写"现场无网络"，那已经不是这个分支的真实原因了。
        if clock_src != "rtc":
            A('<div class="notice notice-info">已自动校时，但测试时间戳看起来仍有异常，'
              "以下时间仅供参考，测试内容与结论不受影响。</div>")
        else:
            A('<div class="notice notice-info">本机未能自动校时'
              "（现场无网络连接、连接不到时间服务器，管理控制器也未提供可用时钟），"
              "测试时间沿用主板 RTC 原有设置，可能不准。测试内容与结论不受影响。</div>")

    if meta.get("data_partition") in (None, "", "none"):
        A('<div class="notice notice-warn">本次测试未找到 U 盘数据分区，'
          "报告曾写入 /tmp（关机即丢失）。</div>")

    # ================================================================
    # 一级章节编号是**动的**：单项专测里「配置核对」「性能基准」可能整节都不出现
    # （见下面 conform_shown / bench_shown），编号写死就会冒出"一、三、四"这种断号。
    # 二级编号跟着当前一级走，所以下面几个 SUB 都读 sec_no[0]。
    CN_SEC = ("一", "二", "三", "四", "五", "六", "七", "八")
    sec_no = [0]

    def SEC(title):
        sec_no[0] += 1
        return "<h2>%s、%s</h2>" % (CN_SEC[sec_no[0] - 1], title)

    # ---- 这一轮的报告里，硬件清单出哪几张表 ----
    #
    # 全量 / 仅导出信息：全都出。单项专测：只出「平台身份 + 被测部件」——
    # 一份硬盘测试单上不需要写这台机器插了什么网卡、什么显卡（见 SCOPE_KEEP）。
    scope_all = scope in ("full", "info")
    cpu_detail = scope_all or scope == "cpu"     # 逐路频率 / 缓存 / 虚拟化那一块
    mem_detail = scope_all or scope == "mem"     # 逐条内存明细表
    show_disk_inv = scope_all or scope == "disk"
    show_gpu_inv = scope_all or scope == "gpu"
    show_nic_inv = scope_all
    show_psu_inv = scope_all

    A(SEC("硬件清单"))
    if not scope_all:
        A('<p class="sub">本轮是%s，下表只列出<b>整机身份</b>与<b>本轮实际测试的部件</b>。'
          "这台机器上其它部件的详细信息本轮未列入本报告。</p>" % E(scope_cn(meta)))

    inv_no = [0]

    def INV(title):
        inv_no[0] += 1
        return "<h3>1.%d %s</h3>" % (inv_no[0], title)

    A(INV("整机"))
    A(kv_block(sysinfo))

    A(INV("CPU"))
    cpus = data.cpus()
    A(table(cpus, "未检测到 CPU 信息"))
    cs = data.cpu_summary()
    if cs and cpu_detail:
        A(kv_block(OrderedDict([
            ("逻辑处理器", cs.get("CPU(s)")),
            ("每核线程", cs.get("Thread(s) per core")),
            ("每路核心", cs.get("Core(s) per socket")),
            ("物理插槽", cs.get("Socket(s)")),
            ("NUMA 节点", cs.get("NUMA node(s)")),
            ("架构", cs.get("Architecture")),
            # lscpu 给的是 `55 MiB (2 instances)` —— 一份中文报告里挂个
            # 英文尾巴，客户还得猜 instances 是什么。数字（总量和组数）不动。
            ("L3 缓存", re.sub(r"\s*\(\s*(\d+)\s+instances?\s*\)", r"（共 \1 组）",
                               cs.get("L3 cache") or "") or None),
            ("虚拟化", cs.get("Virtualization")),
        ])))

    A(INV("内存"))
    dimms = data.dimms()
    installed_mb, visible_mb = data.mem_capacity()
    if dimms and mem_detail:
        A('<p class="sub">已装 %d 条，主板共 %d 个内存插槽。'
          "每条的厂商 / 颗粒型号 / 序列号如下，可逐条核对品牌与规格是否一致。</p>"
          % (len(dimms), data.dimm_slots_total()))
    if installed_mb and visible_mb:
        A(kv_block(OrderedDict([
            ("装机容量", "%d GB（%d 条）" % (installed_mb // 1024, len(dimms))),
            ("系统识别容量", "%d GB" % (visible_mb // 1024)),
        ])))
    if mem_detail:
        A(table(dimms, "未检测到内存条信息"))

    if show_disk_inv:
        A(INV("硬盘"))
        disks = data.disks(show_stress_col=disk_ran)
        if disks:
            # 后半句指的是下面那一项判定。它被藏掉时这句话就是指向一个
            # 报告里根本不存在的小节，所以跟着 smart_shown 走。
            A('<p class="sub">下表为本机硬盘的型号 / 序列号 / 固件 / 容量与 SMART 健康状态。%s</p>'
              % ("坏道类计数在压测前后的变化见下方「硬盘 SMART 复查」。" if smart_shown else ""))
            if data.raid_pd_keys():
                A('<p class="sub">标注为「阵列卡 PD<i>n</i>」的是接在阵列卡后面的物理盘 —— '
                  "它们在操作系统里看不到独立的盘符，这里的信息是通过阵列卡逐块读取的。</p>")
        A(table(disks, "未检测到本机硬盘"))

        # 阵列卡跟着硬盘走：盘挂在它后面，测硬盘的人一定要知道中间隔着什么卡
        A(INV("阵列卡"))
        A(table(data.raid(), "未安装阵列卡"))

    if show_nic_inv:
        A(INV("网卡"))
        nics = data.nics()
        if nics:
            A('<p class="sub">每个网口都会拉起链路、用 DHCP 取地址并 ping 默认网关；'
              "未接网线的口显示「未连接链路」，不计为故障。</p>")
            if data.virtual_nics():
                A('<p class="sub">表中标注「不参与判定」的是本机管理控制器（BMC）'
                  "在操作系统里注册的虚拟网口，它是管理通道、不是这台机器对外的网口，"
                  "本身不接网线也拿不到网关，因此不计入网口数量、也不参与任何判定。</p>")
        A(table(nics, "未检测到物理网卡"))

    if show_gpu_inv:
        A(INV("GPU 显卡"))
        gpus = data.gpus()
        if gpus:
            A(table(gpus))
        else:
            A('<p class="muted">未安装独立显卡</p>')

    psus = []
    if show_psu_inv:
        A(INV("电源"))
        psus = data.psus()
        A(table(psus, "BIOS 未提供电源信息（部分机型不上报，可从 BMC 查看）"))
    # 有些主板（实测 Supermicro X11DPG-QT）DMI type 39 里除了位置和状态之外
    # 一格都没填 —— 厂商/型号/序列号是 dmidecode 的 <BAD INDEX>，额定功率是
    # 0xFFFF。我们把这些原样印出去过，客户拿到的是四格乱码和「65535 W」，
    # 每台机器都得口头解释一遍。现在改成显示破折号，并且把"为什么是破折号"
    # 直接写在表下面 —— 少一次解释，也少一次被当成漏采。
    if any(not any(p.get(k) for k in ("厂商", "型号", "序列号", "额定功率"))
           for p in psus):
        A('<p class="sub">本机 BIOS 未填写部分电源模块的厂商 / 型号 / 序列号 / 额定功率，'
          "表中显示为「—」。这几项由主板 BIOS 提供，读不到不代表电源有问题 —— "
          "电源是否在位、是否进电，以第二节「电源」那一项的结论为准。</p>")

    # 判定行的渲染，三个小节共用一份
    def result_list(rows):
        for r in rows:
            st = r.get("status", "SKIP")
            A('<div class="result-row r-%s">' % st)
            A('<span class="badge b-%s">%s</span>' % (st, st))
            A('<span class="rn">%s</span>' % E(r.get("name")))
            A('<span class="rd">%s</span>' % E_rich(r.get("detail")))
            A("</div>")

    def metrics_of(group):
        return [m for m in data.metrics if m.get("group") == group]

    def metric_kv(group):
        return kv_block(OrderedDict(
            (metric_key_cn(m.get("key")), m.get("value")) for m in metrics_of(group)))

    def metric_table(group, col="项目"):
        """把一组零散数值排成两列表格。

        值长的时候（内存两种颗粒型号并排、网卡型号加一长串固件版本）
        kv_block 那个网格会折得很难看 —— 表格反而稳。
        """
        return table([OrderedDict([(col, metric_key_cn(m.get("key"))),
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
        A(SEC("配置核对"))
        A('<p class="sub">这一节回答的是「这台机器装的东西对不对、齐不齐、一不一致」。'
          "同规格的部件在同一台机器里应当型号一致、固件版本一致；"
          "整机序列号在主板与管理控制器两处应当对得上。</p>")

        conf_no = [0]

        def CSUB(title):
            conf_no[0] += 1
            return "<h3>%d.%d %s</h3>" % (sec_no[0], conf_no[0], title)

        A(CSUB("核对结论"))
        if conform_rows:
            result_list(conform_rows)
        else:
            A('<p class="muted">本次未产生配置核对结论。</p>')

        if plat:
            A(CSUB("平台关键设置"))
            A('<p class="sub">以下为操作系统读到的实际状态，可与订单要求逐项比对。'
              "这些是主板设置项，与硬件好坏无关。</p>")
            A(metric_kv("platform"))

        if conf_m:
            A(CSUB("核对依据的实测值"))
            A('<p class="sub">上面每一条结论所依据的原始读数，逐项列在这里。</p>')
            A(metric_table("conform"))

        if fwrows:
            A(CSUB("固件版本清单"))
            A('<p class="sub">同一批次的机器，这张表应当逐行一致。'
              "本表只汇总本机实测到的版本号，不做批次间比对。</p>")
            A(table(fwrows))

    # ================================================================
    # 性能基准：整段只在真的测了才出现。
    # 一台不做性能验收的机器，报告里多出一节全是 SKIP 的"基准"只会招来提问。
    #
    # ⚠️ 判据只能是**这一节真的画得出东西**（有判定行、或有逐盘带宽表），
    #    不能把 metrics_of("bench") 也算进来。bench 组的指标在这一节里
    #    **一格都不单独印** —— 每个数字都已经写在对应那条结论的句子里
    #    （见下面那段"不要再加实测数值汇总表"）。拿它当判据的话，
    #    出现"有 bench 指标、但一条 bench 判定都没有"的 run-dir 时，
    #    画出来的是一个只有标题和导语、底下什么都没有的空章节。
    bench_disk = data.bench_disk_rows()
    bench_shown = bool(bench_rows or bench_disk)
    if bench_shown:
        A(SEC("性能基准"))
        A('<p class="sub">以下数值在机器空闲时测得（不与老化压测同时进行，'
          "否则数值会被互相干扰）。<b>本节只如实报出实测数值，不做合格与否的判断，"
          "也不影响整机结论</b> —— 不同用途对性能的要求各不相同，"
          "请对照贵方的验收要求核对这些数值。</p>")
        bench_no = [0]

        def BSUB(title):
            bench_no[0] += 1
            return "<h3>%d.%d %s</h3>" % (sec_no[0], bench_no[0], title)

        if bench_rows:
            A(BSUB("各项结论"))
            result_list(bench_rows)

        # ⚠️ **这一节不要再加"实测数值汇总"表或"测试条件"那一行。**
        # 1.9.0 两样都加过，然后都删了 —— 上面每条结论里已经写着那个数字、
        # 也写着它是怎么测的（问题规模多少阶、内存跑多少 MT/s 几个通道），
        # 底下再印一遍就是同一页上同一个数出现两次。那不是排版，是堆砌。
        #
        # 逐盘带宽是**另一组数**（结论那一行给不出逐盘明细），所以下面那张表留着。
        if bench_disk:
            # 标题和导语跟着**这张表里真有的方向**走。现场没确认破坏性写入时
            # 只测得到读，写那一列整个不画（见 bench_disk_rows）——
            # 标题却还写着"读写"，就是说得比测得多（report-policy 六-4）。
            #
            # ⚠️ 两个标题都写成**字面量**，不要拿 "硬盘%s带宽" 拼。
            #    lib/bench.sh 的判定文案里有一句「逐盘数值见下方「X」」指着它，
            #    tests/test-hw-checks.sh 靠"这两个字面量在两个文件里都得有"
            #    来对账；拼出来的字符串 grep 不到，那条对账就成了摆设。
            if any("顺序写带宽" in r for r in bench_disk):
                title, way = "硬盘顺序读写带宽", "顺序读写"
                safety = ""
            else:
                title, way = "硬盘顺序读带宽", "顺序读"
                # 只测了读的时候把"没写盘"这件事就地说清楚。客户看到「硬盘带宽」
                # 四个字，第一个念头就是"你们是不是把我盘上的数据冲了" ——
                # 等他打电话来问就晚了（lib/bench.sh 那条结论里也写了同一句）。
                safety = "本项全程只从硬盘读取、未向硬盘写入任何数据，盘上原有数据不受影响。"
            A(BSUB(title))
            A('<p class="sub">128KB 大块%s，逐块单独测量。%s'
              "「测试口径」一列是本次实际使用的参数，格式为"
              "「引擎_方向_块大小_队列深度_线程数」。</p>" % (way, safety))
            A(table(bench_disk))

    budget = meta.get("budget") or {}

    def bsec(key):
        """budget 里的秒数，读不出来当 0。老 run-dir 可能整个没有 budget 段。"""
        try:
            return int(budget.get(key) or 0)
        except (TypeError, ValueError):
            return 0

    # 「仅导出硬件信息」那一档一个压测都没跑，这一节里剩下的是采集、电源、
    # 网卡连通性、开机内核日志这些检查 —— 顶着「压力测试结果」的标题就是
    # 说得比做得多（report-policy 六-4）。标题跟着实际内容走。
    burn_ran = bsec("cpu_secs") + bsec("mem_secs") + bsec("gpu_secs") + bsec("disk_secs") > 0

    # ================================================================
    A(SEC("压力测试结果" if burn_ran else "其他检查结论"))
    sub_prefix = sec_no[0]

    if burn_ran:
        dur = OrderedDict([
            ("测试模式", profile_text(meta.get("profile"))),
            ("计划总时长", fmt_dur(meta.get("planned_secs"))),
            ("实际总耗时", fmt_dur(meta.get("elapsed_secs"))),
        ])
        # 「XX 压测时长 0秒」和那一项没出现在报告里是一回事，藏就一起藏干净。
        # 硬盘那一行 1.7.6 起就是这么做的，单项专测把同一条规矩推到其余三项：
        # 只测 CPU 的那一轮里印一行「内存压测时长 0秒」，读的人第一反应是
        # "内存压测失败了"，而实际上这一轮压根没打算测内存。
        for label, key, shown in (
            ("CPU 压测时长",  "cpu_secs",  bsec("cpu_secs") > 0),
            ("内存压测时长",  "mem_secs",  bsec("mem_secs") > 0),
            # 硬盘那一行跟着 disk_ran 走而不是秒数：跳过硬盘压测时它和那行 SKIP
            # 是成对藏的（见上面 DISK_STRESS_ROWS 那段）。
            ("硬盘压测时长",  "disk_secs", disk_ran),
            ("GPU 压测时长",  "gpu_secs",  bsec("gpu_secs") > 0),
        ):
            if shown:
                dur[label] = fmt_dur(budget.get(key))
        # 性能基准跑在压测之前，占的是"实际总耗时"里的一段。不写出来的话，
        # 各项压测时长加起来对不上总耗时，客户会以为报告算错了。
        if bsec("bench_secs") > 0:
            dur["性能基准耗时"] = fmt_dur(budget.get("bench_secs"))
        A(kv_block(dur))

        # 导语也跟着实际跑了几项走。只压了一项的时候"三项并发"是句假话。
        conc = [n for n, k in (("CPU", "cpu_secs"), ("内存", "mem_secs"), ("GPU", "gpu_secs"))
                if bsec(k) > 0]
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
        A('<p class="sub">本轮<b>未进行老化压力测试</b>，以下为采集与配置检查阶段产生的结论。'
          "各部件的可靠性需另行安排老化测试后才能判断。</p>")

    # 二级编号动态生成：硬盘、GPU 没测的时候它们的小节整个不出现，
    # 写死编号就会出现 2.2 后面直接跳到 2.5 这种断号。
    # 一级编号也是动的（没跑性能基准时这一节是"三"不是"四"），所以用 sub_prefix。
    sub_no = [0]

    def SUB(title):
        sub_no[0] += 1
        return "<h3>%d.%d %s</h3>" % (sub_prefix, sub_no[0], title)

    A(SUB("各项结论"))
    result_list(other_rows)

    # ---------------- 单项专测：把那一个部件写细一点 ----------------
    #
    # 做单项测试的人是冲着那一个部件来的，报告理应比全量报告在这一项上更细。
    # 三条边界：
    #   1. **只在对应范围里出现。**全量报告一格都不多 —— 它本来就够长了。
    #   2. **数据不在就整节不画**（老 run-dir、内核没有 EDAC、没跑 SMART），
    #      不铺一屏 "—"。
    #   3. 红线照旧：寿命类字段一格都不许进来，性能数字一律不判合格。
    # （scope 在上面判定过滤那一段就取好了，这里直接用。）

    if scope == "cpu":
        pkg = data.pkg_temp_series()
        if len(pkg) >= 1:
            A(SUB("逐颗 CPU 满载温度"))
            A('<p class="sub">多路机器上一颗温度明显高于另一颗，通常是散热器安装'
              "或风道的问题，而不是 CPU 本身有毛病。以下为压测全程的逐颗读数。</p>")
            A(table([OrderedDict([
                ("物理 CPU", "第 %d 颗" % (int(k) + 1)),
                ("峰值温度", "%d°C" % max(v)),
                ("平均温度", "%d°C" % round(sum(v) / len(v))),
            ]) for k, v in sorted(pkg.items(), key=lambda kv: int(kv[0]))]))
            if len(pkg) > 1:
                A(svg_line_chart(
                    [("第 %d 颗" % (int(k) + 1), v)
                     for k, v in sorted(pkg.items(), key=lambda kv: int(kv[0]))],
                    y_label="°C", y_suffix="°C"))

    if scope == "mem":
        ecc = data.ecc_delta_rows()
        if ecc:
            A(SUB("逐条内存 ECC 计数（压测前后对比）"))
            A('<p class="sub">ECC 是内存的纠错机制。<b>可纠正错误</b>已被硬件自动纠正、'
              "数据没有出错；<b>不可纠正错误</b>才是必须更换的信号。"
              "本表列出压测前后每一条内存的计数，便于定位是哪一条。</p>")
            A(table(ecc))

    if scope == "gpu":
        gs_detail = data.gpu_series()
        clocks = [(("GPU%s " % i) + (gs_detail[i]["name"] or ""), gs_detail[i]["clock"])
                  for i in sorted(gs_detail, key=lambda x: int(x) if str(x).isdigit() else 0)
                  if gs_detail[i]["clock"]]
        fans = [(("GPU%s " % i) + (gs_detail[i]["name"] or ""), gs_detail[i]["fan"])
                for i in sorted(gs_detail, key=lambda x: int(x) if str(x).isdigit() else 0)
                if gs_detail[i]["fan"]]
        if clocks or fans:
            A(SUB("逐卡满载频率 / 风扇曲线"))
            A('<p class="sub">满载期间的实测读数。频率随温度下降是显卡的正常保护行为；'
              "这里<b>只如实报出读数，不做合格与否的判断</b>——"
              "不同型号的显卡满载频率差别很大，请对照该型号的规格核对。</p>")
            if clocks:
                A(svg_line_chart(clocks, y_label="MHz", y_suffix="MHz"))
            if fans:
                A(svg_line_chart(fans, y_label="%", y_suffix="%"))

    if scope == "disk":
        sm = data.smart_delta_rows()
        if sm:
            A(SUB("逐盘 SMART 关键项（压测前后对比）"))
            A('<p class="sub">下表为每块盘在压测前后的关键计数。'
              "<b>数值没有变化说明这一轮压测没有引入新的坏道</b>；"
              "「—」表示该型号的盘不提供这一项。"
              "本表只列参与判定的项目。</p>")
            A(table(sm))

    # 判定阈值从 meta.json 取实际生效的值——现场可以在 klburn.conf 里覆盖，
    # 报告里写死一份就会和实际判定对不上。老的 run-dir 没有这一段，用默认值兜底。
    def thr(key, default):
        try:
            v = (meta.get("thresholds") or {}).get(key)
            return int(float(v))
        except (TypeError, ValueError):
            return default

    # ---------------- CPU 曲线 ----------------
    CPU_TEMP_WARN, CPU_TEMP_FAIL = thr("cpu_temp_warn", 95), thr("cpu_temp_fail", 100)
    GPU_TEMP_WARN, GPU_TEMP_FAIL = thr("gpu_temp_warn", 90), thr("gpu_temp_fail", 95)
    # 显卡那两条线正常情况下是**卡自己报的**降频/关机温度（见 lib/gpu.sh）。
    # 报告里出现一条线，看的人第一个问题就是"这条线哪来的"，所以要说清楚。
    gpu_thr_src = ""
    try:
        if int((meta.get("thresholds") or {}).get("gpu_temp_from_card") or 0) == 1:
            gpu_thr_src = "，两条线均取自显卡自身上报的限值"
    except (TypeError, ValueError):
        gpu_thr_src = ""
    phase_series = data.sys_series_by_phase()

    def render_sys_phase(title, note, series):
        temps, freqs, powers = series
        if not (temps or freqs or powers):
            return
        A(SUB(title))
        A('<p class="sub">%s</p>' % note)
        if temps:
            A('<p class="sub">温度峰值 %d°C（告警线 %s°C，判故障线 %s°C）</p>'
              % (max(temps), CPU_TEMP_WARN, CPU_TEMP_FAIL))
            A(svg_line_chart([("CPU 温度", temps)], y_label="°C", y_suffix="°C"))
        if freqs:
            A(svg_line_chart([("CPU 平均频率", freqs)], y_label="MHz", y_suffix="MHz"))
        if powers:
            A('<p class="sub">封装功耗峰值 %d W（读自 RAPL 能量计数器，多路 CPU 已求和）</p>'
              % max(powers))
            A(svg_line_chart([("CPU 封装功耗", powers)], y_label="W", y_suffix="W"))

    render_sys_phase(
        "CPU 温度 / 频率 / 功耗曲线",
        "采样间隔 5 秒，以下曲线仅覆盖 CPU / 内存并发压测阶段。"
        "硬盘压测单独计时，不混入本图；读不到的项目不画图，不影响判定。",
        phase_series.get("cpu", ([], [], [])),
    )
    render_sys_phase(
        "硬盘压测期间 CPU 温度 / 频率 / 功耗曲线",
        "采样间隔 5 秒。硬盘压测与 CPU / 内存 / GPU 分开计时，"
        "以下读数只记录硬盘阶段，不代表 CPU / 内存满载表现。",
        phase_series.get("disk", ([], [], [])),
    )

    # ---------------- GPU 曲线 ----------------
    gs = data.gpu_series()
    if gs:
        A(SUB("GPU 温度 / 功耗曲线"))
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
            A('<p class="sub">全部 %d 张卡全程平均温度 %.1f°C；最高温为 GPU%s %d°C'
              '（告警线 %s°C，判故障线 %s°C%s）</p>'
              % (len(card_means), all_card_avg, E(top_idx), top_temp,
                 GPU_TEMP_WARN, GPU_TEMP_FAIL, gpu_thr_src))
        A(svg_line_chart(temp_series, y_label="°C", y_suffix="°C"))
        if peak_p:
            A('<p class="sub">逐卡功耗峰值：%s</p>' % E("、".join(peak_p)))
        A(svg_line_chart(power_series, y_label="W", y_suffix="W"))
        A('<p class="sub">采样间隔 5 秒，数据取自显卡驱动的实时读数。'
          "图中只显示成功取得的采样点；采样失败处不沿用旧值补齐。</p>")

    # ---------------- fio ----------------
    fio = data.fio_results()
    if fio:
        A(SUB("硬盘性能数据"))
        A(table(fio))

    # ---------------- 指标 ----------------
    # 判的是我们、不是机器的指标，和 INTERNAL_ONLY_ROWS 同一把尺子：
    # 「失败压测项」是 stress-ng 内部子测试的失败计数，客户看到一个 0
    # 既不知道分母是多少，也不知道它和上面那条 PASS 有什么区别 ——
    # 有区别时上面那条就不会是 PASS。工程数据和内部报告里一个字段都没少。
    # 「mem / 测试工具」是内存压测程序的名字。客户不需要知道盘里带的是
    # stressapptest 还是 stress-ng —— 那是内部实现（§2-1「盘里带了什么工具」），
    # 而且这一格失败与否也不由它决定。metrics.jsonl 和内部报告里一个字段都没少。
    #
    # 显存那三格（1.9.0 新增）同一把尺子，但理由再深一层：
    #   「显存重映射不可纠正行」讲的是**这台机器出厂以来**被永久屏蔽过几行显存，
    #   和硬盘的通电时间/累计读写量是同一类 —— 它回答不了"这台机器合不合格"，
    #   客户看到一个孤零零的 5 只会问"那是什么，严重吗"。
    #   「显存 ECC 可纠正 / 不可纠正」则是那条结论的原始读数，
    #   而结论那句话（"累计出现 3 次可纠正的显存 ECC 错误，已被硬件自动纠正"）
    #   已经把数字连同它的含义一起说清楚了，表里再印一个裸数字就是同一个数
    #   在一页上出现两遍（report-policy 二-10）。
    #
    # ⚠️ 藏的只是**这张表里的裸数字**：check_gpu_ecc / check_gpu_remap 两条判定
    #    连同 WARN/FAIL 的全文照常出现在第二节，metrics.jsonl 和内部报告
    #    一个字段都没少。**任何 WARN/FAIL 一条都不许藏**那条红线没有被碰。
    # ⚠️ ECC 分项那四格（1.10.2 新增）和上面两格是同一把尺子：结论那句话里
    #    已经写清了"其中显存颗粒（DRAM）不可纠正 N 次"，表里再印一遍裸数字
    #    就是同一个数在一页上出现两遍。
    #
    # ⚠️⚠️ 「缓存历史可纠正 / 不可纠正」（1.10.3）**不在这张表里，是有意的**。
    #    累计类读数默认归内部（和硬盘通电时间同一把尺子），但 SRAM 这一路
    #    是例外：**DRAM 坏了有行重映射兜底，芯片内缓存没有任何替换机制** ——
    #    它坏过就是坏过。所以它回答的是"这张卡本身有没有毛病"，
    #    不是"这台机器过去经历了什么"。理由写在 conformance.sh 的
    #    check_gpu_ecc_aggregate 顶上，别照着"累计一律归内部"把它挪回来。
    #    （即便如此，裸数字仍然只在那条结论的句子里出现一次 ——
    #      那条结论本身就带着数字和它的含义。）
    INTERNAL_ONLY_METRICS = {
        ("cpu", "失败压测项"), ("mem", "测试工具"),
        ("gpu", "显存ECC可纠正"), ("gpu", "显存ECC不可纠正"),
        ("gpu", "显存重映射不可纠正行"),
        ("gpu", "显存ECC分项-SRAM可纠正"), ("gpu", "显存ECC分项-SRAM不可纠正"),
        ("gpu", "显存ECC分项-DRAM可纠正"), ("gpu", "显存ECC分项-DRAM不可纠正"),
        ("gpu", "缓存历史可纠正"), ("gpu", "缓存历史不可纠正"),
    }
    # 逐卡的满载运行读数（1.9.0 新增）。这几个**不是**历史类数据，就是这一轮
    # 测出来的 —— 藏它们的理由只有一条：`check_gpu_load` 那条结论已经把同样的
    # 五个数**连同单位和上下文**写成了一句话
    #     「GPU0 平均频率 2520MHz（最低 2490MHz），平均功耗 430W，
    #       风扇最高 62%，距显卡自报的温度上限最少还有 8°C」
    # 表里再印一遍就是同一个数在一页上出现两遍（report-policy 二-10）。
    # 而且拆进表格之后单位就没了：一格「距温度上限最小余量 8」，客户既不知道
    # 是 8 度还是 8%，也不知道 8 是多是少 —— 那句话里写着「还有 8°C」。
    #
    # 卡号是变的（gpu0 / gpu1 / …），所以按**键名**过滤，不按 (组, 键)。
    #
    # ⚠️ 1.9.3 把这个键从「距降频阈值最小余量」改名成「距温度上限最小余量」
    #    （tlimit 归零的点是厂家标的最高工作温度，降频还要再高几度）。
    #    **旧名字留着**：拿一份 1.9.2 的 run-dir 重新出报告时，这一格
    #    还是要被挡在客户报告外面。
    INTERNAL_ONLY_GPU_LOAD_KEYS = {
        "满载最低频率MHz", "满载平均频率MHz", "满载平均功耗W",
        "峰值风扇转速%", "距温度上限最小余量", "距降频阈值最小余量",
        # 同理：「N 次采样中有 M 次显卡自报正因过热降频」已经写在那句结论里，
        # 表里再来一格裸的 "3/1240" 只会让人问这是什么。
        "热降频采样占比",
    }

    def _internal_only(m):
        g, k = m.get("group"), m.get("key")
        if (g, k) in INTERNAL_ONLY_METRICS:
            return True
        return bool(re.match(r"^gpu\d+$", str(g or ""))) and k in INTERNAL_ONLY_GPU_LOAD_KEYS
    # 这几组在上面已经有各自的小节了，再进这张大表就是同一个数字印两遍。
    # **这是"挪位置"，不是"藏"**：platform / conform 各有一张表，
    # bench 的每个数字都写在对应那条结论的句子里。
    #
    # ⚠️ bench 只在那一节**真的画出来了**的时候才排除。整节没画时（没有任何
    #    bench 判定、也没有逐盘带宽表）还硬排除的话，那几个指标就两头不落 ——
    #    从报告里凭空消失。分组只该决定"印在哪一节"，不该决定"印不印"。
    OWN_SECTION_GROUPS = {"platform", "conform"} | ({"bench"} if bench_shown else set())
    shown_metrics = [m for m in data.metrics
                     if not _internal_only(m)
                     and m.get("group") not in OWN_SECTION_GROUPS]
    if shown_metrics:
        A(SUB("其他实测指标"))
        groups = OrderedDict()
        for m in shown_metrics:
            groups.setdefault(m.get("group"), []).append(m)
        rows = []
        for g, items in groups.items():
            for it in items:
                rows.append(OrderedDict([
                    ("分组", metric_group_cn(g)),
                    ("指标", metric_key_cn(it.get("key"))),
                    ("数值", it.get("value")),
                ]))
        A(table(rows))

    # ================================================================
    A(SEC("原始日志"))
    A('<p class="sub">以下为支撑本报告结论的原始采集输出。</p>')

    # 这里不嵌 smartctl 的原始输出（raw/smart-pre|post/ 里完整保留）：
    # 一块盘几百行属性，绝大部分和判定无关，嵌进来只会把报告撑成一堆看不懂的数字。
    # 硬盘的结论看 1.4 表格和 SMART 复查那一项。
    #
    # 第三列是这一块归谁：
    #   None    —— 任何范围都留（本轮真跑过什么，它就有什么内容）
    #   "whole" —— 整机级的东西，只进全量报告和「仅导出信息」那一档
    #   其余    —— 只进对应的那个专项（和全量）
    # 一份硬盘测试单上不需要贴整台机器的 IPMI 传感器读数、网卡信息，
    # 也不需要把整份 dmidecode（四十万字符）原样附上（用户 2026-08-11）。
    for title, rel, only in [
        ("主板与整机信息（BIOS 记录）", "dmidecode.txt", "whole"),
        ("CPU 详细信息", "lscpu.txt", "cpu"),
        ("内存条明细", "dmidecode-memory.txt", "mem"),
        ("PCI 设备列表", "lspci.txt", "whole"),
        ("块设备列表", "lsblk.txt", "disk"),
        ("网卡信息", "nic-summary.txt", "whole"),
        ("网卡连通性测试", "nic-test.txt", "whole"),
        ("电源信息", "dmidecode-psu.txt", "whole"),
        ("IPMI 传感器读数", "ipmi-sensors.txt", "whole"),
        ("BMC 电源相关事件", "ipmi-sel-psu.txt", "whole"),
        ("IPMI 事件日志（测前）", "ipmi-sel-pre.txt", "whole"),
        ("IPMI 事件日志（测后）", "ipmi-sel-post.txt", "whole"),
        ("阵列卡信息", "storcli-show.txt", "disk"),
        ("GPU 详细信息", "gpu-smi-full.txt", "gpu"),
        ("温度传感器（测后）", "sensors-post.txt", None),
        ("CPU 压测日志", "stress/cpu-stress-ng.log", None),
        ("内存压测日志", "stress/mem-stressapptest.log", None),
        ("硬盘压测日志（随机）", "stress/fio-rand.log", None),
        ("GPU 压测日志", "stress/gpu-burn.log", None),
        ("显卡数据传输带宽测试", "bench/gpu-bandwidth.log", None),
        ("显卡间互联带宽测试", "bench/gpu-p2p.log", None),
        ("CPU 浮点算力测试", "bench/cpu-linpack.log", None),
        ("内存带宽测试", "bench/mem-bandwidth.log", None),
        ("内核日志中的硬件错误", "dmesg-errors.txt", None),
        ("内核日志（压测期间新增）", "dmesg-delta.txt", None),
    ]:
        if only is None or scope_all or only == scope:
            A(raw_file_block(data, title, rel))

    A("<footer>")
    A("本报告自动生成，所有数据来自被测机器实测采集，未经人工修改。<br>")
    # ⚠️ 这份 HTML 是**交付给客户**的，页脚绝不能出现 git commit hash、
    # 源码版本、构建目录这类只有我们内部才用得上的东西。
    # 版本可追溯性靠 meta.json 里的 git_commit —— 那个文件留在内部的工程目录里，
    # 不随报告交付（0.3.0 出过"盘自称的版本和仓库对不上"的悬案，靠它定位）。
    A("报告编号：%s" % E(os.path.basename(data.run_dir)))
    A("</footer></div>")

    return ('<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            "<title>出厂测试报告 %s</title><style>%s</style></head><body>%s</body></html>"
            % (html.escape(str(serial)), CSS, "".join(H)))


# ============================================================ main

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run-dir", required=True)
    ap.add_argument("--out", default=None)
    a = ap.parse_args()

    if not os.path.isdir(a.run_dir):
        print("run-dir does not exist: %s" % a.run_dir, file=sys.stderr)
        return 1

    data = Data(a.run_dir)
    out = a.out or os.path.join(a.run_dir, "report.html")

    try:
        doc = build_html(data)
    except Exception as e:  # 报告生成失败绝不能吞掉原始数据
        import traceback
        print("Report generator failed: %s" % e, file=sys.stderr)
        traceback.print_exc()
        return 1

    with open(out, "w", encoding="utf-8") as f:
        f.write(doc)

    print("Report written: %s (%.1f KB)" % (out, os.path.getsize(out) / 1024.0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
